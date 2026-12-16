# frozen_string_literal: true

# What every Manager verb returns, and what `release_all` adds to it.
RSpec.describe Agent::Lock::Manager::Result do
  it "leaves out message and unthawed for the verbs that have neither" do
    result = described_class.new(status: :released, records: [])

    expect([result.message, result.unthawed, result.warnings]).to eq([nil, [], []])
  end

  # A caller still appending to the array it passed in must not find it
  # frozen under it.
  it "freezes a copy of unthawed, never the caller's own array" do
    given = []
    result = described_class.new(status: :released, records: [], unthawed: given)

    expect([given.frozen?, result.unthawed.frozen?]).to eq([false, true])
  end

  it "warns with the message, then each lock it could not thaw" do
    stuck = instance_double(Agent::Lock::Manager::Unthawed, to_s: "released lib/**, but could not thaw …")
    result = described_class.new(status: :released, records: [], message: "1 lock(s) changed", unthawed: [stuck])

    expect(result.warnings).to eq(["1 lock(s) changed", "released lib/**, but could not thaw …"])
  end
end
