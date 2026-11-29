# frozen_string_literal: true

# Backend selection on its own, apart from either backend's own behavior, so
# a regression here names the choice rather than surfacing as a mysterious
# failure in whichever backend it picked by accident.
RSpec.describe Agent::Lock::Store, type: :checkout do
  around do |example|
    with_env("AGENT_LOCK_BACKEND" => nil, "AGENT_LOCK_REDIS_URL" => nil, &example)
  end

  def redis_reachable(reachable)
    allow(Agent::Lock::Store::RedisStore).to receive(:create_client)
      .and_return(reachable ? [instance_double(Redis), nil] : [nil, Agent::Lock::Error.new("down")])
  end

  describe ".for" do
    it "picks redis for a virgin tree when one answers locally" do
      redis_reachable(true)

      expect(described_class.for(tree)).to be_a(Agent::Lock::Store::RedisStore)
    end

    it "picks file for a virgin tree when none does" do
      redis_reachable(false)

      expect(described_class.for(tree)).to be_a(Agent::Lock::Store::FileSystemStore)
    end

    it "never probes redis once a marker is already recorded" do
      described_class.claim(tree, "file")

      expect(Agent::Lock::Store::RedisStore).not_to receive(:create_client)

      described_class.for(tree)
    end

    it "a backend the caller names wins over AGENT_LOCK_BACKEND and a live redis" do
      redis_reachable(true)

      with_env("AGENT_LOCK_BACKEND" => "redis") do
        expect(described_class.for(tree, backend: "file")).to be_a(Agent::Lock::Store::FileSystemStore)
      end
    end

    it "asks a named redis before it claims the tree, so a dead one leaves no marker" do
      expect { described_class.for(tree, backend: "redis", redis_url: "redis://127.0.0.1:1/0") }
        .to raise_error(Agent::Lock::Store::Unreachable, %r{cannot use Redis at redis://127.0.0.1:1/0})
      expect(described_class.recorded(tree)).to be_nil
    end

    it "refuses a named redis beside the file backend" do
      expect { described_class.for(tree, backend: "file", redis_url: "redis://127.0.0.1:1/0") }
        .to raise_error(Agent::Lock::Store::Mismatch, /does not go with the file backend/)
    end

    it "never searches for another redis when one is named" do
      described_class.claim(tree, "redis")
      expect(Agent::Lock::Store::RedisStore).not_to receive(:create_client)

      expect { described_class.for(tree, redis_url: "redis://127.0.0.1:1/0") }
        .to raise_error(Agent::Lock::Store::Unreachable)
    end

    it "AGENT_LOCK_BACKEND wins over a live redis" do
      redis_reachable(true)

      with_env("AGENT_LOCK_BACKEND" => "file") do
        expect(described_class.for(tree)).to be_a(Agent::Lock::Store::FileSystemStore)
      end
    end

    it "refuses to switch a tree once a backend is recorded" do
      described_class.claim(tree, "file")

      with_env("AGENT_LOCK_BACKEND" => "redis") do
        expect { described_class.for(tree) }
          .to raise_error(Agent::Lock::Store::Mismatch, /live in file, not redis/)
      end
    end

    # The variable used to reach the marker as typed, only downcased, and
    # was checked after: a name that is no backend bricked the checkout,
    # since every later command read it back and refused it.
    context "with an AGENT_LOCK_BACKEND that is not spelled file or redis" do
      before { redis_reachable(false) }

      ["bogus", "files", "file redis"].each do |name|
        it "refuses #{name.inspect} before it claims the tree" do
          with_env("AGENT_LOCK_BACKEND" => name) do
            expect { described_class.for(tree) }.to raise_error(
              Agent::Lock::Store::Mismatch, /unknown backend #{name.inspect} in AGENT_LOCK_BACKEND, expected file or/
            )
          end
          expect(Dir.glob("#{described_class.marker_path(tree)}*")).to be_empty
        end
      end

      it "leaves the tree free for the next command to claim" do
        with_env("AGENT_LOCK_BACKEND" => "bogus") do
          expect { described_class.for(tree) }.to raise_error(Agent::Lock::Store::Mismatch)
        end

        expect(described_class.for(tree)).to be_a(Agent::Lock::Store::FileSystemStore)
      end

      it "takes filesystem for file, as --locking-strategy does" do
        with_env("AGENT_LOCK_BACKEND" => "filesystem") { described_class.for(tree) }

        expect(described_class.recorded(tree)).to eq("file")
      end

      it "takes filesystem for file in a tree that is already on file" do
        described_class.claim(tree, "file")

        with_env("AGENT_LOCK_BACKEND" => "FileSystem") do
          expect(described_class.for(tree)).to be_a(Agent::Lock::Store::FileSystemStore)
        end
      end

      it "strips it, so a trailing space is not part of the name" do
        with_env("AGENT_LOCK_BACKEND" => " file \n") { described_class.for(tree) }

        expect(File.read(described_class.marker_path(tree))).to eq("file\n")
      end

      ["", "  "].each do |blank|
        it "reads #{blank.inspect} as unset, and records the default" do
          with_env("AGENT_LOCK_BACKEND" => blank) { described_class.for(tree) }

          expect(File.read(described_class.marker_path(tree))).to eq("file\n")
        end
      end

      it "is not read at all when the caller names the backend" do
        with_env("AGENT_LOCK_BACKEND" => "bogus") do
          expect(described_class.for(tree, backend: "file")).to be_a(Agent::Lock::Store::FileSystemStore)
        end
      end
    end

    it "refuses a backend the caller names that is not one, before it claims the tree" do
      expect { described_class.for(tree, backend: "carrier-pigeon") }
        .to raise_error(Agent::Lock::Store::Mismatch, /unknown backend "carrier-pigeon", expected file or redis/)
      expect(described_class.recorded(tree)).to be_nil
    end
  end

  describe ".agreed" do
    # `.for` only passes on a real backend now, but `agreed` is callable on
    # its own, and its hint is a line somebody pastes into a shell.
    it "offers no command for a requested name that is not a backend" do
      expect { described_class.agreed("file", "bogus; rm -rf ~") }
        .to raise_error(Agent::Lock::Store::Mismatch) { |error| expect(error.command).to be_nil }
    end
  end

  describe ".establish" do
    it "refuses a caller that asked for redis and lost the tree to the file store meanwhile" do
      allow(described_class).to receive(:build).and_wrap_original do |build, name, *rest, **opts|
        described_class.claim(tree, "file") if name == "redis"
        name == "redis" ? instance_double(Agent::Lock::Store::RedisStore) : build.call(name, *rest, **opts)
      end

      expect { described_class.establish(tree, "redis", nil) }
        .to raise_error(Agent::Lock::Store::Mismatch, /live in file, not redis/)
    end
  end

  describe ".claim" do
    it "records the proposed name on a virgin tree" do
      aggregate_failures do
        expect(described_class.claim(tree, "redis")).to eq("redis")
        expect(described_class.recorded(tree)).to eq("redis")
      end
    end

    # The race this exists to close: two processes reach a virgin tree and
    # propose different backends. Whichever wins the atomic create is what
    # both must end up building, or their locks would be invisible to
    # each other.
    it "hands back whatever a concurrent claim already wrote, not its own guess" do
      described_class.claim(tree, "redis")

      aggregate_failures do
        expect(described_class.claim(tree, "file")).to eq("redis")
        expect(described_class.recorded(tree)).to eq("redis")
      end
    end

    # The marker used to be created first and written after, so a thread
    # that lost the race could read "" and disagree with the winner.
    it "gives every concurrent claimant the same answer, never an empty one" do
      gate = Queue.new
      threads = Array.new(16) do |index|
        Thread.new do
          gate.pop
          described_class.claim(tree, index.even? ? "file" : "redis")
        end
      end
      16.times { gate << true }

      expect(threads.map(&:value).uniq).to eq([described_class.recorded(tree)])
    end

    it "names an unreadable marker as unreadable, not as empty" do
      skip "root reads any file" if Process.uid.zero?
      described_class.claim(tree, "file")
      File.chmod(0o000, described_class.marker_path(tree))

      expect { described_class.recorded(tree) }
        .to raise_error(Agent::Lock::Store::Mismatch, /cannot read .*backend: Permission denied/)
    ensure
      File.chmod(0o644, described_class.marker_path(tree))
    end

    it "reads a marker that exists but is still empty as no marker" do
      FileUtils.mkdir_p(File.dirname(described_class.marker_path(tree)))
      File.write(described_class.marker_path(tree), "")

      expect(described_class.recorded(tree)).to be_nil
    end

    # Each caller falling back to its own guess would split the tree.
    it "refuses a marker that stays empty rather than letting callers disagree" do
      allow(described_class).to receive(:sleep)
      FileUtils.mkdir_p(File.dirname(described_class.marker_path(tree)))
      File.write(described_class.marker_path(tree), "")

      expect { described_class.claim(tree, "file") }
        .to raise_error(Agent::Lock::Store::Mismatch, /exists but is empty/)
    end

    it "waits out an older alock that created the marker but has not written it yet" do
      path = described_class.marker_path(tree)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "")
      writer = Thread.new do
        sleep 0.05
        File.write(path, "redis\n")
      end

      expect(described_class.claim(tree, "file")).to eq("redis")
    ensure
      writer&.join
    end

    it "falls back to the exclusive create where hard links are not supported" do
      allow(File).to receive(:link).and_raise(Errno::ENOSYS)

      aggregate_failures do
        expect(described_class.claim(tree, "redis")).to eq("redis")
        expect(described_class.recorded(tree)).to eq("redis")
        expect(Dir.glob("#{described_class.marker_path(tree)}.*.tmp")).to be_empty
      end
    end
  end

  describe ".default_backend" do
    it "is redis when local_redis_available? is true" do
      redis_reachable(true)

      expect(described_class.default_backend).to eq("redis")
    end

    it "is file when local_redis_available? is false" do
      redis_reachable(false)

      expect(described_class.default_backend).to eq("file")
    end
  end
end
