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
  end

  describe "a virgin tree" do
    it "is bound to the backend named" do
      command = agent_lock("switch-backend filesystem")

      expect([command.exit_status, command.stdout.strip, bound_to]).to eq([0, "SWITCHED to file", "file"])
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
end
