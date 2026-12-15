# frozen_string_literal: true

require_relative "tree_command"

module Agent
  module Lock
    module CLI
      module Commands
        # Start a lock's clock over. Every lock expires once its holder has
        # left it untouched for its time limit; a holder busy for longer
        # renews it, or writes a `note`, which counts the same.
        class Renew < TreeCommand
          desc "Start the clock of your locks over, so they do not expire; no scope renews them all"

          argument :scope, required: false, desc: "One lock you hold; omit it to renew all of yours"
          ttl_option

          example ["", "'lib/billing/**'", "'lib/billing/**' --ttl 8h"]

          # @param scope [String, nil]
          # @param options [Hash] `:dir`, `:locking_strategy`, `:redis_url`, `:ttl`
          # @return [Manager::Result] :renewed, :not_found, :refused or :interrupted
          def call(scope: nil, **options)
            result = manager(options).renew(scope)

            case result.status
            when :renewed then report_renewed(result.records)
            when :not_found then warn_("NOT LOCKED #{scope}, take the lock before renewing it")
            when :refused then warn_("REFUSED: #{scope_of(result.record)} is held by #{holder_of(result.record)}")
            when :interrupted
              warn_("INTERRUPTED WORK on #{scope_of(result.record)}; resume it before renewing it")
              advise_interrupted(result.record)
            end

            finish(result)
          end

          private

          # @param records [Array<Record>]
          # @return [void]
          def report_renewed(records)
            records.each do |record|
              expiry = record.expires_at(Ttl::DEFAULT).utc.iso8601
              say("RENEWED #{scope_of(record)}  (expires #{expiry}, #{Ttl.human(record.ttl)} after a touch)")
            end
            say("Renewed #{records.size} lock(s).")
          end
        end
      end
    end
  end
end
