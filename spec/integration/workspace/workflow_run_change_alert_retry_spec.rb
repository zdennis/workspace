require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkflowRunChange, "an owed alert whose send fails" do
  around do |example|
    Dir.mktmpdir("wf-alert-retry") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:now) { Time.utc(2026, 10, 4, 12, 0, 0) }
  let(:store) { Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now }, id_generator: -> { "wr_1" }) }
  let(:attempt_record) { Workspace::WorkflowAttemptRecord.new(guard: nil, clock: -> { now }) }
  let(:alert_config) { instance_double(Workspace::AlertConfig, for_workspace: {notify: "notify-me", workflow: ["gate"]}) }
  let(:spawned) { [] }
  let(:alerts) { Workspace::WorkflowAlerts.new(alert_config: alert_config, spawner: spawner, error_output: StringIO.new) }
  let(:change) { described_class.new(store: store, attempt_record: attempt_record, deliver: ->(*) { :typed }, alerts: alerts, clock: -> { now }) }
  let!(:run_id) do
    store.create({"workflow" => "wf", "workspace" => "app", "state" => "running", "current" => "a", "reason" => nil,
                  "definition" => {"id" => "wf", "steps" => [{"id" => "a"}]},
                  "steps" => {"a" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => now.iso8601}]}}})["id"]
  end

  def gate!
    change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
      work = run.thawed
      work["steps"]["a"]["gate"] = {"state" => "waiting"}
      Workspace::WorkflowRun.from_h(work)
    end
  end

  context "when the notify spawn raises" do
    let(:spawner) { ->(*) { raise "spawn failed" } }

    it "keeps the alert owed for a retry" do
      gate!

      expect(stored_run(store, run_id)["owed"].map { |entry| entry["kind"] }).to eq(["alert"])
    end
  end

  context "when the notify spawn succeeds" do
    let(:spawner) { ->(argv, env, _log) { spawned << [argv, env] } }

    it "sends the alert and clears the entry" do
      gate!

      expect(spawned.size).to eq(1)
      expect(stored_run(store, run_id)).not_to have_key("owed")
    end
  end
end
