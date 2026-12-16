# frozen_string_literal: true

# `chflags` can refuse. A file somebody else owns, a filesystem that does not
# carry the flag, or no macOS at all: in every case the lock must record what
# is actually frozen rather than what it hoped to freeze.
RSpec.describe Agent::Lock::Freeze, type: :checkout do
  subject(:luke) { manager_for("luke-backend") }

  before { allow(described_class).to receive(:supported?).and_return(true) }

  # The real thing shells out. What matters here is what the gem does with the
  # answer, so the answer is the thing under control.
  def chflags_refusing(*paths)
    allow(described_class).to receive(:run) do |_flag, given|
      given.none? { |path| paths.any? { |refused| path.end_with?(refused) } }
    end
  end

  it "records the files it actually froze, not the ones it tried" do
    chflags_refusing("workflow/lib/cli.rb")
    File.write(File.join(checkout, "workflow", "lib", "other.rb"), "# stub\n")

    result = luke.acquire("workflow/**", enforce: true)

    aggregate_failures do
      expect(result.record.frozen_paths).to eq(["workflow/lib/other.rb"])
      expect(result.message).to include("could not freeze 1 of 2")
    end
  end

  it "says nothing about a shortfall when there is none" do
    allow(described_class).to receive(:run).and_return(true)

    expect(luke.acquire("workflow/**", enforce: true).message).to be_nil
  end

  it "thaws every path it recorded when the lock goes back" do
    allow(described_class).to receive(:run).and_return(true)
    luke.acquire("workflow/**", enforce: true)

    expect(described_class).to receive(:run).with("nouchg", array_including(/other|cli/))

    luke.release("workflow/**")
  end

  describe "when the freeze cannot happen at all" do
    it "refuses off macOS rather than pretending" do
      allow(described_class).to receive(:supported?).and_return(false)

      expect { luke.acquire("workflow/**", enforce: true) }
        .to raise_error(described_class::TooBroad, /needs macOS/)
    end

    # The claim is taken before anything is flagged, so a freeze that cannot
    # happen must not leave the lock behind either.
    it "leaves no lock behind" do
      allow(described_class).to receive(:supported?).and_return(false)
      suppress(described_class::TooBroad) { luke.acquire("workflow/**", enforce: true) }

      expect(luke.list.records).to be_empty
    end

    # A thaw acts only where the lock's directory is known for certain, so
    # files frozen without that would never be thawed.
    it "refuses where the checkout's identity cannot be read" do
      Agent::Lock::Platform.current = Agent::Lock::Platform::Unknown.new

      aggregate_failures do
        expect { luke.acquire("workflow/**", enforce: true) }
          .to raise_error(described_class::Unthawable, /cannot read them/)
        expect(luke.list.records).to be_empty
      end
    ensure
      Agent::Lock::Platform.current = nil
    end

    it "refuses a freeze wide enough to be a mistake" do
      stub_const("#{described_class}::LIMIT", 1)
      allow(described_class).to receive(:run).and_return(true)
      File.write(File.join(checkout, "workflow", "lib", "other.rb"), "# stub\n")

      expect { luke.acquire("workflow/**", enforce: true) }
        .to raise_error(described_class::TooBroad, /wider than a freeze should be/)
    end

    it "freezes past the limit when the caller allowed it wide" do
      stub_const("#{described_class}::LIMIT", 1)
      allow(described_class).to receive(:run).and_return(true)
      File.write(File.join(checkout, "workflow", "lib", "other.rb"), "# stub\n")

      result = luke.acquire("workflow/**", enforce: true, wide: true)

      expect(result.record.frozen_paths).to contain_exactly("workflow/lib/cli.rb", "workflow/lib/other.rb")
    end
  end

  # `.env` and credential keys are the files `--enforce` is most likely to be
  # pointed at, and a glob that skips dot entries left them writable while
  # the command reported the scope frozen.
  describe "dotfiles" do
    def touch(*relative)
      relative.each do |rel|
        path = File.join(checkout, rel)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "# stub\n")
      end
    end

    def matches(pattern, root: checkout)
      tree = Agent::Lock::Tree.for(root)
      described_class.matches(Agent::Lock::Scope.parse(pattern, tree: tree), tree)
    end

    # `git commit` hands its hooks GIT_DIR, and `-C` does not outrank it: run
    # from a pre-commit hook, this would commit to the repository being
    # committed to, not to the temp checkout.
    def git(*)
      own = { "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil }
      system(own, "git", "-C", checkout, *, out: File::NULL, err: File::NULL)
    end

    it "matches a dotfile directly in the scope" do
      touch("conf/app.yml", "conf/.env")

      expect(matches("conf")).to eq(["conf/.env", "conf/app.yml"])
    end

    it "matches a dotfile under a single-level glob" do
      touch("conf/app.yml", "conf/.env")

      expect(matches("conf/*")).to eq(["conf/.env", "conf/app.yml"])
    end

    it "walks down into a nested dot-directory" do
      touch("conf/.secrets/keys/.master.key", "conf/.secrets/production.key")

      expect(matches("conf/**")).to eq(["conf/.secrets/keys/.master.key", "conf/.secrets/production.key"])
    end

    it "matches a single-file scope naming a dotfile" do
      touch("conf/.env", "conf/app.yml")

      expect(matches("conf/.env")).to eq(["conf/.env"])
    end

    # `.gitignore` and `.github` only start like `.git`; they are content.
    it "takes the dotfiles of the whole tree and nothing inside .git" do
      touch(".gitignore", ".github/workflows/main.yml")

      expect(matches("**")).to eq([".github/workflows/main.yml", ".gitignore", "workflow/lib/cli.rb"])
    end

    it "never matches .git, even for a scope that names it" do
      expect([matches(".git"), matches(".git/config"), matches(".git/*")]).to all(be_empty)
    end

    # A linked worktree has a `.git` file where a checkout has a directory.
    # Frozen, `git worktree remove` fails with "Operation not permitted".
    it "leaves the .git file of a linked worktree alone" do
      Dir.mktmpdir("agent-lock-worktree") do |dir|
        linked = File.join(File.realpath(dir), "linked")
        git("-c", "user.name=agent-a", "-c", "user.email=agent-a@example.com", "-c", "commit.gpgsign=false",
            "commit", "-q", "--allow-empty", "--no-verify", "-m", "Start")
        git("worktree", "add", "-q", linked)
        File.write(File.join(linked, ".env"), "# stub\n")

        expect([File.file?(File.join(linked, ".git")), matches("**", root: linked)]).to eq([true, [".env"]])
      end
    end

    # A submodule keeps a `.git` file, a clone dropped into the tree a `.git`
    # directory. Either way it is that repository's bookkeeping.
    it "leaves a nested repository's .git alone and takes its files" do
      touch("vendor/sub/.git", "vendor/sub/.env", "vendor/clone/.git/HEAD", "vendor/clone/lib.rb")

      expect(matches("vendor")).to eq(["vendor/clone/lib.rb", "vendor/sub/.env"])
    end

    # `.*` matches `.` itself, so `.*/**` used to answer `./workflow/lib/cli.rb`:
    # a second spelling of a file, which is then counted and recorded twice.
    it "never answers a path spelled through . or .." do
      touch(".gitignore", ".github/workflows/main.yml", "conf/.env")

      expect([matches(".*/**"), matches("conf/.*")]).to eq([[".github/workflows/main.yml"], ["conf/.env"]])
    end

    # The spelling that worked around the skipped dotfiles. `*` matches them
    # now, and twice the files would be twice as close to the limit.
    it "answers each file once when two alternatives both match it" do
      touch("conf/app.yml", "conf/.env")

      expect(matches("conf/{*,.*}")).to eq(["conf/.env", "conf/app.yml"])
    end

    # The file store renames a lock into place, which a frozen lock refuses,
    # and the freeze that just ran would then be recorded nowhere.
    it "leaves the lock store alone when it sits inside the tree" do
      touch(".locks/workflow-all.json", "conf/.env")

      with_env("AGENT_LOCK_DIR" => File.join(checkout, ".locks")) do
        expect(matches("**")).to eq(["conf/.env", "workflow/lib/cli.rb"])
      end
    end

    it "freezes the dotfiles and records them in the lock" do
      allow(described_class).to receive(:run).and_return(true)
      touch("conf/app.yml", "conf/.env", "conf/.secrets/production.key")

      result = luke.acquire("conf", enforce: true)

      aggregate_failures do
        expect(result.record.frozen_paths).to eq(["conf/.env", "conf/.secrets/production.key", "conf/app.yml"])
        expect(result.message).to be_nil
      end
    end

    it "counts a dotfile toward the limit" do
      stub_const("#{described_class}::LIMIT", 1)
      allow(described_class).to receive(:run).and_return(true)
      touch("conf/app.yml", "conf/.env")

      expect { luke.acquire("conf", enforce: true) }
        .to raise_error(described_class::TooBroad, /2 files is wider/)
    end

    it "counts a dotfile it could not freeze in the shortfall" do
      chflags_refusing("conf/.env")
      touch("conf/app.yml", "conf/.env")

      result = luke.acquire("conf", enforce: true)

      aggregate_failures do
        expect(result.record.frozen_paths).to eq(["conf/app.yml"])
        expect(result.message).to include("could not freeze 1 of 2")
      end
    end
  end

  def suppress(error)
    yield
  rescue error
    nil
  end
end
