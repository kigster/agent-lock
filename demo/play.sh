#!/usr/bin/env bash
# vim: ft=bash
#
# The alock demo: two agents and a sub-agent sharing one checkout. Every
# command shown is run for real, by the `alock` in this checkout, inside a
# throwaway repository. `just demo` records it through demo/alock.tape;
# `bash demo/play.sh` plays it in your own terminal.

set -uo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=demo/lib.sh
source "$root/demo/lib.sh"

# The `alock` this checkout builds, under the name a user types.
alock() { BUNDLE_GEMFILE="$root/Gemfile" bundle exec ruby -I"$root/lib" "$root/exe/alock" "$@"; }

# A throwaway repository with a short path, since `alock list` prints it.
# The file store keeps the demo out of any Redis on the recording machine.
demo.setup() {
  export AGENT_LOCK_BACKEND=file
  unset AGENT_ID AGENT_PARENT_ID CLAUDE_SESSION_ID REDIS_URL AGENT_LOCK_REDIS_URL
  local repo=${DEMO_REPO:-/tmp/acme-billing}
  rm -rf "$repo"
  mkdir -p "$repo/lib/billing" "$repo/docs"
  cd "$repo" || exit 1
  git init -q
  git remote add origin git@github.com:acme/billing.git
  touch lib/billing/tax.rb lib/billing/invoice.rb docs/guide.md
  git add -A
  git -c user.name=Demo -c user.email=demo@example.com commit -qm "Start"
}

demo.setup
demo.start

demo.caption "alock: agents sharing a checkout claim what they write, before they write it"
demo.pause 2.5
demo.run "alock version"
demo.pause 1.5

demo.gap
demo.caption "Agent A claims the billing code. A directory means everything under it"
demo.pause 2
demo.run 'AGENT_ID=agent-a alock acquire lib/billing "refactoring the tax engine"'
demo.pause 2

demo.gap
demo.caption "Agent B wants one file inside that claim. It is refused, and told who holds it and why"
demo.pause 2.5
demo.run 'AGENT_ID=agent-b alock acquire lib/billing/tax.rb "fix rounding"'
demo.pause 1
demo.run 'echo "exit $?"'
demo.caption "Exit 1 means stop: agent B does not write there"
demo.pause 3

demo.gap
demo.caption "B picks up other work instead. Scopes that do not overlap never conflict"
demo.pause 2
demo.run 'AGENT_ID=agent-b alock acquire docs "update the guide"'
demo.pause 2

demo.gap
demo.caption "A sub-agent names its parent, and may work inside the parent's claim"
demo.pause 2.5
demo.run 'AGENT_ID=agent-a-specs AGENT_PARENT_ID=agent-a alock acquire lib/billing/tax.rb "write specs"'
demo.pause 2

demo.gap
demo.caption "Progress notes are written into the lock, so a crash or a reboot loses nothing"
demo.pause 2.5
demo.run 'AGENT_ID=agent-a alock note lib/billing "extracted the Rate class"'
demo.pause 1.5

clear
demo.caption "Anybody can ask who holds a path before touching it"
demo.pause 2
demo.run "alock check lib/billing/invoice.rb"
demo.pause 2

demo.gap
demo.caption "list shows every lock in this repository: holder, scope, status, and how long held"
demo.pause 2
demo.run "alock list"
demo.pause 4

clear
demo.caption "A is done. release-all gives back its own locks and its sub-agents'"
demo.pause 2.5
demo.run "AGENT_ID=agent-a alock release-all"
demo.pause 1.5
demo.run "AGENT_ID=agent-b alock release docs"
demo.pause 1
demo.run "alock list"
demo.pause 2

demo.caption "Redis works the same way, across machines.  gem install agent-lock  ·  github.com/kigster/agent-lock"
demo.pause 5
