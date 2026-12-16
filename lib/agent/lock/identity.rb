# frozen_string_literal: true

require "etc"
require "socket"
require "digest"

module Agent
  module Lock
    # Who is asking, and whether they are still around.
    #
    # A lock is worthless unless the holder gives the same answer every time it
    # is asked. The obvious answer, this process's own pid, is the wrong one: an
    # agent harness runs each command in a shell of its own, so a lock acquired
    # by one invocation could never be released by the next. The identity has to
    # belong to the session, not to the process that happens to be speaking for
    # it right now.
    #
    # In order of preference:
    #
    #   AGENT_ID             what a human or a harness set on purpose
    #   session name         what a library caller named its session (`session_name:`)
    #   CLAUDE_SESSION_ID    the session, which survives --resume
    #   fingerprint          the first ancestor process that is not a shell
    #
    # The fingerprint is the fallback that needs explaining. Walking up from
    # this process, the shells are throwaway and the thing above them is not:
    # the `claude` or `codex` process driving the session, or the terminal a
    # human is typing in. Its pid and start time, hashed, are stable for as
    # long as that session lives and different for anybody else's.
    class Identity
      # How many ancestors the walk climbs before giving up, so a process
      # tree of nothing but shells cannot loop it forever.
      MAX_HOPS = 10

      class << self
        # Deliberately not memoized. A forked CLI computes this once and dies,
        # but the same code runs inside a long-lived process during the specs
        # and inside any harness that loads the library, where a cached answer
        # would outlive the environment it was computed from.
        #
        # @return [Identity]
        def current = new

        # The ancestry walk, on the other hand, cannot change while this
        # process lives, and it costs two `ps` calls per hop.
        #
        # @return [Integer]
        def session_pid = @session_pid ||= yield
      end

      # @param env [Hash]
      # @param liveness_pid [Integer, nil] the process a lock lives and dies
      #   with. nil is the session's own process, found by walking up from
      #   the parent past the shells, which is right for the CLI, where the
      #   parent is the agent's throwaway shell. An in-process caller passes
      #   its own pid: walking up from a library host finds the host's
      #   parent, which outlives a crashed host and keeps its locks from ever
      #   being reaped. It is evidence only. The name a lock is signed with,
      #   and the parent inferred from it, still come from the session, so a
      #   script an agent runs is the same holder as that agent's `alock`.
      # @param session_name [String, nil] the session's name, used as given
      #   in place of `CLAUDE_SESSION_ID` and the fingerprint: a plan id, a
      #   job id. A session known by name alone is tied to no process, so
      #   its evidence carries no pid and its locks are trusted for the
      #   stale window from their last write: see {Record#expired?}
      def initialize(env: ENV, liveness_pid: nil, session_name: nil)
        @env = env
        @liveness_pid = liveness_pid
        @session_name = session_name
      end

      # @return [String] the holder name written into a lock
      def id
        @id ||= explicit || session || fingerprint
      end

      # The session that spawned this one: AGENT_PARENT_ID when a harness says
      # so, and otherwise inferred.
      #
      # The inference exists because Claude Code runs a sub-agent inside its
      # parent's own process and sets nothing to tell them apart, so without it
      # every sub-agent resolved to its parent's fingerprint and none of them
      # could ever block another. A sub-agent's one distinguishing mark is the
      # AGENT_ID it was told to use. When that differs from what this session
      # would answer to without it, the session is, by elimination, the
      # parent.
      #
      # A holder can also say it has none: AGENT_PARENT_ID set, and empty. A
      # top-level service that names itself is otherwise taken for a child of
      # whatever terminal or agent started it, and a lock that session holds
      # would not block it.
      #
      # @return [String, nil]
      def parent_id
        return @parent_id if defined?(@parent_id)

        @parent_id = parentless? ? nil : declared_parent || inferred_parent
      end

      # Where #id came from, so a session can check what it is being taken for
      # before a lock is written under the wrong name.
      #
      # @return [Symbol] :explicit, :session or :fingerprint
      def source
        return :explicit if explicit
        return :session if session

        :fingerprint
      end

      # Where #parent_id came from. An inferred parent is a guess a human may
      # want to overrule with AGENT_PARENT_ID, so it is reported as one.
      #
      # A parent declared absent is told apart from one there was nothing to
      # infer: an AGENT_PARENT_ID exported empty by accident looks the same
      # in a lock record, and this is where it can be seen.
      #
      # @return [Symbol, nil] :explicit, :inferred, :none when the holder
      #   said it has no parent, or nil when there is none to infer
      def parent_source
        return :none if parentless?
        return :explicit if declared_parent

        :inferred if parent_id
      end

      # Evidence, not identity: enough to ask later whether the holder is still
      # running. The pid alone is not enough, since pids are reused. The node
      # matters because a lock store can be shared by many machines: the
      # boot session says which process table can be asked about the pid,
      # and the machine tells a reboot from another node. The host name is
      # for people to read; cloned machines share one.
      #
      # @return [Hash{Symbol => Object}]
      def evidence
        pid = @liveness_pid || (session_pid unless @session_name)
        platform = Platform.current
        { pid: pid, started_at: ProcessInfo.started_at(pid), host: Socket.gethostname,
          machine: platform.machine, boot_session: platform.boot_session }
      end

      private

      # @return [String, nil] AGENT_ID, when set to something
      def explicit = presence(@env["AGENT_ID"])

      # @return [String, nil] AGENT_PARENT_ID, when set to something
      def declared_parent = presence(@env["AGENT_PARENT_ID"])

      # @return [Boolean] whether AGENT_PARENT_ID is set and names nobody,
      #   which says "no parent" where unset says "work it out"
      def parentless? = @env.key?("AGENT_PARENT_ID") && declared_parent.nil?

      # What this session answers to when nobody names it, which is the
      # orchestrator's id. The session id counts as well as the fingerprint:
      # under a harness that exports CLAUDE_SESSION_ID the orchestrator's locks
      # carry that, and a parent inferred from the fingerprint alone would
      # match none of them. A session that named itself by its own fingerprint
      # is not its own child.
      #
      # @return [String, nil]
      def inferred_parent
        return nil unless explicit

        own = session || fingerprint
        own unless own == explicit
      end

      # @return [String, nil] the name the caller gave the session, else
      #   e.g. "session-1f4c8a02", from CLAUDE_SESSION_ID
      def session
        return @session_name if @session_name

        value = presence(@env["CLAUDE_SESSION_ID"])
        value && "session-#{value[0, 8]}"
      end

      # @return [String] e.g. "claude-1f4c8a02"
      def fingerprint
        pid = session_pid
        name = label(ProcessInfo.command(pid))
        digest = Digest::SHA256.hexdigest(
          [pid, ProcessInfo.started_at(pid), Etc.getpwuid(::Process.uid)&.name, Socket.gethostname].join("|")
        )
        "#{name}-#{digest[0, 8]}"
      end

      # A process may retitle itself: on macOS `ps -o comm=` reports a Claude
      # Code background job as `claude bg-spare`. A holder id with a space in
      # it cannot be pasted back into a shell, so only the first word is kept,
      # reduced to the characters an id may hold.
      #
      # @param command [String, nil] ProcessInfo.command
      # @return [String] e.g. "claude", or "agent" when nothing usable is left
      def label(command)
        word = command.to_s.split.first.to_s.gsub(/[^\w.-]/, "")
        word.empty? ? "agent" : word
      end

      # The first ancestor that is not a shell, which is the process that lasts
      # as long as the session does. One walk, so that on Windows every hop is
      # read from one snapshot of the process table.
      #
      # @return [Integer]
      def session_pid
        self.class.session_pid do
          pid = ::Process.ppid
          ProcessInfo.lineage(pid).each.with_index(1) do |ancestor, hop|
            break unless Platform.current.shell?(ancestor.name)
            break unless ancestor.parent && ancestor.parent > 1

            pid = ancestor.parent
            break if hop == MAX_HOPS
          end
          pid
        end
      end

      # @param value [String, nil]
      # @return [String, nil] the value stripped, or nil when blank
      def presence(value) = value.nil? || value.strip.empty? ? nil : value.strip
    end
  end
end
