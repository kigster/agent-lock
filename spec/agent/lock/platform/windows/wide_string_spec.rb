# frozen_string_literal: true

RSpec.describe Agent::Lock::Platform::Windows::WideString do
  it "encodes a string as UTF-16LE with its terminating NUL" do
    expect(described_class.encode("Gé")).to eq("G\0\xE9\0\0\0".b)
  end

  it "decodes up to the first NUL, whatever follows it" do
    expect(described_class.decode("5c1f-guid\0junk".encode(Encoding::UTF_16LE).b)).to eq("5c1f-guid")
  end

  it "reads back what it wrote, outside the BMP too" do
    key = "SOFTWARE\\Microsoft\\🦀"

    expect(described_class.decode(described_class.encode(key))).to eq(key)
  end
end
