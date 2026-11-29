# frozen_string_literal: true

module Agent
  module Lock
    class Manager
      # `switch-backend`: binding a tree to the other store.
      #
      # Every lock the tree's marker governs has to go first. Once the marker
      # moves nobody reads the old store, so a lock left there would block
      # nobody and still tell its holder it held something. Those locks are
      # refused, unless the caller discards them. It all happens under the
      # old store's mutex, so nobody claims there while it is being emptied.
      class Switch
        # The store a tree is bound to now, whatever the caller asked for:
        # the old store is the one that has to be emptied.
        #
        # A marker that names no backend is bound to nothing either. An older
        # `alock` wrote AGENT_LOCK_BACKEND into it as typed, every command
        # since has refused the tree, so no lock was ever taken under that
        # name, and building it here left the tree with no way out.
        #
        # @param tree [Tree]
        # @return [Store::FileSystemStore, Store::RedisStore, nil] nil for a
        #   virgin tree, which is bound to nothing yet, and for a marker
        #   that names no backend
        # @raise [Store::Unreachable] when the tree is bound to a Redis that does not answer
        def self.current(tree)
          established = Store.recorded(tree)
          return unless Store::BACKENDS.include?(established)

          Store.build(established, tree, redis_url: Store.named_redis_url)
        end

        # The store's mutex for every other verb, which refuses to run in a
        # store the tree has left. {#call} moves the marker under this mutex,
        # so the check and the block see one answer.
        #
        # @param tree [Tree]
        # @param store [Store::FileSystemStore, Store::RedisStore] the store a manager was built on
        # @yield the critical section
        # @return [Object] whatever the block returns
        # @raise [Store::Mismatch] when the tree has moved to another backend since
        def self.holding(tree, store)
          store.synchronize do
            moved = Store.recorded(tree)
            next yield if moved.nil? || moved == store.backend

            raise Store::Mismatch, "this tree's locks moved from #{store.backend} to #{moved} " \
                                   "while this command waited; run it again"
          end
        end

        # @param tree [Tree]
        # @param store [Store::FileSystemStore, Store::RedisStore] the store the tree is bound to now
        # @param sweep [#call] reaps the store; called inside its mutex
        # @param drop [#call] deletes one record, thawing what it froze
        def initialize(tree, store, sweep:, drop:)
          @tree = tree
          @store = store
          @sweep = sweep
          @drop = drop
        end

        # Not for use inside the store's mutex, which it takes itself.
        #
        # @param target [Store::FileSystemStore, Store::RedisStore] the store
        #   to move to, already connected, so a Redis that does not answer is
        #   found out before anything is deleted
        # @param discard [Boolean] delete the old store's locks instead of refusing
        # @return [Array(Symbol, Array<Record>)] :switched with the locks it
        #   discarded, :unchanged, or :occupied with the locks in the way
        def call(target, discard:)
          return [:unchanged, []] if target.backend == @store.backend

          @store.synchronize do
            # Another switch got here first, while this one waited.
            next [:unchanged, []] if Store.recorded(@tree) == target.backend

            @sweep.call
            stranded = @store.bound
            next [:occupied, stranded] if stranded.any? && !discard

            stranded.each { |record| @drop.call(record) }
            Store.rebind(@tree, target.backend)
            [:switched, stranded]
          end
        end
      end
    end
  end
end
