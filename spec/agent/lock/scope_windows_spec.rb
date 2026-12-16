# frozen_string_literal: true

# On Windows a backslash is a path separator, not a glob escape.
RSpec.describe Agent::Lock::Scope, type: :checkout do
  around do |example|
    Agent::Lock::Platform.current = Agent::Lock::Platform::Windows.new(api: Object.new)
    example.run
  ensure
    Agent::Lock::Platform.current = nil
  end

  it "reads a scope typed with backslashes on Windows as the same scope" do
    aggregate_failures do
      expect(described_class.parse('workflow\lib\**', tree: tree).pattern).to eq("workflow/lib/**")
      expect(described_class.parse('workflow\lib', tree: tree).pattern).to eq("workflow/lib/**")
    end
  end
end
