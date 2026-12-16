# frozen_string_literal: true

# Turns GitHub-style alerts into the markup GitHub itself renders.
#
# README.md is written for GitHub, where a blockquote opening with
# +[!WARNING]+ becomes a styled box. Redcarpet knows nothing of that syntax
# and renders a plain blockquote whose first paragraph is the literal text
# +[!WARNING]+. This module rewrites that HTML afterwards, so README.md stays
# as GitHub wants it.
#
# It has no dependency on YARD: +yard/alerts.rb+ is what hooks it into YARD,
# and the specs call {.convert} directly.
module GithubAlerts
  # The five alert types GitHub supports, as written between +[!+ and +]+.
  TYPES = %w[NOTE TIP IMPORTANT WARNING CAUTION].freeze

  # A tag that matters inside a blockquote: another blockquote's opening or
  # closing tag, or a paragraph that starts with an alert marker. The marker
  # may be alone in its paragraph or share it with the body
  # (+> [!NOTE]\n> text+).
  TOKEN = %r{<(/?)blockquote\b[^>]*>|<p>\[!(#{TYPES.join("|")})\][ \t]*(?:<br\s*/?>)?\s*}i
  # Any blockquote tag, to pair each opening with its own closing tag.
  BLOCKQUOTE_TAG = %r{<(/?)blockquote\b[^>]*>}
  # An outermost blockquote's opening tag.
  BLOCKQUOTE_OPEN = /<blockquote\b[^>]*>/

  # Rewrites every alert in +html+; other blockquotes are untouched.
  #
  # Redcarpet joins blockquotes separated only by a blank line, so a marker
  # may open a paragraph partway through one. The text before it stays a
  # blockquote of its own and the alert starts at the marker.
  #
  # @param html [String] HTML as rendered from markdown
  # @return [String] the HTML with alerts as +div.markdown-alert+ elements
  def self.convert(html)
    result = +""
    rest = html
    while (opening = BLOCKQUOTE_OPEN.match(rest))
      closing = closing_tag_start(opening.post_match)
      break unless closing

      inner = opening.post_match[0...closing]
      result << opening.pre_match << rewrite(opening[0], inner)
      rest = opening.post_match[(closing + "</blockquote>".length)..]
    end
    result << rest
  end

  # @param opening [String] the blockquote's opening tag
  # @param inner [String] everything between its opening and closing tags
  # @return [String] the whole blockquote, or the alert it holds
  def self.rewrite(opening, inner)
    marker = first_marker(inner)
    return "#{opening}#{inner}</blockquote>" unless marker

    before = inner[0...marker.begin(0)]
    quote = before.strip.empty? ? "" : "#{opening}#{before}</blockquote>\n"
    quote + alert(marker[2], inner[marker.end(0)..])
  end
  private_class_method :rewrite

  # The first alert marker that belongs to this blockquote itself, not to one
  # nested inside it.
  #
  # @param inner [String] the blockquote's content
  # @return [MatchData, nil] the marker's match, or nil
  def self.first_marker(inner)
    depth = 0
    inner.to_enum(:scan, TOKEN).each do
      match = Regexp.last_match
      if match[2] then return match if depth.zero?
      else depth += match[1].empty? ? 1 : -1
      end
    end
    nil
  end
  private_class_method :first_marker

  # Offset in +html+ of the +</blockquote>+ that closes a blockquote already
  # opened, skipping over any blockquotes nested inside it.
  #
  # @param html [String] everything after the opening tag
  # @return [Integer, nil] the offset, or nil when the tag is never closed
  def self.closing_tag_start(html)
    depth = 1
    html.scan(BLOCKQUOTE_TAG) do
      depth += Regexp.last_match(1).empty? ? 1 : -1
      return Regexp.last_match.begin(0) if depth.zero?
    end
    nil
  end
  private_class_method :closing_tag_start

  # @param type [String] the marker as written, in any case
  # @param body [String] the HTML after the marker's own text
  # @return [String] the alert box
  def self.alert(type, body)
    kind = type.downcase
    # Marker alone in its paragraph: that paragraph is over and the body is
    # the next one. Otherwise the body continues the marker's paragraph.
    body = body.match?(%r{\A</p>}) ? body.sub(%r{\A</p>\s*}, "") : "<p>#{body}"
    %(<div class="markdown-alert markdown-alert-#{kind}">\n) +
      %(<p class="markdown-alert-title">#{kind.capitalize}</p>\n#{body}</div>)
  end
  private_class_method :alert
end
