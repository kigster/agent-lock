---
name: agent-lock
description: Use when several agents or sub-agents write in one checkout or worktree, before creating or editing files there, when launching sub-agents that may also write files, or when `alock` or `agent-lock` answers REFUSED, HELD, STALE, AMBIGUOUS, INTERRUPTED WORK or ERROR. Use before running anything that keeps most of the machine's cores busy, such as a full test suite, a big build or a local model. Use when a software factory is in use that spans more than one server, where the same repo may be checked out in different locations.
license: MIT
metadata:
  version: "5.0.1"
  author: Konstantin Gredeskoul
allowed-tools: "Bash(alock *) Bash(with-all-cores *) Bash(git:*) Bash(gh:*) Read Write"
compatibility: Requires Ruby 4.0 or later, on macOS, Linux or Windows; `--enforce` works on macOS only
---

# Declaring advisory locks on files or folders

## Overview

This skill uses a Ruby gem, `agent-lock`, which can be installed using `gem install agent-lock` command. Once installed, it provides both the rich CLI for managing advisory locks on files and folders; as well as a bit more capable Ruby API that can be invoked directly from any Ruby application without having to `fork()/exec()` to run an external shell command. Certainly for usage within a web request cycle the Ruby API is the strongly recommended way of using this the locks, which avoids starting a new process once or more than once per web request. 

Once the gem is installed, its CLI can be invoked via `alock` or via `agent-lock` (those are identical). 

When used by Agents in a consistent way, it helps to keep agents and sub-agents that share a repo checkout from clobbering over each other's changes. A lock is only advisory: it protects a file **only if every writer first checks for locks before writing, and if not set — acquires the lock before writing, under its own name, in the tree it writes in, and releases it when the changes to the files are written to the disk.**

## Choosing the Backend

This gem can use two completely separate backends to actually store locking information: Redis and Filesystem.

Creating a lock using one backend and checking or releasing using another is meaningless (and in fact is an error). 

The priority of choosing backends:

1. A store named on the call comes first: `-s redis`, `-s filesystem`, or `-u <url>` for one Redis and no other.

2. Then a store named in your environment. `$AGENT_LOCK_REDIS_URL` names both the Redis backend and the one Redis to use, with no fallback, and `$AGENT_LOCK_BACKEND` names the backend alone (`file` or `redis`). Set `AGENT_LOCK_REDIS_URL` globally in your dot-init files to never think about it again.

3. With no store named, a checkout that has been used before stays on the store its first `alock` call recorded.

4. In a checkout nobody has used yet, `alock` looks for a Redis by itself: `$REDIS_URL` when it is set, then `redis://127.0.0.1:6379/0`. A local Redis needs no `export`. To use `$REDIS_URL` or fail, with no fallback to the local one, pass `-u "$REDIS_URL"` on every call.

5. If neither Redis answers, the gem switches to the filesystem-based backend, which, for each repo, stores locks inside the `.git` folder, which does not require modifying `.gitignore`, and is the most natural place to store locks after Redis for a repo.

The store a checkout recorded wins over steps 1 and 2: naming the other one, with a flag or a variable, exits 2 and moves nothing. `AGENT_LOCK_REDIS_URL` in a checkout bound to the file store is that case. Only `alock switch-backend` moves a checkout.

### Which store the locks live in

As discussed above, `alock` uses Redis when one answers and the file store inside `.git` otherwise, and the first call in a checkout records that choice. The caller can choose instead, and should whenever somebody else chose first:

- **You were given a strategy or a Redis URL** (by your orchestrator, a dispatcher, or your instructions): pass it on every `alock` call that reads or writes locks (`acquire`, `release`, `release-all`, `check`, `list`, `mine`, `note`, `renew`, `resume`, `break`), not only `acquire`. The checkout records the backend but not the Redis URL: a bare call after a `-u` one reads another store, where a bare `renew` finds none of your locks and exits 1. `whoami` and `version` take neither flag. `-s redis` or `-s filesystem` names the store; `-u <url>` names the one Redis to use and implies `-s redis`. `show repos` and `show repo` take `-u` alone: they read the Redis that `-u` or `AGENT_LOCK_REDIS_URL` names, else the one this checkout's locks are in. With neither set, they exit 2 in a checkout bound to the file store, where `alock list` prints the locks.

- **`AGENT_LOCK_REDIS_URL` is already set in your environment:** it means the same as `-u` on every call, so pass no flag and do not unset or change it.

- **You launch sub-agents** and you passed either flag yourself: give each sub-agent the same flags with its name. A different Redis URL is a different store, where nobody sees your locks.

- **You were given neither:** pass neither.

```bash
cd ~/src/shop && \
  AGENT_ID=shipping-rates-7f3a alock acquire "src/shipping/**" "rate tables" -u redis://locks.internal:6379
cd ~/src/shop && \
  AGENT_ID=shipping-rates-7f3a alock release "src/shipping/**" -u redis://locks.internal:6379
```

