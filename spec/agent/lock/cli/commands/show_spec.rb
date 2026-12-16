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

  # Two databases, so reading the wrong one is visible. REDIS_URL names the
  # first, which is the Redis every verb finds in a checkout recorded for
  # redis; the second is only ever named.
  context "when no Redis is named" do
    let(:other_url) { RedisHelpers::SECOND_TEST_REDIS_URL }

    before do
      skip "no Redis on #{other_url}" unless redis_reachable?(other_url)
      Redis.new(url: other_url).flushdb
      set_environment_variable("AGENT_LOCK_BACKEND", "redis")
      agent_lock("acquire workflow 'cutting'")
      agent_lock("acquire docs 'writing' -u #{other_url}")
    end

    after { Redis.new(url: other_url).flushdb if redis_reachable?(other_url) }

    it "reads the Redis this checkout's locks are in, as list does" do
      command = agent_lock("show repo")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.stdout).to include("workflow/**")
        expect(command.stdout).not_to include("docs/**")
        expect(agent_lock("list").stdout).to include("workflow/**")
      end
    end

    it "reads AGENT_LOCK_REDIS_URL over it" do
      set_environment_variable("AGENT_LOCK_REDIS_URL", other_url)

      output = agent_lock("show repo").stdout

      expect([output.include?("docs/**"), output.include?("workflow/**")]).to eq([true, false])
    end

    it "reads -u over both" do
      set_environment_variable("AGENT_LOCK_REDIS_URL", url)

      output = agent_lock("show repo -u #{other_url}").stdout

      expect([output.include?("docs/**"), output.include?("workflow/**")]).to eq([true, false])
    end
  end

  it "searches REDIS_URL, and binds nothing, in a checkout where no lock was ever taken" do
    command = agent_lock("show repos")

    aggregate_failures do
      expect(command).to have_exit_status(0)
      expect(command.stdout).to include("No locks in Redis.")
      expect(Agent::Lock::Store.recorded(Agent::Lock::Tree.for(expand_path(".")))).to be_nil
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

    it "says so on STDERR when Redis holds no repository at all" do
      command = agent_lock("show repos -u #{url}")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.stdout.strip).to eq("No locks in Redis.")
        expect(command.stderr).to include("This checkout's locks are in the file store.")
      end
    end

    it "says so when Redis holds nothing for this checkout's repository" do
      expect(agent_lock("show repo -u #{url}").stderr).to include("file store")
    end

    # A clone bound to Redis holds a lock on the same repository: the
    # table has a row, and the note still says where this checkout's are.
    it "says so beside a table that has rows, keeping the table alone on STDOUT" do
      Dir.mktmpdir("clone") do |clone|
        system("git", "init", "-q", "-b", "main", clone, out: File::NULL, err: File::NULL)
        system("git", "-C", clone, "remote", "add", "origin", "git@github.com:kigster/laser-cutter.git",
               out: File::NULL, err: File::NULL)
        tree = Agent::Lock::Tree.for(clone)
        identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "clone-agent" })
        Agent::Lock::Store::RedisStore.at(tree, url).create(
          Agent::Lock::Record.build(scope: Agent::Lock::Scope.parse(".", tree: tree), tree: tree,
                                    identity: identity, intent: "in the clone")
        )
      end

      command = agent_lock("show repo -u #{url}")

      aggregate_failures do
        expect(command.stdout).to include("clone-agent")
        expect(command.stdout).not_to include("file store")
        expect(command.stderr).to include("This checkout's locks are in the file store.")
      end
    end

    it "says nothing of it for another repository" do
      command = agent_lock("show repo kigster/other -u #{url}")

      expect(command.stdout + command.stderr).not_to include("file store")
    end

    it "refuses, with no Redis named, and names the command that lists them" do
      %w[repos repo].each do |subcommand|
        command = agent_lock("show #{subcommand}")

        aggregate_failures do
          expect(command).to have_exit_status(2)
          expect(command.stdout).to be_empty
          expect(command.stderr).to include("this checkout's locks are in the file store, and `show` reads only Redis")
          expect(command.stderr).to include("HINT: run 'agent-lock list'")
        end
      end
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
