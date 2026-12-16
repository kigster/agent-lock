# frozen_string_literal: true

require_relative "error"

require "yaml"

module Agent
  module Lock
    # How long a lock lives after its holder last touched it.
    #
    # Every lock has a time limit, on every host and in both stores: a
    # holder whose process never exits (a daemon that runs every agent
    # session) would otherwise hold its locks forever. Acquiring a scope
    # again, `note` and `renew` touch a lock and start its clock over.
    #
    # The limit is settled in this order: the `--ttl` flag (or the facade's
    # `ttl:`), then `AGENT_LOCK_TTL_SECONDS`, then `agent_lock.ttl` in the
    # checkout's `.openlanes.yml`, then {DEFAULT}.
    module Ttl
      # Four hours: long enough for a refactor that renews now and then,
      # short enough that a forgotten lock is gone by the next work session.
      DEFAULT = 14_400

      # The shortest limit accepted. A lock that lapses in seconds protects
      # nothing, and `0` used to mean "never expires", which is gone.
      MINIMUM = 60

      # The environment variable that sets the limit.
      ENV_NAME = "AGENT_LOCK_TTL_SECONDS"

      # Seconds a Redis key whose lock froze files outlives that lock, so a
      # sweep still finds the list of files to thaw: see RedisStore#expiry.
      ENFORCED_GRACE = 86_400

      # The file, at the root of the checkout, that `openlanes init` writes.
      CONFIG_FILE = ".openlanes.yml"

      # Seconds per unit suffix.
      UNITS = { "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400 }.freeze

      # `90`, `90s`, `90m`, `4h`, `1d`.
      FORMAT = /\A(?<count>\d+)\s*(?<unit>[smhd]?)\z/i

      module_function

      # @param value [String, Integer] seconds, or a count with a unit
      # @param source [String] where the value came from, for the error
      # @return [Integer] seconds
      # @raise [Error] for anything that is not a duration of at least {MINIMUM}
      def parse(value, source: "--ttl")
        return check(value, value, source) if value.is_a?(Integer)

        found = FORMAT.match(value.to_s.strip)
        raise Error, "#{source}: #{value.to_s.inspect} is not a duration; #{hint}" unless found

        check(Integer(found[:count], 10) * UNITS.fetch(found[:unit].downcase, 1), value, source)
      end

      # @param flag [String, Integer, nil] the `--ttl` flag or the facade's `ttl:`
      # @param root [String, nil] the checkout whose config file to read
      # @param env [Hash] the environment
      # @return [Integer] seconds, by the order the module doc gives
      # @raise [Error] for a value that is not a duration of at least {MINIMUM}
      def resolve(flag: nil, root: nil, env: ENV)
        return parse(flag) unless flag.nil?

        given = env[ENV_NAME].to_s.strip
        return parse(given, source: ENV_NAME) unless given.empty?

        configured = configured(root)
        return parse(configured, source: "#{CONFIG_FILE} agent_lock.ttl") unless configured.nil?

        DEFAULT
      end

      # The limit a reader gives a lock that states none, one a 4.x gem
      # wrote: {DEFAULT}, or the reader's own limit when that is longer.
      # Never shorter: one session's `--ttl 1m` used to reap every other
      # holder's 4.x lock untouched for a minute.
      #
      # @param limit [Integer] the reader's own limit, seconds
      # @return [Integer] seconds
      def unstated(limit) = [DEFAULT, limit].max

      # A file that is missing or is not YAML says nothing; a value that is
      # there and wrong is an error, raised by {.parse}.
      #
      # @param root [String, nil]
      # @return [String, Integer, nil] `agent_lock.ttl`, as written
      def configured(root)
        return nil if root.nil?

        data = YAML.safe_load_file(File.join(root, CONFIG_FILE), permitted_classes: [], aliases: false)
        section = data.is_a?(Hash) ? data["agent_lock"] : nil
        section.is_a?(Hash) ? section["ttl"] : nil
      rescue SystemCallError, Psych::Exception
        nil
      end

      # @param seconds [Integer]
      # @return [String] `4h`, `90m`, `45s`: the largest unit that divides it
      def human(seconds)
        unit, size = UNITS.to_a.rfind { |_unit, each| (seconds % each).zero? }
        "#{seconds / size}#{unit}"
      end

      # @param seconds [Integer]
      # @param value [Object] as given
      # @param source [String]
      # @return [Integer]
      # @raise [Error]
      def check(seconds, value, source)
        return seconds if seconds >= MINIMUM

        raise Error, "#{source}: #{value.to_s.inspect} is too short; every lock expires, " \
                     "and the minimum is #{MINIMUM} seconds (#{human(MINIMUM)})"
      end

      # @return [String]
      def hint = "give seconds (14400) or a count with s, m, h or d (90m, 4h); the minimum is #{human(MINIMUM)}"

      private_class_method :check, :hint
    end
  end
end
