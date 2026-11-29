# frozen_string_literal: true

require "digest"

# Lower-casing a repository's name gives a checkout whose remote has an
# upper-case letter a new lock key. The locks 4.0.0 took there are still in
# the directory this version reads, under the old key and the id made from it.
#
# Pinned to the file store whatever the suite runs on: in Redis the old key
# sits under another label, which nothing reads any more.
RSpec.describe Agent::Lock::Manager, type: :checkout do
  subject(:luke) { manager_for("luke-backend") }

  let(:rey) { manager_for("rey-frontend") }
  let(:old_repo) { "github.com/Acme/App" }

  around { |example| with_env("AGENT_LOCK_BACKEND" => "file") { example.run } }

  before do
    scope = Agent::Lock::Scope.parse("workflow/**", tree: tree)
    digest = Digest::SHA256.hexdigest("#{old_repo}@main\0#{scope}")[0, 8]
    record = Agent::Lock::Record.build(scope: scope, tree: tree, identity: luke.identity, intent: "from 4.0.0")
    luke.store.create(record.with(id: "#{scope.slug}-#{digest}", repo: old_repo))
  end

  it "still stands in the way, in the checkout that took it" do
    result = rey.acquire("workflow/lib/cli.rb")

    aggregate_failures do
      expect(result.status).to eq(:held)
      expect(result.record.repo).to eq(old_repo)
    end
  end

  it "is still its holder's to release" do
    aggregate_failures do
      expect(luke.acquire("workflow/**").status).to eq(:already_mine)
      expect(luke.release("workflow/**").status).to eq(:released)
      expect(luke.list.records).to be_empty
    end
  end

  it "is still broken by whoever decides to" do
    aggregate_failures do
      expect(rey.break_lock("workflow/**").status).to eq(:broken)
      expect(rey.list.records).to be_empty
    end
  end
end
