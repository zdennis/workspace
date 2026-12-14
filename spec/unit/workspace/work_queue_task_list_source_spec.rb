# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "digest"

RSpec.describe Workspace::WorkQueueTaskListSource do
  around do |example|
    Dir.mktmpdir("wq-list-source") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  let(:definition) { Workspace::WorkflowDefinition.parse("inputs:\n  task: {required: true}\nsteps:\n  build:\n    prompt: B\n", id: "rpiv", source: "global", path: nil) }
  let(:catalog) { instance_double(Workspace::WorkflowCatalog) }
  let(:workflow_project) { instance_double(Workspace::WorkflowProject, for_directory: Workspace::WorkflowProject::Resolved.new(project: "app", registered: true)) }
  let(:run_store) { instance_double(Workspace::WorkflowRunStore) }
  let(:evidence_dir) { File.join(@dir, "evidence") }
  let(:artifacts_dir) { File.join(@dir, "checkout", ".workflow", "wr_1") }
  let(:checkout) { "/work/app" }
  let(:text) { JSON.generate("schema_version" => 1, "id" => "export-csv", "workflow" => "rpiv", "tasks" => [{"id" => "T1", "text" => "Add it"}]) }
  let(:copy) { File.join(evidence_dir, "wr_1", "split.1.out.0.tasks.json") }
  let(:listed) { File.join(artifacts_dir, "tasks.json") }

  subject(:source) do
    described_class.new(catalog: catalog, workflow_project: workflow_project, run_store: run_store, evidence: Workspace::WorkflowEvidence.new(dir: evidence_dir))
  end

  before do
    allow(catalog).to receive(:find).with("rpiv", project: "app").and_return(definition)
    allow(run_store).to receive(:evidence_pruned_at).and_return(nil)
  end

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  def attempt(minute, outcome = "passed", **rest)
    {"n" => 1, "started_at" => format("2026-11-20T12:%02d:00.000Z", minute), "outcome" => outcome}.merge(rest.transform_keys(&:to_s))
  end

  def entry(**rest)
    {"name" => "split.1.out.0.tasks.json", "kind" => "output", "source" => listed, "sha256" => Digest::SHA256.hexdigest(text), "bytes" => text.bytesize}.merge(rest.transform_keys(&:to_s))
  end

  # research, split (writes the list), judge, ship; completed unless the block changes it.
  def stored
    write(copy, text)
    run = {
      "id" => "wr_1", "state" => "completed", "current" => "ship", "artifacts_dir" => artifacts_dir,
      "definition" => {"steps" => [{"id" => "research", "produces" => ["research.md"]}, {"id" => "split", "produces" => ["split.md", "tasks.json"]}, {"id" => "judge"}, {"id" => "ship"}]},
      "steps" => {
        "research" => {"state" => "passed", "attempts" => [attempt(1)]},
        "split" => {"state" => "passed", "attempts" => [attempt(2, evidence: [entry])]},
        "judge" => {"state" => "passed", "attempts" => [attempt(3)]},
        "ship" => {"state" => "passed", "attempts" => [attempt(4)]}
      }
    }
    yield run if block_given?
    allow(run_store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h(run))
  end

  # Puts the steps named in one fan_out group.
  def group(run, *ids)
    run["definition"]["steps"].each { |step| step["group"] = "both" if ids.include?(step["id"]) }
  end

  def at(run, state, current)
    run["state"] = state
    run["current"] = current
  end

  # A step that reads failed, as the engine stores it.
  def fail_step(run, id)
    run["steps"][id]["state"] = "failed"
    run["steps"][id]["attempts"].last["outcome"] = "failed"
  end

  def take = source.from_run("wr_1", checkout: checkout)

  def warnings = take.last

  def refusal
    take
    raise "the list was not refused"
  rescue Workspace::Error => e
    expect(e.code).to eq("task_list_unavailable")
    e
  end

  def refused_as(reason, **details)
    error = refusal
    expect(error.details).to eq({"run_id" => "wr_1", "step" => "split", "reason" => reason, "copy" => copy}.merge(details.transform_keys(&:to_s)).compact)
    error
  end

  describe "#from_file" do
    let(:path) { File.join(@dir, "tasks.json") }

    it "gives the list with the file as its origin and no warnings" do
      write(path, text)
      list, warnings = source.from_file(path, checkout: checkout)

      expect(list.tasks.map(&:source)).to eq([{"type" => "file", "path" => path, "list" => "export-csv", "task" => "T1"}])
      expect(warnings).to eq([])
      expect(workflow_project).to have_received(:for_directory).with(checkout).once
    end

    it "follows a link a person named" do
      write(File.join(@dir, "real.json"), text)
      File.symlink(File.join(@dir, "real.json"), path)
      expect(source.from_file(path, checkout: checkout).first.id).to eq("export-csv")
    end

    it "looks workflows up with no project when the checkout is in none" do
      allow(workflow_project).to receive(:for_directory).and_return(nil)
      allow(catalog).to receive(:find).with("rpiv", project: nil).and_return(definition)
      write(path, text)
      expect(source.from_file(path, checkout: checkout).first.id).to eq("export-csv")
    end

    it "names the file when the list has problems" do
      write(path, "{")
      expect { source.from_file(path, checkout: checkout) }.to raise_error(Workspace::Error, /#{Regexp.escape(path)}/) { |e| expect(e.code).to eq("invalid_task_list") }
    end

    it "refuses an empty file as a bad list" do
      write(path, "")
      expect { source.from_file(path, checkout: checkout) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_task_list") }
    end

    it "refuses a file over the limit" do
      write(path, " " * (Workspace::WorkQueueTaskList::MAX_BYTES + 10))
      expect { source.from_file(path, checkout: checkout) }.to raise_error(Workspace::Error, /over the limit of/) { |e| expect(e.code).to eq("invalid_task_list") }
    end

    it "refuses a missing file, a directory and a named pipe, and does not wait on the pipe" do
      expect { source.from_file(path, checkout: checkout) }.to raise_error(Workspace::UsageError, /no such file/)
      expect { source.from_file(@dir, checkout: checkout) }.to raise_error(Workspace::UsageError, /not a regular file/)
      File.mkfifo(path)
      expect { source.from_file(path, checkout: checkout) }.to raise_error(Workspace::UsageError, /not a regular file/)
    end

    it "refuses a file it may not read" do
      write(path, text)
      allow(File).to receive(:open).with(path, anything).and_raise(Errno::EACCES, "rb_sysopen")
      expect { source.from_file(path, checkout: checkout) }.to raise_error(Workspace::UsageError, /Permission denied/)
    end
  end

  describe "#from_run" do
    it "takes the list of a completed run from the copy, with no checkout left and no warning" do
      stored
      list, warnings = take

      expect(File.exist?(artifacts_dir)).to be(false)
      expect(list.tasks.map(&:source)).to eq([{"type" => "run", "run_id" => "wr_1", "step" => "split", "attempt" => 1, "list" => "export-csv", "task" => "T1"}])
      expect(warnings).to eq([])
    end

    it "takes the list of a completed run's last step" do
      stored do |run|
        run["definition"]["steps"].pop(2)
        run["current"] = "split"
      end
      expect(warnings).to eq([])
    end

    it "lets an unknown run's error through" do
      allow(run_store).to receive(:run).and_raise(Workspace::Error.new("No run.", code: "unknown_run"))
      expect { take }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }
    end

    it "names the run and step when the list has problems" do
      stored { |run| run["steps"]["split"]["attempts"][0]["evidence"] = [entry(sha256: Digest::SHA256.hexdigest("{"))] }
      File.write(copy, "{")
      expect { take }.to raise_error(Workspace::Error, /of run wr_1 \(step split\)/) { |e| expect(e.code).to eq("invalid_task_list") }
    end

    describe "which step's list" do
      it "refuses a run none of whose steps that ran has one" do
        stored { |run| run["steps"]["split"] = {"state" => "pending", "attempts" => []} }
        expect(refusal.details).to eq("run_id" => "wr_1", "reason" => "none")
      end

      it "refuses two steps with one, and names them" do
        stored { |run| run["definition"]["steps"][2]["produces"] = ["out/tasks.json"] }
        error = refusal
        expect(error.details).to eq("run_id" => "wr_1", "reason" => "ambiguous", "steps" => %w[split judge])
        expect(error.message).to include("split (tasks.json), judge (out/tasks.json)")
      end

      it "refuses one step with two" do
        stored { |run| run["definition"]["steps"][1]["produces"] << "old/tasks.json" }
        expect(refusal.details).to include("reason" => "ambiguous", "steps" => ["split"])
      end

      it "leaves out a step that never ran" do
        stored do |run|
          run["definition"]["steps"][2]["produces"] = ["tasks.json"]
          run["steps"]["judge"] = {"state" => "skipped", "attempts" => []}
        end
        expect(warnings).to eq([])
      end
    end

    describe "the list's own step" do
      it "refuses one that runs again, though an earlier attempt passed" do
        stored do |run|
          at(run, "running", "split")
          run["steps"]["split"]["state"] = "running"
          run["steps"]["split"]["attempts"] << attempt(5, nil)
        end
        refused_as("step_not_passed", copy: nil)
      end

      it "refuses a last attempt that did not pass, and names its copy" do
        stored { |run| run["steps"]["split"]["attempts"][0]["outcome"] = "cancelled" }
        error = refused_as("step_not_passed")
        expect(error.message).to include("workspace work-queue add --from #{copy}")
      end

      it "refuses an overridden attempt" do
        stored { |run| run["steps"]["split"]["attempts"][0]["outcome"] = "overridden" }
        refused_as("attempt_overridden")
      end

      it "says how to approve a gate the run waits at" do
        stored do |run|
          at(run, "waiting", "split")
          run["steps"]["split"]["gate"] = {"state" => "waiting"}
        end
        expect(refused_as("gate_waiting", copy: nil).message).to include("`workspace workflow approve wr_1 --step split`")
      end

      it "says the same when the run is at a sibling of the gated step" do
        stored do |run|
          group(run, "split", "judge")
          at(run, "running", "judge")
          run["steps"]["split"]["gate"] = {"state" => "waiting"}
        end
        expect(refused_as("gate_waiting", copy: nil).message).to include("workflow approve")
      end

      it "names the copy for a waiting gate the run left behind, or that its end closed" do
        stored do |run|
          at(run, "running", "judge")
          run["steps"]["split"]["gate"] = {"state" => "waiting"}
        end
        expect(refused_as("gate_waiting").message).not_to include("workflow approve")

        stored do |run|
          at(run, "cancelled", "split")
          run["steps"]["split"]["gate"] = {"state" => "waiting"}
        end
        expect(refused_as("gate_waiting").message).not_to include("workflow approve")
      end

      it "refuses a step with a gate that has no answer on record" do
        stored { |run| run["definition"]["steps"][1]["gate"] = "approve" }
        refused_as("gate_waiting")
      end

      it "refuses a rejected gate and takes an approved one" do
        stored { |run| run["steps"]["split"]["gate"] = {"state" => "rejected"} }
        refused_as("gate_rejected")
        stored { |run| run["steps"]["split"]["gate"] = {"state" => "approved"} }
        expect(warnings).to eq([])
      end
    end

    describe "where the run is" do
      it "refuses a run before the list's step, on it, on a sibling of it, or on a step its definition lacks" do
        [["research", []], ["split", []], ["judge", %w[split judge]], ["gone", []], [nil, []]].each do |current, grouped|
          stored do |run|
            group(run, *grouped)
            at(run, "running", current)
          end
          refused_as("run_not_past_step")
        end
      end

      it "takes a run that is past the whole group" do
        stored do |run|
          group(run, "split", "judge")
          at(run, "running", "ship")
        end
        expect(warnings.map { |each| each["code"] }).to eq(["run_not_completed"])
      end

      it "refuses when an earlier step started again after the list's step" do
        stored { |run| run["steps"]["research"]["attempts"] << attempt(9) }
        expect(refused_as("earlier_step_ran_again").message).to include("step research ran again")
      end

      it "does not mind a sibling before it that started later" do
        stored do |run|
          group(run, "research", "split")
          run["steps"]["research"]["attempts"] << attempt(9)
        end
        expect(warnings).to eq([])
      end

      it "refuses while the step the run is at has failed, waiting or ended" do
        %w[waiting cancelled failed].each do |state|
          stored do |run|
            at(run, state, "judge")
            fail_step(run, "judge")
          end
          expect(refused_as("later_step_failed").message).to include("step judge")
        end
      end

      it "refuses while a sibling of the step the run is at has failed" do
        stored do |run|
          group(run, "judge", "ship")
          at(run, "running", "ship")
          fail_step(run, "judge")
        end
        expect(refused_as("later_step_failed").message).to include("step judge")
      end
    end

    describe "a step after the list that was tried again" do
      # The run stopped or ended at judge, whose attempts ended as given, the first at minute 3.
      def at_judge(state, *outcomes, judge: "waiting", gate: nil, from: 3)
        stored do |run|
          at(run, state, "judge")
          run["definition"]["steps"][2]["gate"] = "approve" if gate
          run["steps"]["judge"] = {"state" => judge, "attempts" => outcomes.each_with_index.map { |outcome, index| attempt(from + index, outcome) }}
          run["steps"]["judge"]["gate"] = gate if gate.is_a?(Hash)
        end
      end

      it "refuses when it failed and no later attempt decided anything" do
        [[], ["cancelled"], ["interrupted"], ["not_delivered"], ["checks_passed"], [nil], %w[interrupted cancelled]].each do |after|
          %w[waiting cancelled failed].each do |state|
            at_judge(state, "failed", *after)
            expect(refused_as("later_step_failed").message).to include("step judge, which comes after it, failed and has not passed since")
          end
        end
      end

      it "takes the list when a later attempt passed, or nothing was decided yet" do
        [%w[failed passed], %w[failed overridden cancelled], ["cancelled"], []].each do |outcomes|
          at_judge("waiting", *outcomes)
          expect(warnings.map { |each| each["code"] }).to eq(["run_not_completed"])
        end
      end

      it "takes the list while the run is running, so the step tried again can queue it" do
        at_judge("running", "failed", nil, judge: "running")
        expect(warnings.map { |each| each["code"] }).to eq(["run_not_completed"])
        at_judge("running", "passed", nil, judge: "running", gate: {"state" => "rejected", "at" => "2026-11-20T12:05:00Z"})
        expect(warnings.map { |each| each["code"] }).to eq(["run_not_completed"])
      end

      it "does not count a failure or a rejection from before the list was written" do
        at_judge("cancelled", "failed", from: 1)
        expect(warnings.map { |each| each["code"] }).to eq(["run_not_completed"])
        at_judge("cancelled", "passed", from: 1, gate: {"state" => "rejected", "at" => "2026-11-20T12:01:30Z"})
        expect(warnings.map { |each| each["code"] }).to eq(["run_not_completed"])
      end

      it "refuses for a step further on than the one the run was sent back to, unless it is running" do
        [->(run) { fail_step(run, "ship") }, ->(run) { run["steps"]["ship"]["gate"] = {"state" => "rejected", "at" => "2026-11-20T12:04:30Z"} }].each do |turn_down|
          %w[waiting cancelled failed].each do |state|
            stored do |run|
              at(run, state, "judge")
              turn_down.call(run)
            end
            expect(refused_as("later_step_failed").message).to include("step ship")
          end
          stored do |run|
            at(run, "running", "judge")
            turn_down.call(run)
          end
          expect(warnings).to match([include("code" => "run_not_completed", "turned_down_by" => ["ship"])])
        end
      end

      it "reads a rejection in the second the list's attempt began as one of an older list" do
        {"2026-11-20T12:02:00Z" => true, "2026-11-20T12:02:01Z" => false}.each do |time, older|
          at_judge("cancelled", "passed", from: 1, gate: {"state" => "rejected", "at" => time})
          older ? expect(warnings.map { |each| each["code"] }).to(eq(["run_not_completed"])) : refused_as("later_step_failed")
        end
      end

      it "refuses for a sibling of the step the run is at" do
        stored do |run|
          group(run, "judge", "ship")
          at(run, "cancelled", "ship")
          run["steps"]["judge"] = {"state" => "running", "attempts" => [attempt(3, "failed"), attempt(5, "cancelled")]}
        end
        expect(refused_as("later_step_failed").message).to include("step judge")
      end

      it "refuses when its gate was rejected, also after the new try was cancelled" do
        rejected = {"state" => "rejected", "at" => "2026-11-20T12:03:30Z"}
        at_judge("waiting", "passed", judge: "passed", gate: rejected)
        expect(refused_as("later_step_failed").message).to include("step judge, which comes after it, was rejected at its gate")
        at_judge("cancelled", "passed", "cancelled", judge: "running", gate: rejected)
        expect(refused_as("later_step_failed").message).to include("rejected at its gate")
        at_judge("cancelled", "passed", "cancelled", judge: "running", gate: {"state" => "rejected"})
        expect(refused_as("later_step_failed").message).to include("rejected at its gate")
      end

      it "refuses when a gated step was sent back after it passed and its gate's record is gone" do
        at_judge("cancelled", "passed", "not_delivered", "cancelled", judge: "running", gate: true)
        expect(refused_as("later_step_failed").message).to include("sent back after it passed")
      end

      it "takes the list while its gate waits" do
        at_judge("waiting", "passed", judge: "passed", gate: {"state" => "waiting"})
        expect(warnings.map { |each| each["code"] }).to eq(["run_not_completed"])
      end
    end

    describe "warnings" do
      it "names a later step the run went on past, whose resume hid that it failed" do
        stored { |run| run["steps"]["judge"] = {"state" => "running", "attempts" => [attempt(3, "failed"), attempt(4, "interrupted")]} }
        expect(warnings).to match([include("code" => "failed_step_passed_over", "failed_steps" => ["judge"])])
      end

      it "names a failed sibling of the list's own step" do
        stored do |run|
          group(run, "split", "judge")
          run["steps"]["judge"] = {"state" => "failed", "attempts" => [attempt(2, "failed")]}
        end
        expect(warnings).to match([include("code" => "failed_step_passed_over", "failed_steps" => ["judge"])])

        stored do |run|
          group(run, "research", "split")
          run["steps"]["research"] = {"state" => "failed", "attempts" => [attempt(1, "failed")]}
        end
        expect(warnings).to match([include("code" => "failed_step_passed_over", "failed_steps" => ["research"])])
      end

      it "names a gate nobody approved that the run went on past" do
        %w[waiting rejected].each do |state|
          stored { |run| run["steps"]["judge"]["gate"] = {"state" => state} }
          expect(warnings).to eq([{"code" => "gate_passed_over", "run_id" => "wr_1", "step" => "split", "gated_steps" => ["judge"],
                                   "message" => "Run wr_1 went on past the gate of judge, which was not approved."}])
        end
        stored { |run| run["steps"]["judge"]["gate"] = {"state" => "approved"} }
        expect(warnings).to eq([])
      end

      it "does not say the run went past a sibling of the step it is at" do
        stored do |run|
          group(run, "judge", "ship")
          at(run, "running", "ship")
          run["steps"]["judge"]["gate"] = {"state" => "waiting"}
        end
        expect(warnings.map { |each| each["code"] }).to eq(["run_not_completed"])
      end

      it "warns when the list was reviewed more than once and its file is gone" do
        twice = [{"round" => 1, "ended" => "stopped"}, {"round" => 2, "ended" => "approved"}]
        stored { |run| run["steps"]["split"]["attempts"][0]["rounds"] = twice }
        expect(warnings).to match([include("code" => "copy_not_compared", "run_id" => "wr_1", "step" => "split", "reviews" => 2, "message" => /more than one try/)])

        write(listed, text)
        expect(warnings).to eq([])

        FileUtils.rm_rf(artifacts_dir)
        stored { |run| run["steps"]["split"]["attempts"][0]["rounds"] = twice.last(1) }
        expect(warnings).to eq([])
      end

      it "warns for a run still going, or cancelled, past the list" do
        stored { |run| at(run, "running", "judge") }
        expect(warnings).to eq([{"code" => "run_not_completed", "run_id" => "wr_1", "step" => "split", "state" => "running",
                                 "message" => "Run wr_1 is not completed (running at step judge), and a later step could still turn its task list down."}])

        stored { |run| at(run, "cancelled", "judge") }
        expect(warnings).to match([include("code" => "run_not_completed", "state" => "cancelled", "message" => /not every step after split checked/)])
      end

      it "takes a list whose later step failed and looped back only as far as a step after it, and names that step" do
        stored do |run|
          at(run, "running", "judge")
          fail_step(run, "ship")
        end
        expect(warnings).to eq([{"code" => "run_not_completed", "run_id" => "wr_1", "step" => "split", "state" => "running", "turned_down_by" => ["ship"],
                                 "message" => "Run wr_1 is not completed (running at step judge), and a later step could still turn its task list down, as ship did and has not taken back."}])
      end

      it "names a later step the run went on past that never answered on this list" do
        [{"state" => "running", "attempts" => [attempt(3, "interrupted")]}, {"state" => "pending", "attempts" => []}, {"state" => "passed", "attempts" => [attempt(1)]},
          {"state" => "running", "attempts" => [attempt(3), attempt(4, "interrupted")]}].each do |judge|
          stored { |run| run["steps"]["judge"] = judge }
          expect(warnings).to eq([{"code" => "unanswered_step_passed_over", "run_id" => "wr_1", "step" => "split", "unanswered_steps" => ["judge"],
                                   "message" => "Run wr_1 went on past judge before it gave a final answer on the task list of step split."}])
        end
      end

      it "names the gate of a step sent back whose gate record is gone" do
        stored do |run|
          run["definition"]["steps"][2]["gate"] = "approve"
          run["steps"]["judge"] = {"state" => "running", "attempts" => [attempt(3), attempt(4, "cancelled"), attempt(5, "interrupted")]}
        end
        expect(warnings).to match([include("code" => "gate_passed_over", "gated_steps" => ["judge"])])
      end

      it "names a failed later step the run went on past" do
        stored { |run| fail_step(run, "judge") }
        expect(warnings).to eq([{"code" => "failed_step_passed_over", "run_id" => "wr_1", "step" => "split", "failed_steps" => ["judge"],
                                 "message" => "Run wr_1 went on past judge, which failed."}])

        stored do |run|
          at(run, "running", "ship")
          fail_step(run, "judge")
        end
        expect(warnings.map { |each| each["code"] }).to eq(%w[run_not_completed failed_step_passed_over])
      end
    end

    describe "the copy" do
      it "gives why it can't be used, and names no copy" do
        {"not_copied" => {sha256: nil, problem: "missing"}, "missing" => {name: "gone.json"}, "invalid_name" => {name: "../x"}, "changed" => {sha256: "0" * 64}}.each do |reason, change|
          stored { |run| run["steps"]["split"]["attempts"][0]["evidence"] = [entry(**change)] }
          refused_as(reason, copy: nil)
        end
      end

      it "refuses one over the limit for a list" do
        big = " " * (Workspace::WorkQueueTaskList::MAX_BYTES + 1)
        stored { |run| run["steps"]["split"]["attempts"][0]["evidence"] = [entry(sha256: Digest::SHA256.hexdigest(big))] }
        File.write(copy, big)
        refused_as("too_large", copy: nil)
      end

      it "refuses when the evidence directory is gone" do
        stored
        FileUtils.rm_rf(evidence_dir)
        refused_as("no_evidence_directory", copy: nil)
      end

      it "says the copy was pruned, and names the key, when the run carries the marker" do
        stored
        FileUtils.rm_rf(evidence_dir)
        allow(run_store).to receive(:evidence_pruned_at).with("wr_1").and_return("2026-12-01T00:00:00Z")
        refused_as("no_evidence_directory", copy: nil)
        expect { source.from_run("wr_1", checkout: checkout) }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("task_list_unavailable")
          expect(e.message).to include("pruned", "workflows.archive.keep_evidence")
        }
      end

      it "says the copy was pruned when the directory stays for a reflection" do
        stored
        FileUtils.rm_rf(evidence_dir)
        write(File.join(evidence_dir, "wr_1", "reflection.md"), "kept")
        allow(run_store).to receive(:evidence_pruned_at).with("wr_1").and_return("2026-12-01T00:00:00Z")
        refused_as("missing", copy: nil)
        expect { source.from_run("wr_1", checkout: checkout) }.to raise_error(Workspace::Error, /pruned.*workflows\.archive\.keep_evidence/)
      end

      it "does not say pruned without the marker" do
        stored
        FileUtils.rm_rf(evidence_dir)
        expect { source.from_run("wr_1", checkout: checkout) }.to raise_error(Workspace::Error) { |e|
          expect(e.message).to include("the run's evidence directory is gone")
          expect(e.message).not_to include("keep_evidence")
        }
      end

      it "refuses an attempt with no entry for the list" do
        stored { |run| run["steps"]["split"]["attempts"][0]["evidence"] = [entry(kind: "check_log"), entry(source: "/elsewhere/tasks.json")] }
        refused_as("not_copied", copy: nil)
      end

      it "gives the run's own reason first, and no copy that can't be read" do
        stored { |run| at(run, "running", "research") }
        File.delete(copy)
        expect(refused_as("run_not_past_step", copy: nil).message).not_to include("--from")
      end
    end

    describe "the file in the checkout" do
      it "takes a list whose file is the same" do
        stored
        write(listed, text)
        expect(warnings).to eq([])
      end

      it "refuses a changed file and names both" do
        stored
        write(listed, "#{text}\n")
        expect(refused_as("checkout_differs", file: listed).message).to include(listed, copy)
      end

      it "refuses a link to the same text, and a directory" do
        stored
        write(File.join(@dir, "same.json"), text)
        FileUtils.mkdir_p(artifacts_dir)
        File.symlink(File.join(@dir, "same.json"), listed)
        refused_as("checkout_differs", file: listed)

        File.delete(listed)
        FileUtils.mkdir_p(listed)
        refused_as("checkout_differs", file: listed)
      end

      it "refuses a file it can't look at" do
        stored
        allow(File).to receive(:lstat).and_call_original
        allow(File).to receive(:lstat).with(listed).and_raise(Errno::EACCES)
        refused_as("checkout_differs", file: listed)
      end
    end
  end
end
