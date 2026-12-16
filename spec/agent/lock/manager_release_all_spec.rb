# frozen_string_literal: true

require "fileutils"
require "redis"
require "tmpdir"

# `release-all` on Redis gives back everything a session holds in that Redis:
# every repository, and every key format any version of this gem wrote.
RSpec.describe Agent::Lock::Manager, type: :checkout do
  let(:redis) { Redis.new(url: RedisHelpers::TEST_REDIS_URL) }
  let(:other) { File.realpath(Dir.mktmpdir("agent-lock-other")) }

  before do
    skip "no Redis on #{RedisHelpers::TEST_REDIS_URL}" unless redis_reachable?(RedisHelpers::TEST_REDIS_URL)
    there = repository(other, "git@github.com:example/gadgets.git")
    manager_in(here, "luke").acquire("lib/**")
    manager_in(there, "luke").acquire("lib/**")
    manager_in(there, "rey").acquire("docs/**")
    manager_in(there, "kid", parent: "luke").acquire("tests/**")
    redis.set(v4_key, older_lock("luke", "lib/**"))
    redis.set(legacy_key, older_lock("luke", "docs/**"))
    redis.set("agent-lock:0f3a5b6c7d8e:docs-other", older_lock("parent-of-luke", "docs/**"))
  end

  after do
    FileUtils.rm_rf(other)
    redis.flushdb if redis_reachable?(RedisHelpers::TEST_REDIS_URL)
  end

  # @return [Agent::Lock::Tree]
  def here = repository(checkout, "git@github.com:example/widgets.git")

  # @return [String] a lock under the 4.x label
  def v4_key = "[alock-v4-example/widgets]-#{"a" * 64}:lib-1234abcd"

  # @return [String] a lock under the prefix 0.x to 3.x wrote
  def legacy_key = "agent-lock:0f3a5b6c7d8e:docs-1234abcd"

  # @return [Agent::Lock::Manager::Result]
  def released = manager_in(here, "luke", parent: "parent-of-luke").release_all

  # @param dir [String]
  # @param origin [String]
  # @return [Agent::Lock::Tree]
  def repository(dir, origin)
    system("git", "init", "-q", "-b", "main", dir, out: File::NULL, err: File::NULL)
    system("git", "-C", dir, "remote", "add", "origin", origin, out: File::NULL, err: File::NULL)
    FileUtils.mkdir_p(File.join(dir, "lib"))
    Agent::Lock::Tree.for(dir)
  end

  # @return [Agent::Lock::Manager]
  def manager_in(tree, id, parent: nil)
    env = { "AGENT_ID" => id, "AGENT_PARENT_ID" => parent }.compact
    Agent::Lock::Manager.new(tree: tree, identity: Agent::Lock::Identity.new(env: env),
                             store: Agent::Lock::Store::RedisStore.new(tree, client: redis))
  end

  # A lock document in the shape an older gem wrote it: none of the fields
  # added since, and no time limit.
  #
  # @return [String]
  def older_lock(agent, scope, parent: nil)
    front = { "agent_id" => agent, "parent_agent_id" => parent, "scope" => scope, "tree" => "/srv/old",
              "worktree" => false, "pid" => 1, "host" => "build-box", "created_at" => "2026-01-01T00:00:00Z",
              "status" => "active" }.compact
    "#{YAML.dump(front)}---\n\nold work\n"
  end

  it "releases the caller's locks and its sub-agents' in every repository and key format" do
    origins = released.records.map { Agent::Lock::Store::RedisIndex.origin(it) }.sort
    major = "v#{Agent::Lock::VERSION.split(".").first}"

    expect(origins).to eq([["/srv/old", "v0-v3"], ["example/gadgets", major], ["example/gadgets", major],
                           ["example/widgets", major], ["example/widgets", "v4"]].sort)
  end

  it "leaves everybody else's, its parent's included" do
    released

    expect(redis.keys("*").reject { it.end_with?("-mutex") }.size).to eq(2)
  end

  # Another repository's verbs hold only their own mutex, so one of its locks
  # can be rewritten after the scan read it and before the delete.
  context "when a lock changes between the scan and the delete" do
    let(:manager) { manager_in(here, "luke", parent: "parent-of-luke") }
    let(:renewed) { older_lock("luke", "lib/**").sub("old work", "renewed since") }

    before do
      scan = manager.store.method(:held_anywhere)
      allow(manager.store).to receive(:held_anywhere) do |identity|
        scan.call(identity).tap { redis.set(v4_key, renewed) }
      end
    end

    it "leaves it standing, as it now reads" do
      manager.release_all

      expect(redis.get(v4_key)).to eq(renewed)
    end

    it "releases the rest, and counts the one it left alone" do
      result = manager.release_all

      expect([result.records.size, result.message]).to eq([4, format(described_class::GivingUp::LEFT_ALONE, count: 1)])
    end
  end

  # On Redis the scan reads every repository, and inside the mutex it could
  # outlive the mutex's lease. The delete and the thaw run together under the
  # mutex of the repository each lock belongs to, so that repository cannot
  # take the scope with `--enforce` between them and lose its fresh freeze.
  describe "which mutex each step holds" do
    let(:manager) { manager_in(here, "luke", parent: "parent-of-luke") }
    let(:seen) { [] }

    before do
      holding = nil
      allow(manager.store).to receive(:synchronize).and_wrap_original do |synchronize, *key, &critical|
        synchronize.call(*key) { (holding = key.first || manager.store.mutex_key) && critical.call }
                   .tap { holding = nil }
      end
      allow(manager.store).to(receive(:held_anywhere).and_wrap_original do |call, *args|
        seen << [:scan, holding]
        call.call(*args)
      end)
      allow(Agent::Lock::Manager::Thaw).to(receive(:call).and_wrap_original do |call, record|
        seen << [:thaw, Agent::Lock::Store::RedisIndex.origin(record).first, holding]
        call.call(record)
      end)
      manager.release_all
    end

    it "scans holding no mutex" do
      expect(seen.first).to eq([:scan, nil])
    end

    it "thaws each lock under its own repository's mutex" do
      expect(seen.drop(1).uniq.sort).to eq(
        [[:thaw, "/srv/old", manager.store.mutex_key],
         [:thaw, "example/gadgets", "[alock-#{Agent::Lock::Store::RedisStore.version_tag}-example/gadgets]-mutex"],
         [:thaw, "example/widgets", "[alock-v4-example/widgets]-mutex"],
         [:thaw, "example/widgets", manager.store.mutex_key]].sort
      )
    end
  end

  # Another repository's lock, taken on another machine by an older gem: its
  # files cannot be thawed from here, and the path alone does not say where
  # they are.
  context "when a lock it releases froze files it cannot thaw" do
    before do
      frozen = older_lock("luke", "lib/**").sub("status: active\n", "status: active\nfrozen_paths:\n- lib/a.rb\n")
      redis.set(v4_key, frozen)
    end

    it "returns the checkout and the host they are on" do
      unthawed = released.unthawed

      expect(unthawed.map { [it.tree, it.host, it.paths] }).to eq([["/srv/old", "build-box", ["lib/a.rb"]]])
    end

    it "words it among the result's warnings" do
      expect(released.warnings).to eq(
        ["released lib/**, but could not thaw 1 file(s) in /srv/old on host build-box: " \
         "clear them on that host with `cd /srv/old && chflags nouchg lib/a.rb`"]
      )
    end
  end

  it "releases nothing on a dry run, and says what it would" do
    preview = manager_in(here, "luke").release_all(dry_run: true)

    expect([preview.records.size, redis.exists?(v4_key, legacy_key)]).to eq([5, true])
  end
end
