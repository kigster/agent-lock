# frozen_string_literal: true

# Every lock has a time limit, counted from its holder's last touch, and a
# holder that provably no longer runs ends it early. See Record#expired?.
RSpec.describe Agent::Lock::Manager, type: :checkout do
  subject(:luke) { manager_for("luke-backend") }

  let(:rey) { manager_for("rey-frontend") }
  let(:limit) { Agent::Lock::Ttl::DEFAULT }
  let(:past_limit) { limit + Agent::Lock::Record::CLOCK_SKEW + 1 }

  after { Agent::Lock::Platform.current = nil }

  # @param manager [Agent::Lock::Manager]
  # @yieldparam record [Agent::Lock::Record]
  def rewrite(manager)
    manager.store.all.select { |record| record.agent_id == manager.identity.id }
           .each { |record| manager.store.update(yield(record)) }
  end

  # @return [Integer] the pid of a process that has exited
  def dead_pid
    pid = Process.spawn("true")
    Process.wait(pid)
    pid
  end

  # This machine's process table, with node reads that answer as told.
  #
  # @return [Agent::Lock::Platform::Posix]
  def node_reading(machine:, boot_session:)
    Agent::Lock::Platform::Posix.new.tap do |platform|
      allow(platform).to receive_messages(machine: machine, boot_session: boot_session)
    end
  end

  describe "the time limit" do
    it "is four hours by default, written into the lock" do
      expect(luke.acquire("workflow/**").record.ttl).to eq(limit)
    end

    it "comes from AGENT_LOCK_TTL_SECONDS, and from ttl: before that" do
      from_env = with_env("AGENT_LOCK_TTL_SECONDS" => "1h") { manager_for("a").acquire("workflow/a.rb").record.ttl }
      given = with_env("AGENT_LOCK_TTL_SECONDS" => "1h") { manager_for("b", ttl: "90m").acquire("workflow/b.rb") }

      expect([from_env, given.record.ttl]).to eq([3600, 5400])
    end

    it "refuses forever" do
      expect { manager_for("a", ttl: "0") }.to raise_error(Agent::Lock::Error, /minimum is 60 seconds/)
    end

    # #84: an agent run by a long-lived daemon records the daemon's pid,
    # which outlives the agent by days.
    it "ends a live holder's lock once it is untouched past its limit" do
      luke.acquire("workflow/**")
      travel(past_limit)

      aggregate_failures do
        expect(rey.reap.map(&:scope)).to eq(["workflow/**"])
        expect(rey.acquire("workflow/**").status).to eq(:acquired)
      end
    end

    # What a holder sees: a lapsed lock the sweep has not removed yet is over.
    it "answers not found to a note on a lapsed lock, and does not bring it back" do
      luke.acquire("workflow/**")
      travel(past_limit)

      expect([luke.note("workflow/**", "late").status, rey.list.records]).to eq([:not_found, []])
    end

    it "drops a lapsed lock with notes in it, as Redis drops its key" do
      luke.acquire("workflow/**")
      luke.note("workflow/**", "halfway")
      travel(past_limit)

      expect(rey.list.records).to be_empty
    end

    it "drops an orphan once its limit has run out since it was orphaned" do
      luke.acquire("workflow/**")
      luke.note("workflow/**", "halfway")
      rewrite(luke) { |record| record.with(pid: dead_pid) }
      orphaned = rey.list.record.status
      travel(past_limit)

      expect([orphaned, rey.list.records]).to eq([Agent::Lock::Record::ORPHANED, []])
    end

    {
      "acquiring the same scope again" => ->(manager) { manager.acquire("workflow/**") },
      "a note" => ->(manager) { manager.note("workflow/**", "still going") },
      "a renew" => ->(manager) { manager.renew("workflow/**") }
    }.each do |touch, run|
      it "starts over with #{touch}" do
        luke.acquire("workflow/**")
        travel(limit - 60)
        run.call(luke)
        travel((limit * 2) - 120)

        expect(rey.reap).to be_empty
      end
    end
  end

  describe "#renew" do
    it "renews every lock the session signed, with no scope" do
      luke.acquire("workflow/a.rb")
      luke.acquire("workflow/b.rb")

      result = luke.renew

      expect([result.status, result.records.map(&:scope).sort]).to eq([:renewed, %w[workflow/a.rb workflow/b.rb]])
    end

    it "takes a new limit when given one" do
      luke.acquire("workflow/**")

      expect(manager_for("luke-backend", ttl: "8h").renew("workflow/**").record.ttl).to eq(28_800)
    end

    it "keeps the lock's own limit when given none" do
      manager_for("luke-backend", ttl: "2h").acquire("workflow/**")

      expect(luke.renew("workflow/**").record.ttl).to eq(7200)
    end

    it "does not renew a sub-agent's lock, so a parent cannot keep a stuck child's claim alive" do
      manager_for("child", parent: "luke-backend").acquire("workflow/**")

      expect(luke.renew.records).to be_empty
    end

    # Renewing nothing is what a bare renew in the wrong store looks like.
    it "says none held, and exits 1, when the session holds nothing here to renew" do
      rey.acquire("workflow/**")

      result = luke.renew

      expect([result.status, result.records, result.code]).to eq([:none_held, [], 1])
    end

    it "exits 0 for a bare renew that renewed one lock" do
      luke.acquire("workflow/**")

      expect([luke.renew.status, luke.renew.code]).to eq([:renewed, 0])
    end

    it "says not found, refused, or interrupted" do
      rey.acquire("workflow/a.rb")
      luke.acquire("workflow/b.rb")
      luke.note("workflow/b.rb", "halfway")
      rewrite(luke) { |record| record.with(pid: dead_pid) }

      statuses = %w[workflow/c.rb workflow/a.rb workflow/b.rb].map { luke.renew(it).status }

      expect(statuses).to eq(%i[not_found refused interrupted])
    end
  end

  # A Redis key can expire on the server, or be deleted by another
  # repository's `release-all`, between the read and the write that touches
  # it. The write must not bring it back.
  describe "a lock that goes away before it is written back" do
    before do
      luke.acquire("workflow/**")
      allow(luke.store).to receive(:update).and_wrap_original do |update, record|
        luke.store.delete(record)
        update.call(record)
      end
    end

    it "stays gone after a renew, which finds nothing to renew" do
      expect([luke.renew("workflow/**").status, luke.store.all]).to eq([:not_found, []])
    end

    it "is left out of a renew of every lock, which then renewed nothing" do
      expect([luke.renew.status, luke.renew.records]).to eq([:none_held, []])
    end

    it "stays gone after a note, which says it is not locked" do
      expect([luke.note("workflow/**", "halfway").status, luke.store.all]).to eq([:not_found, []])
    end

    it "is taken afresh by an acquire of the same scope" do
      expect([luke.acquire("workflow/**").status, luke.store.all.size]).to eq([:acquired, 1])
    end
  end

  # #88: a lock is judged by the node that took it, not by its host name.
  describe "the node a holder ran on" do
    it "ends the lock at once when the same boot session finds its pid dead" do
      luke.acquire("workflow/**")
      rewrite(luke) { |record| record.with(pid: dead_pid) }

      expect(rey.reap.map(&:scope)).to eq(["workflow/**"])
    end

    it "ends it at once when this machine has booted again since" do
      luke.acquire("workflow/**")
      rewrite(luke) { |record| record.with(boot_session: "an-earlier-boot") }

      expect(rey.reap.map(&:scope)).to eq(["workflow/**"])
    end

    # A `session_name:` session is tied to no process, and is documented to
    # survive any restart of the host until its time limit.
    it "leaves a lock with no pid to its limit when this machine has booted again since" do
      named = described_class.new(tree: tree, identity: Agent::Lock::Identity.new(session_name: "plan-007"))
      taken = named.acquire("workflow/**").record
      named.store.update(taken.with(boot_session: "an-earlier-boot"))
      kept = rey.reap
      travel(past_limit)

      expect([taken.pid, kept, rey.reap.map(&:scope)]).to eq([nil, [], ["workflow/**"]])
    end

    it "leaves another machine's lock to its limit, live pid or dead" do
      luke.acquire("workflow/**")
      rewrite(luke) { |record| record.with(**another_node, pid: dead_pid) }
      kept = rey.reap
      travel(past_limit)

      expect([kept, rey.reap.map(&:scope)]).to eq([[], ["workflow/**"]])
    end

    it "leaves a lock to its limit when this node's identity cannot be read" do
      luke.acquire("workflow/**")
      rewrite(luke) { |record| record.with(pid: dead_pid) }
      Agent::Lock::Platform.current = node_reading(machine: nil, boot_session: nil)
      kept = rey.reap
      travel(past_limit)

      expect([kept, rey.reap.map(&:scope)]).to eq([[], ["workflow/**"]])
    end

    it "does not take two machines with one host name for one" do
      luke.acquire("workflow/**")
      rewrite(luke) { |record| record.with(**another_node(Socket.gethostname), pid: dead_pid) }

      expect(rey.reap).to be_empty
    end

    # A 4.x lock names neither its machine nor its boot session, nor a limit.
    context "with a lock an older gem wrote" do
      before do
        luke.acquire("workflow/**")
        rewrite(luke) { |record| record.with(machine: nil, boot_session: nil, ttl: nil, pid: dead_pid) }
      end

      it "leaves it to the default limit" do
        kept = rey.reap
        travel(past_limit)

        expect([kept, rey.reap.map(&:scope)]).to eq([[], ["workflow/**"]])
      end

      it "is not reaped by a reader whose --ttl is shorter than the default" do
        travel(120)

        taken = manager_for("rey-frontend", ttl: "1m").acquire("docs/b.md").status

        expect([taken, luke.list.records.map(&:scope)]).to eq([:acquired, %w[docs/b.md workflow/**]])
      end

      it "is kept as long as a reader's own longer limit" do
        travel(limit + 60)

        expect(manager_for("rey-frontend", ttl: "8h").reap).to be_empty
      end

      it "still releases it with release-all" do
        expect(luke.release_all.records.map(&:scope)).to eq(["workflow/**"])
      end
    end
  end

  # #89: a platform that cannot tell must never read as "the holder is gone".
  describe "on a platform it does not know" do
    before { Agent::Lock::Platform.current = Agent::Lock::Platform::Unknown.new }

    it "keeps a lock until its limit, then lets it go" do
      luke.acquire("workflow/**")
      kept = rey.reap.map(&:scope)
      held = rey.acquire("workflow/a.rb").status
      travel(past_limit)

      expect([kept, held, rey.reap.map(&:scope)]).to eq([[], :held, ["workflow/**"]])
    end
  end
end
