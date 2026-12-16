# frozen_string_literal: true

# Windows is checked here against a fake Win32 layer, so it runs on any
# platform. The fiddle calls themselves run in the `windows` CI job.
RSpec.describe Agent::Lock::Platform::Windows do
  subject(:platform) { described_class.new(api: api) }

  let(:entry) { Agent::Lock::Platform::Windows::ProcessEntry }
  # 2026-12-15T08:00:00Z, as a FILETIME.
  let(:started) { ((Time.utc(2026, 12, 15, 8) - Time.utc(1601)) * 10_000_000).to_i }
  let(:table) do
    [entry.new(pid: 4, parent: 0, name: "System"),
     entry.new(pid: 900, parent: 4, name: "claude.exe"),
     entry.new(pid: 910, parent: 900, name: "pwsh.exe")]
  end
  let(:api) do
    instance_double(Agent::Lock::Platform::Windows::Api,
                    processes: table, created: started, boot_time: 1234, machine_guid: "5c1f-guid")
  end

  describe "the process questions" do
    it "reads the name and the parent from the snapshot" do
      aggregate_failures do
        expect(platform.command(910)).to eq("pwsh.exe")
        expect(platform.parent_of(910)).to eq(900)
      end
    end

    it "gives the start time in UTC, to the second" do
      expect(platform.started_at(900)).to eq("2026-12-15T08:00:00Z")
    end

    it "answers nil for a process that is not in the snapshot" do
      aggregate_failures do
        expect(platform.command(4242)).to be_nil
        expect(platform.parent_of(4242)).to be_nil
        expect(platform.started_at(4242)).to be_nil
        expect(platform.command(nil)).to be_nil
      end
    end

    it "answers nil for a process that exited after the snapshot" do
      allow(api).to receive(:created).and_return(nil)

      expect(platform.started_at(900)).to be_nil
    end

    it "cannot tell when the snapshot cannot be taken" do
      allow(api).to receive(:processes).and_raise(Agent::Lock::Platform::Unanswerable, "no snapshot")

      Agent::Lock::Platform.current = platform

      aggregate_failures do
        expect { platform.command(900) }.to raise_error(Agent::Lock::Platform::Unanswerable)
        expect(Agent::Lock::ProcessInfo.alive?(900, started_at: "2026-12-15T08:00:00Z")).to be_nil
      end
    ensure
      Agent::Lock::Platform.current = nil
    end

    # Exited, but still held open by a handle: listed, with no threads.
    it "takes a process with no threads left for gone" do
      table << entry.new(pid: 920, parent: 900, name: "zombie.exe", threads: 0)

      aggregate_failures do
        expect(platform.command(920)).to be_nil
        expect(platform.started_at(920)).to be_nil
      end
    end

    it "cannot tell when a listed process refuses to be opened" do
      allow(api).to receive(:created).and_raise(Agent::Lock::Platform::Unanswerable, "access denied")
      Agent::Lock::Platform.current = platform

      expect(Agent::Lock::ProcessInfo.alive?(900, started_at: "2026-12-15T08:00:00Z")).to be_nil
    ensure
      Agent::Lock::Platform.current = nil
    end
  end

  # Windows never reparents, so the listed parent may have exited and its
  # pid gone to a stranger, started after the child.
  describe "the parent" do
    let(:born) { { 4 => started - 100, 900 => started, 910 => started + 100 } }

    before { allow(api).to receive(:created) { |pid| born[pid] } }

    it "is the listed one when it started before the child" do
      expect(platform.parent_of(910)).to eq(900)
    end

    it "is nobody when the listed pid started after the child" do
      born[900] = started + 200

      expect(platform.parent_of(910)).to be_nil
    end

    it "is nobody when the listed pid is gone" do
      born.delete(900)

      expect(platform.parent_of(910)).to be_nil
    end

    it "is the listed one when the start times cannot be read" do
      allow(api).to receive(:created).and_raise(Agent::Lock::Platform::Unanswerable, "access denied")

      expect(platform.parent_of(910)).to eq(900)
    end
  end

  describe "#lineage" do
    let(:born) { { 4 => started - 100, 900 => started, 910 => started + 100 } }

    before { allow(api).to receive(:created) { |pid| born[pid] } }

    it "walks up from a process, every hop from one snapshot" do
      aggregate_failures do
        expect(platform.lineage(910).map(&:to_h)).to eq([{ pid: 910, parent: 900, name: "pwsh.exe" },
                                                         { pid: 900, parent: 4, name: "claude.exe" },
                                                         { pid: 4, parent: nil, name: "System" }])
        expect(api).to have_received(:processes).once
      end
    end

    it "stops at a parent that is not the one that started the process" do
      born[900] = started + 200

      expect(platform.lineage(910).map(&:pid)).to eq([910])
    end

    it "is empty for a process that is gone" do
      expect(platform.lineage(4242).to_a).to be_empty
    end
  end

  describe "#shell?" do
    it "knows the Windows shells, in any case" do
      expect(%w[cmd.exe PowerShell.exe pwsh.exe].map { platform.shell?(it) }).to all(be(true))
    end

    it "knows the POSIX shells as Git Bash names them" do
      expect(%w[bash.exe sh.exe -zsh].map { platform.shell?(it) }).to all(be(true))
    end

    it "is false for an agent" do
      expect(platform.shell?("claude.exe")).to be(false)
    end

    it "is false, rather than raising, for a name with a replaced lone surrogate" do
      expect(platform.shell?("\uFFFD.exe")).to be(false)
    end
  end

  describe "the node" do
    it "names the machine by its MachineGuid, hashed, and reads it once" do
      2.times { platform.machine }

      aggregate_failures do
        expect(platform.machine).to eq(Agent::Lock::Platform::Posix.fingerprint("5c1f-guid"))
        expect(api).to have_received(:machine_guid).once
      end
    end

    it "names the boot session by the machine and its boot time" do
      expect(platform.boot_session).to eq("#{Agent::Lock::Platform::Posix.fingerprint("5c1f-guid")}/1234")
    end

    it "has no boot session when the boot time cannot be read" do
      allow(api).to receive(:boot_time).and_return(nil)

      expect(platform.boot_session).to be_nil
    end

    # No pid namespaces: the boot session is the kernel, which is what
    # Locality compares a lock's directory under.
    it "names the kernel by its boot session, and cannot tell when that cannot be read" do
      unreadable = described_class.new(api: api).tap { allow(api).to receive(:boot_time).and_return(nil) }

      expect([platform.boot_id, unreadable.boot_id]).to eq([platform.boot_session, nil])
    end

    it "has no boot session when the layer cannot answer at all" do
      allow(api).to receive(:boot_time).and_raise(Agent::Lock::Platform::Unanswerable, "no fiddle")

      expect(platform.boot_session).to be_nil
    end
  end

  it "waits out a refused rename, which is somebody reading the file" do
    expect(platform.contended_rename?).to be(true)
  end

  describe "#portable" do
    it "reads backslashes as separators" do
      expect(platform.portable('lib\billing\**')).to eq("lib/billing/**")
    end
  end
end
