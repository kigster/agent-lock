# frozen_string_literal: true

module Agent
  module Lock
    class Manager
      # The verbs that give a lock up, and how they pick the one to give up:
      # `release`, `release-all` and `break`. Kept apart from {Manager}
      # because each reaches further than this branch, and the rules for
      # that belong together.
      #
      # Built with what it needs, the way {Renewal} is, and called inside
      # the store's mutex: {Manager} keeps the mutex, and turns what each
      # verb returns into a Result.
      class GivingUp
        # What `release-all` says about a lock it deleted but whose frozen
        # files it could not thaw, which would otherwise stay `uchg` unnoticed.
        NOT_THAWED = "released %<scope>s, but could not thaw %<paths>s: clear them with `chflags -R nouchg <dir>`"

        # What `release-all` says about the locks it found changed, or gone,
        # by the time it came to delete them.
        LEFT_ALONE = "%<count>d lock(s) changed after they were read, and were left alone"

        # @param store [Store::FileSystemStore, Store::RedisStore]
        # @param identity [Identity] who is giving locks up
        # @param lookup [Lookup]
        # @param drop [#call] deletes one record, thawing what it froze
        def initialize(store, identity:, lookup:, drop:)
          @store = store
          @identity = identity
          @lookup = lookup
          @drop = drop
        end

        # A lock of your own taken on another branch of this repository (in
        # a worktree removed since, say) is released too, when it is the only
        # one of yours on the path: it is yours, so nothing is taken from
        # anybody.
        #
        # @param scope [Scope]
        # @param branch [String, nil] release your lock taken on this branch
        # @return [Array(Symbol, Array<Record>)] :released, :not_found,
        #   :refused, or :ambiguous with your locks on the path on several
        #   other branches
        def release(scope, branch: nil)
          return release_on(scope, branch) if branch

          record = @lookup.locate(scope, prefer: ->(found) { found.held_by?(@identity) })
          return release_elsewhere(scope) if record.nil?
          return [:refused, [record]] unless record.held_by?(@identity)

          @drop.call(record)
          [:released, [record]]
        end

        # Every lock this session and its sub-agents hold, never its parent's.
        # On Redis that is every lock of theirs in that Redis: every
        # repository, and every key format any version of this gem wrote. The
        # file store lives inside this repository's `.git`, so there it is this
        # repository's locks only.
        #
        # The scan runs outside the store's mutex: on Redis it reads every
        # repository in the server, and inside the mutex it could outlive the
        # mutex's unrenewed lease, ending in LEASE_LOST after the work was
        # done. Each delete is conditional on the text the scan read, so a
        # lock renewed, broken or retaken in between is left alone, and
        # counted in the message.
        #
        # The delete and the thaw run together under the mutex of the
        # repository the lock belongs to: `under` for this one's, the store's
        # {Store::RedisStore#mutex_for} for another's. Between the two, that
        # repository could otherwise take the scope again with `--enforce`
        # and have its fresh freeze cleared while its lock still lists it.
        #
        # @param dry_run [Boolean] report what would be released, and release nothing
        # @param under [#call] runs its block holding the store's mutex
        # @return [Array(Symbol, Array<Record>, (String, nil))] :released, with
        #   every record it released, or would have, and a message when some
        #   changed under it
        def release_all(under:, dry_run: false)
          held = @store.held_anywhere(@identity)
          return [:released, held, nil] if dry_run

          released, changed = give_back_all(held, under)
          [:released, released, (format(LEFT_ALONE, count: changed.size) if changed.any?)]
        end

        # Looked up on this branch first. When this branch has no lock on the
        # path, any lock on it that `list` shows, on another branch of the
        # repository, is broken instead, as long as there is only one.
        #
        # @param scope [Scope]
        # @param branch [String, nil] break the lock taken on this branch
        # @return [Array(Symbol, Array<Record>)] :broken, :not_found, or
        #   :ambiguous with the locks on the path on several branches
        def break_lock(scope, branch: nil) = drop_one(@lookup.target(scope, branch:), :broken)

        private

        # @param held [Array<Record>] as the scan read them
        # @param under [#call] runs its block holding this repository's mutex
        # @return [Array(Array<Record>, Array<Record>)] see {#give_back}
        def give_back_all(held, under)
          outcomes = held.group_by { |record| @store.mutex_for(record) }.map do |mutex, records|
            holding = mutex ? ->(&critical) { @store.synchronize(mutex, &critical) } : under
            holding.call { give_back(records) }
          end
          [outcomes.flat_map(&:first), outcomes.flat_map(&:last)]
        end

        # Inside the mutex of the repository the records belong to.
        #
        # @param records [Array<Record>] as the scan read them
        # @return [Array(Array<Record>, Array<Record>)] those deleted and
        #   thawed, and those left alone because they changed
        def give_back(records)
          released, changed = records.partition { |record| @store.delete_if_unchanged(record) }
          released.each do |record|
            stuck = Thaw.call(record)
            warn(format(NOT_THAWED, scope: record.scope, paths: stuck.join(", "))) if stuck.any?
          end
          [released, changed]
        end

        # {#release} on a named branch: your lock there, or a refusal naming
        # whoever holds the path there instead.
        #
        # @param scope [Scope]
        # @param branch [String]
        # @return [Array(Symbol, Array<Record>)]
        def release_on(scope, branch)
          found = @lookup.anywhere(scope, branch:)
          own = found.select { |record| record.held_by?(@identity) }
          return [:refused, [found.first]] if own.empty? && found.any?

          drop_one(own, :released)
        end

        # {#release} for a path this branch has no lock on: the caller's own
        # lock on it on another branch, when there is exactly one.
        #
        # @param scope [Scope]
        # @return [Array(Symbol, Array<Record>)]
        def release_elsewhere(scope)
          drop_one(@lookup.anywhere(scope).select { |record| record.held_by?(@identity) }, :released)
        end

        # Drops the one lock found, and refuses to choose among several.
        #
        # @param found [Array<Record>]
        # @param done [Symbol] the status when one was dropped
        # @return [Array(Symbol, Array<Record>)] `done`, :not_found, or
        #   :ambiguous with every lock found
        def drop_one(found, done)
          return [:not_found, []] if found.empty?
          return [:ambiguous, found] if found.size > 1

          @drop.call(found.first)
          [done, found]
        end
      end
    end
  end
end
