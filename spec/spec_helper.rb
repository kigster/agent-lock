# frozen_string_literal: true

require "fileutils"
require "simplecov"
require "coverage/badge"

# The README reads the badge from docs/badges. Anchoring on __dir__ rather
# than on the working directory keeps it landing there wherever rspec runs.
#
# The badge is committed, so it is rewritten only under COVERAGE=true
# (`just test-coverage`): writing it on every run left the checkout dirty
# after any `rspec`, a one-file run's partial figure included.
REPO_ROOT = File.expand_path("../", __dir__)
BADGE_DIR = File.join(REPO_ROOT, "docs", "badges")

SimpleCov.start do
  # `cover` (replacing the deprecated `track_files`) is what makes the number
  # mean anything: without it SimpleCov only counts files some example happened
  # to load, so a library nobody requires reports 100% of nothing. With it, an
  # untested file counts as 0% AND the report is restricted to this pattern —
  # which is also why `spec/` and `bin/` need no separate exclusion below.
  cover "lib/**/*.rb"

  enable_coverage :branch

  # The fiddle calls into Win32 run only on Windows, and are counted only
  # there, by the `windows` CI job.
  skip "lib/agent/lock/platform/windows/api.rb" unless Gem.win_platform?

  self.formatters = [
    SimpleCov::Formatter::HTMLFormatter,
    Coverage::Badge::Formatter
  ]
end

SimpleCov.at_exit do
  SimpleCov.result.format!
  # rubocop: disable-next RSpec/Output
  puts "Coverage: #{SimpleCov.result.covered_percent.round(2)}%"
  next unless ENV["COVERAGE"] == "true"

  # rubocop: disable-next RSpec/Output
  puts "Saving the badge into #{BADGE_DIR}/coverage_badge.svg"
  FileUtils.mkdir_p(BADGE_DIR)
  FileUtils.mv("coverage/badge.svg", File.join(BADGE_DIR, "coverage_badge.svg"))
end

require "tmpdir"
require "agent/lock"

# A git hook exports GIT_DIR and GIT_INDEX_FILE, and lefthook runs this suite
# from one. Every `git init` and `git remote` a spec ran in a throwaway
# directory then acted on the real repository instead: `core.bare` flipped to
# true, `remote.origin.url` became a spelling from a spec table, and every
# remote-tracking ref went with `git remote remove`. Git itself names the
# variables, so a new one cannot slip past a list kept here.
IO.popen(%w[git rev-parse --local-env-vars], err: File::NULL, &:readlines)
  .map(&:strip).reject(&:empty?)
  .each { |name| ENV.delete(name) }
require "open3"
require "rbconfig"
require "rspec/its"

Dir[File.join(__dir__, "support", "**", "*.rb")].each { |file| require file }

# Never use an ambient Redis for testing. An exported REDIS_URL is usually
# another project's, set by its .envrc, and it used to be kept whenever no
# local Redis answered; when one did, the suite pointed itself at database 0,
# where the developer's real locks live, and a 20-process race wrote its
# records and mutexes there. Pinned for the whole process rather than per
# example, because Aruba copies the environment before any example hook
# runs. AGENT_LOCK_REDIS_URL goes for the same reason: it names the one Redis
# to use with no fallback, so a dispatcher's own would send every example on
# the redis backend there.
ENV["REDIS_URL"] = RedisHelpers::TEST_REDIS_URL
ENV.delete("AGENT_LOCK_REDIS_URL")

RSpec.configure do |config|
  config.example_status_persistence_file_path = ".rspec_status"
  config.disable_monkey_patching!
  config.expect_with(:rspec) { |c| c.syntax = :expect }
  config.include_context "a checkout", type: :checkout

  # `:posix` marks an example that needs what Windows does not have:
  # `fork`, `ps`, or POSIX signals. The file store's own exclusion is proved
  # on Windows too, with Process.spawn (file_system_store_spec.rb).
  config.filter_run_excluding(posix: true) if Gem.win_platform?

  # `:windows` marks an example that asks the real Win32 layer, or checks
  # how NTFS treats an open file. It runs only in the Windows CI job.
  config.filter_run_excluding(windows: true) unless Gem.win_platform?

  # The default backend picks Redis when one answers locally, so a developer
  # running this suite with Redis up would otherwise have every example that
  # does not care about backend choice write real locks into their own
  # database, under whatever tree digest a throwaway checkout happens to
  # hash to, with nothing here to ever clean them up. Pinning a backend here
  # keeps the suite deterministic regardless of the machine it runs on;
  # examples about backend selection itself override this with their own
  # AGENT_LOCK_BACKEND, and examples about one backend's own on-disk shape
  # pin themselves to it regardless of this setting.
  #
  # AGENT_LOCK_TEST_BACKEND runs the whole suite against the other backend
  # instead: `AGENT_LOCK_TEST_BACKEND=redis bundle exec rspec`, which is how
  # CI proves the business logic in Manager and the CLI, not just each
  # store's own contract spec, holds up against Redis too. Which Redis that
  # is was settled above, for both backends: REDIS_URL is already
  # RedisHelpers::TEST_REDIS_URL, since this suite gets to decide what it
  # flushes and nothing in the shell does.
  config.around do |example|
    with_env("AGENT_LOCK_BACKEND" => ENV.fetch("AGENT_LOCK_TEST_BACKEND", "file")) { example.run }
  end

  config.before do
    next unless ENV["AGENT_LOCK_BACKEND"] == "redis"

    skip "AGENT_LOCK_TEST_BACKEND=redis, but no Redis answers on #{RedisHelpers::TEST_REDIS_URL}" \
      unless redis_reachable?(RedisHelpers::TEST_REDIS_URL)
  end
end
