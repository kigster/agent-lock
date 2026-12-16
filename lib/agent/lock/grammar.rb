# frozen_string_literal: true

module Agent
  module Lock
    # A count said in English, for every message that puts a number in front
    # of a noun.
    #
    # `show repos` told an operator that "1 key under the old prefix are not
    # read", and `Renewed 1 lock(s).` hedged where it could have counted. The
    # number is known when the sentence is built, so the noun and the verb
    # agree with it here rather than at each call site.
    module Grammar
      module_function

      # @param count [Integer]
      # @param noun [String] the singular, e.g. `lock`
      # @param plural [String] when adding an `s` does not make it
      # @return [String] `1 lock`, `0 locks`, `2 locks`
      def counted(count, noun, plural = "#{noun}s") = "#{count} #{agree(count, noun, plural)}"

      # @param count [Integer]
      # @param one [String] the word for exactly one, e.g. `is`
      # @param many [String] the word for any other count, zero included, e.g. `are`
      # @return [String] `one` when `count` is 1, `many` otherwise
      def agree(count, one, many) = count == 1 ? one : many
    end
  end
end
