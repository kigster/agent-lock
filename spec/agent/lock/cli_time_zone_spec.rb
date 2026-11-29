# frozen_string_literal: true

# A holder's liveness used to be read by comparing two strings `ps` printed,
# each in its caller's own time zone and locale. A command run with another TZ
# (a test runner, an `.envrc`, a CI step) saw every live holder as dead and
# reaped its lock.
RSpec.describe Agent::Lock::CLI do
  include_context "a CLI"

  it "still lists a live holder's lock when run under another TZ" do
    set_environment_variable("TZ", "America/Los_Angeles")
    agent_lock("acquire workflow 'rewriting the installer'")
    set_environment_variable("TZ", "Asia/Kolkata")

    expect(agent_lock("list").output).to include("workflow/**")
  end

  it "still lists a live holder's lock when run under another locale" do
    agent_lock("acquire workflow 'rewriting the installer'")
    set_environment_variable("LC_ALL", "de_DE.UTF-8")

    expect(agent_lock("list").output).to include("workflow/**")
  end
end
