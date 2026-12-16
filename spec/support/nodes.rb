# frozen_string_literal: true

# A lock taken on another node: a host name, a machine, a boot session and
# a kernel none of which this one shares. Changing the host name alone no
# longer moves a lock off this machine, since liveness is decided by the
# machine and the boot session (see Record#node), and locality by the
# directory under its kernel (see Agent::Lock::Locality).
module NodeHelpers
  # @param host [String]
  # @return [Hash{Symbol => String}] fields for Record#with
  def another_node(host = "another-machine")
    { host: host, machine: "machine-of-#{host}", boot_session: "boot-of-#{host}", tree_id: "kernel-of-#{host}:1:1" }
  end
end

RSpec.configure { |config| config.include NodeHelpers }
