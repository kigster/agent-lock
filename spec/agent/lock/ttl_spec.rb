# frozen_string_literal: true

require "fileutils"
require "tmpdir"

RSpec.describe Agent::Lock::Ttl do
  describe ".parse" do
    it "reads seconds and counts with a unit" do
      expect(%w[14400 90s 90m 4h 1d].map { described_class.parse(it) }).to eq([14_400, 90, 5400, 14_400, 86_400])
    end

    it "takes an Integer as seconds" do
      expect(described_class.parse(3600)).to eq(3600)
    end

    it "refuses 0, which used to mean forever, naming the minimum" do
      expect { described_class.parse("0") }.to raise_error(Agent::Lock::Error, /minimum is 60 seconds \(1m\)/)
    end

    it "refuses none and anything else that is not a duration, naming the minimum" do
      %w[none forever -5 4x].each do |value|
        expect { described_class.parse(value, source: "AGENT_LOCK_TTL_SECONDS") }
          .to raise_error(Agent::Lock::Error, /AGENT_LOCK_TTL_SECONDS: "#{value}" is not a duration.*minimum is 1m/)
      end
    end

    it "refuses a limit under the minimum" do
      expect { described_class.parse(59) }.to raise_error(Agent::Lock::Error, /too short/)
    end
  end

  describe ".unstated" do
    it "gives a lock that states no limit the default, never a reader's shorter one" do
      expect([described_class.unstated(60), described_class.unstated(28_800)]).to eq([described_class::DEFAULT, 28_800])
    end
  end

  describe ".human" do
    it "names the largest unit that divides the limit" do
      expect([14_400, 5400, 45, 86_400].map { described_class.human(it) }).to eq(%w[4h 90m 45s 1d])
    end
  end

  describe ".resolve" do
    let(:root) { Dir.mktmpdir("agent-lock-ttl") }

    after { FileUtils.rm_rf(root) }

    def configure(text) = File.write(File.join(root, described_class::CONFIG_FILE), text)

    it "is four hours when nothing says otherwise" do
      expect(described_class.resolve(root: root, env: {})).to eq(14_400)
    end

    it "reads agent_lock.ttl from .openlanes.yml" do
      configure("project: demo\nagent_lock:\n  ttl: 2h\n")

      expect(described_class.resolve(root: root, env: {})).to eq(7200)
    end

    it "prefers AGENT_LOCK_TTL_SECONDS to the file" do
      configure("agent_lock:\n  ttl: 2h\n")

      expect(described_class.resolve(root: root, env: { "AGENT_LOCK_TTL_SECONDS" => "600" })).to eq(600)
    end

    it "prefers the flag to both" do
      configure("agent_lock:\n  ttl: 2h\n")

      expect(described_class.resolve(flag: "8h", root: root, env: { "AGENT_LOCK_TTL_SECONDS" => "600" }))
        .to eq(28_800)
    end

    it "refuses a file that says forever, naming the file" do
      configure("agent_lock:\n  ttl: 0\n")

      expect { described_class.resolve(root: root, env: {}) }
        .to raise_error(Agent::Lock::Error, /\.openlanes\.yml agent_lock\.ttl/)
    end

    it "ignores a file that is not YAML, or has no agent_lock section" do
      configure("agent_lock: [unclosed\n")
      broken = described_class.resolve(root: root, env: {})
      configure("agent_lock: 4h\n")

      expect([broken, described_class.resolve(root: root, env: {})]).to eq([14_400, 14_400])
    end

    it "ignores a blank AGENT_LOCK_TTL_SECONDS" do
      expect(described_class.resolve(root: nil, env: { "AGENT_LOCK_TTL_SECONDS" => " " })).to eq(14_400)
    end
  end
end
