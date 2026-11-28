# frozen_string_literal: true

RSpec.describe Agent::Lock do
  let(:gemspec) { Gem::Specification.load(File.expand_path("../../agent-lock.gemspec", __dir__)) }

  # Redis keys and `alock version` are cut from this string, and RubyGems
  # orders releases by it: three numbers, and a pre-release tag at most.
  it "has a version of three numbers, which is the one the gemspec publishes" do
    expect(described_class::VERSION).to match(/\A\d+\.\d+\.\d+(\.[0-9A-Za-z]+)?\z/).and eq(gemspec.version.to_s)
  end
end
