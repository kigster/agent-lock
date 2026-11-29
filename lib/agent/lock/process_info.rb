# frozen_string_literal: true

require "time"

require_relative "process_info/legacy_start"

module Agent
  module Lock
    # The three questions this gem asks the operating system about a process:
    # what it is called, who its parent is, and when it started.
    #
    # `ps` rather than /proc, because this has to work the same on macOS and on
    # Linux, and because none of it is on a hot path. Every answer is nil when
    # the process is gone, which callers read as "no longer running".
    module ProcessInfo
      # The environment `ps` reads a start time under. Left to the caller's
      # own, `ps` prints it in that time zone and locale, so a command run
      # under another TZ or LC_TIME read a different start time for the same
      # process, took a live holder for dead, and reaped its lock.
      FIXED_CLOCK = { "LC_ALL" => "C", "TZ" => "UTC" }.freeze

      # `ps -o lstart=` under {FIXED_CLOCK}, e.g. "Sat Nov 28 21:57:53 2026".
      LSTART = /\A[A-Z][a-z]{2} (?<month>[A-Z][a-z]{2}) +(?<day>\d+) (?<clock>\d\d:\d\d:\d\d) (?<year>\d{4})\z/

      module_function

      # @param pid [Integer]
      # @return [String, nil] the executable's name, without its path
      def command(pid)
        value = ps(pid, "comm")
        value && File.basename(value)
      end

      # @param pid [Integer]
      # @return [Integer, nil]
      def parent_of(pid)
        value = ps(pid, "ppid")
        value && Integer(value, exception: false)
      end

      # When the process started, which is what tells a live process from a
      # different one that inherited its recycled pid. The same string for
      # one process whatever the caller's time zone and locale.
      #
      # @param pid [Integer]
      # @return [String, nil] ISO 8601, UTC. What `ps` printed, when that is
      #   not a date this reads: nil would say the process is gone
      def started_at(pid)
        text = ps(pid, "lstart", env: FIXED_CLOCK)
        date = LSTART.match(text.to_s)
        return text if date.nil?

        Time.utc(date[:year], date[:month], date[:day], *date[:clock].split(":")).iso8601
      end

      # @param pid [Integer, nil]
      # @param started_at [String, nil] {.started_at}, as recorded when the lock was taken
      # @param started [String, nil] what a 4.0.0 gem recorded in its place,
      #   see {LegacyStart}. Read only when `started_at` is missing
      # @return [Boolean] whether that exact process is still running
      def alive?(pid, started_at: nil, started: nil)
        return false if pid.nil?

        now = ProcessInfo.started_at(pid)
        return false if now.nil?
        return now == started_at unless started_at.to_s.empty?
        return true if started.to_s.empty?

        LegacyStart.shows?(started, Time.iso8601(now))
      rescue ArgumentError
        # `ps` printed no date to compare with, so the pid is all there is,
        # as it is for a record that names no start time.
        true
      end

      # @param pid [Integer, nil]
      # @param field [String] a `ps -o` keyword, e.g. "comm"
      # @param env [Hash{String => String}] set for `ps` on top of the caller's own
      # @return [String, nil] the field, or nil for a process that is gone
      def ps(pid, field, env: {})
        return nil if pid.nil?

        out = IO.popen(env, ["ps", "-p", pid.to_s, "-o", "#{field}="], err: File::NULL, &:read)
        out = out.to_s.strip
        out.empty? ? nil : out
      rescue SystemCallError
        nil
      end
    end
  end
end
