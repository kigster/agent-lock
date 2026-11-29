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

          example ["'docs/**'"]

          # @param scope [String]
          # @param options [Hash] `:dir`, `:locking_strategy`, `:redis_url`
          # @return [Manager::Result] :broken or :not_found
          def call(scope:, **options)
            result = manager(options).break_lock(scope)

            if result.status == :not_found
              say("NOT LOCKED #{scope}")
            else
              warn_("BREAKING #{scope_of(result.record)}, held by #{holder_of(result.record)}")
              warn_("  intent: #{printable(result.record.intent, lines: true)}") unless result.record.intent.empty?
              say("Broken. You are responsible for having announced this first.")
            end

            finish(result)
          end
        end
      end
    end
  end
end
