require "spec_helper"
require "tmpdir"

# Acceptance criterion 2: after a version change, a daemon gets one replacement request whatever its workspace
# is doing (a going run, a queued item, an idle agent), none while the daemon itself is busy, and no loop. The
# subscriber reads the real Commands::Agent#busy_reasons, over a daemon built as build_cli builds it.
RSpec.describe Workspace::AgentdSelfReplace do
  include_context "an agent daemon over a fake coordinator"

  let(:registry) { Workspace::RestartRegistry.new }
  let(:daemon) do
    build_agentd(session_monitor_factory: default_session_monitor_builder(tmux: tmux, error_output: error_output),
      config: config, tmux: tmux, work_coordinator_client: client, pipeline_config: pipeline_config,
      pipeline_state: pipeline_state, current_name: "myapp", restart_registry: registry,
      output: output, error_output: error_output)
  end
  let(:spawned) { [] }
  let(:monotonic) { [0.0] }
  let(:wall) { [Time.utc(2026, 12, 15, 12, 0, 0)] }

  def subscriber
    seen = spawned
    described_class.new(workspace: "myapp", installed_version: -> { "2.0.0" }, running_version: "1.0.0",
      busy_reasons: -> { daemon.busy_reasons }, project_known: ->(_name) { true },
      source: Struct.new(:executable).new("/stable/bin/workspace"), detacher: ->(argv, log_path:, chdir:) { seen << argv },
      ruby: "/usr/bin/ruby", ruby_exists: ->(_path) { true }, log_path: File.join(tmpdir, "workspace-myapp.log"),
      attempts_dir: File.join(tmpdir, "agentd-self-replace"), clock: -> { monotonic[0] }, now: -> { wall[0] },
      output: StringIO.new)
  end

  def run_store = Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir)

  let(:restart) { ["/usr/bin/ruby", "/stable/bin/workspace", "agentd", "--ensure", "--name", "myapp"] }

  it "asks once to replace the daemon of a workspace with a going run" do
    run_store.create("workflow" => "rpiv", "workspace" => "myapp", "state" => "running", "current" => "plan",
      "definition" => {"id" => "rpiv", "steps" => [{"id" => "plan", "prompt" => "go"}]},
      "steps" => {"plan" => {"state" => "running", "attempts" => []}})
    expect(run_store.going.size).to eq(1)

    expect(subscriber.tick).to be(true)
    expect(spawned).to eq([restart])
  end

  it "asks once to replace the daemon of a workspace with a queued item" do
    queue = Workspace::WorkQueueStore.new(path: config.work_queue_path("myapp"),
      history: Workspace::WorkQueueHistory.new(path: config.work_queue_history_path("myapp")))
    queue.add(kind: "workflow", spec: {"workflow" => "rpiv"})
    expect(queue.snapshot["items"].size).to eq(1)

    expect(subscriber.tick).to be(true)
    expect(spawned).to eq([restart])
  end

  it "asks once to replace the daemon of a workspace whose agent is idle" do
    expect(daemon.busy_reasons).to eq([])

    expect(subscriber.tick).to be(true)
    expect(spawned).to eq([restart])
  end

  it "asks nothing while the daemon restarts an agent, then once when it is done" do
    replace = subscriber
    token = registry.claim_for_queue("%5")

    expect(replace.tick).to be(false)

    registry.release("%5", token)
    monotonic[0] += 60

    expect(replace.tick).to be(true)
    expect(spawned).to eq([restart])
  end

  it "does not loop when the new daemon comes back on old code" do
    subscriber.tick
    monotonic[0] += 60
    wall[0] += 60

    expect(subscriber.tick).to be(false)
    expect(spawned).to eq([restart])
  end
end
