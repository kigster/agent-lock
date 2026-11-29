# frozen_string_literal: true

require "yaml"

# How a holder's start time is recorded, and what becomes of the locks the
# released 4.0.0 gem wrote. That gem stored `ps -o lstart=` as printed, in the
# holder's own time zone and locale, under `started`. The locks below are
# rewritten into that shape in the real store.
RSpec.describe Agent::Lock::Manager, type: :checkout do
  subject(:luke) { manager_for("luke-backend") }

  let(:rey) { manager_for("rey-frontend") }

  # @param pid [Integer]
  # @param zone [String] the TZ the 4.0.0 gem ran under
  # @return [String] what it stored as `started`
  def lstart_of(pid, zone)
    with_env("TZ" => zone) { IO.popen(["ps", "-p", pid.to_s, "-o", "lstart="], err: File::NULL, &:read).strip }
  end

  # @return [Integer] the pid of a process that has exited
  def dead_pid
    Process.spawn("true").tap { |pid| Process.wait(pid) }
  end

  # Rewrites a holder's locks into the record a 4.0.0 gem would have left.
  #
  # @param manager [Agent::Lock::Manager] the holder
  # @yieldparam record [Agent::Lock::Record]
  # @yieldreturn [Hash] the fields 4.0.0 wrote differently
  def as_the_old_gem_wrote(manager)
    manager.store.all.select { |record| record.agent_id == manager.identity.id }.each do |record|
      manager.store.update(record.with(started_at: nil, **yield(record)))
    end
  end

  # @param manager [Agent::Lock::Manager] who is looking
  # @param zone [String] the TZ it looks under
  # @return [Array<String>] the scopes still held
  def held(manager, zone)
    with_env("TZ" => zone) { manager.list.records.select(&:active?).map(&:scope) }
  end

  it "still lists, under another TZ, a lock a live holder took" do
    with_env("TZ" => "America/Los_Angeles") { rey.acquire("workflow/**") }

    expect(held(luke, "Asia/Kolkata")).to eq(["workflow/**"])
  end

  it "records the start time under started_at, and nothing under started" do
    record = rey.acquire("workflow/**").record
    front = YAML.safe_load(record.to_markdown.split(/^---\s*$/)[1])

    aggregate_failures do
      expect(front["started_at"]).to eq(Agent::Lock::ProcessInfo.started_at(record.pid))
      expect(front).not_to have_key("started")
    end
  end

  describe "a lock written by a 4.0.0 gem" do
    before { rey.acquire("workflow/**") }

    it "is kept while its holder lives, read under the TZ it was written in" do
      as_the_old_gem_wrote(rey) { |record| { started: lstart_of(record.pid, "America/Los_Angeles") } }

      expect(held(luke, "America/Los_Angeles")).to eq(["workflow/**"])
    end

    it "is kept while its holder lives, read under another TZ" do
      as_the_old_gem_wrote(rey) { |record| { started: lstart_of(record.pid, "America/Los_Angeles") } }

      expect(held(luke, "UTC")).to eq(["workflow/**"])
    end

    it "is reaped once its holder is dead" do
      as_the_old_gem_wrote(rey) { |record| { pid: dead_pid, started: lstart_of(record.pid, "America/Los_Angeles") } }

      expect(held(luke, "America/Los_Angeles")).to be_empty
    end

    it "is reaped when its pid now belongs to another process" do
      as_the_old_gem_wrote(rey) { { started: "Thu Nov 26 09:15:07 2026" } }

      expect(held(luke, "America/Los_Angeles")).to be_empty
    end

    it "is left to the pid alone when it names no start time" do
      as_the_old_gem_wrote(rey) { { started: nil } }

      expect(held(luke, "UTC")).to eq(["workflow/**"])
    end

    it "carries only the new start time once it is resumed" do
      rey.note("workflow/**", "halfway")
      as_the_old_gem_wrote(rey) { { pid: dead_pid, started: "Thu Nov 26 09:15:07 2026" } }

      record = luke.resume("workflow/**").record

      expect([record.started, record.started_at]).to eq([nil, Agent::Lock::ProcessInfo.started_at(record.pid)])
    end
  end
end
