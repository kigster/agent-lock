# frozen_string_literal: true

require_relative "error"
require_relative "locality"

module Agent
  module Lock
    # Optional teeth, for the scope you want nobody to touch at all.
    #
    # An advisory lock works because every agent checks it. That covers the
    # agents that check. `chflags uchg` on macOS makes the file unwritable by
    # anything, checking or not, which is the right answer for a handful of
    # files that must not move while something else runs.
    #
    # It is opt-in for three reasons. It is macOS only, since Linux's `chattr
    # +i` needs root. It denies the holder too, so it fits a freeze rather than
    # a file you are editing. And a session that dies with files frozen leaves
    # a tree where `git checkout` and `rm -rf` fail with "Operation not
    # permitted", which is why every frozen path is written into the lock: the
    # thaw does not depend on the process that froze them still being alive.
    module Freeze
      # A freeze walks and flags every matched file, so a scope covering a
      # whole checkout is a mistake rather than an instruction.
      LIMIT = 500

      # How many paths one `chflags` invocation is given.
      BATCH = 200

      # Raised when a freeze cannot or should not run: not on macOS, or wider
      # than {LIMIT} files without `wide: true`. The lock it was asked for is
      # dropped first, so no claim is left behind half-enforced.
      class TooBroad < Error; end

      # Raised when the checkout's boot id or inode cannot be read: files
      # frozen without them could never be thawed. Nothing here is too broad,
      # so a caller that rescues {TooBroad} to suggest `--allow-wide` does not
      # catch it. The lock it was asked for is dropped first, as for {TooBroad}.
      class Unthawable < Error; end

      # Path segments no scope may freeze through, at any depth.
      #
      # `.git` is git's bookkeeping, not content: with the index or a ref
      # frozen, `git add` and `git commit` fail with "Operation not
      # permitted", and a linked worktree whose `.git` file is frozen cannot
      # be removed. That holds just as well one level down, for a submodule's
      # `.git` file or the `.git` directory of a clone dropped into the tree,
      # so those are left alone too, while the files beside them are frozen
      # like any others. `.` and `..` are a second spelling of a path: `.*`
      # matches `.` itself, so `.*/**` used to answer `./lib/cli.rb`.
      UNTOUCHABLE = %w[. .. .git].freeze

      module_function

      # @return [Boolean]
      def supported? = RUBY_PLATFORM.include?("darwin")

      # Dotfiles match like any other file. Without `FNM_DOTMATCH`, `*` and
      # `**` skip them, so `conf/.env` stayed writable while the command
      # reported `conf/**` frozen, and `.env` and credential keys are what
      # this is most often pointed at. Each file is answered once, since two
      # alternatives of a brace can match one file, and it would then count
      # twice toward {LIMIT}.
      #
      # @param scope [Scope]
      # @param tree [Tree]
      # @return [Array<String>] the files it would freeze, relative to the root
      def matches(scope, tree)
        store = store_prefix(tree)
        Dir.glob(recursive(scope.pattern), base: tree.root, flags: File::FNM_EXTGLOB | File::FNM_DOTMATCH)
           .reject { |rel| rel.split("/").intersect?(UNTOUCHABLE) || (store && rel.start_with?(store)) }
           .select { |rel| File.file?(File.join(tree.root, rel)) }
           .uniq
           .sort
      end

      # Where the lock store sits when it sits inside the tree, which it does
      # outside git for a tree rooted at or above the home directory, and wherever
      # `$AGENT_LOCK_DIR` says. Inside git it is under `.git`, which is
      # already left alone. The file store renames a lock into place, and a
      # frozen lock refuses that, so the freeze that had just run would be
      # recorded nowhere.
      #
      # @param tree [Tree]
      # @return [String, nil] relative to the root, with a trailing slash;
      #   nil when the store is outside the tree
      def store_prefix(tree)
        dir = tree.store_dir
        dir = File.realpath(dir) if File.exist?(dir)
        "#{dir.delete_prefix("#{tree.root}/")}/" if dir.start_with?("#{tree.root}/")
      end

      # A trailing `**` means "everything under here" to this gem, and to
      # anybody typing it. It does not mean that to Dir.glob, where a bare
      # `**` at the end matches one level, exactly like `*`. Only `**/` walks
      # down. So a scope that covers a subtree is spelled out before globbing.
      #
      # @param pattern [String]
      # @return [String]
      def recursive(pattern) = pattern.end_with?("**") ? "#{pattern}/*" : pattern

      # A freeze the gem could not prove its way back to is refused: a thaw
      # acts only where the lock's directory is known for certain (see
      # Record#files_in?), so files frozen without one would stay frozen.
      #
      # @param paths [Array<String>] relative to the tree root
      # @param tree [Tree]
      # @param wide [Boolean] allow a freeze wider than LIMIT
      # @return [Array<String>] what was frozen
      def apply(paths, tree:, wide: false)
        raise TooBroad, "--enforce needs macOS; this is #{RUBY_PLATFORM}" unless supported?
        if Locality.of(tree.root).nil?
          raise Unthawable, "--enforce needs this checkout's boot id and inode, to thaw it later, and cannot read them"
        end
        return [] if paths.empty?

        if paths.size > LIMIT && !wide
          raise TooBroad, "#{paths.size} files is wider than a freeze should be (limit #{LIMIT}); pass --allow-wide"
        end

        chflags("uchg", paths, tree)
      end

      # Best effort on purpose: a path that has since been deleted or already
      # thawed is not a reason to leave the rest frozen.
      #
      # @param paths [Array<String>, nil] relative to the tree root
      # @param tree [Tree]
      # @return [Array<String>] what was thawed
      def clear(paths, tree:)
        return [] if paths.nil? || paths.empty?

        chflags("nouchg", paths, tree)
      end

      # Only the files `chflags` actually accepted come back.
      #
      # A batch that fails is retried one file at a time, because the usual
      # reason is a single path somebody else owns, and reporting the whole
      # batch as frozen would leave the lock claiming protection it does not
      # have. Reporting the whole batch as failed would be just as wrong.
      #
      # @param flag [String] `uchg` or `nouchg`
      # @param paths [Array<String>] relative to the tree root
      # @param tree [Tree]
      # @return [Array<String>] relative paths that are now flagged
      def chflags(flag, paths, tree)
        return [] unless supported?

        paths.each_slice(BATCH)
             .flat_map { |batch| flag_batch(flag, existing(batch, tree)) }
             .map { |path| path.delete_prefix("#{tree.root}/") }
      end

      # @param batch [Array<String>] relative to the tree root
      # @param tree [Tree]
      # @return [Array<String>] absolute paths that are still there to flag
      def existing(batch, tree)
        batch.map { |rel| File.join(tree.root, rel) }.select { |path| File.exist?(path) }
      end

      # @param flag [String] `uchg` or `nouchg`
      # @param absolute [Array<String>] absolute paths
      # @return [Array<String>] the ones the command accepted
      def flag_batch(flag, absolute)
        return [] if absolute.empty?
        return absolute if run(flag, absolute)

        absolute.select { |path| run(flag, [path]) }
      end

      # @param flag [String] `uchg` or `nouchg`
      # @param paths [Array<String>] absolute paths
      # @return [Boolean] whether the command reported success
      def run(flag, paths) = system("chflags", flag, *paths, out: File::NULL, err: File::NULL) || false
    end
  end
end
