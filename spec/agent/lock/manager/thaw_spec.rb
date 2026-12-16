# frozen_string_literal: true

# A lock is given up by whichever command gets to it first, and that command
# need not run in the checkout the lock froze its files in: a reap, a parent's
# `release-all` and a `resume` all reach locks taken in another worktree.
# `chflags` is stubbed as in freeze_spec, so what is asserted is which files
# the gem asks to thaw.
RSpec.describe Agent::Lock::Manager::Thaw, type: :checkout do
  let(:freeze) { Agent::Lock::Freeze }
  let(:luke) { manager_for("luke-backend") }
  let(:rey) { manager_in(elsewhere, "rey-frontend") }
  let(:frozen) { ["workflow/lib/cli.rb"] }
  let(:scope) { Agent::Lock::Scope.parse("workflow/**", tree: tree) }

  attr_reader :elsewhere

  around do |example|
    Dir.mktmpdir("agent-lock-worktree") do |dir|
      @elsewhere = File.join(File.realpath(dir), "other")
      example.run
    end
  end

  before do
    # Signing and hooks off: a developer's global config must not decide
    # whether a throwaway repository gets its one commit.
    git("add", ".")
    git("-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
        "-c", "core.hooksPath=/dev/null", "commit", "-q", "--no-verify", "-m", "root")
    git("worktree", "add", "-q", "-b", "other", elsewhere)
    allow(freeze).to receive_messages(supported?: true, run: true)
  end

  def git(*) = system("git", "-C", checkout, *, out: File::NULL, err: File::NULL)

  # @param dir [String] a checkout
  # @param id [String] the session this manager belongs to
  # @return [Agent::Lock::Manager]
  def manager_in(dir, id, parent: nil)
    env = { "AGENT_ID" => id, "AGENT_PARENT_ID" => parent }.compact
    Agent::Lock::Manager.new(tree: Agent::Lock::Tree.for(dir), identity: Agent::Lock::Identity.new(env: env))
  end

  # Points a holder's locks at a process that has exited.
  #
  # @param manager [Agent::Lock::Manager]
  def kill(manager)
    pid = Process.spawn("true")
    Process.wait(pid)
    manager.store.all.select { |record| record.agent_id == manager.identity.id }
           .each { |record| manager.store.update(record.with(pid: pid)) }
  end

  # A lock on this checkout's scope and branch that froze its files somewhere
  # else: in another checkout that was on this branch then, or on another
  # machine.
  #
  # @param changes [Hash] what the planted record says about itself
  # @return [Agent::Lock::Record]
  def plant(**changes)
    gone = Agent::Lock::Identity.new(env: { "AGENT_ID" => "agent-gone" })
    Agent::Lock::Record.build(scope: scope, tree: tree, identity: gone, intent: "freezing the installer")
                       .with(tree: elsewhere, tree_id: Agent::Lock::Locality.of(elsewhere), frozen_paths: frozen,
                             **changes)
                       .tap { |record| luke.store.create(record) }
  end

  def thawed_in(dir) = have_received(:run).with("nouchg", frozen.map { |rel| File.join(dir, rel) })

  describe "a lock frozen in another worktree" do
    before { rey.acquire("workflow/**", enforce: true) }

    it "thaws a dead holder's files there when it is reaped from here" do
      kill(rey)

      luke.reap

      expect(freeze).to thawed_in(elsewhere)
    end

    it "leaves this checkout's files of the same name frozen" do
      kill(rey)

      luke.reap

      expect(freeze).not_to thawed_in(checkout)
    end

    it "thaws them when the dead holder left notes, and the orphan lists none" do
      rey.note("workflow/**", "halfway")
      kill(rey)

      orphan = luke.list.record

      aggregate_failures do
        expect(freeze).to thawed_in(elsewhere)
        expect([orphan.status, orphan.frozen_paths]).to eq([Agent::Lock::Record::ORPHANED, []])
      end
    end

    # `rm -rf` cannot remove a frozen file, so a worktree that is gone has
    # nothing left to thaw, and is no reason to keep a dead holder's lock.
    it "drops the lock of a worktree removed since" do
      kill(rey)
      FileUtils.rm_rf(elsewhere)

      aggregate_failures do
        expect(luke.reap.map(&:agent_id)).to eq(["rey-frontend"])
        expect(luke.list.records).to be_empty
        expect(freeze).not_to have_received(:run).with("nouchg", anything)
      end
    end
  end

  it "thaws a sub-agent's files in its worktree when the parent releases everything from here" do
    manager_in(elsewhere, "luke-helper", parent: "luke-backend").acquire("workflow/**", enforce: true)

    luke.release_all

    expect(freeze).to thawed_in(elsewhere)
  end

  # Its files are out of reach, and its paths say nothing about this
  # machine's files, even when a checkout sits at the same path here.
  describe "a lock frozen on another machine" do
    def long_ago = "2000-01-01T00:00:00Z"

    it "thaws nothing here when it is reaped" do
      plant(**another_node, created_at: long_ago)

      aggregate_failures do
        expect(luke.reap.map(&:agent_id)).to eq(["agent-gone"])
        expect(freeze).not_to have_received(:run)
      end
    end

    # Another node's holder cannot be asked, so its lock is never orphaned
    # here: past its time limit it goes, notes and all, as its Redis key
    # would, and its frozen paths name files on that machine, not these.
    it "drops it past its time limit, notes and all, thawing nothing here" do
      plant(**another_node, created_at: long_ago).then do |record|
        luke.store.update(record.note("halfway").with(updated_at: long_ago))
      end

      aggregate_failures do
        expect(luke.list.records).to be_empty
        expect(freeze).not_to have_received(:run)
      end
    end
  end

  describe "resuming an orphan that froze its files somewhere else" do
    it "thaws them in the checkout that froze them" do
      plant(status: Agent::Lock::Record::ORPHANED)

      luke.resume("workflow/**")

      expect(freeze).to thawed_in(elsewhere)
    end

    it "does not take the list into this checkout" do
      plant(status: Agent::Lock::Record::ORPHANED)

      expect(luke.resume("workflow/**").record.frozen_paths).to be_empty
    end

    it "leaves this checkout's files alone when the resumed lock goes back" do
      plant(status: Agent::Lock::Record::ORPHANED, **another_node)
      luke.resume("workflow/**")

      luke.release("workflow/**")

      expect(freeze).not_to have_received(:run)
    end
  end
end
