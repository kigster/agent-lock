# frozen_string_literal: true

require_relative "posix"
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
        # @return [Integer, nil] nil for a process that is gone
        # @raise [Unanswerable] when the process table cannot be read
        def parent_of(pid) = entry(pid)&.parent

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

        # @return [String, nil] `MachineGuid`, the same across reboots
        def machine = remember(:machine) { @api.machine_guid }

        # A scope typed with backslashes (`lib\billing\**`) is the same
        # scope as with slashes. A drive letter (`C:/repo/lib`) needs nothing:
        # Ruby reads it as an absolute path.
        #
        # @param path [String]
        # @return [String]
        def portable(path) = path.tr("\\", "/")

        private

        # @return [Array<ProcessEntry>] every process still running; one that
        #   exited and is only held open by a handle is gone
        def processes = @api.processes.select(&:running?)

        # @param pid [Integer, nil]
        # @return [ProcessEntry, nil]
        def entry(pid) = pid && processes.find { |each| each.pid == pid }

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
