# frozen_string_literal: true

module Agent
  module Lock
    module Platform
      class Windows
        # The Win32 calls {Windows} needs, through fiddle. Only ever loaded on
        # Windows, and only checked there (the `windows` CI job). Any call
        # that cannot be made raises {Unanswerable}, or answers nil for a
        # value that is simply not there.
        class Api
          # `CreateToolhelp32Snapshot` flag: include every process.
          TH32CS_SNAPPROCESS = 0x2

          # `OpenProcess` access right enough for `GetProcessTimes`, granted
          # even for processes of other users.
          PROCESS_QUERY_LIMITED_INFORMATION = 0x1000

          # What `OpenProcess` fails with for a pid that is not running.
          ERROR_INVALID_PARAMETER = 87

          # `SystemTimeOfDayInformation`, the `NtQuerySystemInformation` class
          # that fills a `SYSTEM_TIMEOFDAY_INFORMATION`, see {TimeOfDay}.
          SYSTEM_TIME_OF_DAY_INFORMATION = 3

          # Read the 64-bit registry view, even from a 32-bit Ruby.
          KEY_WOW64_64KEY = 0x0100

          # The key under `HKEY_LOCAL_MACHINE` that holds `MachineGuid`.
          MACHINE_KEY = "SOFTWARE\\Microsoft\\Cryptography"

          # @return [Array<ProcessEntry>] every process running now
          # @raise [Unanswerable] when no snapshot can be taken
          def processes
            snapshot = call(:CreateToolhelp32Snapshot, TH32CS_SNAPPROCESS, 0)
            raise Unanswerable, "CreateToolhelp32Snapshot failed" if invalid?(snapshot)

            begin
              walk(snapshot)
            ensure
              call(:CloseHandle, snapshot)
            end
          end

          # @param pid [Integer]
          # @return [Integer, nil] the creation FILETIME; nil when the
          #   process exited after the snapshot
          # @raise [Unanswerable] when it is running and cannot be opened
          def created(pid)
            handle = call(:OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION, 0, pid)
            return gone_or_refused(pid) if handle.null?

            begin
              times = buffer(32)
              ok = call(:GetProcessTimes, handle, times, times + 8, times + 16, times + 24)
              raise Unanswerable, "GetProcessTimes(#{pid}) failed" if ok.zero?

              times[0, 8].unpack1("Q<")
            ensure
              call(:CloseHandle, handle)
            end
          end

          # @return [Integer, nil] the FILETIME this machine booted at, see {TimeOfDay.boot}
          def boot_time
            info = buffer(TimeOfDay::SIZE)
            status = call(:NtQuerySystemInformation, SYSTEM_TIME_OF_DAY_INFORMATION, info, TimeOfDay::SIZE, nil)
            status.zero? ? TimeOfDay.boot(info[0, TimeOfDay::SIZE]) : nil
          rescue Unanswerable
            nil
          end

          # @return [String, nil] `HKLM\SOFTWARE\Microsoft\Cryptography\MachineGuid`
          def machine_guid
            require "win32/registry"
            access = ::Win32::Registry::KEY_READ | KEY_WOW64_64KEY
            ::Win32::Registry::HKEY_LOCAL_MACHINE.open(MACHINE_KEY, access) { |key| key["MachineGuid"] }
          rescue LoadError, StandardError
            nil
          end

          # Signatures: [library, argument types, return type].
          SIGNATURES = {
            CreateToolhelp32Snapshot: ["kernel32", %i[int int], :pointer],
            Process32FirstW: ["kernel32", %i[pointer pointer], :int],
            Process32NextW: ["kernel32", %i[pointer pointer], :int],
            OpenProcess: ["kernel32", %i[int int int], :pointer],
            GetProcessTimes: ["kernel32", %i[pointer pointer pointer pointer pointer], :int],
            CloseHandle: ["kernel32", %i[pointer], :int],
            NtQuerySystemInformation: ["ntdll", %i[int pointer int pointer], :int]
          }.freeze
          private_constant :SIGNATURES

          private

          # @param snapshot [Fiddle::Pointer]
          # @return [Array<ProcessEntry>]
          def walk(snapshot)
            size = ProcessEntry.layout(pointer_size)[:size]
            entry = buffer(size)
            found = []
            more = filled?(entry, size) { call(:Process32FirstW, snapshot, entry) }
            while more
              found << ProcessEntry.decode(entry[0, size], pointer_size)
              more = filled?(entry, size) { call(:Process32NextW, snapshot, entry) }
            end
            found
          end

          # Each call needs `dwSize` set first.
          #
          # @return [Boolean] whether the call filled the entry
          def filled?(entry, size)
            entry[0, 4] = [size].pack("L<")
            !yield.zero?
          end

          # @return [nil] for a pid that is no longer there
          # @raise [Unanswerable] for one that is there and refused us
          def gone_or_refused(pid)
            error = fiddle.win32_last_error
            return nil if error == ERROR_INVALID_PARAMETER

            raise Unanswerable, "OpenProcess(#{pid}) failed with #{error}"
          end

          # @param handle [Fiddle::Pointer]
          # @return [Boolean] INVALID_HANDLE_VALUE, which is -1
          def invalid?(handle) = [-1, (1 << (8 * pointer_size)) - 1].include?(handle.to_i)

          # @return [Fiddle::Pointer] zeroed, freed with the object
          def buffer(size)
            fiddle::Pointer.malloc(size, fiddle::RUBY_FREE).tap { |memory| memory[0, size] = "\0" * size }
          end

          # @param name [Symbol] a key of {SIGNATURES}
          # @return [Integer, Fiddle::Pointer]
          # @raise [Unanswerable] when fiddle or the library cannot be loaded
          def call(name, *) = function(name).call(*)

          # @return [Fiddle::Function]
          def function(name)
            @functions ||= {}
            @functions[name] ||= begin
              library, takes, gives = SIGNATURES.fetch(name)
              fiddle::Function.new(handle(library)[name.to_s], takes.map { type(it) }, type(gives), abi)
            end
          rescue StandardError => e
            raise Unanswerable, "cannot call #{name}: #{e.message}"
          end

          # @return [Fiddle::Handle]
          def handle(library) = (@handles ||= {})[library] ||= fiddle.dlopen(library)

          # @return [Integer] a fiddle type constant
          def type(name) = name == :pointer ? fiddle::TYPE_VOIDP : fiddle::TYPE_INT

          # @return [Integer] stdcall on 32-bit Windows; the one convention on 64-bit
          def abi = defined?(fiddle::Function::STDCALL) ? fiddle::Function::STDCALL : fiddle::Function::DEFAULT

          # @return [Integer] 8, or 4 on 32-bit Ruby
          def pointer_size = fiddle::SIZEOF_VOIDP

          # @return [Module] Fiddle, loaded on first use
          # @raise [Unanswerable] when it cannot be loaded
          def fiddle
            require "fiddle"
            ::Fiddle
          rescue LoadError => e
            raise Unanswerable, "fiddle is not available: #{e.message}"
          end
        end
      end
    end
  end
end
