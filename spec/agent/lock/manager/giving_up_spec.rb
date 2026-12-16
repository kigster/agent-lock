# frozen_string_literal: true

# GivingUp on its own: a store, an identity, a lookup and a `drop`, and no
# Manager around it. What it drops goes through `drop`, never the store
# directly, so the thawing a Manager does on the way out is not skipped.
RSpec.describe Agent::Lock::Manager::GivingUp, type: :checkout do
  subject(:giving_up) { described_class.new(store, identity: identity("luke"), lookup:, drop:) }

  let(:store) { Agent::Lock::Store::FileSystemStore.new(tree) }
  let(:lookup) { Agent::Lock::Manager::Lookup.new(tree, store) }
  let(:dropped) { [] }
  let(:drop) do
    lambda do |record|
      dropped << record.scope
      store.delete(record)
    end
  end

  # @param id [String]
  # @return [Agent::Lock::Identity]
  def identity(id) = Agent::Lock::Identity.new(env: { "AGENT_ID" => id })

  # @param path [String]
  # @return [Agent::Lock::Scope]
  def scope(path) = Agent::Lock::Scope.parse(path, tree: tree)

  # @param path [String]
  # @param holder [String]
  # @return [Agent::Lock::Record]
  def take(path, holder)
    Agent::Lock::Record.build(scope: scope(path), tree: tree, identity: identity(holder), intent: "work")
                       .tap { store.create(it) }
  end

  it "releases the caller's own lock through drop" do
    take("workflow/**", "luke")

    expect([giving_up.release(scope("workflow/**")).first, dropped]).to eq([:released, ["workflow/**"]])
  end

  it "refuses somebody else's lock, and drops nothing" do
    take("workflow/**", "rey")

    expect([giving_up.release(scope("workflow/**")).first, dropped]).to eq([:refused, []])
  end

  it "answers :not_found for a path nobody holds" do
    expect(giving_up.release(scope("workflow/**"))).to eq([:not_found, []])
  end

  it "releases every lock the caller holds, and nobody else's" do
    take("workflow/**", "luke")
    take("docs/**", "luke")
    take("spec/**", "rey")

    expect([giving_up.release_all.first, dropped.sort]).to eq([:released, %w[docs/** workflow/**]])
  end

  it "drops nothing on a dry run" do
    take("workflow/**", "luke")

    expect([giving_up.release_all(dry_run: true).last.size, dropped]).to eq([1, []])
  end

  it "breaks anybody's lock" do
    take("workflow/**", "rey")

    expect(giving_up.break_lock(scope("workflow/**")).first).to eq(:broken)
  end
end