If alock exits with the value 2, it means that the flags disagree with the checkout or the Redis did not answer. Do not drop the flag to get past it: that puts your lock where nobody else is looking. Report it, fix the URL, or run the `alock switch-backend <store>` that the error's `HINT:` line names. That command moves every agent in the checkout, so ask the human first.

## Four ways a claim silently protects nothing

1. **An unnamed sub-agent signs as its parent.** Sub-agents run inside the parent's process, and every Bash call is a fresh shell, so an `export` from an earlier call is gone. Put the name on the same command line, every time: `AGENT_ID=<your-name> alock ...`. The `(holder: ...)` in the reply must be your name.
1. **Two siblings with one name are one holder**, and never block each other. Use the name your orchestrator gave you. Given none, pick the task plus four random characters once, such as `shipping-rates-7f3a`, and type that literal on every call; `$RANDOM` in the prefix changes each time.
1. **A lock in another checkout guards nothing here.** Run `alock` inside the checkout you write in: `cd <checkout> && AGENT_ID=<your-name> alock ...`, or pass `--dir <checkout>`.
1. **An orchestrator's lock does not keep siblings apart.** It keeps other sessions out. Each sub-agent still claims its own files inside it.


## When a dispatcher started you

A dispatcher (OpenLanes, or any harness) may start you with `AGENT_ID`, `AGENT_PARENT_ID` and `AGENT_LOCK_REDIS_URL` already set. Check with `alock whoami`: if it prints your name and a parent `(from AGENT_PARENT_ID)`, this applies.

- **Leave all three alone.** They put your locks in the dispatcher's store, as its child, which is what lets you claim inside the area it holds for you. Run `alock` with no name prefix and no store flag.
- **Your sub-agents inherit all three**, so an unnamed one signs as you. Give each its own name and nothing else: `AGENT_ID=<sub-agent-name> alock ...`. Do not make yourself their parent: nobody may claim inside a grandparent's lock, so they would be refused everywhere in the dispatcher's area. Named this way they are your siblings, so release, or never claim, what you hand to one, and their locks are not released by your `release-all`.
- **Never set `AGENT_PARENT_ID` to nothing.** Empty means "no parent", and you are then refused inside the dispatcher's claim.

## Every lock expires

A lock lives **4 hours after you last touched it**, whether or not your process is still running. Another limit comes from `--ttl` (`90m`, `4h`), else `AGENT_LOCK_TTL_SECONDS`, else `agent_lock.ttl` in `.openlanes.yml`, in that order; the minimum is 60 seconds, and `0` or "forever" is refused. Acquiring the scope again, `alock note` and `alock renew` each start the clock over. Working on one scope for hours: run `alock renew <scope>` well inside the limit (`alock renew` alone renews all of yours), or the scope is free for the next agent while you are still writing. `renew` touches only locks signed with your own name, never a sub-agent's: each sub-agent renews its own. Both forms exit 1 when they renew nothing: `renew <scope>` answers `NOT LOCKED <scope>` when that lock is gone, and a bare `renew` answers `NOT LOCKED: <you> holds no lock in the store <store>` when none of yours is there. Exit 0 means every lock it names was renewed.

## Recipe

The orchestrator runs `alock` bare, which makes it the parent, and gives each sub-agent a distinct name and the checkout:

```bash
cd ~/src/shop && alock acquire "src/**" "fanning out the pricing work"
```

A sub-agent, under the name it was given. Given none, it uses its own task plus four random characters, chosen once and typed the same on every call; never the example below:

```bash
# id shipping-rates-7f3a, parent inferred
cd ~/src/shop && AGENT_ID=shipping-rates-7f3a alock whoami                          
cd ~/src/shop && AGENT_ID=shipping-rates-7f3a alock acquire "src/shipping/**/*.py" "rate tables"
cd ~/src/shop && AGENT_ID=shipping-rates-7f3a alock note "src/shipping/**/*.py" "rates done, specs red"
# still at it hours later: start the clock over
cd ~/src/shop && AGENT_ID=shipping-rates-7f3a alock renew
# yours and your sub-agents', never your parent's; on Redis in every repository
cd ~/src/shop && AGENT_ID=shipping-rates-7f3a alock release-all
```

Write only inside what you claimed, and claim the narrowest scope that covers it. A directory means everything under it; `**` is rarely right. 

Make sure to quote globs.

## One command at a time that fills the machine

Several agents running a full test suite or a big build at once make every one of them slower, and can lock the human out. Run anything that may keep more than half the cores busy, in any repository and of any kind, through `with-all-cores`:

```bash
with-all-cores just ci
with-all-cores -w "suite for PR 948" cargo test --workspace
with-all-cores -n just ci     # who holds the lock now; runs nothing
```

