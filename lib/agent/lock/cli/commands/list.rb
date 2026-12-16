# frozen_string_literal: true

require_relative "listing"
require_relative "tree_command"

module Agent
  module Lock
    module CLI
      module Commands
        # Every lock in this repository. Another repository's locks are not
        # this command's, even when they share a Redis.
        class List < TreeCommand
          desc "Every lock in this repository"

          option :json, type: :boolean, default: false, desc: "Print every record as JSON, with status and stale"
          option :notes, type: :boolean, default: false,
                         desc: "Print each lock's progress notes on the row under it"

          example ["", "--notes", "--json"]

          # @param options [Hash] `:dir`, `:locking_strategy`, `:redis_url`, `:json`, `:notes`
          # @return [Manager::Result]
          def call(**options)
            manager = manager(options)
            result = manager.list
            records = result.records.select { |record| this_repo?(record, manager.tree) }

            name_store(manager.store)
            if options[:json]
              report_records(records, json: true, stale_minutes: manager.stale_minutes)
            else
              report_listing(records, manager, notes: options[:notes])
            end

            finish(result)
          end

          private

          # An empty listing reads the same for "nothing is held" and for "this
          # is not the store the others write to", and a REDIS_URL that does not
          # answer falls back to another Redis without a word. On STDERR, and
          # with `--json` too, so what goes down a pipe is the listing alone and
          # the JSON stays the array it was. The Redis URL is masked by
          # {Store::RedisStore#describe}.
          #
          # @param store [Store::FileSystemStore, Store::RedisStore]
          # @return [void]
          def name_store(store) = warn_("store: #{store.describe}")

          # A record with no repository recorded was written before that
          # field existed, into this checkout's own store.
          #
          # @param record [Record]
          # @param tree [Tree]
          # @return [Boolean]
          def this_repo?(record, tree) = record.repo.nil? || record.repo == tree.repo

          # @param records [Array<Record>]
          # @param manager [Manager]
          # @param notes [Boolean]
          # @return [void]
          def report_listing(records, manager, notes:)
            warn_(file_notice) if records.any? && manager.store.is_a?(Store::FileSystemStore)
            say(Listing.new(records, tree: manager.tree, stale_minutes: manager.stale_minutes, notes: notes).to_s)
            records.select(&:orphaned?).each { |record| advise_interrupted(record) }
          end

          # The namespace column is the Redis label, including for a lock that
          # was written to disk. Without this line, `show repos` looks empty
          # for a lock `ls` just printed. On STDERR, beside the `store:` line
          # and as `show`'s file-store hint is, so STDOUT is the listing alone.
          #
          # @return [String]
          def file_notice = "file store: #{program} show reads Redis, not these locks"
        end
      end
    end
  end
end
