# frozen_string_literal: true

require_relative "tree_command"

module Agent
  module Lock
    module CLI
      module Commands
        # Give a scope back.
        class Release < TreeCommand
          desc "Give back a lock you hold, thawing any files it froze"

          argument :scope, required: true, desc: "The path or glob you locked"

          option :branch, type: :string,
                          desc: "Release your lock on the path taken on this branch, when several branches hold one"

          example ["'lib/billing/**'", "lib/billing/tax.rb", "'lib/billing/**' --branch feature-x"]

          # @param scope [String] the scope exactly as it was claimed
          # @param options [Hash] `:dir`, `:locking_strategy`, `:redis_url`, `:branch`
          # @return [Manager::Result] :released, :not_found, :refused or :ambiguous
          def call(scope:, **options)
            result = manager(options).release(scope, branch: options[:branch])

            case result.status
            when :released then say("RELEASED #{scope_of(result.record)}")
            when :not_found then say("NOT LOCKED #{scope}")
            when :ambiguous then report_ambiguous(result.records, scope, "release")
            when :refused
              warn_("REFUSED: #{scope_of(result.record)} is held by #{holder_of(result.record)}, not you")
            end

            finish(result)
          end
        end
      end
    end
  end
end
