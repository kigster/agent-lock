# frozen_string_literal: true

require "digest"

# A lock on `README.md` used to say nothing to an agent asking for
# `readme.md`, which on the filesystem most checkouts live on is the same
# file. Both were told they held it. The store is the real one, on whichever
# backend the suite is pinned to, and nothing here stubs the filesystem.
RSpec.describe Agent::Lock::Manager, type: :checkout do
  subject(:luke) { manager_for("luke-backend") }

  let(:rey) { manager_for("rey-frontend") }

  # A lock as 4.0.0 wrote it, put in the store without asking the manager,
  # which is how two of them on one file came to stand side by side.
  #
  # @param manager [Agent::Lock::Manager] the holder
  # @param path [String]
  # @return [Agent::Lock::Record]
  def planted(manager, path)
    scope = Agent::Lock::Scope.parse(path, tree: tree)
    record = Agent::Lock::Record.build(scope: scope, tree: tree, identity: manager.identity, intent: "from 4.0.0")
    manager.store.create(record)
    record
  end

  # The holder dies with a note written, which is what leaves an orphan.
  #
  # @param manager [Agent::Lock::Manager]
  # @param path [String]
  # @return [void]
  def orphan(manager, path)
    manager.note(path, "halfway")
    pid = Process.spawn("true")
    Process.wait(pid)
    manager.store.all.each { |record| manager.store.update(record.with(pid: pid)) }
    manager.reap
  end

  describe "a file asked for in another case" do
    before { luke.acquire("docs/README.md", intent: "rewriting the introduction") }

    it "is refused to another session, which is told who has it" do
      result = rey.acquire("docs/readme.md")

      aggregate_failures do
        expect(result.status).to eq(:held)
        expect(result.record.agent_id).to eq("luke-backend")
        expect(result.record.scope).to eq("docs/README.md")
      end
    end

    it "is refused when the directory above it is what differs" do
      expect(rey.acquire("DOCS/README.md").status).to eq(:held)
    end

    it "is refused to a session asking for everything under its directory" do
      expect(rey.acquire("Docs/**").status).to eq(:held)
    end

    it "is reported held to another session that only checks" do
      expect(rey.check("docs/Readme.md").status).to eq(:held)
    end

    it "is the holder's own already, and no second lock is written" do
      result = luke.acquire("docs/readme.md")

      aggregate_failures do
        expect(result.status).to eq(:already_mine)
        expect(luke.list.records.map(&:scope)).to eq(["docs/README.md"])
      end
    end

    it "is released by its holder, however the name is typed" do
      result = luke.release("DOCS/readme.md")

      aggregate_failures do
        expect(result.status).to eq(:released)
        expect(luke.list.records).to be_empty
        expect(rey.acquire("docs/readme.md").status).to eq(:acquired)
      end
    end

    it "is not released by anybody else" do
      aggregate_failures do
        expect(rey.release("docs/readme.md").status).to eq(:refused)
        expect(luke.list.records.map(&:scope)).to eq(["docs/README.md"])
      end
    end

    it "takes its holder's notes" do
      result = luke.note("docs/readme.md", "introduction done")

      aggregate_failures do
        expect(result.status).to eq(:noted)
        expect(luke.list.record.intent).to include("introduction done")
      end
    end

    it "is broken by whoever decides to" do
      aggregate_failures do
        expect(rey.break_lock("docs/readme.md").status).to eq(:broken)
        expect(rey.list.records).to be_empty
      end
    end

    it "is still told apart from a different file" do
      expect(rey.acquire("docs/readme.txt").status).to eq(:acquired)
    end
  end

  # The lock id is made from the scope as it was typed, and 4.0.0 locks are
  # filed under it. Folding it would have hidden every one of them whose
  # scope has an upper-case letter from `release`, `note` and `resume`.
  describe "what the lock is filed under" do
    it "is made from the scope as it was typed, as 4.0.0 made it" do
      record = luke.acquire("docs/README.md").record
      digest = Digest::SHA256.hexdigest("#{tree.lock_key}\0docs/README.md")[0, 8]

      aggregate_failures do
        expect(record.id).to eq("docs-README.md-#{digest}")
        expect(record.scope).to eq("docs/README.md")
      end
    end

    it "is where the store still finds it by the name it was typed in" do
      luke.acquire("docs/README.md")

      aggregate_failures do
        expect(luke.store.find(Agent::Lock::Scope.new("docs/README.md")).agent_id).to eq("luke-backend")
        expect(luke.store.find(Agent::Lock::Scope.new("docs/readme.md"))).to be_nil
      end
    end
  end

  # What 4.0.0 could leave behind: two live locks on one file.
  describe "two locks 4.0.0 wrote on one file" do
    before do
      planted(luke, "docs/README.md")
      planted(rey, "docs/readme.md")
    end

    it "are both in the way of a third session" do
      result = manager_for("leia-docs").acquire("docs/Readme.md")

      aggregate_failures do
        expect(result.status).to eq(:held)
        expect(result.records.map(&:agent_id)).to contain_exactly("luke-backend", "rey-frontend")
      end
    end

    it "are each released by their own holder, whichever name it types" do
      aggregate_failures do
        expect(luke.release("docs/readme.md").record.scope).to eq("docs/README.md")
        expect(rey.release("docs/README.md").record.scope).to eq("docs/readme.md")
        expect(luke.list.records).to be_empty
      end
    end

    it "are reaped once their holders are gone" do
      pid = Process.spawn("true")
      Process.wait(pid)
      luke.store.all.each { |record| luke.store.update(record.with(pid: pid)) }

      aggregate_failures do
        expect(luke.reap.map(&:scope)).to contain_exactly("docs/README.md", "docs/readme.md")
        expect(luke.list.records).to be_empty
      end
    end
  end

  describe "interrupted work asked for in another case" do
    before do
      luke.acquire("docs/README.md", intent: "rewriting the introduction")
      orphan(luke, "docs/README.md")
    end

    # Filed under the name the resumer typed, the lock would still say the
    # name it was taken under, and neither name would find it afterwards.
    it "is resumed under the name it was taken in, where that name still finds it" do
      result = rey.resume("docs/readme.md")

      aggregate_failures do
        expect(result.status).to eq(:resumed)
        expect(result.record.scope).to eq("docs/README.md")
        expect(result.record.intent).to include("halfway")
        expect(rey.store.find(Agent::Lock::Scope.new("docs/README.md")).agent_id).to eq("rey-frontend")
        expect(rey.list.records.size).to eq(1)
      end
    end

    # #82: acquire took a second lock beside the orphan, and a resume after
    # it left one agent holding two locks on one file.
    it "is reported to an acquire in another case, naming the lock it is under" do
      result = rey.acquire("docs/readme.md")

      aggregate_failures do
        expect([result.status, result.record.scope]).to eq([:interrupted, "docs/README.md"])
        expect(rey.list.records.size).to eq(1)
      end
    end

    # #4939891371: acquire named this branch's orphan, while resume took the
    # first orphan of any branch, in whatever order the store listed them.
    context "with another branch's orphan in this checkout, in a third case" do
      before do
        scope = Agent::Lock::Scope.parse("docs/Readme.md", tree: tree)
        stray = Agent::Lock::Record.build(scope: scope, tree: tree, identity: luke.identity, intent: "elsewhere")
        luke.store.create(stray.with(branch: "feature-x", status: Agent::Lock::Record::ORPHANED))
      end

      %i[as_listed reversed].each do |order|
        it "resumes the work acquire reports, whichever the store lists first (#{order})" do
          listed = ->(all) { order == :reversed ? all.call.reverse : all.call }
          allow(rey.store).to receive(:all).and_wrap_original(&listed)
          reported = rey.acquire("docs/readme.md").record.scope

          expect([reported, rey.resume("docs/readme.md").record.scope]).to eq(["docs/README.md", "docs/README.md"])
        end
      end
    end

    it "is a claim again once resumed, in either case" do
      rey.resume("docs/readme.md")

      aggregate_failures do
        expect(manager_for("leia-docs").acquire("docs/readme.md").status).to eq(:held)
        expect(rey.release("docs/README.md").status).to eq(:released)
      end
    end
  end

  # The reproduction from the issue, on the filesystem it was found on.
  it "does not hand one file to two agents under two names, where the filesystem has one" do
    skip "#{checkout} is on a case-sensitive filesystem, where these are two files" unless case_insensitive?(checkout)

    File.write(File.join(checkout, "README.md"), "# stub\n")
    luke.acquire("README.md", intent: "a")

    aggregate_failures do
      expect(File.exist?(File.join(checkout, "readme.md"))).to be(true)
      expect(rey.acquire("readme.md", intent: "b").status).to eq(:held)
    end
  end
end
