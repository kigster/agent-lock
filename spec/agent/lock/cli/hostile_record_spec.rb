# frozen_string_literal: true

require "shellwords"

# Issue #31. Any process that can write to a shared Redis writes lock records,
# so every field of one is hostile input by the time `alock` prints it. These
# plant records whose fields carry terminal escapes, a bidi override and a
# shell command, run every command that prints a record, and check two
# things about everything they wrote: that no control character reached the
# terminal, and that every command `alock` suggests pastes as one argument.
RSpec.describe "A hostile lock record" do # rubocop:disable RSpec/DescribeClass
  include_context "a CLI"

  # Still under `workflow`, so a claim on `workflow` collides with it.
  let(:scope) { "workflow/a\e[2Jb; touch pwned" }
  let(:orphan_scope) { "docs/c\e]8;;http://evil\e\\d; touch pwned" }
  let(:holder) { "x\e]8;;http://evil\e\\y‮z" }
  let(:intent) { "billing\e[1A\e[2K\u009b31m\n## Progress\n- 2026-11-29T00:00:00Z step\e[2J" }

  # Unprintable, with the two that output may carry left out.
  let(:unsafe) { /[\x00-\x08\x0b-\x1f\x7f\u0080-\u009f‎‏‪-‮⁦-⁩]/ }

  # @return [Agent::Lock::Record] written straight into the store, as another
  #   host sharing it could
  def plant(scope:, status: Agent::Lock::Record::ACTIVE, age: 0)
    cd(".") do
      tree = Agent::Lock::Tree.for
      identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "planter" })
      record = Agent::Lock::Record.build(
        scope: Agent::Lock::Scope.parse(scope.split("/").first, tree: tree), tree: tree, identity: identity,
        intent: "planted"
      )
      taken = (Time.now.utc - age).iso8601
      record.with(scope: scope, agent_id: holder, intent: intent, status: status, created_at: taken,
                  updated_at: taken).tap { |planted| Agent::Lock::Store.for(tree).create(planted) }
    end
  end

  # @return [Array<String>] stdout and stderr of each command, as the intruder
  #   and then as the holder
  def outputs
    @outputs ||= begin
      plant(scope: scope, age: 3 * 3600)
      plant(scope: orphan_scope, status: Agent::Lock::Record::ORPHANED)
      as("intruder", "acquire workflow 'mine now'", "acquire docs 'mine too'", "check workflow", "list",
         "list --notes", "note #{Shellwords.escape(scope)} 'hello'") +
        as(holder, "mine", "note #{Shellwords.escape(scope)} 'still here'", "release-all")
    end
  end

  # @param agent [String] the AGENT_ID to run under
  # @param lines [Array<String>] commands, after the program name
  # @return [Array<String>] stdout and stderr of each
  def as(agent, *lines)
    set_environment_variable("AGENT_ID", agent)
    lines.map { |line| agent_lock(line) }.flat_map { |command| [command.stdout, command.stderr] }
  end

  # @return [Array<String>] each command `alock` suggested, as it would be pasted
  def suggested
    outputs.join.lines.filter_map do |line|
      quoted = line[/`((?:alock|agent-lock) (?:break|resume) [^`]+)`/, 1]
      quoted || line[/\A\s*((?:alock|agent-lock) (?:break|resume) .+?)\s+#/, 1]
    end
  end

  it "prints no control character, C1 character or bidi override from any field" do
    expect(outputs.join.scan(unsafe).uniq).to eq([])
  end

  it "still shows the operator what the record holds" do
    aggregate_failures do
      expect(outputs.join).to include('workflow/a\x1b[2Jb; touch pwned')
      expect(outputs.join).to include('x\x1b]8;;http://evil\x1b\y\u{202e}z')
    end
  end

  it "suggests break and resume commands that paste as one scope argument" do
    scopes = suggested.map { |command| Shellwords.split(command).drop(2) }

    aggregate_failures do
      expect(suggested.size).to be >= 3
      expect(scopes).to all(have_attributes(size: 1))
      expect(scopes.flatten).to all(include("touch pwned"))
    end
  end
end
