# frozen_string_literal: true

module Agent
  module Lock
    module Platform
      class Windows
        # The NUL-terminated UTF-16LE strings the `W` Win32 calls take and
        # fill, kept apart from {Api} so the conversion can be checked on any
        # platform.
        module WideString
          module_function

          # @param text [String]
          # @return [String] binary, UTF-16LE, with its terminating NUL, as a
          #   `LPCWSTR` argument
          def encode(text) = "#{text}\0".encode(Encoding::UTF_16LE).b

          # Through Ruby's own transcoder, so that a character outside the
          # BMP (a surrogate pair) decodes as one character, and a lone
          # surrogate becomes U+FFFD rather than an invalid string that
          # raises in `downcase`.
          #
          # @param bytes [String] UTF-16LE, read up to its first NUL
          # @return [String] UTF-8
          def decode(bytes)
            text = bytes.dup.force_encoding(Encoding::UTF_16LE)
            text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).split("\0", 2).first.to_s
          end
        end
      end
    end
  end
end
