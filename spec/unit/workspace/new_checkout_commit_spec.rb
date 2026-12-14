require "spec_helper"

RSpec.describe Workspace::NewCheckoutCommit do
  let(:root) { "/src/app" }
  let(:id) { "a" * 40 }
  let(:local) { [] }
  let(:origin) { [] }
  let(:commits) { {} }
  let(:urls) { {"origin" => "git@github.com:me/app.git", "upstream" => "https://github.com/Team/App.git"} }
  let(:git) { instance_double(Workspace::Git, default_branch: "main", find_matching_branches: [], fetch_commit: nil) }
  let(:repo_remote) { Workspace::RepoRemote.new(ssh_hosts: instance_double(Workspace::SshHostResolver, hostname: nil)) }
  subject(:namer) { described_class.new(git: git, repo_remote: repo_remote) }

  before do
    allow(git).to receive(:local_branch_exists?) { |name, repo:| repo == root && local.include?(name) }
    allow(git).to receive(:remote_branch_exists?) { |name, repo:| repo == root && origin.include?(name) }
    allow(git).to receive(:rev_parse) { |path, rev| commits[rev] if path == root }
    allow(git).to receive(:remote_effective_url) { |_path, remote| urls[remote] }
  end

  def answer(commit, label) = described_class::Answer.new(commit: commit, label: label, unreadable: nil)

  def unknown_base(base)
    raise_error(Workspace::Error) { |e|
      expect(e.code).to eq("unknown_base")
      expect(e.details).to eq("base" => base)
      expect(e.message).to include(base.inspect, "is not a branch, tag or commit of this repository, so nothing was started")
    }
  end

  describe "a branch that is there" do
    before { commits.merge!("refs/heads/topic" => id, "refs/remotes/origin/topic" => "b" * 40, "base" => "c" * 40) }

    it "is the local branch first, whatever the base and pull request, with no fetch" do
      local << "topic"
      origin << "topic"

      expect(namer.call(root, branch: "topic", base: "base", pull_request: {number: "7", repo: "me/app"})).to eq(answer(id, "topic"))
      expect(git).not_to have_received(:find_matching_branches)
      expect(git).not_to have_received(:fetch_commit)
    end

    it "is origin's branch next, whatever the base, with no fetch" do
      origin << "topic"

      expect(namer.call(root, branch: "topic", base: "base")).to eq(answer("b" * 40, "origin/topic"))
      expect(git).not_to have_received(:find_matching_branches)
    end

    it "is origin's branch when the fetch brings it in" do
      allow(git).to receive(:find_matching_branches).with("topic", repo: root) { origin.push("topic").dup }

      expect(namer.call(root, branch: "topic", base: "base")).to eq(answer("b" * 40, "origin/topic"))
    end

    it "is unreadable when git can't read the branch" do
      local << "gone"

      found = namer.call(root, branch: "gone")

      expect(found.commit).to be_nil
      expect(found.unreadable).to include("refs/heads/gone")
    end
  end

  describe "a new branch" do
    it "is the base as written, read after one fetch" do
      allow(git).to receive(:find_matching_branches) { commits["origin/main"] = id and [] }

      expect(namer.call(root, branch: "topic", base: "origin/main")).to eq(answer(id, "origin/main"))
      expect(git).to have_received(:find_matching_branches).once
      expect(git).not_to have_received(:default_branch)
    end

    it "is the default branch, read after the fetch, with no base" do
      allow(git).to receive(:find_matching_branches) { allow(git).to receive(:default_branch).with(repo: root).and_return("trunk") and [] }
      commits["trunk"] = id

      expect(namer.call(root, branch: "topic")).to eq(answer(id, "trunk"))
    end

    it "is the base when the fetch brought only branches with similar names" do
      allow(git).to receive(:find_matching_branches).and_return(["topic-2"])
      commits["base"] = id

      expect(namer.call(root, branch: "topic", base: "base")).to eq(answer(id, "base"))
    end

    it "is the main checkout's HEAD for a name that is another remote's branch" do
      allow(git).to receive(:find_matching_branches).and_return(["upstream/topic"])
      commits.merge!("HEAD" => id, "base" => "c" * 40)

      expect(namer.call(root, branch: "upstream/topic", base: "base")).to eq(answer(id, "HEAD"))
    end

    it "refuses a base git can't find" do
      expect { namer.call(root, branch: "topic", base: "nope") }.to unknown_base("nope")
    end

    it "refuses a default branch git can't find" do
      expect { namer.call(root, branch: "topic") }.to unknown_base("main")
    end

    it "refuses a base that starts with a dash without giving it to git" do
      expect { namer.call(root, branch: "topic", base: "--all") }.to unknown_base("--all")
      expect(git).not_to have_received(:rev_parse)
    end

    it "refuses a range or an excluded ref, which rev-parse answers with more than a commit id" do
      commits.merge!("^main" => "^#{id}", "a...b" => "#{id}\n#{id}\n^#{id}")

      expect { namer.call(root, branch: "topic", base: "^main") }.to unknown_base("^main")
      expect { namer.call(root, branch: "topic", base: "a...b") }.to unknown_base("a...b")
    end
  end

  describe "a pull request" do
    def head(repo) = namer.call(root, branch: "pr-7", pull_request: {number: "7", repo: repo})

    it "is its head, fetched from the remote that is its repository, even when origin has a branch of that name" do
      origin << "pr-7"
      allow(git).to receive(:fetch_commit).with(root, "upstream", "refs/pull/7/head").and_return(id)

      expect(head("team/app")).to eq(answer(id, "pull request #7"))
      expect(head("github.com/team/app")).to eq(answer(id, "pull request #7"))
      expect(git).not_to have_received(:find_matching_branches)
    end

    it "is unreadable, with the reason, when the head can't be fetched" do
      found = head("me/app")

      expect(git).to have_received(:fetch_commit).with(root, "origin", "refs/pull/7/head")
      expect(found).to have_attributes(commit: nil, unreadable: "pull request #7 could not be fetched from origin")
    end

    it "is unreadable, with no fetch, when no remote is its repository" do
      found = head("other/app")

      expect(found).to have_attributes(commit: nil, unreadable: a_string_including("other/app"))
      expect(git).not_to have_received(:fetch_commit)
    end

    it "reads a missing repository as the only remote there is, and does not guess between two" do
      expect(head(nil)).to have_attributes(commit: nil, unreadable: a_string_including("not known which repository"))

      urls.delete("upstream")
      allow(git).to receive(:fetch_commit).with(root, "origin", "refs/pull/7/head").and_return(id)
      expect(head(nil)).to eq(answer(id, "pull request #7"))
    end
  end
end
