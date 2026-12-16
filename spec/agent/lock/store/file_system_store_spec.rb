# frozen_string_literal: true

# The store-wide mutex, asserted on its own rather than only through Manager,
# so that a regression here names the mutex instead of surfacing as one
# overlapping lock in a race that happens to go the wrong way.
RSpec.describe Agent::Lock::Store::FileSystemStore, type: :checkout do
  subject(:store) { described_class.new(tree) }

  let(:mutex) { File.join(store.dir, described_class::MUTEX) }

  describe "#synchronize" do
    it "hands back whatever the block returns" do
      expect(store.synchronize { :done }).to eq(:done)
    end

    it "creates the store and its mutex the first time it is asked" do
      FileUtils.rm_rf(store.dir)

      store.synchronize { nil }

      expect(File.file?(mutex)).to be(true)
    end

    # The mutex sits in the same directory as the locks. A listing that read
    # it as one would either choke on it or, worse, count it.
    it "never lists the mutex as a lock" do
      scope = Agent::Lock::Scope.parse("workflow/**", tree: tree)
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" })
      store.create(Agent::Lock::Record.build(scope: scope, tree: tree, identity: identity, intent: "installer"))

      scopes = store.synchronize { store.all.map(&:scope) }

      expect(scopes).to eq(["workflow/**"])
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

    it "gives the mutex back when the block raises" do
      expect { store.synchronize { raise "boom" } }.to raise_error(RuntimeError, "boom")

      with_env("AGENT_LOCK_MUTEX_TIMEOUT" => "0.2") do
        expect(store.synchronize { :again }).to eq(:again)
      end
    end

    # flock locks belong to an open file description, not to a process, so a
    # second descriptor held here stands in for another agent mid-claim.
    it "gives up with an error, rather than hanging an agent forever, when somebody else holds it" do
      store.synchronize { nil }
      entered = false

      File.open(mutex, File::RDWR) do |held|
        held.flock(File::LOCK_EX)

        with_env("AGENT_LOCK_MUTEX_TIMEOUT" => "0.2") do
          expect { store.synchronize { entered = true } }
            .to raise_error(Agent::Lock::Error, /timed out after 0.2s.*#{Regexp.escape(mutex)}/)
        end
      end

      expect(entered).to be(false)
    end

    # "Infinity" and "NaN" are rejected by Float() itself, but a literal that
    # overflows a double, such as an exponent this large, parses clean and
    # returns Infinity, which would make the deadline below unreachable and
    # hang the poll loop forever instead of timing out.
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

  describe "#delete_if_unchanged" do
    let(:scope) { Agent::Lock::Scope.parse("workflow/**", tree: tree) }
    let(:record) do
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke" })
      Agent::Lock::Record.build(scope: scope, tree: tree, identity: identity, intent: "installer")
    end

    before { store.create(record) }

    it "deletes a lock that still reads as it was read" do
      expect([store.delete_if_unchanged(store.find(scope)), store.find(scope)]).to eq([true, nil])
    end

    it "leaves a lock rewritten since it was read" do
      read = store.find(scope)
      store.update(read.note("retaken"))

      expect([store.delete_if_unchanged(read), store.find(scope).intent]).to match([false, /retaken/])
    end

    it "answers false for a lock gone since it was read" do
      read = store.find(scope)
      store.delete(read)

      expect(store.delete_if_unchanged(read)).to be(false)
    end

    it "deletes a record that carries no text to compare, as it stands" do
      expect([store.delete_if_unchanged(record), store.find(scope)]).to eq([true, nil])
    end
  end

  describe "#update" do
    it "does not bring back a lock that is gone" do
      scope = Agent::Lock::Scope.parse("workflow/**", tree: tree)
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" })
      record = Agent::Lock::Record.build(scope: scope, tree: tree, identity: identity, intent: "installer")

      expect([store.update(record), store.find(scope)]).to eq([false, nil])
    end

    # A temp file named by pid alone is one file to every thread of a
    # process: the first rename takes it, and the rest raise Errno::ENOENT.
    # Manager rewrites only inside the mutex now, so nothing above the store
    # asks for the per-write name any more, and this is where it is held to.
    it "lets many threads rewrite one record at once" do
      scope = Agent::Lock::Scope.parse("workflow/**", tree: tree)
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" })
      record = Agent::Lock::Record.build(scope: scope, tree: tree, identity: identity, intent: "installer")
      store.create(record)

      errors = rewrite_at_once(record, writers: 8, rounds: 25)

      expect([errors, store.find(scope).intent]).to match([[], /\Awriter \d, round 24\z/])
    end
  end

  # @return [Array<Exception>] whatever an update raised, across every thread
  def rewrite_at_once(record, writers:, rounds:)
    gate = Queue.new
    threads = Array.new(writers) do |index|
      Thread.new do
        gate.pop
        Array.new(rounds) do |round|
          store.update(record.with(intent: "writer #{index}, round #{round}"))
          nil
        rescue StandardError => e
          e
        end.compact
      end
    end
    writers.times { gate << true }
    threads.flat_map(&:value)
  end

  # @return [Integer] the child's pid
  def fork_incrementer(counter, rounds:)
    fork do
      mine = described_class.new(Agent::Lock::Tree.for(checkout))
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
