require "spec_helper"
require "json"
require "tmpdir"

# The library installer over a real global library and a real bundle record: what a bundle's own
# directory does to the library, and what a listed source may do to an entry a bundle holds.
RSpec.describe Workspace::LibrarySourceInstaller do
  around do |example|
    Dir.mktmpdir("library-bundle") do |dir|
      @root = dir
      example.run
    end
  end

  let(:state_dir) { File.join(@root, "state") }
  # Entry file name to what happens right after the entry is written.
  let(:after_write) { {} }
  let(:store) do
    hooks = after_write
    renamer = lambda do |from, to|
      File.rename(from, to)
      hooks[File.basename(to)]&.call
    end
    Workspace::LibraryStore.new(dir: File.join(@root, "global"), scope: "global", renamer: renamer)
  end
  let(:bundles) { Workspace::BundleStore.new(state_dir: state_dir) }
  let(:source) { File.join(@root, "source") }
  let(:listed) { [source] }
  let(:source_dirs) { double("LibrarySourceDirs", entries: listed) }
  let(:fetcher) { double("LibrarySourceFetcher") }
  let(:bundle) { File.join(@root, "bundle") }

  subject(:installer) do
    described_class.new(source_dirs: source_dirs, fetcher: fetcher, store: store, state_dir: state_dir, owners: -> { bundles.library_owners },
      lock: ->(&block) { bundles.with_lock(&block) })
  end

  def put(dir, files)
    files.each do |rel, body|
      FileUtils.mkdir_p(File.dirname(File.join(dir, rel)))
      File.write(File.join(dir, rel), body)
    end
  end

  def replace_bundle(files)
    FileUtils.rm_rf(bundle)
    put(bundle, files)
  end

  def digest_of(kind, name) = Workspace::LibraryStore.digest(store.path_for(kind, name))

  def outcomes(checked) = checked.rows.to_h { |row| [row.ref, row.outcome] }

  # Installs the bundle directory for the first time and answers the `library` mapping of its finished record.
  def install_bundle(files)
    replace_bundle(files)
    checked = installer.check_directory(bundle, owned: {})
    expect(checked.problems).to eq([])
    installer.apply_directory(checked)
    checked.installed_record
  end

  def library_tree
    Dir.glob("**/*", File::FNM_DOTMATCH, base: store.dir).sort.select { |rel| File.file?(File.join(store.dir, rel)) }
      .to_h { |rel| [rel, File.binread(File.join(store.dir, rel))] }
  end

  describe "#check_directory and #apply_directory" do
    it "writes a new entry, and lists it as owned before and after" do
      replace_bundle("play/review.md" => "one\n", "skill/deploy/SKILL.md" => "# D\n")

      checked = installer.check_directory(bundle, owned: {})

      expect(outcomes(checked)).to eq("play/review" => :installed, "skill/deploy" => :installed)
      expect(checked).to be_change
      expect(library_tree).to eq({})

      installer.apply_directory(checked)

      expect(library_tree).to eq("play/review.md" => "one\n", "skill/deploy/SKILL.md" => "# D\n")
      expected = %w[play/review skill/deploy].to_h { |ref| [ref, {"digests" => [digest_of(*ref.split("/"))], "ownership" => "owned"}] }
      expect(checked.installing_record).to eq(expected)
      expect(checked.installed_record).to eq(expected)
    end

    it "changes nothing the second time" do
      owned = install_bundle("play/review.md" => "one\n")

      checked = installer.check_directory(bundle, owned: owned)

      expect(outcomes(checked)).to eq("play/review" => :unchanged)
      expect(checked).not_to be_change
      expect(checked.installed_record).to eq(owned)
    end

    it "updates an entry it wrote, listing the new digest before the old one" do
      owned = install_bundle("play/review.md" => "one\n")
      old = digest_of("play", "review")
      replace_bundle("play/review.md" => "two\n")

      checked = installer.check_directory(bundle, owned: owned)
      installer.apply_directory(checked)

      expect(outcomes(checked)).to eq("play/review" => :updated)
      expect(store.read("play", "review")).to eq("two\n")
      expect(checked.installing_record["play/review"]).to eq("digests" => [digest_of("play", "review"), old], "ownership" => "owned")
      expect(checked.installed_record["play/review"]["digests"]).to eq([digest_of("play", "review")])
    end

    it "writes an entry it holds again when the person deleted it" do
      owned = install_bundle("play/review.md" => "one\n")
      store.delete("play", "review")

      checked = installer.check_directory(bundle, owned: owned)
      installer.apply_directory(checked)

      expect(outcomes(checked)).to eq("play/review" => :installed)
      expect(store.read("play", "review")).to eq("one\n")
    end

    it "shares an identical entry that was already there, and keeps it when the bundle drops it" do
      store.write("play", "review", "one\n")
      shared = install_bundle("play/review.md" => "one\n")
      expect(shared["play/review"]["ownership"]).to eq("shared")

      again = installer.check_directory(bundle, owned: shared)
      expect(again.rows.map { |row| [row.outcome, row.ownership] }).to eq([[:unchanged, "shared"]])
      expect(again.installing_record).to eq(shared)

      replace_bundle({})
      checked = installer.check_directory(bundle, owned: shared)
      installer.apply_directory(checked)

      expect(outcomes(checked)).to eq("play/review" => :kept)
      expect(checked.installed_record).to eq({})
      expect(store.read("play", "review")).to eq("one\n")
    end

    it "refuses to change an entry it only shares" do
      store.write("play", "review", "one\n")
      shared = install_bundle("play/review.md" => "one\n")
      replace_bundle("play/review.md" => "two\n")

      checked = installer.check_directory(bundle, owned: shared)

      expect(checked.rows).to eq([])
      expect(checked.problems).to match([include("file" => "play/review", "code" => "library_entry_exists", "message" => include("already in the global library"))])
    end

    it "refuses an entry the person edited and says how to get the bundle's" do
      owned = install_bundle("play/review.md" => "one\n", "play/other.md" => "x\n")
      store.write("play", "review", "mine\n")

      checked = installer.check_directory(bundle, owned: owned)

      expect(checked.problems).to match([include("file" => "play/review", "code" => "library_entry_exists",
        "message" => include("was changed", "`workspace library remove play/review`"))])
      expect { installer.apply_directory(checked) }.to raise_error(ArgumentError)
      expect(store.read("play", "review")).to eq("mine\n")
    end

    it "refuses a link in the global library, even to the same content" do
      put(@root, "mine.md" => "one\n")
      store.link("play", "review", File.join(@root, "mine.md"))
      replace_bundle("play/review.md" => "one\n")

      checked = installer.check_directory(bundle, owned: {})

      expect(checked.problems).to match([include("code" => "library_entry_exists", "message" => include("is a link"))])
    end

    it "removes a dropped entry it wrote, keeps an edited or linked one, and notes one that is gone" do
      owned = install_bundle("play/a.md" => "a\n", "play/b.md" => "b\n", "play/c.md" => "c\n", "play/d.md" => "d\n", "skill/s/SKILL.md" => "s\n", "skill/s/x/y.txt" => "y\n")
      store.write("play", "b", "mine\n")
      store.delete("play", "c")
      put(@root, "d.md" => "d\n")
      store.link("play", "d", File.join(@root, "d.md"))

      checked = installer.check_directory(File.join(@root, "no-library"), owned: owned)
      installer.apply_directory(checked)

      expect(outcomes(checked)).to eq("play/a" => :removed, "play/b" => :kept, "play/c" => :absent, "play/d" => :kept, "skill/s" => :removed)
      expect(library_tree).to eq("play/b.md" => "mine\n", "play/d.md" => "d\n")
      expect(Dir.children(File.join(store.dir, "skill"))).to eq([])
      expect(checked.installing_record).to eq(owned)
      expect(checked.installed_record).to eq({})
    end

    it "refuses an invalid entry by the checks a source gets, and plans no removal then" do
      owned = install_bundle("play/a.md" => "a\n")
      replace_bundle("skill/s/notes.txt" => "x\n", "prompt/p.md" => "---\nprompt_file: /etc/passwd\n---\n")

      checked = installer.check_directory(bundle, owned: owned)

      expect(checked.problems.map { |row| row["code"] }).to contain_exactly("library_source_invalid", "library_source_prompt_file")
      expect(checked.rows).to eq([])
    end

    it "keeps the executable bit, and takes a change of it for an update" do
      replace_bundle("skill/deploy/SKILL.md" => "# D\n", "skill/deploy/bin/go" => "#!/bin/sh\n")
      script = File.join(bundle, "skill/deploy/bin/go")
      File.chmod(0o755, script)
      checked = installer.check_directory(bundle, owned: {})
      installer.apply_directory(checked)

      installed = File.join(store.path_for("skill", "deploy"), "bin/go")
      expect(File.executable?(installed)).to be(true)
      expect(digest_of("skill", "deploy")).to eq(checked.rows.first.wanted)

      File.chmod(0o644, script)
      changed = installer.check_directory(bundle, owned: checked.installed_record)
      installer.apply_directory(changed)

      expect(outcomes(changed)).to eq("skill/deploy" => :updated)
      expect(File.executable?(installed)).to be(false)
    end

    describe "an interrupted install" do
      it "is finished with every entry it wrote still owned, whichever were written" do
        first = install_bundle("play/a.md" => "a1\n", "play/b.md" => "b1\n", "play/gone.md" => "g\n", "play/gone-too.md" => "g\n")
        store.write("play", "theirs", "t\n")
        replace_bundle("play/a.md" => "a2\n", "play/b.md" => "b2\n", "play/new.md" => "n\n", "play/newer.md" => "n\n", "play/theirs.md" => "t\n")
        installing = installer.check_directory(bundle, owned: first).installing_record
        store.write("play", "a", "a2\n")
        store.write("play", "new", "n\n")
        store.delete("play", "gone")

        checked = installer.check_directory(bundle, owned: installing)
        installer.apply_directory(checked)

        expect(outcomes(checked)).to eq("play/a" => :unchanged, "play/b" => :updated, "play/new" => :unchanged, "play/newer" => :installed,
          "play/theirs" => :unchanged, "play/gone" => :absent, "play/gone-too" => :removed)
        expect(checked.installed_record.transform_values { |entry| entry["ownership"] })
          .to eq("play/a" => "owned", "play/b" => "owned", "play/new" => "owned", "play/newer" => "owned", "play/theirs" => "shared")
        expect(library_tree.values_at("play/a.md", "play/b.md", "play/new.md", "play/newer.md")).to eq(["a2\n", "b2\n", "n\n", "n\n"])
      end

      it "can move on to a third version, and still lists every digest it may have left behind" do
        first = install_bundle("play/a.md" => "a1\n")
        replace_bundle("play/a.md" => "a2\n")
        second = installer.check_directory(bundle, owned: first).installing_record
        store.write("play", "a", "a2\n")
        replace_bundle("play/a.md" => "a3\n")

        checked = installer.check_directory(bundle, owned: second)

        expect(outcomes(checked)).to eq("play/a" => :updated)
        expect(checked.installing_record["play/a"]["digests"]).to eq([checked.rows.first.wanted, *second["play/a"]["digests"]])
      end
    end

    describe "when the library changes between the check and the writes" do
      let(:owned) { install_bundle("play/a.md" => "a1\n", "play/b.md" => "b1\n", "play/gone.md" => "g\n") }
      let(:checked) do
        record = owned
        replace_bundle("play/a.md" => "a2\n", "play/b.md" => "b2\n", "play/new.md" => "n\n")
        installer.check_directory(bundle, owned: record)
      end

      {"an entry to update" => "b", "an entry to delete" => "gone", "the place of a new entry" => "new"}.each do |what, name|
        it "writes nothing when #{what} was edited" do
          checked
          store.write("play", name, "mine\n")
          before = library_tree

          expect { installer.apply_directory(checked) }.to raise_error(Workspace::Error, /play\/#{name} .*changed/) { |error|
            expect(error.code).to eq("library_entry_exists")
            expect(error.details).to eq("ref" => "play/#{name}", "scope" => "global")
          }
          expect(library_tree).to eq(before)
        end
      end

      it "stops when an entry was replaced by a link" do
        checked
        put(@root, "mine.md" => "b1\n")
        store.link("play", "b", File.join(@root, "mine.md"))

        expect { installer.apply_directory(checked) }.to raise_error(Workspace::Error, /play\/b/)
        expect(File.symlink?(store.path_for("play", "b"))).to be(true)
      end

      it "leaves an entry alone that is edited while the ones before it are written" do
        checked
        after_write["a.md"] = -> { File.write(store.path_for("play", "gone"), "mine\n") }

        expect { installer.apply_directory(checked) }.to raise_error(Workspace::Error, /play\/gone/)
        expect(store.read("play", "gone")).to eq("mine\n")
      end

      it "carries on when an entry to update or delete has gone" do
        checked
        store.delete("play", "b")
        store.delete("play", "gone")

        installer.apply_directory(checked)

        expect(library_tree).to eq("play/a.md" => "a2\n", "play/b.md" => "b2\n", "play/new.md" => "n\n")
      end
    end

    it "never deletes through a link that took a directory entry's place while the ones before it were written" do
      owned = install_bundle("play/a.md" => "a\n", "skill/s/SKILL.md" => "s\n")
      mine = File.join(@root, "mine")
      put(mine, "SKILL.md" => "s\n")
      replace_bundle("play/a.md" => "a2\n")
      checked = installer.check_directory(bundle, owned: owned)
      after_write["a.md"] = lambda do
        FileUtils.rm_rf(store.path_for("skill", "s"))
        File.symlink(mine, store.path_for("skill", "s"))
      end

      expect { installer.apply_directory(checked) }.to raise_error(Workspace::Error, /skill\/s/)
      expect(File.symlink?(store.path_for("skill", "s"))).to be(true)
      expect(File.read(File.join(mine, "SKILL.md"))).to eq("s\n")
    end

    it "raises when a directory can't be deleted" do
      owned = install_bundle("skill/s/SKILL.md" => "s\n", "skill/s/sub/x" => "x\n")
      checked = installer.check_directory(File.join(@root, "none"), owned: owned)
      File.chmod(0o555, File.join(store.path_for("skill", "s"), "sub"))

      expect { installer.apply_directory(checked) }.to raise_error(SystemCallError)
    ensure
      Dir.glob(File.join(store.dir, "skill/*/sub")).each { |dir| File.chmod(0o755, dir) }
    end
  end

  describe "a listed source and an entry a bundle holds" do
    def record_bundle(library)
      bundles.save("id" => "team", "version" => "1.0", "source" => bundle, "ref" => nil, "commit" => nil, "state" => "installed",
        "digest" => "d", "workflows" => {}, "library" => library, "projects" => {}, "commands" => {}, "checkout" => nil, "installed_at" => nil)
    end

    # A local source is read in place; one with a manifest is read into the cache, as a GitHub one is.
    def serve(files, cached = false)
      FileUtils.rm_rf(source)
      put(source, files)
      allow(fetcher).to receive(:fetch) do |_entry, into:|
        next Workspace::LibrarySourceFetcher::Result.new(dir: source, local: true, manifest: nil) unless cached
        put(into, files.merge("manifest.json" => JSON.generate("files" => files.transform_values { "sha" })))
        Workspace::LibrarySourceFetcher::Result.new(dir: into, local: false, manifest: {"ref" => nil, "commit" => nil})
      end
    end

    it "can't replace it with a different one, with or without force, and the problem names the bundle" do
      record_bundle(install_bundle("play/review.md" => "one\n"))
      serve("play/review.md" => "two\n", "play/more.md" => "more\n")

      [false, true].each do |force|
        row = installer.install(force: force)["sources"].first
        expect(row["outcome"]).to eq("refused")
        expect(row["problems"]).to match([include("file" => "play/review", "code" => "library_entry_exists", "message" => include("bundle team"))])
      end
      expect(library_tree).to eq("play/review.md" => "one\n")
    end

    it "can't take its place while it is missing" do
      record_bundle(install_bundle("play/review.md" => "one\n"))
      store.delete("play", "review")
      serve("play/review.md" => "two\n")

      row = installer.install(force: true)["sources"].first

      expect(row["problems"]).to match([include("message" => include("bundle team", "missing"))])
      expect(library_tree).to eq({})
    end

    it "installs beside it, and finds the same entry unchanged" do
      record_bundle(install_bundle("play/review.md" => "one\n"))
      serve("play/review.md" => "one\n", "play/more.md" => "more\n")

      row = installer.install["sources"].first

      expect(row["entries"].to_h { |entry| [entry["ref"], entry["outcome"]] }).to eq("play/more" => "installed", "play/review" => "unchanged")
    end

    it "doesn't delete it when the source drops it, owned and shared alike" do
      serve({"play/mine.md" => "m\n", "play/review.md" => "one\n", "play/loose.md" => "l\n"}, :cached)
      installer.install
      held = install_bundle("play/review.md" => "one\n")
      expect(held["play/review"]["ownership"]).to eq("shared")
      held["play/mine"] = {"digests" => [digest_of("play", "mine")], "ownership" => "owned"}
      record_bundle(held)
      serve({"play/other.md" => "o\n"}, :cached)

      row = installer.install["sources"].first

      expect(row["removed"]).to eq(["play/loose"])
      expect(library_tree.keys).to eq(%w[play/mine.md play/other.md play/review.md])
    end

    it "installs nothing when the bundle record can't be read" do
      FileUtils.mkdir_p(File.join(state_dir, ".bundles"))
      File.write(File.join(state_dir, ".bundles/bundles.json"), "{broken")
      serve({"play/more.md" => "more\n"}, :cached)

      [false, true].each do |dry_run|
        expect { installer.install(force: true, dry_run: dry_run) }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("bundle_record_unreadable") }
      end
      expect(library_tree).to eq({})
      expect(Dir.glob(File.join(state_dir, ".library-sources/**/*"))).to eq([])
    end

    it "doesn't read the record when no source is listed, and creates none" do
      listed.clear
      allow(bundles).to receive(:library_owners).and_raise("read")

      expect(installer.install["sources"]).to eq([])
      expect(Dir.exist?(File.join(state_dir, ".bundles"))).to be(false)
    end

    it "holds the bundles' install lock from the check to the last write, and not over the fetch" do
      held = {}
      lock = File.join(state_dir, ".bundles/install.lock")
      look = ->(step) { held[step] = File.exist?(lock) && File.open(lock) { |file| !file.flock(File::LOCK_EX | File::LOCK_NB) } }
      put(source, "play/more.md" => "more\n")
      allow(fetcher).to receive(:fetch) do
        look.call(:fetch)
        Workspace::LibrarySourceFetcher::Result.new(dir: source, local: true, manifest: nil)
      end
      allow(bundles).to receive(:library_owners) { look.call(:check).then { {} } }
      after_write["more.md"] = -> { look.call(:write) }

      installer.install

      expect(held).to eq(fetch: false, check: true, write: true)
    end

    it "makes no lock file in a dry run" do
      serve("play/more.md" => "more\n")
      expect(installer.install(dry_run: true)["sources"].first["outcome"]).to eq("installed")
      expect(Dir.exist?(File.join(state_dir, ".bundles"))).to be(false)
    end
  end
end
