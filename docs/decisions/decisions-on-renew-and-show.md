# Decisions on `renew` and `show`

Issues [#100](https://github.com/kigster/agent-lock/issues/100) and [#102](https://github.com/kigster/agent-lock/issues/102).

## A bare `renew` that renews nothing exits 1

- `alock renew` with no scope, finding no lock of this session's in the store, exits 1.
- The usual cause is the wrong store (a `-u` or `-s` left off, another Redis); the other is locks that already lapsed. An exit 0 there let an agent believe its locks were safe while they lapsed.
- It answers on STDERR, in the words `renew <scope>` uses for a missing lock, and names the store:

  ```text
  NOT LOCKED: <holder> holds no lock in the store <store>, so nothing was renewed
  HINT: wrong store? Pass the -u or -s your locks were taken with, or set AGENT_LOCK_REDIS_URL. Right store? Then they lapsed: acquire them again
  ```

- A `renew` that renews one lock or more is unchanged, and exits 0.
- `Manager#renew` returns the status `:none_held`, which is in `Manager::FAILING`, so `Result#code` is 1.
- `Facade#renew` with no scope returns that result and does not raise. It matches `:not_found` from `release`, `break_lock` and `resume`: nothing was there, so nothing was refused. `renew <scope>` still raises `Refused` on `:not_found`.

## `show` reads the Redis the checkout's locks are in

- `show repos` and `show repo` pick their Redis by the rule every verb follows: `-u`, then `AGENT_LOCK_REDIS_URL`, then the store the checkout recorded.
- `Store::IndexSource.for` is that rule, shared by the CLI and by `Facade#show_repos` and `#show_repo`. It calls `Store.for` for a checkout with a marker, so `show` and `list` agree on the Redis.
- A Redis facade passes its own `redis_url` when the call names none, so its `show_repos` and `show_repo` read the Redis its `list` reads. A file facade follows the CLI's rule.
- A Redis named by `-u` or `AGENT_LOCK_REDIS_URL` is read wherever the command runs, in a checkout bound to the file store too: `show` lists a whole Redis, not one checkout's part of it.
- A checkout bound to the file store, with no Redis named, is refused: `Store::Mismatch`, exit 2, `HINT: run 'alock list'`.
- With a Redis named there, `show` prints that this checkout's locks are in the file store, on STDERR, whether the table has rows or not.
- Outside a checkout, or in one where no lock was ever taken, `show` searches `REDIS_URL`, then the local Redis, as it did before, and writes no backend marker: a read never binds a checkout.
- `show` takes `-u` and neither `-s` nor `--dir`.

```mermaid
flowchart TD
  U{"-u or AGENT_LOCK_REDIS_URL?"} -->|yes| N[Read that Redis]
  U -->|no| M{"Checkout recorded a backend?"}
  M -->|no| S["Search REDIS_URL, then the local Redis"]
  M -->|redis| R["The Redis Store.for finds, as list does"]
  M -->|file| F["exit 2, HINT: run 'alock list'"]
```

## Counts agree with their nouns

- `Agent::Lock::Grammar.counted` and `.agree` build every count-plus-noun message: `1 lock`, `2 locks`, `0 locks`, and the verb after it.
