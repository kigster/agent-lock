# frozen_string_literal: true

# Whether a lock was taken in the very directory a checkout is. Every tree
# here is a real directory: what is compared is what `File.stat` says about
# it. Only the node reads are told what to answer, so that one process can
# play two namespaces, or two boots, of one kernel.
RSpec.describe Agent::Lock::Locality do
  let(:identity) { Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" }) }
  let(:kernel) { "boot-1" }

  # A pid namespace on `kernel`, as Platform::Linux reads one.
  #
  # @param namespace [Integer]
  # @param boot [String, nil] the kernel's boot id; nil when it cannot be read
  # @param machine [String] the machine id, before the namespace is added
  # @return [Agent::Lock::Platform::Posix]
  def namespace(namespace, boot: kernel, machine: "machine-1")
    Agent::Lock::Platform::Posix.new.tap do |platform|
      allow(platform).to receive_messages(
        boot_id: boot, boot_session: boot && "#{boot}/pid:[#{namespace}]", machine: "#{machine}/pid:[#{namespace}]"
      )
    end
  end

  # A lock taken in `dir` from `platform`.
  #
  # @param dir [String]
  # @param platform [Agent::Lock::Platform::Posix]
  # @return [Agent::Lock::Record]
  def taken_in(dir, platform)
    tree = Agent::Lock::Tree.for(dir)
    Agent::Lock::Record.build(scope: Agent::Lock::Scope.parse("lib/**", tree: tree), tree: tree,
                              identity: identity, intent: "rewriting lib")
                       .with(tree_id: described_class.of(tree.root, platform),
                             machine: platform.machine, boot_session: platform.boot_session)
  end

  around do |example|
    Dir.mktmpdir("agent-lock-locality") do |dir|
      @tmp = File.realpath(dir)
      example.run
    end
  end

  attr_reader :tmp

  # @param name [String]
  # @return [String] a new directory under the example's own
  def directory(name) = File.join(tmp, name).tap { |path| FileUtils.mkdir_p(path) }

  describe "the same checkout, seen from another pid namespace" do
    let(:checkout) { directory("workspace") }
    let!(:record) { taken_in(checkout, namespace(1)) }

    it "is local, though the two do not share a machine or a process table" do
      aggregate_failures do
        expect([record.machine, record.boot_session]).not_to eq([namespace(2).machine, namespace(2).boot_session])
        expect(described_class.judge(record, checkout, namespace(2))).to be(true)
      end
    end

    # A bind mount puts one directory at two paths.
    it "is local at whatever path it is mounted", :posix do
      mounted = File.join(tmp, "mounted")
      File.symlink(checkout, mounted)

      expect(described_class.judge(record.with(tree: mounted), checkout, namespace(2))).to be(true)
    end

    it "is local through Record#local_to? on this machine's own kernel" do
      here = Agent::Lock::Tree.for(checkout)
      taken = Agent::Lock::Record.build(scope: Agent::Lock::Scope.parse("lib/**", tree: here), tree: here,
                                        identity: identity, intent: "x")
                                 .with(machine: "another-namespace", boot_session: "another-namespace")

      skip "this platform cannot read a boot id" if Agent::Lock::Platform.current.boot_id.nil?

      aggregate_failures do
        expect(taken.local_to?(here)).to be(true)
        expect(taken.taken_in?(["/nowhere", here.root])).to be(true)
      end
    end
  end

  describe "the same path on another filesystem" do
    let(:checkout) { directory("workspace") }
    let!(:record) { taken_in(checkout, namespace(1)) }

    # Sibling containers each clone into `/workspace` on an overlay of
    # their own: one kernel, one path, two devices.
    it "is not local on another device" do
      mark = described_class.parse(record.tree_id)
      sibling = record.with(tree_id: mark.with(device: mark.device + 1).to_s)

      expect(described_class.judge(sibling, checkout, namespace(1))).to be(false)
    end

    # The old directory is kept, so its inode cannot be handed to the new one.
    it "is not local in another directory at that path" do
      File.rename(checkout, File.join(tmp, "moved-away"))
      FileUtils.mkdir_p(checkout)

      expect(described_class.judge(record, checkout, namespace(1))).to be(false)
    end

    # Images bake /etc/machine-id in, so containers on two hosts can share
    # it, and the path and inode of `/workspace` too.
    it "is not local under another kernel, though the image gave both one machine id" do
      elsewhere = namespace(2, boot: "boot-of-another-host")

      aggregate_failures do
        expect(described_class.judge(taken_in(checkout, elsewhere), checkout, namespace(1))).to be(false)
        expect(described_class.judge(record, checkout, elsewhere)).to be(false)
      end
    end
  end

  describe "a lock from an earlier boot of this machine" do
    let(:checkout) { directory("repo") }
    let(:record) { taken_in(checkout, namespace(4_026_531_836, boot: "boot-0")) }
    let(:rebooted) { namespace(4_026_531_836, boot: "boot-1") }

    # Its holder died with the boot: had it frozen files, they would stay
    # frozen with nothing left to thaw them from.
    it "is local at the same path, with the same inode, whatever the device is now" do
      mark = described_class.parse(record.tree_id)

      expect(described_class.judge(record.with(tree_id: mark.with(device: 0).to_s), checkout, rebooted)).to be(true)
    end

    it "is not local at another path", :posix do
      mounted = File.join(tmp, "mounted")
      File.symlink(checkout, mounted)

      expect(described_class.judge(record, mounted, rebooted)).to be(false)
    end

    it "is not local from another machine" do
      expect(described_class.judge(record, checkout, namespace(4_026_531_836, machine: "machine-2"))).to be(false)
    end
  end

  describe "an identity that cannot be read" do
    let(:checkout) { directory("workspace") }
    let!(:record) { taken_in(checkout, namespace(1)) }

    it "cannot tell when the lock has none, as when its writer could not read one" do
      aggregate_failures do
        expect(taken_in(checkout, namespace(1, boot: nil)).tree_id).to be_nil
        expect(described_class.judge(record.with(tree_id: nil), checkout, namespace(1))).to be_nil
      end
    end

    it "cannot tell when the lock's makes no sense" do
      expect(described_class.judge(record.with(tree_id: "not an identity"), checkout, namespace(1))).to be_nil
    end

    it "cannot tell when this side cannot read its kernel" do
      aggregate_failures do
        expect(described_class.judge(record, checkout, namespace(1, boot: nil))).to be_nil
        expect(described_class.judge(record, checkout, Agent::Lock::Platform::Unknown.new)).to be_nil
      end
    end

    it "cannot tell when the directory is not there to read" do
      FileUtils.rm_rf(checkout)

      expect(described_class.judge(record, checkout, namespace(1))).to be_nil
    end

    it "cannot tell an earlier boot from another host when either side has no machine" do
      earlier = record.with(tree_id: described_class.of(checkout, namespace(1, boot: "boot-0")), machine: nil)

      expect(described_class.judge(earlier, checkout, namespace(1))).to be_nil
    end
  end

  # Blocking and ownership must not lose a lock this checkout took just
  # because a boot id cannot be read; a thaw must not act on a guess.
  describe "a record whose locality cannot be told" do
    after { Agent::Lock::Platform.current = nil }

    let(:checkout) { directory("workspace") }
    let(:here) { Agent::Lock::Tree.for(checkout) }
    let(:record) do
      Agent::Lock::Record.build(scope: Agent::Lock::Scope.parse("lib/**", tree: here), tree: here,
                                identity: identity, intent: "x")
    end

    before { Agent::Lock::Platform.current = Agent::Lock::Platform::Unknown.new }

    it "is local to the checkout at its path on its host, and has no files there to thaw" do
      aggregate_failures do
        expect(record.tree_id).to be_nil
        expect([record.local_to?(here), record.taken_in?([here.root])]).to eq([true, true])
        expect(record.files_in?(here)).to be(false)
      end
    end

    it "is not local at the same path on another host" do
      expect(record.with(host: "another-machine").local_to?(here)).to be(false)
    end

    it "is not local at another path" do
      expect(record.local_to?(Agent::Lock::Tree.for(directory("elsewhere")))).to be(false)
    end
  end

  describe ".parse" do
    it "reads back what a lock records, a boot id with colons of its own included" do
      mark = described_class::Mark.new(boot: "a:b:c", device: 16_777_230, inode: 42)

      expect(described_class.parse(mark.to_s)).to eq(mark)
    end
  end
end
