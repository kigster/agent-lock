# frozen_string_literal: true

require "fileutils"
require "tmpdir"

RSpec.describe Agent::Lock::Tree, type: :checkout do
  subject(:standing) { described_class.for(dir) }

  let(:dir) { checkout }

  its(:root) { is_expected.to eq(checkout) }

  # A git hook exports GIT_DIR. With it pointing at another repository, the
  # tree resolved its root from the directory and its git dir from the
  # variable, and its locks went into the other repository's store.
  context "when GIT_DIR names another repository" do
    around do |example|
      Dir.mktmpdir("agent-lock-other") do |other|
        system("git", "init", "-q", other, out: File::NULL, err: File::NULL)
        @other_git_dir = File.realpath(File.join(other, ".git"))
        with_env("GIT_DIR" => @other_git_dir, "GIT_INDEX_FILE" => File.join(@other_git_dir, "index")) { example.run }
      end
    end

    it "keeps its locks in the repository around the directory it was given" do
      expect(standing.store_dir).to start_with(File.join(checkout, ".git"))
    end
  end

  # The list is written out rather than asked of git on every run, so it has
  # to keep up with the git it runs under.
  it "unsets every variable git itself counts as local" do
    local = IO.popen(%w[git rev-parse --local-env-vars], &:readlines).map(&:strip)

    expect(described_class::LOCAL_GIT_ENV).to include(*local)
  end

  # One checkout, one store. `File.expand_path` reads a relative name from the
  # working directory, so the variable used to name a different store wherever
  # a command happened to run, and an empty one named the working directory.
  describe "#store_dir" do
    let(:default_store) { File.join(checkout, ".git", "agent-locks") }

    it "hides inside .git when AGENT_LOCK_DIR is not set" do
      with_env("AGENT_LOCK_DIR" => nil) { expect(standing.store_dir).to eq(default_store) }
    end

    # `export AGENT_LOCK_DIR=`, or a wrapper interpolating a variable it never set.
    ["", " ", "\t \n"].each do |blank|
      it "reads #{blank.inspect} as not set, rather than as the directory the command runs in" do
        with_env("AGENT_LOCK_DIR" => blank) do
          Dir.chdir(File.join(checkout, "workflow")) { expect(standing.store_dir).to eq(default_store) }
        end
      end
    end

    # Built from Dir.tmpdir, since `/var/tmp` is absolute only on POSIX: on
    # Windows it is relative to the current drive.
    it "leaves an absolute value as it is" do
      elsewhere = File.expand_path("agent-a-locks", Dir.tmpdir)

      with_env("AGENT_LOCK_DIR" => elsewhere) do
        expect(standing.store_dir).to eq(elsewhere)
      end
    end

    it "expands ~ to the home directory, not to a folder of that name in the tree" do
      with_env("AGENT_LOCK_DIR" => "~/agent-a-locks") do
        expect(standing.store_dir).to eq(File.join(Dir.home, "agent-a-locks"))
      end
    end

    context "with a relative value" do
      around { |example| with_env("AGENT_LOCK_DIR" => "tmp/locks", &example) }

      it "resolves it against the root of the tree" do
        expect(standing.store_dir).to eq(File.join(checkout, "tmp", "locks"))
      end

      it "names the same store from a subdirectory of the tree" do
        expect(described_class.for(File.join(checkout, "workflow", "lib")).store_dir)
          .to eq(File.join(checkout, "tmp", "locks"))
      end

      # `--dir` hands the tree a directory the process is not standing in.
      it "names the same store whatever directory the process itself runs in" do
        Dir.chdir(Dir.tmpdir) { expect(standing.store_dir).to eq(File.join(checkout, "tmp", "locks")) }
      end
    end

    context "outside a git repository" do
      around do |example|
        Dir.mktmpdir("agent-lock-plain") do |plain|
          @plain = File.realpath(plain)
          example.run
        end
      end

      let(:dir) { @plain }
      let(:home_store) { File.join(Dir.home, ".agent-locks", Digest::SHA256.hexdigest(@plain)[0, 12]) }

      it "falls back to ~/.agent-locks when AGENT_LOCK_DIR is not set" do
        with_env("AGENT_LOCK_DIR" => nil) { expect(standing.store_dir).to eq(home_store) }
      end

      it "falls back to ~/.agent-locks for an empty value too" do
        with_env("AGENT_LOCK_DIR" => "") { expect(standing.store_dir).to eq(home_store) }
      end

      it "resolves a relative value against the directory, the only root there is" do
        with_env("AGENT_LOCK_DIR" => "locks") { expect(standing.store_dir).to eq(File.join(@plain, "locks")) }
      end
    end
  end

  describe ".normalize_remote" do
    # Every way git lets a remote be spelled. Only the ones that open with a
    # scheme can carry a port: in the scp form whatever follows the colon is
    # the path, digits or not.
    let(:forms) do
      [
        "%<host>s:%<path>s",
        "git@%<host>s:%<path>s",
        "ssh://%<host>s/%<path>s",
        "ssh://git@%<host>s/%<path>s",
        "ssh://%<host>s:22/%<path>s",
        "ssh://git@%<host>s:22/%<path>s",
        "https://%<host>s/%<path>s",
        "https://agent-a@%<host>s/%<path>s",
        "https://%<host>s:8443/%<path>s",
        "https://agent-a@%<host>s:8443/%<path>s",
        "git://%<host>s/%<path>s",
        "git://%<host>s:9418/%<path>s"
      ]
    end
    let(:endings) { ["", ".git", "/", ".git/"] }

    # @param host [String]
    # @param path [String] owner and name, with any groups between them
    # @return [Hash{String => String}] each spelling of that repository, and
    #   what it was read as
    def readings(host, path)
      forms.product(endings).to_h do |form, ending|
        url = format(form, host: host, path: path) + ending
        [url, described_class.normalize_remote(url)]
      end
    end

    # An owner or a group that is all digits is legal on GitHub, and is how a
    # self-hosted GitLab spells a group or user id. One example covers the 48
    # spellings of a repository, since every example here pays for a checkout;
    # a failure prints the ones that were misread.
    {
      "github.com" => %w[acme/app 123/app acme/2048 123/456],
      "gitlab.example.com" => %w[acme/platform/app acme/platform/backend/app 42/app 42/7/app acme/42/app]
    }.each do |host, paths|
      paths.each do |path|
        it "reads every spelling of #{host}/#{path} alike" do
          read = readings(host, path)

          expect(read).to eq(read.transform_values { "#{host}/#{path}" })
        end
      end
    end

    # The same digits on either side of the one distinction that matters, and
    # the spellings the table above has no column for.
    {
      "ssh://git@git.example.com:2222/app.git" => "git.example.com/app",
      "git@git.example.com:2222/app.git" => "git.example.com/2222/app",
      "ssh://git@git.example.com:2222/2222/app.git" => "git.example.com/2222/app",
      "ssh://git@github.com:/acme/app.git" => "github.com/acme/app",
      "git@github.com:/acme/app.git" => "github.com/acme/app",
      "git@github.com:app.git" => "github.com/app",
      "git@github.com:123" => "github.com/123",
      "/srv/git/app.git" => "/srv/git/app",
      "file:///srv/git/123/app.git" => "/srv/git/123/app",
      "https://me:p@ss@github.com/o/r" => "github.com/o/r",
      "https://me:p@ss@github.com/o/r.git" => "github.com/o/r",
      "ssh://git:a@b@gitlab.com:22/o/r" => "gitlab.com/o/r",
      "https://github.com/acme/app@v2" => "github.com/acme/app@v2"
    }.each do |url, expected|
      it "reads #{url} as #{expected}" do
        expect(described_class.normalize_remote(url)).to eq(expected)
      end
    end

    # The owner used to be read as a port and dropped over SSH, so the two
    # clones of one repository kept their locks in two places, and every
    # numeric owner's `app` on a host shared one.
    it "names a numeric-owner repository alike over SSH and over HTTPS" do
      expect(described_class.normalize_remote("git@github.com:123/app.git"))
        .to eq(described_class.normalize_remote("https://github.com/123/app"))
    end

    it "keeps two numeric owners of one repository name apart over SSH" do
      expect(described_class.normalize_remote("git@github.com:123/app.git"))
        .not_to eq(described_class.normalize_remote("git@github.com:456/app.git"))
    end

    # GitHub and GitLab serve `Acme/App` and `acme/app` as one repository, and
    # a remote keeps whatever case it was cloned with. Only the host used to
    # be folded, so two clones of one repository kept their locks in two
    # places and each was told it held the scope.
    {
      "GitHub.com" => "Acme/App",
      "GitLab.Example.com" => "Acme/Platform/App"
    }.each do |host, path|
      it "reads every spelling of #{host}/#{path} as the lower-case name" do
        read = readings(host, path)

        expect(read).to eq(read.transform_values { "#{host}/#{path}".downcase })
      end
    end

    it "names a repository alike whatever case its owner and name were typed in" do
      expect(described_class.normalize_remote("git@github.com:Acme/App.git"))
        .to eq(described_class.normalize_remote("https://github.com/acme/app"))
    end

    it "gives two clones whose remotes differ only in case one lock key" do
      keys = %w[git@github.com:Acme/App.git https://GitHub.com/acme/app].map do |url|
        described_class.lock_key(repo: described_class.normalize_remote(url), branch: "main", root: "/x", host: "h")
      end

      expect(keys).to eq(%w[github.com/acme/app@main] * 2)
    end

    # A path names a directory, not a hosted repository, and a case-sensitive
    # filesystem keeps `/srv/git/App` and `/srv/git/app` as two of them.
    # Folding those would file two repositories' locks under one name.
    it "keeps the case of a remote that names a directory" do
      paths = {
        "/srv/git/App.git" => "/srv/git/App",
        "file:///srv/git/App.git" => "/srv/git/App",
        "../Mirrors/App.git" => "../Mirrors/App",
        "Mirrors/App.git" => "Mirrors/App"
      }

      expect(paths.to_h { |url, _| [url, described_class.normalize_remote(url)] }).to eq(paths)
    end

    it "has nothing to say about a blank remote" do
      expect(described_class.normalize_remote("  ")).to be_nil
    end

    # Only the userinfo up to its first `@` used to be stripped, so a
    # password holding an unencoded `@` kept the rest of itself in the name:
    # in the Redis key, in `alock show repo`, and in every lock record.
    context "with a password in the remote" do
      # @return [String] the user every remote here signs in as
      def user = "Ymz4"

      # @return [Array<String>] passwords, with and without an unencoded `@`
      def secrets = %w[Zq9Xv7 Zq9@Xv7 Kw3@Jt8@Rm5 @Zq9Xv7 Zq9Xv7@]

      let(:remotes) do
        forms = ["https://%s@%s/acme/app", "https://%s@%s:8443/acme/app.git",
                 "ssh://%s@%s/acme/app", "ssh://%s@%s:22/acme/app.git/", "http://%s@%s/acme/app"]
        forms.product(secrets, %w[github.com gitlab.example.com]).map do |form, secret, host|
          format(form, "#{user}:#{secret}", host)
        end
      end

      # Every run of the user and the passwords that no `@` interrupts.
      let(:pieces) { [user, *secrets.flat_map { |secret| secret.split("@") }].reject(&:empty?).uniq }

      # Ignores case, since the name is lower-cased: `xv7@github.com` still
      # gives away a password ending in `Xv7`.
      #
      # @param text [String, nil]
      # @return [Array<String>] the pieces of the user and the password that
      #   text gives away
      def leaked(text) = pieces.select { |part| text.to_s.downcase.include?(part.downcase) }

      it "never lets any piece of the user or the password into the name" do
        expect(remotes.to_h { |url| [url, leaked(described_class.normalize_remote(url))] })
          .to eq(remotes.to_h { |url| [url, []] })
      end

      it "never lets any piece of it into the Redis slug" do
        slugs = remotes.to_h do |url|
          system("git", "-C", checkout, "remote", "set-url", "origin", url, out: File::NULL, err: File::NULL) ||
            system("git", "-C", checkout, "remote", "add", "origin", url, out: File::NULL, err: File::NULL)
          [url, leaked(described_class.for(checkout).redis_slug)]
        end

        expect(slugs).to eq(remotes.to_h { |url| [url, []] })
      end
    end
  end

  describe "#relative" do
    it "takes a path typed from the root as it is" do
      expect(standing.relative("workflow/lib/cli.rb")).to eq("workflow/lib/cli.rb")
    end

    it "takes an absolute path back to the tree it is in" do
      expect(standing.relative(File.join(checkout, "workflow/lib/cli.rb"))).to eq("workflow/lib/cli.rb")
    end

    it "calls the root itself '.', so nobody mistakes it for a file named after the checkout" do
      expect(standing.relative(checkout)).to eq(".")
    end

    it "accepts a file that does not exist yet, since that is what an agent about to write one claims" do
      expect(standing.relative(File.join(checkout, "workflow/lib/new.rb"))).to eq("workflow/lib/new.rb")
    end

    context "when standing in a subdirectory" do
      let(:dir) { File.join(checkout, "workflow") }

      its(:root) { is_expected.to eq(checkout) }

      it "reads a relative path from where the agent stands" do
        expect(standing.relative("lib/cli.rb")).to eq("workflow/lib/cli.rb")
      end

      it "lets .. climb back up, as long as it stays inside" do
        expect(standing.relative("../docs")).to eq("docs")
      end
    end

    context "with a path outside the tree" do
      it "refuses it rather than lock an unrelated tree file that happens to share its basename" do
        expect { standing.relative("/etc/passwd") }
          .to raise_error(Agent::Lock::Scope::Invalid, "/etc/passwd is outside the tree #{checkout}")
      end

      it "refuses a .. that climbs out of the root" do
        expect { standing.relative("../elsewhere") }.to raise_error(Agent::Lock::Scope::Invalid, /outside the tree/)
      end

      it "does not mistake a sibling that shares the root's name as a prefix for the tree" do
        expect { standing.relative("#{checkout}-other/a.rb") }
          .to raise_error(Agent::Lock::Scope::Invalid, /outside the tree/)
      end
    end

    context "through a symlink" do
      around do |example|
        Dir.mktmpdir("agent-lock-links") do |links|
          @links = links
          example.run
        end
      end

      let(:alias_dir) { File.join(@links, "alias").tap { |path| File.symlink(checkout, path) } }

      it "reads a path spelled through an alias of the tree as the tree" do
        expect(standing.relative(File.join(alias_dir, "workflow/lib/cli.rb"))).to eq("workflow/lib/cli.rb")
      end

      it "resolves the alias even for a file that does not exist yet" do
        expect(standing.relative(File.join(alias_dir, "workflow/lib/new.rb"))).to eq("workflow/lib/new.rb")
      end

      it "does not count a symlinked working directory as outside" do
        expect(described_class.for(File.join(alias_dir, "workflow")).relative("lib")).to eq("workflow/lib")
      end

      # The lock is about names in the tree, and `vendor/gem.rb` is one, wherever
      # the link happens to point today.
      it "keeps an in-tree symlink's own name even when it points outside" do
        File.symlink(@links, File.join(checkout, "vendor"))

        expect(standing.relative("vendor/gem.rb")).to eq("vendor/gem.rb")
      end
    end
  end
end
