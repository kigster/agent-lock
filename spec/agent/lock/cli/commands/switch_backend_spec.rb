# frozen_string_literal: true

# Moving a checkout from one store to the other, and the hint that points
# there from the mismatch error.
#
# Pinned to no backend: every example names its own, whatever
# AGENT_LOCK_TEST_BACKEND says, and the Redis ones flush their own database.
RSpec.describe Agent::Lock::CLI::Commands::SwitchBackend do
  include_context "a CLI"

  let(:url) { RedisHelpers::TEST_REDIS_URL }
  let(:marker) { expand_path(".git/agent-locks/backend") }
  let(:redis_up) { redis_reachable?(url) }

  before do
    delete_environment_variable("AGENT_LOCK_BACKEND")
    delete_environment_variable("AGENT_LOCK_REDIS_URL")
    set_environment_variable("REDIS_URL", url)
  end

  after { Redis.new(url: url).flushdb if redis_reachable?(url) }

  # @return [String] what the marker says now
  def bound_to = File.read(marker).strip

  describe "the mismatch error" do
    it "names the command that gets past it on a plain second line" do
      agent_lock("acquire workflow -s filesystem")

      command = run_as("alock", "list -s redis")

      aggregate_failures do
        expect(command).to have_exit_status(2)
        expect(command.stderr.lines.map(&:chomp)).to eq(
          ["ERROR: alock: this tree's locks live in file, not redis",
           "HINT: run 'alock switch-backend redis'"]
        )
      end
    end

    it "prints the hint uncoloured while the error is red" do
      allow(Agent::Lock::Store).to receive(:for)
        .and_raise(Agent::Lock::Store::Mismatch.new("nope", command: "switch-backend redis"))
      err = StringIO.new
      launcher = Agent::Lock::Launcher.new(%w[list], $stdin, StringIO.new, err, double(exit: nil),
                                           Pastel.new(enabled: true), program: "alock")

      launcher.execute!

      expect(err.string.lines.last).to eq("HINT: run 'alock switch-backend redis'\n")
    end
  end

  describe "the mismatch error for a backend that is not one" do
    it "offers no command to paste" do
      agent_lock("acquire workflow -s filesystem")
      set_environment_variable("AGENT_LOCK_BACKEND", "bogus; rm -rf ~")

      command = run_as("alock", "list")

      aggregate_failures do
        expect(command).to have_exit_status(2)
        expect(command.stderr).not_to include("HINT")
      end
    end
  end

  describe "a command that was waiting while the tree moved" do
    let(:tree) { Agent::Lock::Tree.for(expand_path(".")) }
    let(:late) { Agent::Lock::Manager.new(tree: tree, store: Agent::Lock::Store::FileSystemStore.new(tree)) }

    before do
      agent_lock("acquire workflow -s filesystem")
      agent_lock("release workflow -s filesystem")
      late
      Agent::Lock::Store.rebind(tree, "redis")
    end

    it "is refused, and claims nothing in the store nobody reads" do
      aggregate_failures do
        expect { late.acquire("src/a.rb") }
          .to raise_error(Agent::Lock::Store::Mismatch, /moved from file to redis.*run it again/)
        expect(Dir.glob(expand_path(".git/agent-locks/*.lock.md"))).to be_empty
      end
    end

    it "does not answer a read from the old store either" do
      expect { late.check("src/a.rb") }.to raise_error(Agent::Lock::Store::Mismatch)
    end
  end

  describe "an empty store" do
    before do
      agent_lock("acquire workflow -s filesystem")
      agent_lock("release workflow -s filesystem")
    end

    it "moves the marker and exits 0" do
      skip "no Redis on #{url}" unless redis_up

      command = agent_lock("switch-backend redis -u #{url}")

      expect([command.exit_status, command.stdout.strip, bound_to]).to eq([0, "SWITCHED file -> redis", "redis"])
    end

    it "lets the next command use the new store" do
      skip "no Redis on #{url}" unless redis_up
      agent_lock("switch-backend redis -u #{url}")

      expect(agent_lock("acquire docs -u #{url}")).to have_exit_status(0)
    end

    it "says so when the tree is already there" do
      command = agent_lock("switch-backend filesystem")

      expect([command.exit_status, command.stdout.strip]).to eq([0, "ALREADY file"])
    end
  end

  describe "a store with locks in it" do
    before { agent_lock("acquire workflow 'halfway' -s filesystem") }

    it "refuses with exit 1, lists them, and leaves the marker alone" do
      skip "no Redis on #{url}" unless redis_up

      command = run_as("alock", "switch-backend redis -u #{url}")

      aggregate_failures do
        expect(command).to have_exit_status(1)
        expect(command.stderr).to include("REFUSED: 1 lock(s) still live in file")
        expect(command.stderr).to include("workflow/**\ttest-agent")
        expect(command.stderr).to include("'alock switch-backend redis --discard-locks'")
        expect(bound_to).to eq("file")
      end
    end

    it "shows a record's control characters as escapes" do
      skip "no Redis on #{url}" unless redis_up
      file = Dir.glob(expand_path(".git/agent-locks/*.lock.md")).first
      File.write(file, Agent::Lock::Record.parse(File.read(file)).with(agent_id: "luke\e[2J").to_markdown)

      refused = agent_lock("switch-backend redis -u #{url}")
      discarded = agent_lock("switch-backend redis -u #{url} --discard-locks")

      aggregate_failures do
        expect(refused.stderr).to include('luke\x1b[2J')
        expect(discarded.stderr).to include('held by luke\x1b[2J')
        expect(refused.stderr + discarded.stderr).not_to include("\e")
      end
    end

    it "deletes them with --discard-locks and moves the marker" do
      skip "no Redis on #{url}" unless redis_up

      command = agent_lock("switch-backend redis -u #{url} --discard-locks")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.stderr).to include("DISCARDED workflow/**, held by test-agent")
        expect(bound_to).to eq("redis")
        expect(Dir.glob(expand_path(".git/agent-locks/*.lock.md"))).to be_empty
      end
    end

    it "deletes nothing when the Redis it was sent to does not answer" do
      command = agent_lock("switch-backend redis -u redis://127.0.0.1:1/0 --discard-locks")

      aggregate_failures do
        expect(command).to have_exit_status(2)
        expect(bound_to).to eq("file")
        expect(Dir.glob(expand_path(".git/agent-locks/*.lock.md")).size).to eq(1)
      end
    end
  end

  describe "from redis" do
    it "refuses while this checkout's locks are there, and moves once they are released" do
      skip "no Redis on #{url}" unless redis_up
      agent_lock("acquire workflow -u #{url}")

      refused = agent_lock("switch-backend filesystem")
      agent_lock("release workflow -u #{url}")
      switched = agent_lock("switch-backend filesystem")

      expect([refused.exit_status, switched.exit_status, bound_to]).to eq([1, 0, "file"])
    end

    # No boot id, so no lock records where its checkout is: the path and
    # the host still have to keep the guard up.
    it "still refuses on a platform that cannot read a boot id" do
      skip "no Redis on #{url}" unless redis_up
      Agent::Lock::Platform.current = Agent::Lock::Platform::Unknown.new
      agent_lock("acquire workflow -u #{url}")

      expect(agent_lock("switch-backend filesystem").exit_status).to eq(1)
    ensure
      Agent::Lock::Platform.current = nil
    end
  end

  describe "a Redis URL on a tree that is already on Redis" do
    it "says the URL was not used" do
      skip "no Redis on #{url}" unless redis_up
      agent_lock("acquire workflow -u #{url}")

      command = agent_lock("switch-backend redis -u #{url}")

      aggregate_failures do
        expect([command.exit_status, command.stdout.strip]).to eq([0, "ALREADY redis"])
        expect(command.stderr).to include("--redis-url was not used")
      end
    end
  end

  describe "a virgin tree" do
    it "is bound to the backend named" do
      command = agent_lock("switch-backend filesystem")

      expect([command.exit_status, command.stdout.strip, bound_to]).to eq([0, "SWITCHED to file", "file"])
    end
  end

  # What an older alock left behind: AGENT_LOCK_BACKEND written into the
  # marker as typed. Every command refuses such a tree, this one included
  # until now, so the marker had to be deleted by hand.
  describe "a marker that names no backend" do
    before do
      FileUtils.mkdir_p(File.dirname(marker))
      File.write(marker, "bogus\e[2J\n")
    end

    it "is still refused by every other command" do
      command = agent_lock("list")

      expect([command.exit_status, command.stderr]).to match([2, /unknown backend "bogus/])
    end

    it "is left for the file store, saying what the marker held" do
      command = agent_lock("switch-backend filesystem")

      aggregate_failures do
        expect([command.exit_status, command.stdout.strip, bound_to]).to eq([0, "SWITCHED to file", "file"])
        expect(command.stderr).to include('the marker named "bogus\x1b[2J", which is not a backend')
        expect(command.stderr).not_to include("\e")
      end
    end

    it "lets the next command take a lock" do
      agent_lock("switch-backend filesystem")

      expect(agent_lock("acquire docs")).to have_exit_status(0)
    end

    it "is left for redis as well" do
      skip "no Redis on #{url}" unless redis_up

      command = agent_lock("switch-backend redis -u #{url}")

      expect([command.exit_status, command.stdout.strip, bound_to]).to eq([0, "SWITCHED to redis", "redis"])
    end

    it "stays where it is when the Redis it was sent to does not answer" do
      command = agent_lock("switch-backend redis -u redis://127.0.0.1:1/0")

      expect([command.exit_status, bound_to]).to eq([2, "bogus\e[2J"])
    end
  end

  describe "arguments it refuses" do
    it "refuses a backend that is not one" do
      command = agent_lock("switch-backend carrier-pigeon")

      expect([command.exit_status, command.stderr]).to match([2, /unknown backend "carrier-pigeon"/])
    end

    it "refuses a Redis URL beside the file store" do
      command = agent_lock("switch-backend filesystem -u #{url}")

      expect([command.exit_status, command.stderr]).to match([2, /does not go with the file backend/])
    end

    it "refuses an empty Redis URL" do
      command = agent_lock("switch-backend redis -u ''")

      expect([command.exit_status, command.stderr]).to match([2, /--redis-url is empty/])
    end
  end

  # A laptop whose Redis was uninstalled, or a shared one that is gone: the
  # old store was built before anything else, so the command that exists to
  # move the marker raised, and the marker had to be deleted by hand.
  describe "a checkout bound to a Redis that no longer answers" do
    # A dead port, and a password to prove it is never printed.
    let(:gone) { "redis://luke:s3cret@127.0.0.1:1/15" }
    let(:masked) { "redis://***@127.0.0.1:1/15" }

    # The search keeps the first client that answered, for the whole process:
    # one left by an earlier example would answer for the dead port.
    before do
      Agent::Lock::Store::RedisStore.reset!
      FileUtils.mkdir_p(File.dirname(marker))
      File.write(marker, "redis\n")
      set_environment_variable("AGENT_LOCK_REDIS_URL", gone)
    end

    after { Agent::Lock::Store::RedisStore.reset! }

    it "is still refused without --discard-locks, which the error names as the way out" do
      command = run_as("alock", "switch-backend filesystem")

      aggregate_failures do
        expect([command.exit_status, command.stdout, bound_to]).to eq([2, "", "redis"])
        expect(command.stderr.lines.map(&:chomp)).to match(
          [/\AERROR: alock: cannot use Redis at #{Regexp.escape(masked)}: .+, so this checkout's locks there cannot/,
           "HINT: run 'alock switch-backend file --discard-locks'"]
        )
        expect(command.stderr).not_to include("s3cret")
      end
    end

    it "is left with --discard-locks, saying which Redis was not read" do
      command = agent_lock("switch-backend filesystem --discard-locks")

      aggregate_failures do
        expect([command.exit_status, command.stdout.strip, bound_to]).to eq([0, "SWITCHED redis -> file", "file"])
        expect(command.stderr).to match(/\Anote: cannot use Redis at #{Regexp.escape(masked)}: .+ were not deleted/)
        expect(command.stderr).not_to include("s3cret")
      end
    end

    it "lets the next command take a lock in the file store" do
      agent_lock("switch-backend filesystem --discard-locks")
      delete_environment_variable("AGENT_LOCK_REDIS_URL")

      command = agent_lock("acquire docs")

      expect([command.exit_status, Dir.glob(expand_path(".git/agent-locks/*.lock.md")).size]).to eq([0, 1])
    end

    it "is left when the Redis was looked for and not named, saying where" do
      delete_environment_variable("AGENT_LOCK_REDIS_URL")
      allow(Agent::Lock::Store::RedisStore).to receive(:candidate_urls).and_return([gone])

      command = agent_lock("switch-backend filesystem --discard-locks")

      aggregate_failures do
        expect([command.exit_status, bound_to]).to eq([0, "file"])
        expect(command.stderr).to include("note: no Redis answered on #{masked}")
        expect(command.stderr).not_to include("s3cret")
      end
    end

    it "stays where it is when it is sent to a Redis, since that one has to answer" do
      command = agent_lock("switch-backend redis --discard-locks")

      expect([command.exit_status, bound_to]).to eq([2, "redis"])
    end

    it "is told it is already on redis, and not to discard anything, when sent to one that answers" do
      skip "no Redis on #{url}" unless redis_up
      delete_environment_variable("AGENT_LOCK_REDIS_URL")
      allow(Agent::Lock::Store::RedisStore).to receive(:candidate_urls).and_return([gone])

      command = agent_lock("switch-backend redis -u #{url}")

      aggregate_failures do
        expect([command.exit_status, command.stdout.strip, bound_to]).to eq([0, "ALREADY redis", "redis"])
        expect(command.stderr).not_to include("--discard-locks")
      end
    end
  end

  # A dispatcher exports the variable for every agent it starts. Beside
  # `filesystem` it was taken for the target's URL and refused, so none of
  # those agents could run this command at all.
  describe "AGENT_LOCK_REDIS_URL beside filesystem" do
    let(:gone) { "redis://127.0.0.1:1/15" }

    it "is not a contradiction on a virgin tree" do
      set_environment_variable("AGENT_LOCK_REDIS_URL", gone)

      command = agent_lock("switch-backend filesystem")

      expect([command.exit_status, command.stdout.strip, bound_to]).to eq([0, "SWITCHED to file", "file"])
    end

    it "is not one on a tree that is already on file" do
      agent_lock("acquire workflow -s filesystem")
      set_environment_variable("AGENT_LOCK_REDIS_URL", gone)

      command = agent_lock("switch-backend filesystem")

      expect([command.exit_status, command.stdout.strip]).to eq([0, "ALREADY file"])
    end

    it "leaves a -u typed beside filesystem the contradiction it was" do
      set_environment_variable("AGENT_LOCK_REDIS_URL", gone)

      command = agent_lock("switch-backend filesystem -u #{url}")

      expect([command.exit_status, command.stderr]).to match([2, /does not go with the file backend/])
    end

    it "still names the Redis to switch to when the target is redis" do
      agent_lock("acquire workflow -s filesystem")
      agent_lock("release workflow -s filesystem")
      set_environment_variable("AGENT_LOCK_REDIS_URL", gone)

      command = agent_lock("switch-backend redis")

      expect([command.exit_status, command.stderr, bound_to]).to match([2, /cannot use Redis at #{gone}/, "file"])
    end

    # The search is sent to a dead port, so only the variable can reach the
    # Redis these locks are in.
    context "when it names the Redis being left" do
      before do
        skip "no Redis on #{url}" unless redis_up
        agent_lock("acquire workflow -u #{url}")
        Agent::Lock::Store::RedisStore.reset!
        allow(Agent::Lock::Store::RedisStore).to receive(:candidate_urls).and_return([gone])
        set_environment_variable("AGENT_LOCK_REDIS_URL", url)
      end

      after { Agent::Lock::Store::RedisStore.reset! }

      it "reaches the old store through it, and refuses while that holds locks" do
        command = agent_lock("switch-backend filesystem")

        aggregate_failures do
          expect([command.exit_status, bound_to]).to eq([1, "redis"])
          expect(command.stderr).to include("REFUSED: 1 lock(s) still live in redis")
        end
      end

      it "moves the tree once they are released" do
        agent_lock("release workflow")

        command = agent_lock("switch-backend filesystem")

        expect([command.exit_status, command.stdout.strip, bound_to]).to eq([0, "SWITCHED redis -> file", "file"])
      end

      it "deletes them with --discard-locks" do
        command = agent_lock("switch-backend filesystem --discard-locks")

        aggregate_failures do
          expect([command.exit_status, bound_to]).to eq([0, "file"])
          expect(command.stderr).to include("DISCARDED workflow/**, held by test-agent")
          expect(Redis.new(url: url).keys("*")).to be_empty
        end
      end
    end
  end

  # The same marker, met by any other command. It was refused with the name
  # and nothing more, though this command is the way out of it.
  describe "the error for a marker that names no backend" do
    before do
      FileUtils.mkdir_p(File.dirname(marker))
      File.write(marker, "bogus\e[2J\n")
    end

    it "says where the name was read, and names the command that gets past it" do
      command = run_as("alock", "list")

      aggregate_failures do
        expect(command).to have_exit_status(2)
        expect(command.stderr.lines.map(&:chomp)).to match(
          [%r{\AERROR: alock: unknown backend "bogus\\e\[2J" in .+/agent-locks/backend, expected file or redis},
           "HINT: run 'alock switch-backend file'"]
        )
        expect(command.stderr).not_to include("\e")
      end
    end

    it "offers the backend the caller asked for, when there is one" do
      command = run_as("alock", "list -s redis")

      expect([command.exit_status, command.stderr.lines.last]).to eq([2, "HINT: run 'alock switch-backend redis'\n"])
    end

    it "offers a command that works" do
      agent_lock("switch-backend file")

      expect(agent_lock("list")).to have_exit_status(0)
    end
  end
end
