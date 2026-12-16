# frozen_string_literal: true

require "socket"
require_relative "redis_store"
require_relative "../record"
require_relative "../ttl"

module Agent
  module Lock
    module Store
      # Every lock in one Redis, across repositories. The file store has no
      # equivalent: its records live inside one checkout's `.git` and cannot
      # be listed from anywhere else.
      #
      # Keys are the ones {RedisStore} writes, `[alock-<version>-<slug>]-<sha256>:<id>`.
      # The mutex beside them is not a lock and is skipped. Anything still
      # under the old `agent-lock:` prefix is counted by the listings, and
      # read only by {#held_by}, so `release-all` can clear it.
      class RedisIndex
        # What every key started with before the label named the repository.
        # The old mutex was `agent-lock-mutex:`, so it does not match.
        LEGACY_PREFIX = "agent-lock:"

        # A lock key. The slug is everything after `alock-v<major>-`
        # up to the closing bracket, which for GitHub is `owner/name`.
        LOCK_KEY = /\A\[(?<label>alock-(?<version>v\d+)-(?<slug>[^\]]+))\]-(?<digest>[0-9a-f]{64}):(?<id>.+)\z/

        # A lock key 0.x to 3.x wrote: `agent-lock:<12 hex>:<id>`, the digest
        # of the checkout's path (0.x, 2.x) or of its repository (3.x).
        LEGACY_KEY = /\A#{Regexp.escape(LEGACY_PREFIX)}(?<digest>[0-9a-f]+):(?<id>.+)\z/

        # What {#held_by} scans: every key format this gem has ever written.
        # `[[]` is one literal `[`, see RedisStore#scan_match.
        SCANS = ["[[]alock-v*", "#{LEGACY_PREFIX}*"].freeze

        # How {.origin} names the format of a legacy key.
        LEGACY_VERSION = "v0-v3"

        # One row of `show repos`.
        #
        # @!attribute [r] namespace
        #   @return [String] `alock-v4-kigster/laser-cutter`, brackets aside
        # @!attribute [r] count
        #   @return [Integer] locks under that label, every branch included
        # @!attribute [r] bytes
        #   @return [Integer, nil] their `MEMORY USAGE` summed, nil when Redis
        #     cannot say
        Repo = Data.define(:namespace, :count, :bytes)

        # One lock, still carrying the record {RedisStore} wrote.
        #
        # @!attribute [r] record
        #   @return [Record]
        # @!attribute [r] namespace
        #   @return [String] the same label as {Repo#namespace}
        Lock = Data.define(:record, :namespace)

        # @param client [::Redis]
        def initialize(client)
          @client = client
        end

        # @param url [String, nil] nil searches the way {RedisStore.open} does
        # @return [RedisIndex]
        # @raise [Store::Unreachable]
        def self.open(url = nil) = new(RedisStore.open(url))

        # `github.com/kigster/laser-cutter` and `kigster/laser-cutter` are the
        # same repository. Any other forge keeps its host, the way
        # {Tree#redis_slug} writes it: `gitlab.com/kigster/laser-cutter`. A
        # bare name is refused; the slug is then matched whole, never as a
        # prefix of some other one.
        #
        # @param text [String]
        # @return [String]
        # @raise [Error]
        def self.normalize_slug(text)
          slug = text.to_s.strip.sub(%r{\Agithub\.com/}i, "").delete_suffix("/").delete_suffix(".git")
          return slug if slug.match?(%r{\A[^/]+(?:/[^/]+)+\z})

          raise Error, "pass the repository as owner/name, for example kigster/laser-cutter, " \
                       "or host/owner/name for a forge other than GitHub"
        end

        # The repository `show repo` reads when none is named: the origin
        # remote of the checkout `dir` is in.
        #
        # @param dir [String] a directory inside a checkout
        # @return [String] `owner/name`, or `host/owner/name` off GitHub
        # @raise [Error] when `dir` is in no checkout with an origin remote
        def self.slug_for(dir = Dir.pwd)
          Tree.for(dir).origin_slug ||
            raise(Error, "no repository named, and #{dir} is not in a checkout with an origin remote. " \
                         "Pass it as owner/name")
        end

        # @param key [String, nil] a lock's key
        # @return [String, nil] the mutex of the repository that key belongs
        #   to, beside its locks (RedisStore#mutex_key); nil for a legacy key
        def self.mutex_of(key) = LOCK_KEY.match(key.to_s)&.then { "[#{it[:label]}]-mutex" }

        # @param key [String]
        # @return [Record, nil] the lock at `key`, with the text read from it as
        #   its {Record#source}; nil for anything else or a key gone since the scan
        def record_at(key)
          found = LOCK_KEY.match(key) || LEGACY_KEY.match(key)
          return nil unless found

          text = client.get(key)
          Record.parse(text, key: key)&.with(id: found[:id], source: text)
        end

        # @param bytes [Integer, nil]
        # @return [String]
        def self.format_bytes(bytes)
          return "n/a" if bytes.nil?
          return "#{bytes} B" if bytes < 1024

          value, unit = bytes < (1024 * 1024) ? [bytes / 1024.0, "KB"] : [bytes / (1024.0 * 1024), "MB"]
          format("%<value>.1f %<unit>s", value:, unit:)
        end

        # @return [Array<Repo>] every label, fewest locks last
        def repos
          grouped.map { |label, entries| Repo.new(label, entries.size, bytes_of(entries)) }
                 .sort_by { |repo| [-repo.count, repo.namespace] }
        end

        # Matched whatever case the name is typed in. A label is written
        # lower-case (see Tree.normalize_remote), so `Acme/App`, which is how
        # the forge shows the repository, used to find nothing. The same
        # match still reaches a label 4.0.0 wrote in the remote's own case,
        # which no store reads any more and `show repos` goes on listing.
        #
        # @param slug [String] `owner/name`, a GitHub URL path, or
        #   `host/owner/name` on another forge
        # @return [Array<Lock>]
        # @raise [Error] when `slug` is a bare name
        def locks(slug)
          wanted = self.class.normalize_slug(slug)
          pattern = /\Aalock-v\d+-#{Regexp.escape(wanted)}\z/i
          grouped.select { |label, _entries| label.match?(pattern) }
                 .flat_map { |label, entries| entries.map { |entry| Lock.new(entry[:record], label) } }
                 .sort_by { |lock| [lock.record.scope, lock.record.created_at.to_s] }
        end

        # Every lock in this Redis that `identity` holds (its own and its
        # sub-agents', never its parent's: see Record#held_by?), in every
        # repository and under every key format this gem has written. A lock
        # an older version wrote lacks the newer fields, and is still matched
        # by its holder, which every version has recorded.
        #
        # @param identity [Identity]
        # @return [Array<Record>] each carrying the key it was read from
        def held_by(identity)
          SCANS.flat_map { |pattern| client.scan_each(match: pattern).to_a }.uniq.sort
               .filter_map { |key| record_at(key) }
               .select { |record| record.held_by?(identity) }
        end

        # The repository and the key format a lock read from Redis was
        # stored under, for grouping what `release-all` released.
        #
        # @param record [Record] read with its key
        # @return [Array(String, String)] e.g. `["kigster/agent-lock", "v5"]`
        def self.origin(record)
          found = LOCK_KEY.match(record.key.to_s)
          return [found[:slug], found[:version]] if found

          [record.repo || record.tree || "unknown", LEGACY_VERSION]
        end

        # @return [Integer] keys an older gem wrote under {LEGACY_PREFIX}, which
        #   this version neither lists nor reaps; `release-all` clears its own
        def legacy_count = client.scan_each(match: "#{LEGACY_PREFIX}*").to_a.uniq.size

        # A lock past its limit is "lapsed", whatever its holder is doing.
        # `show` never sweeps, and the key of a lock that froze files outlives
        # it by Ttl::ENFORCED_GRACE so a sweep can still thaw them; listed
        # by its holder alone, it looked held for up to a day after the next
        # `check` would have answered free.
        #
        # @param record [Record]
        # @return [String] "lapsed", or what {.holder} answers
        def self.alive(record) = record.lapsed?(Ttl::DEFAULT) ? "lapsed" : holder(record)

        # Whether the holder can be checked from this machine, and the answer.
        #
        # A pid in another process table cannot be asked. Reporting it alive
        # is how a dead process on a build box used to look occupied forever.
        #
        # @param record [Record]
        # @return [String] "yes", "no", or "unknown"
        def self.holder(record)
          return "no" if record.node == :rebooted && record.pid
          return "unknown" unless record.node == :same_boot && record.pid

          case ProcessInfo.alive?(record.pid, started_at: record.started_at, started: record.started)
          when true then "yes"
          when false then "no"
          else "unknown"
          end
        end

        private

        attr_reader :client

        # @return [Hash{String => Array<Hash>}]
        def grouped
          @grouped ||= each_lock.group_by { |entry| entry[:label] }
        end

        # @return [Array<Hash>]
        def each_lock
          client.scan_each(match: "[[]alock-*").to_a.uniq.filter_map { |key| read(key) }
        end

        # @param key [String]
        # @return [Hash, nil] nil for the mutex and for a value that is not a lock
        def read(key)
          found = LOCK_KEY.match(key)
          return nil unless found

          record = Record.parse(client.get(key))
          return nil unless record

          { label: found[:label], key: key, record: record.with(id: found[:id]) }
        end

        # @param entries [Array<Hash>]
        # @return [Integer, nil] nil when Redis has no MEMORY USAGE
        def bytes_of(entries)
          entries.sum { |entry| memory(entry[:key]) }
        rescue Redis::CommandError
          nil
        end

        # @param key [String]
        # @return [Integer]
        # @raise [Redis::CommandError] when this Redis has no MEMORY USAGE
        def memory(key)
          client.call("MEMORY", "USAGE", key).to_i
        end
      end
    end
  end
end
