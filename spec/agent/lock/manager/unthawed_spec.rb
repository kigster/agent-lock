# frozen_string_literal: true

# The line `release-all` prints for a lock it released but could not thaw:
# which files, in which checkout, on which machine, and the command that
# clears them there.
RSpec.describe Agent::Lock::Manager::Unthawed do
  subject(:unthawed) { described_class.new(record:, paths: %w[lib/a.rb lib/b.rb]) }

  let(:fields) { { "tree" => "/srv/shop", "host" => Socket.gethostname } }
  let(:record) do
    front = { "agent_id" => "luke", "scope" => "lib/**", "created_at" => "2026-01-01T00:00:00Z",
              "status" => "active", "frozen_paths" => %w[lib/a.rb lib/b.rb] }.merge(fields).compact
    Agent::Lock::Record.parse("#{YAML.dump(front)}---\n\nwork\n")
  end

  context "when the lock was taken on this machine" do
    it "names the checkout, and the command to run in it" do
      expect(unthawed.to_s).to eq("released lib/**, but could not thaw lib/a.rb, lib/b.rb in /srv/shop: " \
                                  "clear them with `chflags -R nouchg /srv/shop`")
    end

    it "names no host" do
      expect(unthawed.host).to be_nil
    end
  end

  context "when the lock was taken on another machine" do
    let(:fields) { { "tree" => "/srv/shop", "host" => "build-box", "machine" => "not-this-machine" } }

    it "names the host, and says to run the command there" do
      expect(unthawed.to_s).to eq("released lib/**, but could not thaw lib/a.rb, lib/b.rb in /srv/shop " \
                                  "on host build-box: clear them on that host with `chflags -R nouchg /srv/shop`")
    end
  end

  context "when the lock names no checkout" do
    let(:fields) { { "host" => Socket.gethostname } }

    it "says so, and leaves the directory to be filled in" do
      expect(unthawed.to_s)
        .to end_with("in a checkout the lock does not name: clear them with `chflags -R nouchg <dir>`")
    end
  end

  # Any host sharing the store may have written the record.
  context "when the checkout's path is hostile" do
    let(:fields) { { "tree" => "/srv/x'; rm -rf ~ #\e[2J", "host" => Socket.gethostname } }

    it "escapes control characters, and quotes the path as one argument" do
      expect(unthawed.to_s).to end_with("`chflags -R nouchg '/srv/x'\\''; rm -rf ~ #\\x1b[2J'`")
    end
  end
end
