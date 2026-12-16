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

      statuses = Array.new(4) { spawn_incrementer(counter, rounds: 25) }.map { |pid| Process.wait2(pid).last }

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

  # In text mode Windows wrote CRLF, so a lock held different bytes there,
  # and a multi-line intent gained a CR on every rewrite. Byte for byte on
  # every platform, the Windows job included.
  describe "the bytes a lock is written as" do
    let(:scope) { Agent::Lock::Scope.parse("workflow/**", tree: tree) }
    let(:identity) { Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" }) }
    let(:record) do
      Agent::Lock::Record.build(scope: scope, tree: tree, identity: identity, intent: "first line\nsecond line")
    end
    let(:path) { store.path_for(record.id) }

    before { store.create(record) }

    it "are the document itself when created" do
      expect(File.binread(path)).to eq(record.to_markdown.b)
    end

    it "stay the document itself through rewrites" do
      2.times { store.update(store.find(scope).with(intent: "#{store.find(scope).intent}\nmore")) }

      expect([File.binread(path).count("\r"), store.find(scope).intent])
        .to eq([0, "first line\nsecond line\nmore\nmore"])
    end
  end

  describe "#update" do
    it "does not bring back a lock that is gone" do
      scope = Agent::Lock::Scope.parse("workflow/**", tree: tree)
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" })
      record = Agent::Lock::Record.build(scope: scope, tree: tree, identity: identity, intent: "installer")

      expect([store.update(record), store.find(scope)]).to eq([false, nil])
    end

    # A lapsed Redis key is gone, so a late write finds nothing to update. A
    # lapsed file waits on disk for the next sweep, and `note` does not sweep.
    context "with a lock past its own limit, not yet swept" do
      let(:scope) { Agent::Lock::Scope.parse("workflow/**", tree: tree) }
      let(:identity) { Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" }) }
      let(:taken) { Agent::Lock::Record.build(scope: scope, tree: tree, identity: identity, intent: "installer") }

      before { store.create(taken) }

      it "refuses a late note, and leaves the lock lapsed" do
        travel(taken.ttl + Agent::Lock::Record::CLOCK_SKEW + 1)

        expect([store.update(store.find(scope).note("late")), store.find(scope).to_markdown])
          .to eq([false, taken.to_markdown])
      end

      it "refuses a late touch" do
        travel(taken.ttl + Agent::Lock::Record::CLOCK_SKEW + 1)

        expect(store.update(store.find(scope).touched(ttl: taken.ttl))).to be(false)
      end

      it "still takes a note inside the limit" do
        travel(taken.ttl - 60)

        expect([store.update(store.find(scope).note("halfway")), store.find(scope).intent])
          .to match([true, /halfway/])
      end

      # Its updated_at is another machine's clock, which may run behind ours.
      it "still takes a note on a lock from another machine within the clock skew" do
        store.update(taken.with(**another_node))
        travel(taken.ttl + Agent::Lock::Record::CLOCK_SKEW - 5)

        expect(store.update(store.find(scope).note("just in time"))).to be(true)
      end

      it "leaves a lock that states no limit, as a 4.x gem wrote it, to the sweep" do
        legacy = taken.with(ttl: nil)
        store.update(legacy)
        travel(Agent::Lock::Ttl::DEFAULT * 2)

        expect(store.update(store.find(scope).note("late"))).to be(true)
      end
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

    # Windows refuses to rename over a file another handle has open, which
    # is every `list` that happens to be reading it, so EACCES there is
    # contention to wait out. The platform is swapped and the refusals
    # stubbed, since this runs on any operating system.
    context "when the rename over the lock is refused" do
      # Waits by counting, so running out of tries costs no real second.
      subject(:store) { described_class.new(tree, sleeper: ->(seconds) { naps << seconds }) }

      let(:scope) { Agent::Lock::Scope.parse("workflow/**", tree: tree) }
      let(:identity) { Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" }) }
      let(:record) { Agent::Lock::Record.build(scope: scope, tree: tree, identity: identity, intent: "installer") }
      let(:naps) { [] }

      before { store.create(record) }

      after { Agent::Lock::Platform.current = nil }

      # @return [Array<String>] temp files an update left beside the locks
      def temps = Dir.glob(File.join(store.dir, "*.tmp"))

      # @param platform [Agent::Lock::Platform::Posix, Agent::Lock::Platform::Windows]
      def on(platform) = Agent::Lock::Platform.current = platform

      # @param refusals [Integer] how many renames fail before one goes through
      def refuse_renames(refusals)
        tried = 0
        allow(File).to receive(:rename).and_wrap_original do |original, *paths|
          (tried += 1) <= refusals ? raise(Errno::EACCES, paths.last) : original.call(*paths)
        end
      end

      it "tries again on Windows until it goes through" do
        on(Agent::Lock::Platform::Windows.new)
        refuse_renames(3)

        store.update(record.with(intent: "renewed"))

        aggregate_failures do
          expect(store.find(scope).intent).to eq("renewed")
          expect(File).to have_received(:rename).exactly(4).times
          expect(temps).to be_empty
        end
      end

      it "gives up on Windows after a bounded number of tries, leaving no temp file behind" do
        on(Agent::Lock::Platform::Windows.new)
        refuse_renames(Float::INFINITY)

        aggregate_failures do
          expect { store.update(record.with(intent: "renewed")) }.to raise_error(Errno::EACCES)
          expect(File).to have_received(:rename).exactly(described_class::RENAME_ATTEMPTS).times
          expect(naps.size).to eq(described_class::RENAME_ATTEMPTS - 1)
          expect(naps.sum).to be_between(0.8, 1.7)
          expect([temps, store.find(scope).intent]).to eq([[], "installer"])
        end
      end

      it "raises at once elsewhere, where a refusal is a real one" do
        on(Agent::Lock::Platform::Linux.new)
        refuse_renames(1)

        aggregate_failures do
          expect { store.update(record.with(intent: "renewed")) }.to raise_error(Errno::EACCES)
          expect(File).to have_received(:rename).once
          expect([naps, temps]).to eq([[], []])
        end
      end
    end
  end

  # How NTFS treats a lock somebody is reading, with the reader opening it
  # as Record.contents does: in binary mode, the only one in which Ruby on
  # Windows passes the share flags on.
  describe "a lock that is open for reading", :windows do
    # Really waits, and counts every wait, so an example can tell a rename
    # that went through at once from one that was refused and retried.
    subject(:store) do
      described_class.new(tree, sleeper: lambda { |seconds|
        naps << seconds
        sleep(seconds)
      })
    end

    let(:naps) { [] }
    let(:scope) { Agent::Lock::Scope.parse("workflow/**", tree: tree) }
    let(:identity) { Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" }) }
    let(:record) { Agent::Lock::Record.build(scope: scope, tree: tree, identity: identity, intent: "installer") }

    before { store.create(record) }

    # @return [String] the lock file
    def path = store.path_for(record.id)

    # Without File::SHARE_DELETE the delete is refused, rm_f swallows the
    # refusal, and release reports success with the file still there.
    it "is deleted by a release, once the reader lets go" do
      File.open(path, "rb", flags: File::SHARE_DELETE) { store.delete(record) }

      expect(File.exist?(path)).to be(false)
    end

    # MoveFileEx refuses to replace a file with any handle open on it, so
    # the update goes through on a retry after the reader closes. If no wait
    # is counted, Ruby renamed over the open file at once, and the comment
    # on FileSystemStore#replace is wrong.
    it "is rewritten by an update that waits for the reader" do
      opened = Queue.new
      reader = Thread.new do
        File.open(path, "rb", flags: File::SHARE_DELETE) do
          opened << true
          sleep 0.05
        end
      end

      opened.pop
      store.update(record.with(intent: "renewed"))
      reader.join

      aggregate_failures do
        expect(store.find(scope).intent).to eq("renewed")
        expect(naps).not_to be_empty
      end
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

  # A process of its own, started with Process.spawn rather than fork so
  # that this runs on Windows too, where the mutex is LockFileEx.
  #
  # @return [String] the script, given the checkout, the counter and the rounds
  def incrementer = <<~RUBY
    require "agent/lock"
    checkout, counter, rounds = ARGV
    store = Agent::Lock::Store::FileSystemStore.new(Agent::Lock::Tree.for(checkout))
    Integer(rounds).times do
      store.synchronize do
        value = File.read(counter).to_i
        sleep 0.001
        File.write(counter, (value + 1).to_s)
      end
    end
  RUBY

  # @return [Integer] the child's pid
  def spawn_incrementer(counter, rounds:)
    lib = File.expand_path("../../../../lib", __dir__)
    Process.spawn(RbConfig.ruby, "-I", lib, "-e", incrementer, checkout, counter, rounds.to_s)
  end
end
