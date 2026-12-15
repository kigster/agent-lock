# frozen_string_literal: true

require_relative "error"
require_relative "platform/posix"
require_relative "platform/darwin"
require_relative "platform/linux"
require_relative "platform/unknown"

module Agent
  module Lock
    # Every question this gem asks the operating system, behind one small
    # interface, chosen once per process by `RUBY_PLATFORM`:
    #
    # - about a process: its name ({Posix#command}), its parent
    #   ({Posix#parent_of}) and its start time ({Posix#started_at});
    # - about this node: the process table that can be asked
    #   ({Posix#boot_session}) and the machine ({Posix#machine});
    # - which process names are shells ({Posix#shell?}).
    #
    # {Darwin} and {Linux} share `ps` through {Posix} and differ in the
    # node reads. Any other platform gets {Unknown}, which can tell nothing,
    # and so leaves every lock to its time limit. A new platform is a new
    # implementation of these methods, not an edit to their callers.
    module Platform
      # Raised by an implementation that cannot ask at all: no `ps`, or a
      # platform it does not know. Never read as "the process is gone".
      class Unanswerable < Error; end

      class << self
        # @return [Posix, Unknown] the implementation for this process
        def current = @current ||= detect

        # Replace the implementation, for a spec or an embedding host.
        #
        # @param platform [Posix, Unknown, nil] nil goes back to {.detect}
        # @return [void]
        attr_writer :current

        # @param name [String] `RUBY_PLATFORM`
        # @return [Posix, Unknown]
        def detect(name = RUBY_PLATFORM)
          case name
          when /darwin/ then Darwin.new
          when /linux/ then Linux.new
          else Unknown.new
          end
        end
      end
    end
  end
end
