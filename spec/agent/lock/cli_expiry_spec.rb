# frozen_string_literal: true

# The 5.0 command-line surface: `renew`, `--ttl`, `break --branch`,
# `release-all --dry-run`, and a `--dir` that names nothing.
RSpec.describe Agent::Lock::CLI do
  include_context "a CLI"

  # A lock on `docs/**` taken on another branch of this repository.
  #
  # @param branch [String, nil] nil for a detached HEAD
  # @param agent [String]
  # @param taken_in [String] the checkout it says it was taken in
  # @param node [Hash] the machine it says it was taken on, when not this one
  # @return [void]
  def plant_on(branch, agent: "builder", taken_in: "/gone/#{branch}", **node)
    cd(".") do
      tree = Agent::Lock::Tree.for
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => agent })
      record = Agent::Lock::Record.build(
        scope: Agent::Lock::Scope.parse("docs/**", tree: tree), tree: tree, identity: identity, intent: "planted"
      )
      Agent::Lock::Store.for(tree).create(record.with(id: "docs-#{branch}", branch: branch, tree: taken_in,
                                                      tree_id: Agent::Lock::Locality.of(taken_in), **node))
    end
  end

  describe "renew" do
    it "renews every lock of yours and says when each expires" do
      agent_lock("acquire workflow 'rewriting'")
      agent_lock("acquire docs 'documenting'")

      command = agent_lock("renew --ttl 2h")

      aggregate_failures do
        expect(command.exit_status).to eq(0)
        expect(command.stdout).to match(%r{RENEWED workflow/\*\*  \(expires \S+Z, 2h after a touch\)})
        expect(command.stdout).to include("Renewed 2 locks.")
      end
    end

    it "renews one lock in the singular" do
      agent_lock("acquire workflow")

      command = agent_lock("renew")

      expect([command.exit_status, command.stdout]).to match([0, /^Renewed 1 lock\.$/])
    end

    # A bare renew in a store the session never wrote to used to say
    # "Renewed 0 lock(s)." and exit 0, while the real locks lapsed elsewhere.
    it "exits 1 when it renews nothing, naming the store and the likely causes" do
      set_environment_variable("AGENT_ID", "other")
      agent_lock("acquire workflow")
      set_environment_variable("AGENT_ID", "test-agent")

      command = agent_lock("renew")

      aggregate_failures do
        expect(command.exit_status).to eq(1)
        expect(command.stdout).to be_empty
        expect(command.stderr.lines.first)
          .to match(/\ANOT LOCKED: test-agent holds no lock in the store \S.*, so nothing was renewed$/)
        expect(command.stderr).to include("HINT: wrong store? Pass the -u or -s your locks were taken with")
        expect(command.stderr).to include("Then they lapsed: acquire them again")
      end
    end

    it "exits 1 for a scope nobody holds, and for somebody else's" do
      agent_lock("acquire workflow")
      set_environment_variable("AGENT_ID", "other")

      expect([agent_lock("renew docs").exit_status, agent_lock("renew workflow").stderr])
        .to match([1, %r{REFUSED: workflow/\*\* is held by test-agent}])
    end

    it "says to resume interrupted work first" do
      agent_lock("acquire workflow")
      agent_lock("note workflow 'halfway'")
      cd(".") do
        store = Agent::Lock::Store.for(Agent::Lock::Tree.for)
        store.update(store.all.first.with(status: Agent::Lock::Record::ORPHANED))
      end

      expect(agent_lock("renew workflow").stderr).to include("resume it before renewing it")
    end
  end

  describe "--ttl" do
    it "refuses forever with one line and exit 2" do
      command = agent_lock("acquire workflow --ttl 0")

      expect([command.exit_status, command.stderr.lines.size, command.stderr])
        .to match([2, 1, /--ttl: "0" is too short; every lock expires, and the minimum is 60 seconds/])
    end
  end

  describe "--dir" do
    it "names a directory that does not exist in one line, and exits 2" do
      command = agent_lock("break --dir /no/such/checkout docs")

      expect([command.exit_status,
              command.stderr.strip]).to eq([2, "ERROR: agent-lock: no such directory: /no/such/checkout"])
    end
  end

  describe "break" do
    it "breaks the one lock on another branch, naming its branch and host" do
      plant_on("feature-x")

      command = agent_lock("break docs")

      expect([command.exit_status,
              command.stderr]).to match([0, %r{BREAKING docs/\*\* in \S+, held by builder on branch feature-x \(host }])
    end

    it "lists the branches and the flag that picks one when several hold it" do
      plant_on("feature-x")
      plant_on("feature-y")

      command = agent_lock("break docs")

      aggregate_failures do
        expect(command.exit_status).to eq(1)
        expect(command.stderr).to include("AMBIGUOUS: docs is locked on 2 branches")
        expect(command.stderr).to include("agent-lock break 'docs/**' --branch feature-y")
        expect(agent_lock("break docs --branch feature-y").exit_status).to eq(0)
      end
    end
  end

  describe "release" do
    it "names release, not break, in the flag that picks one of your locks on several branches" do
      plant_on("feature-x", agent: "test-agent")
      plant_on("feature-y", agent: "test-agent")

      command = agent_lock("release docs")

      aggregate_failures do
        expect(command.exit_status).to eq(1)
        expect(command.stderr).to include("agent-lock release 'docs/**' --branch feature-y")
        expect(command.stderr).not_to include("agent-lock break")
        expect(agent_lock("release docs --branch feature-y").stdout).to include("RELEASED docs/**")
      end
    end

    it "refuses a branch whose lock on the path is somebody else's" do
      plant_on("feature-x")

      command = agent_lock("release docs --branch feature-x")

      expect([command.exit_status, command.stderr]).to match([1, %r{REFUSED: docs/\*\* is held by builder}])
    end

    it "points a lock taken on a detached HEAD at the checkout that took it" do
      plant_on("feature-x", agent: "test-agent")
      plant_on(nil, agent: "test-agent", taken_in: Dir.tmpdir)

      expect(agent_lock("release docs").stderr).to include("agent-lock release 'docs/**' --dir #{Dir.tmpdir}")
    end

    it "says when a detached-HEAD lock lapses, when its checkout is not here to pick it from" do
      plant_on("feature-x", agent: "test-agent")
      plant_on(nil, agent: "test-agent")

      hint = %r{no command picks it here: taken on a detached HEAD in /gone/, which is not here; }

      expect(agent_lock("release docs").stderr).to match(/#{hint}it lapses at \d{4}-\S+Z/)
    end

    it "does not offer --dir for a checkout at the same path on another machine" do
      plant_on("feature-x", agent: "test-agent")
      plant_on(nil, agent: "test-agent", taken_in: Dir.tmpdir, **another_node)

      expect(agent_lock("release docs").stderr).to include("no command picks it here")
    end
  end

  describe "release-all" do
    it "groups what it released by repository and store, and previews with -n" do
      agent_lock("acquire workflow")
      preview = agent_lock("release-all -n")
      command = agent_lock("release-all")

      aggregate_failures do
        expect(preview.stdout).to include("WOULD RELEASE workflow/**  branch main on ")
        expect(preview.stdout).to include("Would release 1 lock(s).")
        expect(command.stdout).to match(%r{^\S.* \((file store|v\d+)\)\n  RELEASED workflow/\*\*})
        expect(agent_lock("list").stdout).to include("No locks held")
      end
    end
  end
end
