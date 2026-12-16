# frozen_string_literal: true

# kept deliberate: this gem loads what it needs, in order

require_relative "lock/version"
require_relative "lock/error"
require_relative "lock/text"
require_relative "lock/grammar"

# The namespace this gem lives in. It defines nothing of its own.
module Agent
  # Advisory locks for the several coding agents that end up in one checkout.
  #
  # `Agent::Lock` is the library; `agent-lock` is the executable. Everything
  # the CLI does is a method on Manager, which prints nothing and exits
  # nothing, so the whole lifecycle is testable without capturing output.
  module Lock
  end
end

require_relative "lock/process_info"
require_relative "lock/identity"
require_relative "lock/tree"
require_relative "lock/scope"
require_relative "lock/ttl"
require_relative "lock/record"
require_relative "lock/freeze"
require_relative "lock/skill"
require_relative "lock/store"
require_relative "lock/store/file_system_store"
require_relative "lock/store/redis_store"
require_relative "lock/store/redis_index"
require_relative "lock/store/index_source"
require_relative "lock/manager"
require_relative "lock/facade"
require_relative "lock/launcher"
require_relative "lock/cli"
