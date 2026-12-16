# frozen_string_literal: true

require "time"

require_relative "platform"
require_relative "process_info/legacy_start"

module Agent
  module Lock
    # The three questions this gem asks about a process: what it is called,
    # who its parent is, and when it started. Asked of {Platform.current}.
    #
    # Every answer is nil when the process is gone, and nil too when the
    # platform cannot tell; only {.alive?} keeps the two apart, because
    # reading "cannot tell" as "gone" would reap every lock on a machine
    # with no `ps`.
    module ProcessInfo
      # See Platform::Posix::FIXED_CLOCK.
      FIXED_CLOCK = Platform::Posix::FIXED_CLOCK

      # See Platform::Posix::LSTART.
      LSTART = Platform::Posix::LSTART

      module_function

      # @param pid [Integer]
      # @return [String, nil] the executable's name, without its path
      def command(pid) = ask { Platform.current.command(pid) }

      # @param pid [Integer]
      # @return [Integer, nil]
      def parent_of(pid) = ask { Platform.current.parent_of(pid) }

      # @param pid [Integer]
      # @return [Enumerator<Platform::Ancestor>] the process and its
      #   ancestors, nearest first; it ends early, rather than raising, where
      #   the platform cannot tell. See Platform::Windows#lineage
      def lineage(pid)
        Enumerator.new do |out|
          Platform.current.lineage(pid) { out << it }
        rescue Platform::Unanswerable
          nil
        end
      end

      # @param pid [Integer, nil]
      # @return [String, nil] ISO 8601, UTC; see Platform::Posix#started_at
      def started_at(pid) = pid.nil? ? nil : ask { Platform.current.started_at(pid) }

      # @param pid [Integer, nil]
      # @param started_at [String, nil] {.started_at}, as recorded when the lock was taken
      # @param started [String, nil] what a 4.0.0 gem recorded in its place,
      #   see {LegacyStart}. Read only when `started_at` is missing
      # @return [Boolean, nil] whether that exact process is still running;
      #   nil when the platform cannot tell
      def alive?(pid, started_at: nil, started: nil)
        return false if pid.nil?

        now = Platform.current.started_at(pid)
        return false if now.nil?
        return now == started_at unless started_at.to_s.empty?
        return true if started.to_s.empty?

        LegacyStart.shows?(started, Time.iso8601(now))
      rescue Platform::Unanswerable
        nil
      rescue ArgumentError
        # `ps` printed no date to compare with, so the pid is all there is,
        # as it is for a record that names no start time.
        true
      end

      # @return [Object, nil] the block's answer, or nil when the platform cannot tell
      def ask
        yield
      rescue Platform::Unanswerable
        nil
      end
    end
  end
end
