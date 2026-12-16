# frozen_string_literal: true

# Moves this process's wall clock forward, so a spec can show a lock lapse
# without sleeping for hours. Only `Time.now` moves: a Redis key's own TTL
# runs on the server's clock, so a spec about that reads `TTL` instead.
module TimeTravel
  # @param seconds [Numeric] how far ahead `Time.now` answers from now on
  # @return [void]
  def travel(seconds)
    allow(Time).to(receive(:now).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs) + seconds
    end)
  end
end

RSpec.configure { |config| config.include TimeTravel }
