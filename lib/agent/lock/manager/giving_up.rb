# frozen_string_literal: true

require_relative "../grammar"
require_relative "thaw"
require_relative "unthawed"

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
        # What `release-all` says about the locks it found changed, or gone,
        # by the time it came to delete them.
        #
        # @param count [Integer] how many, at least one
        # @return [String] e.g. `1 lock changed after it was read, and was left alone`
        def self.left_alone(count)
          "#{Grammar.counted(count, "lock")} changed after " \
            "#{Grammar.agree(count, "it was read, and was", "they were read, and were")} left alone"
        end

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
        # A lock deleted whose files could not be thawed (taken on another
        # machine, or by a 4.x gem that recorded no `tree_id`) comes back as
        # an {Unthawed}, for the caller to report: nothing here prints.
        #
        # @param dry_run [Boolean] report what would be released, and release nothing
        # @param under [#call] runs its block holding the store's mutex
        # @return [Array(Symbol, Array<Record>, (String, nil), Array<Unthawed>)]
        #   :released, with every record it released, or would have; a
        #   message when some changed under it; and the locks it released
        #   whose frozen files are still frozen
        def release_all(under:, dry_run: false)
          held = @store.held_anywhere(@identity)
          return [:released, held, nil, []] if dry_run

          released, changed, unthawed = give_back_all(held, under)
          [:released, released, (self.class.left_alone(changed.size) if changed.any?), unthawed]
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
        # @return [Array(Array<Record>, Array<Record>, Array<Unthawed>)] see {#give_back}
        def give_back_all(held, under)
          outcomes = held.group_by { |record| @store.mutex_for(record) }.map do |mutex, records|
            holding = mutex ? ->(&critical) { @store.synchronize(mutex, &critical) } : under
            holding.call { give_back(records) }
          end
          Array.new(3) { |slot| outcomes.flat_map { it[slot] } }
        end

        # Inside the mutex of the repository the records belong to. What
        # could not be thawed is only collected here: wording it asks which
        # machine this is, which is no work for inside a mutex.
        #
        # @param records [Array<Record>] as the scan read them
        # @return [Array(Array<Record>, Array<Record>, Array<Unthawed>)] those
        #   deleted, those left alone because they changed, and those deleted
        #   whose frozen files are still frozen
        def give_back(records)
          released, changed = records.partition { |record| @store.delete_if_unchanged(record) }
          unthawed = released.filter_map do |record|
            stuck = Thaw.call(record)
            Unthawed.new(record:, paths: stuck) if stuck.any?
          end
          [released, changed, unthawed]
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
