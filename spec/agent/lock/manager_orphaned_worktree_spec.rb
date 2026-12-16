# frozen_string_literal: true

require "fileutils"
require "tmpdir"

# A lock taken in a linked worktree on its own branch, whose worktree was then
# removed with `git worktree remove`. `list` shows it from the main checkout,
# so `break` has to reach it from there, and its time limit has to end it
# even while the recorded holder pid (a long-lived agent daemon) lives.
RSpec.describe Agent::Lock::Manager, type: :checkout do
  attr_reader :base

  def git(dir, *args) = IO.popen(["git", "-C", dir, *args], err: File::NULL, &:read).to_s.strip

  around do |example|
    Dir.mktmpdir("agent-lock-orphan") do |dir|
      @base = File.realpath(dir)
      example.run
    end
  end

  let(:main) do
    path = File.join(base, "widgets")
    FileUtils.mkdir_p(File.join(path, "lib"))
    git(path, "init", "-q", "-b", "main")
    git(path, "remote", "add", "origin", "git@github.com:example/widgets.git")
    File.write(File.join(path, "lib", "a.rb"), "# a\n")
    git(path, "add", ".")
    git(path, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
        "-c", "core.hooksPath=/dev/null", "commit", "-q", "--no-verify", "-m", "root")
    File.realpath(path)
  end

  # @param branch [String]
  # @param holder [String]
  # @return [String] the removed worktree's path
  def lock_in_removed_worktree(branch, holder)
    worktree = File.join(base, "widgets.worktrees", branch)
    git(main, "worktree", "add", "-q", "-b", branch, worktree)
    manager_in(worktree, holder).acquire("lib/a.rb", intent: "building")
    git(main, "worktree", "remove", worktree)
    worktree
  end

  shared_examples "a lock on another branch" do
    before { lock_in_removed_worktree("feature", "builder") }

    it "lists the orphan from the main checkout" do
      expect(manager_in(main, "steward").list.records.map(&:scope)).to eq(["lib/a.rb"])
    end

    it "lets the main checkout break a lock it lists, naming its branch" do
      result = manager_in(main, "steward").break_lock("lib/a.rb")

      expect([result.status, result.record.branch]).to eq([:broken, "feature"])
    end

    it "lets its holder release it from the main checkout" do
      expect(manager_in(main, "builder").release("lib/a.rb").status).to eq(:released)
    end

    it "does not let anybody else release it" do
      expect(manager_in(main, "steward").release("lib/a.rb").status).to eq(:not_found)
    end

    it "is gone once untouched past its time limit, on this host, with its holder pid alive" do
      travel(Agent::Lock::Ttl::DEFAULT + Agent::Lock::Record::CLOCK_SKEW + 1)
      manager_in(main, "steward").reap

      expect(manager_in(main, "steward").list.records).to be_empty
    end

    context "when a second branch holds the same path" do
      before { lock_in_removed_worktree("other", "builder") }

      it "refuses to pick one, and lists both" do
        result = manager_in(main, "steward").break_lock("lib/a.rb")

        expect([result.status, result.records.map(&:branch).sort]).to eq([:ambiguous, %w[feature other]])
      end

      it "breaks the one the branch names" do
        result = manager_in(main, "steward").break_lock("lib/a.rb", branch: "other")

        aggregate_failures do
          expect([result.status, result.record.branch]).to eq([:broken, "other"])
          expect(manager_in(main, "steward").list.records.map(&:branch)).to eq(["feature"])
        end
      end

      it "refuses to release the holder's own locks on both" do
        expect(manager_in(main, "builder").release("lib/a.rb").status).to eq(:ambiguous)
      end

      it "releases the holder's own lock the branch names" do
        result = manager_in(main, "builder").release("lib/a.rb", branch: "other")

        aggregate_failures do
          expect([result.status, result.record.branch]).to eq([:released, "other"])
          expect(manager_in(main, "steward").list.records.map(&:branch)).to eq(["feature"])
        end
      end

      it "refuses to release somebody else's lock the branch names" do
        expect(manager_in(main, "steward").release("lib/a.rb", branch: "other").status).to eq(:refused)
      end

      it "finds nothing to release on a branch that holds no lock on the path" do
        expect(manager_in(main, "builder").release("lib/a.rb", branch: "nowhere").status).to eq(:not_found)
      end
    end

    it "breaks this branch's own lock first, ahead of another branch's" do
      manager_in(main, "steward").acquire("lib/a.rb")

      expect(manager_in(main, "other").break_lock("lib/a.rb").record.branch).to eq("main")
    end
  end

  context "with the file store" do
    def manager_in(dir, id)
      tree = Agent::Lock::Tree.for(dir)
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => id })
      Agent::Lock::Manager.new(tree: tree, identity: identity, store: Agent::Lock::Store::FileSystemStore.new(tree))
    end

    it_behaves_like "a lock on another branch"
  end

  context "with the Redis store" do
    let(:redis) { Redis.new(url: RedisHelpers::TEST_REDIS_URL) }

    before { skip "no Redis on #{RedisHelpers::TEST_REDIS_URL}" unless redis_reachable?(RedisHelpers::TEST_REDIS_URL) }

    after { redis.flushdb if redis_reachable?(RedisHelpers::TEST_REDIS_URL) }

    def manager_in(dir, id)
      tree = Agent::Lock::Tree.for(dir)
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => id })
      Agent::Lock::Manager.new(tree: tree, identity: identity,
                               store: Agent::Lock::Store::RedisStore.new(tree, client: redis))
    end

    it_behaves_like "a lock on another branch"
  end
end
