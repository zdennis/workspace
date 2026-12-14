require "tmpdir"
require "json"
require "digest"
require "spec_helper"

RSpec.describe Workspace::WorkflowSourceFetcher do
  let(:state) { Dir.mktmpdir }
  let(:stage) { File.join(state, "stage") }
  let(:calls) { [] }
  let(:now) { Time.utc(2026, 11, 9, 12, 0, 0) }
  let(:listing) do
    [{"type" => "file", "name" => "b.yml", "path" => "wf/b.yml", "sha" => "sha-b"},
      {"type" => "file", "name" => "a.yml", "path" => "wf/a.yml", "sha" => "sha-a"},
      {"type" => "file", "name" => "README.md", "path" => "wf/README.md", "sha" => "sha-r"},
      {"type" => "file", "name" => ".hidden.yml", "path" => "wf/.hidden.yml", "sha" => "sha-h"},
      {"type" => "dir", "name" => "sub.yml", "path" => "wf/sub.yml", "sha" => "sha-d"}]
  end
  let(:responses) { {} }

  def sha(ref) = Digest::SHA1.hexdigest(ref)
  let(:runner) do
    ->(argv, chdir:, timeout:) do
      calls << argv
      if argv.last.include?("/commits/")
        next responses.fetch(argv.last) if responses.key?(argv.last)
        next ["#{sha(CGI.unescape(argv.last.split("/commits/").last))}\n", "", true]
      end
      key = argv.last.sub("?ref=#{sha("HEAD")}", "")
      next responses.fetch(key) if responses.key?(key)
      next [JSON.generate(listing), "", true] unless argv.include?("-H")
      ["body of #{key}\n", "", true]
    end
  end
  let(:entry) { "acme/widgets/wf" }
  subject(:fetcher) { described_class.new(runner: runner, clock: -> { now }) }

  after { FileUtils.rm_rf(state) }

  describe "a GitHub source" do
    it "writes the yml files and a manifest into the given directory" do
      result = fetcher.fetch(entry, into: stage)

      expect(result.dir).to eq(stage)
      expect(result.local).to be(false)
      expect(Dir.children(stage).sort).to eq(%w[a.yml b.yml manifest.json])
      expect(File.read(File.join(stage, "a.yml"))).to eq("body of repos/acme/widgets/contents/wf/a.yml\n")
    end

    it "records the source, ref, per-file shas and install time" do
      url = "https://github.com/acme/widgets/tree/v2/wf"
      ref_stage = File.join(state, "ref-stage")
      fetcher.fetch(url, into: ref_stage)

      manifest = JSON.parse(File.read(File.join(ref_stage, "manifest.json")))
      expect(manifest).to eq("source" => url, "ref" => "v2", "commit" => sha("v2"), "files" => {"a.yml" => "sha-a", "b.yml" => "sha-b"},
        "installed_at" => "2026-11-09T12:00:00Z")
    end

    it "finds a ref holding slashes by trying longer refs while GitHub says the ref is unknown" do
      url = "https://github.com/acme/widgets/tree/me/topic/wf"
      responses["repos/acme/widgets/commits/me"] = ["", "gh: No commit found for SHA: me (HTTP 422)", false]
      result = fetcher.fetch(url, into: stage)

      manifest = JSON.parse(File.read(File.join(stage, "manifest.json")))
      expect(manifest["ref"]).to eq("me/topic")
      expect(manifest["commit"]).to eq(sha("me/topic"))
      expect(calls.map(&:last)).to include("repos/acme/widgets/commits/me%2Ftopic",
        "repos/acme/widgets/contents/wf?ref=#{sha("me/topic")}",
        "repos/acme/widgets/contents/wf/a.yml?ref=#{sha("me/topic")}")
      expect(result.dir).to eq(stage)
    end

    it "stops at the first split when the failure is not an unknown ref" do
      url = "https://github.com/acme/widgets/tree/me/topic/wf"
      responses["repos/acme/widgets/commits/me"] = ["", "gh: Bad credentials (HTTP 401)", false]

      expect { fetcher.fetch(url, into: stage) }.to raise_error(Workspace::Error, /Bad credentials/)
      expect(calls.size).to eq(1)
    end

    it "reports the last split's failure when no split names a ref" do
      url = "https://github.com/acme/widgets/tree/no/such/wf"
      responses["repos/acme/widgets/commits/no"] = ["", "gh: No commit found for SHA: no (HTTP 422)", false]
      responses["repos/acme/widgets/commits/no%2Fsuch"] = ["", "gh: No commit found for SHA: no/such (HTTP 422)", false]

      expect { fetcher.fetch(url, into: stage) }.to raise_error(Workspace::Error, %r{SHA: no/such})
      expect(calls.size).to eq(2)
    end

    it "asks for the raw body with the Accept header on every file" do
      fetcher.fetch(entry, into: stage)

      raw = calls.select { |argv| argv.include?("-H") && !argv.last.include?("/commits/") }
      expect(raw.size).to eq(2)
      expect(raw).to all(include("Accept: application/vnd.github.raw"))
    end

    it "asks once for HEAD's commit when no ref is given, with the sha Accept header" do
      fetcher.fetch(entry, into: stage)

      commit_calls = calls.select { |argv| argv.last.include?("/commits/") }
      expect(commit_calls).to eq([["gh", "api", "-H", "Accept: application/vnd.github.sha", "repos/acme/widgets/commits/HEAD"]])
    end

    it "reads the listing and every file at that one commit" do
      fetcher.fetch(entry, into: stage)

      reads = calls.reject { |argv| argv.last.include?("/commits/") }.map(&:last)
      expect(reads.size).to eq(3)
      expect(reads).to all(end_with("?ref=#{sha("HEAD")}"))
    end

    it "gives one commit's files even when the branch moves after the lookup" do
      ref_url = "https://github.com/acme/widgets/tree/main/wf"
      moved = ->(argv, chdir:, timeout:) do
        calls << argv
        next ["#{sha("old")}\n", "", true] if argv.last.include?("/commits/")
        next ["", "gh: Not Found", false] unless argv.last.end_with?("?ref=#{sha("old")}")
        next [JSON.generate(listing), "", true] unless argv.include?("-H")
        ["body\n", "", true]
      end

      result = described_class.new(runner: moved, clock: -> { now }).fetch(ref_url, into: stage)

      expect(result.manifest["commit"]).to eq(sha("old"))
      expect(Dir.children(stage).sort).to eq(%w[a.yml b.yml manifest.json])
    end

    it "refuses a reply that is not a commit id" do
      responses["repos/acme/widgets/commits/HEAD"] = ["<html>nope</html>\n", "", true]

      expect { fetcher.fetch(entry, into: stage) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("workflow_source_failed")
        expect(e.message).to include("no commit id")
      }
      expect(calls.size).to eq(1)
    end

    it "skips dot-files, directories and non-yml files in the listing" do
      fetcher.fetch(entry, into: stage)

      expect(Dir.children(stage).sort).to eq(%w[a.yml b.yml manifest.json])
    end

    describe "a steps/ directory" do
      let(:steps_dir) { {"type" => "dir", "name" => "steps", "path" => "wf/steps", "sha" => "sha-s"} }
      let(:steps_listing) do
        [{"type" => "file", "name" => "z.yml", "path" => "wf/steps/z.yml", "sha" => "sha-z"},
          {"type" => "file", "name" => "notes.md", "path" => "wf/steps/notes.md", "sha" => "sha-n"},
          {"type" => "dir", "name" => "deep.yml", "path" => "wf/steps/deep.yml", "sha" => "sha-d"}]
      end

      before do
        responses["repos/acme/widgets/contents/wf"] = [JSON.generate(listing + [steps_dir]), "", true]
        responses["repos/acme/widgets/contents/wf/steps"] = [JSON.generate(steps_listing), "", true]
      end

      it "fetches the .yml files into steps/ at the one commit and keys the manifest by steps/NAME.yml" do
        result = fetcher.fetch(entry, into: stage)

        expect(Dir.children(File.join(stage, "steps"))).to eq(%w[z.yml])
        expect(File.read(File.join(stage, "steps", "z.yml"))).to eq("body of repos/acme/widgets/contents/wf/steps/z.yml\n")
        expect(result.manifest["files"]).to eq("a.yml" => "sha-a", "b.yml" => "sha-b", "steps/z.yml" => "sha-z")
        reads = calls.reject { |argv| argv.last.include?("/commits/") }.map(&:last)
        expect(reads).to all(end_with("?ref=#{sha("HEAD")}"))
      end

      it "refuses a steps entry that is a link, before fetching any file" do
        responses["repos/acme/widgets/contents/wf"] = [JSON.generate(listing + [steps_dir.merge("type" => "symlink")]), "", true]

        expect { fetcher.fetch(entry, into: stage) }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("workflow_source_failed")
          expect(e.message).to include("steps is a link")
        }
        expect(calls.size).to eq(2)
        expect(File.exist?(File.join(stage, "a.yml"))).to be(false)
      end

      it "refuses a steps entry that is a file" do
        responses["repos/acme/widgets/contents/wf"] = [JSON.generate(listing + [steps_dir.merge("type" => "file")]), "", true]

        expect { fetcher.fetch(entry, into: stage) }.to raise_error(Workspace::Error, /steps is a file/)
      end

      it "refuses a .yml link inside steps/" do
        responses["repos/acme/widgets/contents/wf/steps"] = [JSON.generate(steps_listing + [{"type" => "symlink", "name" => "l.yml", "path" => "wf/steps/l.yml", "sha" => "x"}]), "", true]

        expect { fetcher.fetch(entry, into: stage) }.to raise_error(Workspace::Error, /steps\/l.yml is a link/)
        expect(File.exist?(File.join(stage, "a.yml"))).to be(false)
      end
    end

    it "raises on a later file failure
 and leaves the staging directory to the caller" do
      responses["repos/acme/widgets/contents/wf/b.yml"] = ["", "HTTP 404", false]

      expect { fetcher.fetch(entry, into: stage) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_source_failed") }

      expect(File.read(File.join(stage, "a.yml"))).to eq("body of repos/acme/widgets/contents/wf/a.yml\n")
      expect(File.exist?(File.join(stage, "manifest.json"))).to be(false)
    end

    it "passes gh's stderr through on failure" do
      responses["repos/acme/widgets/contents/wf"] = ["", "gh: Not Found (HTTP 404)", false]

      expect { fetcher.fetch(entry, into: stage) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("workflow_source_failed")
        expect(e.message).to include("Not Found (HTTP 404)")
        expect(e.details["stderr"]).to eq("gh: Not Found (HTTP 404)")
      }
    end

    it "refuses a path that is a file, not a directory" do
      responses["repos/acme/widgets/contents/wf"] = ['{"type":"file"}', "", true]

      expect { fetcher.fetch(entry, into: stage) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_source_failed") }
    end

    it "names the install command when gh is missing" do
      missing = ->(_argv, chdir:, timeout:) { raise Errno::ENOENT }

      expect { described_class.new(runner: missing).fetch(entry, into: stage) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("workflow_source_gh_missing")
        expect(e.message).to include("brew install gh")
      }
    end

    it "reports a timeout" do
      slow = ->(_argv, chdir:, timeout:) { raise Timeout::Error }

      expect { described_class.new(runner: slow).fetch(entry, into: stage) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("workflow_source_failed")
        expect(e.details["timed_out"]).to be(true)
      }
    end

    it "refuses a non-github URL without running anything" do
      expect { fetcher.fetch("https://gitlab.com/acme/widgets/wf", into: stage) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_source_invalid") }
      expect(calls).to be_empty
    end
  end

  describe "a local source" do
    it "answers the directory in place and writes nothing" do
      Dir.mktmpdir do |src|
        result = fetcher.fetch(src, into: stage)

        expect(result.dir).to eq(src)
        expect(result.local).to be(true)
        expect(result.manifest).to be_nil
        expect(calls).to be_empty
        expect(File.exist?(stage)).to be(false)
      end
    end

    it "refuses a directory that is not there" do
      expect { fetcher.fetch("/no/such/workflows-dir", into: stage) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_source_local_missing") }
    end

    it "refuses a directory that is there but not readable" do
      Dir.mktmpdir do |src|
        File.chmod(0o000, src)

        expect { fetcher.fetch(src, into: stage) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_source_local_missing") }
      ensure
        File.chmod(0o755, src)
      end
    end
  end
end
