# frozen_string_literal: true

require "tmpdir"
require "open3"

RSpec.describe Workspace::WorkQueueMergedCheck do
  let(:root) { Dir.mktmpdir }
  let(:origin) { File.join(root, "origin.git") }
  let(:mine) { File.join(root, "mine") }
  let(:other) { File.join(root, "other") }
  let(:stamp) { File.join(root, "stamp") }
  let(:git) { Workspace::Git.new }

  after { FileUtils.remove_entry(root) }

  def sh(dir, *cmd)
    out, err, status = Open3.capture3({"GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_SYSTEM" => "/dev/null"}, "git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@t", *cmd)
    raise "git #{cmd.join(" ")}: #{err}" unless status.success?
    out.strip
  end

  before do
    Dir.mkdir(root + "/seed")
    sh(root + "/seed", "init", "-q", "-b", "main")
    File.write(root + "/seed/a", "1")
    sh(root + "/seed", "add", "a")
    sh(root + "/seed", "commit", "-q", "-m", "one")
    sh(root, "clone", "-q", "--bare", root + "/seed", origin)
    sh(root, "clone", "-q", origin, mine)
    sh(root, "clone", "-q", origin, other)
  end

  def push_from_other(name)
    sh(other, "checkout", "-q", "-b", name)
    File.write(File.join(other, name), name)
    sh(other, "add", name)
    sh(other, "commit", "-q", "-m", name)
    sh(other, "push", "-q", "origin", "#{name}:main")
    sh(other, "rev-parse", "HEAD")
  end

  it "sees a push from another clone after the fetch" do
    commit = push_from_other("feature")
    result = described_class.new(git: git).call([commit], path: mine, stamp: stamp)
    expect(result.problem).to be_nil
    expect(result.merged).to eq([commit])
  end

  it "does not fetch within the interval" do
    commit = push_from_other("feature")
    check = described_class.new(git: git)
    File.write(stamp, "")
    expect(check.call([commit], path: mine, stamp: stamp).merged).to eq([])
  end

  it "still answers merged after the need's branch is merged elsewhere and deleted here and on origin" do
    sh(mine, "checkout", "-q", "-b", "topic")
    File.write(File.join(mine, "t"), "t")
    sh(mine, "add", "t")
    sh(mine, "commit", "-q", "-m", "topic")
    commit = sh(mine, "rev-parse", "HEAD")
    sh(mine, "push", "-q", "origin", "topic")
    expect(described_class.new(git: git).call([commit], path: mine, stamp: "#{stamp}-before").merged).to eq([])

    sh(other, "fetch", "-q", "origin")
    sh(other, "merge", "-q", "--no-ff", "-m", "merge topic", "origin/topic")
    sh(other, "push", "-q", "origin", "main", ":topic")
    sh(mine, "checkout", "-q", "main")
    sh(mine, "branch", "-q", "-D", "topic")

    expect(described_class.new(git: git).call([commit], path: mine, stamp: stamp).merged).to eq([commit])
  end

  it "names the command that helps when origin's default branch was renamed, and sees the merge after it" do
    commit = push_from_other("feature")
    sh(origin, "branch", "-m", "main", "trunk")
    sh(origin, "symbolic-ref", "HEAD", "refs/heads/trunk")

    result = described_class.new(git: git).call([commit], path: mine, stamp: stamp)
    expect(result.merged).to eq([])
    expect(result.problem).to include("git remote set-head origin --auto")

    sh(mine, "fetch", "-q", "origin")
    sh(mine, "remote", "set-head", "origin", "--auto")
    expect(described_class.new(git: git).call([commit], path: mine, stamp: stamp)).to have_attributes(merged: [commit], problem: nil)
  end

  it "does not raise for a directory that is no repository" do
    plain = File.join(root, "plain")
    Dir.mkdir(plain)
    result = described_class.new(git: git).call(["c" * 40], path: plain, stamp: stamp)
    expect(result.merged).to eq([])
  end

  it "does not raise for a path that is gone" do
    result = described_class.new(git: git).call(["c" * 40], path: File.join(root, "gone"), stamp: stamp)
    expect(result.merged).to eq([])
  end
end
