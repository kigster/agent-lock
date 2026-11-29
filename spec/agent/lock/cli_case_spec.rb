# frozen_string_literal: true

# The two commands from the bug report, as a shell would run them. Both used
# to print ACQUIRED.
RSpec.describe Agent::Lock::CLI do
  include_context "a CLI"

  before do
    write_file("README.md", "# stub\n")
    set_environment_variable("AGENT_ID", "agent-a")
    agent_lock("acquire README.md a")
  end

  it "refuses a second agent the same file typed in another case, and names the lock in the way" do
    set_environment_variable("AGENT_ID", "agent-b")
    command = agent_lock("acquire readme.md b")

    aggregate_failures do
      expect(command).to have_exit_status(1)
      expect(command.stderr).to match(/^HELD  README\.md  by agent-a /)
    end
  end

  it "lets the holder release it by either name" do
    command = agent_lock("release readme.md")

    aggregate_failures do
      expect(command).to have_exit_status(0)
      expect(agent_lock("list").output).not_to include("README.md")
    end
  end
end
