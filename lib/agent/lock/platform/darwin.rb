# frozen_string_literal: true

require_relative "posix"

module Agent
  module Lock
    module Platform
      # macOS: `ps`, plus the node reads from `sysctl` and `ioreg`, each run
      # at most once per process.
      class Darwin < Posix
        # @return [String, nil] `kern.bootsessionuuid`, new on every boot
        def boot_session = remember(:boot_session) { run("sysctl", "-n", "kern.bootsessionuuid") }

        # @return [String, nil] the boot session: macOS has no namespaces to
        #   tell apart within one boot
        def boot_id = boot_session

        # @return [String, nil] the `IOPlatformUUID` of the hardware, hashed
        #   (see Posix#fingerprint)
        def machine
          remember(:machine) do
            fingerprint(run("ioreg", "-rd1", "-c", "IOPlatformExpertDevice")[/"IOPlatformUUID"\s*=\s*"([^"]+)"/, 1])
          end
        end
      end
    end
  end
end
