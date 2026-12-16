# frozen_string_literal: true

require "redis"

# A Redis key expires when its lock does, so a lock nobody touches leaves
# Redis whether or not `alock` ever runs again.
RSpec.describe Agent::Lock::Store::RedisStore, type: :checkout do
  let(:redis) { Redis.new(url: RedisHelpers::TEST_REDIS_URL) }
  let(:store) { described_class.new(tree, client: redis) }
  let(:limit) { Agent::Lock::Ttl::DEFAULT }

  before { skip "no Redis on #{RedisHelpers::TEST_REDIS_URL}" unless redis_reachable?(RedisHelpers::TEST_REDIS_URL) }

  after { redis.flushdb if redis_reachable?(RedisHelpers::TEST_REDIS_URL) }

  def manager(ttl: nil)
    identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke" })
    Agent::Lock::Manager.new(tree: tree, identity: identity, store: store, ttl: ttl)
  end

  def key_ttl = redis.ttl(store.key_for(store.all.first.id))

  it "gives every new key the lock's own limit as its expiry" do
    manager.acquire("workflow/**")

    expect(key_ttl).to be_between(limit - 5, limit)
  end

  it "gives a key the limit --ttl names" do
    manager(ttl: "10m").acquire("workflow/**")

    expect(key_ttl).to be_between(595, 600)
  end

  {
    "a note" => ->(manager) { manager.note("workflow/**", "still going") },
    "a renew" => lambda(&:renew),
    "acquiring it again" => ->(manager) { manager.acquire("workflow/**") }
  }.each do |touch, run|
    it "pushes the key's expiry back with #{touch}" do
      manager.acquire("workflow/**")
      redis.expire(store.key_for(store.all.first.id), 30)

      run.call(manager)

      expect(key_ttl).to be_between(limit - 5, limit)
    end
  end

  # The record is the only list of files to thaw. Had the key gone with the
  # lock, nothing could find it, and the files stayed frozen.
  it "keeps a lock that froze files a day past its limit, for the sweep that thaws them" do
    manager.acquire("workflow/**")
    store.update(store.all.first.with(frozen_paths: ["workflow/lib/cli.rb"]))

    expect(key_ttl).to be_between(limit + Agent::Lock::Ttl::ENFORCED_GRACE - 5, limit + Agent::Lock::Ttl::ENFORCED_GRACE)
  end

  it "has the sweep delete it and thaw its files once past its limit, while its key still stands" do
    manager.acquire("workflow/**")
    store.update(store.all.first.with(frozen_paths: ["workflow/lib/cli.rb"]))
    allow(Agent::Lock::Freeze).to receive_messages(supported?: true, run: true)
    travel(limit + Agent::Lock::Record::CLOCK_SKEW + 1)

    aggregate_failures do
      expect(manager.reap.map(&:scope)).to eq(["workflow/**"])
      expect(Agent::Lock::Freeze).to have_received(:run).with("nouchg", [File.join(checkout, "workflow/lib/cli.rb")])
    end
  end

  it "sets an expiry on a lock an older gem wrote, when it is next written" do
    manager.acquire("workflow/**")
    record = store.all.first
    redis.set(store.key_for(record.id), record.with(ttl: nil).to_markdown)

    manager.note("workflow/**", "touched")

    expect(key_ttl).to be_between(limit - 5, limit)
  end

  it "lists nothing, and does not fail, for a key that expired between the scan and the read" do
    manager.acquire("workflow/**")
    allow(redis).to receive(:get).and_return(nil)

    expect(manager.list.records).to be_empty
  end
end
