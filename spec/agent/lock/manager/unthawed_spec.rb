# frozen_string_literal: true

# What `release-all` prints for a lock it released but could not thaw:
# which files, in which checkout, on which machine, and the command that
# clears exactly those files there, never the whole checkout.
RSpec.describe Agent::Lock::Manager::Unthawed do
  subject(:unthawed) { described_class.new(record:, paths:) }

  let(:paths) { %w[lib/a.rb lib/b.rb] }
  let(:fields) { { "tree" => "/srv/shop", "host" => Socket.gethostname } }
  let(:record) do
    front = { "agent_id" => "luke", "scope" => "lib/**", "created_at" => "2026-01-01T00:00:00Z",
              "status" => "active", "frozen_paths" => paths }.merge(fields).compact
    Agent::Lock::Record.parse("#{YAML.dump(front)}---\n\nwork\n")
  end

  context "when the lock was taken on this machine" do
    it "names the checkout, and a chflags of each file in it" do
      expect(unthawed.to_s).to eq("released lib/**, but could not thaw 2 files in /srv/shop: " \
                                  "clear them with `cd /srv/shop && chflags nouchg lib/a.rb lib/b.rb`")
    end

    it "names no host" do
      expect(unthawed.host).to be_nil
    end
  end

  context "when one file is frozen" do
    let(:paths) { %w[lib/a.rb] }

    it "counts it in the singular" do
      expect(unthawed.to_s).to start_with("released lib/**, but could not thaw 1 file in /srv/shop: ")
    end
  end

  # Other `--enforce` locks in that checkout may still list files under it
  # as frozen; clearing the root would leave them protecting nothing.
  it "never suggests clearing the checkout recursively" do
    expect(unthawed.to_s).not_to include("-R")
  end

  context "when the lock was taken on another machine" do
    let(:fields) { { "tree" => "/srv/shop", "host" => "build-box", "machine" => "not-this-machine" } }

    it "names the host, and says to run the command there" do
      expect(unthawed.to_s).to eq("released lib/**, but could not thaw 2 files in /srv/shop on host build-box: " \
                                  "clear them on that host with `cd /srv/shop && chflags nouchg lib/a.rb lib/b.rb`")
    end
  end

  context "when another machine left its host name empty" do
    let(:fields) { { "tree" => "/srv/shop", "host" => " ", "machine" => "not-this-machine" } }

    it "names no host, rather than an empty one" do
      expect([unthawed.host, unthawed.to_s.include?("host")]).to eq([nil, false])
    end
  end

  context "when the lock names no checkout" do
    let(:fields) { { "host" => Socket.gethostname } }

    it "says so, and leaves the checkout to be filled in" do
      expect(unthawed.to_s).to end_with("in a checkout the lock does not name: " \
                                        "clear them with `cd <checkout> && chflags nouchg lib/a.rb lib/b.rb`")
    end
  end

  context "when the lock names no checkout, and was taken on another machine" do
    let(:fields) { { "host" => "build-box", "machine" => "not-this-machine" } }

    it "still names the host it says to run the command on" do
      expect(unthawed.to_s)
        .to include("in a checkout the lock does not name on host build-box: clear them on that host")
    end
  end

  # Any host sharing the store may have written the record.
  context "when the checkout's path is hostile" do
    let(:fields) { { "tree" => "/srv/x'; rm -rf ~ #\e[2J", "host" => Socket.gethostname } }

    it "escapes control characters, and quotes the path as one argument" do
      expect(unthawed.to_s).to include("`cd '/srv/x'\\''; rm -rf ~ #\\x1b[2J' && chflags")
    end
  end

  context "when a frozen path is hostile" do
    let(:paths) { ["lib/a b.rb", "lib/$(rm -rf ~).rb", "lib/\e]8;;x\a.rb"] }

    it "quotes each one as one argument, and escapes control characters" do
      expect(unthawed.to_s).to end_with("chflags nouchg 'lib/a b.rb' 'lib/$(rm -rf ~).rb' 'lib/\\x1b]8;;x\\x07.rb'`")
    end
  end

  context "when more files are frozen than one chflags call takes" do
    let(:paths) { Array.new(Agent::Lock::Freeze::BATCH + 1) { "lib/f #{it}.rb" } }
    let(:lines) { unthawed.to_s.lines.map(&:chomp) }

    it "says where the command starts and ends" do
      expect(lines.first).to eq("released lib/**, but could not thaw 201 files in /srv/shop: clear them with " \
                                "this command, from `cd` to the line PATHS")
    end

    it "gives xargs the files in a quoted heredoc, one per line, closed by PATHS" do
      expect(lines.drop(1)).to eq(["cd /srv/shop && xargs chflags nouchg <<'PATHS'", *paths.map { "'#{it}'" }, "PATHS"])
    end
  end

  # Pasted whole, the block must be one command: no file line may close the
  # heredoc early or run on its own, and nothing in it may be expanded.
  context "when wide, and the frozen paths are hostile" do
    let(:hostile) { ["PATHS", "it's.rb", "lib/$(touch pwned).rb", "lib/`touch pwned`.rb", "a\nPATHS", "-R"] }
    let(:paths) { hostile + Array.new(Agent::Lock::Freeze::BATCH) { "lib/f#{it}.rb" } }
    let(:body) { unthawed.to_s.lines.map(&:chomp).drop(2) }

    it "quotes every file, so only the last line is the bare delimiter" do
      expect([body.last, body[0...-1].all? { it.start_with?("'") }]).to eq(["PATHS", true])
    end

    it "keeps a file with a newline in its name on one line" do
      expect(body).to include("'a\\x0aPATHS'")
    end

    # `printf` stands in for `chflags`, so the shell and xargs are the real
    # ones and the arguments that reach the command can be read back.
    it "hands xargs every file as one argument, and the shell expands none of them", :posix do
      Dir.mktmpdir do |dir|
        script = unthawed.to_s.lines.drop(1).join
                         .sub("cd /srv/shop", "cd #{Shellwords.escape(dir)}")
                         .sub("xargs chflags nouchg", "xargs printf '%s\\n'")
        printed, status = Open3.capture2("sh", stdin_data: script)

        aggregate_failures do
          expect(status).to be_success
          expect(printed.lines.map(&:chomp)).to eq(paths.map { it.sub("\n", "\\x0a") })
          expect(Dir.children(dir)).to be_empty
        end
      end
    end
  end

  context "when exactly as many files are frozen as one chflags call takes" do
    let(:paths) { Array.new(Agent::Lock::Freeze::BATCH) { "lib/f#{it}.rb" } }

    it "fits them on one line" do
      expect(unthawed.to_s.lines.size).to eq(1)
    end
  end
end
