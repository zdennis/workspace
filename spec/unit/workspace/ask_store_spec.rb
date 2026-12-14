require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::AskStore do
  let(:tmpdir) { Dir.mktmpdir("ws-ask-store") }
  let(:path) { File.join(tmpdir, "asks.json") }
  let(:error_output) { StringIO.new }
  subject(:store) { described_class.new(path: path, error_output: error_output) }

  after { FileUtils.remove_entry(tmpdir) if File.directory?(tmpdir) }

  describe "#add" do
    it "records an open question with the default taken" do
      record = store.add(question: "pg or sqlite?", default: "sqlite", context: "lib/x.rb:1", pane: "%1", worktree: "/app")

      expect(record).to include(
        "question" => "pg or sqlite?", "default" => "sqlite", "context" => "lib/x.rb:1",
        "pane" => "%1", "worktree" => "/app", "status" => "open", "answer" => nil
      )
      expect(record["id"]).to be_a(String)
      expect(record["asked_at"]).to be_a(String)
    end

    it "persists across instances" do
      store.add(question: "q1", default: "d1")

      expect(described_class.new(path: path).list.size).to eq(1)
    end

    it "assigns each question a distinct id" do
      first = store.add(question: "q1", default: "d1")
      second = store.add(question: "q2", default: "d2")

      expect(first["id"]).not_to eq(second["id"])
    end

    it "draws a new id when the first one is already taken" do
      allow(SecureRandom).to receive(:hex).with(3).and_return("aaaaaa", "aaaaaa", "bbbbbb")

      store.add(question: "q1", default: "d1")

      expect(store.add(question: "q2", default: "d2")["id"]).to eq("bbbbbb")
    end

    it "refuses to record over a file that isn't valid JSON, leaving it unchanged" do
      File.write(path, '[{"id": ')

      expect { store.add(question: "q", default: "d") }
        .to raise_error(Workspace::Error, /#{Regexp.escape(path)}.*not valid JSON.*nothing was recorded and the file was left unchanged/)
      expect(File.read(path)).to eq('[{"id": ')
    end

    it "refuses to record over a file that holds something other than a list" do
      File.write(path, '{"id": "abc123"}')

      expect { store.add(question: "q", default: "d") }.to raise_error(Workspace::Error, /not a JSON list/)
      expect(File.read(path)).to eq('{"id": "abc123"}')
    end

    it "keeps entries that aren't objects when it rewrites the file" do
      File.write(path, JSON.generate([nil, {"id" => "abc123", "status" => "open"}]))

      store.add(question: "q", default: "d")

      expect(JSON.parse(File.read(path)).first).to be_nil
    end
  end

  describe "#list" do
    it "returns records oldest first" do
      store.add(question: "q1", default: "d1")
      store.add(question: "q2", default: "d2")

      expect(store.list.map { |r| r["question"] }).to eq(["q1", "q2"])
    end

    it "filters to open questions when open_only is true" do
      answered = store.add(question: "q1", default: "d1")
      store.add(question: "q2", default: "d2")
      store.answer(answered["id"], "a1")

      expect(store.list(open_only: true).map { |r| r["question"] }).to eq(["q2"])
    end

    it "returns an empty array when nothing has been recorded" do
      expect(store.list).to eq([])
    end

    it "does not create the store directory or lockfile" do
      described_class.new(path: File.join(tmpdir, "ws", "asks.json")).list

      expect(Dir.exist?(File.join(tmpdir, "ws"))).to be(false)
    end

    it "reads an unparseable file as empty, with a warning" do
      File.write(path, "not json")

      expect(store.list).to eq([])
      expect(error_output.string).to include("ignoring question store #{path}", "not valid JSON")
      expect(File.read(path)).to eq("not json")
    end

    it "skips entries that aren't objects" do
      File.write(path, JSON.generate([nil, 3, {"id" => "abc123", "status" => "open"}]))

      expect(store.list(open_only: true).map { |r| r["id"] }).to eq(["abc123"])
    end
  end

  describe "#answer" do
    it "stores answered_by when given and leaves it off when not" do
      by = {"actor" => "agent", "via" => {"kind" => "claude", "pane" => "%3", "session" => nil}}
      with = store.add(question: "q1", default: "d1")
      without = store.add(question: "q2", default: "d2")

      expect(store.answer(with["id"], "a", answered_by: by)["answered_by"]).to eq(by)
      expect(store.answer(without["id"], "a")).not_to have_key("answered_by")
      expect(store.list.map { |r| r["answered_by"] }).to eq([by, nil])
    end

    it "marks a question answered and records the answer" do
      record = store.add(question: "q1", default: "d1")

      answered = store.answer(record["id"], "use postgres")

      expect(answered).to include("status" => "answered", "answer" => "use postgres")
      expect(answered["answered_at"]).to be_a(String)
    end

    it "refuses to answer against an unparseable file, leaving it unchanged" do
      File.write(path, "not json")

      expect { store.answer("abc123", "a") }.to raise_error(Workspace::Error, /left unchanged/)
      expect(File.read(path)).to eq("not json")
    end

    it "returns nil for an unknown id" do
      expect(store.answer("nope", "answer")).to be_nil
    end

    it "returns nil for a question that is already answered" do
      record = store.add(question: "q1", default: "d1")
      store.answer(record["id"], "first answer")

      expect(store.answer(record["id"], "second answer")).to be_nil
    end
  end

  describe "#withdraw" do
    it "marks an open question withdrawn, leaving the answer empty" do
      record = store.add(question: "q1", default: "d1")

      withdrawn = store.withdraw(record["id"])

      expect(withdrawn).to include("status" => "withdrawn", "answer" => nil, "answered_at" => nil)
      expect(withdrawn["withdrawn_at"]).to be_a(String)
      expect(store.list(open_only: true)).to eq([])
      expect(store.list.map { |r| r["status"] }).to eq(["withdrawn"])
    end

    it "returns nil for an unknown id, an answered question and a withdrawn one" do
      answered = store.add(question: "q1", default: "d1")
      store.answer(answered["id"], "a")
      withdrawn = store.add(question: "q2", default: "d2")
      store.withdraw(withdrawn["id"])

      expect(store.withdraw("nope")).to be_nil
      expect(store.withdraw(answered["id"])).to be_nil
      expect(store.withdraw(withdrawn["id"])).to be_nil
    end

    it "makes answer return nil" do
      record = store.add(question: "q1", default: "d1")
      store.withdraw(record["id"])

      expect(store.answer(record["id"], "late")).to be_nil
    end

    it "refuses to withdraw against an unparseable file, leaving it unchanged" do
      File.write(path, "not json")

      expect { store.withdraw("abc123") }.to raise_error(Workspace::Error, /left unchanged/)
      expect(File.read(path)).to eq("not json")
    end
  end

  describe "#withdraw_all" do
    it "withdraws only open questions, oldest first, keeping answers" do
      first = store.add(question: "q1", default: "d1")
      answered = store.add(question: "q2", default: "d2")
      store.answer(answered["id"], "a")
      gone = store.add(question: "q3", default: "d3")
      store.withdraw(gone["id"])
      last = store.add(question: "q4", default: "d4")

      changed = store.withdraw_all

      expect(changed.map { |r| r["id"] }).to eq([first["id"], last["id"]])
      expect(changed).to all(include("status" => "withdrawn", "answer" => nil))
      expect(changed.map { |r| r["withdrawn_at"] }).to all(be_a(String))
      records = store.list
      expect(records.map { |r| r["status"] }).to eq(%w[withdrawn answered withdrawn withdrawn])
      expect(records[1]["answer"]).to eq("a")
      expect(store.list(open_only: true)).to eq([])
    end

    it "returns [] and creates nothing when there is no file" do
      expect(store.withdraw_all).to eq([])
      expect(File.exist?(path)).to be(false)
    end

    it "writes nothing when no question is open" do
      record = store.add(question: "q1", default: "d1")
      store.answer(record["id"], "a")
      File.utime(Time.at(1_000_000), Time.at(1_000_000), path)
      bytes = File.read(path)

      expect(store.withdraw_all).to eq([])
      expect(File.read(path)).to eq(bytes)
      expect(File.mtime(path)).to eq(Time.at(1_000_000))
    end

    it "refuses an unparseable file, leaving it unchanged" do
      File.write(path, "not json")

      expect { store.withdraw_all }.to raise_error(Workspace::Error, /left unchanged/)
      expect(File.read(path)).to eq("not json")
    end
  end

  describe "#list" do
    it "raises for a file that isn't valid UTF-8, so workflow status can warn that a question may be hidden" do
      FileUtils.mkdir_p(File.dirname(path))
      File.binwrite(path, "[\"\xFF\"]")

      expect { store.list }.to raise_error(StandardError) { |error| expect(error).to be_a(ArgumentError).or be_a(EncodingError) }
    end
  end

  describe "#peek" do
    def listing = (Dir.glob("**/*", File::FNM_DOTMATCH, base: tmpdir) - ["."]).sort

    it "returns every record, oldest first, and writes nothing" do
      store.add(question: "q1", default: "d1")
      store.withdraw(store.list.first["id"])
      store.add(question: "q2", default: "d2")
      before = listing

      expect(store.peek.map { |r| [r["question"], r["status"]] }).to eq([%w[q1 withdrawn], %w[q2 open]])
      expect(listing).to eq(before)
    end

    it "is empty, and makes nothing, when there is no file" do
      expect(store.peek).to eq([])
      expect(listing).to eq([])
    end

    it "raises Workspace::Error for a file that isn't valid UTF-8" do
      FileUtils.mkdir_p(File.dirname(path))
      File.binwrite(path, "[\"\xFF\"]")

      expect { store.peek }.to raise_error(Workspace::Error, /can't be read/)
    end

    it "raises for corrupt JSON without warning" do
      File.write(path, "{nope")

      expect { store.peek }.to raise_error(Workspace::Error, /can't be read/)
      expect(error_output.string).to eq("")
    end

    it "raises for the wrong JSON type" do
      File.write(path, "{}")

      expect { store.peek }.to raise_error(Workspace::Error, /not a JSON list/)
    end

    it "raises for a directory that can't be searched" do
      skip "root ignores directory modes" if Process.uid.zero?
      store.add(question: "q1", default: "d1")
      File.chmod(0o000, tmpdir)
      begin
        expect { store.peek }.to raise_error(Workspace::Error, /Could not access/)
      ensure
        File.chmod(0o700, tmpdir)
      end
    end
  end
end
