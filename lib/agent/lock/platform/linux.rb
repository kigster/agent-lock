# frozen_string_literal: true

require_relative "posix"

module Agent
  module Lock
    module Platform
      # Linux: `ps`, plus the node reads from /proc and the machine id, each
      # read at most once per process.
      #
      # Both carry the pid namespace. Two containers started from one image
      # on one host share the kernel's boot id and, often, the image's
      # machine id, and still cannot see each other's processes; with the
      # namespace in both, each is a node of its own to the other, which
      # leaves their locks to the time limit rather than ending them.
      class Linux < Posix
        # Where the kernel keeps the id of the current boot.
        BOOT_ID = "/proc/sys/kernel/random/boot_id"

        # Where the machine id is kept, in the order tried.
        MACHINE_IDS = %w[/etc/machine-id /var/lib/dbus/machine-id].freeze

        # The link naming this process's pid namespace.
        PID_NAMESPACE = "/proc/self/ns/pid"

        # @return [String, nil] the boot id, then the pid namespace when readable
        def boot_session = remember(:boot_session) { scoped(File.read(BOOT_ID)) }

        # @return [String, nil] the machine id, then the pid namespace when readable
        def machine
          remember(:machine) do
            found = MACHINE_IDS.find { |path| File.readable?(path) && !File.read(path).strip.empty? }
            found && scoped(File.read(found))
          end
        end

        private

        # @param id [String]
        # @return [String, nil] `id/pid:[4026531836]`, or the id alone
        def scoped(id)
          base = id.to_s.strip
          return nil if base.empty?

          namespace = File.readlink(PID_NAMESPACE)
          "#{base}/#{namespace}"
        rescue SystemCallError
          base
        end
      end
    end
  end
end
