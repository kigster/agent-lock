# frozen_string_literal: true

require_relative "tree_command"

module Agent
  module Lock
    module CLI
      module Commands
        # Take a lock away from whoever holds it.
        #
        # Deliberately blunt and deliberately loud: an expired lock is reaped
        # on its own, so reaching for this means overruling a holder that still
        # looks alive. Whoever runs it owns the consequence.
        class Break < TreeCommand
          desc "Take a lock from its holder, even a live one; announce it first"

          argument :scope, required: true, desc: "The scope exactly as it was claimed"

          option :branch, type: :string,
                          desc: "Break the lock on the path taken on this branch, when several branches hold one"

          example ["'docs/**'", "'docs/**' --branch feature-x"]

          # @param scope [String]
          # @param options [Hash] `:dir`, `:locking_strategy`, `:redis_url`, `:branch`
          # @return [Manager::Result] :broken, :not_found or :ambiguous
          def call(scope:, **options)
            result = manager(options).break_lock(scope, branch: options[:branch])

            case result.status
            when :not_found then say("NOT LOCKED #{scope}")
            when :ambiguous then report_ambiguous(result.records, scope, "break")
            else report_broken(result.record)
            end

            finish(result)
          end

          private

          # @param record [Record]
          # @return [void]
          def report_broken(record)
            warn_("BREAKING #{scope_of(record)} in #{printable(record.repo || record.tree)}, " \
                  "held by #{holder_of(record)} #{branch_and_host(record)}")
            warn_("  intent: #{printable(record.intent, lines: true)}") unless record.intent.empty?
            say("Broken. You are responsible for having announced this first.")
          end
        end
      end
    end
  end
end
