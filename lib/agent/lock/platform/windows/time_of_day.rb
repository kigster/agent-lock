# frozen_string_literal: true

module Agent
  module Lock
    module Platform
      class Windows
        # The arithmetic that reads the boot time out of a
        # `SYSTEM_TIMEOFDAY_INFORMATION`, kept apart from {Api} so it can be
        # checked on any platform.
        #
        # `BootTime` is not fixed for a boot. Every time the clock is set (a
        # w32time resync after sleep, a manual change) Windows moves it by the
        # same step, and adds that step to `BootTimeBias`. Read alone, one
        # clock step gave the same boot a new boot session, the record read as
        # `:rebooted`, and a live holder's lock was swept.
        module TimeOfDay
          # Bytes in `SYSTEM_TIMEOFDAY_INFORMATION`.
          SIZE = 48

          # Where `BootTime` sits.
          BOOT_TIME = 0

          # Where `BootTimeBias` sits, after `CurrentTime`, `TimeZoneBias`,
          # `TimeZoneId` and a reserved `ULONG`.
          BOOT_TIME_BIAS = 32

          module_function

          # Both read signed: a clock set back makes the bias negative, and
          # two's complement keeps the difference right either way.
          #
          # @param bytes [String] one `SYSTEM_TIMEOFDAY_INFORMATION`, as the call filled it
          # @return [Integer] the FILETIME this machine booted at, the same
          #   for the whole boot however often the clock is set
          def boot(bytes) = quad(bytes, BOOT_TIME) - quad(bytes, BOOT_TIME_BIAS)

          # @param bytes [String]
          # @param offset [Integer]
          # @return [Integer]
          def quad(bytes, offset) = bytes.byteslice(offset, 8).unpack1("q<")
          private_class_method :quad
        end
      end
    end
  end
end
