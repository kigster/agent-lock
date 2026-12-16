# frozen_string_literal: true

require_relative "locality"
require_relative "process_info"
require_relative "scope"
require_relative "tree"
require_relative "ttl"

require "yaml"
require "time"
require "digest"
require "socket"

module Agent
  module Lock
    # One lock, on disk.
    #
    # A markdown file with YAML front matter, rather than plain YAML, because
    # the interesting half of a lock is the sentence saying what the holder is
    # doing. An agent that finds a file locked can read that and decide whether
    # to wait or to work elsewhere; "occupied" tells it nothing. A human
    # opening the file in an editor sees the same thing.
    #
    #     ---
    #     agent_id: claude-9feca100
    #     scope: workflow/**
    #     pid: 69232
    #     ---
    #     Rewriting the installer's filter pair.
    class Record
      # The front-matter keys, in the order they are written. Each one is
      # also a reader on the record.
      FIELDS = %i[id agent_id parent_agent_id scope tree tree_id repo branch worktree pid started started_at host
                  machine boot_session created_at updated_at ttl status frozen_paths].freeze

      # The status of a live claim.
      ACTIVE = "active"

      # The status of a lock whose holder died with notes in it: it blocks
      # nobody, but is kept until somebody resumes or breaks it.
      ORPHANED = "orphaned"

      # What fences the YAML front matter off from the body.
      SEPARATOR = "---"

      # Seconds by which two machines sharing a store may disagree about the
      # time, allowed before one reaps a lock the other wrote. See {#lapsed?}.
      CLOCK_SKEW = 30

      # The heading `note` appends under.
      NOTES_HEADING = "## Progress"

      # What `note` leaves in the body: the heading on a line of its own and,
      # straight under it, an entry that opens with the time it was written.
      # Finding this, not the heading's words, is what makes a dead holder's
      # lock worth orphaning rather than deleting: an intent that mentioned
      # `## Progress` used to pass for notes, and the lock of a holder that
      # wrote none was kept as interrupted work until somebody broke it.
      NOTES_SECTION = /^#{Regexp.escape(NOTES_HEADING)}\n- \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ(?: |$)/

      # A line of an intent that is the heading and nothing else, give or
      # take the whitespace around it. Matches the empty spot in front of
      # the `##`, which is where {.escape_heading} puts its backslash.
      HEADING_LINE = /^[ \t]*\K(?=#{Regexp.escape(NOTES_HEADING)}[ \t\r]*$)/

      # @!attribute [r] id
      #   @return [String] `<scope slug>-<digest>`, the same on every clone of a branch
      # @!attribute [r] agent_id
      #   @return [String] who holds it, see {Identity#id}
      # @!attribute [r] parent_agent_id
      #   @return [String, nil] the session that spawned the holder, if any
      # @!attribute [r] scope
      #   @return [String] the normalized glob, relative to the tree root
      # @!attribute [r] tree
      #   @return [String] the absolute root of the checkout that took it
      # @!attribute [r] tree_id
      #   @return [String, nil] that root's directory, as the kernel knows it, see {Locality};
      #     nil when it could not be read, which leaves the lock local nowhere
      # @!attribute [r] repo
      #   @return [String, nil] the repository it was taken in, see {Tree#repo}
      # @!attribute [r] branch
      #   @return [String, nil] the branch it was taken on; nil on a detached HEAD
      # @!attribute [r] worktree
      #   @return [Boolean] whether the checkout was a linked worktree
      # @!attribute [r] pid
      #   @return [Integer, nil] the holder's session process, used to reap it
      # @!attribute [r] started
      #   @return [String, nil] where a 4.0.0 gem kept that process's start time, as `ps` printed
      #     it in the holder's own time zone and locale. Read, and no longer written: a 4.0.0 gem
      #     reading a lock without it goes by the pid alone, and so never reaps a live holder
      # @!attribute [r] started_at
      #   @return [String, nil] that process's start time, ISO 8601 and UTC, so a recycled pid
      #     is not mistaken for it
      # @!attribute [r] host
      #   @return [String, nil] the name of the machine the holder runs on, for people to read;
      #     cloned machines share one, so nothing is decided by it
      # @!attribute [r] machine
      #   @return [String, nil] that machine, the same across reboots, see Platform::Posix#machine
      # @!attribute [r] boot_session
      #   @return [String, nil] the process table its pid can be asked in, see
      #     Platform::Posix#boot_session
      # @!attribute [r] created_at
      #   @return [String] ISO 8601, UTC
      # @!attribute [r] updated_at
      #   @return [String, nil] ISO 8601, UTC, the holder's last touch: a note, a renew, a
      #     second acquire of the same scope, or a resume
      # @!attribute [r] ttl
      #   @return [Integer, nil] seconds the lock lives after its last touch; nil in a lock an
      #     older gem wrote, which lives as long as the reader's own limit, see {Ttl}
      # @!attribute [r] status
      #   @return [String] {ACTIVE} or {ORPHANED}
      # @!attribute [r] frozen_paths
      #   @return [Array<String>] files `--enforce` froze, so a release can thaw them
      FIELDS.each { |field| attr_reader(field) }

      # @return [String] the body: what the holder is doing, then its notes
      attr_reader :intent

      # @return [String, nil] the file it was read from; nil outside the file store
      attr_reader :path

      # @return [String, nil] the Redis key it was read from; nil outside the Redis store
      attr_reader :key

      # @return [String, nil] the text this was parsed from, as its file or
      #   Redis key held it, so a delete can be made conditional on it
      #   (`delete_if_unchanged` on either store); nil for a record built
      #   here, and for any changed copy of one read
      attr_reader :source

      class << self
        # @param scope [Scope]
        # @param tree [Tree]
        # @param identity [Identity]
        # @param intent [String]
        # @param ttl [Integer] seconds it lives after its last touch, see {Ttl}
        # @return [Record]
        def build(scope:, tree:, identity:, intent:, ttl: Ttl::DEFAULT)
          evidence = identity.evidence
          new(
            id: id_for(tree, scope), agent_id: identity.id, parent_agent_id: identity.parent_id,
            scope: scope.to_s, **checkout(tree),
            pid: evidence[:pid], started_at: evidence[:started_at], host: evidence[:host],
            machine: evidence[:machine], boot_session: evidence[:boot_session],
            created_at: Time.now.utc.iso8601, ttl: ttl, status: ACTIVE, frozen_paths: [],
            intent: escape_heading(intent)
          )
        end

        # Where a lock is taken: the checkout's path, its directory as the
        # kernel knows it (see {Locality}), and what git says about it.
        #
        # @param tree [Tree]
        # @return [Hash{Symbol => Object}] fields for {#initialize}
        def checkout(tree)
          { tree: tree.root, tree_id: Locality.of(tree.root), repo: tree.repo, branch: tree.branch,
            worktree: tree.worktree? }
        end

        # An intent that cannot pass for notes. The body is one markdown
        # text, the intent and then the notes, so an intent that pasted a
        # notes section (the output of `alock show`, say) read as notes
        # nobody wrote. A line that is the heading gets markdown's own
        # escape, `\## Progress`: the words stay readable and stop being a
        # heading, here and in a renderer.
        #
        # Stripped first because every store strips the body, which would
        # otherwise uncover a heading behind leading whitespace only after
        # this had looked.
        #
        # @param intent [String, nil] as the caller gave it
        # @return [String]
        def escape_heading(intent) = intent.to_s.strip.gsub(HEADING_LINE) { "\\" }

        # Derived from the tree's lock key and the scope so that a second run
        # looking for the same lock finds it without reading every file in the
        # store, and so that two checkouts of one branch, on any machine, are
        # after the same id and cannot both win it.
        #
        # @param tree [Tree]
        # @param scope [Scope]
        # @return [String]
        def id_for(tree, scope)
          digest = Digest::SHA256.hexdigest("#{tree.lock_key}\0#{scope}")[0, 8]
          "#{scope.slug}-#{digest}"
        end

        # An EACCES is not rescued: nil reads as "no lock", and `check` would
        # report a held scope as free. A failed read fails loudly instead.
        #
        # @param path [String]
        # @return [Record, nil] nil for a file this gem did not write
        def read(path)
          parse(contents(path), path: path)
        rescue Errno::ENOENT, Errno::EISDIR
          nil
        end

        # A lock file's text, opened with `File::SHARE_DELETE` (0 on POSIX).
        # On Windows a handle opened without it makes a delete of the file
        # fail, and FileSystemStore#delete swallows that failure, so a
        # `release` that raced this read reported success and left the lock
        # behind. It does not let a rename replace the file: Windows refuses
        # that while any handle is open, and FileSystemStore#update waits it
        # out instead.
        #
        # In binary mode, because Ruby on Windows passes the share flags to
        # `CreateFileW` only for a binary open; a text-mode open goes through
        # `_wopen`, which takes none, and the flag was silently dropped. The
        # store writes in binary mode too, so there is no CRLF to translate.
        #
        # @param path [String]
        # @return [String] UTF-8
        # @raise [Errno::ENOENT, Errno::EISDIR] when there is no such file
        def contents(path) = File.read(path, mode: "rb:UTF-8", flags: File::SHARE_DELETE)

        # A lock any version of this gem wrote: one that predates a field
        # reads it as nil, and is still matched by its holder.
        #
        # @param text [String] a lock document, from a file or from Redis
        # @param path [String, nil] the file it was read from, for the file store
        # @param key [String, nil] the Redis key it was read from, for the Redis store
        # @return [Record, nil]
        def parse(text, path: nil, key: nil)
          _, front, body = text.to_s.split(/^#{SEPARATOR}\s*$/, 3)
          data = YAML.safe_load(front.to_s, permitted_classes: [], aliases: false)
          return nil unless data.is_a?(Hash)

          fields = data.transform_keys(&:to_sym).slice(*FIELDS)
          new(**fields, intent: body.to_s.strip, path: path, key: key, source: text)
        rescue Psych::Exception, ArgumentError
          nil
        end
      end

      # @param intent [String] the body: what the holder is doing, plus its notes
      # @param path [String, nil] the file it was read from, for the file store
      # @param key [String, nil] the Redis key it was read from, for the Redis store
      # @param source [String, nil] the text `key` held when it was read
      # @param fields [Hash{Symbol => Object}] any of {FIELDS}
      def initialize(intent: "", path: nil, key: nil, source: nil, **fields)
        FIELDS.each { |field| instance_variable_set(:"@#{field}", fields[field]) }
        @frozen_paths = Array(@frozen_paths)
        @ttl = Integer(@ttl, exception: false) unless @ttl.nil?
        @intent = intent.to_s
        @path = path
        @key = key
        @source = source
      end

      # A copy no longer reads as the text it came from, so it carries no
      # {#source} unless one is given.
      #
      # @param intent [String] the body, unchanged unless given
      # @param key [String, nil] the Redis key, unchanged unless given
      # @param source [String, nil] the text `key` held when it was read
      # @param changes [Hash] fields to replace
      # @return [Record] a copy, since a record on disk is not edited in place
      def with(intent: self.intent, key: self.key, source: nil, **changes)
        fields = FIELDS.to_h { |field| [field, public_send(field)] }
        self.class.new(**fields, **changes, intent: intent, path: path, key: key, source: source)
      end

      # This lock, touched by its holder now: its clock starts over.
      #
      # @param ttl [Integer] seconds it lives from now
      # @return [Record]
      def touched(ttl:) = with(updated_at: Time.now.utc.iso8601, ttl: ttl)

      # @return [String] the file's whole content
      def to_markdown
        front = FIELDS.to_h { |field| [field.to_s, public_send(field)] }.compact
        "#{YAML.dump(front)}#{SEPARATOR}\n\n#{intent.strip}\n"
      end

      # This orphan as a live claim again, held by `identity` on the branch
      # `tree` is on now, which need not be the one it was taken on. Its id
      # follows the branch, so the caller has to write it under the new id.
      #
      # @param tree [Tree]
      # @param scope [Scope]
      # @param identity [Identity]
      # @param ttl [Integer] seconds the resumed claim lives after its last touch
      # @return [Record]
      def resumed(tree:, scope:, identity:, ttl:)
        evidence = identity.evidence
        with(
          id: self.class.id_for(tree, scope), scope: scope.to_s, **self.class.checkout(tree),
          status: ACTIVE, updated_at: Time.now.utc.iso8601,
          ttl: ttl, key: nil,
          agent_id: identity.id, parent_agent_id: identity.parent_id,
          pid: evidence[:pid], started: nil, started_at: evidence[:started_at], host: evidence[:host],
          machine: evidence[:machine], boot_session: evidence[:boot_session]
        )
      end

      # @return [Boolean] the holder is gone, but the work it recorded is not
      def orphaned? = status == ORPHANED

      # @return [Boolean] a claim anybody has to respect. An orphaned lock is a
      #   message left for whoever comes next, not a claim, so it blocks nobody.
      def active? = !orphaned?

      # What the holder has written down since taking the lock.
      #
      # A lock outlives a reboot; the session that took it does not. Notes are
      # kept in the lock itself, with the same lifespan, so that coming back to
      # a tree after a crash is reading one file rather than guessing.
      #
      # @param text [String]
      # @return [Record] a copy carrying the note
      def note(text)
        body = notes? ? intent : "#{intent}\n\n#{NOTES_HEADING}"
        with(intent: "#{body}\n- #{Time.now.utc.iso8601} #{text.strip}", updated_at: Time.now.utc.iso8601)
      end

      # Whether {#note} ever wrote in this lock. Asked of {NOTES_SECTION},
      # the shape `note` writes, rather than of the heading's words, which
      # an intent can hold without a note under them.
      #
      # @return [Boolean] whether anything worth keeping was written down
      def notes? = intent.match?(NOTES_SECTION)

      # @return [Scope]
      def scope_object = @scope_object ||= Scope.new(scope)

      # @return [String] see Tree#lock_key. A record written before `repo` and
      #   `branch` were kept has neither, and so falls back to its path on the
      #   host that wrote it, which no other host's key can equal.
      def lock_key = Tree.lock_key(repo: repo, branch: branch, root: tree, host: host)

      # Whether this lock is about the files a tree holds: the same repository
      # on the same branch, from anywhere, or this very checkout, whatever
      # branch it was taken on, since switching branches does not make the
      # files on disk somebody else's.
      #
      # @param checkout [Tree]
      # @return [Boolean]
      def about?(checkout) = lock_key == checkout.lock_key || local_to?(checkout)

      # Whether this lock was taken in this very checkout, for blocking and
      # ownership: the same directory on the same filesystem, from whichever
      # namespace or container, see {Locality}. Where that cannot be told,
      # the same path on the same host, which errs toward blocking: a
      # checkout that switched branch must still be held by its own lock on
      # a platform that cannot read a boot id.
      #
      # @param checkout [Tree, #root]
      # @return [Boolean]
      def local_to?(checkout) = located_at?(checkout.root)

      # Whether this lock was taken in one of these checkouts, which is
      # {#local_to?} for every worktree of a repository at once.
      #
      # @param roots [Array<String>] see Tree#worktree_roots
      # @return [Boolean]
      def taken_in?(roots) = roots.any? { |root| located_at?(root) }

      # Whether this lock was provably taken in this very checkout, with no
      # guess behind the answer. Only then do its frozen paths name files
      # here: the same relative path in another checkout, or at the same
      # path on another filesystem, is a different file, which may be frozen
      # under a lock of its own.
      #
      # @param checkout [Tree, #root]
      # @return [Boolean]
      def files_in?(checkout) = Locality.judge(self, checkout.root) == true

      # Whether the machine that took this lock is this one: the machine id
      # when both sides have one, else the host name. The fallback where the
      # directory cannot be compared, and what tells a person whether the
      # checkout a lock names is on this machine or on another.
      #
      # @return [Boolean]
      def same_host?
        here = Platform.current.machine
        return machine == here if present?(machine) && present?(here)

        host == Socket.gethostname
      end

      # Two different questions, deliberately not one.
      #
      # Ownership answers "may I release this, write notes in it, and does
      # `mine` list it": yes for my own locks and my sub-agents', never for my
      # parent's. A session cleaning up after itself has to be able to take
      # its children's locks with it, or a crashed sub-agent's claim outlives
      # everybody. The reverse is how a child's `release-all` used to drop the
      # umbrella its parent had just fanned out under.
      #
      # @param identity [Identity]
      # @return [Boolean]
      def held_by?(identity) = mine?(identity) || descendant_of?(identity)

      # Blocking answers "may I claim an overlapping scope": everything except
      # my own lock and my parent's. The one that matters is the sibling: two
      # sub-agents of one session, let loose in the same tree, are exactly the
      # pair this gem exists to keep apart, and treating the whole family as
      # one holder would let them write over each other freely.
      #
      # A child's lock blocks its parent too. The parent handed that scope out;
      # taking it back while the child is still in there is the same collision
      # from the other direction.
      #
      # @param identity [Identity]
      # @return [Boolean]
      def blocks?(identity) = !(mine?(identity) || ancestor_of?(identity))

      # Whether this session signed the lock itself: not a sub-agent of it,
      # not its parent. Only those are what `renew` touches, so a parent's
      # heartbeat cannot keep a stuck child's lock alive.
      #
      # @param identity [Identity]
      # @return [Boolean]
      def signed_by?(identity) = mine?(identity)

      # @return [Boolean] the holder's process is still running, or nobody
      #   here can tell: only a holder in this process table can be asked
      def alive? = !gone?

      # Whether the holder provably no longer runs. Two things prove it: its
      # pid, asked in the same process table, is dead or now belongs to a
      # process that started at another time; or the machine its pid ran on
      # has rebooted since, which is this machine with a new boot session.
      # A lock with no pid (a `session_name:` session) is tied to no process
      # and survives a reboot: only its time limit ends it.
      # Anything else, a node identity this machine cannot read, a lock an
      # older gem wrote without one, another machine, is not proof, and
      # leaves the lock to its time limit.
      #
      # @param platform [Platform::Posix, Platform::Unknown]
      # @return [Boolean]
      def gone?(platform = Platform.current)
        case node(platform)
        when :rebooted then !pid.nil?
        when :same_boot then !pid.nil? && ProcessInfo.alive?(pid, started_at:, started:) == false
        else false
        end
      end

      # Where the holder ran, seen from here.
      #
      # @param platform [Platform::Posix, Platform::Unknown]
      # @return [Symbol] :same_boot when its pid can be asked in this process
      #   table, :rebooted when this machine has booted again since, or
      #   :other, which also covers any value missing on either side
      def node(platform = Platform.current)
        here_boot = platform.boot_session
        return :same_boot if present?(boot_session) && boot_session == here_boot

        here_machine = platform.machine
        if present?(machine) && machine == here_machine && present?(boot_session) && present?(here_boot)
          return :rebooted
        end

        :other
      end

      # Whether the claim is void, so reaping it takes nothing from anybody.
      #
      # Every lock has a time limit, its {#ttl}, counted from the holder's
      # last touch rather than from when it was taken: acquiring the scope
      # again, `note` and `renew` each start the clock over. A session
      # hours into a refactor keeps its lock by touching it; one that went
      # quiet past the limit loses it, on any host, live process or not. A
      # holder that never exits (a daemon running every agent session)
      # used to keep its locks forever, because only "is the pid alive"
      # counted on its own host.
      #
      # A holder that provably no longer runs ends its claim early, see
      # {#gone?}. A live one never extends it. An orphan has no holder left
      # to ask: only its limit counts, from the moment it was orphaned.
      #
      # @param fallback [Integer] the limit, in seconds, of a lock an older
      #   gem wrote without one
      # @return [Boolean]
      def expired?(fallback) = lapsed?(fallback) || (active? && gone?)

      # Whether the holder has not touched the lock for its whole limit.
      #
      # Every lock is given {CLOCK_SKEW} on top. Its timestamp is the clock
      # of whichever machine last touched it, which is not always the
      # machine it names: the same session can renew it from another node.
      # A reader whose clock runs ahead of that one's would otherwise reap a
      # live lock early. A Redis key needs no such margin, since its TTL is a
      # duration the server counts on its own clock.
      #
      # @param fallback [Integer] seconds, for a lock that states no {#ttl}
      # @return [Boolean]
      def lapsed?(fallback) = untouched_for?(lifetime(fallback) + CLOCK_SKEW)

      # @param fallback [Integer] seconds, for a lock that states no {#ttl}
      # @return [Integer] seconds the lock lives after its last touch
      def lifetime(fallback) = ttl || fallback

      # @param fallback [Integer] seconds, for a lock that states no {#ttl}
      # @return [Time, nil] when it lapses unless touched; nil without a readable timestamp
      def expires_at(fallback)
        touched = touched_at
        touched && (touched + lifetime(fallback))
      end

      # What a Redis key holding this lock should expire in, so the key
      # disappears on its own when the lock lapses, whether or not anybody
      # runs `alock` again.
      #
      # @param fallback [Integer] seconds, for a lock that states no {#ttl}
      # @return [Integer] whole seconds, at least 1
      def seconds_left(fallback)
        expiry = expires_at(fallback)
        return lifetime(fallback) if expiry.nil?

        [(expiry - Time.now.utc).ceil, 1].max
      end

      # A claim still standing, whose holder has not touched it in longer than
      # anybody should need. Reported, never acted on: the holder may be alive
      # and simply slow, so breaking it is a decision somebody announces.
      #
      # @param minutes [Integer]
      # @return [Boolean]
      def stale?(minutes) = active? && untouched_for?(minutes * 60)

      # @return [String] one line, for a listing
      def summary
        where = worktree ? "#{tree} (worktree)" : tree
        "#{scope}\t#{agent_id}\t#{created_at}\t#{where}"
      end

      private

      # @param identity [Identity]
      # @return [Boolean]
      def mine?(identity) = agent_id == identity.id

      # The lock belongs to the session that spawned this one.
      #
      # @param identity [Identity]
      # @return [Boolean]
      def ancestor_of?(identity) = !identity.parent_id.nil? && agent_id == identity.parent_id

      # The lock belongs to a sub-agent this session spawned.
      #
      # @param identity [Identity]
      # @return [Boolean]
      def descendant_of?(identity) = !parent_agent_id.nil? && parent_agent_id == identity.id

      # @param root [String]
      # @return [Boolean] {Locality}'s answer, or {#same_host?} at the same path
      #   when it cannot tell
      def located_at?(root)
        answer = Locality.judge(self, root)
        answer.nil? ? tree == root && same_host? : answer
      end

      # @param value [String, nil]
      # @return [Boolean]
      def present?(value) = !value.to_s.strip.empty?

      # A lock with no readable timestamp is left alone rather than guessed
      # at: reaping on a parse error would delete live claims. In Redis its
      # key still expires, see {#seconds_left}.
      #
      # @param seconds [Integer]
      # @return [Boolean]
      def untouched_for?(seconds)
        touched = touched_at
        !touched.nil? && Time.now.utc - touched > seconds
      end

      # @return [Time, nil] the holder's last touch, or nil when unreadable
      def touched_at
        stamp = updated_at || created_at
        stamp && Time.parse(stamp.to_s)
      rescue ArgumentError
        nil
      end
    end
  end
end
