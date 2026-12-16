# frozen_string_literal: true

# `release-all` and a lock it releases but cannot thaw: a 4.x lock (no
# `tree_id`, so nothing proves where its files are) or one taken on another
# machine. The report stays on STDOUT; the files still frozen, the checkout
# they are in and the command that clears them go to STDERR.
#
# Runs on whichever backend AGENT_LOCK_TEST_BACKEND names, as every CLI spec.
RSpec.describe Agent::Lock::CLI::Commands::ReleaseAll do
  include_context "a CLI"

  # A lock of `test-agent`'s with a file frozen and no `tree_id`, which no
  # release can prove is here to thaw.
  #
  # @param fields [Hash] overrides, such as another host
  # @return [Agent::Lock::Record]
  def plant_unthawable(**fields)
    cd(".") do
      tree = Agent::Lock::Tree.for
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "test-agent" })
      record = Agent::Lock::Record.build(scope: Agent::Lock::Scope.parse("workflow", tree: tree), tree: tree,
                                         identity: identity, intent: "4.x work")
      record.with(tree_id: nil, frozen_paths: %w[workflow/lib/cli.rb], **fields)
            .tap { Agent::Lock::Store.for(tree).create(it) }
    end
  end

  it "names the files, the checkout and the command on STDERR, and reports on STDOUT" do
    planted = plant_unthawable

    command = agent_lock("release-all")

    aggregate_failures do
      expect(command).to have_exit_status(0)
      expect(command.stdout).to include("RELEASED workflow/**", "Released 1 lock(s).")
      expect(command.stdout).not_to include("could not thaw")
      expect(command.stderr.lines.map(&:chomp)).to eq(
        ["released workflow/**, but could not thaw 1 file(s) in #{planted.tree}: clear them with " \
         "`cd #{Agent::Lock::Text.shell(planted.tree)} && chflags nouchg workflow/lib/cli.rb`"]
      )
    end
  end

  it "names the host when the lock was taken on another machine" do
    planted = plant_unthawable(host: "build-box", machine: "not-this-machine")

    command = agent_lock("release-all")

    cd = "cd #{Agent::Lock::Text.shell(planted.tree)}"
    expect(command.stderr).to include("in #{planted.tree} on host build-box: clear them on that host with " \
                                      "`#{cd} && chflags nouchg workflow/lib/cli.rb`")
  end

  it "says nothing on STDERR when every lock it released was thawed" do
    agent_lock("acquire workflow 'work'")

    expect(agent_lock("release-all").stderr).to eq("")
  end
end
