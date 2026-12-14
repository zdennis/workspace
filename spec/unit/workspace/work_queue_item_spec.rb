require "spec_helper"

RSpec.describe Workspace::WorkQueueItem do
  describe ".summary" do
    it "joins a workflow item's workflow, ref and prompt on one line" do
      item = {"kind" => "workflow", "spec" => {"workflow" => "rpiv", "ref" => "PROJ-1", "prompt" => "a\nb"}}
      expect(described_class.summary(item)).to eq("rpiv PROJ-1 a b")
    end

    it "joins a go item's argument, text and workflow" do
      item = {"kind" => "go", "spec" => {"argument" => "PROJ-2", "workflow" => "bugfix"}}
      expect(described_class.summary(item)).to eq("PROJ-2 bugfix")
    end
  end

  describe ".text?" do
    it "is true for a go item with text, or whose argument is a sentence, and false for one word" do
      expect(described_class.text?("spec" => {"argument" => "Fix the login page"})).to be(true)
      expect(described_class.text?("spec" => {"argument" => "login", "text" => true})).to be(true)
      expect(described_class.text?("spec" => {"argument" => "PROJ-1"})).to be(false)
    end
  end

  describe ".edited" do
    let(:workflow_item) { {"id" => "ab", "kind" => "workflow", "on_fail" => "stop", "spec" => {"workflow" => "rpiv", "inputs" => {"a" => "1"}}} }

    it "sets a workflow item's prompt, merges inputs by key and takes the new on_fail, leaving the item alone" do
      spec, on_fail = described_class.edited(workflow_item, prompt: "p", inputs: {"a" => "2", "b" => "3"}, on_fail: "continue")
      expect(spec).to eq("workflow" => "rpiv", "prompt" => "p", "inputs" => {"a" => "2", "b" => "3"})
      expect(on_fail).to eq("continue")
      expect(workflow_item["spec"]).to eq("workflow" => "rpiv", "inputs" => {"a" => "1"})
    end

    it "keeps on_fail and the spec when nothing is given" do
      expect(described_class.edited(workflow_item)).to eq([workflow_item["spec"], "stop"])
    end

    it "sets a go sentence's argument, with or without --text" do
      plain = {"id" => "g", "kind" => "go", "on_fail" => "stop", "spec" => {"argument" => "Fix the login page"}}
      expect(described_class.edited(plain, prompt: "Fix the signup page").first).to eq("argument" => "Fix the signup page")
      with_text = {"id" => "g", "kind" => "go", "on_fail" => "stop", "spec" => {"argument" => "Fix the login page", "text" => true}}
      expect(described_class.edited(with_text, prompt: "Fix the signup page").first).to eq("argument" => "Fix the signup page", "text" => true)
    end

    it "refuses a single-word go argument with reason ref" do
      item = {"id" => "g", "kind" => "go", "spec" => {"argument" => "PROJ-1"}}
      expect { described_class.edited(item, prompt: "Some other text") }.to raise_error(Workspace::Error) { |e| expect([e.code, e.details[:reason]]).to eq(["item_not_editable", "ref"]) }
    end

    it "refuses a new one-word or empty text for a go sentence, with or without --text, as a usage error" do
      item = {"id" => "g", "kind" => "go", "spec" => {"argument" => "Fix the login page"}}
      with_text = item.merge("spec" => item["spec"].merge("text" => true))
      [item, with_text].product(["login", ""]).each do |each, prompt|
        expect { described_class.edited(each, prompt: prompt) }.to raise_error(Workspace::UsageError, /must be a sentence/)
      end
    end

    it "refuses the prompt of a go item that has a checkout, but takes its inputs and on_fail" do
      item = {"id" => "g", "kind" => "go", "on_fail" => "stop", "checkout" => {"path" => "/x"}, "spec" => {"argument" => "Fix the login page"}}
      expect { described_class.edited(item, prompt: "Another sentence here") }.to raise_error(Workspace::Error) { |e| expect(e.details[:reason]).to eq("checkout") }
      expect(described_class.edited(item, inputs: {"a" => "1"}, on_fail: "continue")).to eq([{"argument" => "Fix the login page", "inputs" => {"a" => "1"}}, "continue"])
    end

    it "takes the prompt of a workflow item that has a checkout" do
      item = workflow_item.merge("checkout" => {"path" => "/x"})
      expect(described_class.edited(item, prompt: "p").first).to include("prompt" => "p")
    end
  end

  describe ".item_actions" do
    def argv(item) = described_class.item_actions(item, ["--name", "alpha"]).map { |each| [each["action"], *each["args"]] }

    it "offers rm and then hold for a queued item" do
      expect(argv("id" => "ab", "state" => "queued")).to eq([["work-queue rm", "ab", "--name", "alpha"], ["work-queue hold", "ab", "--name", "alpha"]])
    end

    it "offers release and then rm for a queued item on hold" do
      item = {"id" => "ab", "state" => "queued", "on_hold" => {"at" => "2026-12-14T00:00:00Z"}}
      expect(argv(item)).to eq([["work-queue release", "ab", "--name", "alpha"], ["work-queue rm", "ab", "--name", "alpha"]])
    end

    it "offers approve, skip and cancel for a held item at a gate" do
      item = {"id" => "ab", "state" => "held", "reason" => "gate", "result" => {"run_id" => "wr_1"}}
      expect(argv(item).map(&:first)).to eq(["workflow approve", "work-queue skip", "work-queue cancel"])
    end

    it "names the step to approve only when a gate's detail has one" do
      item = {"id" => "ab", "state" => "held", "reason" => "gate", "result" => {"run_id" => "wr_1"}}
      expect(argv(item).first).to eq(["workflow approve", "wr_1"])
      expect(argv(item.merge("detail" => {"step" => "lint"})).first).to eq(["workflow approve", "wr_1", "--step", "lint"])
    end

    it "offers the run's status for any other hold, whatever its detail" do
      item = {"id" => "ab", "state" => "held", "reason" => "stalled", "detail" => {"step" => "lint"}, "result" => {"run_id" => "wr_1"}}
      expect(argv(item).first).to eq(["workflow status", "wr_1"])
    end
  end
  it "offers work-queue resume only once nothing is in the way of a failed run" do
    offers = lambda do |reason, problem|
      item = {"id" => "ab", "state" => "held", "reason" => reason, "detail" => {"problem" => problem}, "result" => {"run_id" => "wr_1"}}
      described_class.item_actions(item, ["--name", "alpha"]).map { |each| [each["action"], *each["args"]] }
    end

    expect(offers.call("failed_work_on_branch", "cleared").first).to eq(["work-queue resume", "--name", "alpha"])
    expect(offers.call("failed_work_on_branch", "cleared").map(&:first)).to eq(["work-queue resume", "workflow status", "work-queue skip", "work-queue cancel"])
    expect(offers.call("failed_work_on_branch", "dirty").map(&:first)).not_to include("work-queue resume")
    expect(offers.call("stalled", "cleared").map(&:first)).not_to include("work-queue resume")
  end

  describe ".detail_text" do
    it "is nil for an item with no detail, an unknown reason or a detail it does not read" do
      expect(described_class.detail_text({"reason" => "gate"})).to be_nil
      expect(described_class.detail_text({"reason" => "budget_spent", "detail" => {"step" => "a"}})).to be_nil
      expect(described_class.detail_text({"reason" => "gate", "detail" => {}})).to be_nil
      expect(described_class.detail_text({"reason" => "failed_work_on_branch", "detail" => {"problem" => "other"}})).to be_nil
    end

    it "shows three commits and counts the rest, then the changed paths with their total" do
      commits = (1..5).map { |n| {"sha" => "c#{n}", "subject" => "s#{n}"} }
      detail = {"problem" => "commits", "commits" => commits, "paths" => %w[a b], "paths_total" => 7}
      text = described_class.detail_text({"reason" => "failed_work_on_branch", "detail" => detail})
      expect(text).to eq("5 commits since the run began: c1 s1; c2 s2; c3 s3 and 2 more. Changed paths: a, b and 5 more.")
    end

    it "reads the run id of a stored item for a gate's approve command" do
      item = {"reason" => "gate", "detail" => {"step" => "b"}, "result" => {"run_id" => "wr_1"}}
      expect(described_class.detail_text(item)).to eq("Step b waits at its gate; approve it with `workspace workflow approve wr_1 --step b`.")
    end
  end
  describe ".detail_text with a thin or odd detail" do
    def text(problem, **detail) = described_class.detail_text({"reason" => "failed_work_on_branch", "detail" => {"problem" => problem}.merge(detail)})

    it "says one commit in the singular, with an 8 character sha" do
      expect(text("commits", "commits" => [{"sha" => "0123456789abcdef", "subject" => "Fix"}])).to eq("1 commit since the run began: 01234567 Fix.")
    end

    it "says at least the limit when the list is full" do
      commits = (1..Workspace::WorkQueueBranchCheck::LIMIT).map { |n| {"sha" => "c#{n}", "subject" => "s#{n}"} }
      expect(text("commits", "commits" => commits)).to start_with("At least 20 commits since the run began: c1 s1; c2 s2; c3 s3 and 17 more.")
    end

    it "gives plain sentences when fields are missing or empty" do
      expect(text("commits", "commits" => [])).to eq("Commits were made since the run began.")
      expect(text("commits", "commits" => [{"sha" => "", "subject" => ""}])).to eq("1 commit since the run began.")
      expect(text("switched", "branch" => "", "start_branch" => "")).to eq("Another branch is checked out.")
      expect(text("switched", "branch" => "x")).to eq("Branch x is checked out, not the one the item started on.")
      expect(text("switched", "start_branch" => "y")).to eq("Another branch is checked out; the item started on y.")
      expect(text("moved", "start" => "", "head" => nil)).to eq("HEAD moved since the run began.")
    end

    it "names an unfinished operation in words, with the paths it left" do
      expect(text("operation", "operation" => "cherry_pick")).to eq("A cherry-pick is unfinished in the checkout.")
      expect(text("operation", "paths" => ["a.rb"], "paths_total" => 1)).to eq("A git operation is unfinished in the checkout. Changed paths: a.rb.")
    end

    it "cuts shas in the moved sentence to 8 characters" do
      expect(text("moved", "start" => "0123456789ab", "head" => "fedcba9876543210")).to eq("HEAD moved from 01234567 to fedcba98.")
    end

    it "puts the queue's flags in the cleared command" do
      item = {"reason" => "failed_work_on_branch", "detail" => {"problem" => "cleared"}}
      expect(described_class.detail_text(item, flags: ["--project", "api"])).to eq("The checkout is clear; `workspace work-queue resume --project api` goes on.")
      expect(described_class.detail_text(item)).to eq("The checkout is clear; `workspace work-queue resume` goes on.")
    end

    it "names a gate's step without an approve command when there is no run id, and ignores an empty step" do
      expect(described_class.detail_text({"reason" => "gate", "detail" => {"step" => "b"}})).to eq("Step b waits at its gate.")
      expect(described_class.detail_text({"reason" => "gate", "detail" => {"step" => ""}})).to be_nil
    end

    it "escapes control characters in a step and a path" do
      expect(described_class.detail_text({"reason" => "gate", "detail" => {"step" => "b\e"}})).not_to include("\e")
      expect(text("dirty")).to eq("The checkout has uncommitted changes.")
      expect(text("switched", "branch" => "x", "start_branch" => "y", "paths" => ["a\e.rb"], "paths_total" => 1)).not_to include("\e")
    end
  end

  describe ".startable?" do
    it "is true for a queued item and false for one on hold or in another state" do
      expect(described_class.startable?({"state" => "queued"})).to be(true)
      expect(described_class.startable?({"state" => "queued", "on_hold" => {"at" => "2026-12-14T00:00:00Z"}})).to be(false)
      %w[starting active held].each { |state| expect(described_class.startable?({"state" => state})).to be(false) }
    end
  end
end
