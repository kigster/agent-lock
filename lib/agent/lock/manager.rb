# frozen_string_literal: true

require_relative "freeze"
require_relative "identity"
require_relative "manager/enforcement"
require_relative "manager/lookup"
require_relative "manager/renewal"
require_relative "manager/giving_up"
require_relative "manager/switch"
require_relative "manager/thaw"
require_relative "record"
require_relative "scope"
require_relative "store"
require_relative "tree"
require_relative "ttl"

module Agent
  module Lock
    # Every decision this gem makes, with nothing printed.
    #
    # Each verb returns a Result: a status the caller switches on, the records
    # involved, and the exit code the CLI should hand back. Keeping the
    # decisions here and the wording in the commands is what lets the whole
    # lifecycle be tested without capturing output.
    class Manager
      # The statuses the CLI exits 1 on: the lock was not there, not yours,
      # or not to be taken. `:none_held` is a bare `renew` that found
      # nothing of this session's to renew, which exited 0 and let an agent
      # that reached the wrong store believe its locks were safe.
      FAILING = %i[held refused not_found none_held interrupted parent_scope occupied ambiguous].freeze

      # What every Manager verb returns.
      #
      # @!attribute [r] status
      #   @return [Symbol] what happened, such as :acquired, :held or :not_found
      # @!attribute [r] records
      #   @return [Array<Record>] the records involved, the subject first
      # @!attribute [r] message
      #   @return [String, nil] a warning worth printing, such as a partial freeze
      Result = Data.define(:status, :records, :message) do
        # @return [Integer] what the process should exit with
        def code = FAILING.include?(status) ? 1 : 0

        # @return [Record, nil] the one record most results are about
        def record = records.first
      end

      # Minutes untouched before a lock is reported STALE. A display hint
      # only: when a lock expires is its time limit's business, see {Ttl}.
      # AGENT_LOCK_STALE_MINUTES overrides it.
      DEFAULT_STALE_MINUTES = 120

      # @!attribute [r] tree
      #   @return [Tree] the checkout this manager works on
      # @!attribute [r] store
      #   @return [Store::FileSystemStore, Store::RedisStore] where its locks are kept
      # @!attribute [r] identity
      #   @return [Identity] who every lock it takes is signed by
      attr_reader :tree, :store, :identity

      # @param tree [Tree] the checkout to work on
      # @param identity [Identity] who the locks are signed by
      # @param stale_minutes [Integer, nil] nil reads AGENT_LOCK_STALE_MINUTES
      # @param store [FileSystemStore, RedisStore, nil] nil picks the tree's backend
      # @param ttl [String, Integer, nil] the time limit of the locks this
      #   manager takes or renews, as `--ttl` gives it; nil resolves it, see {Ttl.resolve}
      # @raise [Error] for a `ttl` that is not a duration of at least {Ttl::MINIMUM}
      def initialize(tree: Tree.for, identity: Identity.current, stale_minutes: nil, store: nil, ttl: nil)
        @tree = tree
        @store = store || Store.for(tree)
        @identity = identity
        @stale_minutes = stale_minutes
        @ttl_given = ttl.nil? ? nil : Ttl.parse(ttl)
      end

      # @return [Integer] how long a live lock goes untouched before it is
      #   reported stale
      def stale_minutes
        @stale_minutes ||= Integer(ENV.fetch("AGENT_LOCK_STALE_MINUTES", DEFAULT_STALE_MINUTES))
      end

      # @return [Integer] seconds a lock this manager takes lives after its
      #   last touch: `ttl:`, then AGENT_LOCK_TTL_SECONDS, then the
      #   checkout's `.openlanes.yml`, then {Ttl::DEFAULT}
      # @raise [Error] for a configured value that is not a duration
      def ttl = @ttl ||= @ttl_given || Ttl.resolve(root: tree.root)

      # Claim a scope, unless something overlapping stands in the way.
      #
      # The scan for conflicts and the write it justifies happen inside the
      # store's mutex. `create` refuses only an identical scope, so without it
      # ten sessions claiming `lib/**` and `lib/a.rb` at once each saw a clear
      # field and each wrote a lock, leaving overlapping claims that all
      # reported success. Freezing stays outside: it walks the tree and runs
      # `chflags`, and every other session would be waiting on it. What it
      # writes afterwards goes back under the mutex: see {Enforcement}.
      #
      # @param path [String] a path or a glob
      # @param intent [String]
      # @param enforce [Boolean] also make the matched files unwritable
      # @param wide [Boolean] freeze even a scope wider than Freeze::LIMIT files
      # @return [Result] :acquired, or :already_mine, :held, :parent_scope or
      #   :interrupted with the records that explain why not. With `enforce`,
      #   :held also answers a lock that was broken while its files were
      #   being frozen, with whoever holds the scope now
      def acquire(path, intent: "unspecified", enforce: false, wide: false)
        scope = Scope.parse(path, tree: tree)
        outcome = exclusively { take(scope, intent) }
        return outcome unless enforce && outcome.status == :acquired

        enforce_on(outcome.record, scope, wide: wide)
      end

      # Whether this session may write in a scope. A parent's lock alone does
      # not make it :mine, since the child still has to claim its own corner
      # before its siblings can see it there; to the child, that scope is
      # :free to claim.
      #
      # Nor does a narrower lock of this session's own, which is the line
      # `acquire` draws: holding `lib/a.rb` and asking about `lib/**` answered
      # :mine while `acquire 'lib/**'` wrote a new lock, so the asker wrote
      # to files nobody had claimed. Only a lock that contains the whole
      # scope is :mine; anything less is :free, still to be claimed.
      #
      # @param path [String]
      # @return [Result] :held, :mine with this session's locks that contain
      #   the scope, or :free
      def check(path)
        scope = Scope.parse(path, tree: tree)
        blocking, family = after_reap { conflicts(scope).partition { |record| record.blocks?(identity) } }
        return result(:held, blocking) if blocking.any?

        own = covering(scope, family.select { |record| record.held_by?(identity) })
        own.any? ? result(:mine, own) : result(:free, [])
      end

      # @return [Result] every lock in the store, this tree's siblings included
      def list
        result(:listed, after_reap { store.all })
      end

      # @return [Result]
      def mine
        result(:listed, after_reap { store.all.select { |record| record.held_by?(identity) } })
      end

      # Start the clock of this session's own locks over, see {Ttl}. A
      # sub-agent's locks are its own to renew: a parent's heartbeat must
      # not keep a stuck child's claim alive.
      #
      # @param path [String, nil] one lock; nil renews every lock this
      #   session signed in this repository
      # @return [Result] :renewed with the records as written, :not_found,
      #   :refused for somebody else's lock, :interrupted for an orphan, or,
      #   with no path, :none_held when this session holds no lock here
      def renew(path = nil)
        scope = path && Scope.parse(path, tree: tree)
        exclusively do
          sweep
          result(*renewal.renew(scope))
        end
      end

      # Locks past their time limit, untouched by their holder, and locks
      # whose holder is provably gone; see Record#expired?. Reaped before any
      # decision that depends on them, never on a schedule. In Redis a lapsed
      # lock's key has usually expired already.
      #
      # A lock past its limit is deleted, notes and all, as Redis deletes its
      # key. One whose holder died with notes in it, inside its limit, is
      # orphaned instead: the process is gone, the claim is void, but the
      # notes are the only record of work interrupted halfway, and a reboot is
      # the most likely reason there are any. Whoever comes next sees them,
      # and `resume` takes the lock and the notes back. An orphan lives one
      # more time limit from the moment it was orphaned.
      #
      # Takes the store's mutex, so it is not for use inside another
      # `synchronize`: the verbs here call {#sweep} there instead.
      #
      # @return [Array<Record>] what it cleared out of the way
      def reap = exclusively { sweep }

      # Write a line into a lock this session holds, so that a machine coming
      # back up has something better than the diff to work out where it was.
      # Sweeps first, as renew and resume do: a lock past its limit is over,
      # even while its Redis key stands (see RedisStore#expiry), and a late
      # note must not bring it back.
      #
      # @param path [String]
      # @param text [String]
      # @return [Result]
      def note(path, text)
        scope = Scope.parse(path, tree: tree)
        exclusively do
          sweep
          result(*renewal.note(lookup.locate(scope, prefer: ->(found) { found.held_by?(identity) }), text))
        end
      end

      # Take an interrupted lock back, notes and all.
      #
      # Inside the store's mutex, because the check and the write are two
      # steps: two sessions resuming one orphan would otherwise both find it
      # interrupted, both write themselves in, and both report :resumed.
      #
      # An orphan blocks nobody, so while it sat there somebody may have
      # claimed an overlapping scope; that claim is checked for exactly as
      # `acquire` would check it. And the resumed claim covers the branch this
      # checkout is on now, not the one the orphan was taken on: it is rebound
      # to the current tree, so that other checkouts of this branch see it.
      #
      # @param path [String]
      # @return [Result] :resumed, :not_found, or :held with what overlaps
      def resume(path)
        scope = Scope.parse(path, tree: tree)
        exclusively do
          sweep
          record = lookup.resumable(scope)
          next result(:not_found, []) if record.nil? || record.active?

          blocking = conflicts(scope).select { |other| other.blocks?(identity) }
          next result(:held, blocking) if blocking.any?

          rebind(record, lookup.spelling(record, scope))
        end
      end

      # Bind this tree to another backend: see {Switch}. Reaped first, so a
      # holder that is gone does not stand in the way.
      #
      # @param target [Store::FileSystemStore, Store::RedisStore] the store to move to, connected
      # @param discard [Boolean] delete the old store's locks instead of refusing
      # @return [Result] :switched with the locks it discarded, :unchanged, or
      #   :occupied with the locks standing in the way
      def switch_backend(target, discard: false) = result(*switcher.call(target, discard:))

      # Give back a lock this session or one of its sub-agents holds: see
      # {GivingUp#release}.
      #
      # @param path [String]
      # @param branch [String, nil] release your lock taken on this branch
      # @return [Result] :released, :not_found, :refused, or :ambiguous with
      #   your locks on the path on several other branches
      def release(path, branch: nil)
        scope = Scope.parse(path, tree: tree)
        exclusively { result(*giving_up.release(scope, branch:)) }
      end

      # Every lock this session and its sub-agents hold: see {GivingUp#release_all}.
      # Only the deletes hold the mutex, not the scan before them.
      #
      # @param dry_run [Boolean] report what would be released, and release nothing
      # @return [Result] :released, with every record it released, or would have
      def release_all(dry_run: false) = result(*giving_up.release_all(dry_run:, under: method(:exclusively)))

      # Take a lock from whoever holds it: see {GivingUp#break_lock}.
      #
      # @param path [String]
      # @param branch [String, nil] break the lock taken on this branch
      # @return [Result] :broken, :not_found, or :ambiguous with the locks
      #   on the path on several branches
      def break_lock(path, branch: nil)
        scope = Scope.parse(path, tree: tree)
        exclusively { result(*giving_up.break_lock(scope, branch:)) }
      end

      private

      # @return [GivingUp] over this store, dropping as this manager does
      def giving_up = GivingUp.new(store, identity:, lookup:, drop: method(:drop))

      # Reads the store with the reaping that precedes it under one hold of
      # the mutex, so no other writer lands between the two. Not for use
      # inside another `synchronize`: the file store's flock is not
      # re-entrant.
      #
      # @yield the read
      # @return [Object] whatever the block returns
      def after_reap
        exclusively do
          sweep
          yield
        end
      end

      # The store's mutex, and then a look at the tree's marker. A manager picks
      # its store when it is built, and `switch-backend` moves the marker under
      # this same mutex. A verb that was waiting on the mutex while the tree
      # moved would otherwise claim, or read "free", in a store nobody reads
      # any more, and report success. Not re-entrant: see {#after_reap}.
      #
      # @yield the critical section
      # @return [Object] whatever the block returns
      # @raise [Store::Mismatch] when the tree moved to another backend after
      #   this manager was built
      def exclusively(&) = Switch.holding(tree, store, &)

      # @return [Switch] over this store, reaping and dropping as this manager does
      def switcher = Switch.new(tree, store, sweep: method(:sweep), drop: method(:drop))

      # {#reap} without the mutex, for a caller already holding it. A lock
      # that states no limit is judged by {Ttl.unstated}, never by this
      # caller's shorter `--ttl`: that flag is the limit of the locks this
      # manager takes, not of everybody else's.
      #
      # @return [Array<Record>] what it cleared out of the way
      def sweep
        limit = Ttl.unstated(ttl)
        store.all.select { |record| record.expired?(limit) }.map do |record|
          record.active? && record.notes? && !record.lapsed?(limit) ? orphan(record, limit) : drop(record)
          record
        end
      end

      # @return [Renewal]
      def renewal = Renewal.new(store, identity:, lookup:, given: @ttl_given, resolved: method(:ttl))

      # The critical section of #acquire: the scan, and the write it justifies.
      #
      # @param scope [Scope]
      # @param intent [String]
      # @return [Result]
      def take(scope, intent)
        sweep
        refusal = why_not(scope, store.all)
        refusal = already_mine(refusal.records) if refusal&.status == :already_mine
        return refusal if refusal

        record = Record.build(scope: scope, tree: tree, identity: identity, intent: intent, ttl: ttl)
        store.create(record) ? result(:acquired, [record]) : result(:held, conflicts(scope))
      end

      # Acquiring a scope you already hold touches the locks that cover it.
      #
      # @param records [Array<Record>] this session's locks that contain the scope
      # @return [Result, nil] :already_mine with the locks as they now stand,
      #   or nil when every one of them went away before it could be touched,
      #   which leaves the scope free to take
      def already_mine(records) = renewal.touch_own(records).then { result(:already_mine, it) if it.any? }

      # Everything standing between this session and the scope it asked for,
      # in the order the caller can do something about. One read of the store
      # answers both the conflicts and the interrupted work: on Redis each
      # read is a GET per lock, inside a mutex whose lease is not renewed.
      #
      # @param scope [Scope]
      # @param stored [Array<Record>] the store, read once after the sweep
      # @return [Result, nil] nil when the scope is there to be taken
      def why_not(scope, stored)
        blocking, family = conflicts(scope, stored).partition { |record| record.blocks?(identity) }
        own, inherited = family.partition { |record| record.held_by?(identity) }

        # First, because no amount of waiting fixes it. Records are keyed by
        # tree and scope, so the parent's record is the one this child would
        # have to write, and `create` would refuse it as though a stranger
        # held the scope.
        umbrella = lookup.among(family, scope)
        return result(:parent_scope, [umbrella]) if umbrella && inherited.include?(umbrella)
        return result(:held, blocking) if blocking.any?

        # Only this session's own lock covers it, and only one that contains
        # the scope. Taking a second lock inside your own would leave a stale
        # one behind on release. A parent's lock does not count: a child that
        # stopped there recorded nothing, and two siblings both "acquired" the
        # same file. Nor does a narrower lock of your own: holding one file and
        # being told the whole tree was yours left the rest of it open.
        covering = covering(scope, own)
        return result(:already_mine, covering) if covering.any?

        interrupted(scope, stored)
      end

      # @param scope [Scope]
      # @param records [Array<Record>] this session's own overlapping locks
      # @return [Array<Record>] the ones that contain the whole of `scope`
      def covering(scope, records) = records.select { |record| record.scope_object.covers?(scope) }

      # An orphan sitting on this exact scope is somebody's interrupted work.
      # Overwriting it would take the only record of it, so say so and let the
      # caller choose `resume` or `break`.
      #
      # @param scope [Scope]
      # @param stored [Array<Record>] the store, as already read
      # @return [Result, nil]
      def interrupted(scope, stored)
        record = lookup.orphan_on_branch(scope, stored)
        result(:interrupted, [record]) if record
      end

      # See {Enforcement}.
      #
      # @param record [Record] the lock, already created
      # @param scope [Scope]
      # @param wide [Boolean] freeze even a scope wider than Freeze::LIMIT files
      # @return [Result]
      def enforce_on(record, scope, wide:)
        updated, shortfall = Enforcement.new(tree, store).apply(record, scope, wide:)
        return result(:acquired, [updated], shortfall) if updated

        result(:held, exclusively { conflicts(scope) },
               "#{scope} was broken while its files were being frozen; nothing is frozen")
      end

      # Orphaned locks are left out: they carry the notes of a session that
      # died, which is information rather than a claim, and a machine that
      # rebooted should not lock its owner out of their own checkout.
      #
      # @param scope [Scope]
      # @param stored [Array<Record>] the store, when it has been read already
      # @return [Array<Record>]
      def conflicts(scope, stored = store.all)
        stored.select do |record|
          record.active? && record.about?(tree) && record.scope_object.conflicts_with?(scope)
        end
      end

      # The holder is gone, so what it froze is thawed, in the checkout that
      # froze it: see {Thaw}. The frozen paths of a lock taken on another
      # filesystem name files that are not here. Clearing them would unfreeze
      # this checkout's files of the same name, which may be frozen under a
      # lock of its own, so they are left alone, and the orphan keeps the
      # list, so the checkout that froze them can still see what to thaw.
      #
      # @param record [Record]
      # @param limit [Integer] the limit of a lock that states none, see {Ttl.unstated}
      # @return [void]
      def orphan(record, limit)
        unreachable = Thaw.call(record)
        store.update(record.with(status: Record::ORPHANED, frozen_paths: unreachable,
                                 updated_at: Time.now.utc.iso8601, ttl: record.lifetime(limit)))
      end

      # Thawed where the lock was taken, not where this command runs: a lock
      # from another worktree used to be deleted here with its files still
      # frozen there, and the list of them went with the record.
      #
      # @param record [Record]
      # @return [void]
      def drop(record)
        Thaw.call(record)
        store.delete(record)
      end

      # @return [Lookup]
      def lookup = Lookup.new(tree, store)

      # An orphan made a live claim again, by this session, on this tree's
      # current branch. When the branch moved, the id moves with it: the new
      # record is created first, so a lost race leaves the orphan where it
      # was, and the old one is deleted only once the new one stands.
      #
      # The freeze does not come back with the claim. An orphan's frozen
      # paths are relative to the checkout that froze them, and carried into
      # this one they made the next `release` clear this checkout's flags on
      # files of the same name while the real ones stayed frozen. So the
      # resumed lock lists none, and what the orphan still lists is thawed
      # where this machine can reach it.
      #
      # @param record [Record] the orphan
      # @param scope [Scope]
      # @return [Result]
      def rebind(record, scope)
        adopted = record.resumed(tree: tree, scope: scope, identity: identity, ttl: ttl).with(frozen_paths: [])
        moved = adopted.id != record.id
        if moved && replace(record, adopted, scope).nil?
          return result(:interrupted, [lookup.besides(record, scope)].compact)
        end

        return result(:not_found, []) unless moved || store.update(adopted)

        Thaw.call(record)
        result(:resumed, [adopted])
      end

      # @param record [Record] the orphan
      # @param adopted [Record] the same work, under the id it has on this branch
      # @param scope [Scope]
      # @return [Record, nil] `adopted`, or nil with nothing written when this
      #   branch already has a lock on the path
      def replace(record, adopted, scope)
        return if lookup.besides(record, scope) || !store.create(adopted)

        store.delete(record)
        adopted
      end

      # @param status [Symbol]
      # @param records [Array<Record>]
      # @param message [String, nil]
      # @return [Result]
      def result(status, records, message = nil) = Result.new(status:, records:, message:)
    end
  end
end
