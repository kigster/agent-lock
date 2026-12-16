# frozen_string_literal: true

RSpec.describe Agent::Lock::Identity do
  describe "where the name comes from" do
    it "takes AGENT_ID exactly as given, since a human set it on purpose" do
      expect(described_class.new(env: { "AGENT_ID" => "leah-researcher" }).id).to eq("leah-researcher")
    end

    it "falls back to the session, which survives a --resume" do
      identity = described_class.new(env: { "CLAUDE_SESSION_ID" => "01Tms9skZQfGQs4y" })

      expect(identity.id).to eq("session-01Tms9sk")
    end

    it "prefers AGENT_ID over the session when both are set" do
      identity = described_class.new(env: { "AGENT_ID" => "named", "CLAUDE_SESSION_ID" => "abcdefgh" })

      expect(identity.id).to eq("named")
    end
  end

  describe "the fingerprint, for a harness that exports neither" do
    subject(:identity) { described_class.new(env: {}) }

    # The bug this gem exists to fix: an agent runs each command in a shell of
    # its own, so an identity derived from this process cannot release what the
    # last one acquired.
    it "gives the same answer to two separate instances" do
      expect(identity.id).to eq(described_class.new(env: {}).id)
    end

    it "names the process it belongs to, so a human can recognise the holder" do
      expect(identity.id).to match(/\A[\w.-]+-[0-9a-f]{8}\z/)
    end

    # macOS reports a Claude Code background job's process title, spaces and all.
    it "keeps only the first word of a process title, so the id has no spaces" do
      allow(Agent::Lock::ProcessInfo).to receive(:command).and_return("claude bg-spare")

      expect(identity.id).to match(/\Aclaude-[0-9a-f]{8}\z/)
    end

    it "drops characters an id may not hold, falling back to agent when none are left" do
      allow(Agent::Lock::ProcessInfo).to receive(:command).and_return("(*)")

      expect(identity.id).to match(/\Aagent-[0-9a-f]{8}\z/)
    end

    it "carries the evidence a later run needs to ask whether it is still alive" do
      expect(identity.evidence).to include(:pid, :started_at, :host)
    end

    # The start time is hashed into the id, and `ps` prints it in the caller's
    # time zone: a session run under another TZ signed as somebody else and
    # no longer recognised its own locks.
    it "gives the same answer under another TZ" do
      ids = %w[America/Los_Angeles Asia/Kolkata].map do |zone|
        with_env("TZ" => zone) { described_class.new(env: {}).id }
      end

      expect(ids.uniq.size).to eq(1)
    end

    it "records the same start time under another TZ" do
      evidence = %w[America/Los_Angeles Asia/Kolkata].map do |zone|
        with_env("TZ" => zone) { described_class.new(env: {}).evidence[:started_at] }
      end

      expect(evidence.uniq.size).to eq(1)
    end
  end

  describe "#source" do
    it "is explicit for AGENT_ID" do
      expect(described_class.new(env: { "AGENT_ID" => "named" }).source).to eq(:explicit)
    end

    it "is the session for CLAUDE_SESSION_ID alone" do
      expect(described_class.new(env: { "CLAUDE_SESSION_ID" => "abcdefgh" }).source).to eq(:session)
    end

    it "is the fingerprint when neither is set" do
      expect(described_class.new(env: {}).source).to eq(:fingerprint)
    end
  end

  describe "the parent" do
    subject(:identity) { described_class.new(env: env) }

    let(:fingerprint) { described_class.new(env: {}).id }

    context "when a harness declares it" do
      let(:env) { { "AGENT_ID" => "sub", "AGENT_PARENT_ID" => "parent" } }

      its(:parent_id) { is_expected.to eq("parent") }
      its(:parent_source) { is_expected.to eq(:explicit) }
    end

    # A top-level service names itself and is nobody's child. Unset means
    # "work it out"; set and empty means "none".
    context "when AGENT_PARENT_ID is set and empty" do
      let(:env) { { "AGENT_ID" => "svc", "AGENT_PARENT_ID" => "" } }

      its(:parent_id) { is_expected.to be_nil }
      its(:parent_source) { is_expected.to eq(:none) }
    end

    context "when AGENT_PARENT_ID is only whitespace" do
      let(:env) { { "AGENT_ID" => "svc", "AGENT_PARENT_ID" => " " } }

      its(:parent_source) { is_expected.to eq(:none) }
    end

    context "when there is nothing to infer one from" do
      let(:env) { {} }

      its(:parent_source) { is_expected.to be_nil }
    end

    # Claude Code runs a sub-agent inside its parent's process and tells it
    # nothing, so a sub-agent's one distinguishing mark is the AGENT_ID it
    # was told to use. The session it runs in is, by elimination, its parent.
    context "when a sub-agent names itself and nothing else" do
      let(:env) { { "AGENT_ID" => "sub" } }

      its(:parent_id) { is_expected.to eq(fingerprint) }
      its(:parent_source) { is_expected.to eq(:inferred) }
    end

    context "when the session a sub-agent runs in has a session id" do
      let(:env) { { "AGENT_ID" => "sub", "CLAUDE_SESSION_ID" => "01Tms9skZQfGQs4y" } }

      its(:parent_id) { is_expected.to eq("session-01Tms9sk") }
    end

    context "when AGENT_ID is the session's own fingerprint" do
      let(:env) { { "AGENT_ID" => fingerprint } }

      its(:parent_id) { is_expected.to be_nil }
      its(:parent_source) { is_expected.to be_nil }
    end

    context "when nothing is named at all" do
      let(:env) { {} }

      its(:parent_id) { is_expected.to be_nil }
      its(:parent_source) { is_expected.to be_nil }
    end
  end

  # The walk up from the parent to the session's own process, past the
  # shells, against a fake Win32 layer so it runs on any platform. The walk
  # is memoized for the life of the process, so it is put back afterwards.
  describe "the session's own process" do
    let(:entry) { Agent::Lock::Platform::Windows::ProcessEntry }
    let(:shell) { Process.ppid }
    let(:table) do
      [entry.new(pid: shell, parent: 900, name: "pwsh.exe"),
       entry.new(pid: 900, parent: 4, name: "claude.exe"),
       entry.new(pid: 4, parent: 0, name: "System")]
    end
    let(:born) { { 4 => 1, 900 => 2, shell => 3 } }
    let(:api) do
      instance_double(Agent::Lock::Platform::Windows::Api, processes: table, boot_time: nil, machine_guid: nil)
    end

    before do
      allow(api).to receive(:created) { |pid| born[pid] }
      described_class.instance_variable_set(:@session_pid, nil)
      Agent::Lock::Platform.current = Agent::Lock::Platform::Windows.new(api: api)
    end

    after do
      Agent::Lock::Platform.current = nil
      described_class.instance_variable_set(:@session_pid, nil)
    end

    # Two snapshots in all: one for the whole walk, one for the start time
    # the evidence carries. Asked one question at a time, the walk alone took three.
    it "is the first ancestor that is not a shell, found from one snapshot" do
      aggregate_failures do
        expect(described_class.new(env: {}).evidence[:pid]).to eq(900)
        expect(api).to have_received(:processes).twice
      end
    end

    it "is the shell itself when its listed parent is a stranger started after it" do
      born[900] = 4

      expect(described_class.new(env: {}).evidence[:pid]).to eq(shell)
    end
  end
end
