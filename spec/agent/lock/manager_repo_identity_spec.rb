# frozen_string_literal: true

require "digest"
require "fileutils"
require "redis"
require "tmpdir"

# A lock is about a repository and the files in it, not about where somebody's
# checkout sits on disk. These specs stand up two checkouts of one repository
# at different paths, the way two machines would hold it, and point them at
# one store.
RSpec.describe Agent::Lock::Manager, type: :checkout do
  attr_reader :base

  # @param dir [String]
  # @param args [Array<String>]
  # @return [String] stdout, stripped
  def git(dir, *args)
    IO.popen(["git", "-C", dir, *args], err: File::NULL, &:read).to_s.strip
  end

  # @param dir [String]
  # @param origin [String, nil]
  # @return [String] the checkout, realpath'd
  def checkout_at(dir, origin: "git@github.com:example/widgets.git", commit: true)
    FileUtils.mkdir_p(File.join(dir, "lib"))
    git(dir, "init", "-q", "-b", "main")
    git(dir, "remote", "add", "origin", origin) if origin
    File.write(File.join(dir, "lib", "a.rb"), "# a\n")
    if commit
      git(dir, "add", ".")
      # Signing and hooks off: a developer's global config must not decide
      # whether a throwaway repository gets its one commit.
      git(dir, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
          "-c", "core.hooksPath=/dev/null", "commit", "-q", "--no-verify", "-m", "root")
    end
    File.realpath(dir)
  end

  # @param dir [String]
  # @param id [String]
  # @return [Agent::Lock::Manager]
  def manager_in(dir, id)
    tree = Agent::Lock::Tree.for(dir)
    identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => id })
    Agent::Lock::Manager.new(tree: tree, identity: identity, store: Agent::Lock::Store::FileSystemStore.new(tree))
  end

  around do |example|
    Dir.mktmpdir("agent-lock-repo") do |dir|
      @base = File.realpath(dir)
      # One directory every checkout writes to, standing in for a store two
      # machines share. Each clone would otherwise keep locks in its own .git.
      with_env("AGENT_LOCK_DIR" => File.join(base, "shared-store")) { example.run }
    end
  end

  let(:one) { checkout_at(File.join(base, "machine-one", "widgets")) }
  let(:two) { checkout_at(File.join(base, "machine-two", "src", "widgets")) }

  describe Agent::Lock::Tree do
    describe ".normalize_remote" do
      {
        "git@github.com:example/widgets.git" => "github.com/example/widgets",
        "https://github.com/example/widgets.git" => "github.com/example/widgets",
        "https://user@GitHub.com/example/widgets/" => "github.com/example/widgets",
        "ssh://git@github.com:22/example/widgets.git" => "github.com/example/widgets",
        "http://git.example.com:8418/team/widgets.git" => "git.example.com/team/widgets",
        "/srv/git/widgets.git" => "/srv/git/widgets"
      }.each do |url, expected|
        it "reads #{url} as #{expected}" do
          expect(described_class.normalize_remote(url)).to eq(expected)
        end
      end

      it "has nothing to say about no remote" do
        expect(described_class.normalize_remote(nil)).to be_nil
      end
    end

    it "names two checkouts at different paths as one repository" do
      expect(described_class.for(one).repo).to eq(described_class.for(two).repo)
    end

    it "labels a GitHub repository as owner/name" do
      cut = checkout_at(File.join(base, "laser"), origin: "git@github.com:kigster/laser-cutter.git")

      expect(described_class.for(cut).redis_slug).to eq("kigster/laser-cutter")
    end

    it "keeps a non-GitHub host in the label" do
      other = checkout_at(File.join(base, "gitlab"), origin: "git@gitlab.com:example/widgets.git")

      expect(described_class.for(other).redis_slug).to eq("gitlab.com/example/widgets")
    end

    it "offers that label as the repository's name only when there is an origin" do
      other = checkout_at(File.join(base, "gitlab"), origin: "git@gitlab.com:example/widgets.git")
      bare = checkout_at(File.join(base, "no-origin"), origin: nil)

      aggregate_failures do
        expect(described_class.for(other).origin_slug).to eq("gitlab.com/example/widgets")
        expect(described_class.for(bare).origin_slug).to be_nil
      end
    end

    it "keys them alike on one branch" do
      expect(described_class.for(one).lock_key).to eq("github.com/example/widgets@main")
    end

    it "falls back to the root commit when there is no origin" do
      bare = checkout_at(File.join(base, "no-origin"), origin: nil)

      expect(described_class.for(bare).repo).to eq(git(bare, "rev-list", "--max-parents=0", "HEAD"))
    end

    it "falls back to the path in a repository with nothing committed and no origin" do
      empty = checkout_at(File.join(base, "empty"), origin: nil, commit: false)

      expect(described_class.for(empty).repo).to eq(empty)
    end

    it "keys a detached HEAD by its own path on its own host, since it has no branch to share" do
      git(one, "checkout", "-q", "--detach")

      expect(described_class.for(one).lock_key).to eq("#{Socket.gethostname}:#{one}")
    end

    it "never gives two hosts the same path key, even for the same path" do
      keys = %w[machine-a machine-b].map { |host| described_class.lock_key(repo: "r", branch: nil, root: "/r", host:) }

      expect(keys.uniq.size).to eq(2)
    end
  end

  # A lock planted as though another machine, with a checkout at this very
  # path, had written it into the shared store.
  #
  # @param dir [String] the checkout whose path the other machine shares
  # @param changes [Hash] fields to override on the planted record
  # @return [Agent::Lock::Record]
  def plant_from_elsewhere(dir, **changes)
    planted_tree = Agent::Lock::Tree.for(dir)
    Agent::Lock::Record.build(
      scope: Agent::Lock::Scope.parse("lib/**", tree: planted_tree), tree: planted_tree,
      identity: Agent::Lock::Identity.new(env: { "AGENT_ID" => "agent-elsewhere" }), intent: "elsewhere"
    ).with(id: "lib-elsewhere", **another_node, **changes)
  end

  # @param manager [Agent::Lock::Manager]
  # @param scope [String]
  def orphan_in(manager, scope)
    record = manager.store.all.find { |each| each.scope == scope }
    manager.store.update(record.with(status: Agent::Lock::Record::ORPHANED))
  end

  describe "a detached HEAD at the same path on two hosts" do
    before { git(one, "checkout", "-q", "--detach") }

    it "does not collide with the other host's lock" do
      mine = manager_in(one, "agent-one")
      mine.store.create(plant_from_elsewhere(one, branch: nil))

      expect(mine.acquire("lib/a.rb", intent: "fixing a").status).to eq(:acquired)
    end

    it "does not collide with the other host's lock from before repo and branch were kept" do
      mine = manager_in(one, "agent-one")
      mine.store.create(plant_from_elsewhere(one, repo: nil, branch: nil))

      expect(mine.acquire("lib/a.rb", intent: "fixing a").status).to eq(:acquired)
    end
  end

  describe "after switching onto a branch another checkout holds the same scope on" do
    before do
      manager_in(one, "agent-one").acquire("lib/**", intent: "on main")
      git(two, "checkout", "-q", "-b", "feature")
      manager_in(two, "agent-two").acquire("lib/**", intent: "on feature")
      git(one, "checkout", "-q", "-b", "feature")
    end

    it "releases this session's own lock rather than refusing on the other one" do
      outcome = manager_in(one, "agent-one").release("lib/**")

      aggregate_failures do
        expect(outcome.status).to eq(:released)
        expect(outcome.record.intent).to eq("on main")
        expect(manager_in(two, "agent-two").store.all.map(&:intent)).to eq(["on feature"])
      end
    end

    it "notes in this session's own lock" do
      expect(manager_in(one, "agent-one").note("lib/**", "halfway").record.intent).to start_with("on main")
    end
  end

  describe "back on the branch of interrupted work, after claiming its scope on another" do
    subject(:holder) { manager_in(one, "on-feature") }

    before do
      first = manager_in(one, "on-main")
      first.acquire("lib/**")
      orphan_in(first, "lib/**")
      git(one, "checkout", "-q", "-b", "feature")
      holder.acquire("lib/**")
      git(one, "checkout", "-q", "main")
    end

    it "resumes the interrupted work" do
      expect(manager_in(one, "on-feature").resume("lib/**").status).to eq(:resumed)
    end

    it "breaks the interrupted work, as `list` advises, and not the live lock" do
      expect(manager_in(one, "newcomer").break_lock("lib/**").record.agent_id).to eq("on-main")
    end
  end

  describe "resuming after a branch switch" do
    before do
      first = manager_in(one, "agent-one")
      first.acquire("lib/**", intent: "on main")
      orphan_in(first, "lib/**")
      git(one, "checkout", "-q", "-b", "feature")
      git(two, "checkout", "-q", "-b", "feature")
    end

    it "refuses when somebody claimed an overlapping scope on this branch meanwhile" do
      manager_in(two, "agent-two").acquire("lib/a.rb", intent: "on feature")

      outcome = manager_in(one, "agent-one").resume("lib/**")

      aggregate_failures do
        expect(outcome.status).to eq(:held)
        expect(outcome.record.agent_id).to eq("agent-two")
      end
    end

    it "rebinds the claim to the branch it is resumed on, where other checkouts see it" do
      resumed = manager_in(one, "agent-one").resume("lib/**")

      aggregate_failures do
        expect(resumed.status).to eq(:resumed)
        expect(resumed.record.branch).to eq("feature")
        expect(manager_in(two, "agent-two").acquire("lib/a.rb", intent: "on feature").status).to eq(:held)
        expect(manager_in(one, "agent-one").store.all.size).to eq(1)
      end
    end
  end

  # `alpha` was claimed before it existed, so its locks are stored as `alpha`
  # and the scope now asked for is `alpha/**`: no lookup by id finds them.
  describe "interrupted work on main, on a path that became a directory after switching to feature" do
    subject(:newcomer) { manager_in(one, "newcomer") }

    before do
      interrupt(one, "on-main")
      [one, two].each { |dir| git(dir, "checkout", "-q", "-b", "feature") }
    end

    # @param dir [String]
    # @param id [String] the agent that claims `alpha` there and dies
    def interrupt(dir, id)
      manager = manager_in(dir, id)
      record = manager.acquire("alpha").record
      manager.store.update(record.with(status: Agent::Lock::Record::ORPHANED))
    end

    # @return [Array<String>] whose locks are left in the store
    def holders = newcomer.store.all.map(&:agent_id)

    it "does not stand in the way on feature, and is not resumed into a second lock" do
      FileUtils.mkdir_p(File.join(one, "alpha"))

      aggregate_failures do
        expect(newcomer.acquire("alpha").status).to eq(:acquired)
        expect(newcomer.resume("alpha").status).to eq(:interrupted)
        expect(newcomer.release("alpha").status).to eq(:released)
        expect(newcomer.resume("alpha").status).to eq(:resumed)
      end
    end

    it "survives a break of the live lock `check` reports" do
      manager_in(two, "on-feature").acquire("alpha")
      FileUtils.mkdir_p(File.join(one, "alpha"))

      aggregate_failures do
        expect(newcomer.check("alpha").record.agent_id).to eq("on-feature")
        expect(newcomer.break_lock("alpha").record.agent_id).to eq("on-feature")
        expect(newcomer.check("alpha").status).to eq(:free)
        expect(holders).to eq(["on-main"])
      end
    end

    it "is not resumed by the holder of the path on feature, who would then hold it twice" do
      newcomer.acquire("alpha")
      FileUtils.mkdir_p(File.join(one, "alpha"))

      aggregate_failures do
        expect(newcomer.resume("alpha").status).to eq(:interrupted)
        expect(newcomer.mine.records.size).to eq(1)
      end
    end

    it "is not resumed by that holder in another letter case either" do
      newcomer.acquire("alpha")
      FileUtils.mkdir_p(File.join(one, "alpha"))

      aggregate_failures do
        expect(newcomer.resume("Alpha").status).to eq(:interrupted)
        expect(newcomer.mine.records.size).to eq(1)
      end
    end

    it "gives way to work interrupted on feature, which `acquire` names and `resume` takes" do
      interrupt(two, "on-feature")
      FileUtils.mkdir_p(File.join(one, "alpha"))

      aggregate_failures do
        expect(newcomer.acquire("alpha").record.agent_id).to eq("on-feature")
        expect(newcomer.resume("alpha").status).to eq(:resumed)
        expect(holders).to contain_exactly("newcomer", "on-main")
      end
    end
  end

  # The reverse: `alpha/**` on main, and `alpha` on feature, where the directory
  # was missing when it was claimed.
  describe "interrupted work on a directory on main, and on the same path on feature" do
    subject(:newcomer) { manager_in(one, "newcomer") }

    before do
      FileUtils.mkdir_p(File.join(one, "alpha"))
      interrupt("on-main")
      git(one, "checkout", "-q", "-b", "feature")
      FileUtils.rmdir(File.join(one, "alpha"))
      interrupt("on-feature")
      FileUtils.mkdir_p(File.join(one, "alpha"))
    end

    # @param id [String] the agent that claims `alpha` and dies
    def interrupt(id)
      manager = manager_in(one, id)
      record = manager.acquire("alpha").record
      manager.store.update(record.with(status: Agent::Lock::Record::ORPHANED))
    end

    it "breaks the work `acquire` names, and keeps the notes from main" do
      aggregate_failures do
        expect(newcomer.acquire("alpha").record.agent_id).to eq("on-feature")
        expect(newcomer.break_lock("alpha").record.agent_id).to eq("on-feature")
        expect(newcomer.store.all.map(&:agent_id)).to eq(["on-main"])
      end
    end
  end

  describe Agent::Lock::Manager do
    it "refuses a second checkout of the same branch the files the first one holds" do
      manager_in(one, "agent-one").acquire("lib/**", intent: "rewriting lib")

      outcome = manager_in(two, "agent-two").acquire("lib/a.rb", intent: "fixing a")

      aggregate_failures do
        expect(outcome.status).to eq(:held)
        expect(outcome.record.agent_id).to eq("agent-one")
      end
    end

    it "lets two checkouts on the same branch work on different files" do
      manager_in(one, "agent-one").acquire("lib/**", intent: "rewriting lib")

      expect(manager_in(two, "agent-two").acquire("docs/**", intent: "docs").status).to eq(:acquired)
    end

    it "leaves a checkout on another branch alone, the way a worktree should be" do
      manager_in(one, "agent-one").acquire("lib/**", intent: "rewriting lib")
      git(two, "checkout", "-q", "-b", "feature")

      expect(manager_in(two, "agent-two").acquire("lib/a.rb", intent: "fixing a").status).to eq(:acquired)
    end

    it "lets a session release its lock after switching branches" do
      manager_in(one, "agent-one").acquire("lib/**", intent: "rewriting lib")
      git(one, "checkout", "-q", "-b", "feature")

      expect(manager_in(one, "agent-one").release("lib/**").status).to eq(:released)
    end

    it "still blocks this checkout after it switches branches, since the files on disk are the same" do
      manager_in(one, "agent-one").acquire("lib/**", intent: "rewriting lib")
      git(one, "checkout", "-q", "-b", "feature")

      expect(manager_in(one, "agent-two").acquire("lib/a.rb", intent: "fixing a").status).to eq(:held)
    end

    # FreeBSD, and Windows for now: no boot id, so no lock records where
    # its checkout is, and the path and the host have to say it.
    context "when the platform cannot read a boot id" do
      before { Agent::Lock::Platform.current = Agent::Lock::Platform::Unknown.new }
      after { Agent::Lock::Platform.current = nil }

      it "still blocks this checkout after it switches branches" do
        manager_in(one, "agent-one").acquire("lib/**", intent: "rewriting lib")
        git(one, "checkout", "-q", "-b", "feature")

        expect(manager_in(one, "agent-two").acquire("lib/a.rb", intent: "fixing a").status).to eq(:held)
      end

      it "lets a session release its lock after switching branches" do
        manager_in(one, "agent-one").acquire("lib/**", intent: "rewriting lib")
        git(one, "checkout", "-q", "-b", "feature")

        expect(manager_in(one, "agent-one").release("lib/**").status).to eq(:released)
      end
    end

    it "respects a lock written before repo and branch were recorded, in its own checkout" do
      first = manager_in(one, "agent-one")
      first.acquire("lib/**", intent: "rewriting lib")
      rewrite = first.store.all.first.with(repo: nil, branch: nil)
      first.store.delete(first.store.all.first)
      first.store.create(rewrite)

      expect(manager_in(one, "agent-two").acquire("lib/a.rb", intent: "fixing a").status).to eq(:held)
    end

    it "does not thaw this checkout's files when it reaps a lock from another machine" do
      mine = manager_in(two, "agent-two")
      allow(Agent::Lock::Freeze).to receive(:clear)
      planted = Agent::Lock::Record.build(
        scope: Agent::Lock::Scope.parse("lib/**", tree: Agent::Lock::Tree.for(one)), tree: Agent::Lock::Tree.for(one),
        identity: Agent::Lock::Identity.new(env: { "AGENT_ID" => "agent-gone" }), intent: "elsewhere"
      ).with(**another_node, frozen_paths: ["lib/a.rb"], created_at: "2000-01-01T00:00:00Z")
      mine.store.create(planted)

      reaped = mine.reap

      aggregate_failures do
        expect(reaped.map(&:agent_id)).to eq(["agent-gone"])
        expect(Agent::Lock::Freeze).not_to have_received(:clear)
      end
    end
  end

  describe Agent::Lock::Store::RedisStore do
    let(:redis) { Redis.new(url: RedisHelpers::TEST_REDIS_URL) }

    before { skip "no Redis on #{RedisHelpers::TEST_REDIS_URL}" unless redis_reachable?(RedisHelpers::TEST_REDIS_URL) }

    after { redis.flushdb if redis_reachable?(RedisHelpers::TEST_REDIS_URL) }

    it "gives every checkout of one repository on one branch the same key" do
      trees = [one, two].map { |dir| Agent::Lock::Tree.for(dir) }
      stores = trees.map { |tree| described_class.new(tree, client: redis) }
      scope = Agent::Lock::Scope.parse("lib/**", tree: trees.first)
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "agent-one" })
      stores.first.create(Agent::Lock::Record.build(scope: scope, tree: trees.first, identity: identity, intent: "x"))
      label = "[alock-v#{Agent::Lock::VERSION.split(".").first}-example/widgets]"
      digest = Digest::SHA256.hexdigest(trees.first.lock_key)

      aggregate_failures do
        expect(stores.map(&:namespace).uniq).to eq(["#{label}-#{digest}"])
        expect(stores.map(&:mutex_key).uniq).to eq(["#{label}-mutex"])
        expect(stores.last.find(scope)&.agent_id).to eq("agent-one")
      end
    end

    it "hashes a detached worktree by its own path" do
      git(two, "checkout", "-q", "--detach")
      detached_tree = Agent::Lock::Tree.for(two)
      main = described_class.new(Agent::Lock::Tree.for(one), client: redis)
      detached = described_class.new(detached_tree, client: redis)

      aggregate_failures do
        expect(detached_tree.lock_key).to eq("#{Socket.gethostname}:#{two}")
        expect(detached.namespace).to end_with("-#{Digest::SHA256.hexdigest(detached_tree.lock_key)}")
        expect(detached.namespace).not_to eq(main.namespace)
        expect(detached.mutex_key).to eq(main.mutex_key)
      end
    end

    it "hashes another branch apart, and still lists its locks under the same label" do
      git(two, "checkout", "-q", "-b", "feature")
      main_tree = Agent::Lock::Tree.for(one)
      feature_tree = Agent::Lock::Tree.for(two)
      main = described_class.new(main_tree, client: redis)
      feature = described_class.new(feature_tree, client: redis)
      scope = Agent::Lock::Scope.parse("lib/**", tree: main_tree)
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "agent-one" })
      main.create(Agent::Lock::Record.build(scope: scope, tree: main_tree, identity: identity, intent: "x"))

      aggregate_failures do
        expect(main.namespace).not_to eq(feature.namespace)
        expect(main.mutex_key).to eq(feature.mutex_key)
        expect(feature.all.map(&:agent_id)).to eq(["agent-one"])
        expect(feature.find(scope)).to be_nil
      end
    end
  end

  # An absolute AGENT_LOCK_DIR can be shared by repositories that have
  # nothing to do with each other. Each one's verbs stay inside its own.
  context "with two repositories sharing one AGENT_LOCK_DIR" do
    let(:gadgets) { checkout_at(File.join(base, "gadgets"), origin: "git@github.com:example/gadgets.git") }

    before { manager_in(gadgets, "builder").acquire("lib/a.rb") }

    it "does not break the other repository's lock on the same path" do
      aggregate_failures do
        expect(manager_in(one, "breaker").break_lock("lib/a.rb").status).to eq(:not_found)
        expect(manager_in(gadgets, "builder").list.records.map(&:scope)).to eq(["lib/a.rb"])
      end
    end

    # The repository a lock names can change under it: here origin is added
    # after the lock was taken, so the name went from a root commit to a URL.
    it "still renews and gives back a lock taken in this checkout before its origin was set" do
      bare = checkout_at(File.join(base, "bare"), origin: nil)
      manager_in(bare, "builder").acquire("lib/a.rb")
      git(bare, "remote", "add", "origin", "git@github.com:example/bare.git")
      later = manager_in(bare, "builder")

      aggregate_failures do
        expect(later.renew.records.map(&:scope)).to eq(["lib/a.rb"])
        expect(later.release_all.records.map(&:scope)).to eq(["lib/a.rb"])
      end
    end

    it "releases, renews and gives back only this repository's locks" do
      widgets = manager_in(one, "builder")
      widgets.acquire("lib/b.rb")

      aggregate_failures do
        expect(widgets.renew.records.map(&:repo)).to eq(["github.com/example/widgets"])
        expect(widgets.release("lib/a.rb").status).to eq(:not_found)
        expect(widgets.release_all.records.map(&:scope)).to eq(["lib/b.rb"])
        expect(manager_in(gadgets, "builder").list.records.map(&:scope)).to eq(["lib/a.rb"])
      end
    end
  end
end
