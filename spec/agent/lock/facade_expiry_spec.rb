# frozen_string_literal: true

# The 5.0 additions to the Ruby API: `ttl:`, `renew`, `release_all(dry_run:)`,
# and a `release` and `break_lock` that refuse to guess between branches.
RSpec.describe Agent::Lock::Facade, type: :checkout do
  subject(:facade) { described_class.new(strategies: %w[file], agent_id: "luke-backend", ttl: "2h") }

  after { Agent::Lock.reset_facades! }

  it "writes the facade's ttl: into every lock, and a call's ttl: over it" do
    first = facade.acquire("workflow/a.rb", dir: checkout).record.ttl
    second = facade.acquire("workflow/b.rb", dir: checkout, ttl: 600).record.ttl

    expect([first, second]).to eq([7200, 600])
  end

  it "refuses a ttl: of forever when it is built" do
    expect { described_class.new(strategies: %w[file], ttl: 0) }
      .to raise_error(Agent::Lock::Error, /ttl: "0" is too short/)
  end

  it "renews, and refuses a scope nobody holds" do
    facade.acquire("workflow/**", dir: checkout)

    aggregate_failures do
      expect(facade.renew(dir: checkout).status).to eq(:renewed)
      expect { facade.renew("docs/**", dir: checkout) }.to raise_error(Agent::Lock::Refused, /NOT LOCKED/)
    end
  end

  # On whichever backend the suite runs, so both are covered.
  describe "#renew with no scope, holding nothing in this store" do
    subject(:facade) { described_class.new(strategies: [backend], agent_id: "luke-backend") }

    let(:backend) { ENV.fetch("AGENT_LOCK_BACKEND", "file") }

    it "returns :none_held with code 1 rather than raising" do
      result = facade.renew(dir: checkout)

      expect([result.status, result.records, result.code]).to eq([:none_held, [], 1])
    end

    it "still returns :renewed, code 0, once it holds a lock" do
      facade.acquire("workflow/**", dir: checkout)

      result = facade.renew(dir: checkout)

      expect([result.status, result.records.size, result.code]).to eq([:renewed, 1, 0])
    end
  end

  it "previews release_all" do
    facade.acquire("workflow/**", dir: checkout)

    expect([facade.release_all(dry_run: true, dir: checkout).records.size, facade.list(dir: checkout).records.size])
      .to eq([1, 1])
  end

  # Locks on `docs/**` taken on two other branches of this repository.
  #
  # @param holder [String]
  # @return [void]
  def plant_on_two_branches(holder)
    store = Agent::Lock::Store::FileSystemStore.new(tree)
    %w[feature-x feature-y].each do |branch|
      record = Agent::Lock::Record.build(scope: Agent::Lock::Scope.parse("docs/**", tree: tree), tree: tree,
                                         identity: Agent::Lock::Identity.new(env: { "AGENT_ID" => holder }),
                                         intent: "x")
      store.create(record.with(id: "docs-#{branch}", branch: branch, tree: "/gone/#{branch}", tree_id: nil))
    end
  end

  it "refuses to release your locks on a path two branches hold, and releases the one named" do
    plant_on_two_branches("luke-backend")

    aggregate_failures do
      expect { facade.release("docs/**", dir: checkout) }
        .to raise_error(Agent::Lock::Refused, /AMBIGUOUS.*feature-x, feature-y.*pass branch:/)
      expect(facade.release("docs/**", dir: checkout, branch: "feature-x").status).to eq(:released)
    end
  end

  it "refuses to break a path two branches hold, and breaks the one named" do
    plant_on_two_branches("b")

    aggregate_failures do
      expect { facade.break_lock("docs/**", dir: checkout) }
        .to raise_error(Agent::Lock::Refused, /AMBIGUOUS.*feature-x, feature-y.*branch:/)
      expect(facade.break_lock("docs/**", dir: checkout, branch: "feature-x").status).to eq(:broken)
    end
  end
end
