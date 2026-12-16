# frozen_string_literal: true

require_relative "facade/backend"
require_relative "facade/session"
require_relative "facade/refusal"
require_relative "facade/memo"
require_relative "facade/async"
require_relative "store/index_source"

module Agent
  # {Facade} and the process-wide facades {.local} and {.distributed}.
  module Lock
    # Every `alock` command as a method, run in this process, so a caller
    # pays for no new Ruby process per call. (`git` and `ps` still run, as
    # they do under the CLI, to find the checkout and check holders.)
    #
    # One facade is one locker. It picks its backend when it is built and
    # keeps it, so every thread calling it takes locks in the same store. A
    # second facade with another `redis_url` is a separate locker. Building
    # one never touches {Agent::Lock.local} or {Agent::Lock.distributed}.
    #
    # Thread-safe: a facade is frozen, and each call builds its own
    # {Manager}, so threads share nothing but the store, whose mutex
    # serializes the writes.
    #
    # A lock method returns the {Manager::Result} on success. Where the CLI
    # would print a refusal on stderr, it raises {Refused}, whose `result` is
    # the same {Manager::Result}. `:not_found` from {#release},
    # {#break_lock} and {#resume}, and `:none_held` from a {#renew} with no
    # scope, are returned, although the CLI exits 1 on them: nothing was
    # there, so nothing was refused. Check the status, or `code`, which is 1.
    #
    # Every lock method also takes these keywords, which override the
    # facade's defaults for that one call:
    #
    # - `dir:` [String] a directory inside the checkout (default: the current one)
    # - `agent_id:` [String] who holds the lock
    # - `parent_id:` [String, false] that holder's parent session; `false` for none
    # - `stale_minutes:` [Integer] when a quiet lock is reported stale
    # - `ttl:` [String, Integer] the time limit of the locks the call takes
    #   or renews, `4h` or seconds; see {Ttl}
    # - `session_name:` [String] the session's name, tied to no process
    #
    # The checkout's backend marker binds a facade just as it binds `alock`:
    # a facade claims a virgin checkout for its backend, and raises
    # {Store::Mismatch} in one already claimed for the other, so a facade
    # and the CLI can never take the same scope in two stores.
    #
    # `async: true` adds {#async}, which runs any lock method on
    # concurrent-ruby's I/O pool and returns a `Concurrent::Promises::Future`:
    # `value!` is the result or re-raises, `value` is nil when the call raised
    # and `reason` holds why. Arguments, keywords and blocks pass through as
    # on a direct call, and direct calls stay synchronous. concurrent-ruby is
    # not a dependency of this gem; add it to the Gemfile to use this.
    #
    # @example File store, signed by a sub-agent
    #   locks = Agent::Lock.local
    #   locks.acquire("lib/**", "rewriting billing", agent_id: "luke-backend")
    #
    # @example Redis, falling back to the file store when it does not answer
    #   locks = Agent::Lock::Facade.new(
    #     strategies: %w[redis file],
    #     redis_url: ENV.fetch("REDIS_URL", "redis://127.0.0.1:6379/0")
    #   )
    class Facade
      # Tried in this order when the caller does not pass `strategies`.
      DEFAULT_STRATEGIES = %w[redis file].freeze

      # Used when `redis_url` is omitted and neither `AGENT_LOCK_REDIS_URL`
      # nor `REDIS_URL` is set. It is the local Redis `alock` itself tries,
      # by the same constant, so the two cannot drift apart again: this was
      # `redis://localhost:6379`, a second spelling of the same server.
      DEFAULT_REDIS_URL = Store::RedisStore::LOCAL_URL

      # The Redis a facade uses, by the rule `alock` follows: what the
      # caller named, then `AGENT_LOCK_REDIS_URL`, then `REDIS_URL`.
      #
      # A blank `REDIS_URL` counts as unset, as it does for `alock`
      # ({Store::RedisStore.candidate_urls}). Taken for a URL, `REDIS_URL=""`
      # sent a facade to the file store beside a local Redis that `alock`
      # went on to use, so the two could claim one new checkout for
      # different backends.
      #
      # @param redis_url [String, nil] the caller's
      # @return [String]
      def self.redis_url(redis_url = nil)
        ambient = ENV.fetch("REDIS_URL", "").strip
        redis_url || Store.named_redis_url || (ambient.empty? ? DEFAULT_REDIS_URL : ambient)
      end

      # @param strategies [Array<String, Symbol>] backends to try, in order:
      #   `redis`, and `file` (or `filesystem`)
      # @param redis_url [String, nil] defaults as {.redis_url} says:
      #   `AGENT_LOCK_REDIS_URL`, then `REDIS_URL`, then {DEFAULT_REDIS_URL}
      # @param async [Boolean] offer {#async}; needs the concurrent-ruby gem
      # @param defaults [Hash] what a call uses when it does not say:
      # @option defaults [String] :agent_id signs locks when a call does not name its own
      # @option defaults [String, false] :parent_id that holder's parent,
      #   likewise. `false` says it has none: a top-level service that
      #   names itself is otherwise the child of whatever started it, and
      #   is not blocked by that session's locks
      # @option defaults [Integer] :stale_minutes nil reads `AGENT_LOCK_STALE_MINUTES`
      # @option defaults [String, Integer] :ttl the time limit of every lock taken or
      #   renewed, `4h` or seconds; nil resolves it as `alock` does, see {Ttl.resolve}
      # @option defaults [Symbol] :holder `:process` (default) ties a lock's
      #   liveness to this Ruby process, so locks left by a crashed host are
      #   reaped; `:session` ties it to the first non-shell ancestor, as `alock` does
      # @option defaults [String] :session_name the session's name, such as a
      #   plan id, in place of `CLAUDE_SESSION_ID` and the fingerprint, and
      #   in place of `holder:`. Its locks are tied to no process: they
      #   survive a restart and lapse when untouched for their time limit
      # @raise [RedisUnavailableError] when no strategy but `redis` is left and it does not answer
      # @raise [ArgumentError] when `strategies` is empty or names an unknown
      #   backend, `holder` is not `:process` or `:session` or is given
      #   beside `session_name`, or a default is not one of those six
      # @raise [Error] when `ttl` is not a duration of at least {Ttl::MINIMUM}
      # @raise [LoadError] when `async` is true and concurrent-ruby is not installed
      def initialize(strategies: DEFAULT_STRATEGIES, redis_url: nil, async: false, **defaults)
        @backend = Backend.new(strategies:, redis_url: Facade.redis_url(redis_url))
        @session = Session.new(@backend, **defaults)
        @async = async ? Async.tap(&:load!).new(self) : nil
        freeze
      end

      # @return [String] "redis" or "file", chosen once at construction
      def backend_name = @backend.name

      # @return [String] the Redis URL this facade was given, used or not
      def redis_url = @backend.redis_url

      # The lock methods again, each returning a future instead of waiting.
      #
      # @example
      #   locks = Agent::Lock::Facade.new(strategies: %w[file], async: true)
      #   future = locks.async.acquire("lib/**", "rewriting billing", agent_id: "luke-backend")
      #   future.value!.status # => :acquired
      #
      # @return [Async]
      # @raise [ArgumentError] when the facade was built without `async: true`
      def async = @async || raise(ArgumentError, "build the facade with async: true to call #async")

      # `alock acquire`: claim a scope before writing in it.
      #
      # With a block, yields the {Manager::Result} and returns the block's
      # value. The lock is released afterwards only when this call took it
      # (`:acquired`). `:already_mine` yields and leaves the lock you already
      # held, so a nested block does not drop the outer one. A refusal raises
      # before the block runs. An exception from the block releases, then
      # propagates. When that release is itself refused (somebody broke the
      # lock and took the scope while the block ran), the block's exception
      # still wins: replacing it with the release's {Refused} hid the bug
      # the caller actually had.
      #
      # @param scope [String] a path, a directory, or a glob such as `lib/**`
      # @param intent [String, nil] what the holder is about to do
      # @param enforce [Boolean] also freeze the matched files (macOS only)
      # @param allow_wide [Boolean] let `enforce` freeze more than {Freeze::LIMIT} files
      # @param session [Hash] `dir:`, `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `ttl:`, `session_name:`
      # @yieldparam result [Manager::Result] `:acquired`, or `:already_mine`
      # @return [Manager::Result] without a block: `:acquired`, or `:already_mine`
      # @return [Object] with a block: the block's value
      # @raise [Refused] held by another agent, interrupted work, or exactly your parent's scope
      # @raise [Scope::Invalid] when the scope is empty or outside the checkout
      # @raise [Freeze::TooBroad] when `enforce` exceeds the limit without `allow_wide`
      # @raise [Freeze::Unthawable] when `enforce` cannot read the checkout's boot id or inode
      def acquire(scope, intent = nil, enforce: false, allow_wide: false, **session)
        result = Refusal.check!(
          @session.manager(**session).acquire(scope, intent: intent || "unspecified", enforce:, wide: allow_wide),
          scope:
        )
        return result unless block_given?
        return yield(result) unless result.status == :acquired

        within(scope, session) { yield result }
      end

      # `alock release`. When this branch has no lock of yours on the path,
      # your one lock on it on another branch of the repository is released
      # instead.
      #
      # @param scope [String]
      # @param branch [String, nil] release your lock taken on this branch
      # @param session [Hash] `dir:`, `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `ttl:`, `session_name:`
      # @return [Manager::Result] `:released`, or `:not_found` when nothing is locked there
      # @raise [Refused] when another agent holds it, or when your locks on the
      #   path on several branches leave `branch` to name one
      def release(scope, branch: nil, **session)
        Refusal.check!(@session.manager(**session).release(scope, branch:), scope:)
      end

      # `alock check`: may I write here?
      #
      # @param scope [String]
      # @param session [Hash] `dir:`, `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `ttl:`, `session_name:`
      # @return [Manager::Result] `:free`, or `:mine`
      # @raise [Refused] when another agent holds an overlapping scope
      def check(scope, **session) = Refusal.check!(@session.manager(**session).check(scope), scope:)

      # `alock list`.
      #
      # @param session [Hash] `dir:`, `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `ttl:`, `session_name:`
      # @return [Manager::Result] every lock in this facade's store
      def list(**session) = @session.manager(**session).list

      # `alock mine`.
      #
      # @param session [Hash] `dir:`, `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `ttl:`, `session_name:`
      # @return [Manager::Result] locks held by this identity and its sub-agents
      def mine(**session) = @session.manager(**session).mine

      # `alock release-all`. On Redis, every lock of this holder and its
      # sub-agents in that Redis, in every repository and under every key
      # format; on the file store, this repository's.
      #
      # A lock it released but whose frozen files it could not thaw (taken
      # on another machine, or by a 4.x gem) is returned, not printed:
      # `result.unthawed` lists each, with `paths`, the checkout they are in
      # (`tree`) and `host` when that is another machine, and
      # `result.warnings` words them as the CLI prints them on STDERR.
      #
      # @example
      #   result = locker.release_all
      #   result.warnings.each { |line| logger.warn(line) }
      #   result.unthawed.map { |stuck| [stuck.host, stuck.tree, stuck.paths] }
      #
      # @param dry_run [Boolean] release nothing, and return what would go
      # @param session [Hash] `dir:`, `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `ttl:`, `session_name:`
      # @return [Manager::Result] what was released, or would have been, and
      #   in `unthawed` what it released but could not thaw
      def release_all(dry_run: false, **session) = @session.manager(**session).release_all(dry_run:)

      # `alock break`: drop somebody else's lock. Announce it first. When
      # this branch has no lock on the path, the one lock on it on another
      # branch of the repository is broken instead.
      #
      # @param scope [String]
      # @param branch [String, nil] break the lock taken on this branch
      # @param session [Hash] `dir:`, `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `ttl:`, `session_name:`
      # @return [Manager::Result] `:broken`, or `:not_found`
      # @raise [Refused] when several branches hold a lock on the path and `branch` names none of them
      def break_lock(scope, branch: nil, **session)
        Refusal.check!(@session.manager(**session).break_lock(scope, branch:), scope:)
      end

      # `alock renew`: start the clock of this holder's locks over.
      #
      # @param scope [String, nil] one lock; nil renews every lock this holder signed here
      # @param session [Hash] `dir:`, `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `ttl:`, `session_name:`
      # @return [Manager::Result] `:renewed`, with the locks as written; or,
      #   with no scope, `:none_held` (`code` 1) when this holder has no lock
      #   in this facade's store. Returned rather than raised, like
      #   `:not_found` from {#release}: zero renewals usually means the
      #   wrong store, and the caller decides what that costs.
      # @raise [Refused] when nothing is locked at `scope`, another agent holds it, or it is interrupted work
      def renew(scope = nil, **session)
        Refusal.check!(@session.manager(**session).renew(scope), scope:, also: %i[not_found])
      end

      # `alock note`: leave a note on a lock you hold.
      #
      # @param scope [String]
      # @param text [String]
      # @param session [Hash] `dir:`, `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `ttl:`, `session_name:`
      # @return [Manager::Result] `:noted`
      # @raise [Refused] when nothing is locked there, or another agent holds it
      def note(scope, text, **session)
        Refusal.check!(@session.manager(**session).note(scope, text), scope:, also: %i[not_found])
      end

      # `alock resume`: take back interrupted work, notes and all.
      #
      # @param scope [String]
      # @param session [Hash] `dir:`, `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `ttl:`, `session_name:`
      # @return [Manager::Result] `:resumed`, or `:not_found` when there is nothing to resume
      # @raise [Refused] when another agent holds an overlapping scope, or the
      #   interrupted work could not be moved onto this scope
      def resume(scope, **session) = Refusal.check!(@session.manager(**session).resume(scope), scope:)

      # `alock whoami`: who a lock taken through this facade would name.
      #
      # @param session [Hash] `agent_id:`, `parent_id:`, `session_name:`
      # @return [Identity]
      def whoami(**session) = @session.identity(**session)

      # `alock skills path`.
      #
      # @return [String] the directory of the bundled skill
      def skills_path = Skill.source

      # `alock skills install`.
      #
      # @param into [String, nil] skills directory; wins over `agent` when both are given
      # @param agent [String, nil] the CLI's `--for`: `claude` installs into ~/.claude/skills,
      #   anything else into ~/.agents/skills
      # @param overwrite [Boolean] replace an installed copy that differs
      # @return [Skill::Result] `:installed` or `:current`
      # @raise [Refused] when the installed copy differs, or is a symlink
      def skills_install(into: nil, agent: nil, overwrite: false)
        Refusal.check!(Skill.new(into: into || Skill.default_into(agent)).install(overwrite:))
      end

      # `alock version`.
      #
      # @return [String] {VERSION}
      def version = VERSION

      # `alock show repos`. Redis only: the file store keeps one checkout's locks
      # and has no list of repositories.
      #
      # A Redis facade reads its own Redis, the one {#list} reads: a facade on
      # a named Redis used to search `REDIS_URL` and the local default here,
      # and listed nothing it held. A file facade reads the Redis `alock`
      # would, see {Store::IndexSource}: `AGENT_LOCK_REDIS_URL`, then the
      # store the checkout `dir` is in recorded.
      #
      # @param dir [String] the checkout whose recorded store is read
      # @param redis_url [String, nil] that one Redis, with no fallback;
      #   nil is this facade's own on a Redis facade
      # @return [Array<Store::RedisIndex::Repo>]
      # @raise [Store::Mismatch] when a file facade's checkout keeps its locks in the file store
      # @raise [Store::Unreachable] when Redis does not answer
      def show_repos(dir: Dir.pwd, redis_url: nil) = index(dir, redis_url).repos

      # `alock show repo [owner/name]`. Redis only, and the same Redis, as {#show_repos}.
      #
      # @param repo [String, nil] `owner/name`, `github.com/owner/name`, or
      #   `host/owner/name` on another forge; nil for the checkout `dir` is in
      # @param dir [String] the checkout whose recorded store is read, and
      #   whose origin remote names the repository when `repo` is nil
      # @param redis_url [String, nil] as for {#show_repos}
      # @return [Array<Store::RedisIndex::Lock>]
      # @raise [Error] when `repo` is a bare name, or is nil and `dir` is in
      #   no checkout with an origin remote
      # @raise [Store::Mismatch] when a file facade's checkout keeps its locks in the file store
      # @raise [Store::Unreachable] when Redis does not answer
      def show_repo(repo = nil, dir: Dir.pwd, redis_url: nil)
        index(dir, redis_url).locks(repo || Store::RedisIndex.slug_for(dir))
      end

      private

      # @param dir [String]
      # @param redis_url [String, nil] the caller's
      # @return [Store::RedisIndex] on the caller's Redis, else this facade's
      #   own when it is a Redis facade, else as {Store::IndexSource} decides
      def index(dir, redis_url)
        own = @backend.name == "redis" ? self.redis_url : nil
        Store::IndexSource.for(dir:, redis_url: redis_url || own, surface: :ruby)
      end

      # Run the block of an {#acquire} that took the lock, then release it.
      # `ensure`, so a `break`, `throw` or exception still releases. Only a
      # block that finished lets a refused release raise; otherwise the
      # refusal is swallowed and whatever was unwinding carries on.
      #
      # @param scope [String]
      # @param session [Hash]
      # @return [Object] the block's value
      def within(scope, session)
        finished = false
        value = yield
        finished = true
        value
      ensure
        begin
          release(scope, **session)
        rescue Refused
          raise if finished
        end
      end
    end

    # Built on first use, once per process; see {.local} and {.distributed}.
    LOCAL_FACADE = Facade::Memo.new { Facade.new(strategies: %w[file]) }
    # One per Redis URL, each built once.
    DISTRIBUTED_FACADES = Facade::Memo.new { {} }
    DISTRIBUTED_MUTEX = Mutex.new
    private_constant :LOCAL_FACADE, :DISTRIBUTED_FACADES, :DISTRIBUTED_MUTEX

    class << self
      # The process-wide file-store facade, built on first use. Thread-safe,
      # and independent of {.distributed} and of every `Facade.new`.
      #
      # @return [Facade]
      def local = LOCAL_FACADE.value

      # The process-wide Redis facade for one Redis, built on first use and
      # kept per URL, so a host whose Redis comes from its own flag or
      # config file gets the same locker on every call. Thread-safe. A
      # failed build is not kept: the next call tries Redis again.
      #
      # @param redis_url [String, nil] nil resolves as {Facade.redis_url}
      #   says: `AGENT_LOCK_REDIS_URL`, then `REDIS_URL`, then the default
      # @return [Facade]
      # @raise [RedisUnavailableError] when that Redis does not answer
      def distributed(redis_url: nil)
        url = Facade.redis_url(redis_url)
        DISTRIBUTED_MUTEX.synchronize do
          DISTRIBUTED_FACADES.value[url] ||= Facade.new(strategies: %w[redis], redis_url: url)
        end
      end

      # A new facade, defaulting like `alock`: Redis when it answers, the
      # file store when it does not. Never memoized.
      #
      # @param strategies [Array<String, Symbol>] see {Facade#initialize}
      # @param redis_url [String, nil] see {Facade#initialize}
      # @param async [Boolean] see {Facade#initialize}
      # @param defaults [Hash] `agent_id:`, `parent_id:`, `stale_minutes:`,
      #   `holder:`, `session_name:`; see {Facade#initialize}
      # @return [Facade]
      def facade(strategies: Facade::DEFAULT_STRATEGIES, redis_url: nil, async: false, **defaults)
        Facade.new(strategies:, redis_url:, async:, **defaults)
      end

      # Forget {.local} and {.distributed}, so the next call builds each anew.
      # For tests. A process whose `REDIS_URL` changed needs no reset: the
      # new URL is a new facade.
      #
      # @return [void]
      def reset_facades!
        LOCAL_FACADE.reset
        DISTRIBUTED_FACADES.reset
      end
    end
  end
end
