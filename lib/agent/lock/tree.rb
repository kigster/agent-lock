# frozen_string_literal: true

require "digest"
require "socket"
require_relative "error"
require_relative "scope"

module Agent
  module Lock
    # The working tree a lock is about, and where its locks are kept.
    #
    # Locks live in `<git-common-dir>/agent-locks`, which is chosen rather than
    # `~/.agent-locks` or a dotfile at the root for three reasons. Git cannot
    # track anything inside `.git`, so no repository needs a `.gitignore` line
    # and `git clean -xdf` cannot wipe the locks. Every worktree of a
    # repository resolves `--git-common-dir` to the same directory, so one
    # store serves all of them. And it dies with the checkout, instead of
    # outliving it in a home directory nobody thinks to sweep.
    #
    # Outside a repository the store falls back to `~/.agent-locks`, keyed by a
    # digest of the tree, since there is no `.git` to hide in.
    class Tree
      # What `git rev-parse --local-env-vars` lists: the variables that point
      # git at a repository other than the one around the directory it is given.
      # A git hook exports GIT_DIR and GIT_INDEX_FILE, so `alock` called from a
      # pre-commit hook, with `--dir` naming another checkout, resolved that
      # checkout's root but the hook's own git dir, and kept its locks in the
      # wrong store. Every git call here unsets them: the directory decides.
      LOCAL_GIT_ENV = %w[
        GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
        GIT_OBJECT_DIRECTORY GIT_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_GRAFT_FILE
        GIT_INDEX_FILE GIT_NO_REPLACE_OBJECTS GIT_REPLACE_REF_BASE GIT_PREFIX
        GIT_SHALLOW_FILE GIT_COMMON_DIR
      ].freeze

      # The environment every git call runs with: LOCAL_GIT_ENV unset.
      GIT_ENV = LOCAL_GIT_ENV.to_h { |name| [name, nil] }.freeze

      class << self
        # @param dir [String] anywhere inside the tree
        # @return [Tree]
        def for(dir = Dir.pwd) = new(dir)
      end

      # @return [String] absolute, symlinks resolved, so /tmp and /private/tmp
      #   cannot become two names for one tree
      attr_reader :root

      # @param dir [String] anywhere inside the tree
      # @raise [Error] when `dir` is not a directory that exists
      def initialize(dir = Dir.pwd)
        raise Error, "no such directory: #{dir}" unless File.directory?(dir)

        @dir = File.realpath(dir)
        @root = git("rev-parse", "--show-toplevel") || @dir
        @root = File.realpath(@root)
      end

      # @return [Boolean] a linked worktree rather than the original checkout
      def worktree? = !git_dir.nil? && git_dir != common_dir

      # Every checkout that shares this one's git common dir, and with it the
      # lock store and the backend marker. Just this root outside git.
      #
      # @return [Array<String>] absolute roots, symlinks resolved where they exist
      def worktree_roots
        listed = git("worktree", "list", "--porcelain").to_s.lines
                                                       .filter_map { |line| line[/\Aworktree (.+)$/, 1] }
        [root, *listed.map { |path| absolute(path) || path }].uniq
      end

      # The repository this tree is a checkout of, named the same way on every
      # machine that has one.
      #
      # The absolute path used to be the name, so `/Users/a/repo` and
      # `/Users/b/repo` were two repositories even on one shared Redis, and two
      # machines never saw each other's locks. A lock is about the repository
      # and the files in it; where the checkout sits on somebody's disk is not
      # part of that. The origin URL is preferred, normalized so that ssh and
      # https spellings agree; then the root commit, which every clone shares
      # even without a remote; and only outside git, the path.
      #
      # @return [String]
      def repo = @repo ||= origin || root_commit || root

      # Whether a lock belongs to this repository, on any branch, in any
      # checkout. A file store at a shared absolute `AGENT_LOCK_DIR` holds
      # several repositories' locks side by side, and `break` in one of them
      # destroyed another's live lock on the same relative path.
      #
      # A lock taken in this very checkout, on this machine, is always this
      # repository's, whatever it says its repository is: the name can change
      # under it, as when `origin` is added after the lock was taken, and the
      # caller's own lock was then skipped by `renew` and `release-all`. Any
      # other record is matched by the repository it names, or, naming none,
      # by the checkout it was taken in.
      #
      # @param record [Record]
      # @return [Boolean]
      def repository_of?(record)
        record.local_to?(self) || (record.repo ? record.repo == repo : record.tree == root)
      end

      # @return [String, nil] the origin remote as `host/owner/name`, nil when
      #   the checkout has no origin or is not in git
      def origin
        return @origin if defined?(@origin)

        @origin = self.class.normalize_remote(git("config", "--get", "remote.origin.url"))
      end

      # @return [String, nil] the branch checked out, nil on a detached HEAD
      #   or outside git
      def branch = defined?(@branch) ? @branch : (@branch = git("symbolic-ref", "--short", "-q", "HEAD"))

      # What two trees must share for their locks to collide: the repository
      # and the branch. Two machines on `main` are writing the same files, and
      # must see each other. Two worktrees on their own branches are not, and
      # are left alone, which is the point of making a worktree. A detached
      # HEAD has no branch to share, so it keeps to its own checkout on its
      # own host: the path alone is not enough, since two machines can clone
      # to the same path and now read one namespace.
      #
      # @return [String]
      def lock_key = self.class.lock_key(repo: repo, branch: branch, root: root, host: Socket.gethostname)

      # The repository as it should appear in a Redis key a person can read.
      #
      # A GitHub origin drops the host, so `github.com/kigster/laser-cutter`
      # is `kigster/laser-cutter`. Any other host stays in the label: stripping
      # it would let `gitlab.com/kigster/laser-cutter` wear the GitHub
      # repository's name. `*?[]` are flattened because this string is also a
      # Redis SCAN pattern, and those characters are glob syntax.
      #
      # @return [String]
      def redis_slug
        name = repo.to_s.sub(%r{\Agithub\.com/}, "")
        name = "unknown" if name.empty?
        name.gsub(%r{[^A-Za-z0-9._/-]}, "-")
      end

      # {#redis_slug}, but only when it names a repository somebody could type.
      # Without an origin the slug is a root commit or a path, which no other
      # clone is filed under by name.
      #
      # @return [String, nil] `owner/name` on GitHub, `host/owner/name`
      #   elsewhere, nil without an origin remote
      def origin_slug = origin && redis_slug

      # What a remote URL opens with, `ssh://` or `https://`, and an scp-style
      # remote (`git@host:path`) does not.
      SCHEME = %r{\A[a-z][a-z0-9+.-]*://}i

      # A URL's userinfo, once its scheme is gone: everything up to the last
      # `@` before the path. Stopping at the first `@` kept the tail of a
      # password holding an unencoded one (`me:p@ss@github.com`) in the
      # repository's name, and so in its Redis key, `alock show repo` and
      # every lock record, under a name its teammates' clones do not share.
      USERINFO = %r{\A[^/]*@}

      # The user of an scp-style remote, `git@host:path`: up to the first `@`,
      # since after the host comes the path, which may hold one of its own.
      SCP_USER = %r{\A[^@/]*@}
      private_constant :SCHEME, :USERINFO, :SCP_USER

      class << self
        # One definition, shared with Record, so that a lock read back from
        # the store is compared on exactly the terms it was written on.
        #
        # @param repo [String, nil]
        # @param branch [String, nil]
        # @param root [String]
        # @param host [String, nil] nil only for a record written before hosts
        #   were kept, which then matches by its path on this host alone
        # @return [String]
        def lock_key(repo:, branch:, root:, host:)
          return "#{repo}@#{branch}" if repo && branch

          host ? "#{host}:#{root}" : root
        end

        # `git@github.com:a/b.git`, `ssh://git@github.com:22/a/b`, and
        # `https://user@github.com/a/b.git` all come out as `github.com/a/b`,
        # and so does `https://me:p@ss@github.com/a/b`: no piece of a
        # password survives, even one holding an unencoded `@`.
        #
        # Only a URL that starts with a scheme can carry a port. In the scp
        # form, `[user@]host:path`, whatever follows the colon is the path:
        # the port used to be stripped from both, so `git@github.com:123/app`
        # lost its all-digit owner, stopped agreeing with
        # `https://github.com/123/app`, and shared one name with every other
        # numeric owner's `app` on that host.
        #
        # The whole name is lower-cased, owner and repository included. GitHub
        # and GitLab serve `Acme/App` and `acme/app` as one repository, and a
        # remote keeps the case it was cloned with: with only the host folded,
        # two clones of one repository had two lock keys, and each was told
        # it held the scope. A self-hosted server that does tell the two
        # apart now files both under one name, which errs toward refusing.
        #
        # A remote that names a directory keeps its case: see `local?`.
        #
        # @param url [String, nil]
        # @return [String, nil]
        def normalize_remote(url)
          text = url.to_s.strip
          return nil if text.empty?

          url_form = text.match?(SCHEME)
          local = local?(text)
          text = text.sub(SCHEME, "")
          text = text.sub(url_form ? USERINFO : SCP_USER, "")      # user, and any password
          text = text.sub(%r{\A([^/:]+):\d*/}, '\1/') if url_form  # port, which only a URL has
          text = text.sub(%r{\A([^/:]+):/?}, '\1/')                # scp-style host:path
          text = text.delete_suffix("/").delete_suffix(".git").delete_suffix("/")
          local ? text : text.downcase
        end

        private

        # Whether a remote names a directory rather than a repository on a
        # host: a `file://` URL, or, as git itself reads it, anything with no
        # scheme and no colon ahead of its first slash. A case-sensitive
        # filesystem keeps `/srv/git/App` and `/srv/git/app` as two
        # repositories, and folding them would file both under one name.
        #
        # @param text [String] a remote as git printed it, stripped
        # @return [Boolean]
        def local?(text) = text.match?(SCHEME) ? text.match?(/\Afile:/i) : !text.match?(%r{\A[^/]*:})
      end

      # Where the file store keeps this tree's locks: `$AGENT_LOCK_DIR` when
      # set to anything but blank, else `agent-locks` inside the git common dir
      # (shared by every worktree), else `~/.agent-locks/<digest of the root>`
      # outside git.
      # @return [String] where locks for this tree are written
      def store_dir
        configured = configured_store_dir
        return configured if configured
        return File.join(common_dir, "agent-locks") if common_dir

        File.join(Dir.home, ".agent-locks", ::Digest::SHA256.hexdigest(root)[0, 12])
      end

      # A path the user typed, read from where they stand, as a name inside
      # this tree.
      #
      # There used to be a fallback to the basename for anything outside the
      # root, so `/etc/passwd` quietly locked the tree's own `passwd`: an agent
      # was told it held something it had never asked for, and the thing it had
      # asked for stayed unguarded. Outside is now an error.
      #
      # The path is compared as typed first, then with symlinks resolved, so an
      # alias of the tree (`/tmp` for `/private/tmp`) is still inside it, while
      # an in-tree symlink that points elsewhere keeps its in-tree name, which is
      # what the lock is about. The path need not exist: an agent claims a file
      # before writing it.
      #
      # @param path [String] anything the user typed, absolute or relative
      # @return [String] that path relative to the root, "." for the root itself
      # @raise [Scope::Invalid] when the path resolves outside the tree
      def relative(path)
        absolute = File.absolute_path(path, @dir)
        inside(absolute) || inside(resolve(absolute)) ||
          raise(Scope::Invalid, "#{path} is outside the tree #{root}")
      end

      private

      # `$AGENT_LOCK_DIR`, as one directory for the whole tree.
      #
      # It used to be expanded from the working directory. A relative value
      # (`AGENT_LOCK_DIR=locks`) was then one store in `repo/` and another in
      # `repo/sub/`: two agents took the same scope and neither saw the other.
      # An empty value (`export AGENT_LOCK_DIR=`) was the working directory
      # itself, so the marker, the mutex and every lock file landed among the
      # tree's own files. A relative value is now read from the root, which is
      # the same wherever a command runs and whatever `--dir` names, and a
      # blank one is no value at all. `~` and an absolute path are not
      # relative, and mean what they always did.
      #
      # @return [String, nil] absolute, or nil when the variable is unset or blank
      def configured_store_dir
        value = ENV.fetch("AGENT_LOCK_DIR", "")
        File.expand_path(value, root) unless value.strip.empty?
      end

      # The prefix test that `delete_prefix` alone got wrong: `/repo-other`
      # starts with `/repo`, so the root is matched only whole or up to a slash.
      #
      # @param absolute [String]
      # @return [String, nil] relative to the root, or nil when outside it
      def inside(absolute)
        return "." if absolute == root

        prefix = root.end_with?("/") ? root : "#{root}/"
        absolute.delete_prefix(prefix) if absolute.start_with?(prefix)
      end

      # Symlinks resolved in the deepest part of the path that exists, with the
      # rest appended, since `File.realpath` refuses a file not yet written.
      #
      # @param absolute [String]
      # @return [String]
      def resolve(absolute)
        head = absolute
        tail = []
        until File.exist?(head)
          tail.unshift(File.basename(head))
          head = File.dirname(head)
        end
        File.join(File.realpath(head), *tail)
      rescue SystemCallError
        absolute
      end

      # A merged-in history can bring more than one root commit. Any fixed
      # pick will do, since every clone sees the same set, so the lexically
      # first. Nil in a repository with no commits yet.
      #
      # @return [String, nil]
      def root_commit = git("rev-list", "--max-parents=0", "HEAD")&.split("\n")&.min

      # @return [String, nil] this checkout's own git dir, absolute; nil outside git
      def git_dir = @git_dir ||= absolute(git("rev-parse", "--git-dir"))

      # @return [String, nil] the git dir every worktree shares, absolute; nil outside git
      def common_dir = @common_dir ||= absolute(git("rev-parse", "--git-common-dir"))

      # @param dir [String, nil] as git printed it, possibly relative to @dir
      # @return [String, nil] absolute with symlinks resolved, or nil when it does not exist
      def absolute(dir)
        return nil if dir.nil?

        File.realpath(File.absolute_path(dir, @dir))
      rescue Errno::ENOENT
        nil
      end

      # @param args [Array<String>] arguments to `git -C <dir>`
      # @return [String, nil] stripped output, or nil when empty or git failed to run
      def git(*args)
        out = IO.popen(GIT_ENV, ["git", "-C", @dir, *args], err: File::NULL, &:read).to_s.strip
        out.empty? ? nil : out
      rescue SystemCallError
        nil
      end
    end
  end
end
