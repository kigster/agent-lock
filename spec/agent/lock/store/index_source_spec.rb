# frozen_string_literal: true

require "fileutils"
require "redis"
require "tmpdir"

# Which Redis `show` reads: the caller's URL, then AGENT_LOCK_REDIS_URL, then
# the store the checkout recorded, and today's search where nothing is
# recorded. Two databases, so reading the wrong one is visible.
RSpec.describe Agent::Lock::Store::IndexSource, type: :checkout do
  let(:recorded_url) { RedisHelpers::TEST_REDIS_URL }
  let(:other_url) { RedisHelpers::SECOND_TEST_REDIS_URL }

  before do
    skip "no Redis on #{other_url}" unless redis_reachable?(other_url) && redis_reachable?(recorded_url)
    [recorded_url, other_url].each { Redis.new(url: it).flushdb }
    system("git", "-C", checkout, "remote", "add", "origin", "git@github.com:kigster/laser-cutter.git",
           out: File::NULL, err: File::NULL)
  end

  after do
    [recorded_url, other_url].each do |url|
      Redis.new(url: url).flushdb if redis_reachable?(url)
    end
  end

  # @param url [String]
  # @param scope [String]
  # @return [void]
  def lock_in(url, scope)
    store = Agent::Lock::Store::RedisStore.at(tree, url)
    identity = Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke" })
    store.create(Agent::Lock::Record.build(scope: Agent::Lock::Scope.parse(scope, tree: tree), tree: tree,
                                           identity: identity, intent: "working"))
  end

  # @param index [Agent::Lock::Store::RedisIndex]
  # @return [Array<String>] the scopes of this repository's locks in it
  def scopes(index) = index.locks("kigster/laser-cutter").map { it.record.scope }

  # The checkout records redis; REDIS_URL, which spec_helper pins to the
  # first test database, is the Redis every verb then finds.
  context "when the checkout recorded redis" do
    before do
      with_env("AGENT_LOCK_BACKEND" => "redis") { Agent::Lock::Store.for(tree) }
      lock_in(recorded_url, "workflow/**")
      lock_in(other_url, "docs/**")
    end

    it "reads the Redis every other verb in that checkout reads" do
      with_env("AGENT_LOCK_BACKEND" => "redis") do
        expect(scopes(described_class.for(dir: checkout))).to eq(["workflow/**"])
      end
    end

    it "reads the caller's URL over it" do
      expect(scopes(described_class.for(dir: checkout, redis_url: other_url))).to eq(["docs/**"])
    end

    it "reads AGENT_LOCK_REDIS_URL over it" do
      with_env("AGENT_LOCK_REDIS_URL" => other_url) do
        expect(scopes(described_class.for(dir: checkout))).to eq(["docs/**"])
      end
    end
  end

  context "when the checkout recorded the file store" do
    before { with_env("AGENT_LOCK_BACKEND" => "file") { Agent::Lock::Store.for(tree) } }

    it "refuses, and names the command that lists that checkout's locks" do
      with_env("AGENT_LOCK_BACKEND" => "file") do
        refusal = having_attributes(message: /locks are in the file store, and `show` reads only Redis; pass -u /,
                                    command: "list")

        expect { described_class.for(dir: checkout) }
          .to raise_error(an_instance_of(Agent::Lock::Store::Mismatch).and(refusal))
      end
    end

    it "names redis_url:, not -u, to a Ruby caller" do
      with_env("AGENT_LOCK_BACKEND" => "file") do
        expect { described_class.for(dir: checkout, surface: :ruby) }
          .to raise_error(Agent::Lock::Store::Mismatch, /`show_repo` read only Redis; pass redis_url: to/)
      end
    end

    it "reads a Redis the caller names" do
      lock_in(other_url, "docs/**")

      expect(scopes(described_class.for(dir: checkout, redis_url: other_url))).to eq(["docs/**"])
    end
  end

  it "searches as before, and records nothing, in a checkout where no lock was ever taken" do
    lock_in(recorded_url, "workflow/**")

    aggregate_failures do
      expect(scopes(described_class.for(dir: checkout))).to eq(["workflow/**"])
      expect(Agent::Lock::Store.recorded(tree)).to be_nil
    end
  end

  it "searches as before outside any checkout" do
    lock_in(recorded_url, "workflow/**")

    Dir.mktmpdir("outside") do |outside|
      expect(scopes(described_class.for(dir: outside))).to eq(["workflow/**"])
    end
  end

  describe "through the facade" do
    let(:facade) { Agent::Lock::Facade.new(strategies: %w[file]) }

    it "refuses show_repos in a checkout bound to the file store" do
      with_env("AGENT_LOCK_BACKEND" => "file") do
        Agent::Lock::Store.for(tree)

        expect { facade.show_repos(dir: checkout) }.to raise_error(Agent::Lock::Store::Mismatch, /file store/)
      end
    end

    it "reads the named Redis in show_repo" do
      lock_in(other_url, "docs/**")

      expect(facade.show_repo(dir: checkout, redis_url: other_url).map { it.record.scope }).to eq(["docs/**"])
    end
  end
end
