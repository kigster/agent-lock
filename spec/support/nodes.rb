# frozen_string_literal: true

# A lock taken on another node: a host name, a machine and a boot session
# none of which this one shares. Changing the host name alone no longer
# moves a lock off this machine, since liveness is decided by the machine
# and the boot session (see Record#node).
module NodeHelpers
  # @param host [String]
  # @return [Hash{Symbol => String}] fields for Record#with
  def another_node(host = "another-machine")
    { host: host, machine: "machine-of-#{host}", boot_session: "boot-of-#{host}" }
  end
end

RSpec.configure { |config| config.include NodeHelpers }
