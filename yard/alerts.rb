# frozen_string_literal: true

# YARD extension, loaded by `-e yard/alerts.rb` in .yardopts. README.md is
# written for GitHub, and this makes the YARD site read it the same way:
#
# * its GitHub-style alerts render as boxes (the styling is in yard/templates,
#   which `-p yard/templates` adds to YARD's template path);
# * its links to sibling files, such as CHANGELOG.md, reach their YARD pages.
require "yard"
require_relative "github_alerts"
require_relative "relative_links"

module GithubAlerts
  # Post-processes the HTML YARD produces from markdown.
  module MarkdownHook
    # @param text [String] markdown
    # @return [String] HTML, with alerts converted and file links resolved
    def html_markup_markdown(text)
      html = GithubAlerts.convert(super)
      RelativeLinks.convert(html, file_page_targets)
    end

    private

    # @return [Hash{String => String}] each extra file's path => its page
    def file_page_targets
      files = respond_to?(:options) && options.respond_to?(:files) ? options.files : []
      files.to_h { |file| [file.filename, url_for_file(file)] }
    end
  end
end

YARD::Templates::Helpers::HtmlHelper.prepend(GithubAlerts::MarkdownHook)
