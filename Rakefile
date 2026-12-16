# frozen_string_literal: true

require "bundler/gem_tasks"
require "rspec/core/rake_task"
require "timeout"
require "yard"

def shell(*args)
  puts "running: #{args.join(" ")}"
  system(args.join(" "))
end

desc "Clean all temporary files"
task :clean do
  shell("rm -rf pkg/ tmp/ coverage/ doc/ .yardoc/")
end

# `clean` is a prerequisite here only: `gem install pkg/*` would otherwise pick
# up the .gem of every earlier build. Nothing else needs pkg/ emptied.
desc "Build the gem locally into pkg/"
task gem: %i[clean build] do
  shell("gem install pkg/*")
end

desc "Make the gem's own files, and their directories, readable by other users"
task :permissions do
  # Scoped to the files the gem packs, not the whole checkout: an untracked
  # .env or .claude/settings.local.json must keep the mode it has. There is
  # no `clean` prerequisite, so doc/ and coverage/ survive a publish. Each
  # directory from the file up to the repo root gets o+rx,g+rx, so a reader
  # can reach every packed file.
  root = __dir__
  packed = Gem::Specification.load(File.join(root, "agent-lock.gemspec")).files
  directories = packed.flat_map do |file|
    parts = File.dirname(file).split("/")
    parts.each_index.map { |index| parts[0..index].join("/") }
  end.uniq

  add_read_bits = lambda do |relative_path, bits|
    absolute_path = File.join(root, relative_path)
    File.chmod((File.stat(absolute_path).mode & 0o7777) | bits, absolute_path)
  end

  packed.each { |file| add_read_bits.call(file, 0o044) }
  directories.each { |directory| add_read_bits.call(directory, 0o055) }
end

desc "Build the gem and set the permissions"
task build: :permissions

# Files, title and markup come from .yardopts, so `yard doc`, `yard server`
# and this task all build the same site. The output, doc/, is git-ignored.
YARD::Rake::YardocTask.new(:yard)

desc "Generate the YARD documentation into doc/ and open doc/index.html"
task doc: :yard do
  index = File.expand_path("doc/index.html", __dir__)
  opener = RUBY_PLATFORM.include?("darwin") ? "open" : "xdg-open"

  # An open that fails, on a headless box or in CI, is not a failed build:
  # the docs are on disk either way.
  system(opener, index) || warn("Documentation written to #{index}")
end

RSpec::Core::RakeTask.new(:spec)

task default: :spec
