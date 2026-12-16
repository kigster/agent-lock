# frozen_string_literal: true

require_relative "../../yard/relative_links"

RSpec.describe RelativeLinks do
  let(:targets) { { "CHANGELOG.md" => "file.CHANGELOG.html", "LICENSE.txt" => "file.LICENSE.html" } }

  describe ".convert" do
    it "points a known file at its page" do
      html = %(<a href="CHANGELOG.md">CHANGELOG</a>)

      expect(described_class.convert(html, targets)).to eq(%(<a href="file.CHANGELOG.html">CHANGELOG</a>))
    end

    it "keeps the fragment and accepts a leading ./" do
      html = %(<a href="./LICENSE.txt#terms">x</a>)

      expect(described_class.convert(html, targets)).to eq(%(<a href="file.LICENSE.html#terms">x</a>))
    end

    it "leaves other links alone" do
      html = %(<a href="https://example.com/CHANGELOG.md">a</a><a href="#top">b</a><a href="Other.md">c</a>)

      expect(described_class.convert(html, targets)).to eq(html)
    end

    it "leaves malformed hrefs untouched instead of raising" do
      html = %(<a href="http://[bad">a</a><a href="%zz CHANGELOG.md">b</a><a href="">c</a><a href>d</a>)

      expect(described_class.convert(html, targets)).to eq(html)
    end

    it "does nothing without targets" do
      expect(described_class.convert(%(<a href="CHANGELOG.md">x</a>), {})).to eq(%(<a href="CHANGELOG.md">x</a>))
    end
  end
end
