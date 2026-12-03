# frozen_string_literal: true

# `future` is stored as `future` when it is claimed before it exists, and as
# `future/**` once it is a directory. Both name one path, so a lock taken under
# either has to be found by the other.
RSpec.describe Agent::Lock::Manager, type: :checkout do
  subject(:luke) { manager_for("luke-backend") }

  let(:rey) { manager_for("rey-frontend") }
  let(:path) { File.join(checkout, "future") }

  shared_examples "a lock still reached by its path" do
    it "is released by its holder" do
      aggregate_failures do
        expect(luke.release("future").status).to eq(:released)
        expect(rey.acquire("future").status).to eq(:acquired)
      end
    end

    it "is refused to another session, not reported missing" do
      expect(rey.release("future").status).to eq(:refused)
    end

    it "is broken by the command `check` recommends" do
      aggregate_failures do
        expect(rey.check("future").status).to eq(:held)
        expect(rey.break_lock("future").status).to eq(:broken)
        expect(rey.check("future").status).to eq(:free)
      end
    end

    it "takes a note" do
      expect(luke.note("future", "halfway").status).to eq(:noted)
    end

    it "is resumed once its holder has died" do
      luke.note("future", "halfway")
      luke.store.all.each { |record| luke.store.update(record.with(status: Agent::Lock::Record::ORPHANED)) }

      aggregate_failures do
        expect(rey.resume("future").status).to eq(:resumed)
        expect(rey.list.records.map { |record| [record.agent_id, record.scope] })
          .to eq([["rey-frontend", Agent::Lock::Scope.parse("future", tree: tree).to_s]])
      end
    end

    it "is already its holder's, rather than a second lock on the same path" do
      aggregate_failures do
        expect(luke.check("future").status).to eq(:mine)
        expect(luke.acquire("future").status).to eq(:already_mine)
        expect(luke.mine.records.size).to eq(1)
      end
    end

    it "covers the files inside, so they need no second lock that outlives the first" do
      aggregate_failures do
        expect(luke.check("future/a.rb").status).to eq(:mine)
        expect(luke.acquire("future/a.rb").status).to eq(:already_mine)
        luke.release("future")
        expect(rey.acquire("future").status).to eq(:acquired)
      end
    end

    it "is interrupted work to whoever claims it after its holder died, not a free path" do
      luke.note("future", "halfway")
      luke.store.all.each { |record| luke.store.update(record.with(status: Agent::Lock::Record::ORPHANED)) }

      aggregate_failures do
        expect(rey.acquire("future").status).to eq(:interrupted)
        rey.resume("future")
        rey.release("future")
        expect(luke.acquire("future").status).to eq(:acquired)
      end
    end

    it "is not a child's to claim whole, since its parent's release would drop it" do
      expect(manager_for("luke-child", parent: "luke-backend").acquire("future").status).to eq(:parent_scope)
    end

    # 4.0.0 granted the claim refused above, so its lock may still be in a store.
    it "is the child's own when 4.0.0 granted it under its parent's lock" do
      child = manager_for("luke-child", parent: "luke-backend")
      scope = Agent::Lock::Scope.parse("future", tree: tree)
      child.store.create(Agent::Lock::Record.build(scope:, tree:, identity: child.identity, intent: "from 4.0.0"))

      expect(child.acquire("future").status).to eq(:already_mine)
    end
  end

  context "when the path was claimed first and became a directory later" do
    before do
      luke.acquire("future")
      FileUtils.mkdir_p(path)
    end

    it_behaves_like "a lock still reached by its path"
  end

  context "when the path was a directory when claimed and is gone now" do
    before do
      FileUtils.mkdir_p(path)
      luke.acquire("future")
      FileUtils.rmdir(path)
    end

    it_behaves_like "a lock still reached by its path"
  end
end
