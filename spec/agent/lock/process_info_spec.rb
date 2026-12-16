# frozen_string_literal: true

require "time"

# Real processes and the real `ps`, read under real TZ and locale settings: a
# stubbed process table would only say what the stub says.
RSpec.describe Agent::Lock::ProcessInfo do
  # What a 4.0.0 gem stored: `ps -o lstart=` as printed under the caller's own
  # time zone and locale.
  #
  # @param pid [Integer]
  # @param env [Hash{String => String}] the environment the 4.0.0 gem ran in
  # @return [String]
  def lstart_of(pid, env)
    with_env(env) { IO.popen(["ps", "-p", pid.to_s, "-o", "lstart="], err: File::NULL, &:read).strip }
  end

  # @return [Integer] the pid of a process that has exited
  def dead_pid
    Process.spawn("true").tap { |pid| Process.wait(pid) }
  end

  # @param instant [Time]
  # @return [String] that instant the way `ps -o lstart=` prints it
  def as_lstart(instant) = instant.strftime("%a %b %e %H:%M:%S %Y")

  describe ".started_at" do
    it "reads one start time for one pid, whatever TZ and locale the reader runs under" do
      readers = [{ "TZ" => "UTC" }, { "TZ" => "America/Los_Angeles" }, { "LC_ALL" => "de_DE.UTF-8" }]

      readings = readers.map { |env| with_env(env) { described_class.started_at(Process.pid) } }

      expect(readings.uniq.size).to eq(1)
    end

    it "is the instant the process started, in ISO 8601 and UTC", :posix do
      pid = Process.spawn("sleep", "30")
      reading = with_env("TZ" => "Asia/Kolkata") { described_class.started_at(pid) }

      aggregate_failures do
        expect(reading).to match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/)
        expect(Time.iso8601(reading)).to be_within(5).of(Time.now)
      end
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end

    it "is nil for a process that is gone" do
      expect(described_class.started_at(dead_pid)).to be_nil
    end

    # nil would read as "the process is gone", and the lock would be reaped
    # from under a live holder.
    it "keeps what ps printed when that is not a date it can read", :posix do
      allow(Agent::Lock::Platform.current).to receive(:ps).and_return("since the epoch")

      expect(described_class.started_at(Process.pid)).to eq("since the epoch")
    end
  end

  describe ".alive?" do
    let(:born) { described_class.started_at(Process.pid) }

    it "knows a process by the start time recorded for it under another TZ" do
      recorded = with_env("TZ" => "America/Los_Angeles") { described_class.started_at(Process.pid) }

      expect(with_env("TZ" => "UTC") { described_class.alive?(Process.pid, started_at: recorded) }).to be(true)
    end

    it "does not take a recycled pid for the process that held it" do
      earlier = (Time.iso8601(born) - 3600).iso8601

      expect(described_class.alive?(Process.pid, started_at: earlier)).to be(false)
    end

    it "is false for a process that is gone, whatever was recorded" do
      pid = dead_pid

      aggregate_failures do
        expect(described_class.alive?(pid)).to be(false)
        expect(described_class.alive?(pid, started_at: born)).to be(false)
        expect(described_class.alive?(pid, started: as_lstart(Time.iso8601(born)))).to be(false)
      end
    end

    it "takes a running pid at its word when nothing was recorded" do
      expect(described_class.alive?(Process.pid, started_at: "", started: "")).to be(true)
    end

    # A 4.0.0 gem stored the start time as `ps` printed it, in a time zone and
    # a language the record does not name. Reading it as a failed match would
    # reap every live holder's lock on the first command after an upgrade.
    describe "with the start time a 4.0.0 gem recorded" do
      writers = [
        { "TZ" => "UTC" }, { "TZ" => "America/Los_Angeles" }, { "TZ" => "Asia/Kolkata" },
        { "TZ" => "Asia/Kathmandu" }, { "TZ" => "Pacific/Kiritimati" }, { "TZ" => "Etc/GMT+12" },
        { "LC_ALL" => "de_DE.UTF-8" }, { "LC_ALL" => "ja_JP.UTF-8" }, { "LC_ALL" => "ko_KR.UTF-8" },
        { "LC_ALL" => "fa_IR.UTF-8", "TZ" => "Asia/Tehran" }
      ]

      writers.each do |writer|
        it "knows a live process recorded under #{writer.map { |pair| pair.join("=") }.join(" ")}" do
          recorded = lstart_of(Process.pid, writer)
          alive = with_env("TZ" => "Europe/Berlin") { described_class.alive?(Process.pid, started: recorded) }

          expect(alive).to be(true)
        end
      end

      it "does not take a recycled pid for the process that held it" do
        instant = Time.iso8601(born)
        others = [instant - 7, instant + 61, instant - (3 * 86_400), instant - (366 * 86_400)]

        expect(others.map { |other| described_class.alive?(Process.pid, started: as_lstart(other)) }).to all(be(false))
      end

      it "does not match a record that names no time at all" do
        expect(described_class.alive?(Process.pid, started: "no-such-start")).to be(false)
      end

      # Without an instant to compare, the pid is the only evidence left, as
      # it is for a record that names no start time.
      it "takes a running pid at its word when ps prints no date it can read", :posix do
        allow(Agent::Lock::Platform.current).to receive(:ps).and_return("since the epoch")

        expect(described_class.alive?(Process.pid, started: "Sat Nov 28 13:57:53 2026")).to be(true)
      end
    end
  end
end
