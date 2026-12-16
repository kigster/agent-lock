# frozen_string_literal: true

require "redis"

# The Redis store is opt-in, so this runs only where a Redis is actually
# reachable. It is the same contract the file store satisfies, asserted
# against a real server rather than a double, because the two things this
# backend exists for, an atomic SET NX and a TTL that expires an abandoned
# lock, are exactly what a double would fake.
#
# RedisHelpers::TEST_REDIS_URL, fixed rather than read from REDIS_URL, so the
# suite never writes into whatever database a developer's own Redis work, or
# an unrelated REDIS_URL left over in the shell, lives in.
RSpec.describe Agent::Lock::Store::RedisStore, type: :checkout do
  subject(:store) { described_class.new(tree, client: redis) }

  let(:url) { RedisHelpers::TEST_REDIS_URL }
  let(:redis) { Redis.new(url: url) }
  let(:identity) { Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" }) }
  let(:scope) { Agent::Lock::Scope.parse("workflow/**", tree: tree) }
  let(:record) do
    Agent::Lock::Record.build(scope: scope, tree: tree, identity: identity, intent: "rewriting the installer")
  end

  before do
    skip "no Redis on #{url}" unless redis_reachable?(url)
  end

  after do
    next unless redis_reachable?(url)

    store.all.each { |existing| store.delete(existing) }
    redis.del(store.mutex_key)
  end

  it "keeps one namespace and one mutex across the minors of a major, so their hosts exclude each other" do
    major = Agent::Lock::VERSION.split(".").first
    written = [store.namespace, store.mutex_key]
    stub_const("Agent::Lock::VERSION", "#{major}.9.1")

    expect([store.namespace, store.mutex_key]).to eq(written)
  end

  it "describes itself without the password its URL carries" do
    named = described_class.new(tree, client: redis, url: "redis://rey:s3cretpw@127.0.0.1:6379/15")

    shown = [named.describe, named.inspect]

    expect(shown.map { |text| [text.include?("redis://***@127.0.0.1:6379/15"), text.include?("s3cretpw")] })
      .to eq([[true, false], [true, false]])
  end

  describe ".safe" do
    {
      "redis://rey:s3cretpw@127.0.0.1:6379/15" => "redis://***@127.0.0.1:6379/15",
      "rediss://:s3cretpw@host/0" => "rediss://***@host/0",
      "redis://rey:s3 c/r@et@host/0" => "redis://***@host/0",
      "rey:s3cretpw@host:6379" => "***@host:6379",
      "redis:/rey:s3cretpw@host" => "***@host",
      "//rey:s3cretpw@host" => "***@host",
      "redis://127.0.0.1:6379/0" => "redis://127.0.0.1:6379/0"
    }.each do |url, masked|
      it "prints #{url} as #{masked}" do
        expect(described_class.safe(url)).to eq(masked)
      end
    end
  end

  describe ".scrub" do
    it "masks the URL a sentence quotes, and leaves the rest of the sentence" do
      expect(described_class.scrub("cannot use redis://a:b@h1/0: no")).to eq("cannot use redis://***@h1/0: no")
    end

    it "masks a password that holds a space, a slash or an @, which a sentence gives no end to" do
      expect(described_class.scrub('bad URI (is not URI?): "redis://rey:s3 c/r@et@h1/0"'))
        .to eq('bad URI (is not URI?): "redis://***@h1/0"')
    end

    it "lets no password through when a sentence quotes two URLs" do
      expect(described_class.scrub("tried redis://a:s3cret@h1/0 or redis://c:s3 cret@h2/1")).not_to include("s3")
    end
  end

  it "keeps the password out of the error for a mutex it could not take" do
    named = described_class.new(tree, client: redis, url: "redis://rey:s3cretpw@127.0.0.1:6379/15")
    redis.set(named.mutex_key, "someone-else")
    allow(named).to receive(:mutex_timeout).and_return(0.01)

    expect { named.synchronize { :never } }.to raise_error(Agent::Lock::Error) { |error|
      expect(error.message).to include(" in redis://***@127.0.0.1:6379/15,")
    }
  end

  it "round-trips a lock through Redis without losing a field" do
    store.create(record)

    found = store.find(scope)

    aggregate_failures do
      expect(found.agent_id).to eq("luke-backend")
      expect(found.scope).to eq("workflow/**")
      expect(found.intent).to eq("rewriting the installer")
    end
  end

  # The reason to reach for Redis at all: SET NX settles a race between two
  # machines, which no amount of care with a shared filesystem can. Every
  # claimant has a connection of its own, as two machines would, and all of
  # them are let go together: two claims one after the other are no race,
  # and a store that looked first and wrote second passed those.
  it "lets exactly one of many racing claims win" do
    claimants = Array.new(16) { Redis.new(url: url).tap(&:ping) }

    expect(claim_at_once(claimants, record).count(true)).to eq(1)
  ensure
    claimants&.each(&:close)
  end

  it "sees the lock in a listing" do
    store.create(record)

    expect(store.all.map(&:scope)).to eq(["workflow/**"])
  end

  it "gives it back on delete" do
    store.create(record)
    store.delete(record)

    aggregate_failures do
      expect(store.find(scope)).to be_nil
      expect(store.create(record)).to be(true)
    end
  end

  describe "#delete_if_unchanged" do
    # @return [Agent::Lock::Record] the lock as `release-all` reads it: key and text
    def scanned = Agent::Lock::Store::RedisIndex.new(redis).held_by(identity).first

    before { store.create(record) }

    it "deletes a lock that still reads as it was read" do
      expect([store.delete_if_unchanged(scanned), store.find(scope)]).to eq([true, nil])
    end

    it "leaves a lock rewritten since it was read" do
      read = scanned
      store.update(record.note("renewed"))

      expect([store.delete_if_unchanged(read), store.find(scope).intent]).to match([false, /renewed/])
    end

    it "answers false for a lock gone since it was read" do
      read = scanned
      store.delete(record)

      expect(store.delete_if_unchanged(read)).to be(false)
    end

    it "deletes a record that carries no text to compare, as it stands" do
      expect([store.delete_if_unchanged(record), store.find(scope)]).to eq([true, nil])
    end
  end

  it "replaces a lock in place when its notes change" do
    store.create(record)

    expect([store.update(record.note("halfway")), store.find(scope).intent]).to match([true, /halfway/])
  end

  it "does not bring back a lock that is gone" do
    expect([store.update(record), store.find(scope)]).to eq([false, nil])
  end

  describe "chosen deliberately, never guessed" do
    it "refuses to switch a tree that already has locks in the other backend" do
      Agent::Lock::Store.claim(tree, "file")

      expect { with_env("AGENT_LOCK_BACKEND" => "redis") { Agent::Lock::Store.for(tree) } }
        .to raise_error(Agent::Lock::Store::Mismatch, /live in file, not redis/)
    end

    # No Redis is named here, so the store searches for one, and keeps the
    # client it finds on the class. Pinned to the test database, and dropped
    # on both sides: a client found earlier would be handed back without a
    # search, and this one would otherwise outlive the example.
    it "builds the backend the environment asks for" do
      described_class.reset!

      with_env("AGENT_LOCK_BACKEND" => "redis", "REDIS_URL" => url) do
        expect([Agent::Lock::Store.for(tree), described_class.url]).to match([be_a(described_class), url])
      end
    ensure
      described_class.reset!
    end
  end

  # The store-wide mutex, asserted on its own rather than only through
  # Manager, so that a regression here names the mutex instead of surfacing as
  # one overlapping lock in a race that happens to go the wrong way.
  describe "#synchronize" do
    it "hands back whatever the block returns" do
      expect(store.synchronize { :done }).to eq(:done)
    end

    # A mutex that `all` could see would be parsed as a lock on every scan,
    # and a mutex in the namespace would be deleted by anything sweeping it.
    it "keeps its mutex out of the keys a listing scans" do
      store.create(record)

      seen = store.synchronize do
        { exists: redis.exists?(store.mutex_key), scopes: store.all.map(&:scope) }
      end

      aggregate_failures do
        expect(seen).to eq(exists: true, scopes: ["workflow/**"])
        expect(redis.scan_each(match: store.send(:scan_match)).to_a).not_to include(store.mutex_key)
      end
    end

    # The lease is what frees the store when a holder dies mid-claim, which
    # is the one thing a Redis key cannot learn by itself.
    it "leases the mutex rather than holding it forever" do
      ttl = store.synchronize { redis.pttl(store.mutex_key) }

      expect(ttl).to be_between(1, described_class::MUTEX_LEASE_MS)
    end

    it "gives the mutex back afterwards, and when the block raises" do
      store.synchronize { nil }
      after_success = redis.exists?(store.mutex_key)
      expect { store.synchronize { raise "boom" } }.to raise_error(RuntimeError, "boom")

      expect([after_success, redis.exists?(store.mutex_key)]).to eq([false, false])
    end

    # Each process reads a counter, dawdles, and writes it back plus one.
    # Without mutual exclusion two of them read the same value and one
    # increment is lost, which is the scan-then-create race in miniature.
    it "lets one process at a time into the critical section" do
      counter = File.join(checkout, "counter")
      File.write(counter, "0")

      statuses = Array.new(4) { fork_incrementer(counter, rounds: 25) }.map { |pid| Process.wait2(pid).last }

      aggregate_failures do
        expect(statuses).to all(be_success)
        expect(File.read(counter).to_i).to eq(100)
      end
    end

    it "gives up with an error, rather than hanging an agent forever, when somebody else holds it" do
      redis.set(store.mutex_key, "somebody-else", px: 10_000)
      entered = false

      with_env("AGENT_LOCK_MUTEX_TIMEOUT" => "0.2") do
        expect { store.synchronize { entered = true } }
          .to raise_error(Agent::Lock::Error, /timed out after 0.2s.*#{Regexp.escape(store.mutex_key)}/)
      end

      expect([entered, redis.get(store.mutex_key)]).to eq([false, "somebody-else"])
    end

    it "gets in once a dead holder's lease runs out" do
      redis.set(store.mutex_key, "crashed-holder", px: 100)

      with_env("AGENT_LOCK_MUTEX_TIMEOUT" => "2") do
        expect(store.synchronize { :in }).to eq(:in)
      end
    end

    # The lease ran out mid-block and somebody else took the mutex. Deleting
    # it now would let a third process in beside the second, and carrying on
    # quietly would hide that this block ran unprotected for a while.
    it "never deletes a mutex it no longer owns, and says the block overran" do
      expect { store.synchronize { redis.set(store.mutex_key, "the-next-holder") } }
        .to raise_error(Agent::Lock::Error, /lease/)

      expect(redis.get(store.mutex_key)).to eq("the-next-holder")
    end

    # "Infinity" and "NaN" are rejected by Float() itself, but a literal that
    # overflows a double, such as an exponent this large, parses clean and
    # returns Infinity, which would make the deadline in `wait_for`
    # unreachable and hang the poll loop forever instead of timing out.
    it "refuses a non-finite AGENT_LOCK_MUTEX_TIMEOUT rather than polling forever" do
      with_env("AGENT_LOCK_MUTEX_TIMEOUT" => "1e1000") do
        expect { store.synchronize { nil } }
          .to raise_error(Agent::Lock::Error, /AGENT_LOCK_MUTEX_TIMEOUT must be a finite, non-negative number/)
      end
    end

    it "refuses a negative AGENT_LOCK_MUTEX_TIMEOUT" do
      with_env("AGENT_LOCK_MUTEX_TIMEOUT" => "-5") do
        expect { store.synchronize { nil } }
          .to raise_error(Agent::Lock::Error, /AGENT_LOCK_MUTEX_TIMEOUT must be a finite, non-negative number/)
      end
    end
  end

  # @param claimants [Array<Redis>] one connected client per racing claim
  # @return [Array<Boolean>] what `create` answered each of them
  def claim_at_once(claimants, record)
    gate = Queue.new
    racing = claimants.map do |client|
      mine = described_class.new(tree, client: client)
      Thread.new do
        gate.pop
        mine.create(record)
      end
    end
    claimants.size.times { gate << true }
    racing.map(&:value)
  end

  # @return [Integer] the child's pid
  def fork_incrementer(counter, rounds:)
    fork do
      mine = described_class.new(Agent::Lock::Tree.for(checkout), client: Redis.new(url: url))
      rounds.times do
        mine.synchronize do
          value = File.read(counter).to_i
          sleep 0.001
          File.write(counter, (value + 1).to_s)
        end
      end
      exit!(0)
    rescue StandardError
      exit!(1)
    end
  end
end
