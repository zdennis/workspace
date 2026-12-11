require "spec_helper"

RSpec.describe Workspace::WorkflowRejection do
  let(:store) { RecordingRunStore.new }
  let(:change) { RecordingRunChange.new(store.runs) }
  let(:dispatch) { RecordingDispatch.new(appends: true) }
  let(:log_tail) { RecordingLogTail.new }

  subject(:rejection) { described_class.new(change: change, progress: RecordingProgress.new(dispatch: dispatch), log_tail: log_tail) }

  def run_hash(review: {"from" => %w[skeptic builder], "need" => 2, "must" => ["skeptic"], "context" => "continue"})
    {"id" => "wr_1", "workspace" => "app", "worktree" => "/work", "artifacts_dir" => "/work/.workflow/wr_1", "state" => "running", "current" => "design",
     "pending_context" => ["from before"], "reason" => nil, "loops" => {},
     "definition" => {"id" => "flow", "steps" => [{"id" => "design", "produces" => [], "review" => review}]},
     "steps" => {"design" => {"state" => "failed", "review_rounds" => 2, "attempts" => [{"n" => 1}, {"n" => 2, "outcome" => "failed"}]}}}
  end

  let(:reviews) do
    [{"reviewer" => "skeptic", "verdict" => "reject", "counted" => true, "path" => "reviews/design.2.r2/skeptic.md"},
      {"reviewer" => "builder", "verdict" => "approve", "counted" => false, "path" => "reviews/design.2.r2/builder.md"}]
  end

  describe "#retry_for" do
    it "names the round and each verdict in one line, then each counted reviewer's write-up, with the review's context, reading an older run's reject row as comment" do
      again = rejection.retry_for(run_hash, attempt: 2, round: 2, decided: {"need" => 2, "must" => ["skeptic"]}, reviews: reviews, max_rounds: 6)

      expect(again).to eq("step" => "design", "attempt" => 2, "round" => 2, "context" => "continue",
        "text" => "Review round 2 of 6 rejected the design step: need 2 of 2 with skeptic; got skeptic comment, builder no counted verdict. " \
                  "Address every reviewer's blocking concern and say how; what a reviewer lists under \"Not blocking\" is optional.\n\nthe write-up at /work/.workflow/wr_1/reviews/design.2.r2/skeptic.md")
      expect(log_tail.calls).to eq([[:writeup, "/work/.workflow/wr_1/reviews/design.2.r2/skeptic.md"]])
    end

    it "posts the findings the row carries instead of the write-up, and no block for a reviewer whose findings were all dropped" do
      rows = [{"reviewer" => "skeptic", "verdict" => "comment", "counted" => true, "path" => "reviews/design.2.r2/skeptic.md",
               "findings" => ["- Ask: fix the off-by-one", "- Suggestion: rename the flag\n  to match the step"]},
        {"reviewer" => "builder", "verdict" => "approve", "counted" => true, "path" => "reviews/design.2.r2/builder.md", "findings" => []}]

      again = rejection.retry_for(run_hash, attempt: 2, round: 2, decided: {"need" => 2, "must" => ["skeptic"]}, reviews: rows, max_rounds: 6)

      expect(again["text"]).to start_with("Review round 2 of 6 rejected the design step: need 2 of 2 with skeptic; got skeptic comment, builder approve.")
      expect(again["text"]).to include("Reviewer skeptic blocked the round (verdict: comment). The findings the gate kept from its write-up follow.",
        "- Ask: fix the off-by-one", "- Suggestion: rename the flag", "  to match the step", "Full write-up: /work/.workflow/wr_1/reviews/design.2.r2/skeptic.md")
      expect(again["text"].scan("builder").size).to eq(1)
      expect(log_tail.calls).to be_empty
    end

    it "names the round's summary, which collects the Not blocking findings, when it was written" do
      decided = {"need" => 2, "must" => ["skeptic"], "summary" => "/work/.workflow/wr_1/reviews/design.2.r2/summary.md"}
      again = rejection.retry_for(run_hash, attempt: 2, round: 2, decided: decided, reviews: reviews, max_rounds: 6)

      expect(again["text"]).to include("what a reviewer lists under \"Not blocking\" is optional, and the round's summary " \
        "/work/.workflow/wr_1/reviews/design.2.r2/summary.md collects it.\n\n")
    end

    it "falls back to the review's need and must when the tally counted none, and writes nothing" do
      before = run_hash

      again = rejection.retry_for(before, attempt: 2, round: 2, decided: {}, reviews: [], max_rounds: 6)

      expect(again["text"]).to start_with("Review round 2 of 6 rejected the design step: need 2 of 2 with skeptic; got skeptic no counted verdict, builder no counted verdict.")
      expect(before).to eq(run_hash)
      expect(change.events).to be_empty
    end
  end

  describe "#start" do
    it "adds the text to the pending context, writes review_retry and dispatches the step retry_of the rejected attempt" do
      given = run_hash
      again = {"step" => "design", "attempt" => 2, "round" => 2, "context" => "continue", "text" => "the verdicts"}
      context = Workspace::WorkflowRunChange::Context.new("engine", "test")

      run = rejection.start(given, again, rounds: {"rounds" => 2, "max_rounds" => 6}, ctx: context)

      expect(run).to be_a(Workspace::WorkflowRun)
      expect(given).to eq(run_hash)
      expect(run.pending_context).to eq(["from before", "the verdicts"])
      expect(dispatch.calls).to eq([[:dispatch, "wr_1", {cause: "review_rejected", context: "continue", budgeted: true, retry_of: {"text" => "the verdicts", "attempt" => 2}}]])
      expect(change.events).to eq([["wr_1", "review_retry", {"step" => "design", "attempt" => 2, "round" => 2, "rounds" => 2, "max_rounds" => 6}]])
      expect(context.delivery).to eq("step" => "design")
    end
  end
end
