# frozen_string_literal: true

# Redis only. The file store cannot answer these, and a checkout's backend
# marker must not send them there.
RSpec.describe Agent::Lock::CLI::Commands::Show do
  include_context "a CLI"

  let(:url) { RedisHelpers::TEST_REDIS_URL }

  before do
    skip "no Redis on #{url}" unless redis_reachable?(url)
    set_environment_variable("REDIS_URL", url)
    system("git", "-C", expand_path("."), "remote", "add", "origin",
           "git@github.com:kigster/laser-cutter.git", out: File::NULL, err: File::NULL)
    Redis.new(url: url).flushdb
  end

  after { Redis.new(url: url).flushdb if redis_reachable?(url) }

  it "tables the repositories in that Redis" do
    agent_lock("acquire workflow 'cutting' -u #{url}")

    command = agent_lock("show repos -u #{url}")
    major = Agent::Lock::VERSION.split(".").first

    aggregate_failures do
      expect(command).to have_exit_status(0)
      expect(command.stdout).to include("Namespace")
      expect(command.stdout).to include("alock-v#{major}-kigster/laser-cutter")
      expect(command.stdout).to include("Memory")
    end
  end

  it "tables one repository, including the command that breaks a lock" do
    agent_lock("acquire workflow 'cutting' -u #{url}")

    command = agent_lock("show repo kigster/laser-cutter -u #{url}")

    aggregate_failures do
      expect(command).to have_exit_status(0)
      expect(command.stdout).to include("workflow/**")
      expect(command.stdout).to include("test-agent")
      expect(command.stdout).to include("yes")
      expect(command.stdout).to include("break")
      expect(command.stdout).to include("workflow/**")
    end
  end

  it "shows a record's control characters as escapes, so the break line pastes as one command" do
    agent_lock("acquire workflow 'cutting' -u #{url}")
    redis = Redis.new(url: url)
    key = redis.keys("[[]alock-*").grep_v(/-mutex\z/).first
    record = Agent::Lock::Record.parse(redis.get(key))
    redis.set(key, record.with(branch: "main\nrm -rf ~", agent_id: "luke\e[31m").to_markdown)

    command = agent_lock("show repo kigster/laser-cutter -u #{url}")

    aggregate_failures do
      expect(command.stdout).to include("# 'main\\x0arm -rf ~'")
      expect(command.stdout).not_to include("\e[31m")
      expect(command.stdout.lines.grep(/rm/).size).to eq(1)
    end
  end

  describe "keys an older gem left under agent-lock:" do
    # @param count [Integer]
    # @return [String] what `show repos` warns once `count` such keys are planted
    def warning_for(count)
      count.times { |index| Redis.new(url: url).set("agent-lock:0f3a:lib-#{index}", "old") }
      agent_lock("show repos -u #{url}").stderr
    end

    it "says nothing of them when there are none" do
      expect(warning_for(0)).not_to include("agent-lock:")
    end

    it "speaks of one in the singular" do
      expect(warning_for(1)).to include("1 key under the old `agent-lock:` prefix is not read by this version " \
                                        "and blocks nobody. Delete it once its holder is done.")
    end

    it "speaks of two in the plural" do
      expect(warning_for(2)).to include("2 keys under the old `agent-lock:` prefix are not read by this version " \
                                        "and block nobody. Delete them once their holders are done.")
    end
  end

  it "reads the checkout it runs in when no repository is named" do
    agent_lock("acquire workflow 'cutting' -u #{url}")

    command = agent_lock("show repo -u #{url}")

    aggregate_failures do
      expect(command).to have_exit_status(0)
      expect(command.stdout).to include("workflow/**")
    end
  end

  it "names the checkout's repository when it holds nothing" do
    expect(agent_lock("show repo -u #{url}").stdout).to include("No locks for kigster/laser-cutter.")
  end

  # A password holding an unencoded `@` used to keep its tail in the name.
  it "prints no piece of a password from the checkout's remote" do
    system("git", "-C", expand_path("."), "remote", "set-url", "origin",
           "https://me:Zq9@Xv7@github.com/kigster/laser-cutter", out: File::NULL, err: File::NULL)
    empty = agent_lock("show repo -u #{url}").stdout
    agent_lock("acquire workflow 'cutting' -u #{url}")
    output = [empty, agent_lock("show repo -u #{url}").stdout, agent_lock("show repos -u #{url}").stdout].join

    aggregate_failures do
      expect(empty).to include("No locks for kigster/laser-cutter.")
      expect(output).not_to match(/zq9|xv7/i)
    end
  end

  context "when this checkout's locks are in the file store" do
    before do
      set_environment_variable("AGENT_LOCK_BACKEND", "file")
      agent_lock("acquire workflow 'cutting'")
    end

    it "says so when Redis holds no repository at all" do
      command = agent_lock("show repos -u #{url}")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.stdout).to include("No locks in Redis.")
        expect(command.stdout).to include("file store")
      end
    end

    it "says so when Redis holds nothing for this checkout's repository" do
      expect(agent_lock("show repo -u #{url}").stdout).to include("file store")
    end

    it "says nothing of it for another repository" do
      expect(agent_lock("show repo kigster/other -u #{url}").stdout).not_to include("file store")
    end
  end

  it "asks for owner/name in a checkout with no origin remote" do
    system("git", "-C", expand_path("."), "remote", "remove", "origin", out: File::NULL, err: File::NULL)

    command = agent_lock("show repo -u #{url}")

    aggregate_failures do
      expect(command).not_to have_exit_status(0)
      expect(command.stderr).to include("Pass it as owner/name")
    end
  end

  it "says when that repository holds nothing" do
    command = agent_lock("show repo kigster/laser-cutter -u #{url}")

    expect(command.stdout).to include("No locks for kigster/laser-cutter.")
  end

  it "refuses a repository that is not owner/name" do
    command = agent_lock("show repo laser-cutter -u #{url}")

    aggregate_failures do
      expect(command).to have_exit_status(2)
      expect(command.stderr).to include("owner/name")
    end
  end

  it "exits 2 when that Redis does not answer, and does not read the file store" do
    command = agent_lock("show repos -u redis://127.0.0.1:1/15")

    aggregate_failures do
      expect(command).to have_exit_status(2)
      expect(command.stderr).to include("cannot use Redis")
    end
  end
end
