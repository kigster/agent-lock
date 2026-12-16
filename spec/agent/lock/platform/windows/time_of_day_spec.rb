# frozen_string_literal: true

RSpec.describe Agent::Lock::Platform::Windows::TimeOfDay do
  # 2026-12-15T08:00:00Z, as a FILETIME.
  let(:booted) { ((Time.utc(2026, 12, 15, 8) - Time.utc(1601)) * 10_000_000).to_i }

  # A SYSTEM_TIMEOFDAY_INFORMATION as the kernel fills it after the clock was
  # set by `step` 100 ns ticks in all since boot: BootTime moved by the step,
  # and BootTimeBias holds it.
  def filled(step)
    bytes = "\0".b * described_class::SIZE
    bytes[described_class::BOOT_TIME, 8] = [booted + step].pack("q<")
    bytes[described_class::BOOT_TIME_BIAS, 8] = [step].pack("q<")
    bytes
  end

  it "reads one boot time for one boot, however often the clock was set" do
    steps = [0, 30 * 10_000_000, -(5 * 60 * 10_000_000)]

    expect(steps.map { described_class.boot(filled(it)) }).to eq([booted] * 3)
  end

  it "gives one boot session for one boot, before and after a clock step" do
    sessions = [0, 30 * 10_000_000].map do |step|
      api = instance_double(Agent::Lock::Platform::Windows::Api,
                            boot_time: described_class.boot(filled(step)), machine_guid: "5c1f-guid")
      Agent::Lock::Platform::Windows.new(api: api).boot_session
    end

    expect(sessions.uniq).to eq(["#{Agent::Lock::Platform::Posix.fingerprint("5c1f-guid")}/#{booted}"])
  end
end
