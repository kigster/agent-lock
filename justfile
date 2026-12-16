# Tell 'just' to run bash, source our setup script, then execute the recipe
set shell := ["bash", "-c"]

version := `grep VERSION lib/agent/lock/version.rb | awk '{print $3}' | tr -d '"' | tr -d '\n'`
repo := 'git@github.com:kigster/agent-lock.git'

rbenv := 'eval "$(rbenv init - bash 2>/dev/null || true)"; bundle exec '

# 1Password secret reference for the RubyGems TOTP, and the full path to `op`
# because a recipe does not inherit an interactive shell's PATH.
# The account is NOT named here: it is a private 1Password address and this
# file is public. `op` reads it from OP_ACCOUNT, exported by the ecosystem
# root's .envrc, which lives outside every repo. Two accounts are
# registered and only one holds the open-source-repos vault, so without
# OP_ACCOUNT the read can resolve against the wrong one, return nothing,
# and publish silently falls back to prompting mid-release.
op := '/opt/homebrew/bin/op'
otp_ref := 'op://open-source-repos/ruby-gems/one-time password?attribute=otp'

gem_name := 'agent-lock'
gem_file := 'pkg/' + gem_name + '-' + version + '.gem'
gem_url := 'https://rubygems.org/gems/' + gem_name

[no-exit-message]
recipes:
    just --choose

# Sync all dependencies
install:
    bin/setup

build: install

# Lint with rubocop
lint:
    {{ rbenv }} rubocop

# Autocorrect with rubocop, then format the markdown
format:
    bundle exec rubocop -a
    bundle exec rubocop --auto-gen-config
    /usr/bin/find . -name '*.md' -exec mdformat --wrap no {} \; -print

# Run all the tests
test *args:
    export ENVIRONMENT=test; {{ rbenv }} rspec {{ args }}

# Run tests with coverage
test-coverage *args:
    export ENVIRONMENT=test; export COVERAGE=true; {{ rbenv }} rspec {{ args }}

ci: lint test-coverage

alias check-all := ci

# Delete .DS_Store files and empty tmp/
clean:
    @find . -name .DS_Store -delete -print || true
    @rm -rf tmp/*

# Run all lefthook pre-commit hooks
lefthook:
    {{ rbenv }} lefthook run pre-commit --all-files

# Record demo/alock.gif and demo/alock.mp4 from demo/play.sh, with VHS
demo:
    {{ rbenv }} vhs demo/alock.tape

# Play the demo in this terminal, without recording it
demo-play:
    {{ rbenv }} bash demo/play.sh

# Print current gem version
version:
    @echo "{{ version }}"

# Clobber
clobber:
    {{ rbenv }} rake clobber

# Generate YARD docs into doc/ and open them
doc:
    #!/usr/bin/env bash
    {{ rbenv }} rake doc

# Build the .gem and verify its modes, without pushing anything
#
# `rake permissions` must run first: a checkout under umask 027 has its files
# at 0640, `gem build` packs those modes as they are, and a system-wide install
# then cannot read `agent/lock` for anyone but the installer. It touches only
# the files the gem packs, so an untracked .env keeps its mode.
#
# The check reads the packed data.tar.gz back, so it fails the recipe whether
# the permissions step was skipped, broken, or bypassed.
package: build
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(rbenv init - bash 2>/dev/null || true)"

    {{ rbenv }} rake permissions

    mkdir -p pkg
    gem build {{ gem_name }}.gemspec --output "{{ gem_file }}"

    {{ just_executable() }} check-modes "{{ gem_file }}"

# Fails unless the packed gem is judged in full: its listing must contain
# lib/agent/lock.rb, so an empty or unreadable listing is a failure, not a pass.
# Only files and directories are judged: a symlink's own mode is never used,
# readers follow it to the target, which is checked as a regular file.
# bsdtar (macOS) and GNU tar print the same `-rw-r--r--` mode column.
check-modes file=gem_file:
    #!/usr/bin/env bash
    set -euo pipefail
    listing=$(tar -xOf "{{ file }}" data.tar.gz | tar -tzvf -)
    if ! grep -q ' lib/agent/lock\.rb$' <<<"${listing}"; then
        echo "check-modes: {{ file }} does not list lib/agent/lock.rb, so its modes cannot be judged" >&2
        exit 1
    fi
    unreadable=$(awk '$1 ~ /^[-d]/ && $1 !~ /^[-d]r..r..r/' <<<"${listing}")
    if [[ -n "${unreadable}" ]]; then
        echo "check-modes: {{ file }} holds entries other users cannot read:" >&2
        echo "${unreadable}" >&2
        exit 1
    fi
    echo "{{ file }}: every entry is world-readable"

# `gem push` rather than `rake release`: release also guards the tree, tags and
# pushes git — which `just release` does deliberately and separately — and it
# gives no way to pass a 2FA code, so it always stopped to prompt.
#
# The code comes from 1Password unless one is passed in:
#
#   just publish            # read the code from 1Password
#   just publish 123456     # use this code
#
# `just publish-all` in agent-lock-tools passes one, because a TOTP is single-use:
# four gems reading the same 30-second window would have the second push
# rejected as a replay.
#
# Build the .gem and push it to RubyGems, non-interactively
publish otp="": package
    #!/usr/bin/env bash
    set -euo pipefail
    eval "$(rbenv init - bash 2>/dev/null || true)"

    # `|| true` is load-bearing: under `set -e` a failed `op read` — not signed
    # in to 1Password, item renamed, op not installed — would abort the recipe
    # before the prompting fallback below could run.
    otp="{{ otp }}"
    [[ -n "${otp}" ]] || otp=$({{ op }} read "{{ otp_ref }}" 2>/dev/null || true)

    if [[ -n "${otp}" ]]; then
        {{ rbenv }} gem push "{{ gem_file }}" --otp "${otp}"
    else
        echo "rubygems: no OTP available — gem push will prompt if 2FA is required."
        {{ rbenv }} gem push "{{ gem_file }}"
    fi

    # Only reachable when the push succeeded: `set -e` aborts the recipe on a
    # non-zero `gem push`, so the page never opens for a release that failed.
    echo "published {{ gem_name }} {{ version }} → {{ gem_url }}"
    open "{{ gem_url }}" 2>/dev/null || xdg-open "{{ gem_url }}" 2>/dev/null || true

# Tag v{{ version }}, force-push that tag, and publish the GitHub release
release:
    git fetch --tags
    git tag -f "v{{ version }}"
    git push -f {{ repo }} "refs/tags/v{{ version }}"
    gh release delete -y "v{{ version }}" --repo {{ repo }} 2>/dev/null || true
    gh release create "v{{ version }}" --generate-notes --repo {{ repo }}
