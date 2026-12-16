# frozen_string_literal: true

# GivingUp on its own: a store, an identity, a lookup and a `drop`, and no
# Manager around it. `release` and `break` drop through `drop`, so the
# thawing a Manager does on the way out is not skipped; `release-all`
# deletes only what is unchanged, and thaws what it deleted.
RSpec.describe Agent::Lock::Manager::GivingUp, type: :checkout do
  subject(:giving_up) { described_class.new(store, identity: identity("luke"), lookup:, drop:) }

  let(:store) { Agent::Lock::Store::FileSystemStore.new(tree) }
  let(:lookup) { Agent::Lock::Manager::Lookup.new(tree, store) }
  let(:dropped) { [] }
  let(:under) { ->(&critical) { store.synchronize(&critical) } }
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

    status, released, = giving_up.release_all(under:)

    expect([status, released.map(&:scope).sort, store.all.map(&:scope)])
      .to eq([:released, %w[docs/** workflow/**], ["spec/**"]])
  end

  it "deletes and thaws under the mutex, and scans before taking it" do
    take("workflow/**", "luke")
    inside = false
    seen = []
    [[store, :held_anywhere, :scan], [Agent::Lock::Manager::Thaw, :call, :thaw]].each do |receiver, verb, step|
      allow(receiver).to(receive(verb).and_wrap_original { |call, *args| (seen << [step, inside]) && call.call(*args) })
    end
    giving_up.release_all(under: ->(&critical) { (inside = true) && critical.call.tap { inside = false } })

    expect(seen).to eq([[:scan, false], [:thaw, true]])
  end

  describe "a lock it released but could not thaw" do
    before do
      record = take("workflow/**", "luke")
      store.update(record.with(frozen_paths: %w[workflow/a.rb]))
      take("docs/**", "luke")
      allow(Agent::Lock::Manager::Thaw).to receive(:call, &:frozen_paths)
    end

    it "is returned with the files still frozen, and the checkout they are in" do
      unthawed = giving_up.release_all(under:).last

      expect(unthawed.map { [it.record.scope, it.paths, it.tree] })
        .to eq([["workflow/**", %w[workflow/a.rb], checkout]])
    end

    # The one direct STDERR write `lib/` had: a Ruby caller could not catch
    # it, and `$VERBOSE = nil` silenced it.
    it "is printed by nobody here" do
      expect { giving_up.release_all(under:) }.not_to output.to_stderr
    end
  end

  it "returns nothing unthawed for locks that froze nothing" do
    take("workflow/**", "luke")

    expect(giving_up.release_all(under:).last).to eq([])
  end

  it "drops nothing on a dry run" do
    take("workflow/**", "luke")

    expect([giving_up.release_all(dry_run: true, under:)[1].size, store.all.size]).to eq([1, 1])
  end

  it "breaks anybody's lock" do
    take("workflow/**", "rey")

    expect(giving_up.break_lock(scope("workflow/**")).first).to eq(:broken)
  end

  describe ".left_alone" do
    it "counts one lock in the singular" do
      expect(described_class.left_alone(1)).to eq("1 lock changed after it was read, and was left alone")
    end

    it "counts several in the plural" do
      expect(described_class.left_alone(2)).to eq("2 locks changed after they were read, and were left alone")
    end
  end
end
