# frozen_string_literal: true

require_relative "posix"
require_relative "windows/wide_string"
require_relative "windows/process_entry"
require_relative "windows/time_of_day"
require_relative "windows/api"

module Agent
  module Lock
    module Platform
      # Windows: the process table from a Toolhelp snapshot, start times
      # from `GetProcessTimes`, the machine from the registry's
      # `MachineGuid` and the boot session from the boot time, all through
      # {Api}. Whatever {Api} cannot read is "cannot tell", never "gone".
      class Windows
        # Process names skipped while walking up to the session's own
        # process, compared without case: the Windows shells, and the POSIX
        # ones as Git Bash and MSYS2 name them (`bash.exe`).
        SHELLS = %w[cmd.exe powershell.exe pwsh.exe].freeze

        # @param api [Api, #processes, #created, #boot_time, #machine_guid]
        #   the Win32 calls; a spec passes a fake
        def initialize(api: Api.new)
          @api = api
          @memo = {}
        end

        # @param pid [Integer]
        # @return [String, nil] the executable's name, `claude.exe`; nil for a process that is gone
        # @raise [Unanswerable] when the process table cannot be read
        def command(pid) = entry(pid)&.name

        # @param pid [Integer]
        # @return [Integer, nil] nil for a process that is gone, or whose
        #   parent is gone, see {#parent}
        # @raise [Unanswerable] when the process table cannot be read
        def parent_of(pid) = parent(entry(pid))

        # The process and its ancestors, nearest first, all read from one
        # snapshot, taken when the walk starts. Asked one question at a time,
        # a walk of ten hops took twenty snapshots, and a process's name and
        # its parent could come from two different ones.
        #
        # @param pid [Integer]
        # @yieldparam ancestor [Ancestor]
        # @return [Enumerator, nil] an Enumerator without a block
        # @raise [Unanswerable] when the process table cannot be read
        def lineage(pid)
          return enum_for(__method__, pid) unless block_given?

          table = processes.to_h { [it.pid, it] }
          seen = {}
          while (process = table[pid]) && !seen[pid]
            seen[pid] = true
            pid = parent(process)
            yield Ancestor.new(pid: process.pid, parent: pid, name: process.name)
          end
        end

        # @param pid [Integer]
        # @return [String, nil] ISO 8601, UTC, to the second; nil for a process that is gone
        # @raise [Unanswerable] when the process is listed but its times cannot be read
        def started_at(pid)
          return nil if entry(pid).nil?

          created = @api.created(pid)
          created && ProcessEntry.time(created).iso8601
        end

        # @param name [String] a process name, as {#command} gives it
        # @return [Boolean]
        def shell?(name)
          text = name.to_s.downcase.delete_prefix("-")
          SHELLS.include?(text) || Posix::SHELLS.include?(text.delete_suffix(".exe"))
        end

        # @return [String, nil] the machine and the moment it booted, new on
        #   every boot; nil when the boot time cannot be read
        def boot_session
          remember(:boot_session) do
            booted = @api.boot_time
            booted && [machine, booted].compact.join("/")
          end
        end

        # @return [String, nil] the boot session: Windows has no pid
        #   namespaces, so the machine and its boot time name the kernel
        #   every process on it shares (see Locality)
        def boot_id = boot_session

        # @return [String, nil] `MachineGuid`, hashed (see Posix.fingerprint):
        #   the same across reboots, and never the GUID itself
        def machine = remember(:machine) { Posix.fingerprint(@api.machine_guid) }

        # A scope typed with backslashes (`lib\billing\**`) is the same
        # scope as with slashes. A drive letter (`C:/repo/lib`) needs nothing:
        # Ruby reads it as an absolute path.
        #
        # @param path [String]
        # @return [String]
        def portable(path) = path.tr("\\", "/")

        # `MoveFileEx` refuses to replace a file while any other handle is
        # open on it, whatever that handle's sharing mode, so an EACCES from
        # a rename is usually a reader that will be gone in a moment.
        #
        # @return [Boolean] true
        def contended_rename? = true

        private

        # @return [Array<ProcessEntry>] every process still running; one that
        #   exited and is only held open by a handle is gone
        def processes = @api.processes.select(&:running?)

        # @param pid [Integer, nil]
        # @return [ProcessEntry, nil]
        def entry(pid) = pid && processes.find { |each| each.pid == pid }

        # Windows never reparents. `th32ParentProcessID` can name a parent
        # that exited, and its pid may since belong to a stranger, which the
        # walk up to the session would then sign the lock with. A parent is
        # older than its child, so one that is not is somebody else.
        #
        # @param process [ProcessEntry, nil]
        # @return [Integer, nil] nil when there is none, or it is not the
        #   process that started this one; the pid as listed when the start
        #   times cannot be read
        def parent(process)
          parent = process&.parent
          return nil if parent.nil? || parent.zero?

          parent if older?(parent, process.pid)
        rescue Unanswerable
          parent
        end

        # @param parent [Integer]
        # @param child [Integer]
        # @return [Boolean] false when either is gone
        # @raise [Unanswerable] when either is listed but cannot be opened
        def older?(parent, child)
          born = @api.created(child)
          before = @api.created(parent)
          !born.nil? && !before.nil? && before <= born
        end

        # @param name [Symbol]
        # @return [String, nil] the block's answer, kept for the life of the process
        def remember(name)
          return @memo[name] if @memo.key?(name)

          value = yield.to_s.strip
          @memo[name] = value.empty? ? nil : value
        rescue Unanswerable
          @memo[name] = nil
        end
      end
    end
  end
end
