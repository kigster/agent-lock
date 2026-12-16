# frozen_string_literal: true

require_relative "../freeze"

module Agent
  module Lock
    class Manager
      # Thawing what a lock froze, in the checkout that froze it.
      #
      # A frozen path is relative to the root of the checkout the lock was
      # taken in, which need not be the checkout of the command giving the
      # lock up: a reap, a parent's `release-all`, a `resume` and
      # `switch-backend --discard-locks` all reach locks taken in another
      # worktree. Thawing only in the checkout at hand deleted such a lock and
      # left its files `uchg`, with the list of them gone in the record, so
      # that neither `release` nor `break` could find anything to thaw. The
      # thaw goes to the root the record names instead.
      #
      # Only where that root is provably the very directory the lock was
      # taken in (see Record#files_in?), never on a guess. Files on another
      # filesystem cannot be reached from here, and their list must not be
      # applied to this one: the same relative path here is a different
      # file, which may be frozen under a lock of its own.
      module Thaw
        # The root a record names, exactly as it was written, answering the
        # one thing {Freeze} asks of a tree. Deliberately not a {Tree}, which
        # asks git where its root is: that raises for a worktree removed
        # since, runs a subprocess inside the store's mutex, and resolves a
        # directory that is no longer a checkout to the repository around it,
        # whose files of the same relative name are not the frozen ones.
        #
        # @!attribute [r] root
        #   @return [String] absolute
        Checkout = Data.define(:root)

        module_function

        # Best effort, as {Freeze.clear} is. A worktree removed since has
        # nothing left to thaw, `rm -rf` being unable to remove a frozen file,
        # and so is no reason to keep its lock. One moved since is not found:
        # the record names only where it was.
        #
        # @param record [Record]
        # @return [Array<String>] the paths still frozen because their files
        #   are not here: all of them, or none
        def call(record)
          home = home_of(record)
          return record.frozen_paths unless home

          Freeze.clear(record.frozen_paths, tree: home)
          []
        end

        # Being local to the checkout it names is what a record whose files
        # are here is, wherever the command asking runs.
        #
        # @param record [Record]
        # @return [Checkout, nil] where its files are; nil when they are on
        #   another filesystem, when that cannot be told, or the record names
        #   no checkout
        def home_of(record)
          return nil if record.tree.nil?

          home = Checkout.new(root: record.tree)
          home if record.files_in?(home)
        end
      end
    end
  end
end
