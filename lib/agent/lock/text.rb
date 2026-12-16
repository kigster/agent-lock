# frozen_string_literal: true

require "shellwords"

module Agent
  module Lock
    # Text read from a store, made safe to print.
    #
    # A lock record is whatever some host sharing the store wrote, and a
    # shared Redis lets any process that can reach it write one. Printed raw,
    # its fields reach the operator's terminal and every log a harness keeps:
    # an escape sequence in an agent ID can clear the screen, rewrite lines
    # already printed, or show a link that goes somewhere else, and a scope
    # with `; curl ... | sh` in it turns a suggested `alock break` line into
    # a command somebody pastes. So every field goes through {.printable}
    # before it is printed, and through {.shell} when it lands inside a
    # command. The record itself is never rewritten: `release` and `break`
    # still have to match it exactly.
    module Text
      # C0 and C1 control characters, DEL, and the Unicode marks that reorder
      # how a line displays (the "Trojan Source" bidi overrides), which make
      # a line read differently from the bytes it holds.
      UNSAFE = /[[:cntrl:]‎‏‪-‮⁦-⁩]/

      module_function

      # @param value [#to_s] a field read from a store
      # @param lines [Boolean] keep newlines, for a multi-line body such as
      #   an intent with notes; any other control character is still escaped
      # @return [String] valid UTF-8 in which every unsafe character, and every
      #   byte that is not UTF-8, shows as an escape (`\x1b`, `\u{202e}`), so a
      #   planted sequence is visible to the operator instead of acted on
      def printable(value, lines: false)
        text = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub { |bytes| escape_bytes(bytes) }
        text.gsub(UNSAFE) { |char| lines && char == "\n" ? char : escape(char) }
      end

      # What a shell takes literally, so a value made only of these needs no
      # quotes: `lib/billing.rb` stays as it is typed.
      BARE = %r{\A[\w.,/:@%+=-]+\z}

      # @param value [#to_s] a field that lands inside a suggested command
      # @return [String] {.printable}, then single-quoted unless {BARE}, so it
      #   pastes as one argument. Single quotes rather than `Shellwords.escape`,
      #   which is just as safe but prints `docs/**` as `docs/\*\*`; and some
      #   quoting is needed, since `docs/**` pasted bare is a glob the shell
      #   expands into file names.
      def shell(value)
        text = printable(value)
        text.match?(BARE) ? text : single_quoted(text)
      end

      # {.shell} without the bare shortcut: every value comes back inside
      # single quotes, so a line made of one always starts with `'`. A
      # heredoc of such lines can end only at its own bare delimiter line,
      # whatever the values are, and `xargs` reads the quoting as `sh` does.
      #
      # @param value [#to_s] a field that lands inside a suggested command
      # @return [String] {.printable}, single-quoted, `'` written as `'\''`
      def quoted(value) = single_quoted(printable(value))

      # @param text [String] already {.printable}
      # @return [String] `text` inside single quotes, `'` written as `'\''`
      def single_quoted(text) = "'#{text.gsub("'") { "'\\''" }}'"

      # @param char [String] one character
      # @return [String] `\x1b` below U+0100, `\u{202e}` above
      def escape(char) = char.ord < 0x100 ? format("\\x%02x", char.ord) : format("\\u{%x}", char.ord)

      # @param bytes [String] bytes that are not valid UTF-8
      # @return [String] each one as `\xNN`
      def escape_bytes(bytes) = bytes.bytes.map { |byte| format("\\x%02x", byte) }.join
    end
  end
end
