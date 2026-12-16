# frozen_string_literal: true

require "openssl"

require_relative "ancestor"

module Agent
  module Lock
    module Platform
      # The process questions on macOS and Linux, asked of `ps` rather than
      # /proc so both answer them the same way. The node reads are each
      # subclass's own; this class answers them with nil, "cannot tell".
      class Posix
        # Process names skipped while walking up to the session's own
        # process: every agent command runs in a fresh shell, so a shell is
        # never the session itself.
        SHELLS = %w[sh bash zsh ksh csh tcsh fish dash].freeze

        # The environment `ps` reads a start time under. Left to the caller's
        # own, `ps` prints it in that time zone and locale, so a command run
        # under another TZ or LC_TIME read a different start time for the same
        # process, took a live holder for dead, and reaped its lock.
        FIXED_CLOCK = { "LC_ALL" => "C", "TZ" => "UTC" }.freeze

        # The key a machine id is hashed with before it is written anywhere.
        # A lock only needs to tell one machine from another, and systemd's
        # machine-id(5) asks that the id itself never be published: a lock in
        # a shared Redis, or in `--json`, would publish it.
        MACHINE_KEY = "agent-lock machine"

        # Every platform's `machine` goes through this, Windows included, so
        # no raw machine id is ever written into a lock.
        #
        # @param id [String, nil] a raw machine id
        # @return [String, nil] its HMAC-SHA256 under {MACHINE_KEY}, 32 hex
        #   digits: equal for equal ids, and not the id
        def self.fingerprint(id) = id && OpenSSL::HMAC.hexdigest("SHA256", MACHINE_KEY, id)[0, 32]

        # `ps -o lstart=` under {FIXED_CLOCK}, e.g. "Sat Nov 28 21:57:53 2026".
        LSTART = /\A[A-Z][a-z]{2} (?<month>[A-Z][a-z]{2}) +(?<day>\d+) (?<clock>\d\d:\d\d:\d\d) (?<year>\d{4})\z/

        # @param pid [Integer]
        # @return [String, nil] the executable's name, without its path; nil for a process that is gone
        # @raise [Unanswerable] when `ps` cannot run
        def command(pid)
          value = ps(pid, "comm")
          value && File.basename(value)
        end

        # @param pid [Integer]
        # @return [Integer, nil] nil for a process that is gone
        # @raise [Unanswerable] when `ps` cannot run
        def parent_of(pid)
          value = ps(pid, "ppid")
          value && Integer(value, exception: false)
        end

        # The process and its ancestors, nearest first, asked of `ps` one
        # step at a time, as the caller walks: a walk that stops at the first
        # hop asks nothing about the rest.
        #
        # @param pid [Integer]
        # @yieldparam ancestor [Ancestor]
        # @return [Enumerator, nil] an Enumerator without a block
        # @raise [Unanswerable] when `ps` cannot run
        def lineage(pid)
          return enum_for(__method__, pid) unless block_given?

          seen = {}
          while pid&.positive? && !seen[pid]
            seen[pid] = true
            name = command(pid) or break
            parent = parent_of(pid)
            yield Ancestor.new(pid:, parent:, name:)
            pid = parent
          end
        end

        # When the process started, which is what tells a live process from a
        # different one that inherited its recycled pid. The same string for
        # one process whatever the caller's time zone and locale.
        #
        # @param pid [Integer]
        # @return [String, nil] ISO 8601, UTC, or what `ps` printed when that
        #   is not a date this reads; nil for a process that is gone
        # @raise [Unanswerable] when `ps` cannot run
        def started_at(pid)
          text = ps(pid, "lstart", env: FIXED_CLOCK)
          date = LSTART.match(text.to_s)
          return text if date.nil?

          Time.utc(date[:year], date[:month], date[:day], *date[:clock].split(":")).iso8601
        end

        # @param name [String] a process name, as {#command} gives it
        # @return [Boolean]
        def shell?(name) = SHELLS.include?(name.to_s.delete_prefix("-"))

        # @return [String, nil] the process table this process can ask; nil
        #   when it cannot be read
        def boot_session = nil

        # @return [String, nil] this machine, the same across reboots; nil
        #   when it cannot be read
        def machine = nil

        # @param path [String] a path or glob as typed
        # @return [String] the same: a backslash is a glob escape here, not a separator
        def portable(path) = path

        # @return [Boolean] false: a rename here replaces an open file, so
        #   an EACCES from one is a real refusal, not somebody reading it
        def contended_rename? = false

        # @return [String, nil] the running kernel, new on every boot and
        #   shared by every namespace and container on it; nil when it
        #   cannot be read
        def boot_id = nil

        private

        # Nothing printed means the process is gone only when this `ps`
        # answers the question at all. One that rejects the options (BusyBox,
        # on Alpine) prints nothing for every pid, and reading that as "gone"
        # reaped every live holder's lock.
        #
        # @param pid [Integer, nil]
        # @param field [String] a `ps -o` keyword, e.g. "comm"
        # @param env [Hash{String => String}] set for `ps` on top of the caller's own
        # @return [String, nil] the field, or nil for a process that is gone
        # @raise [Unanswerable] when `ps` cannot run, or does not answer `field`
        def ps(pid, field, env: {})
          return nil if pid.nil?

          out = query(pid, field, env)
          return out unless out.empty?
          return nil if answers?(field, env)

          raise Unanswerable, "ps does not answer -o #{field}="
        rescue SystemCallError => e
          raise Unanswerable, "cannot run ps: #{e.message}"
        end

        # @param pid [Integer]
        # @param field [String]
        # @param env [Hash{String => String}]
        # @return [String] what `ps` printed, stripped
        def query(pid, field, env)
          IO.popen(env, ["ps", "-p", pid.to_s, "-o", "#{field}="], err: File::NULL, &:read).to_s.strip
        end

        # Asked once per field, of this very process, which is certainly running.
        #
        # @param field [String]
        # @param env [Hash{String => String}]
        # @return [Boolean] whether this `ps` answers `field`
        def answers?(field, env)
          @answers ||= {}
          @answers.fetch(field) { @answers[field] = !query(Process.pid, field, env).empty? }
        end

        # Runs a command once per process and keeps its answer.
        #
        # @param name [Symbol] the memo slot
        # @return [String, nil]
        def remember(name)
          @memo ||= {}
          return @memo[name] if @memo.key?(name)

          @memo[name] = presence(yield)
        rescue SystemCallError, IOError
          @memo[name] = nil
        end

        # @param id [String, nil] a raw machine id
        # @return [String, nil] see {.fingerprint}
        def fingerprint(id) = Posix.fingerprint(id)

        # @param command [Array<String>]
        # @return [String] what it printed
        def run(*command) = IO.popen(command, err: File::NULL, &:read).to_s

        # @param value [String, nil]
        # @return [String, nil] stripped, or nil when blank
        def presence(value)
          text = value.to_s.strip
          text.empty? ? nil : text
        end
      end
    end
  end
end
