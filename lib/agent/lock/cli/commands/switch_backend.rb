# frozen_string_literal: true

require_relative "base"
require_relative "../../facade/strategies"

module Agent
  module Lock
    module CLI
      module Commands
        # Move a checkout's locks to the other backend.
        #
        # The backend marker binds a checkout to the store it used first, so
        # that two agents beside each other never use two stores. Releasing
        # every lock did not move it, so the one way out used to be deleting
        # the marker by hand. This is that, done safely.
        #
        # A {Base}, not a {TreeCommand}: the backend is the argument, so a
        # `--locking-strategy` beside it would be a second answer to the same
        # question.
        class SwitchBackend < Base
          desc "Bind this checkout to the redis or filesystem store; exit 1 while the old one holds locks"

          argument :backend, required: true, desc: "redis or filesystem (or file)"

          option :dir, type: :string, default: ".", desc: "Act on the checkout that contains this directory"
          option :redis_url, type: :string, aliases: ["-u"],
                             desc: "The one Redis to switch to, with no fallback (env: AGENT_LOCK_REDIS_URL)"
          option :discard_locks, type: :boolean, default: false,
                                 desc: "Delete every lock in the old store instead of refusing"

          example ["redis", "redis -u redis://127.0.0.1:6379/0", "filesystem --discard-locks"]

          # @param backend [String] as typed
          # @param options [Hash] `:dir`, `:redis_url`, `:discard_locks`
          # @return [Manager::Result, nil] nil when the tree was bound to
          #   nothing yet, or to a Redis that does not answer
          # @raise [Store::Unreachable] when the tree is bound to a Redis that
          #   does not answer, and `:discard_locks` is not set
          def call(backend:, **options)
            tree = Tree.for(options[:dir] || ".")
            target = target_store(tree, backend, options[:redis_url])
            current, unread = current_store(tree)
            return leave_unread(tree, target, unread, options) if unread
            return bind_virgin(tree, target) if current.nil?

            result = Manager.new(tree: tree, store: current).switch_backend(target, discard: options[:discard_locks])
            report(result, from: current.backend, to: target.backend, url: options[:redis_url])
            finish(result)
          end

          private

          # Only a `-u` typed beside `filesystem` contradicts it. The
          # environment's URL is the Redis to switch to when the target is
          # redis, and otherwise names the store being left: a dispatcher
          # exports it for every agent it starts, and checked against the
          # file store here it kept all of them from ever running this.
          #
          # @param tree [Tree]
          # @param backend [String] as typed
          # @param url [String, nil] `--redis-url` as typed
          # @return [Store::FileSystemStore, Store::RedisStore] connected
          # @raise [Dry::CLI::Error] for a backend that is not one, or an empty URL
          # @raise [Store::Mismatch] for a Redis URL typed beside the file store
          # @raise [Store::Unreachable] when the Redis named does not answer
          def target_store(tree, backend, url)
            url = url&.strip
            # `-u "$UNSET"` must not quietly become "whichever answers first".
            raise Dry::CLI::Error, "--redis-url is empty" if url && url.empty?

            name = canonical(backend)
            Store.requested_backend(name, url, url)
            Store.build(name, tree, redis_url: url || Store.named_redis_url)
          end

          # The store being left, or the reason it cannot be read. Raised
          # from here, a Redis that was gone for good kept the checkout bound
          # to it, whatever the caller said about its locks.
          #
          # @param tree [Tree]
          # @return [Array(Store::FileSystemStore, nil), Array(Store::RedisStore, nil), Array(nil, nil),
          #   Array(nil, Store::Unreachable)] the store and nil, two nils for
          #   a tree bound to nothing, or nil and why its Redis did not answer
          def current_store(tree)
            [Manager::Switch.current(tree), nil]
          rescue Store::Unreachable => e
            [nil, e]
          end

          # The tree is bound to a Redis that does not answer, so there is no
          # store to empty and no mutex to take.
          #
          # @param tree [Tree]
          # @param target [Store::FileSystemStore, Store::RedisStore]
          # @param error [Store::Unreachable] its message names the Redis, password masked
          # @param options [Hash] `:redis_url`, `:discard_locks`
          # @return [nil]
          # @raise [Store::Unreachable] without `:discard_locks`, naming it as the way out
          def leave_unread(tree, target, error, options)
            left = Store.recorded(tree)
            to = target.backend
            # Nothing is left behind by staying, so there is nothing to discard.
            left == to ? report_unchanged(to, options[:redis_url]) : abandon(tree, left, to, error, options)
            nil
          end

          # Whether the old store holds locks is not known, which is refused
          # like locks that are known: `--discard-locks` is what says they do
          # not matter. Then the Redis is named, since nothing in it was
          # deleted and nothing its locks froze was thawed.
          #
          # @param tree [Tree]
          # @param left [String] the backend the marker names now
          # @param to [String] "file" or "redis", from a store that was built
          # @param error [Store::Unreachable]
          # @param options [Hash] `:discard_locks`
          # @return [void]
          # @raise [Store::Unreachable] without `:discard_locks`
          def abandon(tree, left, to, error, options)
            why = Store::RedisStore.scrub(error.message)
            unless options[:discard_locks]
              raise Store::Unreachable.new("#{why}, so this checkout's locks there cannot be checked; " \
                                           "--discard-locks leaves them behind unread",
                                           command: "switch-backend #{to} --discard-locks")
            end

            warn_("note: #{why}, so this checkout's locks there were not deleted, and nothing they froze was thawed")
            say("SWITCHED #{left} -> #{Store.rebind(tree, to)}")
          end

          # @param backend [String]
          # @return [String] "redis" or "file"
          # @raise [Dry::CLI::Error]
          def canonical(backend)
            Facade::Strategies.canonical(backend.strip.downcase)
          rescue ArgumentError
            raise Dry::CLI::Error, "unknown backend #{backend.inspect}, expected redis or filesystem"
          end

          # A tree that never took a lock has no store to empty. Nor has one
          # whose marker names no backend, but that is said: the name may be
          # a typing error for a store that was never looked at.
          #
          # @param tree [Tree]
          # @param target [Store::FileSystemStore, Store::RedisStore]
          # @return [nil]
          def bind_virgin(tree, target)
            left = Store.recorded(tree)
            unless left.nil? || Store::BACKENDS.include?(left)
              warn_("note: the marker named \"#{printable(left)}\", which is not a backend, " \
                    "so no store was checked for locks")
            end
            say("SWITCHED to #{Store.rebind(tree, target.backend)}")
            nil
          end

          # @param result [Manager::Result]
          # @param from [String]
          # @param to [String]
          # @param url [String, nil] `--redis-url` as typed
          # @return [void]
          def report(result, from:, to:, url: nil)
            case result.status
            when :unchanged then report_unchanged(to, url)
            when :switched
              result.records.each do |record|
                warn_("DISCARDED #{scope_of(record)}, held by #{holder_of(record)}")
              end
              say("SWITCHED #{from} -> #{to}")
            when :occupied then report_occupied(result.records, from:, to:)
            end
          end

          # The marker records the backend and no URL, so a tree on Redis is
          # not moved to another Redis from here. Saying only ALREADY would
          # let `-u` pass for something that happened.
          #
          # @param to [String]
          # @param url [String, nil] `--redis-url` as typed
          # @return [void]
          def report_unchanged(to, url)
            say("ALREADY #{to}")
            return unless url

            warn_("--redis-url was not used: the checkout records its backend, not a URL. " \
                  "Each command reads its Redis from --redis-url or #{Store::REDIS_URL_ENV}")
          end

          # @param records [Array<Record>]
          # @param from [String]
          # @param to [String]
          # @return [void]
          def report_occupied(records, from:, to:)
            count = records.size
            warn_("REFUSED: #{Grammar.counted(count, "lock")} still #{Grammar.agree(count, "lives", "live")} " \
                  "in #{from}, and nobody would read #{Grammar.agree(count, "it", "them")} after the switch")
            records.each do |record|
              warn_("  #{scope_of(record)}\t#{holder_of(record)}\t#{printable(record.status)}")
            end
            warn_("HINT: run '#{program} release-all' or '#{program} break <scope>' for each, " \
                  "or '#{program} switch-backend #{to} --discard-locks' to delete them all")
          end
        end
      end
    end
  end
end
