require "tmpdir"
require "json"
require "spec_helper"

RSpec.describe Workspace::LibrarySourceFetcher do
  let(:state) { Dir.mktmpdir }
  let(:stage) { File.join(state, "stage") }
  let(:calls) { [] }
  let(:now) { Time.utc(2026, 11, 9, 12, 0, 0) }
  let(:entry) { "acme/lib/root" }
  let(:commit) { "c" * 40 }

  def dir(name, path) = {"type" => "dir", "name" => name, "path" => path}

  def file(name, path, sha) = {"type" => "file", "name" => name, "path" => path, "sha" => sha}

  # Maps the endpoint (the last argv word) to a listing; a raw fetch echoes its endpoint.
  let(:listings) do
    {
      "repos/acme/lib/contents/root" => [dir("play", "root/play"), dir("skill", "root/skill"), dir("spine", "root/spine"),
        dir("extras", "root/extras")],
      "repos/acme/lib/contents/root/play" => [file("b.md", "root/play/b.md", "sha-b"), file("a.md", "root/play/a.md", "sha-a"),
        file("notes.txt", "root/play/notes.txt", "sha-n"), file("Bad_Name.md", "root/play/Bad_Name.md", "sha-x"),
        dir("sub.md", "root/play/sub.md")],
      "repos/acme/lib/contents/root/skill" => [dir("tdd", "root/skill/tdd"), dir("empty", "root/skill/empty"),
        file("stray.md", "root/skill/stray.md", "sha-s")],
      "repos/acme/lib/contents/root/skill/tdd" => [file("SKILL.md", "root/skill/tdd/SKILL.md", "sha-t"),
        file("extra.md", "root/skill/tdd/extra.md", "sha-e")],
      "repos/acme/lib/contents/root/skill/empty" => [file("other.md", "root/skill/empty/other.md", "sha-o")],
      "repos/acme/lib/contents/root/spine" => [dir("basic", "root/spine/basic")],
      "repos/acme/lib/contents/root/spine/basic" => [file("README.md", "root/spine/basic/README.md", "sha-r")]
    }
  end
  let(:runner) do
    ->(argv, chdir:, timeout:) do
      calls << argv
      next ["#{commit}\n", "", true] if argv.last.include?("/commits/")
      key = argv.last.sub(/\?ref=\h{40}\z/, "")
      next ["body of #{key}\n", "", true] if argv.include?("-H")
      next [JSON.generate(listings.fetch(key)), "", true] if listings.key?(key)
      ["", "gh: Not Found", false]
    end
  end
  subject(:fetcher) { described_class.new(runner: runner, clock: -> { now }) }

  after { FileUtils.rm_rf(state) }

  describe "a GitHub source" do
    it "fetches one body file per entry of each kind that is present" do
      result = fetcher.fetch(entry, into: stage)

      expect(result.local).to be(false)
      written = Dir.glob("**/*", base: stage).select { |p| File.file?(File.join(stage, p)) }.sort
      expect(written).to eq(%w[manifest.json play/a.md play/b.md skill/tdd/SKILL.md spine/basic/README.md])
      expect(File.read(File.join(stage, "skill/tdd/SKILL.md"))).to eq("body of repos/acme/lib/contents/root/skill/tdd/SKILL.md\n")
    end

    it "records the source, ref, per-file shas and install time" do
      result = fetcher.fetch(entry, into: stage)

      expected = {"source" => entry, "ref" => nil, "commit" => commit,
                  "files" => {"play/a.md" => "sha-a", "play/b.md" => "sha-b", "skill/tdd/SKILL.md" => "sha-t",
                              "spine/basic/README.md" => "sha-r"},
                  "installed_at" => "2026-11-09T12:00:00Z"}
      expect(result.manifest).to eq(expected)
      expect(JSON.parse(File.read(File.join(stage, "manifest.json")))).to eq(expected)
    end

    it "lists no directory of a kind the source lacks" do
      fetcher.fetch(entry, into: stage)

      expect(calls.map(&:last)).not_to include("repos/acme/lib/contents/root/prompt?ref=#{commit}")
      expect(calls.map(&:last)).not_to include("repos/acme/lib/contents/root/extras?ref=#{commit}")
    end

    it "tries a /tree/ URL's shorter ref first and moves on when GitHub does not know it" do
      url = "https://github.com/acme/lib/tree/topic/one/root"
      tried = []
      split_runner = ->(argv, chdir:, timeout:) do
        tried << argv.last
        next ["", "gh: No commit found for SHA: topic (HTTP 422)", false] if argv.last == "repos/acme/lib/commits/topic"
        next ["#{commit}\n", "", true] if argv.last == "repos/acme/lib/commits/topic%2Fone"
        next [JSON.generate([dir("play", "root/play")]), "", true] if argv.last == "repos/acme/lib/contents/root?ref=#{commit}"
        next [JSON.generate([file("a.md", "root/play/a.md", "sha-a")]), "", true] if argv.last.include?("/root/play?")
        ["text", "", true]
      end

      result = described_class.new(runner: split_runner, clock: -> { now }).fetch(url, into: stage)

      expect(tried.first).to eq("repos/acme/lib/commits/topic")
      expect(result.manifest["ref"]).to eq("topic/one")
      expect(result.manifest["commit"]).to eq(commit)
      expect(result.manifest["files"]).to eq("play/a.md" => "sha-a")
    end

    it "raises library_source_failed when gh fails" do
      failing = ->(_argv, chdir:, timeout:) { ["", "boom", false] }

      expect { described_class.new(runner: failing).fetch(entry, into: stage) }
        .to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("library_source_failed")
          expect(e.message).to include("library source #{entry}")
        }
    end

    it "raises library_source_gh_missing when gh is not installed" do
      missing = ->(_argv, chdir:, timeout:) { raise Errno::ENOENT }

      expect { described_class.new(runner: missing).fetch(entry, into: stage) }
        .to raise_error(Workspace::Error) { |e| expect(e.code).to eq("library_source_gh_missing") }
    end

    it "raises library_source_failed with timed_out when gh runs too long" do
      slow = ->(_argv, chdir:, timeout:) { raise Timeout::Error }

      expect { described_class.new(runner: slow).fetch(entry, into: stage) }
        .to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("library_source_failed")
          expect(e.details["timed_out"]).to be(true)
        }
    end
  end

  describe "a local source" do
    it "answers its own directory and copies nothing" do
      result = fetcher.fetch(state, into: stage)

      expect(result.dir).to eq(state)
      expect(result.local).to be(true)
      expect(result.manifest).to be_nil
      expect(calls).to be_empty
    end

    it "raises library_source_local_missing for a missing directory" do
      expect { fetcher.fetch(File.join(state, "nope"), into: stage) }
        .to raise_error(Workspace::Error) { |e| expect(e.code).to eq("library_source_local_missing") }
    end
  end

  it "raises library_source_invalid for an entry that is not a source" do
    expect { fetcher.fetch("https://example.com/a/b/c", into: stage) }
      .to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("library_source_invalid")
        expect(e.details).to eq("source" => "https://example.com/a/b/c")
      }
  end
end
