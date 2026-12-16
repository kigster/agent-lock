# frozen_string_literal: true

require "redis"

# The Redis-wide listing. It has to see every repository in one Redis, which
# a store opened on one checkout does not offer, and it has to ignore that
# store's mutex.
RSpec.describe Agent::Lock::Store::RedisIndex, type: :checkout do
  subject(:index) { described_class.new(redis) }

  let(:url) { RedisHelpers::TEST_REDIS_URL }
  let(:redis) { Redis.new(url: url) }
  let(:major) { Agent::Lock::VERSION.split(".").first }

  before { skip "no Redis on #{url}" unless redis_reachable?(url) }

  after { redis.flushdb if redis_reachable?(url) }

  def plant(dir, origin, scope, agent)
    system("git", "-C", dir, "remote", "add", "origin", origin, out: File::NULL, err: File::NULL)
    tree = Agent::Lock::Tree.for(dir)
    store = Agent::Lock::Store::RedisStore.new(tree, client: redis)
    parsed = Agent::Lock::Scope.parse(scope, tree: tree)
    identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => agent })
    store.create(Agent::Lock::Record.build(scope: parsed, tree: tree, identity: identity, intent: "working"))
    tree
  end

  describe ".normalize_slug" do
    it "accepts owner/name and a github.com path" do
      expect(described_class.normalize_slug("github.com/kigster/laser-cutter.git")).to eq("kigster/laser-cutter")
    end

    it "keeps the host of a forge other than GitHub" do
      expect(described_class.normalize_slug("gitlab.com/kigster/laser-cutter.git"))
        .to eq("gitlab.com/kigster/laser-cutter")
    end

    it "refuses a name that is not owner/name" do
      expect { described_class.normalize_slug("laser-cutter") }
        .to raise_error(Agent::Lock::Error, %r{owner/name})
    end
  end

  it "counts one repository's locks and ignores the mutex" do
    plant(checkout, "git@github.com:kigster/laser-cutter.git", "lib/**", "luke")
    Agent::Lock::Store::RedisStore.new(tree, client: redis).synchronize { :held }

    repo = index.repos.find { |row| row.namespace == "alock-v#{major}-kigster/laser-cutter" }

    aggregate_failures do
      expect(repo.count).to eq(1)
      expect(repo.bytes).to be > 0
      expect(index.locks("kigster/laser-cutter").map { |lock| lock.record.agent_id }).to eq(["luke"])
    end
  end

  it "does not count a different owner/name that merely ends the same way" do
    plant(checkout, "git@github.com:notkigster/laser-cutter.git", "lib/**", "other")

    expect(index.locks("kigster/laser-cutter")).to be_empty
  end

  it "finds a repository on another forge by host/owner/name, and not by owner/name" do
    plant(checkout, "git@gitlab.com:kigster/laser-cutter.git", "lib/**", "leia")

    aggregate_failures do
      expect(index.locks("gitlab.com/kigster/laser-cutter").map { |lock| lock.record.agent_id }).to eq(["leia"])
      expect(index.locks("kigster/laser-cutter")).to be_empty
    end
  end

  # A lock under a label, written straight into Redis, so the label can be
  # one this version no longer writes.
  #
  # @param slug [String] the repository as the label spells it
  # @param agent [String]
  # @return [void]
  def file_under(slug, agent)
    record = Agent::Lock::Record.new(id: "lib-all-0a1b2c3d", agent_id: agent, scope: "lib/**",
                                     created_at: Time.now.utc.iso8601, status: Agent::Lock::Record::ACTIVE)
    redis.set("[alock-v#{major}-#{slug}]-#{"0" * 64}:#{record.id}", record.to_markdown)
  end

  # The forge shows the repository as `Acme/App`, and that is what gets typed.
  it "finds a repository named in another case than its label is written in" do
    file_under("acme/app", "luke-backend")

    aggregate_failures do
      expect(index.locks("Acme/App").map { |lock| lock.record.agent_id }).to eq(["luke-backend"])
      expect(index.locks("GitHub.com/ACME/app.git").map { |lock| lock.record.agent_id }).to eq(["luke-backend"])
      expect(index.locks("acme/application")).to be_empty
    end
  end

  # 4.0.0 kept the remote's case in the label. Those locks block nobody on
  # this version, and `show repos` goes on listing them.
  it "still opens the label 4.0.0 wrote in the remote's own case" do
    file_under("Acme/App", "rey-frontend")

    expect(index.locks("acme/app").map { |lock| lock.record.agent_id }).to eq(["rey-frontend"])
  end

  it "counts the keys an older gem left, without the old mutex" do
    redis.set("agent-lock:0f3a:lib-1", "old")
    redis.set("agent-lock-mutex:0f3a", "token")

    expect(index.legacy_count).to eq(1)
  end

  it "says unknown for a holder on another machine, and no for a dead pid here" do
    planted = plant(checkout, "git@github.com:kigster/laser-cutter.git", "lib/**", "luke")
    store = Agent::Lock::Store::RedisStore.new(planted, client: redis)
    record = store.all.first
    store.update(record.with(**another_node("elsewhere")))
    dead = store.all.first

    gone = record.with(host: Socket.gethostname, pid: 2**22, started: "no-such-start")

    expect(described_class.alive(dead)).to eq("unknown")
    expect(described_class.alive(gone)).to eq("no")
  end

  it "says no for a pid on this machine before a reboot, and unknown for a lock with no pid" do
    planted = plant(checkout, "git@github.com:kigster/laser-cutter.git", "lib/**", "luke")
    record = Agent::Lock::Store::RedisStore.new(planted, client: redis).all.first.with(boot_session: "an-earlier-boot")

    expect([record, record.with(pid: nil)].map { described_class.alive(it) }).to eq(%w[no unknown])
  end

  # A lock that froze files keeps its key a day past its limit, so a sweep
  # can still thaw them. `show` does not sweep, and must not call it held.
  it "says lapsed for a lock past its limit whose key is still there" do
    planted = plant(checkout, "git@github.com:kigster/laser-cutter.git", "lib/**", "luke")
    store = Agent::Lock::Store::RedisStore.new(planted, client: redis)
    record = store.all.first
    store.update(record.with(frozen_paths: ["lib/a.rb"]))
    travel(record.ttl + Agent::Lock::Record::CLOCK_SKEW + 1)

    expect(index.locks("kigster/laser-cutter").map { described_class.alive(it.record) }).to eq(["lapsed"])
  end

  it "is what the facade returns" do
    plant(checkout, "git@github.com:kigster/laser-cutter.git", "docs/**", "rey")
    facade = Agent::Lock::Facade.new(strategies: %w[file])

    expect(facade.show_repo("kigster/laser-cutter", redis_url: url).map { |lock| lock.record.scope }).to eq(["docs/**"])
  end

  it "reads the checkout the facade is pointed at when no repository is named" do
    plant(checkout, "git@github.com:kigster/laser-cutter.git", "docs/**", "rey")
    facade = Agent::Lock::Facade.new(strategies: %w[file])

    expect(facade.show_repo(dir: checkout, redis_url: url).map { |lock| lock.record.scope }).to eq(["docs/**"])
  end
end
