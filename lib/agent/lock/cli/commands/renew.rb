# frozen_string_literal: true

require_relative "tree_command"
require_relative "../../grammar"

module Agent
  module Lock
    module CLI
      module Commands
        # Start a lock's clock over. Every lock expires once its holder has
        # left it untouched for its time limit; a holder busy for longer
        # renews it, or writes a `note`, which counts the same.
        #
        # A bare `renew` that finds nothing of yours exits 1: renewing nothing
        # is the answer an agent gets in the wrong store, and exit 0 there
        # let its real locks lapse while it believed them safe.
        class Renew < TreeCommand
          desc "Start the clock of your locks over, so they do not expire; no scope renews them all, " \
               "and exits 1 when you hold none in this store"

          argument :scope, required: false, desc: "One lock you hold; omit it to renew all of yours"
          ttl_option

          example ["", "'lib/billing/**'", "'lib/billing/**' --ttl 8h"]

          # @param scope [String, nil]
          # @param options [Hash] `:dir`, `:locking_strategy`, `:redis_url`, `:ttl`
          # @return [Manager::Result] :renewed, :not_found, :none_held, :refused or :interrupted
          def call(scope: nil, **options)
            manager = manager(options)
            result = manager.renew(scope)

            case result.status
            when :renewed then report_renewed(result.records)
            when :not_found then warn_("NOT LOCKED #{scope}, take the lock before renewing it")
            when :none_held then report_none_held(manager)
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
            say("Renewed #{Grammar.counted(records.size, "lock")}.")
          end

          # Said in the words `renew <scope>` uses for a lock that is not
          # there, naming the store, since the likeliest cause is that this
          # is not the one the locks were taken in.
          #
          # @param manager [Manager]
          # @return [void]
          def report_none_held(manager)
            warn_("NOT LOCKED: #{printable(manager.identity.id)} holds no lock in the store " \
                  "#{printable(manager.store.describe)}, so nothing was renewed")
            warn_("HINT: wrong store? Pass the -u or -s your locks were taken with, or set " \
                  "#{Store::REDIS_URL_ENV}. Right store? Then they lapsed: acquire them again")
          end
        end
      end
    end
  end
end
