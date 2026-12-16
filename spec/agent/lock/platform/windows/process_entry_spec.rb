# frozen_string_literal: true

RSpec.describe Agent::Lock::Platform::Windows::ProcessEntry do
  # A PROCESSENTRY32W as the call fills it.
  # @param name [String] UTF-8, or raw UTF-16LE bytes in a binary string
  def filled(pointer, pid:, parent:, name:, threads: 3)
    at = described_class.layout(pointer)
    bytes = "\0".b * at[:size]
    [[:pid, pid], [:threads, threads], [:parent, parent]].each { |key, value| bytes[at[key], 4] = [value].pack("L<") }
    wide = name.encoding == Encoding::BINARY ? name : name.encode("UTF-16LE").b
    bytes[at[:name], wide.bytesize] = wide
    bytes
  end

  it "lays the entry out as 64-bit Windows does" do
    expect(described_class.layout(8)).to eq(pid: 8, threads: 28, parent: 32, name: 44, size: 568)
  end

  it "lays the entry out as 32-bit Windows does" do
    expect(described_class.layout(4)).to eq(pid: 8, threads: 20, parent: 24, name: 36, size: 556)
  end

  it "decodes the pid, the thread count, the parent and a name that is not ASCII" do
    [8, 4].each do |pointer|
      decoded = described_class.decode(filled(pointer, pid: 900, parent: 4, name: "agént.exe"), pointer)

      expect(decoded).to eq(described_class.new(pid: 900, parent: 4, name: "agént.exe", threads: 3))
    end
  end

  it "decodes a name outside the BMP as one character" do
    decoded = described_class.decode(filled(8, pid: 900, parent: 4, name: "🦀.exe"), 8)

    expect([decoded.name, decoded.name.valid_encoding?]).to eq(["🦀.exe", true])
  end

  # A lone high surrogate, which NTFS allows in a name.
  it "replaces a lone surrogate rather than making a string downcase raises on" do
    decoded = described_class.decode(filled(8, pid: 900, parent: 4, name: "\x3D\xD8a\x00".b), 8)

    expect([decoded.name, decoded.name.downcase]).to eq(["\uFFFDa", "\uFFFDa"])
  end

  it "tells a process that has exited, and is only held open, by its thread count" do
    entries = [3, 0].map { described_class.decode(filled(8, pid: 900, parent: 4, name: "x.exe", threads: it), 8) }

    expect(entries.map(&:running?)).to eq([true, false])
  end

  it "turns a FILETIME into a time" do
    expect(described_class.time(116_444_736_000_000_000 + 10_000_000)).to eq(Time.utc(1970, 1, 1, 0, 0, 1))
  end
end
