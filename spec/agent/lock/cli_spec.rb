# frozen_string_literal: true

# The CLI end to end, in this process. Every exit code here is the one a shell
# would see, which is the half of a CLI's contract that is easiest to break and
# hardest to notice.
RSpec.describe Agent::Lock::CLI do
  include_context "a CLI"

  # A lock written straight into the store, for the states one CLI session
  # cannot reach inside an example: a holder that crashed, or one that has
  # been quiet for hours. The holder evidence is this process's, so the
  # holder is alive unless the status says otherwise.
  #
  # @param scope [String]
  # @param agent [String] the holder's id
  # @param status [String] Record::ACTIVE or Record::ORPHANED
  # @param age [Integer] seconds since the lock was taken, and last touched
  # @return [Agent::Lock::Record]
  def plant(scope, agent:, status: Agent::Lock::Record::ACTIVE, age: 0)
    cd(".") do
      tree = Agent::Lock::Tree.for
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => agent })
      record = Agent::Lock::Record.build(
        scope: Agent::Lock::Scope.parse(scope, tree: tree), tree: tree, identity: identity, intent: "planted"
      )
      record = record.note("got halfway") if status == Agent::Lock::Record::ORPHANED
      taken = (Time.now.utc - age).iso8601
      record.with(status: status, created_at: taken, updated_at: taken).tap do |planted|
        Agent::Lock::Store.for(tree).create(planted)
      end
    end
  end

  describe "acquire" do
    # A service that names itself is otherwise taken for a child of the
    # session that started it, which that session's lock would not block.
    it "refuses a holder with an empty AGENT_PARENT_ID the scope its own session holds" do
      set_environment_variable("CLAUDE_SESSION_ID", "01Tms9skZQfGQs4y")
      delete_environment_variable("AGENT_ID")
      agent_lock("acquire workflow 'rewriting the installer'")
      set_environment_variable("AGENT_ID", "svc")
      inferred = agent_lock("acquire workflow/lib/a.rb")
      set_environment_variable("AGENT_PARENT_ID", "")

      expect([inferred.exit_status, agent_lock("acquire workflow/lib/cli.rb").exit_status]).to eq([0, 1])
    end

    it "claims a scope and exits 0" do
      command = agent_lock("acquire workflow 'rewriting the installer'")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.output).to include("ACQUIRED workflow/**")
      end
    end

    it "refuses another session's scope with exit 1, and says what they are doing" do
      agent_lock("acquire workflow 'rewriting the installer'")
      set_environment_variable("AGENT_ID", "somebody-else")

      command = agent_lock("acquire workflow/lib/cli.rb")

      aggregate_failures do
        expect(command).to have_exit_status(1)
        expect(command.output).to include("REFUSED")
        expect(command.output).to include("intent: rewriting the installer")
      end
    end

    # Records are keyed by tree and scope, so the child's lock would have to
    # be the parent's own record. Refusing is the only answer that fails
    # closed, and the child needs telling what to do instead.
    it "refuses a sub-agent its parent's whole claim, and tells it to narrow" do
      set_environment_variable("AGENT_ID", "boss-agent")
      agent_lock("acquire workflow 'fanning out'")
      set_environment_variable("AGENT_ID", "kid-agent")
      set_environment_variable("AGENT_PARENT_ID", "boss-agent")

      command = agent_lock("acquire workflow")

      aggregate_failures do
        expect(command).to have_exit_status(1)
        expect(command.stderr).to include(
          "REFUSED: workflow/** is your parent's (boss-agent) whole claim; claim a narrower scope inside it"
        )
        expect(command.stdout).to be_empty
      end
    end
  end

  # A sub-agent cannot be told apart from its parent by anything but the
  # AGENT_ID it was given, so it needs a way to see what it will be taken for
  # before its first lock goes down under the wrong name.
  describe "whoami" do
    before do
      delete_environment_variable("AGENT_PARENT_ID")
      delete_environment_variable("CLAUDE_SESSION_ID")
    end

    let(:session_id) { Agent::Lock::Identity.new(env: {}).id }

    it "takes an empty AGENT_PARENT_ID for no parent at all" do
      set_environment_variable("AGENT_ID", "svc")
      set_environment_variable("AGENT_PARENT_ID", "")

      expect(agent_lock("whoami").stdout).to match(/^parent: none  \(AGENT_PARENT_ID is set and empty\)$/)
      expect(JSON.parse(agent_lock("whoami --json").stdout)).to include("parent_id" => nil, "parent_source" => "none")
    end

    it "says who this is, who its parent is, and where each came from" do
      set_environment_variable("AGENT_ID", "kid-agent")
      set_environment_variable("AGENT_PARENT_ID", "boss-agent")

      command = agent_lock("whoami")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.stdout).to match(/^id:\s+kid-agent\s+\(from AGENT_ID\)$/)
        expect(command.stdout).to match(/^parent:\s+boss-agent\s+\(from AGENT_PARENT_ID\)$/)
      end
    end

    it "names the session as the parent it inferred" do
      set_environment_variable("AGENT_ID", "kid-agent")

      command = agent_lock("whoami")

      expect(command.stdout).to match(/^parent:\s+#{Regexp.escape(session_id)}\s+\(inferred/)
    end

    it "answers in JSON for whoever is parsing it" do
      set_environment_variable("AGENT_ID", "kid-agent")

      parsed = JSON.parse(agent_lock("whoami --json").stdout)

      expect(parsed).to eq(
        "id" => "kid-agent", "source" => "explicit", "parent_id" => session_id, "parent_source" => "inferred"
      )
    end

    # The failure this whole command exists for: every sub-agent of one
    # session, unnamed, resolves to this same id and none can block another.
    it "warns a session with no name of its own that its sub-agents share it" do
      delete_environment_variable("AGENT_ID")

      command = agent_lock("whoami")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.stdout).to match(/^id:\s+#{Regexp.escape(session_id)}\s+\(from the process fingerprint\)$/)
        expect(command.stdout).to match(/^parent:\s+none$/)
        expect(command.stderr).to include("AGENT_ID=<name> agent-lock")
      end
    end
  end

  describe "release" do
    it "releases what this session took, in a separate invocation" do
      agent_lock("acquire workflow 'one'")

      command = agent_lock("release workflow")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.output).to include("RELEASED workflow/**")
      end
    end
  end

  describe "check" do
    it "exits 0 and says free when nothing holds it" do
      command = agent_lock("check workflow")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.output).to include("FREE")
      end
    end

    it "exits 1 when something does" do
      agent_lock("acquire workflow 'one'")
      set_environment_variable("AGENT_ID", "somebody-else")

      expect(agent_lock("check workflow/lib/cli.rb")).to have_exit_status(1)
    end

    it "answers in JSON for whoever is parsing it" do
      agent_lock("acquire workflow 'one'")
      set_environment_variable("AGENT_ID", "somebody-else")

      command = agent_lock("check workflow --json")
      parsed = JSON.parse(command.output)

      expect(parsed.first).to include("scope" => "workflow/**", "intent" => "one", "stale" => false)
    end

    # The one refused is the one who needs to know the holder has gone
    # quiet: it is the difference between waiting and asking a human.
    it "tags a claim nobody has touched in hours STALE" do
      plant("workflow/**", agent: "slow-agent", age: 3 * 3600)

      command = agent_lock("check workflow/lib/cli.rb")

      aggregate_failures do
        expect(command).to have_exit_status(1)
        expect(command.stderr).to match(%r{^HELD  workflow/\*\*  by slow-agent .*STALE$})
        expect(command.stderr).to include("agent-lock break")
      end
    end

    it "tells the holder that a scope is theirs rather than that it is free" do
      agent_lock("acquire workflow 'one'")

      command = agent_lock("check workflow/lib/cli.rb")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.output).to include("YOURS workflow/**")
      end
    end

    # `acquire` on that scope would write a new lock, so YOURS was a claim
    # over files the holder had never taken.
    it "says free, not yours, for a scope wider than the lock the asker holds" do
      agent_lock("acquire workflow/lib/cli.rb 'one file'")

      command = agent_lock("check 'workflow/**'")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.output).to include("FREE workflow/**")
        expect(command.output).not_to include("YOURS")
      end
    end

    it "prints an empty JSON array for a scope wider than the lock the asker holds" do
      agent_lock("acquire workflow/lib/cli.rb 'one file'")

      command = agent_lock("check 'workflow/**' --json")

      expect(JSON.parse(command.output)).to eq([])
    end
  end

  describe "list, mine and release-all" do
    it "lists what is held, and drops it" do
      agent_lock("acquire workflow 'one'")
      agent_lock("acquire docs 'two'")

      listing = agent_lock("list").output

      aggregate_failures do
        expect(listing).to include("Namespace")
        expect(listing).to include("Holder")
        expect(listing).to include("Scope")
        expect(listing).to include("Status")
        expect(listing).to include("Held")
        expect(listing).to include("workflow/**")
        expect(listing).to include("docs/**")
        expect(listing).not_to include("one")
        expect(agent_lock("mine").output).to include("workflow/**")
        expect(agent_lock("release-all").output).to include("Released 2 locks.")
        expect(agent_lock("list").output).to include("No locks held")
      end
    end

    # An orphan is a note left for whoever comes next, not a claim: it blocks
    # nobody. Counting it as held told a reader the tree was busier than it
    # was, and gave them no way to tell which locks were real.
    it "counts only live claims as held, and lists interrupted work on its own" do
      agent_lock("acquire workflow 'one'")
      plant("docs/**", agent: "crashed-agent", status: Agent::Lock::Record::ORPHANED)

      command = agent_lock("list")

      aggregate_failures do
        expect(command.stdout).to include("workflow/**")
        expect(command.stdout).to match(%r{docs/\*\*.*interrupted})
        expect(command.stdout).not_to include("got halfway")
        expect(command.stderr).to include("agent-lock resume 'docs/**'")
        expect(command.stderr).to include("agent-lock break 'docs/**'")
      end
    end

    # An agent harness reads both streams through one pipe, where STDOUT is
    # block-buffered and STDERR is not. Unflushed, every hint arrives before
    # the listing it belongs to. Only a real process has the buffering.
    it "prints each hint after the record it is about, even down one pipe" do
      plant("docs/**", agent: "crashed-agent", status: Agent::Lock::Record::ORPHANED)
      root = File.expand_path("../../..", __dir__)

      output, = Open3.capture2e(
        { "AGENT_ID" => "test-agent" },
        RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "exe", "alock"), "list",
        chdir: expand_path(".")
      )

      expect(output.index("docs/**")).to be < output.index("alock resume 'docs/**'")
    end

    it "lists interrupted work in the table, with its status" do
      plant("docs/**", agent: "crashed-agent", status: Agent::Lock::Record::ORPHANED)

      command = agent_lock("list")

      aggregate_failures do
        expect(command.stdout).to include("interrupted")
        expect(command.stdout).not_to include("No locks held")
      end
    end

    it "tags a live claim nobody has touched in hours STALE, and a fresh one not" do
      agent_lock("acquire workflow 'one'")
      plant("docs/**", agent: "slow-agent", age: 3 * 3600)

      lines = agent_lock("list").stdout.lines

      aggregate_failures do
        expect(lines.find { |line| line.include?("docs/**") }).to include("stale")
        expect(lines.find { |line| line.include?("workflow/**") }).to include("active")
      end
    end

    # A notice, not the listing: on STDERR, as `show`'s file-store hint and
    # `list`'s own `store:` line are, so STDOUT pipes the table alone.
    it "says on STDERR that a file-store listing is not what show reads" do
      set_environment_variable("AGENT_LOCK_BACKEND", "file")
      agent_lock("acquire workflow 'one'")

      command = agent_lock("list")

      aggregate_failures do
        expect(command.stderr).to include("file store: agent-lock show reads Redis, not these locks")
        expect(command.stdout).not_to include("file store")
        expect(command.stdout).to include("workflow/**")
      end
    end

    it "prints progress notes on their own row only when asked" do
      agent_lock("acquire workflow 'one'")
      agent_lock("note workflow 'halfway there'")

      plain = agent_lock("list").stdout
      noted = agent_lock("list --notes").stdout

      aggregate_failures do
        expect(plain).not_to include("halfway there")
        expect(plain).not_to include("Progress")
        expect(noted.index("workflow/**")).to be < noted.index("halfway there")
        expect(noted).not_to include("## Progress")
      end
    end

    it "leaves out a lock that belongs to another repository" do
      agent_lock("acquire workflow 'one'")
      cd(".") do
        tree = Agent::Lock::Tree.for
        store = Agent::Lock::Store.for(tree)
        foreign = store.all.first.with(id: "other-deadbeef", scope: "other/**", repo: "github.com/other/repo")
        store.create(foreign)
      end

      listing = agent_lock("list").stdout
      parsed = JSON.parse(agent_lock("list --json").stdout)

      aggregate_failures do
        expect(listing).to include("workflow/**")
        expect(listing).not_to include("other/**")
        expect(parsed.map { |record| record["scope"] }).not_to include("other/**")
      end
    end

    it "says in JSON which records are stale, beside which are interrupted" do
      agent_lock("acquire workflow 'one'")
      plant("docs/**", agent: "slow-agent", age: 3 * 3600)
      plant("notes/**", agent: "crashed-agent", status: Agent::Lock::Record::ORPHANED)

      parsed = JSON.parse(agent_lock("list --json").stdout).to_h { |record| [record["scope"], record] }

      aggregate_failures do
        expect(parsed["workflow/**"]).to include("stale" => false, "status" => "active")
        expect(parsed["docs/**"]).to include("stale" => true, "status" => "active")
        expect(parsed["notes/**"]).to include("stale" => false, "status" => "orphaned")
      end
    end

    it "tags the stale ones among this session's own" do
      plant("workflow/**", agent: "test-agent", age: 3 * 3600)

      expect(agent_lock("mine").stdout).to match(%r{^workflow/\*\*\ttest-agent\t.*\tSTALE$})
    end
  end

  # The README sends people to `list` to see which store they are on, and a
  # REDIS_URL that does not answer falls back to another Redis without a
  # word, so `list` is where that has to show.
  describe "the store list names" do
    # @return [String] what the store this example's commands run on calls itself
    def described
      cd(".") { Agent::Lock::Store.for(Agent::Lock::Tree.for).describe }
    end

    it "names the store on STDERR, and leaves STDOUT the listing alone" do
      agent_lock("acquire workflow 'one'")

      command = agent_lock("list")

      aggregate_failures do
        expect(command.stderr.lines(chomp: true)).to include("store: #{described}")
        expect(command.stdout).to include("workflow/**")
        expect(command.stdout).not_to include(described)
      end
    end

    # An empty listing is the one that most needs it: nothing held here, or
    # the wrong store, look the same without the name.
    it "names the store when nothing is held" do
      command = agent_lock("list")

      expect([command.stdout, command.stderr]).to eq(["No locks held.\n", "store: #{described}\n"])
    end

    it "keeps --json a bare array on STDOUT, and names the store on STDERR" do
      agent_lock("acquire workflow 'one'")

      command = agent_lock("list --json")

      aggregate_failures do
        expect(JSON.parse(command.stdout)).to match([a_hash_including("scope" => "workflow/**")])
        expect(command.stderr.lines(chomp: true)).to include("store: #{described}")
      end
    end

    it "names a file store by the directory its locks are in" do
      set_environment_variable("AGENT_LOCK_BACKEND", "file")

      expect(agent_lock("list").stderr).to match(%r{^store: .*/\.git/agent-locks$})
    end

    # Pinned to Redis whatever AGENT_LOCK_TEST_BACKEND says, and flushed
    # here, since the per-example flush only runs on the Redis backend.
    context "with a Redis whose URL carries a password" do
      let(:url) { RedisHelpers::TEST_REDIS_URL }
      # A Redis with no password set takes any password for `default`, so
      # this URL answers on the same database the suite owns.
      let(:secret_url) { url.sub("redis://", "redis://default:s3cretpw@") }

      before do
        skip "no Redis on #{url}" unless redis_reachable?(url)
        delete_environment_variable("AGENT_LOCK_BACKEND")
        delete_environment_variable("AGENT_LOCK_REDIS_URL")
        set_environment_variable("REDIS_URL", url)
      end

      after { Redis.new(url: url).flushdb if redis_reachable?(url) }

      it "names the Redis and its namespace, and never prints the password" do
        agent_lock("acquire workflow 'one' -u #{secret_url}")

        outputs = ["list", "list --json"].map { |line| agent_lock("#{line} -u #{secret_url}") }

        aggregate_failures do
          expect(outputs.map(&:stderr)).to all(start_with("store: redis redis://***@127.0.0.1:6379/15 ([alock-v"))
          expect(outputs.map(&:output)).to all(satisfy { |text| !text.include?("s3cretpw") })
        end
      end
    end
  end

  describe "break" do
    it "takes a live lock, loudly" do
      agent_lock("acquire workflow 'one'")
      set_environment_variable("AGENT_ID", "somebody-else")

      command = agent_lock("break workflow")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.output).to include("BREAKING workflow/**")
      end
    end
  end

  describe "resume" do
    # An orphan blocks nobody, so a claim taken while it sat there is live,
    # and the work that was interrupted has to wait for it.
    it "refuses, and names who claimed an overlapping scope while the work was interrupted" do
      plant("workflow/**", agent: "crashed-agent", status: Agent::Lock::Record::ORPHANED)
      set_environment_variable("AGENT_ID", "somebody-else")
      agent_lock("acquire workflow/lib 'meanwhile'")
      set_environment_variable("AGENT_ID", "crashed-agent-again")

      command = agent_lock("resume workflow")

      aggregate_failures do
        expect(command).to have_exit_status(1)
        expect(command.stderr).to include("REFUSED, somebody claimed it while it was interrupted")
        expect(command.stderr).to match(%r{^HELD  workflow/lib/\*\*  by somebody-else})
      end
    end
  end

  # A hint is only worth printing if it can be pasted back. `agent-lock` said
  # to somebody who typed `alock` may not be on their PATH at all, or may be a
  # different program of the same name that shadows this one.
  describe "the name it was run as" do
    it "puts it in the hints it prints" do
      plant("workflow/**", agent: "crashed-agent", status: Agent::Lock::Record::ORPHANED)

      command = run_as("alock", "acquire workflow")

      aggregate_failures do
        expect(command).to have_exit_status(1)
        expect(command.stderr).to include("alock resume 'workflow/**'")
        expect(command.stderr).not_to include("agent-lock")
      end
    end

    it "puts it in front of an error" do
      set_environment_variable("AGENT_LOCK_BACKEND", "carrier-pigeon")

      command = run_as("alock", "list")

      aggregate_failures do
        expect(command).to have_exit_status(2)
        expect(command.stderr).to start_with("ERROR: alock: unknown backend")
      end
    end

    it "is agent-lock when nobody says otherwise" do
      set_environment_variable("AGENT_LOCK_BACKEND", "carrier-pigeon")

      expect(agent_lock("list").stderr).to start_with("ERROR: agent-lock: unknown backend")
    end

    # Everything above builds the Launcher by hand. This is the one line that
    # production runs, and the only way to test it is to start the file.
    it "comes from the executable the process was started through" do
      root = File.expand_path("../../..", __dir__)
      _out, err, status = Open3.capture3(
        { "AGENT_LOCK_BACKEND" => "carrier-pigeon" },
        RbConfig.ruby, "-I", File.join(root, "lib"), File.join(root, "exe", "alock"), "list",
        chdir: expand_path(".")
      )

      aggregate_failures do
        expect(status.exitstatus).to eq(2)
        expect(err).to start_with("ERROR: alock: unknown backend")
      end
    end
  end

  describe "skills" do
    let(:into) { expand_path("installed-skills") }

    it "names every skill install puts on disk in its help" do
      command = agent_lock("skills install --help")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        Agent::Lock::Skill.bundled.each { |name| expect(command.output).to include(name) }
      end
    end

    it "says where the bundled skill is, so a harness can link it instead" do
      command = agent_lock("skills path")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(File).to exist(File.join(command.stdout.strip, "SKILL.md"))
      end
    end

    it "installs the skill into a skills directory" do
      command = agent_lock("skills install --into #{into}")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(command.stdout).to include("INSTALLED #{File.join(into, "agent-lock")}")
        expect(File).to exist(File.join(into, "agent-lock", "SKILL.md"))
      end
    end

    it "says a second install changed nothing" do
      agent_lock("skills install --into #{into}")

      expect(agent_lock("skills install --into #{into}").stdout).to include("UP TO DATE")
    end

    it "refuses to overwrite a copy that differs, and says how to" do
      FileUtils.mkdir_p(File.join(into, "agent-lock"))
      File.write(File.join(into, "agent-lock", "SKILL.md"), "edited\n")

      command = agent_lock("skills install --into #{into}")

      aggregate_failures do
        expect(command).to have_exit_status(1)
        expect(command.stderr).to include("--overwrite")
      end
    end
  end

  # The registry is built per launcher, which is the part that broke: the
  # completion command is handed the registry it is registered into, so a
  # registry that never received the commands emits a script that knows none.
  describe "completion" do
    %w[bash zsh].each do |shell|
      it "emits a #{shell} script naming this program and every command" do
        command = agent_lock("completion #{shell}")

        aggregate_failures do
          expect(command).to have_exit_status(0)
          expect(command.output).to include("alock")
          Agent::Lock::CLI::COMMANDS.each_key do |name|
            expect(command.output).to include(name)
          end
        end
      end
    end

    it "writes through the launcher rather than to the process's own stdout" do
      expect(agent_lock("completion zsh").output).to include("#compdef alock")
    end

    it "refuses a shell it cannot emit for" do
      expect(agent_lock("completion fish")).not_to have_exit_status(0)
    end

    it "describes itself in the command list" do
      expect(agent_lock("--help").output).to match(/^  completion\s+Print a bash or zsh completion script/)
    end

    # dry-cli prefixes each example with $PROGRAM_NAME, which under the test
    # runner is `rspec`, so only what follows it is ours to assert on.
    it "shows each install example once, naming the program" do
      examples = agent_lock("completion --help").output.lines.grep(/completion (bash|zsh)/)

      expect(examples.map { |line| line.strip.sub(/\A\S+ /, "") }).to eq(
        [
          'completion bash > "$(brew --prefix)/etc/bash_completion.d/alock"',
          'completion zsh  > "${fpath[1]}/_alock"'
        ]
      )
    end
  end

  # `--dir` picks the checkout, so only commands that touch a lock store offer it.
  describe "the --dir option" do
    %w[acquire release check list mine release-all break note resume].each do |verb|
      it "is offered by #{verb}" do
        expect(agent_lock("#{verb} --help").output).to include("--dir=VALUE")
      end
    end

    ["version", "whoami", "skills path", "skills install", "show repos", "show repo"].each do |verb|
      it "is not offered by #{verb}, which never reads a checkout" do
        expect(agent_lock("#{verb} --help").output).not_to include("--dir")
      end
    end
  end

  describe "flags named for what they do" do
    it "offers --allow-wide on acquire, and no --force anywhere" do
      aggregate_failures do
        expect(agent_lock("acquire --help").output).to include("--[no-]allow-wide")
        expect(agent_lock("acquire --help").output).not_to include("-force")
        expect(agent_lock("skills install --help").output).to include("--[no-]overwrite")
        expect(agent_lock("skills install --help").output).not_to include("-force")
      end
    end
  end

  describe "the things a CLI gets wrong" do
    # dry-cli calls `exit` directly for help, which would take the whole suite
    # down if the Launcher did not catch it.
    it "prints help without taking the process down with it" do
      output = agent_lock("--help").output

      aggregate_failures do
        expect(output).to include("Agent/Lock — Distributed Advisory Locker")
        expect(output).to include("Version #{Agent::Lock::VERSION}")
        expect(output).to include("Advisory locks for AI coding agents")
        expect(output).to match(/^  acquire\s+Claim a path or glob/)
        expect(output.lines.map { |line| line.chomp.gsub(/\e\[[\d;]*m/, "").length }.max)
          .to be <= Agent::Lock::CLI::HELP_WIDTH
      end
    end

    it "closes the help's title box whatever the version's length" do
      # Colour codes are stripped before measuring: Pastel colours the middle
      # line in a terminal and not in CI, and the box must close in both.
      box = described_class.title_box("4.10.0").lines.map { |line| line.chomp.gsub(/\e\[[\d;]*m/, "") }

      expect(box.map(&:length).uniq).to eq([box.first.length])
      expect(box[1]).to include("Version 4.10.0")
    end

    it "prints a command's own usage with its arguments" do
      expect(agent_lock("acquire --help").output).to match(/^  \S+ acquire SCOPE \[INTENT\] \[OPTIONS\]$/)
    end

    it "refuses a command nobody implements" do
      expect(agent_lock("frobnicate")).not_to have_exit_status(0)
    end

    it "prints its version" do
      expect(agent_lock("version").output.strip).to eq(Agent::Lock::VERSION)
    end
  end
end
