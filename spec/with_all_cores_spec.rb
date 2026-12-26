# frozen_string_literal: true

require "open3"
require "tmpdir"

# The script calls the `alock` beside it, so a copy of it runs next to a stand-in
# that writes down each call, and refuses as many times as the file `refusals`
# says. No example touches the machine's real lock.
RSpec.describe "exe/with-all-cores" do # rubocop:disable RSpec/DescribeClass
  let(:fake) { Dir.mktmpdir("with-all-cores") }
  let(:script) { File.join(fake, "with-all-cores") }
  let(:environment) { { "HOME" => fake, "FAKE" => fake, "ALL_CORES_HELD" => nil } }
  let(:calls) { File.readlines(File.join(fake, "calls"), chomp: true) }

  before do
    FileUtils.cp(File.expand_path("../exe/with-all-cores", __dir__), script)
    File.write(File.join(fake, "alock"), <<~RUBY)
      Dir.chdir(ENV.fetch("FAKE"))
      File.write("calls", ARGV.first + "\n", mode: "a")
      abort_with = ->(message, code) { puts message; exit code }
      abort_with.call("no Redis", 2) if File.exist?("broken")
      left = File.exist?("refusals") ? File.read("refusals").to_i : 0
      if ARGV.first == "acquire" && left.positive?
        File.write("refusals", left - 1)
        abort_with.call("HELD all-cores by someone", 1)
      end
    RUBY
  end

  after { FileUtils.remove_entry(fake) }

  # @return [Array(String, Integer)] what the command printed, and its exit code
  def with_all_cores(*)
    output, status = Open3.capture2e(environment, RbConfig.ruby, script, *)
    [output, status.exitstatus]
  end

  it "locks, runs, releases, and returns the command's own exit code", :aggregate_failures do
    expect(with_all_cores("sh", "-c", "echo ran; exit 7")).to eq(["ran\n", 7])
    expect(calls).to eq(%w[acquire release])
  end

  it "waits for whoever holds the lock, and names them", :aggregate_failures do
    File.write(File.join(fake, "refusals"), "1")
    output, code = with_all_cores("echo", "ran")
    expect(code).to eq(0)
    expect(output).to match(/waiting\. HELD all-cores by someone.*ran/m)
    expect(calls).to eq(%w[acquire acquire release])
  end

  it "does not lock again inside a command that holds the lock", :aggregate_failures do
    expect(with_all_cores(script, "echo", "inner")).to eq(["inner\n", 0])
    expect(calls).to eq(%w[acquire release])
  end

  it "runs the command unlocked, and says so, when alock cannot answer" do
    FileUtils.touch(File.join(fake, "broken"))
    expect(with_all_cores("echo", "ran")).to eq(["with-all-cores: running without the lock: no Redis\nran\n", 0])
  end

  it "releases the lock when the command does not exist", :aggregate_failures do
    expect(with_all_cores("no-such-command").last).to eq(127)
    expect(calls).to eq(%w[acquire release])
  end

  it "passes a signal on to the command, then releases the lock", :aggregate_failures do
    started = File.join(fake, "started")
    pid = Process.spawn(environment, RbConfig.ruby, script, "sh", "-c", "touch #{started}; exec sleep 30")
    sleep 0.05 until File.exist?(started)
    Process.kill("TERM", pid)
    expect(Process.wait2(pid).last.exitstatus).to eq(143)
    expect(calls).to eq(%w[acquire release])
  end

  it "takes no lock and runs nothing on a dry run", :aggregate_failures do
    expect(with_all_cores("--dry-run", "echo", "ran")).to match([/would run: echo ran/, 0])
    expect(calls).to eq(%w[list])
  end
end
