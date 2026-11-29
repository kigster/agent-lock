---
name: agent-lock
description: Use when several agents or sub-agents might be working in parallel on overlapping chunks of codebase. It allows you to check if the resources you are launching an agent for are free to be worked on, or locked by some other agent. When launching sub-agents that will also may write files, or when `alock` or `agent-lock` answers REFUSED, HELD, STALE or INTERRUPTED WORK. Use when a software factory is in use that spans more than one server, where the same repo maybe checked out in different locations.
license: MIT
metadata:
  version: "4.0.0"
  author: Konstantin Gredeskoul
allowed-tools: "Bash(alock *) Bash(git:*) Bash(gh:*) Read Write"
compatibility: Requires Ruby 3.2 and later
---

# Declaring advisory locks on files or folders

## Overview

This skill uses a Ruby Gem `agent-lock` which can be installed using `gem install agent-lock` command. Once installed, it provides both the rich CLI for managing advisory locks on files and folders; as well as a bit more capable Ruby API that can be invoked directly from any Ruby application without having to `fork()/exec()` to run an external shell command. Certainly for usage within a web request cycle the Ruby API is the strongly recommended way of using this the locks, which avoids starting a new process once or more than once per web request. 

Once the gem is installd, its CLI can be invoked via `alock` or via `agent-lock` (those are identical). 

When used by Agents in a consistent way, it helps to keep agents and sub-agents that share a repo checkout from clobbering over each other's changes. A lock is only advisory: it protects a file **only if every writer first checks for locks before writing, and if not set — acquires the lock before writing, under its own name, in the tree it writes in, and releases it when the changes to the files are written to the disk.**

## Choosing the Backend

This gem can use two completely separate backends to actually store locking information: Redis and Filesystem.

Creating a lock using one backend and checking or releasing using another is meaningless (and in fact is an error). 

The priority of choosing backends:

1. If `$AGENT_LOCK_REDIS_URL` is set in your environment to a Redis address, it authoratatively defines both the backend and the Redis URL. Set this globally in your dot-init files to never think about it again.

2. if `$REDIS_URL` is set, by passing `-u $REDIS_URL` to all commands we also ensure that we use Redis backend.
   
3. if `$REDIS_URL` is not set, we need to check if redis is running locally with a command such as `echo info | redis-cli | grep -q redis_version`. If this command returns success, not an error, that means that a local redis is available. We can set `export REDIS_URL=redis://localhost:6379` and perhaps offer the user to save it in their shell initialization file.

4. If the first two fail, the gem switches to the filesystem-based backend, which, for each repo, stores locks inside the `.git` folder, which does not require modifying `.gitignore`, and is the most natural place to store locks after Redis for a repo.

### Which store the locks live in

As discussed above, `alock` uses Redis when one answers and the file store inside `.git` otherwise, and the first call in a checkout records that choice. The caller can choose instead, and should whenever somebody else chose first:

- **You were given a strategy or a Redis URL** (by your orchestrator, a dispatcher, or your instructions): pass it on every `alock` call that reads or writes locks (`acquire`, `release`, `release-all`, `check`, `list`, `mine`, `note`, `resume`, `break`), not only `acquire`. `whoami` and `version` take neither flag. `-s redis` or `-s filesystem` names the store; `-u <url>` names the one Redis to use and implies `-s redis`.

- **`AGENT_LOCK_REDIS_URL` is already set in your environment:** it means the same as `-u` on every call, so pass no flag and do not unset or change it.

- **You launch sub-agents** and you passed either flag yourself: give each sub-agent the same flags with its name. A different Redis URL is a different store, where nobody sees your locks.

- **You were given neither:** pass neither.

```bash
cd ~/src/shop && \
  AGENT_ID=shipping-rates-7f3a alock acquire "src/shipping/**" "rate tables" -u redis://locks.internal:6379
cd ~/src/shop && \
	AGENT_ID=shipping-rates-7f3a alock release "src/shipping/**" -u redis://locks.internal:6379
```

If alock exits with the value 2, it means that the flags disagree with the checkout or the Redis did not answer. Do not drop the flag to get past it: that puts your lock where nobody else is looking. Report it, fix the URL or 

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
# yours and your sub-agents', never your parent's
cd ~/src/shop && AGENT_ID=shipping-rates-7f3a alock release-all                     
```

Write only inside what you claimed, and claim the narrowest scope that covers it. A directory means everything under it; `**` is rarely right. 

Make sure to quote globs.

## Reading the answer

| Reply                                    | Exit | What to do                                                                          |
| :--------------------------------------- | :--- | :---------------------------------------------------------------------------------- |
| `ACQUIRED`, `ALREADY YOURS`              | 0    | Write inside the scope                                                              |
| `REFUSED` then `HELD ... by X`           | 1    | Do not write. Work elsewhere, or tell the human who holds it                        |
| `REFUSED: ... your parent's whole claim` | 1    | Claim something narrower inside it                                                  |
| `HELD ... STALE`                         | 1    | The holder is alive but quiet. Ask, or announce, then `alock break`                   |
| `INTERRUPTED WORK`                       | 1    | `alock resume` takes it over with its notes; `alock break` discards it                  |
| `ERROR: alock: ...`                      | 2    | The command could not run: empty scope, a path outside the tree, a store mismatch, a Redis that did not answer |
| `HINT: run 'alock ...'` under an error   | 2    | The command that gets past it. `switch-backend` moves every agent in the checkout: ask the human first |

## Common mistakes

| Mistake                                                             | Result                                                       |
| :------------------------------------------------------------------ | :----------------------------------------------------------- |
| `export AGENT_ID=x` in one call, `alock acquire` in the next          | The lock is signed by the orchestrator and blocks no sibling |
| Two sub-agents inventing the same obvious name                      | They count as one holder, and both get `ALREADY YOURS`       |
| Skipping your own claim because the orchestrator "already holds it" | Two siblings edit one file and the last writer wins          |
| Running `alock` from wherever the shell started                       | The lock lands in another repository                         |
| Writing after a refusal                                             | The collision the lock existed to prevent                    |

Needs `agent-lock` newer than 0.1.0 (`alock version`); the store flags, `AGENT_LOCK_REDIS_URL` and an empty `AGENT_PARENT_ID` meaning "no parent" need 4.0.0. Run `alock <command> --help` for flags.
