require "spec_helper"

RSpec.describe Workspace::GithubSourceClient do
  let(:commit) { "0123456789abcdef0123456789abcdef01234567" }
  let(:calls) { [] }
  let(:replies) { {} }
  let(:runner) do
    ->(argv, chdir:, timeout:) do
      calls << argv
      replies.fetch(argv.last) { argv.last.include?("/commits/") ? ["#{commit}\n", "", true] : ["[]", "", true] }
    end
  end
  let(:client) { described_class.new(kind: "workflow", runner: runner, clock: -> { Time.utc(2026, 11, 9, 12) }) }
  let(:entry) { "https://github.com/acme/widgets/tree/main/wf" }

  def parse(text) = Workspace::WorkflowSource.parse(text)

  describe "#resolve" do
    it "asks for the commit once, with the sha Accept header, and yields it" do
      parsed, seen = client.resolve(entry, parse(entry)) { |candidate| candidate.commit }

      expect(seen).to eq(commit)
      expect(parsed.commit).to eq(commit)
      expect(parsed.ref).to eq("main")
      expect(calls).to eq([["gh", "api", "-H", "Accept: application/vnd.github.sha", "repos/acme/widgets/commits/main"]])
    end

    it "asks for HEAD when no ref is given" do
      client.resolve("acme/widgets/wf", parse("acme/widgets/wf")) { |candidate| candidate }

      expect(calls.map(&:last)).to eq(["repos/acme/widgets/commits/HEAD"])
    end

    it "encodes the slashes of a ref as %2F" do
      url = "https://github.com/acme/widgets/tree/a/b/wf"
      replies["repos/acme/widgets/commits/a"] = ["", "gh: No commit found for SHA: a (HTTP 422)", false]

      parsed, = client.resolve(url, parse(url)) { |candidate| candidate }

      expect(calls.map(&:last)).to eq(["repos/acme/widgets/commits/a", "repos/acme/widgets/commits/a%2Fb"])
      expect(parsed.ref).to eq("a/b")
      expect(parsed.path).to eq("wf")
    end

    it "moves on past the 'No commit found for the ref' wording too" do
      url = "https://github.com/acme/widgets/tree/a/b/wf"
      replies["repos/acme/widgets/commits/a"] = ["", "gh: No commit found for the ref a (HTTP 404)", false]

      parsed, = client.resolve(url, parse(url)) { |candidate| candidate }

      expect(parsed.ref).to eq("a/b")
    end

    it "raises when the last split's ref is unknown" do
      url = "https://github.com/acme/widgets/tree/a/b/wf"
      %w[a a%2Fb].each do |ref|
        replies["repos/acme/widgets/commits/#{ref}"] = ["", "gh: No commit found for SHA: #{ref} (HTTP 422)", false]
      end

      expect { client.resolve(url, parse(url)) { |candidate| candidate } }.to raise_error(Workspace::Error, /No commit found for SHA: a%2Fb/)
      expect(calls.size).to eq(2)
    end

    it "stops at any other failure" do
      url = "https://github.com/acme/widgets/tree/a/b/wf"
      replies["repos/acme/widgets/commits/a"] = ["", "gh: Bad credentials (HTTP 401)", false]

      expect { client.resolve(url, parse(url)) { |candidate| candidate } }.to raise_error(Workspace::Error, /Bad credentials/)
      expect(calls.size).to eq(1)
    end

    it "refuses a reply that is not a commit id" do
      replies["repos/acme/widgets/commits/main"] = ["not a sha\n", "", true]

      expect { client.resolve(entry, parse(entry)) { |candidate| candidate } }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("workflow_source_failed")
      }
    end

    it "names the kind in the error code" do
      replies["repos/acme/widgets/commits/main"] = ["<html>", "", true]
      library = described_class.new(kind: "library", runner: runner)

      expect { library.resolve(entry, parse(entry)) { |candidate| candidate } }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("library_source_failed")
      }
    end
  end

  describe "reads after resolve" do
    it "carry the commit, not the ref, in the listing and the raw read" do
      parsed, = client.resolve(entry, parse(entry)) { |candidate| candidate }
      client.directory(entry, parsed)
      client.raw(entry, parsed, "wf/a.yml")

      expect(calls.last(2).map(&:last)).to eq(["repos/acme/widgets/contents/wf?ref=#{commit}",
        "repos/acme/widgets/contents/wf/a.yml?ref=#{commit}"])
    end
  end

  describe "#tree" do
    let(:endpoint) { "repos/acme/widgets/git/trees/#{commit}%3Aa%20b%2Fwf?recursive=1" }
    let(:parsed) { Workspace::WorkflowSource::Parsed.new(kind: :github, owner: "acme", repo: "widgets", path: "a b/wf", commit: commit) }

    it "lists the directory at the commit in one call" do
      entries = [{"path" => "x.yml", "mode" => "100644", "type" => "blob", "size" => 3}]
      replies[endpoint] = [JSON.generate("tree" => entries, "truncated" => false), "", true]

      expect(client.tree(entry, parsed)).to eq(entries)
      expect(calls).to eq([["gh", "api", endpoint]])
    end

    it "refuses a listing GitHub cut short" do
      replies[endpoint] = [JSON.generate("tree" => [], "truncated" => true), "", true]

      expect { client.tree(entry, parsed) }.to raise_error(Workspace::Error, /too many files/) { |e| expect(e.code).to eq("workflow_source_failed") }
    end

    ["<html>", "[]", "{}", '{"tree":[1],"truncated":false}', '{"tree":[{"mode":"100644"}],"truncated":false}'].each do |reply|
      it "refuses the reply #{reply}" do
        replies[endpoint] = [reply, "", true]

        expect { client.tree(entry, parsed) }.to raise_error(Workspace::Error, /unreadable file listing/)
      end
    end
  end

  describe "#manifest" do
    it "holds the ref as typed and the commit" do
      parsed, = client.resolve(entry, parse(entry)) { |candidate| candidate }

      expect(client.manifest(entry, parsed, {"a.yml" => "s"})).to eq("source" => entry, "ref" => "main", "commit" => commit,
        "files" => {"a.yml" => "s"}, "installed_at" => "2026-11-09T12:00:00Z")
    end

    it "carries nested file paths as the files map's keys" do
      parsed, = client.resolve(entry, parse(entry)) { |candidate| candidate }

      expect(client.manifest(entry, parsed, {"a.yml" => "s", "support/helper.rb" => "t", "steps/z.yml" => "u"})).to include(
        "files" => {"a.yml" => "s", "support/helper.rb" => "t", "steps/z.yml" => "u"}
      )
    end
  end
end
