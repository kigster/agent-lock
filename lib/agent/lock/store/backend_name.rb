# frozen_string_literal: true

require_relative "../facade/strategies"

module Agent
  module Lock
    module Store
      # A backend's name as somebody spelled it, read in one place so that
      # nothing but "file" or "redis" can reach {Store.claim}.
      #
      # AGENT_LOCK_BACKEND used to reach the marker as typed, only
      # downcased, and was checked after: `bogus`, `filesystem` or a
      # variable exported empty bound the tree to a store that does not
      # exist, and every later command read the name back and refused it.
      module BackendName
        # The variable that names the backend when no caller does.
        VARIABLE = "AGENT_LOCK_BACKEND"

        module_function

        # A blank name is no name at all. `filesystem` is `file`, as it is
        # for `--locking-strategy`.
        #
        # @param name [String, nil] as the caller or the environment spelled it
        # @param from [String, nil] where it was read, said when it is refused
        # @return [String, nil] "file" or "redis"; nil when `name` is blank
        # @raise [Mismatch] when it names anything else
        def canonical(name, from = nil)
          spelled = name.to_s.strip
          return if spelled.empty?

          Facade::Strategies.canonical(spelled.downcase)
        rescue ArgumentError
          raise Mismatch, "unknown backend #{spelled.inspect}#{" in #{from}" if from}, expected file or redis"
        end

        # @return [String, nil] what {VARIABLE} asks for; nil when it is unset or blank
        # @raise [Mismatch] when it names no backend
        def from_environment = canonical(ENV.fetch(VARIABLE, nil), VARIABLE)

        # What a tree's marker holds, as long as that is a backend. A marker
        # an older `alock` wrote from a mistyped {VARIABLE} was refused by
        # every command with the name and nothing more, though
        # `switch-backend` rebinds such a tree: so that command is offered,
        # with the file store unless the caller asked for redis, since file
        # needs nothing to answer.
        #
        # @param name [String, nil] what the marker holds; nil for a virgin tree
        # @param path [String] the marker, said when the name is refused
        # @param offer [String, nil] "file" or "redis", the backend the caller asked for
        # @return [String, nil] `name`
        # @raise [Mismatch] when it names no backend
        def marked(name, path, offer: nil)
          return name if name.nil? || BACKENDS.include?(name)

          raise Mismatch.new("unknown backend #{name.inspect} in #{path}, expected file or redis",
                             command: "switch-backend #{offer || "file"}")
        end
      end
    end
  end
end
