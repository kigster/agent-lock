# frozen_string_literal: true

require_relative "tree_command"
require_relative "../../grammar"

module Agent
  module Lock
    module CLI
      module Commands
        # What a session should run when it finishes, so the next one does not
        # have to work out whether it crashed.
        #
        # On Redis it reaches every repository in that Redis and every key
        # format any version of this gem wrote; the file store keeps one
        # repository's locks, so there it is this repository only.
        class ReleaseAll < TreeCommand
          desc "Release all locks of this session and its sub-agents: on Redis in every repository, " \
               "on the file store in this one"

          option :dry_run, type: :boolean, default: false, aliases: ["-n"],
                           desc: "Print what would be released, and release nothing"

          example ["", "--dry-run"]

          # @param options [Hash] `:dir`, `:locking_strategy`, `:redis_url`, `:dry_run`
          # @return [Manager::Result] with every record it released, or would have
          def call(**options)
            dry_run = options[:dry_run]
            result = manager(options).release_all(dry_run:)
            report(result.records, dry_run:)
            # A lock released whose files are still frozen gets a line of
            # its own, naming the checkout, so `chflags` can be run there.
            result.warnings.each { warn_(it) }
            finish(result)
          end

          private

          # @param records [Array<Record>] what was released, or would have been
          # @param dry_run [Boolean]
          # @return [void]
          def report(records, dry_run:)
            verb = dry_run ? "WOULD RELEASE" : "RELEASED"
            groups(records).each do |(repo, format), group|
              say("#{printable(repo)} (#{format})")
              group.each { |record| say("  #{verb} #{scope_of(record)}  #{where(record)}") }
            end
            say("#{dry_run ? "Would release" : "Released"} #{Grammar.counted(records.size, "lock")}.")
          end

          # @param records [Array<Record>]
          # @return [Hash{Array(String, String) => Array<Record>}] by repository, then key format
          def groups(records) = records.group_by { |record| origin(record) }.sort.to_h

          # @param record [Record]
          # @return [Array(String, String)] the repository and the key format it was stored under
          def origin(record)
            return Store::RedisIndex.origin(record) if record.key

            [record.repo || record.tree || "unknown", "file store"]
          end

          # @param record [Record]
          # @return [String] the branch it was taken on, and where
          def where(record)
            "branch #{printable(record.branch || "(detached)")} on #{printable(record.host || "unknown host")}"
          end
        end
      end
    end
  end
end
