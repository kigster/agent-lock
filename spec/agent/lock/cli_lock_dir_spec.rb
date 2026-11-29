# frozen_string_literal: true

# AGENT_LOCK_DIR end to end. Wherever a command runs inside a checkout, it has
# to land on the store every other command in that checkout uses: a store per
# working directory tells two agents that each of them holds the same file.
RSpec.describe Agent::Lock::CLI do
  include_context "a CLI"

  # Read before any `cd`, which moves what Aruba calls ".".
  let!(:root) { expand_path(".") }

  # @return [Array<String>] every path in the working tree, `.git` aside
  def working_tree
    Dir.glob("**/*", File::FNM_DOTMATCH, base: root).reject { |path| path.split("/").first == ".git" }.sort
  end

  context "with a relative AGENT_LOCK_DIR" do
    # The file store, whatever AGENT_LOCK_TEST_BACKEND says: on Redis the two
    # agents would meet in Redis however the directory was resolved.
    before do
      set_environment_variable("AGENT_LOCK_BACKEND", "file")
      set_environment_variable("AGENT_LOCK_DIR", "tmp/locks")
      set_environment_variable("AGENT_ID", "agent-a")
      agent_lock("acquire workflow/lib/cli.rb 'rewriting the parser'")
      set_environment_variable("AGENT_ID", "agent-b")
    end

    it "refuses an agent standing in a subdirectory the file another holds from the root" do
      cd("workflow")

      command = agent_lock("acquire lib/cli.rb")

      expect([command.exit_status, command.output]).to match([1, /agent-a/])
    end

    it "refuses it through --dir as well, from a directory that is not the one named" do
      cd("docs")

      command = agent_lock("acquire lib/cli.rb --dir ../workflow")

      expect([command.exit_status, command.output]).to match([1, /agent-a/])
    end

    it "keeps one store, at the root of the tree" do
      cd("workflow")
      agent_lock("acquire lib/new.rb")

      expect(working_tree.grep(/locks\z/)).to eq(["tmp/locks"])
    end
  end

  # `export AGENT_LOCK_DIR=`, or a wrapper interpolating a variable nobody set.
  context "with an empty AGENT_LOCK_DIR" do
    before { set_environment_variable("AGENT_LOCK_DIR", "") }

    it "keeps the store inside .git, and writes nothing into the working tree" do
      untouched = working_tree
      cd("workflow")

      command = agent_lock("acquire lib/cli.rb 'rewriting the parser'")

      aggregate_failures do
        expect(command).to have_exit_status(0)
        expect(working_tree).to eq(untouched)
        expect(File).to exist(File.join(root, ".git", "agent-locks", "backend"))
      end
    end
  end
end
