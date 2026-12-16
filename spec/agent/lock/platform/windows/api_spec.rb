# frozen_string_literal: true

# Api itself runs only on Windows. Here the fiddle function it would call
# is replaced by a fake that refuses its arguments, as fiddle does with a
# TypeError or RangeError, so this runs on any platform.
RSpec.describe Agent::Lock::Platform::Windows::Api do
  let(:api) { described_class.new }
  let(:refusal) { RangeError.new("bignum too big to convert") }

  before { allow(api).to receive(:function).and_return(->(*) { raise refusal }) }

  [RangeError.new("bignum too big to convert"), TypeError.new("no implicit conversion of String")].each do |error|
    context "when fiddle raises a #{error.class}" do
      let(:refusal) { error }

      it "reads it as cannot tell" do
        expect { api.processes }
          .to raise_error(Agent::Lock::Platform::Unanswerable, "cannot call CreateToolhelp32Snapshot: #{error.message}")
      end
    end
  end

  it "has no machine rather than failing, when the registry read is refused" do
    expect(api.machine_guid).to be_nil
  end

  it "lets the platform answer the node with nothing, rather than raise" do
    platform = Agent::Lock::Platform::Windows.new(api: api)

    expect([platform.machine, platform.boot_session]).to eq([nil, nil])
  end
end
