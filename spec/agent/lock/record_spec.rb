# frozen_string_literal: true

RSpec.describe Agent::Lock::Record, type: :checkout do
  subject(:record) { built("rewriting the installer") }

  let(:identity) { Agent::Lock::Identity.new(env: { "AGENT_ID" => "luke-backend" }) }
  let(:scope) { Agent::Lock::Scope.parse("workflow/**", tree: tree) }
  let(:heading) { described_class::NOTES_HEADING }

  # A whole notes section, as `alock show` prints one: what an agent pastes
  # into its intent when it picks up where an earlier lock left off.
  let(:pasted) { "#{heading}\n- 2026-09-09T21:14:02Z installer rewritten, specs still red" }

  # @param intent [String]
  # @return [Agent::Lock::Record] a claim, as `acquire` builds one
  def built(intent) = described_class.build(scope: scope, tree: tree, identity: identity, intent: intent)

  # @param record [Agent::Lock::Record]
  # @return [Agent::Lock::Record] the record a store hands back for it
  def stored(record) = described_class.parse(record.to_markdown)

  # @param body [String] everything under the front matter
  # @return [Agent::Lock::Record] a document some other version of the gem left in the store
  def left_behind(body)
    described_class.parse("---\nagent_id: luke-backend\nscope: workflow/**\nstatus: active\n---\n\n#{body}\n")
  end

  describe ".build" do
    it "leaves an ordinary intent as it was given" do
      expect(record.intent).to eq("rewriting the installer")
    end

    it "leaves the heading alone in the middle of a line" do
      expect(built("see #{heading} in the plan").intent).to eq("see #{heading} in the plan")
    end

    it "escapes a line that is the heading, so the words are still there to read" do
      expect(built("fix docs\n#{pasted}").intent)
        .to eq("fix docs\n\\#{heading}\n- 2026-09-09T21:14:02Z installer rewritten, specs still red")
    end

    it "escapes it however much whitespace is around it" do
      expect(built("fix docs\n  #{heading} \t\r\n- fake").intent).to eq("fix docs\n  \\#{heading} \t\r\n- fake")
    end

    it "escapes it every time it comes up" do
      expect(built("#{heading}\n#{heading}").intent).to eq("\\#{heading}\n\\#{heading}")
    end
  end

  describe "#notes?" do
    it "is false for a lock nobody wrote a note in" do
      expect(record).not_to be_notes
    end

    it "is true once a note is written, and stays true through the store" do
      noted = record.note("installer rewritten, specs still red")

      aggregate_failures do
        expect(noted).to be_notes
        expect(stored(noted)).to be_notes
      end
    end

    it "is true for a note with no text, which the store hands back without its trailing space" do
      expect(stored(record.note(""))).to be_notes
    end

    it "is false for an intent that mentions the heading" do
      expect(built("see #{heading} in the plan")).not_to be_notes
    end

    it "is false for an intent that holds the heading on a line of its own" do
      expect(stored(built("fix docs\n#{heading}\n- fake"))).not_to be_notes
    end

    it "is false for an intent that pastes a whole notes section" do
      expect(stored(built("fix docs\n\n#{pasted}"))).not_to be_notes
    end

    # The store strips the body, so whitespace in front of a heading on the
    # first line is gone by the time the record is read back.
    it "is false for an intent that opens with a notes section behind whitespace" do
      expect(stored(built(" \n\t#{pasted}"))).not_to be_notes
    end

    it "is true for a document 4.0.0 wrote a note in" do
      expect(left_behind("Rewriting the installer\n\n#{pasted}")).to be_notes
    end

    it "is false for a document 4.0.0 took with the heading in its intent and no note under it" do
      expect(left_behind("fix docs\n#{heading}\n- fake")).not_to be_notes
    end
  end

  describe "#note" do
    it "writes the document 4.0.0 reads its notes from" do
      document = record.note(" installer rewritten ").to_markdown

      expect(document)
        .to match(/^---\n\nrewriting the installer\n\n#{heading}\n- \S+Z installer rewritten\n\z/)
    end

    it "appends under the section an earlier note started" do
      noted = stored(record.note("totals done")).note("specs green")

      aggregate_failures do
        expect(noted.intent.scan(heading).size).to eq(1)
        expect(noted.intent).to match(/^- \S+ totals done\n- \S+ specs green\z/)
      end
    end

    it "starts its own section under an intent that pasted one" do
      noted = stored(built("fix docs\n\n#{pasted}")).note("really started")

      aggregate_failures do
        expect(noted).to be_notes
        expect(noted.intent.lines.map(&:chomp).count(heading)).to eq(1)
        expect(noted.intent).to match(/specs still red\n\n#{heading}\n- \S+ really started\z/)
      end
    end
  end

  # A lock's timestamp is the clock of the machine that wrote it.
  describe "#lapsed?" do
    # The clock stands still on a whole second while the record is written and
    # again while it is read: the stamp has no sub-second part, so a clock that
    # kept running would add the truncated fraction and any scheduling delay to
    # the elapsed time, and a margin of one second would not hold. Each call
    # builds its own record, so none carries the stamp of an earlier call.
    #
    # @param seconds [Integer] how far past the record's own limit to look
    # @param node [Hash] where the record says it was written
    # @return [Boolean]
    def lapsed_after?(seconds, **node)
      written_at = Time.at(Time.now.to_i).utc
      allow(Time).to receive(:now).and_return(written_at)
      written = built("rewriting the installer").with(ttl: 3600, **node)
      allow(Time).to receive(:now).and_return(written_at + 3600 + seconds)
      written.lapsed?(3600)
    end

    it "keeps a lock written here through the clock skew too" do
      expect(lapsed_after?(described_class::CLOCK_SKEW - 1)).to be(false)
    end

    it "gives a lock written on another machine the clock skew on top of its limit" do
      expect(lapsed_after?(described_class::CLOCK_SKEW - 1, **another_node)).to be(false)
    end

    it "lapses a lock once its limit and the skew have both passed" do
      past = described_class::CLOCK_SKEW + 1

      expect([lapsed_after?(past), lapsed_after?(past, **another_node)]).to eq([true, true])
    end
  end

  # Read in binary mode, so that Windows passes FILE_SHARE_DELETE on, but
  # still as UTF-8, so an intent that is not ASCII reads back as written.
  describe ".contents" do
    let(:path) { File.join(checkout, "lock.md") }

    before { File.binwrite(path, built("réécrire l'installeur").to_markdown) }

    it "is UTF-8 text, the same as the document written" do
      text = described_class.contents(path)

      expect([text.encoding, text.valid_encoding?, described_class.read(path).intent])
        .to eq([Encoding::UTF_8, true, "réécrire l'installeur"])
    end
  end
end
