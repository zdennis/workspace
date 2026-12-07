require "spec_helper"

RSpec.describe Workspace::RepoRemote do
  let(:hosts) { {} }
  let(:resolver) { double("ssh_hosts").tap { |d| allow(d).to receive(:hostname) { |name| hosts[name] } } }
  subject(:remote) { described_class.new(ssh_hosts: resolver) }

  describe "#owner_repo" do
    {
      "https://github.com/Acme/Widget.git" => %w[acme widget],
      "https://github.com/acme/widget" => %w[acme widget],
      "https://github.com/acme/widget/" => %w[acme widget],
      "https://user@github.com:8443/acme/widget.git" => %w[acme widget],
      "ssh://git@github.com/acme/widget.git" => %w[acme widget],
      "ssh://github.com:22/acme/widget" => %w[acme widget],
      "git@github.com:acme/widget.git" => %w[acme widget],
      "gh-alias:acme/widget" => %w[acme widget]
    }.each do |url, expected|
      it "reads #{url}" do
        expect(remote.owner_repo(url)).to eq(expected)
      end
    end

    it "returns nil for a local path" do
      expect(remote.owner_repo("/home/me/widget")).to be_nil
      expect(remote.owner_repo("../widget")).to be_nil
    end

    it "returns nil for a three-segment path" do
      expect(remote.owner_repo("https://gitlab.com/group/sub/repo.git")).to be_nil
    end

    it "never calls the resolver" do
      boom = double("ssh_hosts")
      allow(boom).to receive(:hostname).and_raise("resolver called")
      expect(described_class.new(ssh_hosts: boom).owner_repo("git@alias:acme/widget.git")).to eq(%w[acme widget])
    end
  end

  describe "#repository_id" do
    it "keeps github.com without asking ssh" do
      expect(resolver).not_to receive(:hostname)
      expect(remote.repository_id("git@github.com:Acme/Widget.git")).to eq("github.com/acme/widget")
    end

    it "swaps an ssh alias for the host ssh reports" do
      hosts["gh-alias"] = "github.com"
      expect(remote.repository_id("gh-alias:acme/widget")).to eq("github.com/acme/widget")
      expect(remote.repository_id("ssh://gh-alias/acme/widget.git")).to eq("github.com/acme/widget")
    end

    it "keeps the written host when ssh cannot say" do
      expect(remote.repository_id("git@Example.com:acme/widget")).to eq("example.com/acme/widget")
    end

    it "does not ask ssh for an https host" do
      expect(resolver).not_to receive(:hostname)
      expect(remote.repository_id("https://gitlab.com/acme/widget.git")).to eq("gitlab.com/acme/widget")
    end

    it "returns nil for a local path or three segments" do
      expect(remote.repository_id("/tmp/x")).to be_nil
      expect(remote.repository_id("https://gitlab.com/a/b/c")).to be_nil
    end
  end
end
