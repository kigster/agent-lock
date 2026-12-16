# frozen_string_literal: true

require_relative "../error"
require_relative "../platform"
require_relative "../record"

require "fileutils"
require "securerandom"

module Agent
  module Lock
    module Store
      # Locks as files, which is the default and the one that needs nothing
      # installed. See Tree#store_dir for why they live inside `.git`.
      class FileSystemStore
        # Every lock file ends in this, which is what `all` globs for.
        SUFFIX = ".lock.md"

        # The file `flock`ed around every claim, beside the locks.
        MUTEX = ".mutex"

        # Seconds. A claim's critical section is a directory scan and one
        # write, so anything near this is somebody stuck, not somebody busy.
        MUTEX_TIMEOUT = 15

        # How often {#update} tries to rename over a lock that Windows says
        # is in use, about a second in all before it gives up.
        RENAME_ATTEMPTS = 20

        attr_reader :tree

        # @param tree [Tree] the checkout whose store directory holds the locks
        # @param sleeper [#call] waits the seconds it is given between tries,
        #   for the mutex and for a refused rename; a spec passes one that
        #   only counts
        def initialize(tree, sleeper: Kernel.method(:sleep))
          @tree = tree
          @sleeper = sleeper
        end

        # @return [String]
        def dir = tree.store_dir

        # @return [String] how a listing names this store
        def describe = dir

        # @return [String] what the tree's backend marker says for this store
        def backend = "file"

        # Every lock here. The store sits in the git common dir, so each one
        # was taken in a checkout that shares this tree's backend marker, a
        # worktree removed since included.
        #
        # @return [Array<Record>] the locks a switch of this tree's backend strands
        def bound = all

        # FNM_DOTMATCH is load-bearing. A scope like `.plans/**` slugs to a
        # filename that starts with a dot, and a plain glob skips it, so the
        # lock was written, listed nowhere, and blocked nobody. Redis matches
        # those keys either way, and a store that enumerates less than it holds
        # is worse than no store at all.
        #
        # @return [Array<Record>] every lock here, other worktrees included
        def all
          Dir.glob(File.join(dir, "*#{SUFFIX}"), File::FNM_DOTMATCH)
             .sort
             .filter_map { |path| Record.read(path) }
        end

        # Runs the block with every other process in this store shut out, so a
        # scan for conflicts and the write it justifies cannot be interleaved.
        # O_EXCL alone settles a race for one scope, but `lib/**` and
        # `lib/a1.rb` are two files, and two agents that both scanned an empty
        # store before either wrote both won.
        #
        # An exclusive flock on `.mutex` beside the locks. The kernel drops it
        # when the holder exits, crash included, so a dead agent cannot leave
        # the store wedged. A live one that stops mid-claim can, which is why
        # the wait is bounded and ends in an error rather than a hung agent.
        #
        # Not re-entrant. flock belongs to an open file, not to a process, so
        # a nested call opens a second one, waits on the first, and raises
        # once the timeout runs out.
        #
        # @yield the critical section
        # @return [Object] whatever the block returns
        # @raise [Error] when the mutex stayed held for longer than the timeout
        def synchronize
          FileUtils.mkdir_p(dir)
          # Closing the file releases the flock, and the block form closes it
          # on the way out whether the critical section returned or raised.
          File.open(mutex_path, File::RDWR | File::CREAT, 0o644) do |file|
            wait_for(file)
            yield
          end
        end

        # @param scope [Scope]
        # @return [Record, nil]
        def find(scope) = Record.read(path_for(Record.id_for(tree, scope)))

        # Atomic: two agents racing for one scope cannot both win, because only
        # one File::EXCL create succeeds.
        #
        # Written in binary mode, as {#update} writes, so a lock holds the same
        # bytes on every platform. In text mode Windows wrote CRLF, which a
        # binary read hands back, and a multi-line intent gained one more CR
        # on every rewrite.
        #
        # @param record [Record]
        # @return [Boolean] false when somebody else got there first
        def create(record)
          FileUtils.mkdir_p(dir)
          File.open(path_for(record.id), File::WRONLY | File::CREAT | File::EXCL | File::BINARY) do |file|
            file.write(record.to_markdown)
          end
          true
        rescue Errno::EEXIST
          false
        end

        # Replace a lock in place. Written beside itself and renamed, so a
        # reader never sees half a document, and so a crash mid-write leaves
        # the previous version rather than nothing.
        #
        # The temp name is unique per write, not per process: threads in one
        # process (a facade) used to share `<pid>.tmp`, and the first rename
        # left the others renaming a file that was gone.
        #
        # Never brings back a lock that is gone, as RedisStore#update does not.
        # Every write holds the mutex, so the file cannot go between this
        # check and the rename.
        #
        # Nor one past its own limit. A lapsed Redis key is gone the moment
        # it lapses, but a lapsed file stays on disk until the next sweep,
        # and `note` does not sweep: a late note reset `updated_at` and
        # revived a claim that every other session had been told was over.
        # A lock that states no limit, one a 4.x gem wrote, is left to the
        # sweep, which judges it by the reader's limit, see Ttl.unstated. Its
        # own holder can therefore still touch it past that limit if no sweep
        # ran first: accepted, for a lock that only exists during migration.
        #
        # @param record [Record]
        # @return [Boolean] false when the lock was gone or had lapsed, and
        #   nothing was written
        # @raise [Errno::EACCES] on Windows, when the lock stayed open
        #   elsewhere through every attempt in {RENAME_ATTEMPTS}
        # rubocop:disable-next Naming/PredicateMethod
        def update(record)
          path = record.path || path_for(record.id)
          return false unless File.exist?(path) && !lapsed?(path)

          temp = "#{path}.#{Process.pid}.#{SecureRandom.hex(6)}.tmp"
          File.binwrite(temp, record.to_markdown)
          replace(temp, path)
          true
        end

        # `rm_f` swallows its own failure. On Windows a delete succeeds while
        # a reader has the file open only because {Record.contents} opens it with
        # `File::SHARE_DELETE`; without it, a `release` that raced a `list`
        # reported success and left the lock behind.
        #
        # @param record [Record]
        # @return [void]
        def delete(record) = FileUtils.rm_f(record.path || path_for(record.id))

        # The file store holds one repository's locks, under its own mutex.
        #
        # @param _record [Record]
        # @return [nil] always: the caller's mutex covers every lock here
        def mutex_for(_record) = nil

        # Deletes the lock only while its file still holds the text it was
        # read with. `release-all` reads the store before it takes the mutex,
        # so a lock can be broken and retaken under the same id in between.
        # Call it holding the mutex: every write does, so nothing changes the
        # file between the comparison and the delete.
        #
        # @param record [Record] read from its file, with {Record#source}; one
        #   without a source is deleted as it stands
        # @return [Boolean] false when the file changed or went away since the read
        def delete_if_unchanged(record)
          path = record.path || path_for(record.id)
          return false unless record.source.nil? || Record.contents(path) == record.source

          File.delete(path)
          true
        rescue Errno::ENOENT
          false
        end

        # Every lock of this repository the identity holds, and nothing beyond
        # it. The store usually lives inside one repository's `.git`, but an
        # absolute `AGENT_LOCK_DIR` can be shared by several, and their locks
        # are not this repository's to release: see Tree#repository_of?.
        #
        # @param identity [Identity]
        # @return [Array<Record>]
        def held_anywhere(identity) = all.select { |record| record.held_by?(identity) && tree.repository_of?(record) }

        # @param id [String]
        # @return [String]
        def path_for(id) = File.join(dir, "#{id}#{SUFFIX}")

        # Named so that `all`'s `*.lock.md` can never match it, dot or no dot.
        #
        # @return [String]
        def mutex_path = File.join(dir, MUTEX)

        private

        # @return [#call] see {#initialize}
        attr_reader :sleeper

        # @param path [String] a lock file
        # @return [Boolean] whether the lock in it has outlived the limit it
        #   states; false for one that states none, or cannot be read
        def lapsed?(path)
          stored = Record.read(path)
          !stored&.ttl.nil? && stored.lapsed?(stored.ttl)
        end

        # `File.rename` is `MoveFileEx` on Windows, which refuses with EACCES
        # to replace a file while any other handle is open on it, whatever
        # that handle's sharing mode (only `FILE_RENAME_FLAG_POSIX_SEMANTICS`
        # lifts that, and Ruby does not pass it), and while another thread
        # is renaming over it. `list`, `check` and `mine` read lock files
        # outside the mutex, so a holder's `renew` or `note` failed whenever
        # somebody listed, and a renew that fails lets a live lock lapse.
        # Readers hold a lock for a moment, so the retry here is what gets
        # the rename through; `File::SHARE_DELETE` in {Record.contents} does not
        # help it, see there. POSIX replaces an open file without complaint,
        # so an EACCES there is a real one and is raised at once.
        #
        # @param temp [String] the new version, written beside the lock
        # @param path [String] the lock
        # @return [void]
        # @raise [Errno::EACCES] when the rename never went through; the
        #   temp file is removed first
        def replace(temp, path)
          attempts = RENAME_ATTEMPTS
          delay = 0.005
          begin
            File.rename(temp, path)
          rescue Errno::EACCES
            if Platform.current.contended_rename? && (attempts -= 1).positive?
              sleeper.call(delay * rand(1.0..2.0))
              delay = [delay * 2, 0.05].min
              retry
            end

            FileUtils.rm_f(temp)
            raise
          end
        end

        # Polls with a non-blocking flock rather than blocking on it, because
        # a blocking flock cannot be given up on: an agent stuck behind a
        # stopped `alock` would wait forever with nothing on its screen.
        #
        # @param file [File] the open mutex
        # @return [void]
        # @raise [Error] once the timeout has passed
        def wait_for(file)
          timeout = mutex_timeout
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
          delay = 0.005
          until file.flock(File::LOCK_EX | File::LOCK_NB)
            if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
              raise Error, format("timed out after %<timeout>gs waiting for %<path>s, " \
                                  "which another process claiming a lock is holding", timeout:, path: mutex_path)
            end

            # Jittered, so that processes which all lost the same round do not
            # all come back for the next one at the same instant.
            sleeper.call(delay * rand(0.5..1.0))
            delay = [delay * 2, 0.1].min
          end
        end

        # @return [Float] seconds to wait for the mutex before giving up
        # @raise [Error] when AGENT_LOCK_MUTEX_TIMEOUT is not a finite,
        #   non-negative number: `Float` accepts "Infinity" and "NaN", and
        #   either makes the deadline below unreachable, hanging the poll
        #   loop forever instead of timing out.
        def mutex_timeout
          timeout = Float(ENV.fetch("AGENT_LOCK_MUTEX_TIMEOUT", MUTEX_TIMEOUT))
          unless timeout.finite? && timeout >= 0
            raise Error, "AGENT_LOCK_MUTEX_TIMEOUT must be a finite, non-negative number, got #{timeout}"
          end

          timeout
        end
      end
    end
  end
end
