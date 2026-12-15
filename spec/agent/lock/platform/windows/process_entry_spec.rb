# frozen_string_literal: true

RSpec.describe Agent::Lock::Platform::Windows::ProcessEntry do
  # A PROCESSENTRY32W as the call fills it.
  def filled(pointer, pid:, parent:, name:)
    at = described_class.layout(pointer)
    bytes = "\0".b * at[:size]
    bytes[8, 4] = [pid].pack("L<")
    bytes[at[:parent], 4] = [parent].pack("L<")
    wide = name.encode("UTF-16LE").b
    bytes[at[:name], wide.bytesize] = wide
    bytes
  end

  it "lays the entry out as 64-bit Windows does" do
    expect(described_class.layout(8)).to eq(pid: 8, parent: 32, name: 44, size: 568)
  end

  it "lays the entry out as 32-bit Windows does" do
    expect(described_class.layout(4)).to eq(pid: 8, parent: 24, name: 36, size: 556)
  end

  it "decodes the pid, the parent and a name that is not ASCII" do
    [8, 4].each do |pointer|
      decoded = described_class.decode(filled(pointer, pid: 900, parent: 4, name: "agént.exe"), pointer)

      expect(decoded).to eq(described_class.new(pid: 900, parent: 4, name: "agént.exe"))
    end
  end

  it "turns a FILETIME into a time" do
    expect(described_class.time(116_444_736_000_000_000 + 10_000_000)).to eq(Time.utc(1970, 1, 1, 0, 0, 1))
  end
end
