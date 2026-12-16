# frozen_string_literal: true

require "dry/cli"
require_relative "../../manager"
require_relative "../../grammar"

require "json"

module Agent
  module Lock
    module CLI
      # One class per `alock` verb, all built on {Base}.
      module Commands
        # What every command shares: the launcher it prints through, the
        # manager it delegates to, and the wording of a held lock.
        #
        # Nothing here calls `puts` or `exit`. Output goes to the launcher's
        # streams and the exit code is handed back to it, which is what lets
        # the whole CLI run inside the test process.
        #
        # Commands that read or write a lock store subclass {TreeCommand}
        # instead, which adds `--dir`. The rest (`version`, `whoami`,
        # `skills`) never look at a tree, so offering them `--dir` would be
        # a flag that silently does nothing.
        #
        # @abstract Subclass and implement `#call(**options)`.
        class Base < Dry::CLI::Command
          # @return [Launcher] the streams, program name and exit code holder
          attr_reader :launcher

          # @param launcher [Launcher]
          def initialize(launcher = nil)
            super()
            @launcher = launcher
          end

          private

          # @return [IO] where the deliverable goes
          def stdout = launcher.stdout

          # @return [IO] where refusals, hints and warnings go
          def stderr = launcher.stderr

          # What to call this CLI in a hint, so the command it suggests is
          # one the user can paste back: `alock` for somebody who typed `alock`.
          #
          # @return [String]
          def program = launcher.program

          # @param text [String] one line of the deliverable
          # @return [void]
          def say(text) = stdout.puts(text)

          # STDOUT is flushed first. An agent harness reads both streams down
          # one pipe, where STDOUT is block-buffered and STDERR is not, and
          # without the flush every hint arrives ahead of the record it is
          # about.
          #
          # @param text [String] one line of diagnostics
          # @return [void]
          def warn_(text)
            stdout.flush
            stderr.puts(text)
          end

          # A record is whatever some host sharing the store wrote, so every
          # field read from one is printed through this. See {Text}.
          #
          # @param text [#to_s]
          # @param lines [Boolean] keep newlines, for an intent with notes
          # @return [String] `text` with every control character shown as an escape
          def printable(text, lines: false) = Text.printable(text, lines:)

          # @param record [Record]
          # @return [String] its scope, {#printable}
          def scope_of(record) = printable(record.scope)

          # @param record [Record]
          # @return [String] its holder, {#printable}
          def holder_of(record) = printable(record.agent_id)

          # @param text [#to_s] a field that lands inside a suggested command
          # @return [String] {#printable}, then quoted for a shell
          def shell(text) = Text.shell(text)

          # Hand the result's exit code to the launcher, which exits with it.
          #
          # @param result [Manager::Result, Skill::Result]
          # @return [Manager::Result, Skill::Result] the same result
          def finish(result)
            launcher.exit_code = result.code
            result
          end

          # The one message worth getting right: an agent that hits a lock
          # should learn who has it, since when, and what they are doing, so it
          # can decide whether to wait or to work somewhere else. A stale
          # holder changes that decision, from waiting to asking somebody, so
          # it is said outright rather than left to be worked out from a date.
          #
          # @param records [Array<Record>]
          # @param stale_minutes [Integer] Manager#stale_minutes
          # @return [void]
          def report_held(records, stale_minutes:)
            records.each do |record|
              warn_(held_line(record, stale_minutes))
              warn_("      intent: #{printable(record.intent, lines: true)}") unless record.intent.empty?
              warn_("      frozen: #{Grammar.counted(record.frozen_paths.size, "file")}") if record.frozen_paths.any?
              warn_stale(record, stale_minutes) if record.stale?(stale_minutes)
            end
          end

          # @param record [Record]
          # @param stale_minutes [Integer]
          # @return [String] who holds it and since when, tagged STALE or INTERRUPTED
          def held_line(record, stale_minutes)
            ["HELD  #{scope_of(record)}  by #{holder_of(record)}  since #{printable(record.created_at)}",
             tag_for(record, stale_minutes)].compact.join("  ")
          end

          # One line per record, tagged, so that a line lifted out by `grep`
          # still says whether it is a claim in good standing.
          #
          # @param records [Array<Record>]
          # @param json [Boolean]
          # @param stale_minutes [Integer] Manager#stale_minutes
          # @return [void]
          def report_records(records, json:, stale_minutes:)
            return say(JSON.pretty_generate(records.map { |record| as_json(record, stale_minutes) })) if json

            records.each do |record|
              say([*[record.scope, record.agent_id, record.created_at].map { |field| printable(field) },
                   tag_for(record, stale_minutes)].compact.join("\t"))
              say("  #{printable(record.intent, lines: true)}") unless record.intent.empty?
            end
          end

          # @param record [Record]
          # @return [String] `on branch B (host H)`
          def branch_and_host(record)
            "on branch #{printable(record.branch || "(detached)")} (host #{printable(record.host || "unknown")})"
          end

          # Several branches hold a lock on the path, and the command will not
          # pick one: each is listed with the command that picks it, the one
          # that was asked. A lock taken on a detached HEAD has no branch to
          # name, and is picked from the checkout that took it. When that
          # checkout is not here (removed, or on another filesystem) no command
          # picks it, and it is left to lapse at its limit, which is said.
          #
          # @param records [Array<Record>]
          # @param scope [String] as typed
          # @param verb [String] `break` or `release`, what was asked
          # @return [void]
          def report_ambiguous(records, scope, verb)
            warn_("AMBIGUOUS: #{printable(scope)} is locked on #{records.size} branches; nothing to #{verb} " \
                  "until you name one")
            records.each do |record|
              warn_("  #{scope_of(record)}  by #{holder_of(record)}  #{branch_and_host(record)}")
              warn_("    #{picker(record, verb)}")
            end
          end

          # @param record [Record]
          # @param verb [String]
          # @return [String] the command that picks `record` out of several: by
          #   its branch, or for a detached HEAD from the checkout it was taken
          #   in; or, when that checkout is not here, when the lock lapses
          def picker(record, verb)
            command = "#{program} #{verb} #{shell(record.scope)}"
            return "#{command} --branch #{shell(record.branch)}" if record.branch
            return "#{command} --dir #{shell(record.tree)}" if here?(record)

            "no command picks it here: taken on a detached HEAD in #{printable(record.tree)}, " \
              "which is not here; it lapses at #{lapses_at(record)}"
          end

          # A checkout at the same path on another filesystem is not the one
          # that took the lock, and `--dir` there would not find it.
          #
          # @param record [Record]
          # @return [Boolean] the directory that took it is reachable here, at the path it names
          def here?(record) = record.taken_in?([record.tree]) && File.directory?(record.tree.to_s)

          # @param record [Record]
          # @return [String] ISO 8601, UTC, or `its time limit` without a readable timestamp
          def lapses_at(record) = record.expires_at(Ttl::DEFAULT)&.utc&.iso8601 || "its time limit"

          # The two ways out of an interrupted lock, spelled out rather than
          # left to be looked up, since each throws away something different.
          #
          # @param record [Record] an orphaned lock
          # @return [void]
          def advise_interrupted(record)
            warn_("  #{program} resume #{shell(record.scope)}   # take it back, notes and all")
            warn_("  #{program} break #{shell(record.scope)}    # throw it away and start over")
          end

          # @param record [Record]
          # @param stale_minutes [Integer]
          # @return [String, nil] INTERRUPTED, STALE, or nil for a claim in good standing
          def tag_for(record, stale_minutes)
            return "INTERRUPTED" if record.orphaned?

            "STALE" if record.stale?(stale_minutes)
          end

          # A stale holder is not a dead one: a holder that died on this machine
          # is reaped on its own, so this one is most likely still running and
          # merely quiet. Breaking it is a decision somebody announces, never a
          # default.
          #
          # @param record [Record]
          # @param stale_minutes [Integer]
          # @return [void]
          def warn_stale(record, stale_minutes)
            warn_("      stale: untouched for over #{stale_minutes} minutes; ask its holder, " \
                  "or announce it before `#{program} break #{shell(record.scope)}`")
          end

          # `stale` is computed, not stored, so it is added here; `status`
          # already says whether a record is interrupted.
          #
          # @param record [Record]
          # @param stale_minutes [Integer]
          # @return [Hash]
          def as_json(record, stale_minutes)
            Record::FIELDS.to_h { |field| [field, record.public_send(field)] }
                          .merge(intent: record.intent, stale: record.stale?(stale_minutes),
                                 expires_at: record.expires_at(Ttl::DEFAULT)&.utc&.iso8601)
          end
        end
      end
    end
  end
end
