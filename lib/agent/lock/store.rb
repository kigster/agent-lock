# frozen_string_literal: true

require_relative "error"
require_relative "store/backend_name"
require_relative "store/file_system_store"
require_relative "store/redis_store"
require_relative "store/redis_index"

require "fileutils"
require "securerandom"

module Agent
  module Lock
    # Where locks are kept. One tree, one store, chosen on purpose.
    #
    # A caller that names a backend (`alock --locking-strategy`) wins, then
    # AGENT_LOCK_BACKEND when set. A caller that names the Redis itself
    # (`alock --redis-url`, or AGENT_LOCK_REDIS_URL) has asked for Redis,
    # and for that one alone: no REDIS_URL, no local default. Otherwise a tree that already has a
    # marker keeps using it. A virgin tree defaults to Redis when one answers
    # on REDIS_URL or, failing that, on the local default; file when neither
    # does.
    #
    # A name that is no backend is refused before any of that, by
    # {BackendName}, so it never reaches the marker.
    #
    # That default is still never a runtime auto-*switch*: once a marker
    # exists, every later process in that tree is bound to it regardless of
    # what Redis is doing, because an agent that quietly moved to a different
    # store than the agent beside it would give the two of them two stores in
    # which neither can see the other's locks, a lock that is worse than no
    # lock, because it reports success.
    #
    # The one moment that default is decided is also the one moment two
    # processes could race: both find a virgin tree, both probe Redis, and a
    # flaky answer could hand them different defaults before either writes the
    # marker. So the marker is claimed atomically (the first hard link wins)
    # and every process builds from whatever ends up on disk, never from its
    # own guess, so a race can pick either backend but never a split.
    module Store
      # The file in a tree's store directory that records its backend.
      MARKER = "backend"

      # The environment's `--redis-url`: the one Redis to use, set by a
      # dispatcher for the agents it starts. Its own name, because
      # `REDIS_URL` may belong to the project the agent is working on.
      REDIS_URL_ENV = "AGENT_LOCK_REDIS_URL"

      # The names a backend marker can hold.
      BACKENDS = %w[file redis].freeze

      # Raised when a process asks for a backend other than the one the tree
      # already uses, or for one that does not exist.
      class Mismatch < Error; end

      # Raised when the caller named the Redis to use and it did not answer.
      # Falling back to another one would put this process in a store the
      # caller's other agents are not reading.
      class Unreachable < Error; end

      module_function

      # @param tree [Tree]
      # @param backend [String, nil] "file" or "redis", named by the caller;
      #   nil leaves it to AGENT_LOCK_BACKEND, the marker and the default
      # @param redis_url [String, nil] the one Redis to use, with no search
      #   and no fallback; nil reads {REDIS_URL_ENV}, and without that
      #   searches as {RedisStore.candidate_urls} says
      # @return [Store::FileSystemStore, Store::RedisStore]
      # @raise [Mismatch] when the tree's locks live in the other backend,
      #   or a Redis is named beside the file backend
      # @raise [Unreachable] when the named Redis does not answer
      def for(tree, backend: nil, redis_url: nil)
        url = redis_url || named_redis_url
        requested = requested_backend(backend, redis_url, url)
        established = BackendName.marked(recorded(tree), marker_path(tree), offer: requested)
        return build(agreed(established, requested), tree, redis_url: url) if established

        establish(tree, requested, url)
      end

      # @return [String, nil] {REDIS_URL_ENV}, when it is set to something
      def named_redis_url
        url = ENV.fetch(REDIS_URL_ENV, "").strip
        url.empty? ? nil : url
      end

      # A backend the caller passed wins over a URL the caller passed, which
      # wins over the environment. A Redis named beside the file backend is
      # refused, never quietly dropped: one of the two is a mistake, and
      # guessing which puts this process in a store nobody else reads.
      #
      # @param backend [String, nil] the caller's
      # @param redis_url [String, nil] the caller's
      # @param url [String, nil] the Redis named by the caller or the environment
      # @return [String, nil] "file", "redis", or nil for the tree's own choice
      # @raise [Mismatch] also for a name that is not a backend
      def requested_backend(backend, redis_url, url)
        requested = BackendName.canonical(backend) || ("redis" if redis_url) || BackendName.from_environment
        return requested unless url
        return "redis" unless requested == "file"

        raise Mismatch, "a Redis URL (#{RedisStore.safe(url)}) does not go with the file backend"
      end

      # @param established [String] the backend the tree's marker records
      # @param requested [String, nil] the backend this process asked for
      # @return [String] `established`
      # @raise [Mismatch] when they differ
      def agreed(established, requested)
        return established if requested.nil? || requested == established

        # `.for` passes on a real backend or none, but this is callable on
        # its own. Only a real backend goes into a command somebody will paste.
        raise Mismatch.new("this tree's locks live in #{established}, not #{requested}",
                           command: ("switch-backend #{requested}" if BACKENDS.include?(requested)))
      end

      # Points the tree at another backend, for `switch-backend` and nothing
      # else. Written beside the marker and renamed over it, so a reader sees
      # the old name or the new one, never an empty file. The caller is the
      # one who made sure the old store holds nothing that still counts.
      #
      # @param tree [Tree]
      # @param name [String] "file" or "redis"
      # @return [String] `name`
      def rebind(tree, name)
        path = marker_path(tree)
        FileUtils.mkdir_p(File.dirname(path))
        temp = "#{path}.#{Process.pid}.#{SecureRandom.hex(6)}.tmp"
        File.write(temp, "#{name}\n")
        File.rename(temp, path)
        name
      ensure
        FileUtils.rm_f(temp) if temp
      end

      # Claims a virgin tree. A Redis that was asked for is connected to
      # before the marker is written: a tree bound to a Redis that never
      # answered would refuse every later command. What `claim` hands back
      # is checked too, since another process may have claimed the tree for
      # the other backend in between.
      #
      # @param tree [Tree]
      # @param requested [String, nil]
      # @param redis_url [String, nil]
      # @return [Store::FileSystemStore, Store::RedisStore]
      # @raise [Unreachable] when Redis was asked for and does not answer
      # @raise [Mismatch] when another process claimed the tree for the other backend
      def establish(tree, requested, redis_url)
        store = build("redis", tree, redis_url:) if requested == "redis"
        claimed = agreed(claim(tree, requested || default_backend), requested)
        store || build(claimed, tree, redis_url:)
      end

      # @param name [String] "file" or "redis"
      # @param tree [Tree]
      # @param redis_url [String, nil] see {.for}
      # @return [Store::FileSystemStore, Store::RedisStore]
      # @raise [Mismatch] for any other name
      # @raise [Unreachable] when `redis_url` does not answer
      def build(name, tree, redis_url: nil)
        case name
        when "redis" then redis_url ? RedisStore.at(tree, redis_url) : RedisStore.found(tree)
        when "file" then FileSystemStore.new(tree)
        else raise Mismatch, "unknown backend #{name.inspect}, expected file or redis"
        end
      end

      # A marker that is missing, or still empty, is none. One that exists
      # but cannot be read is an error, named as such: taken for none, it
      # ended up reported as "exists but is empty", or, before that, let a
      # caller pick its own backend.
      #
      # @param tree [Tree]
      # @return [String, nil] the backend this tree already uses
      # @raise [Mismatch] when the marker exists but cannot be read
      def recorded(tree)
        path = marker_path(tree)
        value = File.read(path).strip
        value.empty? ? nil : value
      rescue Errno::ENOENT, Errno::ENOTDIR
        nil
      rescue SystemCallError => e
        raise Mismatch, "cannot read #{path}: #{e.message}; fix its permissions or delete it"
      end

      # Atomically claims the marker for a virgin tree with `name`, or, when a
      # concurrent process already claimed it first, reads back whatever that
      # process wrote instead. Either way, every caller ends up building the
      # same backend for this tree.
      #
      # The marker is written to a temp file and hard-linked into place, so
      # it never exists empty. Created with `O_EXCL` and written afterwards,
      # a loser of the race could read it in between, take "" for the
      # winner's backend, and refuse a tree that was about to agree with it.
      #
      # @param tree [Tree]
      # @param name [String] this process's proposed backend
      # @return [String] the backend actually recorded, which may not be `name`
      def claim(tree, name)
        path = marker_path(tree)
        FileUtils.mkdir_p(File.dirname(path))
        publish(path, name)
        name
      rescue Errno::EEXIST
        # Falling back to `name` here would let every caller keep its own
        # guess about a marker that stays empty: a silent split.
        settled(tree) || raise(Mismatch, "#{marker_path(tree)} exists but is empty; " \
                                         "write file or redis into it, or delete it")
      rescue SystemCallError
        name
      end

      # @param path [String] the marker
      # @param name [String]
      # @return [void]
      # @raise [Errno::EEXIST] when another process claimed the tree first
      def publish(path, name)
        temp = "#{path}.#{Process.pid}.#{SecureRandom.hex(6)}.tmp"
        File.write(temp, "#{name}\n")
        begin
          File.link(temp, path)
        rescue Errno::EEXIST
          raise
        rescue SystemCallError
          # Any filesystem that cannot hard-link falls back to the exclusive
          # create, whose create-then-write window `settled` covers.
          File.write(path, "#{name}\n", mode: File::WRONLY | File::CREAT | File::EXCL)
        end
      ensure
        FileUtils.rm_f(temp) if temp
      end

      # Waits briefly for a marker that exists but is still empty: an older
      # `alock` creates it first and writes its name a moment later.
      #
      # @param tree [Tree]
      # @return [String, nil] the recorded backend, or nil if none appeared
      def settled(tree)
        50.times do
          value = recorded(tree)
          return value if value

          sleep 0.01
        end
        nil
      end

      # @param tree [Tree]
      # @return [String] where the tree's backend marker lives
      def marker_path(tree) = File.join(tree.store_dir, MARKER)

      # @return [String] "redis" when one answers on REDIS_URL or, failing
      #   that, on RedisStore::LOCAL_URL; "file" when neither does
      def default_backend
        local_redis_available? ? "redis" : "file"
      end

      # @return [Boolean] whether a Redis client connected without error
      def local_redis_available?
        client, error = RedisStore.create_client
        !client.nil? && error.nil?
      end
    end
  end
end
