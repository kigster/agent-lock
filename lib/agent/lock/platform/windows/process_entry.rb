# frozen_string_literal: true

module Agent
  module Lock
    module Platform
      class Windows
        # One row of a Toolhelp process snapshot, and the arithmetic that
        # reads one out of a `PROCESSENTRY32W`: kept apart from {Api} so it
        # can be checked on any platform.
        ProcessEntry = Data.define(:pid, :parent, :name) do
          class << self
            # `MAX_PATH` wide characters of `szExeFile`.
            NAME_BYTES = 260 * 2

            # FILETIME counts 100 ns ticks from 1601; this is 1970.
            EPOCH = 116_444_736_000_000_000

            # Where `PROCESSENTRY32W`'s fields sit. `th32DefaultHeapID` is a
            # `ULONG_PTR`, so the fields after it move with the pointer size.
            #
            # @param pointer [Integer] the pointer size: 8, or 4 on 32-bit Ruby
            # @return [Hash{Symbol => Integer}] :pid, :parent, :name and :size, in bytes
            def layout(pointer)
              heap = pointer == 8 ? 16 : 12
              parent = heap + pointer + 8
              name = parent + 12
              { pid: 8, parent: parent, name: name, size: align(name + NAME_BYTES, pointer) }
            end

            # @param bytes [String] one `PROCESSENTRY32W`, as the call filled it
            # @param pointer [Integer] the pointer size it was laid out for
            # @return [ProcessEntry]
            def decode(bytes, pointer)
              at = layout(pointer)
              wide = bytes.byteslice(at[:name], NAME_BYTES).unpack("S<*")
              name = wide.take_while(&:positive?).pack("U*")
              new(pid: dword(bytes, at[:pid]), parent: dword(bytes, at[:parent]), name: name)
            end

            # @param filetime [Integer] 100 ns ticks since 1601-01-01 UTC
            # @return [Time] UTC, to the second
            def time(filetime) = Time.at((filetime - EPOCH) / 10_000_000).utc

            private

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
