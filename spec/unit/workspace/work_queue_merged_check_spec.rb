# frozen_string_literal: true

require "tmpdir"

RSpec.describe Workspace::WorkQueueMergedCheck do
  let(:dir) { Dir.mktmpdir }
  let(:stamp) { File.join(dir, "fetch-stamp") }
  let(:now) { Time.at(1_800_000_000) }
  let(:clock) { -> { now } }
  let(:sha) { "a" * 40 }
  let(:other) { "b" * 40 }
  let(:on_base) { {"base" => "origin/main", "merged" => true} }
  let(:off_base) { {"base" => "origin/main", "merged" => false} }

  after { FileUtils.remove_entry(dir) }

  def check(git) = described_class.new(git: git, clock: clock)

  it "gives nothing for no commits and touches no git" do
    git = FakeGit.new
    expect(check(git).call([], path: dir, stamp: stamp)).to eq(described_class::Result.new([], nil))
    expect(git.calls).to be_empty
  end

  it "does not fetch when every commit is found locally" do
    git = FakeGit.new(commit_vs_base: {sha => on_base}, remote_url: "git@h:o/r.git")
    result = check(git).call([sha], path: dir, stamp: stamp)
    expect(result.merged).to eq([sha])
    expect(git.calls.map(&:first)).not_to include(:fetch)
    expect(File.exist?(stamp)).to be(false)
  end

  it "fetches the default branch once, then asks again" do
    answers = [off_base, on_base]
    git = FakeGit.new(commit_vs_base: ->(_, _) { answers.shift || on_base }, remote_url: "u")
    result = check(git).call([sha], path: dir, stamp: stamp)
    expect(result).to eq(described_class::Result.new([sha], nil))
    expect(git.calls).to include([:fetch, dir, "+refs/heads/main:refs/remotes/origin/main"])
    expect(File.exist?(stamp)).to be(true)
  end

  it "fetches everything when the default branch is unknown" do
    git = FakeGit.new(commit_vs_base: {sha => {"base" => nil, "merged" => false}}, remote_url: "u")
    check(git).call([sha], path: dir, stamp: stamp)
    expect(git.calls).to include([:fetch, dir])
  end

  it "fetches at most once in the interval" do
    git = FakeGit.new(commit_vs_base: {sha => off_base}, remote_url: "u")
    first = check(git)
    first.call([sha], path: dir, stamp: stamp)
    first.call([sha], path: dir, stamp: stamp)
    expect(git.calls.count { |c| c.first == :fetch }).to eq(1)
  end

  it "fetches again once the interval has passed" do
    git = FakeGit.new(commit_vs_base: {sha => off_base}, remote_url: "u")
    check(git).call([sha], path: dir, stamp: stamp)
    later = now + 31
    described_class.new(git: git, clock: -> { later }).call([sha], path: dir, stamp: stamp)
    expect(git.calls.count { |c| c.first == :fetch }).to eq(2)
  end

  it "fetches when the stamp is dated in the future" do
    File.write(stamp, "")
    File.utime(now + 86_400, now + 86_400, stamp)
    git = FakeGit.new(commit_vs_base: {sha => off_base}, remote_url: "u")
    check(git).call([sha], path: dir, stamp: stamp)
    expect(git.calls.count { |c| c.first == :fetch }).to eq(1)
  end

  it "does not fetch without an origin" do
    git = FakeGit.new(commit_vs_base: {sha => {"base" => "main", "merged" => nil}}, remote_url: nil)
    expect(check(git).call([sha], path: dir, stamp: stamp)).to eq(described_class::Result.new([], nil))
    expect(git.calls.map(&:first)).not_to include(:fetch)
  end

  it "reports a failed fetch and keeps what was found locally" do
    git = FakeGit.new(commit_vs_base: {sha => on_base, other => off_base}, remote_url: "u", fetch: [false, "fatal: unable\nmore"])
    result = check(git).call([sha, other], path: dir, stamp: stamp)
    expect(result.merged).to eq([sha])
    expect(result.problem).to eq("Could not fetch from origin: fatal: unable")
  end

  it "reports a fetch that timed out instead of raising" do
    git = FakeGit.new(commit_vs_base: {sha => off_base}, remote_url: "u", fetch: ->(*) { raise Workspace::Error, "git fetch timed out" })
    result = check(git).call([sha], path: dir, stamp: stamp)
    expect(result.merged).to eq([])
    expect(result.problem).to include("timed out")
  end

  it "reports an unwritable stamp and does not fetch" do
    git = FakeGit.new(commit_vs_base: {sha => off_base}, remote_url: "u")
    File.write(File.join(dir, "blocker"), "")
    result = check(git).call([sha], path: dir, stamp: File.join(dir, "blocker", "stamp"))
    expect(result.problem).to start_with("Could not write the fetch stamp")
    expect(git.calls.map(&:first)).not_to include(:fetch)
  end

  it "does not raise for a path that is gone" do
    git = FakeGit.new
    result = check(git).call([sha], path: File.join(dir, "gone"), stamp: stamp)
    expect(result.merged).to eq([])
    expect(result.problem).to include("not there")
  end

  it "counts a commit as not merged when git raises" do
    git = FakeGit.new(commit_vs_base: ->(*) { raise Workspace::Error, "boom" }, remote_url: nil)
    expect(check(git).call([sha], path: dir, stamp: stamp).merged).to eq([])
  end
end
