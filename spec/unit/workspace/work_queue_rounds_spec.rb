# frozen_string_literal: true

require "tmpdir"

RSpec.describe Workspace::WorkQueueRounds do
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "work-queue.json") }
  let(:history) { Workspace::WorkQueueHistory.new(path: File.join(dir, "history.jsonl")) }
  let(:store) { Workspace::WorkQueueStore.new(path: path, history: history) }
  let(:commit) { "a" * 40 }
  let(:asked) { [] }
  let(:found) { Workspace::WorkQueueMergedCheck::Result.new([commit], nil) }
  let(:check) do
    lambda do |commits, path:, stamp:|
      asked << [commits, path, stamp]
      found
    end
  end
  let(:rounds) { described_class.new(check: check) }

  after { FileUtils.remove_entry(dir) }

  def add(**options)
    store.add(kind: "workflow", spec: {"workflow" => "rpiv"}, **options)[1]["id"]
  end

  # An item whose need succeeded with +commit+ and must be on the default branch.
  def add_undecided
    needed = add
    store.transaction { |queue| queue.finish(needed, outcome: "succeeded", commit: commit) }
    add(needs: [{"item" => needed, "until" => "merged"}])
  end

  def picks(rounds = self.rounds)
    picks = []
    rounds.call(store, path: "/repo") { |queue, round| picks << [round.first?, round.pick(queue, queue.items), round] }
    picks
  end

  it "takes one round and gives the block's result when nothing has to be looked for" do
    id = add
    result = rounds.call(store, path: "/repo") { |queue, round| round.pick(queue, queue.items).item["id"] }
    expect(result).to eq(id)
    expect(asked).to be_empty
  end

  it "takes one round when the block picks nothing" do
    add_undecided
    expect(rounds.call(store, path: "/repo") { :refused }).to eq(:refused)
    expect(asked).to be_empty
  end

  it "looks for the commits between two rounds, with the stamp beside the queue file, and stamps the proven need" do
    id = add_undecided
    first, last = picks
    expect(first[0]).to be(true)
    expect(first[1].to_h).to include(item: nil, waiting: nil, commits: [commit])
    expect(asked).to eq([[[commit], "/repo", "#{path}.fetched"]])
    expect(last[0]).to be(false)
    expect(last[1].item["id"]).to eq(id)
    expect(store.find(id)["needs"].first["met_at"]).to be_a(String)
  end

  it "says the check's problem on the item that waits, and writes nothing for a need it has not proven" do
    id = add_undecided
    unproven = ->(_commits, **) { Workspace::WorkQueueMergedCheck::Result.new([], "no network") }
    before = store.snapshot["revision"]
    _, pick, round = picks(described_class.new(check: unproven)).last
    expect(pick.waiting["id"]).to eq(id)
    expect(round.waiting_fields(pick)).to eq("reason" => "need_waiting", "blocked_by" => pick.verdict.blockers, "problem" => "no network")
    expect(store.snapshot["revision"]).to eq(before)
  end

  it "says so when there is no check" do
    add_undecided
    _, pick, round = picks(described_class.new(check: nil)).last
    expect(round.waiting_fields(pick)["problem"]).to include("can't look")
  end
end
