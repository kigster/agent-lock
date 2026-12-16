# frozen_string_literal: true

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
        def host = record.same_host? ? nil : record.host

        # The line `alock release-all` prints: the scope, the files, the
        # checkout (and the host, when it is another machine) and the
        # command that clears them there. Every field read from the store
        # goes through {Text}, since any host sharing it may have written it.
        #
        # @return [String]
        def to_s
          "released #{Text.printable(record.scope)}, but could not thaw " \
            "#{paths.map { Text.printable(it) }.join(", ")} #{where}: #{remedy}"
        end

        private

        # @return [String] `in <tree>`, `in <tree> on host <host>`, or a
        #   checkout the record does not name
        def where
          return "in a checkout the lock does not name" if tree.nil?

          ["in #{Text.printable(tree)}", ("on host #{Text.printable(host)}" if host)].compact.join(" ")
        end

        # @return [String] the `chflags` that clears them, and where to run it
        def remedy
          dir = tree.nil? ? "<dir>" : Text.shell(tree)
          "clear them#{" on that host" if host} with `chflags -R nouchg #{dir}`"
        end
      end
    end
  end
end
