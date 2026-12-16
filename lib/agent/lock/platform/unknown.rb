# frozen_string_literal: true

require_relative "posix"

module Agent
  module Lock
    module Platform
      # A platform this gem does not know. It can tell nothing about any
      # process or node, so no lock is ever judged dead here: every lock
      # lives until its time limit runs out.
      class Unknown
        # @param _pid [Integer]
        # @raise [Unanswerable] always
        def command(_pid) = raise(Unanswerable, "#{RUBY_PLATFORM} has no process table this gem can read")

        # @param pid [Integer]
        # @raise [Unanswerable] always
        def parent_of(pid) = command(pid)

        # @param pid [Integer]
        # @raise [Unanswerable] always
        def started_at(pid) = command(pid)

        # @param pid [Integer]
        # @raise [Unanswerable] always
        def lineage(pid) = command(pid)

        # @param name [String]
        # @return [Boolean] {Posix::SHELLS}, the best guess there is
        def shell?(name) = Posix::SHELLS.include?(name.to_s.delete_prefix("-"))

        # @return [nil] cannot tell
        def boot_session = nil

        # @return [nil] cannot tell
        def machine = nil

        # @param path [String]
        # @return [String] as typed
        def portable(path) = path

        # @return [Boolean] false: an EACCES from a rename is taken at its word
        def contended_rename? = false

        # @return [nil] cannot tell
        def boot_id = nil
      end
    end
  end
end
