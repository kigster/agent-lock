# frozen_string_literal: true

require_relative "../store"
require_relative "../tree"
require_relative "redis_index"

module Agent
  module Lock
    module Store
      # The one Redis `show` reads, every repository in it.
      #
      # Chosen by the rule every verb follows (the caller's URL, then
      # {Store::REDIS_URL_ENV}, then what the checkout recorded), so `show`
      # and `list` in one checkout read the same Redis. `show` used to skip
      # the record, and in a checkout bound to the file store read whatever
      # Redis answered, which held none of that checkout's locks.
      #
      # A named Redis is read wherever the caller stands: `show` lists the
      # whole Redis, not one checkout's part of it. Where nothing is
      # recorded (outside a checkout, or in one where no lock was ever
      # taken) the search is {RedisStore.candidate_urls}, as it always was,
      # and the marker stays unwritten: a read must not bind a checkout to a
      # backend.
      module IndexSource
        # How each surface that reads through here names its readers and a
        # Redis, for the refusal in a checkout bound to the file store: a
        # Ruby caller passes `redis_url:`, never `-u`. One message, worded
        # from whichever row the caller is.
        SURFACES = {
          cli: { readers: "`show` reads", by_name: "-u" },
          ruby: { readers: "`show_repos` and `show_repo` read", by_name: "redis_url:" }
        }.freeze

        module_function

        # @param dir [String] where the caller stands
        # @param redis_url [String, nil] the caller's `-u`
        # @param surface [Symbol] a key of {SURFACES}: `:cli` for `alock
        #   show`, `:ruby` for the {Facade} methods
        # @return [RedisIndex]
        # @raise [Mismatch] when the checkout's locks are in the file store,
        #   or AGENT_LOCK_BACKEND disagrees with what it recorded
        # @raise [Unreachable] when the Redis does not answer
        # @raise [Error] when `dir` does not exist
        def for(dir: Dir.pwd, redis_url: nil, surface: :cli)
          url = redis_url || Store.named_redis_url
          return RedisIndex.open(url) if url

          tree = Tree.for(dir)
          return RedisIndex.open unless Store.recorded(tree)

          store = Store.for(tree)
          return RedisIndex.new(store.client) if store.backend == "redis"

          words = SURFACES.fetch(surface)
          raise Mismatch.new("this checkout's locks are in the file store, and #{words[:readers]} only Redis; " \
                             "pass #{words[:by_name]} to read a Redis by name", command: "list")
        end
      end
    end
  end
end
