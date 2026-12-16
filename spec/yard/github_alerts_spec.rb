# frozen_string_literal: true

require_relative "../../yard/github_alerts"

RSpec.describe GithubAlerts do
  # The box GitHub's markup calls for, around +body+ HTML.
  def alert_box(kind, body)
    [
      %(<div class="markdown-alert markdown-alert-#{kind}">),
      %(<p class="markdown-alert-title">#{kind.capitalize}</p>),
      "#{body}</div>"
    ].join("\n")
  end

  describe ".convert" do
    %w[NOTE TIP IMPORTANT WARNING CAUTION].each do |marker|
      it "renders [!#{marker}] as an alert titled #{marker.capitalize}" do
        html = "<blockquote>\n<p>[!#{marker}]</p>\n\n<p>Mind the gap.</p>\n</blockquote>\n"

        expect(described_class.convert(html)).to eq("#{alert_box(marker.downcase, "<p>Mind the gap.</p>\n")}\n")
      end
    end

    it "keeps the body when it shares the marker's paragraph" do
      html = "<blockquote>\n<p>[!NOTE]\nOnly Redis is distributed.</p>\n</blockquote>"

      expect(described_class.convert(html)).to eq(alert_box("note", "<p>Only Redis is distributed.</p>\n"))
    end

    it "keeps a body that opens with inline markup" do
      html = "<blockquote>\n<p>[!TIP]\n<a href=\"x\">link</a> first</p>\n</blockquote>"

      expect(described_class.convert(html)).to include(%(<p><a href="x">link</a> first</p>))
    end

    it "keeps nested markup, including a blockquote inside an alert" do
      body = "<ul>\n<li><code>--ttl</code></li>\n</ul>\n<blockquote>\n<p>quoted</p>\n</blockquote>\n<p>after</p>\n"
      html = "<blockquote>\n<p>[!WARNING]</p>\n#{body}</blockquote>\n<p>outside</p>"

      expect(described_class.convert(html)).to eq("#{alert_box("warning", body)}\n<p>outside</p>")
    end

    it "converts several alerts in one document" do
      alert = "<blockquote>\n<p>[!NOTE]</p>\n<p>x</p>\n</blockquote>\n"

      expect(described_class.convert(alert * 3).scan("markdown-alert-note").size).to eq(3)
    end

    it "splits an alert off a blockquote Redcarpet joined it to" do
      html = "<blockquote>\n<p>badges</p>\n\n<p>[!WARNING]</p>\n\n<p>Careful.</p>\n</blockquote>"

      expect(described_class.convert(html)).to eq(
        "<blockquote>\n<p>badges</p>\n\n</blockquote>\n#{alert_box("warning", "<p>Careful.</p>\n")}"
      )
    end

    it "ignores a marker inside a blockquote nested in an ordinary one" do
      html = "<blockquote>\n<p>a</p>\n<blockquote>\n<p>[!NOTE]</p>\n</blockquote>\n</blockquote>"

      expect(described_class.convert(html)).to eq(html)
    end

    it "leaves an ordinary blockquote alone" do
      html = "<blockquote>\n<p>Just a quote.</p>\n</blockquote>"

      expect(described_class.convert(html)).to eq(html)
    end

    it "leaves an unknown marker alone" do
      html = "<blockquote>\n<p>[!BOGUS]</p>\n</blockquote>"

      expect(described_class.convert(html)).to eq(html)
    end

    it "leaves an alert that is never closed alone" do
      html = "<blockquote>\n<p>[!NOTE]</p>\n<p>x</p>"

      expect(described_class.convert(html)).to eq(html)
    end
  end
end
