# frozen_string_literal: true

require "dry/cli/ui/duration"
require "tty-table"
require_relative "../../record"
require_relative "../../store/redis_store"

module Agent
  module Lock
    module CLI
      module Commands
        # The table `list` prints: one row per lock in this repository.
        #
        # Notes are a second row under that one, and only when asked for.
        # The body of a lock is a progress log, and printing it on every
        # `list` buried the four facts the row is for.
        class Listing
          # Column titles, in the order the row is built.
          HEADERS = %w[Namespace Holder Scope Status Held].freeze

          # @param records [Array<Record>] already limited to this repository
          # @param tree [Tree] the checkout the command ran in
          # @param stale_minutes [Integer]
          # @param notes [Boolean] print each lock's progress under its row
          def initialize(records, tree:, stale_minutes:, notes:)
            @records = records
            @tree = tree
            @stale_minutes = stale_minutes
            @notes = notes
          end

          # @return [String] the table, or the empty-store sentence
          def to_s
            return "No locks held." if @records.empty?

            drawn = TTY::Table.new(header: HEADERS, rows: rows).render(:unicode, padding: [0, 1], width: 1_000_000)
            @notes ? with_notes(drawn) : drawn
          end

          private

          # @return [Array<Array<String>>]
          def rows
            @records.map { |record| row(record) }
          end

          # @param record [Record]
          # @return [Array<String>]
          def row(record)
            [namespace, Text.printable(record.agent_id), Text.printable(record.scope), status(record), held(record)]
          end

          # The same label a Redis key starts with, brackets aside, so a file
          # store and a Redis store name the repository the same way.
          #
          # @return [String] `alock-v4-kigster/laser-cutter`
          def namespace
            @namespace ||= "alock-#{Store::RedisStore.version_tag}-#{@tree.redis_slug}"
          end

          # @param record [Record]
          # @return [String] active, stale, or interrupted
          def status(record)
            return "interrupted" if record.orphaned?
            return "stale" if record.stale?(@stale_minutes)

            "active"
          end

          # @param record [Record]
          # @return [String]
          def held(record)
            Dry::CLI::UI::Duration.format(Time.now.utc - Time.parse(record.created_at))
          rescue ArgumentError, TypeError
            "unknown"
          end

          # @param drawn [String] the table, one lock per row
          # @return [String] the same table, with a progress row under each lock that has one
          def with_notes(drawn)
            index = -1
            drawn.each_line(chomp: true).flat_map do |line|
              index, extra = place(line, index)
              extra
            end.join("\n")
          end

          # A `│` line is a row. The border after a data row is where that
          # row's notes go, so the notes sit under the five columns rather
          # than in one of them.
          #
          # @param line [String]
          # @param index [Integer] -1 before the header, 0 for the header, then the data rows
          # @return [Array(Integer, Array<String>)]
          def place(line, index)
            return [index + 1, [line]] if line.start_with?("│")

            note = index.positive? ? progress_at(index - 1) : nil
            note ? [index, span(line, note)] : [index, [line]]
          end

          # @param index [Integer]
          # @return [String, nil]
          def progress_at(index)
            text = progress(@records[index])
            text unless text.nil? || text.empty?
          end

          # The lines under `## Progress`. The heading itself is how a note
          # is stored, and it is noise in a table.
          #
          # @param record [Record]
          # @return [String, nil]
          def progress(record)
            return unless record.notes?

            Text.printable(record.intent.split(Record::NOTES_HEADING, 2).last.to_s.strip, lines: true)
          end

          # @param border [String] the line under the lock row
          # @param note [String]
          # @return [Array<String>]
          def span(border, note)
            width = border.length - 2
            text_width = width - 2
            [rule("├", "┤", width), *note_lines(note, text_width), close(border, width)]
          end

          # @param note [String]
          # @param width [Integer]
          # @return [Array<String>]
          def note_lines(note, width)
            wrap(note, width).map { |text| "│ #{text.ljust(width)} │" }
          end

          # @param border [String]
          # @param width [Integer]
          # @return [String] a full-width bottom, or the columns opening again for the next lock
          def close(border, width)
            return rule("└", "┘", width) if border.start_with?("└")

            border.tr("┼", "┬")
          end

          # @param left [String]
          # @param right [String]
          # @param width [Integer]
          # @return [String]
          def rule(left, right, width) = "#{left}#{"─" * width}#{right}"

          # @param text [String]
          # @param width [Integer]
          # @return [Array<String>]
          def wrap(text, width)
            text.lines(chomp: true).flat_map { |line| chunks(line, width) }
          end

          # @param line [String]
          # @param width [Integer]
          # @return [Array<String>]
          def chunks(line, width)
            return [""] if line.empty?

            line.chars.each_slice([width, 1].max).map(&:join)
          end
        end
      end
    end
  end
end
