# frozen_string_literal: true

require "fileutils"
require "tmpdir"

RSpec.describe Agent::Lock::Tree, type: :checkout do
  subject(:standing) { described_class.for(dir) }

  let(:dir) { checkout }

  its(:root) { is_expected.to eq(checkout) }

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

    it "leaves an absolute value as it is" do
      with_env("AGENT_LOCK_DIR" => "/var/tmp/agent-a-locks") do
        expect(standing.store_dir).to eq("/var/tmp/agent-a-locks")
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
