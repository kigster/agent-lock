# frozen_string_literal: true

RSpec.describe Agent::Lock::Platform do
  # Named in full: inside the nested groups `described_class` is the
  # implementation, not the module that chooses one.
  after { Agent::Lock::Platform.current = nil } # rubocop:disable RSpec/DescribedClass

  # @param id [String] a raw machine id
  # @return [String] what a lock records for it
  def hashed(id) = OpenSSL::HMAC.hexdigest("SHA256", Agent::Lock::Platform::Posix::MACHINE_KEY, id)[0, 32]

  describe ".detect" do
    it "chooses by RUBY_PLATFORM, and knows nothing of anything else" do
      names = %w[arm64-darwin25 x86_64-linux x64-mingw-ucrt x86_64-freebsd14]
      found = names.map { described_class.detect(it).class }

      expect(found).to eq([described_class::Darwin, described_class::Linux, described_class::Windows,
                           described_class::Unknown])
    end
  end

  describe described_class::Posix do
    subject(:platform) { described_class.new }

    it "takes a refused rename at its word, since a rename here replaces an open file" do
      expect(platform.contended_rename?).to be(false)
    end

    it "answers the process questions about this process", :posix do
      aggregate_failures do
        expect(platform.command(Process.pid)).to match(%r{\A[^/]+\z})
        expect(platform.parent_of(Process.pid)).to eq(Process.ppid)
        expect(platform.started_at(Process.pid)).to match(/\A\d{4}-\d\d-\d\dT/)
      end
    end

    it "walks up from this process to its parent, asking only as far as it is walked", :posix do
      first = platform.lineage(Process.pid).first

      expect([first.pid, first.parent, first.name]).to eq([Process.pid, Process.ppid, platform.command(Process.pid)])
    end

    it "says nothing about a process that is gone", :posix do
      pid = Process.spawn("true")
      Process.wait(pid)

      expect([platform.command(pid), platform.started_at(pid)]).to eq([nil, nil])
    end

    # #89: a missing `ps` read as "every holder is gone".
    it "cannot tell, rather than gone, when ps cannot run" do
      allow(IO).to receive(:popen).and_raise(Errno::ENOENT)

      aggregate_failures do
        expect { platform.started_at(Process.pid) }.to raise_error(Agent::Lock::Platform::Unanswerable)
        Agent::Lock::Platform.current = platform
        expect(Agent::Lock::ProcessInfo.alive?(Process.pid, started_at: "2026-01-01T00:00:00Z")).to be_nil
        expect(Agent::Lock::ProcessInfo.started_at(Process.pid)).to be_nil
      end
    end

    # A `ps` that rejects the options (BusyBox) prints nothing for every pid.
    it "cannot tell, rather than gone, when ps answers nothing even for this process" do
      allow(IO).to receive(:popen).and_return("")

      aggregate_failures do
        expect { platform.command(Process.pid) }.to raise_error(Agent::Lock::Platform::Unanswerable, /-o comm=/)
        Agent::Lock::Platform.current = platform
        expect(Agent::Lock::ProcessInfo.alive?(12_345, started_at: "2026-01-01T00:00:00Z")).to be_nil
      end
    end

    it "knows a login shell for a shell" do
      expect(%w[zsh -bash ruby].map { platform.shell?(it) }).to eq([true, true, false])
    end

    it "cannot tell the node" do
      expect([platform.machine, platform.boot_session, platform.boot_id]).to eq([nil, nil, nil])
    end
  end

  describe described_class::Darwin do
    let(:platform) { described_class.new }

    it "reads the boot session and the hardware uuid once each" do
      allow(platform).to receive(:run).with("sysctl", "-n", "kern.bootsessionuuid").and_return("BOOT-1\n")
      allow(platform).to receive(:run).with("ioreg", "-rd1", "-c", "IOPlatformExpertDevice")
                                      .and_return(%(  "IOPlatformUUID" = "HW-1"\n))

      2.times { [platform.boot_session, platform.machine] }

      aggregate_failures do
        expect([platform.boot_session, platform.machine, platform.boot_id]).to eq(["BOOT-1", hashed("HW-1"), "BOOT-1"])
        expect(platform).to have_received(:run).twice
      end
    end

    it "cannot tell when the command is missing" do
      allow(platform).to receive(:run).and_raise(Errno::ENOENT)

      expect([platform.boot_session, platform.machine]).to eq([nil, nil])
    end
  end

  describe described_class::Linux do
    subject(:platform) { described_class.new }

    before do
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:readable?).and_call_original
    end

    it "scopes the boot id and the machine id to the pid namespace" do
      allow(File).to receive(:read).with(described_class::BOOT_ID).and_return("boot-1\n")
      allow(File).to receive(:readable?).with("/etc/machine-id").and_return(true)
      allow(File).to receive(:read).with("/etc/machine-id").and_return("machine-1\n")
      allow(File).to receive(:readlink).with(described_class::PID_NAMESPACE).and_return("pid:[4026531836]")

      expect([platform.boot_session, platform.machine])
        .to eq(["boot-1/pid:[4026531836]", hashed("machine-1/pid:[4026531836]")])
    end

    # Every namespace on one kernel reads the same boot id, which is what
    # lets two containers sharing a checkout see that they do (Locality).
    it "reads the boot id without the pid namespace, once" do
      allow(File).to receive(:read).with(described_class::BOOT_ID).and_return("boot-1\n")

      2.times { platform.boot_id }

      aggregate_failures do
        expect(platform.boot_id).to eq("boot-1")
        expect(File).to have_received(:read).with(described_class::BOOT_ID).once
      end
    end

    it "falls back to the dbus machine id" do
      allow(File).to receive(:readable?).with("/etc/machine-id").and_return(false)
      allow(File).to receive(:readable?).with("/var/lib/dbus/machine-id").and_return(true)
      allow(File).to receive(:read).with("/var/lib/dbus/machine-id").and_return("dbus-1\n")
      allow(File).to receive(:readlink).with(described_class::PID_NAMESPACE).and_return("pid:[4026531836]")

      expect(platform.machine).to eq(hashed("dbus-1/pid:[4026531836]"))
    end

    # Two containers on one kernel share the boot id: unscoped, each would
    # ask its own process table about the other's pid.
    it "cannot tell either when the pid namespace cannot be read" do
      allow(File).to receive(:read).with(described_class::BOOT_ID).and_return("boot-1\n")
      allow(File).to receive(:readable?).with("/etc/machine-id").and_return(true)
      allow(File).to receive(:read).with("/etc/machine-id").and_return("machine-1\n")
      allow(File).to receive(:readlink).and_raise(Errno::EACCES)

      expect([platform.boot_session, platform.machine]).to eq([nil, nil])
    end

    it "cannot tell when nothing is there to read" do
      allow(File).to receive(:read).with(described_class::BOOT_ID).and_raise(Errno::ENOENT)
      allow(File).to receive(:readable?).with(anything).and_return(false)

      expect([platform.boot_session, platform.machine, platform.boot_id]).to eq([nil, nil, nil])
    end
  end

  # machine-id(5): the id must not be exposed; a lock in a shared Redis would.
  it "never records a raw machine id" do
    platform = described_class::Darwin.new
    allow(platform).to receive(:run).and_return(%(  "IOPlatformUUID" = "HW-1"\n))

    expect([platform.machine.include?("HW-1"), platform.machine.size]).to eq([false, 32])
  end

  describe described_class::Unknown do
    subject(:platform) { described_class.new }

    it "cannot tell anything about a process or this node" do
      aggregate_failures do
        %i[command parent_of started_at lineage].each do |question|
          expect { platform.public_send(question, Process.pid) }.to raise_error(Agent::Lock::Platform::Unanswerable)
        end
        expect([platform.machine, platform.boot_session, platform.boot_id, platform.shell?("bash")])
          .to eq([nil, nil, nil, true])
        expect(platform.contended_rename?).to be(false)
      end
    end

    it "leaves the process questions unanswered, not gone" do
      Agent::Lock::Platform.current = platform

      aggregate_failures do
        expect(Agent::Lock::ProcessInfo.command(Process.pid)).to be_nil
        expect(Agent::Lock::ProcessInfo.alive?(Process.pid, started_at: "x")).to be_nil
        expect(Agent::Lock::ProcessInfo.lineage(Process.pid).to_a).to be_empty
      end
    end
  end
end
