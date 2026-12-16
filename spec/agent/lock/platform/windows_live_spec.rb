# frozen_string_literal: true

require "json"
require "rbconfig"

# The real Win32 layer, through fiddle. windows_spec.rb checks the same
# class against a fake one on any platform; these run only on Windows.
#
# The process questions are asked by a child Ruby about itself, so that the
# parent it reports is this process, which is certainly alive and older than
# it. This process's own parent is whatever launched rspec, and nothing here
# controls whether that is still running.
RSpec.describe Agent::Lock::Platform::Windows, :windows do
  subject(:platform) { described_class.new }

  # @return [String] Ruby that prints what the real layer says about the process running it
  def probe = <<~RUBY
    require "json"
    require "agent/lock"
    windows = Agent::Lock::Platform::Windows.new
    me = Agent::Lock::Platform::Windows::Api.new.processes.find { it.pid == Process.pid }
    puts JSON.generate(
      pid: Process.pid, command: windows.command(Process.pid), parent: windows.parent_of(Process.pid),
      lineage: windows.lineage(Process.pid).first(2).map(&:to_h), threads: me&.threads,
      started_at: windows.started_at(Process.pid)
    )
  RUBY

  let(:child) do
    lib = File.expand_path("../../../../lib", __dir__)
    JSON.parse(IO.popen([RbConfig.ruby, "-I", lib, "-e", probe], &:read), symbolize_names: true)
  end

  it "names a process after the executable running it" do
    expect(child[:command]).to match(/\Arubyw?\.exe\z/i)
  end

  it "finds the parent that started a process" do
    expect(child[:parent]).to eq(Process.pid)
  end

  it "walks up from a process to its parent, from one snapshot" do
    expect(child[:lineage].map { it.slice(:pid, :parent) })
      .to eq([{ pid: child[:pid], parent: Process.pid }, { pid: Process.pid, parent: platform.parent_of(Process.pid) }])
  end

  it "counts the threads of a running process" do
    expect(child[:threads]).to be_positive
  end

  it "gives a start time in ISO 8601 and UTC, not before this process started" do
    expect(Time.iso8601(child[:started_at])).to be >= Time.iso8601(platform.started_at(Process.pid))
  end

  it "says nothing about a process that has exited and been waited for" do
    pid = Process.spawn(RbConfig.ruby, "-e", "exit")
    Process.wait(pid)

    expect([platform.command(pid), platform.started_at(pid), platform.lineage(pid).to_a]).to eq([nil, nil, []])
  end

  it "names the boot session by the hashed MachineGuid and a boot time" do
    expect(platform.boot_session).to match(%r{\A\h{32}/\d+\z})
  end

  # Locality needs a device and an inode; an inode of 0 reads as "cannot tell".
  it "gives a checkout root an inode, so a lock can record where it was taken" do
    root = File.expand_path("../../../..", __dir__)

    aggregate_failures do
      expect(File.stat(root).ino).to be_positive
      expect(Agent::Lock::Locality.of(root, platform)).to match(%r{\A\h{32}/\d+:\d+:\d+\z})
    end
  end
end
