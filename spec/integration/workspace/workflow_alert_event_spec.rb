require "spec_helper"
require "tmpdir"

RSpec.describe "the workflow_alert event line" do
  let(:home) { Dir.mktmpdir("wf-alert-event", "/tmp") }
  let(:now) { Time.utc(2026, 12, 5, 10, 0, 0) }
  let(:config) { Workspace::Config.new(workspace_dir: home) }
  let(:event_log) { Workspace::EventLog.new(config: config, error_output: StringIO.new) }
  let(:store) do
    Workspace::WorkflowRunStore.new(dir: File.join(home, "runs"), archive_dir: File.join(home, "archive"), clock: -> { now }, id_generator: -> { "wr_1" })
  end
  let(:alert_config) { instance_double(Workspace::AlertConfig, for_workspace: {notify: nil, workflow: ["gate"]}) }
  let(:alerts) { Workspace::WorkflowAlerts.new(alert_config: alert_config, error_output: StringIO.new, event_log: event_log, clock: -> { now }) }
  let(:attempt_record) { Workspace::WorkflowAttemptRecord.new(guard: nil, clock: -> { now }) }
  let(:change) { Workspace::WorkflowRunChange.new(store: store, attempt_record: attempt_record, deliver: ->(_id, _delivery) { :typed }, alerts: alerts, event_log: event_log) }
  let(:output) { StringIO.new }

  around do |example|
    saved = ENV.to_h.slice("HOME", "XDG_STATE_HOME")
    ENV["HOME"] = home
    ENV.delete("XDG_STATE_HOME")
    example.run
  ensure
    ENV.delete("XDG_STATE_HOME")
    saved.each { |key, value| ENV[key] = value }
    FileUtils.remove_entry(home)
  end

  it "writes workflow_changed then workflow_alert for a gate with no notify set, and events prints only the alert" do
    run_id = store.create({"workflow" => "wf", "workspace" => "app", "state" => "running", "current" => "a", "reason" => nil,
                           "definition" => {"id" => "wf", "steps" => [{"id" => "a"}]},
                           "steps" => {"a" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => now.iso8601}]}}})["id"]

    change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
      work = run.thawed
      work["steps"]["a"]["gate"] = {"state" => "waiting", "since" => now.iso8601}
      Workspace::WorkflowRun.from_h(work)
    end

    lines = File.readlines(config.event_log_file).map { |line| JSON.parse(line) }
    expect(lines.map { |line| line["type"] }).to eq(%w[workflow_changed workflow_alert])
    expect(lines.last["data"]).to include("kind" => "gate", "run" => "wr_1", "workspace" => "app", "step" => "a", "dedupe_key" => "wr_1/a/gate")

    events = Workspace::Commands::Events.new(output: output, clock: Time,
      stream_factory: -> { Workspace::EventStream.new(lifecycle_path: config.event_log_file, hook_dir: config.hook_events_dir) })
    events.call(json: true, types: ["workflow_alert"])

    printed = JSON.parse(output.string)["events"]
    expect(printed.size).to eq(1)
    expect(printed.first["type"]).to eq("workflow_alert")
    expect(printed.first["data"]).to include("kind" => "gate", "step" => "a")
  end
end
