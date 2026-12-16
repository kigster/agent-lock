# frozen_string_literal: true

module Agent
  module Lock
    module Platform
      # One step of a walk up the process tree, as every platform's
      # `lineage` gives it.
      #
      # @!attribute [r] pid
      #   @return [Integer]
      # @!attribute [r] parent
      #   @return [Integer, nil] nil when the parent is gone or cannot be told
      # @!attribute [r] name
      #   @return [String] the executable's name, without its path
      Ancestor = Data.define(:pid, :parent, :name)
    end
  end
end