- It takes the one `all-cores` lock of your user on this machine and **waits** while another command holds it, naming the holder and the reason once a minute. `HELD ... by X` after `waiting for the lock` is not a refusal to act on: it is still in line. Do not kill it, and do not run the command without it.
- It releases the lock when the command ends, and exits with the command's own code. Never `acquire` or `release` `all-cores` yourself.
- Nested calls are fine: a command run inside one that holds the lock starts at once.
- Start it in the background when your shell call has a time limit, since the wait counts toward it.
- The lock admits one command; it does not make that command modest. Keep to the number of cores minus 2, counting native threads as well as processes: eight test binaries of 16 threads each are 128.
- Short or single-core work takes no lock.

## Reading the answer

| Reply                                    | Exit | What to do                                                                          |
| :--------------------------------------- | :--- | :---------------------------------------------------------------------------------- |
| `ACQUIRED`, `ALREADY YOURS`              | 0    | Write inside the scope                                                              |
| `REFUSED` then `HELD ... by X`           | 1    | Do not write. Work elsewhere, or tell the human who holds it                        |
| `REFUSED: ... your parent's whole claim` | 1    | Claim something narrower inside it                                                  |
| `HELD ... STALE`                         | 1    | The holder is quiet, not proven dead (the tag is display only). Its lock frees itself at the time limit. Work elsewhere, ask the human, or announce, then `alock break` |
| `INTERRUPTED WORK`                       | 1    | `alock resume` takes it over with its notes; `alock break` discards it                  |
| `AMBIGUOUS: ... locked on N branches`    | 1    | Several branches hold the path. Run the command the hint prints: `alock release <scope> --branch <name>` for your own, `alock break ...` after announcing it |
| `ERROR: alock: ...`                      | 2    | The command could not run: empty scope, a path outside the tree, a store mismatch, a Redis that did not answer, a time limit that is not a duration of 60 seconds or more (`--ttl`, `AGENT_LOCK_TTL_SECONDS`, `agent_lock.ttl`, or a word such as `forever`) |
| `ERROR: alock: --enforce needs macOS ...` | 2   | `--enforce` works on macOS only. Acquire without it |
| `ERROR: alock: --enforce needs this checkout's boot id and inode ...` | 2 | macOS only: they cannot be read, so the frozen files could never be thawed. Acquire without `--enforce` |
| `NOT LOCKED <scope>` from `renew <scope>` or `note` | 1 | You hold no lock there, or it lapsed. `acquire` it again before writing |
| `NOT LOCKED: <you> holds no lock in the store ...` from a bare `renew` | 1 | None of yours is in that store. Wrong store: run it again with the `-u` or `-s` you acquired with. Right store: they lapsed, so `acquire` each scope again before writing |
| `NOT LOCKED <scope>` from `release` or `break` | 1 | Nothing was there to give back or take: it lapsed, was broken, or is in another store. Nothing to undo; if you believed you held it, check that your store flags match the ones you acquired with |
| `HINT: run 'alock ...'` under an error   | 2    | The command that gets past it. `switch-backend` moves every agent in the checkout: ask the human first |

## Common mistakes

| Mistake                                                             | Result                                                       |
| :------------------------------------------------------------------ | :----------------------------------------------------------- |
| `export AGENT_ID=x` in one call, `alock acquire` in the next          | The lock is signed by the orchestrator and blocks no sibling |
| Two sub-agents inventing the same obvious name                      | They count as one holder, and both get `ALREADY YOURS`       |
| Skipping your own claim because the orchestrator "already holds it" | Two siblings edit one file and the last writer wins          |
| Running `alock` from wherever the shell started                       | The lock lands in another repository                         |
| Writing after a refusal                                             | The collision the lock existed to prevent                    |

`release-all` on Redis releases your locks (and your sub-agents') in every repository on that Redis, under every key format any version wrote; `-n` previews. On the file store it covers this repository only. For a lock it deleted but could not thaw, it prints a STDERR line naming the paths, the checkout they are in (and the host, when it is another machine) and a `cd <checkout> && chflags nouchg <each file>` that clears only those files; past 200 files that command is a block from `cd` to a closing `PATHS` line, pasted whole. Report it to the human, who runs `chflags`.

`with-all-cores` needs a release after 5.0.1: when the command is not found, run yours directly, one heavy command at a time. The rest needs `agent-lock` 5.0.1 or later (`alock version`) for a bare `renew` that exits 1 on nothing renewed, and for `show` reading the checkout's store; 5.0.0 for the time limit, `renew`, `--branch` on `break` and `release`, and `release-all` across repositories; the store flags, `AGENT_LOCK_REDIS_URL` and an empty `AGENT_PARENT_ID` meaning "no parent" need 4.0.0. Run `alock <command> --help` for flags.
