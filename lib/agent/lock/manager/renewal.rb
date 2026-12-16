# frozen_string_literal: true

module Agent
  module Lock
    class Manager
      # Starts a lock's clock over: what `renew`, `note` and acquiring a
      # scope you already hold have in common. See Record#expired? for the
      # rule the clock serves.
      #
      # A touch keeps the lock's own limit unless the caller named another
      # (`--ttl`, the facade's `ttl:`). A lock an older gem wrote states no
      # limit, and takes the one this process resolved, see {Ttl.resolve}.
      #
      # Only the locks a session signed itself are renewed, never a
      # sub-agent's: a parent's heartbeat must not keep a stuck child's
      # claim alive.
      class Renewal
        # @param store [Store::FileSystemStore, Store::RedisStore]
        # @param identity [Identity] who is renewing
        # @param lookup [Lookup]
        # @param given [Integer, nil] the limit the caller named, if any
        # @param resolved [#call] returns the limit this process resolved
        def initialize(store, identity:, lookup:, given:, resolved:)
          @store = store
          @identity = identity
          @lookup = lookup
          @given = given
          @resolved = resolved
        end

        # @param scope [Scope, nil] one lock; nil for every lock the session signed
        # @return [Array(Symbol, Array<Record>)] :renewed with the records as
        #   written, :not_found, :interrupted for an orphan, :refused for
        #   somebody else's lock, or :none_held when `scope` is nil and the
        #   session has nothing in this store to renew
        def renew(scope)
          return renew_own if scope.nil?

          record = @lookup.locate(scope, prefer: ->(found) { found.signed_by?(@identity) })
          return [:not_found, []] if record.nil?
          return [:interrupted, [record]] if record.orphaned?
          return [:refused, [record]] unless record.signed_by?(@identity)

          touched = touch([record])
          touched.any? ? [:renewed, touched] : [:not_found, []]
        end

        # Acquiring a scope you already hold is a touch. Only the locks this
        # session signed are touched.
        #
        # @param records [Array<Record>] the locks covering the scope
        # @return [Array<Record>] the same locks, as they now stand, less any
        #   of this session's that went away before the touch could write it
        def touch_own(records)
          records.flat_map { |record| record.signed_by?(@identity) ? touch([record]) : [record] }
        end

        # @param record [Record, nil] the lock the note is for, as found
        # @param text [String]
        # @return [Array(Symbol, Array<Record>)] `:noted`, `:refused` for
        #   another's lock, or `:not_found`, also when it went before the write
        def note(record, text)
          return [:not_found, []] if record.nil?
          return [:refused, [record]] unless record.held_by?(@identity)

          updated = record.note(text).with(ttl: ttl_for(record))
          @store.update(updated) ? [:noted, [updated]] : [:not_found, []]
        end

        # @param record [Record]
        # @return [Integer] the limit a touch writes into `record`
        def ttl_for(record) = @given || record.ttl || @resolved.call

        # Writes each record back, touched. The store refreshes a Redis
        # key's expiry with it. A lock that expired or was broken between the
        # read and the write is not brought back, and is left out.
        #
        # @param records [Array<Record>]
        # @return [Array<Record>] the records as written
        def touch(records)
          records.filter_map do |record|
            updated = record.touched(ttl: ttl_for(record))
            updated if @store.update(updated)
          end
        end

        private

        # Renewing nothing is not a success. A bare `renew` sent to a store
        # the session never wrote to (another Redis, a `-u` left off) found
        # nothing, said `Renewed 0 lock(s).`, exited 0, and the locks it was
        # meant to keep alive lapsed in the store it never reached.
        #
        # @return [Array(Symbol, Array<Record>)] :renewed with the records as
        #   written, or :none_held when there were none, or none survived
        #   until the write
        def renew_own
          touched = touch(own)
          touched.any? ? [:renewed, touched] : [:none_held, []]
        end

        # @return [Array<Record>] the live locks this session signed, on every
        #   branch of this repository, see Tree#repository_of?
        def own = @store.all.select { |record| record.active? && record.signed_by?(@identity) && @lookup.ours?(record) }
      end
    end
  end
end
