# frozen_string_literal: true

module Agent
  module Lock
    class Manager
      # The verbs that give a lock up, and how they pick the one to give up:
      # `release`, `release-all` and `break`. Part of {Manager}, which they
      # are mixed into; kept apart because each reaches further than this
      # branch, and the rules for that belong together.
      module GivingUp
        # A lock of your own taken on another branch of this repository (in
        # a worktree removed since, say) is released too, when it is the only
        # one of yours on the path: it is yours, so nothing is taken from
        # anybody.
        #
        # @param path [String]
        # @return [Result] :released, :not_found, :refused, or :ambiguous with
        #   your locks on the path on several other branches
        def release(path)
          scope = Scope.parse(path, tree: tree)
          exclusively do
            record = lookup.locate(scope, prefer: ->(found) { found.held_by?(identity) })
            next release_elsewhere(scope) if record.nil?
            next result(:refused, [record]) unless record.held_by?(identity)

            drop(record)
            result(:released, [record])
          end
        end

        # Every lock this session and its sub-agents hold, never its parent's.
        # On Redis that is every lock of theirs in that Redis: every
        # repository, and every key format any version of this gem wrote. The
        # file store lives inside this repository's `.git`, so there it is this
        # repository's locks only.
        #
        # @param dry_run [Boolean] report what would be released, and release nothing
        # @return [Result] :released, with every record it released, or would have
        def release_all(dry_run: false)
          exclusively do
            held = store.held_anywhere(identity)
            held.each { |record| drop(record) } unless dry_run
            result(:released, held)
          end
        end

        # Looked up on this branch first. When this branch has no lock on the
        # path, any lock on it that `list` shows, on another branch of the
        # repository, is broken instead, as long as there is only one.
        #
        # @param path [String]
        # @param branch [String, nil] break the lock taken on this branch
        # @return [Result] :broken, :not_found, or :ambiguous with the locks
        #   on the path on several branches
        def break_lock(path, branch: nil)
          scope = Scope.parse(path, tree: tree)
          exclusively { drop_one(lookup.target(scope, branch:), :broken) }
        end

        private

        # {#release} for a path this branch has no lock on: the caller's own
        # lock on it on another branch, when there is exactly one.
        #
        # @param scope [Scope]
        # @return [Result]
        def release_elsewhere(scope)
          drop_one(lookup.anywhere(scope).select { |record| record.held_by?(identity) }, :released)
        end

        # Drops the one lock found, and refuses to choose among several.
        #
        # @param found [Array<Record>]
        # @param done [Symbol] the status when one was dropped
        # @return [Result] `done`, :not_found, or :ambiguous with every lock found
        def drop_one(found, done)
          return result(:not_found, []) if found.empty?
          return result(:ambiguous, found) if found.size > 1

          drop(found.first)
          result(done, found)
        end
      end
    end
  end
end
