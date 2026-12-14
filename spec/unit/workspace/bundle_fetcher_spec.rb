require "cgi"
require "json"
require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::BundleFetcher do
  let(:tmp) { File.realpath(Dir.mktmpdir) }
  let(:stage) { File.join(tmp, "stage") }
  let(:commit) { "c" * 40 }
  let(:source) { "https://github.com/acme/bundles/tree/main/teams/web" }
  let(:calls) { [] }
  let(:png) { "\x89PNG\r\n\x1A\n\x00\xFF\xFE\r\n".b }
  let(:files) do
    {
      "bundle.yml" => "id: web\nversion: \"1\"\n",
      "README.md" => "about",
      "scripts/release.sh" => "echo",
      "workflows/ship.yml" => "id: ship\n",
      "workflows/steps/common.yml" => "steps: []\n",
      "library/skill/deploy/SKILL.md" => "# Deploy\n",
      "library/skill/deploy/assets/logo #1.png" => png,
      "library/skill/deploy/bin/run" => "#!/bin/sh\n",
      "project-defaults/project.yml" => "commands:\n  test: bin/test\n"
    }
  end
  let(:modes) { {"library/skill/deploy/bin/run" => "100755"} }
  let(:extra_entries) { [] }
  let(:truncated) { false }
  let(:tree) do
    [{"path" => "workflows", "mode" => "040000", "type" => "tree"}] +
      files.map { |path, text| {"path" => path, "mode" => modes.fetch(path, "100644"), "type" => "blob", "size" => text.bytesize} } + extra_entries
  end
  let(:runner) do
    ->(argv, chdir:, timeout:) do
      calls << argv.last
      case argv.last
      when %r{/commits/} then ["#{commit}\n", "", true]
      when %r{/git/trees/} then [JSON.generate("tree" => tree, "truncated" => truncated), "", true]
      when %r{/contents/teams/web/(.+)\?ref=#{commit}\z}
        # As TimedProcess answers: the bytes, marked as UTF-8.
        [files.fetch(CGI.unescapeURIComponent($1)).dup.force_encoding(Encoding::UTF_8), "", true]
      else ["", "gh: Not Found (HTTP 404)", false]
      end
    end
  end
  let(:fetcher) { described_class.new(runner: runner, home: tmp) }

  after { FileUtils.rm_rf(tmp) }

  def fetch(from = source, working_dir: tmp, &block) = fetcher.fetch(from, into: stage, working_dir: working_dir, &block)

  def written(dir = stage) = Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).select { |path| File.file?(File.join(dir, path)) }.sort

  def blob(path, mode: "100644", type: "blob", size: 1) = {"path" => path, "mode" => mode, "type" => type, "size" => size}

  def refusal(from = source)
    fetch(from)
    nil
  rescue Workspace::Error => e
    e
  end

  def problems(error) = error.details["problems"].map { |each| each.values_at("file", "code") }

  def local_bundle(name = "local")
    dir = File.join(tmp, name)
    files.each do |path, text|
      FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
      File.binwrite(File.join(dir, path), text)
    end
    File.chmod(0o755, File.join(dir, "library/skill/deploy/bin/run"))
    dir
  end

  let(:bundle_files) { files.keys.reject { |path| path.start_with?("README", "scripts") }.sort }

  describe "a GitHub bundle" do
    it "copies the manifest and the three parts, with every file of a skill, and nothing else" do
      fetch

      expect(written).to eq(bundle_files)
      expect(Workspace::BundleContents.new.problems(stage)).to eq([])
    end

    it "answers the source as given, its ref and its commit" do
      expect(fetch.to_h).to eq(dir: stage, source: source, ref: "main", commit: commit)
    end

    it "asks for the commit and the listing once, and reads every file at that commit" do
      fetch

      expect(calls.first(2)).to eq(["repos/acme/bundles/commits/main", "repos/acme/bundles/git/trees/#{commit}%3Ateams%2Fweb?recursive=1"])
      expect(calls.drop(2).size).to eq(bundle_files.size)
      expect(calls.drop(2)).to all(end_with("?ref=#{commit}"))
    end

    it "keeps the bytes of a file that is not text" do
      fetch

      expect(File.binread(File.join(stage, "library/skill/deploy/assets/logo #1.png"))).to eq(png)
    end

    it "keeps the executable bit, and gives it to no other file" do
      fetch

      expect(written.select { |path| File.executable?(File.join(stage, path)) }).to eq(["library/skill/deploy/bin/run"])
    end

    it "yields with bundle.yml alone, before it reads another file" do
      seen = nil
      fetch { |dir| seen = [dir, written(dir), calls.size] }

      expect(seen).to eq([stage, ["bundle.yml"], 3])
    end

    it "yields the list of the files it copies, and of no others" do
      listed = nil
      fetch { |_, paths| listed = paths }

      expect(listed).to eq(written)
      expect(listed).not_to include("README.md")
    end

    it "stops when the block raises, and lets that error through" do
      expect { fetch { raise Errno::EPERM } }.to raise_error(Errno::EPERM)
      expect(written).to eq(["bundle.yml"])
      expect(calls.size).to eq(3)
    end

    it "yields without a bundle.yml when there is none, for the manifest to refuse" do
      files.delete("bundle.yml")

      expect { fetch { |dir| Workspace::BundleManifest.load(dir) } }.to raise_error(Workspace::Error, /bundle.yml is not valid/)
      expect(calls.size).to eq(2)
    end

    it "copies a part with other letter case, for the contents check to name" do
      files["Library/play/review.md"] = files.delete("library/skill/deploy/SKILL.md")
      files.delete_if { |path, _| path.start_with?("library/") }
      fetch

      expect(Workspace::BundleContents.new.problems(stage).map { |each| each.values_at("file", "message") }).to eq([["Library", "must be named library"]])
    end
  end

  describe "a GitHub bundle that can't be copied as it is" do
    it "refuses links and submodules in the bundle's parts, naming each, before it writes anything" do
      extra_entries.push(blob("library/skill/deploy/link", mode: "120000"), blob("workflows/vendor", mode: "160000", type: "commit"))
      error = refusal

      expect(error.code).to eq("bundle_forbidden")
      expect(error.details["source"]).to eq(source)
      expect(problems(error)).to eq([["library/skill/deploy/link", "bundle_forbidden"], ["workflows/vendor", "bundle_forbidden"]])
      expect(File.exist?(stage)).to be(false)
      expect(calls.size).to eq(2)
    end

    it "refuses a part or a bundle.yml that is itself a link" do
      files.delete("bundle.yml")
      extra_entries.push(blob("bundle.yml", mode: "120000"), blob("Workflows", mode: "120000"))
      files.delete_if { |path, _| path.start_with?("workflows/") }

      expect(problems(refusal).map(&:first)).to eq(["Workflows", "bundle.yml"])
    end

    it "leaves a link or a submodule outside the parts alone" do
      extra_entries.push(blob("latest", mode: "120000"), blob("vendor/x", mode: "160000", type: "commit"))
      fetch

      expect(written).to eq(bundle_files)
    end

    ["../evil", "workflows/../../evil", "/etc/evil", "workflows//x.yml", "workflows/./x.yml", "workflows/", "", "workflows/a\0b"].each do |path|
      it "refuses the path #{path.inspect}" do
        extra_entries << blob(path)
        error = refusal

        expect(error.code).to eq("bundle_invalid")
        expect(problems(error)).to eq([[path, "bundle_invalid"]])
        expect(Dir.children(tmp)).to eq([])
      end
    end

    it "refuses two files whose names differ only in letter case" do
      extra_entries << blob("workflows/Ship.yml")
      error = refusal

      expect(error.code).to eq("bundle_invalid")
      expect(error.message).to include("workflows/ship.yml: has the same name as workflows/Ship.yml on a Mac disk")
      expect(File.exist?(stage)).to be(false)
    end

    it "refuses two files whose names differ only in how an accent is stored" do
      extra_entries.push(blob("library/play/café.md"), blob("library/play/café.md"))

      expect(refusal.details["problems"].size).to eq(1)
    end

    it "refuses directories whose names differ only in letter case, once for each pair" do
      extra_entries.push(blob("library/skill/Deploy/one.md"), blob("library/skill/Deploy/two.md"))

      expect(problems(refusal)).to eq([["library/skill/deploy", "bundle_invalid"]])
    end

    it "fails rather than write a file over another when the listing names it twice" do
      extra_entries << blob("workflows/ship.yml")

      expect(refusal.code).to eq("bundle_source_failed")
    end

    it "refuses a file larger than GitHub gives" do
      extra_entries << blob("library/skill/deploy/model.bin", size: Workspace::GithubSourceClient::RAW_MAX_BYTES + 1)

      expect(problems(refusal)).to eq([["library/skill/deploy/model.bin", "bundle_invalid"]])
    end

    it "refuses an entry of a kind it doesn't know" do
      extra_entries << blob("workflows/x", mode: "100644", type: "other")

      expect(problems(refusal)).to eq([["workflows/x", "bundle_invalid"]])
    end
  end

  describe "a GitHub bundle that can't be read" do
    context "when GitHub cuts the listing short" do
      let(:truncated) { true }

      it "fails and writes nothing" do
        error = refusal

        expect(error.code).to eq("bundle_source_failed")
        expect(error.message).to include("too many files")
        expect(File.exist?(stage)).to be(false)
      end
    end

    it "says what gh said when a file can't be read" do
      failing = ->(argv, **options) { argv.last.include?("ship.yml") ? ["", "gh: Server Error (HTTP 502)", false] : runner.call(argv, **options) }
      fetcher = described_class.new(runner: failing)

      expect { fetcher.fetch(source, into: stage, working_dir: tmp) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("bundle_source_failed")
        expect(e.details["stderr"]).to include("HTTP 502")
      }
    end

    it "says that gh is not installed" do
      fetcher = described_class.new(runner: ->(*, **) { raise Errno::ENOENT })

      expect { fetcher.fetch(source, into: stage, working_dir: tmp) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("bundle_source_gh_missing") }
    end

    it "says that gh did not answer in time" do
      fetcher = described_class.new(runner: ->(*, **) { raise Timeout::Error })

      expect { fetcher.fetch(source, into: stage, working_dir: tmp) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("bundle_source_failed")
        expect(e.details["timed_out"]).to be(true)
      }
    end

    ["https://example.com/a/b/c", "acme/bundles", "acme/bundles/../x", "", nil].each do |text|
      it "refuses the source #{text.inspect}" do
        error = refusal(text)

        expect(error.code).to eq("bundle_source_invalid")
        expect(calls).to eq([])
      end
    end
  end

  describe "a local bundle" do
    it "copies the same files as from GitHub, without gh" do
      dir = local_bundle
      FileUtils.touch(File.join(dir, "library/.DS_Store"))
      result = fetch(dir)

      expect(result.to_h).to eq(dir: stage, source: dir, ref: nil, commit: nil)
      expect(written).to eq(bundle_files)
      expect(File.binread(File.join(stage, "library/skill/deploy/assets/logo #1.png"))).to eq(png)
      expect(written.select { |path| File.executable?(File.join(stage, path)) }).to eq(["library/skill/deploy/bin/run"])
      expect(calls).to eq([])
    end

    it "yields with bundle.yml alone" do
      seen = nil
      fetch(local_bundle) { |dir| seen = written(dir) }

      expect(seen).to eq(["bundle.yml"])
    end

    it "starts a relative source from the working directory and answers the absolute path" do
      dir = local_bundle
      sources = {"." => dir, "./" => dir, "./local" => tmp, "../local" => File.join(tmp, "elsewhere"), ".." => File.join(dir, "workflows")}

      sources.each do |text, working_dir|
        FileUtils.rm_rf(stage)
        expect(fetch(text, working_dir: working_dir).source).to eq(dir)
      end
    end

    it "answers the absolute path for a source from ~" do
      dir = local_bundle

      expect(fetch("~/local/").source).to eq(dir)
    end

    it "refuses a link to a file and one to a directory, and copies neither" do
      dir = local_bundle
      File.write(File.join(tmp, "secret"), "x")
      File.symlink(File.join(tmp, "secret"), File.join(dir, "library/skill/deploy/secret"))
      FileUtils.rm_rf(File.join(dir, "workflows"))
      File.symlink(tmp, File.join(dir, "workflows"))
      error = refusal(dir)

      expect(error.code).to eq("bundle_forbidden")
      expect(problems(error).map(&:first)).to eq(["library/skill/deploy/secret", "workflows"])
      expect(File.exist?(stage)).to be(false)
    end

    it "refuses a pipe without waiting for it" do
      dir = local_bundle
      File.mkfifo(File.join(dir, "workflows/pipe"))

      expect(problems(refusal(dir))).to eq([["workflows/pipe", "bundle_invalid"]])
    end

    it "copies hidden files, for the contents check to refuse" do
      dir = local_bundle
      FileUtils.mkdir_p(File.join(dir, "library/skill/deploy/.claude"))
      File.write(File.join(dir, "library/skill/deploy/.claude/settings.json"), "{}")
      fetch(dir)

      expect(Workspace::BundleContents.new.problems(stage).map { |each| each["file"] }).to eq(["library/skill/deploy/.claude"])
    end

    it "fails when a file can't be read" do
      dir = local_bundle
      File.chmod(0o000, File.join(dir, "workflows/ship.yml"))
      error = refusal(dir)

      expect(error.code).to eq("bundle_source_failed")
      expect(error.message).to include("ship.yml")
    end

    it "says when the directory is missing or is a file" do
      File.write(File.join(tmp, "file"), "")

      expect([refusal(File.join(tmp, "nope")), refusal("./file")].map(&:code)).to eq(%w[bundle_source_local_missing] * 2)
    end
  end
end
