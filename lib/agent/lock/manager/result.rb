# frozen_string_literal: true

require_relative "unthawed"

module Agent
  module Lock
    class Manager
      # What every Manager verb returns.
      #
      # @!attribute [r] status
      #   @return [Symbol] what happened, such as :acquired, :held or :not_found
      # @!attribute [r] records
      #   @return [Array<Record>] the records involved, the subject first
      # @!attribute [r] message
      #   @return [String, nil] a warning worth printing, such as a partial freeze
      # @!attribute [r] unthawed
      #   @return [Array<Unthawed>] from `release_all`, each lock it released
      #   whose frozen files it could not thaw, with the checkout they are in
      #   (`unthawed.first.tree`, and `.host` when that is another machine);
      #   empty from every other verb
      Result = Data.define(:status, :records, :message, :unthawed) do
        # `message:` and `unthawed:` may be left out, since most verbs have
        # neither to give.
        #
        # @param status [Symbol]
        # @param records [Array<Record>]
        # @param message [String, nil]
        # @param unthawed [Array<Unthawed>]
        def initialize(status:, records:, message: nil, unthawed: [])
          super(status:, records:, message:, unthawed: unthawed.dup.freeze)
        end

        # Everything this result has to warn about, one entry each, for a
        # caller to print or log: {#message}, then each of {#unthawed} as
        # {Unthawed#to_s} words it (several lines, for a wide freeze).
        #
        # @return [Array<String>]
        def warnings = [message, *unthawed.map(&:to_s)].compact

        # @return [Integer] what the process should exit with
        def code = FAILING.include?(status) ? 1 : 0

        # @return [Record, nil] the one record most results are about
        def record = records.first
      end
    end
  end
end
