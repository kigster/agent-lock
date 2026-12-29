# frozen_string_literal: true

require "json"
require "open3"
require "timeout"
require "tmpdir"

# The script calls the `alock` beside it, so a copy of it runs next to a stand-in
# that writes down each call and answers from the files `refusals`, `failures`
# and `broken`. The copy asks again after a tenth of a second, not five. No example touches the machine's real lock.
RSpec.describe "exe/with-all-cores" do # rubocop:disable RSpec/DescribeClass
  let(:fake) { File.realpath(Dir.mktmpdir("with-all-cores")) }
  let(:script) { File.join(fake, "with-all-cores") }
  let(:environment) do
    { "HOME" => fake, "FAKE" => fake, "AGENT_ID" => "builder", "ALL_CORES_HELD" => nil }
  end
  let(:source) { File.expand_path("../exe/with-all-cores", __dir__) }

  before do
    hurry("RETRY_EVERY = 5" => "RETRY_EVERY = 0.1")
    File.write(File.join(fake, "alock"), <<~'RUBY')
      require "json"
      Dir.chdir(ENV.fetch("FAKE"))
      seen = ENV.select { |name, _| name.match?(/\A(AGENT_(PARENT_)?ID|BUNDLE|RUBYOPT|RUBYLIB|RBENV)/) }
      File.write("calls", JSON.dump("arguments" => ARGV, "env" => seen, "gems" => ENV.to_h.slice("GEM_HOME", "GEM_PATH")) + "\n", mode: "a")
      left = ->(name) { File.exist?(name) ? File.read(name).to_i : 0 }
      spend = ->(name) { File.write(name, left[name] - 1) }
      if File.exist?("broken") then puts "no Redis"; exit 2 end
      if ARGV.first == "acquire" && left["refusals"].positive?
        spend["refusals"]
        puts "store: redis", "REFUSED, do not write here", "HELD  all-cores  by someone", *ENV.fetch("INTENT", nil)
        exit 1
      elsif ARGV.first == "acquire" && left["failures"].positive?
        spend["failures"]
        puts "cannot load such file -- redis"
        exit 1
      end
    RUBY
  end

  after { FileUtils.remove_entry(fake) }

  # Shortens a wait in the copy.
  def hurry(change)
    text = File.read(File.exist?(script) ? script : source)
    change.each { |from, to| text.sub!(from, to) || raise("#{from} is not in the script") }
    File.write(script, text)
  end

  def answer(**files) = files.each { |name, value| File.write(File.join(fake, name.to_s), value.to_s) }

  def calls
    path = File.join(fake, "calls")
    File.exist?(path) ? File.readlines(path).map { |line| JSON.parse(line) } : []
  end

  def verbs = calls.map { |call| call["arguments"].first }

  # @return [Array(String, Integer)] what the command printed, and its exit code
  def with_all_cores(*, env: {})
    output, status = Timeout.timeout(20) { Open3.capture2e(environment.merge(env), RbConfig.ruby, script, *) }
    [output, status.exitstatus]
  end

  it "locks, runs, releases, and returns the command's own exit code", :aggregate_failures do
    expect(with_all_cores(RbConfig.ruby, "-e", "puts :ran; exit 7")).to eq(["ran\n", 7])
    expect(verbs).to eq(%w[acquire release])
  end

  it "runs from the stub RubyGems installs, which loads it" do
    stub = File.join(fake, "stub.rb")
    File.write(stub, "load #{script.inspect}")
    output, status = Open3.capture2e(environment, RbConfig.ruby, stub, RbConfig.ruby, "-e", "puts :ran; exit 7")
    expect([output, status.exitstatus]).to eq(["ran\n", 7])
  end

  it "takes one lock per user, under its own name, with no parent and a time limit", :aggregate_failures do
    with_all_cores("-w", "-j4 build", RbConfig.ruby, "-e", "", env: { "AGENT_PARENT_ID" => "session" })
    acquire = calls.first
    expect(acquire["arguments"]).to eq(["acquire", "all-cores", "running -j4 build (in #{Dir.pwd})", "--ttl", "900",
                                        "--dir", fake, "-u", "redis://localhost:6379"])
    expect(acquire["env"]).to include("AGENT_ID" => /\Abuilder-\d+\z/, "AGENT_PARENT_ID" => "")
  end

  it "keeps the caller's Bundler settings away from alock" do
    with_all_cores(RbConfig.ruby, "-e", "", env: { "BUNDLE_JOBS" => "2", "RBENV_VERSION" => "3.4.1" })
    expect(calls.first["env"].keys).to match_array(%w[AGENT_ID AGENT_PARENT_ID])
  end

  it "gives alock the gem folders from before `bundle exec`, then its own", :aggregate_failures do
    bundled = { "BUNDLER_ORIG_GEM_PATH" => "/mine",
                "BUNDLER_ORIG_GEM_HOME" => "BUNDLER_ENVIRONMENT_PRESERVER_INTENTIONALLY_NIL" }
    with_all_cores(RbConfig.ruby, "-e", "", env: bundled)
    gems = calls.first["gems"]
    expect(gems).not_to have_key("GEM_HOME")
    own = Gem.path - [Gem.user_dir] # the command has another home here
    expect(gems["GEM_PATH"].split(File::PATH_SEPARATOR)).to start_with("/mine").and include(*own)
  end

  it "waits for whoever holds the lock, and names them once", :aggregate_failures do
    answer(refusals: 3)
    output, = with_all_cores(RbConfig.ruby, "-e", "puts :ran")
    expect(output).to eq("with-all-cores: waiting for the lock.\nHELD  all-cores  by someone\nran\n")
    expect(verbs).to eq(%w[acquire acquire acquire acquire release])
  end

  it "waits for a holder whose reason is not ASCII, whatever the locale", :aggregate_failures do
    answer(refusals: 1)
    output, code = with_all_cores(RbConfig.ruby, "-e", "puts :ran",
                                  env: { "LC_ALL" => "C", "INTENT" => "intent: café — suite" })
    expect(code).to eq(0)
    expect(output.dup.force_encoding(Encoding::UTF_8)).to match(/café — suite\nran\n\z/)
  end

  it "keeps waiting through a few failures once it has seen a holder" do
    answer(refusals: 1, failures: 3)
    output, = with_all_cores(RbConfig.ruby, "-e", "puts :ran")
    expect(output).not_to include("without the lock")
  end

  it "runs unlocked, and says so, when alock fails, whatever its exit code", :aggregate_failures do
    answer(failures: 1)
    expect(with_all_cores(RbConfig.ruby, "-e", "puts ENV.key?('ALL_CORES_HELD')"))
      .to eq(["with-all-cores: running without the lock: cannot load such file -- redis\nfalse\n", 0])
    answer(broken: 1)
    expect(with_all_cores(RbConfig.ruby, "-e", "puts :ran").first).to match(/without the lock: no Redis\nran/)
  end

  it "renews the lock while the command runs, and warns once when it cannot", :aggregate_failures do
    hurry("TTL / 3" => "0.2")
    output, = with_all_cores(RbConfig.ruby, "-e", <<~RUBY)
      sleep 1.5
      File.write(#{File.join(fake, "refusals").inspect}, "99")
      sleep 1.5
    RUBY
    expect(verbs.count("acquire")).to be > 3
    expect(verbs.last).to eq("release")
    expect(output.scan("was not renewed").size).to eq(1)
  end

  it "does not lock again inside a command that holds the lock", :aggregate_failures do
    expect(with_all_cores(RbConfig.ruby, script, RbConfig.ruby, "-e", "puts :inner")).to eq(["inner\n", 0])
    expect(calls.map { |call| call["env"]["AGENT_ID"] }.uniq.size).to eq(1)
  end

  it "locks when the holder named in the environment is gone" do
    gone = Process.spawn(RbConfig.ruby, "-e", "").tap { |pid| Process.wait(pid) }
    with_all_cores(RbConfig.ruby, "-e", "", env: { "ALL_CORES_HELD" => gone.to_s })
    expect(verbs).to eq(%w[acquire release])
  end

  it "releases the lock when the command does not exist, and starts no shell", :aggregate_failures do
    expect(with_all_cores("no-such-command; echo ran")).to match([/\Awith-all-cores: No such file/, 127])
    expect(verbs).to eq(%w[acquire release])
  end

  it "takes no lock and runs nothing on a dry run", :aggregate_failures do
    expect(with_all_cores("--dry-run", "echo", "ran")).to eq(["would run: echo ran\n", 0])
    expect(verbs).to eq(%w[check])
    answer(broken: 1)
    expect(with_all_cores("-n", "echo", "ran").first).to include("would run without the lock")
  end

  # `:posix`: they send signals.
  describe "a signal", :posix do
    # Counts the signals it gets, and ends a moment after the first.
    let(:counter) do
      <<~RUBY
        seen = 0
        %w[INT TERM].each { |name| trap(name) { seen += 1 } }
        File.write(#{File.join(fake, "started").inspect}, "")
        sleep 0.05 until seen.positive?
        sleep 0.5
        File.write(#{File.join(fake, "seen").inspect}, seen)
      RUBY
    end

    def start(*command)
      pid = Process.spawn(environment, RbConfig.ruby, script, *command, pgroup: true)
      Timeout.timeout(20) { sleep 0.05 until File.exist?(File.join(fake, "started")) }
      pid
    end

    def finish(pid) = Timeout.timeout(20) { Process.wait2(pid).last }

    it "from Ctrl-C, sent to the whole group, reaches the command once", :aggregate_failures do
      pid = start(RbConfig.ruby, "-e", counter)
      Process.kill("INT", -pid)
      finish(pid)
      expect(File.read(File.join(fake, "seen"))).to eq("1")
      expect(verbs).to eq(%w[acquire release])
    end

    it "sent to this process alone is passed on, then the lock is released", :aggregate_failures do
      pid = start("sh", "-c", "touch #{fake}/started; exec sleep 30")
      Process.kill("TERM", pid)
      expect(finish(pid).exitstatus).to eq(143)
      expect(verbs.last).to eq("release")
    end

    it "while waiting ends the wait without running the command", :aggregate_failures do
      answer(refusals: 999)
      pid = Process.spawn(environment, RbConfig.ruby, script, "touch", "#{fake}/started", err: File::NULL)
      Timeout.timeout(20) { sleep 0.05 until verbs.size > 1 }
      Process.kill("TERM", pid)
      expect(finish(pid).exitstatus).to eq(143)
      expect(File).not_to exist(File.join(fake, "started"))
      expect(verbs.last).to eq("release")
    end

    it "the caller ignores, as nohup ignores HUP, does not end the command" do
      hangup = "trap '' HUP; exec \"$@\""
      pid = Process.spawn(environment, "sh", "-c", hangup, "sh", RbConfig.ruby, script,
                          "sh", "-c", "touch #{fake}/started; sleep 1; exit 5")
      Timeout.timeout(20) { sleep 0.05 until File.exist?(File.join(fake, "started")) }
      Process.kill("HUP", pid)
      expect(finish(pid).exitstatus).to eq(5)
    end
  end

  it "holds a real lock while the command runs, and gives it back", :aggregate_failures do
    skip "no Redis on #{RedisHelpers::TEST_REDIS_URL}" unless redis_reachable?(RedisHelpers::TEST_REDIS_URL)

    real = { "ALL_CORES_REDIS_URL" => RedisHelpers::TEST_REDIS_URL, "HOME" => fake, "ALL_CORES_HELD" => nil }
    dry_run = [RbConfig.ruby, source, "-n", "true"]
    output, = Open3.capture2e(real, RbConfig.ruby, source, "-w", "a demo", *dry_run)
    expect(output).to match(/HELD.*all-cores.*running a demo/m)
    expect(Open3.capture2e(real, *dry_run).first).to include("FREE")
  end
end
