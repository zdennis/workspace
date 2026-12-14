require "spec_helper"
require "json"
require "tmpdir"

RSpec.describe Workspace::BundleStore do
  around do |example|
    Dir.mktmpdir("bundle-store") do |dir|
      @state_dir = dir
      example.run
    end
  end

  subject(:store) { described_class.new(state_dir: @state_dir) }

  let(:root) { File.join(@state_dir, ".bundles") }
  let(:path) { File.join(root, "bundles.json") }

  def record(id = "team", **changes)
    {
      "id" => id, "version" => "1.2.0", "source" => "acme/bundles/#{id}", "ref" => "main", "commit" => "a" * 40,
      "state" => "installed", "digest" => "d1", "workflows" => {"ship" => {"digests" => ["w1"]}},
      "library" => {"play/review" => {"digests" => ["l1"], "ownership" => "owned"}},
      "projects" => {"shop" => {"checkout" => "/src/shop", "created_file" => true,
                                "settings" => {"commands.test" => {"values" => ["bin/test"], "ownership" => "owned"}}}},
      "commands" => {"workflows/ship.yml steps.test.status" => "bin/test"}, "checkout" => "/src/shop",
      "installed_at" => "2026-12-14T18:00:00Z"
    }.merge(changes.transform_keys(&:to_s))
  end

  def tree(dir, files)
    files.each do |rel, body|
      FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
      File.write(File.join(dir, rel), body)
    end
    dir
  end

  def staged(files)
    tree(store.staging_dir, files)
  end

  def write_record(text)
    FileUtils.mkdir_p(root)
    File.write(path, text)
  end

  def unreadable
    raise_error(Workspace::Error) { |e|
      expect(e.code).to eq("bundle_record_unreadable")
      expect(e.details).to eq("path" => path)
    }
  end

  describe "the record" do
    it "gives back what was saved, sorted by id, to another store on the same directory" do
      store.save(record("zeta"))
      store.save(record("alpha", ref: nil, commit: nil, checkout: nil))

      other = described_class.new(state_dir: @state_dir)
      expect(other.all).to eq([record("alpha", ref: nil, commit: nil, checkout: nil), record("zeta")])
      expect(other.find("zeta")).to eq(record("zeta"))
      expect(other.find("nope")).to be_nil
    end

    it "keeps old and new digests and values of an install that is going on, false and lists among them" do
      going = record(state: "installing", installed_at: nil, library: {"play/review" => {"digests" => %w[new old], "ownership" => "owned"}},
        projects: {"shop" => {"checkout" => nil, "created_file" => false,
                              "settings" => {"a.b" => {"values" => [false, true], "ownership" => "owned"},
                                             "a.c" => {"values" => [["x"], ["x", "y"]], "ownership" => "shared"}}}})
      store.save(going)

      expect(store.find("team")).to eq(going)
    end

    it "takes a bundle that is being removed, with one or more contents, and still counts it" do
      going = record(state: "removing", library: {"play/review" => {"digests" => %w[new old], "ownership" => "owned"}},
        projects: {"shop" => {"checkout" => nil, "created_file" => false, "settings" => {"a.b" => {"values" => [1], "ownership" => "owned", "absent" => true}}}})
      store.save(going)

      expect(store.find("team")).to eq(going)
      expect(store.library_owners).to eq("play/review" => "team")
    end

    it "replaces a saved record whole" do
      store.save(record)
      store.save(record(version: "2", library: {}))

      expect(store.all).to eq([record(version: "2", library: {})])
    end

    it "leaves the file alone when the same record is saved again" do
      store.save(record)
      before = File.stat(path).ino

      store.save(record)

      expect(File.stat(path).ino).to eq(before)
    end

    it "deletes one record and says whether there was one" do
      store.save(record("a"))
      store.save(record("b"))

      expect(store.delete("a")).to be(true)
      expect(store.delete("a")).to be(false)
      expect(store.all.map { |row| row["id"] }).to eq(["b"])
    end

    it "reads as empty, and creates nothing, before the first install" do
      expect([store.all, store.find("team"), store.workflow_dirs, store.library_owners]).to eq([[], nil, {}, {}])
      expect(Dir.children(@state_dir)).to eq([])
    end

    {
      "an id that is no directory name" => {id: "../up"},
      "an id over 40 characters" => {id: "a" * 41},
      "an unknown state" => {state: "half"},
      "a version that isn't text" => {version: 1.1},
      "a library entry with no digest" => {library: {"play/x" => {"digests" => [], "ownership" => "owned"}}},
      "a library entry nobody owns" => {library: {"play/x" => {"digests" => ["d"]}}},
      "a library ref of an unknown kind" => {library: {"hook/x" => {"digests" => ["d"], "ownership" => "owned"}}},
      "a library ref that climbs out" => {library: {"play/../../x" => {"digests" => ["d"], "ownership" => "owned"}}},
      "a library ref with no name" => {library: {"play" => {"digests" => ["d"], "ownership" => "owned"}}},
      "a workflow id that climbs out" => {workflows: {"../x" => {"digests" => ["d"]}}},
      "an installed workflow with two digests" => {workflows: {"ship" => {"digests" => %w[new old]}}},
      "an installed library entry with two digests" => {library: {"play/x" => {"digests" => %w[new old], "ownership" => "owned"}}},
      "an installed setting with two values" => {projects: {"shop" => {"checkout" => nil, "created_file" => true, "settings" => {"a" => {"values" => [1, 2], "ownership" => "owned"}}}}},
      "a workflow list" => {workflows: ["ship"]},
      "a setting with no value" => {projects: {"shop" => {"checkout" => nil, "created_file" => true, "settings" => {"a" => {"values" => [], "ownership" => "owned"}}}}},
      "an absent mark that isn't true" => {projects: {"shop" => {"checkout" => nil, "created_file" => true, "settings" => {"a" => {"values" => [1], "ownership" => "owned", "absent" => "no"}}}}},
      "a command that isn't text" => {commands: {"place" => nil}}
    }.each do |what, changes|
      it "refuses to save #{what}" do
        expect { store.save(record(**changes)) }.to raise_error(ArgumentError, /bad bundle record/)
        expect(File.exist?(path)).to be(false)
      end
    end
  end

  describe "a record that can't be read" do
    {
      "not JSON" => "{oops",
      "blank" => "",
      "not UTF-8" => "\xFF\xFE",
      "another document" => "[]",
      "a newer version" => JSON.generate("version" => 2, "bundles" => {}),
      "a bundle out of shape" => JSON.generate("version" => 1, "bundles" => {"team" => {"id" => "team"}}),
      "a bundle that isn't a mapping" => JSON.generate("version" => 1, "bundles" => {"team" => []})
    }.each do |what, text|
      it "stops every read and write and keeps the file when it is #{what}" do
        write_record(text)

        expect { store.all }.to unreadable
        expect { store.find("team") }.to unreadable
        expect { store.library_owners }.to unreadable
        expect { store.save(record) }.to unreadable
        expect { store.delete("team") }.to unreadable
        expect(File.binread(path)).to eq(text.b)
      end
    end

    it "refuses a record stored under another bundle's id" do
      write_record(JSON.generate("version" => 1, "bundles" => {"other" => record("team")}))

      expect { store.all }.to unreadable
    end

    it "refuses a record that is out of reach" do
      FileUtils.mkdir_p(path)

      expect { store.all }.to unreadable
    end

    it "gives the workflow catalog no directories instead of an error" do
      store.swap_snapshot("team", staged("workflows/ship.yml" => "x"))
      write_record("{oops")

      expect(store.workflow_dirs).to eq({})
    end
  end

  describe "#with_lock" do
    it "holds the lock for the block, gives back its result and lets go after an error" do
      taken = -> { File.open(File.join(root, "install.lock"), "w") { |file| !file.flock(File::LOCK_EX | File::LOCK_NB) } }

      expect(store.with_lock { taken.call }).to be(true)
      expect { store.with_lock { raise "stop" } }.to raise_error("stop")
      expect(taken.call).to be(false)
    end

    it "lets the record be saved inside the block" do
      store.with_lock { store.save(record) }

      expect(store.find("team")).to eq(record)
    end
  end

  describe "snapshots" do
    def files(id = "team")
      Workspace::LibraryStore.snapshot(store.snapshot_dir(id))
    end

    it "moves the staged directory in, then replaces it whole and leaves nothing beside it" do
      store.swap_snapshot("team", staged("bundle.yml" => "1", "old.txt" => "x"))
      store.swap_snapshot("team", staged("bundle.yml" => "2"))

      expect(files).to eq("bundle.yml" => "2")
      expect(Dir.children(File.join(root, "snapshots"))).to eq(["team"])
      expect(File.exist?(store.staging_dir)).to be(false)
    end

    it "keeps the old snapshot when the swap fails" do
      store.swap_snapshot("team", staged("bundle.yml" => "1"))
      failing = described_class.new(state_dir: @state_dir, renamer: ->(_from, _to) { raise Errno::EACCES })

      expect { failing.swap_snapshot("team", staged("bundle.yml" => "2")) }.to raise_error(Errno::EACCES)

      expect(files).to eq("bundle.yml" => "1")
      expect(Dir.children(File.join(root, "snapshots"))).to eq(["team"])
    end

    it "leaves no snapshot when the first swap fails" do
      failing = described_class.new(state_dir: @state_dir, renamer: ->(_from, _to) { raise Errno::EACCES })

      expect { failing.swap_snapshot("team", staged("bundle.yml" => "1")) }.to raise_error(Errno::EACCES)

      expect(Dir.children(File.join(root, "snapshots"))).to eq([])
    end

    it "puts back the old snapshot of a killed swap when the next one fails too" do
      tree("#{store.snapshot_dir("team")}.replaced", "bundle.yml" => "1")
      failing = described_class.new(state_dir: @state_dir, renamer: ->(_from, _to) { raise Errno::EACCES })

      expect { failing.swap_snapshot("team", staged("bundle.yml" => "2")) }.to raise_error(Errno::EACCES)

      expect(files).to eq("bundle.yml" => "1")
    end

    it "clears an old snapshot a swap was killed before deleting" do
      tree("#{store.snapshot_dir("team")}.replaced", "bundle.yml" => "1")
      tree(store.snapshot_dir("team"), "bundle.yml" => "2")

      store.swap_snapshot("team", staged("bundle.yml" => "3"))

      expect(files).to eq("bundle.yml" => "3")
      expect(Dir.children(File.join(root, "snapshots"))).to eq(["team"])
    end

    it "deletes a snapshot and one set aside, and says whether there was any" do
      store.swap_snapshot("team", staged("bundle.yml" => "1"))
      tree("#{store.snapshot_dir("team")}.replaced", "bundle.yml" => "0")

      expect(store.delete_snapshot("team")).to be(true)
      expect(store.delete_snapshot("team")).to be(false)
      expect(Dir.children(File.join(root, "snapshots"))).to eq([])
    end

    it "deletes the one set aside first, so a delete that stops there leaves the snapshot" do
      store.swap_snapshot("team", staged("bundle.yml" => "1"))
      tree("#{store.snapshot_dir("team")}.replaced", "bundle.yml" => "0")
      allow(FileUtils).to receive(:remove_entry).and_call_original
      allow(FileUtils).to receive(:remove_entry).with(store.snapshot_dir("team")).and_raise(Errno::EACCES)

      expect { store.delete_snapshot("team") }.to raise_error(Errno::EACCES)

      expect(files).to eq("bundle.yml" => "1")
      expect(Dir.children(File.join(root, "snapshots"))).to eq(["team"])
    end

    it "names the directory that holds the snapshot now, and moves nothing" do
      expect(store.current_snapshot_dir("team")).to be_nil

      aside = tree("#{store.snapshot_dir("team")}.replaced", "bundle.yml" => "1")
      expect(store.current_snapshot_dir("team")).to eq(aside)
      expect(Dir.children(File.join(root, "snapshots"))).to eq(["team.replaced"])

      tree(store.snapshot_dir("team"), "bundle.yml" => "2")
      expect(store.current_snapshot_dir("team")).to eq(store.snapshot_dir("team"))
    end

    it "refuses an id that would name another directory" do
      ["..", "a/b", "", nil, "team.replaced"].each do |id|
        expect { store.delete_snapshot(id) }.to raise_error(ArgumentError, /not a bundle id/)
      end
    end
  end

  describe "#workflow_dirs" do
    it "names the workflows directory of each recorded bundle that has one, by id" do
      store.swap_snapshot("zeta", staged("workflows/ship.yml" => "x"))
      store.swap_snapshot("alpha", staged("workflows/ship.yml" => "x"))
      store.swap_snapshot("plays", staged("library/play/a.md" => "x"))
      store.swap_snapshot("stray", staged("workflows/ship.yml" => "x"))
      store.save(record("zeta", state: "installing"))
      %w[alpha plays gone].each { |id| store.save(record(id)) }

      expect(store.workflow_dirs.to_a).to eq(%w[alpha zeta].map { |id| [id, File.join(store.snapshot_dir(id), "workflows")] })
    end
  end

  it "still names a bundle's workflows after a swap was killed between its renames" do
    aside = tree("#{store.snapshot_dir("team")}.replaced", "workflows/ship.yml" => "x")
    store.save(record(state: "installing"))

    expect(store.workflow_dirs).to eq("team" => File.join(aside, "workflows"))
  end

  describe "#library_owners" do
    it "names the bundle of every entry, shared ones too" do
      store.save(record("a", library: {"play/x" => {"digests" => ["d"], "ownership" => "owned"}, "skill/y" => {"digests" => ["d"], "ownership" => "shared"}}))
      store.save(record("b", state: "installing", library: {"play/z" => {"digests" => %w[d e], "ownership" => "owned"}}))

      expect(store.library_owners).to eq("play/x" => "a", "skill/y" => "a", "play/z" => "b")
    end
  end
end
