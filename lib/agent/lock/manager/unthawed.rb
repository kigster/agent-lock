# frozen_string_literal: true

require_relative "../freeze"
require_relative "../grammar"
require_relative "../text"

module Agent
  module Lock
    class Manager
      # A lock `release-all` deleted but whose frozen files it could not
      # thaw: they stay `uchg`, and the record that listed them is gone, so
      # this is the last place that says which they are and where.
      #
      # Returned in {Result#unthawed} rather than written to STDERR from
      # here: a Ruby caller of `release_all` got raw STDERR it could not
      # catch, which `$VERBOSE = nil` silenced altogether. The CLI prints
      # {#to_s} on its own STDERR, with the rest of its warnings.
      #
      # @!attribute [r] record
      #   @return [Record] the lock as it was deleted
      # @!attribute [r] paths
      #   @return [Array<String>] the files still frozen, relative to {#tree}
      Unthawed = Data.define(:record, :paths) do
        # @return [String, nil] the absolute root of the checkout the lock
        #   was taken in, where {#paths} are; nil when the record names none
        def tree = record.tree

        # On Redis `release-all` reaches every repository in that Redis, on
        # any machine, and a checkout's path alone does not say which
        # machine to run `chflags` on.
        #
        # Asks the platform for this machine's id, the first time anything
        # does: call it outside the store's mutex, as the CLI does.
        #
        # @return [String, nil] the host that took the lock, when it is not
        #   this machine; nil when it is, or when the record names none
        def host
          name = record.host.to_s
          name unless name.strip.empty? || record.same_host?
        end

        # Whether the files are too many for one command line to be worth
        # pasting: more than one `chflags` call of {Freeze::BATCH} takes.
        #
        # @return [Boolean]
        def wide? = paths.size > Freeze::BATCH

        # What `alock release-all` prints: the scope, how many files, the
        # checkout (and the host, when it is another machine) and the
        # command that clears them there. Every field read from the store
        # goes through {Text}, since any host sharing it may have written it.
        #
        # The command names each file, never the checkout's root with `-R`:
        # other locks taken there with `--enforce` may still list files
        # under it as frozen, and clearing those would leave each of them
        # claiming a protection it no longer has. Frozen paths are always
        # files (see Freeze.matches), so `-R` buys nothing.
        #
        # Past {Freeze::BATCH} files one line would be too long to paste, so
        # the command is a heredoc for `xargs`, which splits the files
        # across as many `chflags` calls as the system needs. The block,
        # from `cd` to the closing `PATHS`, pastes as one command: the
        # quoted delimiter keeps the shell from expanding anything in it,
        # and every file is {Text.quoted}, so each line starts with `'` and
        # none can close the heredoc early or run as a command of its own.
        # {Text.printable} has already turned a newline in a name into
        # `\x0a`, so each file is one line.
        #
        # @return [String] one line, or, when {#wide?}, that line and then
        #   the command, one file per line, and `PATHS`
        def to_s
          head = "released #{Text.printable(record.scope)}, " \
                 "but could not thaw #{Grammar.counted(paths.size, "file")} #{where}"
          return "#{head}: clear them#{there} with `#{cd} && chflags nouchg #{named}`" unless wide?

          ["#{head}: clear them#{there} with this command, from `cd` to the line #{delimiter}", *heredoc].join("\n")
        end

        private

        # @return [String] `in <tree>`, or a checkout the record does not
        #   name, then ` on host <host>` when it is another machine
        def where
          place = tree.nil? ? "in a checkout the lock does not name" : "in #{Text.printable(tree)}"
          host ? "#{place} on host #{Text.printable(host)}" : place
        end

        # @return [String] each file as one shell argument, on one line
        def named = paths.map { Text.shell(it) }.join(" ")

        # @return [Array<String>] the `xargs` command, each file
        #   {Text.quoted} on a line of its own, and the closing {#delimiter}
        def heredoc = ["#{cd} && xargs chflags nouchg <<'#{delimiter}'", *paths.map { Text.quoted(it) }, delimiter]

        # Closes the heredoc {#to_s} prints past {Freeze::BATCH} files. A
        # bare word, and no file line can equal it: each starts with `'`.
        #
        # @return [String]
        def delimiter = "PATHS"

        # @return [String] ` on that host`, or nothing on this machine
        def there = host ? " on that host" : ""

        # @return [String] `cd` into the checkout, or into a placeholder
        #   for one the record does not name
        def cd = "cd #{tree.nil? ? "<checkout>" : Text.shell(tree)}"
      end
    end
  end
end
