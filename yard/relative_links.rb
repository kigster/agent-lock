# frozen_string_literal: true

# Points repo-relative links at the pages YARD built for those files.
#
# README.md links to its sibling files the way GitHub wants,
# +[CHANGELOG](CHANGELOG.md)+. On the YARD site that file is
# +file.CHANGELOG.html+, so the link as written 404s. This module rewrites it
# afterwards, so README.md stays as GitHub wants it.
#
# It has no dependency on YARD: +yard/alerts.rb+ supplies the targets.
module RelativeLinks
  # Rewrites every +href+ that names a known file, keeping a +#fragment+.
  #
  # @param html [String] rendered HTML
  # @param targets [Hash{String => String}] repo-relative path => page URL
  # @return [String] the HTML with those links pointing at the pages
  def self.convert(html, targets)
    return html if targets.empty?

    html.gsub(%r{href="(?:\./)?([^"#]+)(#[^"]*)?"}) do |link|
      page = targets[Regexp.last_match(1)]
      page ? %(href="#{page}#{Regexp.last_match(2)}") : link
    end
  end
end
