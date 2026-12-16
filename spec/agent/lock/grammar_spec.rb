# frozen_string_literal: true

RSpec.describe Agent::Lock::Grammar do
  describe ".counted" do
    {
      0 => "0 locks",
      1 => "1 lock",
      2 => "2 locks"
    }.each do |count, said|
      it "says #{said} for #{count}" do
        expect(described_class.counted(count, "lock")).to eq(said)
      end
    end

    it "takes a plural that is not the noun with an s" do
      expect([described_class.counted(1, "branch", "branches"),
              described_class.counted(2, "branch", "branches")]).to eq(["1 branch", "2 branches"])
    end
  end

  describe ".agree" do
    it "picks the singular for exactly one, and the plural for none and for many" do
      expect([0, 1, 2].map { described_class.agree(it, "is", "are") }).to eq(%w[are is are])
    end
  end
end
