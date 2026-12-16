# frozen_string_literal: true

source "https://rubygems.org"

# Specify your gem's dependencies in agent-lock.gemspec
gemspec

group :development, :test do
  gem "irb"
  gem "rake", "~> 13.0"
  gem "rspec", "~> 3.0"
  gem "rspec-its"
  gem "rubocop", "~> 1.21"
  gem "rubocop-rake"
  gem "rubocop-rspec"
  gem "simplecov"
  gem "yard"
  # GitHub-flavoured Markdown (fenced code, tables) for the README in `rake doc`.
  gem "redcarpet"
  # GitHub alerts and README images on the YARD site (--plugin gfm).
  gem "yard-gfm", "~> 0.1"
  # Repo-relative links such as [CHANGELOG](CHANGELOG.md) (--plugin relative_markdown_links).
  gem "yard-relative_markdown_links", "~> 0.6"

  # End-to-end specs run the CLI in this process rather than forking one, which
  # is what the Launcher's injected streams are for.
  gem "aruba", "~> 2.3"
  gem "coverage-badge"

  # Facade.new(async: true) needs it; the gem itself does not depend on it.
  gem "concurrent-ruby", ">= 1.1", "< 2"
end
