# frozen_string_literal: true

require "yard"

# Points repo-relative links at the pages YARD built for those files.
#
# README.md links to its sibling files the way GitHub wants,
# +[CHANGELOG](CHANGELOG.md)+. On the YARD site that file is
# +file.CHANGELOG.html+, so the link as written 404s. This module rewrites it
# afterwards, so README.md stays as GitHub wants it.
#
# Loaded by +-e ./yard/relative_links.rb+ in .yardopts (the +./+ matters: YARD
# searches +$LOAD_PATH+ first). The rewrite is a string substitution, never a
# URI parse, so a malformed href cannot raise and fail the docs build; it is
# simply not a known file and stays as written. yard-gfm does not do this
# yet; delete this file when it does.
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

  # Post-processes the HTML YARD produces from markdown.
  module MarkdownHook
    # @param text [String] markdown
    # @return [String] HTML with links to extra files pointing at their pages
    def html_markup_markdown(text)
      RelativeLinks.convert(super, file_page_targets)
    end

    private

    # @return [Hash{String => String}] each extra file's path => its page
    def file_page_targets
      files = respond_to?(:options) && options.respond_to?(:files) ? options.files : []
      files.to_h { |file| [file.filename, url_for_file(file)] }
    end
  end
end

# Unguarded: after `require "yard"` HtmlHelper is an autoload, so a
# `defined?` guard could never skip, and if it ever did the build would
# quietly stop rewriting links. Without one, a missing HtmlHelper is a loud
# NameError.
YARD::Templates::Helpers::HtmlHelper.prepend(RelativeLinks::MarkdownHook)
