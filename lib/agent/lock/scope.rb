# frozen_string_literal: true

require_relative "error"
require_relative "platform"

module Agent
  module Lock
    # What a lock covers: one path, or a glob over many.
    #
    # `**` is the whole tree, `workflow/**` a corner of it, `lib/a.rb` a single
    # file. A directory is taken to mean everything under it, since an agent
    # that says it is working in `docs` is not promising to leave `docs/api`
    # alone.
    #
    # Two scopes conflict when either one's fixed part contains the other's.
    # `workflow/**` and `workflow/lib/cli.rb` conflict; `docs/**` and
    # `workflow/**` do not. Comparing the fixed parts rather than trying to
    # intersect two globs is deliberate: glob intersection has answers nobody
    # can predict, and the failure it would buy is two agents editing one file.
    # This errs the other way, toward refusing work that might have been safe.
    #
    # Names are compared with their case folded, on every filesystem. APFS and
    # NTFS find `README.md` under `readme.md` too, so compared byte for byte
    # those were two scopes that never met, and two agents each held "the"
    # file. Asking the checkout's filesystem instead was rejected: a Mac and
    # a Linux box sharing one Redis would then disagree about whether a lock
    # is in the way, and the one that cannot see it writes anyway. On a
    # filesystem that does keep two such files apart, a lock on one now
    # stands in front of both, which is the same error in the safe direction.
    #
    # Only the comparison folds. The pattern stays as it was typed, and so
    # does the lock id made from it, which is what existing locks are filed
    # under.
    class Scope
      # A scope the tree cannot honestly lock: empty, or somewhere else. Raised
      # rather than guessed at, since every guess so far locked the wrong thing
      # and reported success. An `Error`, so the launcher exits 2 with the
      # message, which is written for the agent that has to fix its argument.
      class Invalid < Error; end

      # The glob that claims the whole tree.
      ALL = "**"

      # The spellings of the whole tree, taken literally wherever the agent
      # stands.
      WHOLE_TREE = [".", "*", ALL].freeze

      # The refusal for an empty scope, which is usually an unset variable.
      EMPTY = "empty scope: pass ** to claim the whole tree"

      # @return [String] the pattern, relative to the tree root
      attr_reader :pattern

      class << self
        # What the user typed, as a pattern relative to the tree root.
        #
        # An empty scope used to mean the whole tree, so `alock acquire "$SCOPE"`
        # with the variable unset claimed everything, and nobody asked for
        # that. Globs used to skip the tree entirely, so `../x/**` was stored
        # verbatim and `/abs/tree/lib/**` never met `lib/**`. Both are read
        # the way a plain path is now.
        #
        # @param path [String] a path or a glob, absolute or relative
        # @param tree [Tree]
        # @return [Scope]
        # @raise [Invalid] when the scope is empty, or resolves outside the tree
        def parse(path, tree:)
          text = Platform.current.portable(path.to_s.strip)
          raise Invalid, EMPTY if text.empty?
          return new(ALL) if WHOLE_TREE.include?(text)

          text = glob?(text) ? relative_glob(text, tree) : tree.relative(text)
          return new(ALL) if text == "."

          text = "#{text}/#{ALL}" if directory?(text, tree)
          new(text)
        end

        # @param text [String]
        # @return [Boolean] whether it has a wildcard anywhere in it
        def glob?(text) = text.match?(/[*?\[{]/)

        # @param text [String] relative to the tree root
        # @param tree [Tree]
        # @return [Boolean] a plain path naming a directory that exists
        def directory?(text, tree)
          return false if glob?(text)

          File.directory?(File.join(tree.root, text))
        end

        private

        # A glob with its fixed part, everything before the segment holding
        # the first wildcard, read through the tree as a plain path would be.
        # The wildcards are kept as typed.
        #
        # @param text [String] a glob, absolute or relative
        # @param tree [Tree]
        # @return [String] the glob relative to the tree root
        # @raise [Invalid] when the fixed part is outside the tree, or a `..`
        #   follows a wildcard
        def relative_glob(text, tree)
          fixed, wild = split(text)
          # The fixed part is what was checked against the tree; a `..` after a
          # wildcard climbs past it to somewhere nobody checked.
          if wild.split("/").include?("..")
            raise Invalid, "#{text}: a .. after a wildcard could leave the tree; spell the path without it"
          end

          base = tree.relative(fixed.empty? ? "." : fixed)
          base == "." ? wild : "#{base}/#{wild}"
        end

        # @param text [String] a glob
        # @return [Array(String, String)] the fixed part, "/" for a glob at the
        #   filesystem root, and the rest from the first wildcard's segment on
        def split(text)
          cut = text.rindex("/", text.index(/[*?\[{]/))
          return ["", text] if cut.nil?
          return ["/", text[1..]] if cut.zero?

          [text[0...cut], text[(cut + 1)..]]
        end
      end

      # @param pattern [String, #to_s] a glob relative to the tree root, normalized here
      def initialize(pattern)
        @pattern = pattern.to_s.squeeze("/").delete_prefix("./")
      end

      # The leading segments with no wildcard in them, which is the deepest
      # directory a pattern is certainly confined to.
      #
      # @return [String] "" for a pattern that starts with a wildcard
      def fixed_part
        @fixed_part ||= pattern.split("/").take_while { |part| !self.class.glob?(part) }.join("/")
      end

      # @param other [Scope]
      # @return [Boolean]
      def conflicts_with?(other)
        return true if same_as?(other)

        contains?(folded_fixed_part, other.folded_fixed_part) || contains?(other.folded_fixed_part, folded_fixed_part)
      end

      # Whether holding this scope already means holding `other`, which is a
      # stricter question than whether the two overlap. Only a scope that
      # takes everything under a path can promise that. One with no wildcard
      # does, since no stranger can claim anything below it; a partial glob
      # such as `lib/*.rb` covers nothing but itself, since working out what
      # else it matches is the guessing #conflicts_with? refuses to do.
      #
      # @example
      #   Scope.new("lib/**").covers?(Scope.new("lib/cli.rb"))   # => true
      #   Scope.new("lib/cli.rb").covers?(Scope.new("lib/**"))   # => false
      #
      # @param other [Scope]
      # @return [Boolean]
      def covers?(other)
        return true if same_as?(other)

        (recursive? || pattern == fixed_part) && contains?(folded_fixed_part, other.folded_fixed_part)
      end

      # Whether `other` is this claim, whatever case either was typed in. A
      # looser question than #==, which is asked of the text: a lock is
      # stored, and filed, under the spelling its holder used.
      #
      # @example
      #   Scope.new("README.md").same_as?(Scope.new("readme.md"))   # => true
      #   Scope.new("README.md") == Scope.new("readme.md")          # => false
      #
      # @param other [Scope]
      # @return [Boolean]
      def same_as?(other) = folded_pattern == other.folded_pattern

      # @return [Boolean] the whole tree, or everything under one directory
      def recursive? = [ALL, "#{fixed_part}/#{ALL}"].include?(pattern)

      # The same path as {.parse} would have written it had it been a directory
      # when this was not, or the reverse. A path claimed before it was created
      # is stored as `lib`, and asked for as `lib/**` ever after.
      #
      # @example
      #   Scope.new("lib").twin.to_s      # => "lib/**"
      #   Scope.new("lib/**").twin.to_s   # => "lib"
      #
      # @return [Scope, nil] nil for the whole tree and for any other glob
      def twin
        return if fixed_part.empty?
        return Scope.new("#{pattern}/#{ALL}") if pattern == fixed_part

        Scope.new(fixed_part) if recursive?
      end

      # @return [String] safe to use in a filename
      def slug
        text = pattern.gsub("**", "all").gsub(%r{[^A-Za-z0-9._/-]}, "").tr("/", "-").squeeze("-")
        text = text.delete_prefix("-").delete_suffix("-")
        text.empty? ? "tree" : text[0, 60]
      end

      # @return [String] the normalized pattern, relative to the tree root
      def to_s = pattern

      # @param other [Object]
      # @return [Boolean] the same pattern, letter for letter. The same claim
      #   in another case is #same_as?
      def ==(other) = other.is_a?(Scope) && pattern == other.pattern

      protected

      # `:fold` rather than a plain downcase, since it is what comparing
      # without case means past ASCII: it is the folding `casecmp?` does.
      #
      # @return [String] the pattern as it is compared, never as it is stored
      def folded_pattern = @folded_pattern ||= pattern.downcase(:fold)

      # @return [String] {#fixed_part} as it is compared
      def folded_fixed_part = @folded_fixed_part ||= fixed_part.downcase(:fold)

      private

      # @param outer [String] a fixed part
      # @param inner [String] a fixed part
      # @return [Boolean] whether `outer` is `inner` or an ancestor of it
      def contains?(outer, inner)
        return true if outer.empty? || outer == inner

        inner.start_with?("#{outer}/")
      end
    end
  end
end
