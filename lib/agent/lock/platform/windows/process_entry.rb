# frozen_string_literal: true

module Agent
  module Lock
    module Platform
      class Windows
        # One row of a Toolhelp process snapshot, and the arithmetic that
        # reads one out of a `PROCESSENTRY32W`: kept apart from {Api} so it
        # can be checked on any platform.
        #
        # A process that has exited while somebody still holds a handle to
        # it (often the parent that spawned it and never waited) stays in the
        # snapshot with no threads, and `GetProcessTimes` still answers for
        # it, so {#running?} is what tells it from a live one.
        ProcessEntry = Data.define(:pid, :parent, :name, :threads) do
          # @param pid [Integer]
          # @param parent [Integer] `th32ParentProcessID`, which may name a
          #   parent that exited and whose pid was handed out again
          # @param name [String] the executable's name
          # @param threads [Integer] `cntThreads`; zero for a process that has exited
          def initialize(pid:, parent:, name:, threads: 1) = super

          # @return [Boolean] false for a process that has exited and is only held open
          def running? = threads.positive?

          class << self
            # `MAX_PATH` wide characters of `szExeFile`.
            NAME_BYTES = 260 * 2

            # FILETIME counts 100 ns ticks from 1601; this is 1970.
            EPOCH = 116_444_736_000_000_000

            # Where `PROCESSENTRY32W`'s fields sit. `th32DefaultHeapID` is a
            # `ULONG_PTR`, so the fields after it move with the pointer size.
            #
            # @param pointer [Integer] the pointer size: 8, or 4 on 32-bit Ruby
            # @return [Hash{Symbol => Integer}] :pid, :threads, :parent, :name and :size, in bytes
            def layout(pointer)
              heap = pointer == 8 ? 16 : 12
              threads = heap + pointer + 4
              parent = threads + 4
              name = parent + 12
              { pid: 8, threads: threads, parent: parent, name: name, size: align(name + NAME_BYTES, pointer) }
            end

            # @param bytes [String] one `PROCESSENTRY32W`, as the call filled it
            # @param pointer [Integer] the pointer size it was laid out for
            # @return [ProcessEntry]
            def decode(bytes, pointer)
              at = layout(pointer)
              new(pid: dword(bytes, at[:pid]), parent: dword(bytes, at[:parent]),
                  name: wide(bytes.byteslice(at[:name], NAME_BYTES)), threads: dword(bytes, at[:threads]))
            end

            # @param filetime [Integer] 100 ns ticks since 1601-01-01 UTC
            # @return [Time] UTC, to the second
            def time(filetime) = Time.at((filetime - EPOCH) / 10_000_000).utc

            private

            # Through Ruby's own transcoder, so that a name outside the BMP
            # (a surrogate pair) decodes as one character, and a lone
            # surrogate becomes U+FFFD rather than an invalid string that
            # raises in `downcase`.
            #
            # @param bytes [String] `szExeFile`, NUL-terminated UTF-16LE
            # @return [String] UTF-8
            def wide(bytes)
              text = bytes.dup.force_encoding(Encoding::UTF_16LE)
              text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).split("\0", 2).first.to_s
            end

            # @return [Integer]
            def dword(bytes, offset) = bytes.byteslice(offset, 4).unpack1("L<")

            # @return [Integer] `size` rounded up to a multiple of `to`
            def align(size, to) = (size + to - 1) / to * to
          end
        end
      end
    end
  end
end
