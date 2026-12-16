# frozen_string_literal: true

require "dry/cli/ui"
require "shellwords"
require "socket"
require_relative "base"
require_relative "../../store/index_source"
require_relative "../../grammar"

module Agent
  module Lock
    module CLI
      module Commands
        # Redis only. These commands read every repository in one Redis, so
        # `--dir` would name a checkout they never open, and the file store
        # has nothing for them to read.
        #
        # Which Redis is the one every other verb would use here: `-u`, then
        # AGENT_LOCK_REDIS_URL, then the store this checkout recorded. A
        # checkout bound to the file store is refused rather than shown some
        # other Redis. See {Store::IndexSource}.
        #
        # @abstract
        class Show < Base
          include Dry::CLI::UI

          # @param subclass [Class<Show>]
          # @return [void]
          def self.inherited(subclass)
            super
            subclass.option :redis_url, type: :string, aliases: ["-u"],
                                        desc: "The one Redis to read, with no fallback (env: " \
                                              "AGENT_LOCK_REDIS_URL). Without either, the Redis this " \
                                              "checkout's locks are in; outside a checkout, REDIS_URL " \
                                              "or the local Redis"
          end

          private

          # @param options [Hash]
          # @return [Store::RedisIndex]
          # @raise [Dry::CLI::Error] when `--redis-url` is present and empty
          # @raise [Store::Mismatch] when this checkout's locks are in the file store
          # @raise [Store::Unreachable] when Redis does not answer
          def index(options)
            url = options[:redis_url]&.strip
            raise Dry::CLI::Error, "--redis-url is empty" if url && url.empty?

            Store::IndexSource.for(redis_url: url)
          end

          # @param rows [Array<Array<#to_s>>]
          # @param header [Array<String>]
          # @param empty [String] printed instead of a header when there are no rows
          # @param slug [String, nil] the repository asked for, nil for every repository
          # @return [void]
          def table(rows, header:, empty:, slug: nil)
            rows.empty? ? say(empty) : ui.table(rows, header: header)
            note_file_store(slug)
          end

          # A named Redis read from a checkout bound to the file store holds
          # none of that checkout's locks, and `list` prints a namespace for a
          # file-store lock too, which reads as a Redis key. So the note is
          # printed with rows as well as without: a table of a clone's locks,
          # with nothing said, read as the whole picture while this
          # checkout's agents held locks in the file store. On STDERR, so the
          # table stays pipeable.
          #
          # @param slug [String, nil]
          # @return [void]
          def note_file_store(slug)
            hint = file_store_hint(slug)
            warn_(hint) if hint
          end

          # Nil whenever the marker cannot be read: a hint must not turn an
          # empty answer into an error.
          #
          # @param slug [String, nil]
          # @return [String, nil] nil unless this checkout is the one asked
          #   about and its locks are in the file store
          def file_store_hint(slug)
            tree = Tree.for
            return unless Store.recorded(tree) == "file"
            return if slug && tree.origin_slug != Store::RedisIndex.normalize_slug(slug)

            "This checkout's locks are in the file store. `#{program} list` prints them."
          rescue Error
            nil
          end

          # The command that drops this lock. `break`, because `release` only
          # works for the session that holds it. The branch is a comment, so
          # the line still pastes: two branches can hold the same scope.
          #
          # @param record [Record]
          # @return [String]
          def release_command(record)
            branch = shell(record.branch || "detached")
            host = record.host && record.host != Socket.gethostname ? " on #{shell(record.host)}" : ""
            "#{program} break --dir #{shell(record.tree)} #{shell(record.scope)}  # #{branch}#{host}"
          end

          # @param record [Record]
          # @return [String]
          def held_for(record)
            Dry::CLI::UI::Duration.format(Time.now.utc - Time.parse(record.created_at))
          rescue ArgumentError, TypeError
            "unknown"
          end
        end

        # `alock show repos`.
        class ShowRepos < Show
          desc "Redis: every repository, how many locks it holds, and the memory they use"

          example ["", "-u redis://127.0.0.1:6379/0"]

          # @param options [Hash] `:redis_url`
          # @return [void]
          def call(**options)
            found = index(options)
            rows = found.repos.map { |repo| row(repo) }
            table(rows, header: %w[Namespace Locks Memory], empty: "No locks in Redis.")
            warn_legacy(found.legacy_count)
          end

          private

          # @param repo [Store::RedisIndex::Repo]
          # @return [Array<String, Integer>]
          def row(repo) = [printable(repo.namespace), repo.count, Store::RedisIndex.format_bytes(repo.bytes)]

          # Locks an older gem wrote are in no table above and stop nobody.
          # Saying nothing would let them pass for an empty Redis.
          #
          # @param count [Integer]
          # @return [void]
          def warn_legacy(count)
            return if count.zero?

            warn_("#{Grammar.counted(count, "key")} under the old `#{Store::RedisIndex::LEGACY_PREFIX}` prefix " \
                  "#{Grammar.agree(count, "is", "are")} not read by this version and " \
                  "#{Grammar.agree(count, "blocks", "block")} nobody. Delete " \
                  "#{Grammar.agree(count, "it once its holder is", "them once their holders are")} done.")
          end
        end

        # `alock show repo [owner/name]`.
        class ShowRepo < Show
          desc "Redis: the locks held on one repository"

          argument :repo, required: false,
                          desc: "owner/name on GitHub, host/owner/name on any other forge " \
                                "(default: the origin remote of the checkout you are in)"

          example ["", "kigster/laser-cutter", "gitlab.com/kigster/laser-cutter"]

          # @param repo [String, nil] nil or blank for the checkout this runs in
          # @param options [Hash] `:redis_url`
          # @return [void]
          # @raise [Error] when no repository is named and the current
          #   directory is in no checkout with an origin remote
          def call(repo: nil, **options)
            repo = Store::RedisIndex.slug_for if repo.to_s.strip.empty?
            locks = index(options).locks(repo)
            rows = locks.map { |lock| row(lock.record) }
            table(rows, header: %w[Scope Holder Held Alive Release], empty: "No locks for #{repo}.", slug: repo)
          end

          private

          # @param record [Record]
          # @return [Array<String>]
          def row(record)
            [scope_of(record), holder_of(record), held_for(record),
             Store::RedisIndex.alive(record), release_command(record)]
          end
        end
      end
    end
  end
end
