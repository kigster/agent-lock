# frozen_string_literal: true

# The suite's contract with the machine it runs on, asserted rather than left
# to a comment. spec_helper said "never use remote Redis for testing" above
# code that kept an exported REDIS_URL and otherwise pointed at database 0,
# and a 20-process race wrote its locks and mutexes there for as long as
# nobody looked. Run with a hostile REDIS_URL exported, these fail first.
RSpec.describe RedisHelpers do
  let(:url) { described_class::TEST_REDIS_URL }

  it "points REDIS_URL at the suite's own database, whatever the shell exported" do
    expect(ENV.fetch("REDIS_URL", nil)).to eq(url)
  end

  it "names no Redis for alock, whatever the shell exported" do
    expect(ENV.fetch("AGENT_LOCK_REDIS_URL", nil)).to be_nil
  end

  # Aruba copies the environment before spec_helper's own hooks run, so a
  # command sees what the process started with, not what an example pinned.
  context "when a command runs through Aruba" do
    include_context "a CLI"

    it "hands the command the same Redis, and no other" do
      expect(aruba.environment.to_h.slice("REDIS_URL", "AGENT_LOCK_REDIS_URL")).to eq("REDIS_URL" => url)
    end
  end
end
