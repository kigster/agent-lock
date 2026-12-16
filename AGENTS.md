# AGENTS.md

Instructions for AI coding agents (Claude Code, Codex, Cursor, etc.) working in this repository. See `README.md` for what the gem does and how it works; this file covers only what an agent needs to know that isn't obvious from reading the code.

## Checks before calling anything done

```bash
# check if redis is running
echo 'INFO' | redis-cli | grep redis_version
redis_version:8.8.0 # success

# when redis is not running, it return this:
Could not connect to Redis at 127.0.0.1:6379: Connection refused 

# the suite's default backend, the file store (a bare `bundle exec rspec` is the same run)
AGENT_LOCK_TEST_BACKEND=file bundle exec rspec

# same suite, against Redis. The variable goes on the same line as the command:
# on a line of its own it is a shell variable rspec never sees, and both runs use the file store
AGENT_LOCK_TEST_BACKEND=redis bundle exec rspec

# lint
bundle exec rubocop
```

Both spec runs and rubocop must be clean. CI (`.github/workflows/main.yml`) runs the suite once per backend plus rubocop as a third, independent job — a change that only passes one backend, or that is only checked against one, is not verified.

A `justfile` exists for the rest (`just lint`, `just test`, `just ci`, `just format`, `just doc`, `just publish`, `just release`). `rake doc` builds the YARD site into the git-ignored `doc/` from `.yardopts` and opens `doc/index.html`; keep `yard stats --list-undoc` at 100% with no warnings.

The YARD site gets GitHub alerts and README images from the published `yard-gfm` gem (`--plugin gfm` in `.yardopts`). Relative links such as `[CHANGELOG](CHANGELOG.md)` come from the in-repo `yard/relative_links.rb` (`-e ./yard/relative_links.rb`; keep the `./`, YARD's `-e` searches `$LOAD_PATH` first), until yard-gfm takes that over. CI runs `bundle exec yard doc --fail-on-warning` and requires 100% documented on every PR.

## The dual-backend test suite

`spec/spec_helper.rb` pins every example to one backend via `AGENT_LOCK_BACKEND`, read from `AGENT_LOCK_TEST_BACKEND` (default `file`). This exists because the library's default backend picks Redis when one answers locally: without the pin, running the suite on a machine with Redis running writes real lock records into that Redis, under whatever tree digest a throwaway checkout hashes to, with nothing to ever clean them up. It has happened.

If you add a spec that is inherently about one backend's own on-disk or on-Redis shape (not just the `Store` contract both satisfy), pin it to that backend explicitly regardless of `AGENT_LOCK_TEST_BACKEND` — see `manager_spec.rb`'s "the store the locks live in" block for the pattern.

Redis-backed tests use a fixed test database (`RedisHelpers::TEST_REDIS_URL`, `spec/support/redis.rb`), never whatever `REDIS_URL` happens to be set to in the shell: `spec_helper.rb` overwrites `REDIS_URL` with it and removes `AGENT_LOCK_REDIS_URL` at load, for both backends. On the redis backend a `flush_test_redis!` runs after every example. Specs that need a second Redis use `RedisHelpers::SECOND_TEST_REDIS_URL` (database 14) and flush it themselves: `facade_redis_spec.rb` (two separate lockers, and the facade's `show` methods), `store/index_source_spec.rb` and `cli/commands/show_spec.rb` (which Redis `show` reads). Do not make that depend on an ambient env var again; an unrelated project's `.envrc` exporting `REDIS_URL` is exactly the failure mode that guards against, and it has bitten this exact repo's own tooling (see the git log for "Never let ambient REDIS_URL decide what the suite flushes").

## Naming: `FileSystemStore` / `RedisStore`, not `FileSystem` / `Redis`

The two backend classes are named with a `Store` suffix (`Agent::Lock::Store::FileSystemStore`, `Agent::Lock::Store::RedisStore`), deliberately, so that `RedisStore.new` inside `lib/agent/lock/store/redis_store.rb` is never confused with `Redis.new` (the `redis` gem's own client class) at a glance. A reference to the gem's `Redis` class from inside `Agent::Lock::Store::RedisStore` resolves with or without a leading `::`, because nothing in `Agent::Lock::Store` is named `Redis`, and the code uses both spellings (`::Redis.new`, `rescue Redis::CannotConnectError` in `redis_store.rb`, `rescue Redis::CommandError` in `redis_index.rb`). Keeping the class named `RedisStore` is what makes that safe: an *unqualified* `Redis` inside a class literally named `Redis` silently resolves to itself.

## Backend selection is a security-relevant path

`Store.for` decides a virgin tree's backend once and records it in a marker file; every later process in that tree is bound to it regardless of what Redis is doing. That marker is claimed atomically (a temp file hard-linked into place, `O_CREAT|O_EXCL` where links are unsupported; an empty marker raises `Store::Mismatch`) so two processes racing to open the same virgin tree can't end up on different backends and silently stop seeing each other's locks — worse than no lock at all. See `lib/agent/lock/store.rb`'s moduledoc before changing anything in `.for`, `.claim`, or `.default_backend`.

## Known gaps

Every `Manager` verb that reads and then writes the store (`acquire`, `resume`, `note`, `release`, `break_lock`, `reap`, and the reaping before `check`/`list`/`mine`) runs inside the store-wide mutex. That mutex is not re-entrant on the file store, so a verb never calls another verb inside it: inside the mutex, reaping is the private `sweep`. `acquire --enforce` freezes outside the mutex (a tree walk and `chflags`), then `Manager::Enforcement` re-reads the lock under the mutex and writes the frozen paths only into the claim it won. Two `--enforce` acquires racing over one scope can still disagree about which files are frozen: `chflags` itself runs unlocked. The Redis mutex lease (`MUTEX_LEASE_MS`, 10s) is not renewed while its critical section runs, so a slow `reap` (which can shell out to `ps` per local holder) can outlive it and raise `LEASE_LOST`. Treat any change that makes a critical section slower as touching this.

`release_all` reads every lock it may release holding no mutex (on Redis, in every repository; on the file store, this repository's only), then deletes and thaws each under its own repository's mutex (on the file store, this repository's), one repository at a time.

A Redis key expires on the server and takes its `frozen_paths` with it. An `--enforce` lock's key is kept `Ttl::ENFORCED_GRACE` (a day) past its limit so a sweep can thaw the files. A key lost any other way leaves them `uchg`; recover with `chflags -R nouchg <dir>`.
