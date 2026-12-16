# frozen_string_literal: true

require "socket"
require "tmpdir"

RSpec.describe Agent::Lock::Facade, type: :checkout do
  subject(:facade) { described_class.new(strategies: %w[file], agent_id: "luke-backend") }

  after { Agent::Lock.reset_facades! }

  describe "#backend_name" do
    its(:backend_name) { is_expected.to eq("file") }
  end

  describe ".new" do
    it { is_expected.to be_frozen }

    it "refuses a holder other than :process or :session" do
      expect { described_class.new(strategies: %w[file], holder: :thread) }
        .to raise_error(ArgumentError, /holder must be one of process, session/)
    end

    it "reads AGENT_LOCK_REDIS_URL before REDIS_URL when no redis_url is given" do
      with_env("AGENT_LOCK_REDIS_URL" => "redis://127.0.0.1:1/3", "REDIS_URL" => "redis://127.0.0.1:1") do
        expect(described_class.redis_url).to eq("redis://127.0.0.1:1/3")
        expect(described_class.redis_url("redis://127.0.0.1:1/4")).to eq("redis://127.0.0.1:1/4")
      end
    end

    it "reads REDIS_URL when no redis_url is given" do
      with_env("REDIS_URL" => "redis://127.0.0.1:1") do
        expect(described_class.new(strategies: %w[file]).redis_url).to eq("redis://127.0.0.1:1")
      end
    end

    # `alock` skips a blank REDIS_URL (RedisStore.candidate_urls), so a facade
    # that took it for a URL chose another backend in the same environment.
    it "takes an empty REDIS_URL for an unset one" do
      with_env("REDIS_URL" => "") do
        aggregate_failures do
          expect(described_class.redis_url).to eq(described_class::DEFAULT_REDIS_URL)
          expect(described_class.new(strategies: %w[file]).redis_url).to eq(described_class::DEFAULT_REDIS_URL)
        end
      end
    end

    it "takes a REDIS_URL of nothing but whitespace for an unset one" do
      with_env("REDIS_URL" => " \t\n") do
        expect(described_class.redis_url).to eq(described_class::DEFAULT_REDIS_URL)
      end
    end

    it "still prefers the caller's URL, and AGENT_LOCK_REDIS_URL, to a blank REDIS_URL" do
      with_env("REDIS_URL" => "", "AGENT_LOCK_REDIS_URL" => "redis://127.0.0.1:1/3") do
        aggregate_failures do
          expect(described_class.redis_url).to eq("redis://127.0.0.1:1/3")
          expect(described_class.redis_url("redis://127.0.0.1:1/4")).to eq("redis://127.0.0.1:1/4")
        end
      end
    end

    it "accepts filesystem as a name for the file store" do
      built = described_class.new(strategies: %w[filesystem])

      expect(built.backend_name).to eq("file")
    end

    it "uses the file store when redis is listed first and does not answer" do
      built = described_class.new(strategies: %w[redis file], redis_url: "redis://127.0.0.1:1")

      expect(built.backend_name).to eq("file")
    end

    # A listener, not a dead port: "file" is also the answer when Redis is
    # tried first and refuses, so only something that sees the attempt can
    # tell the two orders apart.
    it "does not try redis when file comes first" do
      listener = TCPServer.new("127.0.0.1", 0)
      built = described_class.new(strategies: %w[file redis], redis_url: "redis://127.0.0.1:#{listener.addr[1]}")

      expect([built.backend_name, listener.accept_nonblock(exception: false)]).to eq(["file", :wait_readable])
    ensure
      listener&.close
    end

    it "raises when redis is required and does not answer" do
      expect { described_class.new(strategies: %w[redis], redis_url: "redis://127.0.0.1:1") }
        .to raise_error(Agent::Lock::RedisUnavailableError, /127\.0\.0\.1:1/)
    end

    it "keeps the URL's password out of the error for a Redis that does not answer" do
      expect { described_class.new(strategies: %w[redis], redis_url: "redis://rey:s3cretpw@127.0.0.1:1/15") }
        .to raise_error(Agent::Lock::RedisUnavailableError) { |error|
          expect(error.message).to eq("Redis did not answer on redis://***@127.0.0.1:1/15")
        }
    end

    it "keeps the password out of the error for a URL that is not a Redis URL" do
      urls = ["http://rey:s3cretpw@127.0.0.1/15", "redis://rey:s3cret pw@127.0.0.1/15", "rey:s3cretpw@127.0.0.1:1/15"]
      messages = urls.map do |url|
        described_class.new(strategies: %w[redis], redis_url: url)
      rescue ArgumentError => e
        e.full_message(highlight: false).lines.first.split(": ", 2).last.strip
      end

      expect(messages).to eq(["not a Redis URL: http://***@127.0.0.1/15 (ArgumentError) (ArgumentError)",
                              "not a Redis URL: redis://***@127.0.0.1/15 (URI::InvalidURIError) (ArgumentError)",
                              "not a Redis URL: ***@127.0.0.1:1/15 (ArgumentError) (ArgumentError)"])
    end

    it "raises that error with no cause, which would carry the URL into every backtrace" do
      expect { described_class.new(strategies: %w[redis], redis_url: "redis://rey:s3cret pw@127.0.0.1/15") }
        .to raise_error(ArgumentError) { |error|
          expect([error.cause, error.full_message.include?("s3cret")]).to eq([nil, false])
        }
    end

    it "does not show the password when inspected" do
      built = described_class.new(strategies: %w[file redis], redis_url: "redis://rey:s3cretpw@127.0.0.1:1/15")

      expect(built.inspect).to include("redis://***@127.0.0.1:1/15").and(satisfy { |text| !text.include?("s3cretpw") })
    end

    it "rejects an unknown strategy" do
      expect { described_class.new(strategies: %w[postgres]) }
        .to raise_error(ArgumentError, /postgres/)
    end

    it "rejects an empty strategy list" do
      expect { described_class.new(strategies: []) }.to raise_error(ArgumentError, /at least one/)
    end
  end

  describe "#acquire" do
    subject(:result) { facade.acquire("workflow/**", "rewriting the installer", dir: checkout) }

    its(:status) { is_expected.to eq(:acquired) }
    its("record.agent_id") { is_expected.to eq("luke-backend") }
    its("record.intent") { is_expected.to eq("rewriting the installer") }

    it "returns already_mine when this identity holds a covering scope" do
      facade.acquire("workflow/**", dir: checkout)

      expect(facade.acquire("workflow/lib/cli.rb", dir: checkout).status).to eq(:already_mine)
    end

    it "raises the command's stderr text when another agent holds the scope" do
      facade.acquire("workflow/**", "rewriting the installer", dir: checkout)

      expect { facade.acquire("workflow/lib/cli.rb", dir: checkout, agent_id: "rey-frontend") }
        .to raise_error(Agent::Lock::Refused, /REFUSED, do not write here/)
    end

    it "attaches the held record to the exception" do
      facade.acquire("workflow/**", dir: checkout, agent_id: "luke-backend")

      expect { facade.acquire("workflow/lib/cli.rb", dir: checkout, agent_id: "rey-frontend") }
        .to raise_error(Agent::Lock::Refused) { |error|
          expect(error.result.record.agent_id).to eq("luke-backend")
        }
    end

    it "raises when the scope is exactly the parent's claim" do
      facade.acquire("workflow/**", dir: checkout)
      child = described_class.new(strategies: %w[file], agent_id: "child", parent_id: "luke-backend")

      expect { child.acquire("workflow/**", dir: checkout) }
        .to raise_error(Agent::Lock::Refused, /parent's/)
    end

    it "lets the child claim a narrower scope inside that claim" do
      facade.acquire("workflow/**", dir: checkout)
      child = described_class.new(strategies: %w[file], agent_id: "child", parent_id: "luke-backend")

      expect(child.acquire("workflow/lib/cli.rb", dir: checkout).status).to eq(:acquired)
    end

    it "rejects a keyword no command takes, instead of ignoring it" do
      expect { facade.acquire("workflow/**", dir: checkout, force: true) }.to raise_error(ArgumentError, /force/)
    end

    it "accepts a stale window for this call" do
      expect(facade.acquire("workflow/**", dir: checkout, stale_minutes: 5).status).to eq(:acquired)
    end

    it "raises when the scope still holds interrupted work" do
      facade.acquire("workflow/**", "half done", dir: checkout)
      facade.note("workflow/**", "stopped midway", dir: checkout)
      kill_holder(facade)

      expect { facade.acquire("workflow/**", dir: checkout, agent_id: "rey-frontend") }
        .to raise_error(Agent::Lock::Refused, /INTERRUPTED WORK/)
    end

    context "with a block" do
      it "yields the result, returns the block's value, and releases" do
        yielded = nil
        value = facade.acquire("workflow/**", "billing", dir: checkout) do |lock|
          yielded = lock.status
          :done
        end

        expect([value, yielded]).to eq(%i[done acquired])
        expect(facade.check("workflow/**", dir: checkout).status).to eq(:free)
      end

      it "releases when the block raises, then lets the exception out" do
        expect { facade.acquire("workflow/**", dir: checkout) { raise "boom" } }
          .to raise_error(RuntimeError, "boom")
        expect(facade.check("workflow/**", dir: checkout).status).to eq(:free)
      end

      it "does not enter the block when the acquire is refused" do
        facade.acquire("workflow/**", dir: checkout)
        yielded = false

        expect { facade.acquire("workflow/**", dir: checkout, agent_id: "rey-frontend") { yielded = true } }
          .to raise_error(Agent::Lock::Refused)
        expect(yielded).to be(false)
      end

      it "lets the block's own exception out when its lock was broken and retaken meanwhile" do
        expect do
          facade.acquire("workflow/**", dir: checkout) do
            facade.break_lock("workflow/**", dir: checkout)
            facade.acquire("workflow/**", dir: checkout, agent_id: "rey-frontend")
            raise ArgumentError, "the caller's own bug"
          end
        end.to raise_error(ArgumentError, "the caller's own bug")
      end

      it "raises the refused release when the block finished and its lock was retaken" do
        expect do
          facade.acquire("workflow/**", dir: checkout) do
            facade.break_lock("workflow/**", dir: checkout)
            facade.acquire("workflow/**", dir: checkout, agent_id: "rey-frontend")
          end
        end.to raise_error(Agent::Lock::Refused, /rey-frontend/)
      end

      it "releases when the block leaves by throw" do
        catch(:out) { facade.acquire("workflow/**", dir: checkout) { throw :out } }

        expect(facade.check("workflow/**", dir: checkout).status).to eq(:free)
      end

      it "leaves a lock this identity already held" do
        facade.acquire("workflow/**", dir: checkout)

        facade.acquire("workflow/lib/cli.rb", dir: checkout) { :inner }

        expect(facade.check("workflow/**", dir: checkout).status).to eq(:mine)
      end
    end
  end

  describe "#release" do
    it "returns not_found when the scope is free" do
      expect(facade.release("workflow/**", dir: checkout).status).to eq(:not_found)
    end

    it "releases a lock this identity holds" do
      facade.acquire("workflow/**", dir: checkout)

      expect(facade.release("workflow/**", dir: checkout).status).to eq(:released)
    end

    it "raises when another agent holds the lock" do
      facade.acquire("workflow/**", dir: checkout)

      expect { facade.release("workflow/**", dir: checkout, agent_id: "rey-frontend") }
        .to raise_error(Agent::Lock::Refused, /not you/)
    end
  end

  describe "#check" do
    it "returns free when nobody holds the scope" do
      expect(facade.check("workflow/**", dir: checkout).status).to eq(:free)
    end

    it "returns mine when this identity holds it" do
      facade.acquire("workflow/**", dir: checkout)

      expect(facade.check("workflow/lib/cli.rb", dir: checkout).status).to eq(:mine)
    end

    it "returns free when this identity holds only a narrower scope" do
      facade.acquire("workflow/lib/cli.rb", dir: checkout)

      expect(facade.check("workflow/**", dir: checkout).status).to eq(:free)
    end

    it "raises when another agent holds it" do
      facade.acquire("workflow/**", dir: checkout)

      expect { facade.check("workflow/**", dir: checkout, agent_id: "rey-frontend") }
        .to raise_error(Agent::Lock::Refused, /HELD/)
    end
  end

  describe "#note" do
    it "raises when this identity holds nothing there" do
      expect { facade.note("workflow/**", "totals done", dir: checkout) }
        .to raise_error(Agent::Lock::Refused, /NOT LOCKED/)
    end

    it "records a note on a lock this identity holds" do
      facade.acquire("workflow/**", dir: checkout)

      expect(facade.note("workflow/**", "totals done", dir: checkout).status).to eq(:noted)
    end
  end

  describe "#list and #mine and #release_all" do
    before { facade.acquire("workflow/**", "billing", dir: checkout) }

    it "lists the lock" do
      expect(facade.list(dir: checkout).records.map(&:scope)).to include("workflow/**")
    end

    it "reports the lock as this identity's" do
      expect(facade.mine(dir: checkout).records.map(&:agent_id)).to eq(["luke-backend"])
    end

    it "releases every lock this identity holds" do
      result = facade.release_all(dir: checkout)

      expect(result.records.map(&:scope)).to eq(["workflow/**"])
      expect(facade.list(dir: checkout).records).to be_empty
    end
  end

  describe "#break_lock" do
    it "returns not_found when the scope is free" do
      expect(facade.break_lock("workflow/**", dir: checkout).status).to eq(:not_found)
    end

    it "returns the broken lock instead of raising" do
      facade.acquire("workflow/**", dir: checkout, agent_id: "rey-frontend")

      result = facade.break_lock("workflow/**", dir: checkout, agent_id: "luke-backend")

      expect(result.status).to eq(:broken)
    end
  end

  describe "#resume" do
    it "returns not_found when there is nothing to resume" do
      expect(facade.resume("workflow/**", dir: checkout).status).to eq(:not_found)
    end

    it "takes back interrupted work, notes and all" do
      facade.acquire("workflow/**", "half done", dir: checkout)
      facade.note("workflow/**", "stopped midway", dir: checkout)
      kill_holder(facade)

      result = facade.resume("workflow/**", dir: checkout, agent_id: "rey-frontend")

      expect([result.status, result.record.agent_id]).to eq([:resumed, "rey-frontend"])
    end
  end

  describe "the checkout's backend marker" do
    it "claims a new checkout for the facade's backend, so alock follows it" do
      facade.list(dir: checkout)

      expect(Agent::Lock::Store.recorded(tree)).to eq("file")
    end

    it "refuses a checkout already claimed for the other backend" do
      Agent::Lock::Store.claim(tree, "redis")

      expect { facade.acquire("workflow/**", dir: checkout) }
        .to raise_error(Agent::Lock::Store::Mismatch, /live in redis, but this facade uses file/)
    end

    # `show` reads Redis only; the refusal speaks Ruby, since a facade's
    # caller passes `redis_url:`, never `-u`. Pinned to the file store, as
    # the facade is: the redis run's AGENT_LOCK_BACKEND would disagree with
    # the marker before the refusal is reached.
    it "refuses show_repos and show_repo in a checkout bound to the file store, in the facade's own words" do
      refusal = an_instance_of(Agent::Lock::Store::Mismatch).and having_attributes(
        message: end_with("`show_repos` and `show_repo` read only Redis; pass redis_url: to read a Redis by name")
      )

      with_env("AGENT_LOCK_BACKEND" => "file") do
        facade.list(dir: checkout)

        aggregate_failures do
          expect { facade.show_repos(dir: checkout) }.to raise_error(refusal)
          expect { facade.show_repo("kigster/x", dir: checkout) }.to raise_error(refusal)
        end
      end
    end
  end

  describe "#whoami" do
    subject(:identity) { facade.whoami }

    its(:id) { is_expected.to eq("luke-backend") }
    its(:source) { is_expected.to eq(:explicit) }

    it "uses the agent id passed to the call" do
      expect(facade.whoami(agent_id: "rey-frontend").id).to eq("rey-frontend")
    end

    it "ties a lock's liveness to this Ruby process by default" do
      expect(identity.evidence[:pid]).to eq(Process.pid)
    end

    context "with parent_id: false" do
      let(:session) { described_class.new(strategies: %w[file]) }
      let(:service) { described_class.new(strategies: %w[file], agent_id: "svc") }

      before { session.acquire("workflow/**", dir: checkout) }

      it "is a child of the session that started it until it says otherwise" do
        expect(service.acquire("workflow/lib/a.rb", dir: checkout).record.parent_agent_id).to eq(session.whoami.id)
      end

      it "has no parent, and is blocked by that session's lock like anybody else" do
        expect(service.whoami(parent_id: false).parent_id).to be_nil
        expect { service.acquire("workflow/lib/a.rb", dir: checkout, parent_id: false) }
          .to raise_error(Agent::Lock::Refused, /HELD/)
      end

      it "writes a record that names no parent" do
        record = service.acquire("docs/**", dir: checkout, parent_id: false).record

        expect(record.parent_agent_id).to be_nil
      end

      it "is taken as a facade default, which a call can still overrule with a name" do
        orphan = described_class.new(strategies: %w[file], agent_id: "svc", parent_id: false)

        expect([orphan.whoami.parent_id, orphan.whoami(parent_id: "boss").parent_id]).to eq([nil, "boss"])
      end

      it "overrules a facade's default parent for one call" do
        child = described_class.new(strategies: %w[file], agent_id: "svc", parent_id: "boss")

        expect([child.whoami.parent_id, child.whoami(parent_id: false).parent_id]).to eq(["boss", nil])
      end

      it "overrules an AGENT_PARENT_ID the process inherited" do
        with_env("AGENT_PARENT_ID" => "orchestrator") do
          expect([service.whoami.parent_id, service.whoami(parent_id: false).parent_id]).to eq(["orchestrator", nil])
        end
      end

      it "still holds its own sub-agents' locks as their parent" do
        service.acquire("docs/**", dir: checkout, parent_id: false)
        service.acquire("docs/a.md", dir: checkout, agent_id: "kid", parent_id: "svc")

        expect(service.release_all(dir: checkout,
                                   parent_id: false).records.map(&:agent_id)).to contain_exactly(
                                     "svc", "kid"
                                   )
      end

      it "is left alone by the release_all of the session that started it" do
        service.acquire("docs/**", dir: checkout, parent_id: false)
        session.release_all(dir: checkout)

        expect(service.check("docs/**", dir: checkout, parent_id: false).status).to eq(:mine)
      end

      it "refuses a blank name, which is not how none is said" do
        ["", " "].each do |blank|
          expect { service.whoami(parent_id: blank) }.to raise_error(ArgumentError, /a name, or false for none/)
        end
      end

      it "refuses true, which names nobody" do
        expect { service.whoami(parent_id: true) }.to raise_error(ArgumentError, /parent_id must be a name, or false/)
        expect { described_class.new(strategies: %w[file], parent_id: 7) }.to raise_error(ArgumentError, /parent_id/)
      end
    end

    it "signs locks as the session does, whichever process their liveness is tied to" do
      names = %i[process session].map do |holder|
        locker = described_class.new(strategies: %w[file], holder:)
        [locker.whoami.id, locker.whoami(agent_id: "worker").parent_id]
      end

      expect(names.uniq).to eq([[Agent::Lock::Identity.new.id] * 2])
    end

    it "ties it to the first non-shell ancestor, as alock does, with holder: :session" do
      session = described_class.new(strategies: %w[file], agent_id: "luke-backend", holder: :session)

      expect(session.whoami.evidence[:pid]).to eq(Agent::Lock::Identity.new.evidence[:pid])
    end
  end

  describe "a host that dies holding a lock", :posix do
    # @return [Process::Status] a success only when the child took the lock
    def acquire_in_child(holder)
      pid = fork do
        taken = described_class.new(strategies: %w[file], agent_id: "crashed-host", holder:)
                               .acquire("workflow/**", dir: checkout)
        exit!(taken.status == :acquired ? 0 : 1)
      rescue StandardError
        exit!(1)
      end
      Process.wait2(pid).last
    end

    # A child that raised before acquiring leaves the scope free as well, so
    # its exit status is half of the claim.
    it "is reaped, since the lock named the host itself" do
      child = acquire_in_child(:process)

      expect([child.success?, facade.check("workflow/**", dir: checkout).status]).to eq([true, :free])
    end

    it "is not reaped with holder: :session while the host's parent lives" do
      acquire_in_child(:session)

      expect { facade.check("workflow/**", dir: checkout) }.to raise_error(Agent::Lock::Refused, /HELD.*crashed-host/)
    end
  end

  describe "#version" do
    its(:version) { is_expected.to eq(Agent::Lock::VERSION) }
  end

  describe "#skills_path" do
    its(:skills_path) { is_expected.to end_with("skills/agent-lock") }
  end

  describe "#skills_install" do
    it "installs into the given directory and reports a second install as current" do
      Dir.mktmpdir("agent-lock-skills") do |dir|
        first = facade.skills_install(into: dir)
        second = facade.skills_install(into: dir)

        expect(first.status).to eq(:installed)
        expect(second.status).to eq(:current)
      end
    end

    it "keeps into when agent is also given" do
      Dir.mktmpdir("agent-lock-skills") do |dir|
        result = facade.skills_install(into: dir, agent: "claude")

        expect(result.status).to eq(:installed)
        expect(result.path).to start_with(dir)
      end
    end

    it "installs into the agent's own skills directory when only agent is given" do
      Dir.mktmpdir("agent-lock-home") do |home|
        with_env("HOME" => home) do
          expect(facade.skills_install(agent: "claude").path).to eq(File.join(home, ".claude", "skills", "agent-lock"))
        end
      end
    end

    it "raises when the installed copy differs" do
      Dir.mktmpdir("agent-lock-skills") do |dir|
        facade.skills_install(into: dir)
        File.write(File.join(dir, "agent-lock", "SKILL.md"), "edited\n")

        expect { facade.skills_install(into: dir) }
          .to raise_error(Agent::Lock::Refused, /differs/)
      end
    end
  end

  describe "threads" do
    it "lets one of several callers acquire a scope and refuses the rest" do
      outcomes = Array.new(8) { |index| Thread.new { claim_as(index) } }.map(&:value)

      expect(outcomes.count(:acquired)).to eq(1)
      expect(outcomes.count(:refused)).to eq(7)
    end

    # Each list reaps inside the store mutex, so one thread orphans the
    # record and the rest find it done: nothing here rewrites one record
    # from two threads. The temp file name that used to break under that is
    # covered where it can still happen, in file_system_store_spec's #update.
    it "lets many threads list a dead holder's lock at once, orphaned with its notes" do
      facade.acquire("workflow/**", "half done", dir: checkout)
      facade.note("workflow/**", "stopped midway", dir: checkout)
      kill_holder(facade)

      errors = in_threads(8, 10) { facade.list(dir: checkout) }
      left = facade.list(dir: checkout).records.map { |record| [record.status, record.intent] }

      expect([errors, left]).to match([[], [["orphaned", /stopped midway/]]])
    end

    # A note is a read and a write; outside the store mutex, two threads
    # read the same lock and the second write dropped the first's note.
    it "keeps every note when many threads note one lock at once" do
      facade.acquire("workflow/**", dir: checkout)

      errors = in_threads(8, 10) { |index| facade.note("workflow/**", "step #{index}", dir: checkout) }
      kept = facade.check("workflow/**", dir: checkout).record.intent.scan(/ step \d+$/).size

      expect([errors, kept]).to eq([[], 80])
    end
  end

  describe "memoized facades" do
    it "returns the same local facade, and Facade.new does not replace it" do
      held = Agent::Lock.local
      described_class.new(strategies: %w[file])

      expect(Agent::Lock.local).to equal(held)
      expect(held.backend_name).to eq("file")
    end

    it "builds local once when several threads ask together" do
      barrier = Queue.new
      facades = Array.new(12) do
        Thread.new do
          barrier.pop
          Agent::Lock.local
        end
      end
      12.times { barrier << true }

      expect(facades.map(&:value).uniq.size).to eq(1)
    end

    it "raises again when distributed Redis still does not answer" do
      with_env("REDIS_URL" => "redis://127.0.0.1:1") do
        expect { Agent::Lock.distributed }.to raise_error(Agent::Lock::RedisUnavailableError)
        expect { Agent::Lock.distributed }.to raise_error(Agent::Lock::RedisUnavailableError)
      end
    end

    it "falls back to the file store from .facade when redis does not answer" do
      built = Agent::Lock.facade(redis_url: "redis://127.0.0.1:1")

      expect(built.backend_name).to eq("file")
      expect(built).not_to equal(Agent::Lock.local)
    end
  end

  def claim_as(index)
    facade.acquire("workflow/**", "thread #{index}", dir: checkout, agent_id: "agent-#{index}")
    :acquired
  rescue Agent::Lock::Refused
    :refused
  end

  # @return [Array<Exception>] whatever the block raised, across every thread
  def in_threads(threads, times)
    gate = Queue.new
    workers = Array.new(threads) do |index|
      Thread.new do
        gate.pop
        Array.new(times) do
          yield(index)
          nil
        rescue StandardError => e
          e
        end.compact
      end
    end
    threads.times { gate << true }
    workers.flat_map(&:value)
  end

  def kill_holder(holder)
    pid = Process.spawn("true")
    Process.wait(pid)
    store = Agent::Lock::Store::FileSystemStore.new(tree)
    store.all.each { |record| store.update(record.with(pid: pid)) if record.agent_id == holder.whoami.id }
  end
end
