# frozen_string_literal: true

require_relative "../record"

module Agent
  module Lock
    class Manager
      # Which stored lock a path names. One path can be stored under two scopes,
      # see {Scope#twin}, and a lock can have been taken on another branch, so
      # the id alone does not always find it.
      class Lookup
        # @param tree [Tree]
        # @param store [Store::FileSystemStore, Store::RedisStore]
        def initialize(tree, store)
          @tree = tree
          @store = store
        end

        # The lock this tree holds on a scope. Looked up by id first, which is
        # the whole point of the id, and then by scope among this checkout's own,
        # because the id carries the branch: a session that switched branches
        # after claiming would otherwise be told its own lock was not there, and
        # could neither release nor resume it.
        #
        # Both can exist at once: this checkout's lock from `main`, and another
        # checkout's lock on the same scope on the branch this one has since
        # switched to. `prefer` picks which one a command is after, so `release`
        # finds the lock it owns rather than refusing on somebody else's.
        #
        # The scan also takes a lock on this scope spelled in another case,
        # which the id, made from the spelling, cannot find. `acquire` and
        # `check` answer for `readme.md` with the lock on `README.md`, so
        # `release` and `note` have to reach that lock by the same name.
        #
        # Both look under the scope's twin as well, for a path that became a
        # directory, or stopped being one, after it was claimed. `release` and
        # `break` said such a lock was not there while `check` reported it held.
        # Both ids come before any scan, which also finds other branches' locks:
        # `break` took the notes of one of those instead of this branch's lock.
        #
        # @param scope [Scope]
        # @param prefer [Proc, nil] the record wanted when there is a choice
        # @return [Record, nil]
        def locate(scope, prefer: nil)
          stored = store.all
          scanned = scopes(scope).flat_map { |each| stored.select { spelling_of?(each, it) } }
          found = [*by_id(scope), *scanned].uniq(&:id)
          (prefer && found.find(&prefer)) || found.first
        end

        # What `break` breaks: this branch's lock on the path, or else every
        # lock on it on any branch, for the caller to refuse when there are
        # several. A named branch skips straight to that branch's.
        #
        # @param scope [Scope]
        # @param branch [String, nil]
        # @return [Array<Record>]
        def target(scope, branch: nil)
          here = branch.nil? ? locate(scope) : nil
          here ? [here] : anywhere(scope, branch:)
        end

        # The locks on the path on any branch of this repository, every one
        # `list` shows: what `break` falls back to when this branch has none.
        # A lock taken on another branch, in a worktree removed since, is
        # listed and would otherwise answer NOT LOCKED to everything.
        #
        # @param scope [Scope]
        # @param branch [String, nil] only the locks taken on this branch
        # @return [Array<Record>]
        def anywhere(scope, branch: nil)
          wanted = scopes(scope)
          store.all.select { |record| ours?(record) && wanted.any? { record.scope_object.same_as?(it) } }
               .select { |record| branch.nil? || record.branch == branch }
               .uniq { [it.id, it.lock_key] }
        end

        # The interrupted work on the path on this branch, whichever case its
        # path was typed in, and under the scope's twin as well. This branch
        # only: work interrupted on another branch is that branch's to resume.
        #
        # @param scope [Scope]
        # @param stored [Array<Record>] the store, when the caller has read it already
        # @return [Record, nil]
        def orphan_on_branch(scope, stored = store.all)
          scopes(scope).filter_map { |each| stored.find { it.id == Record.id_for(tree, each) } }.find(&:orphaned?) ||
            stored.find do |record|
              record.orphaned? && record.lock_key == tree.lock_key &&
                scopes(scope).any? { record.scope_object.same_as?(it) }
            end
        end

        # @param record [Record]
        # @return [Boolean] whether it belongs to this repository, see Tree#repository_of?
        def ours?(record) = tree.repository_of?(record)

        # The interrupted work `resume` takes back. First the very orphan an
        # `acquire` of the path reports, this branch's, in whatever case it
        # was typed; only then one this checkout left on another branch. The
        # two picked differently, so `resume` could adopt other notes than
        # the ones `acquire` had just named.
        #
        # @param scope [Scope]
        # @return [Record, nil] an orphan, or else whatever lock the path names, for the caller to refuse
        def resumable(scope) = orphan_on_branch(scope) || locate(scope, prefer: :orphaned?.to_proc)

        # @param scope [Scope]
        # @return [Array<Record>] this branch's locks on the path: the scope's own, then its twin's
        def by_id(scope) = scopes(scope).filter_map { store.find(it) }

        # @param record [Record]
        # @param scope [Scope]
        # @return [Record, nil] this branch's lock on the path, other than `record`
        def besides(record, scope) = by_id(scope).find { it.id != record.id }

        # The orphan's own spelling, which may differ in case from the one
        # typed: the id is made from the scope the record states. One found
        # under the scope's twin takes the form its path has now, still in its
        # own letter case, so a lock on the path in that case is found first.
        #
        # @param record [Record] the orphan being resumed
        # @param scope [Scope] the one asked for
        # @return [Scope] the one to resume it under
        def spelling(record, scope)
          stated = record.scope_object
          stated.same_as?(scope) ? stated : stated.twin
        end

        # @param records [Array<Record>]
        # @param scope [Scope]
        # @return [Record, nil] the one stored under the scope's own id, or else under its twin's
        def among(records, scope)
          scopes(scope).filter_map { |each| records.find { it.id == Record.id_for(tree, each) } }.first
        end

        private

        attr_reader :tree, :store

        # @param scope [Scope]
        # @return [Array<Scope>]
        def scopes(scope) = [scope, scope.twin].compact

        # @param scope [Scope]
        # @param record [Record]
        # @return [Boolean] whether the lock is on this scope, in any case, and
        #   about this tree: its branch from anywhere, or this very checkout
        def spelling_of?(scope, record) = record.about?(tree) && record.scope_object.same_as?(scope)
      end
    end
  end
end
