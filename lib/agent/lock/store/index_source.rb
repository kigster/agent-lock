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
        module_function

        # @param dir [String] where the caller stands
        # @param redis_url [String, nil] the caller's `-u`
        # @return [RedisIndex]
        # @raise [Mismatch] when the checkout's locks are in the file store,
        #   or AGENT_LOCK_BACKEND disagrees with what it recorded
        # @raise [Unreachable] when the Redis does not answer
        # @raise [Error] when `dir` does not exist
        def for(dir: Dir.pwd, redis_url: nil)
          url = redis_url || Store.named_redis_url
          return RedisIndex.open(url) if url

          tree = Tree.for(dir)
          return RedisIndex.open unless Store.recorded(tree)

          store = Store.for(tree)
          return RedisIndex.new(store.client) if store.backend == "redis"

          raise Mismatch.new("this checkout's locks are in the file store, and `show` reads only Redis; " \
                             "pass -u to read a Redis by name", command: "list")
        end
      end
    end
  end
end
