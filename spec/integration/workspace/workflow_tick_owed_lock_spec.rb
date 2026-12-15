require "spec_helper"
require "tmpdir"
require "timeout"

# The tick never waits on a run another process holds: its settle of an owed alert answers nothing and leaves the
# entry for a later pass.
RSpec.describe Workspace::WorkflowRecovery, "#tick with the run's lock held elsewhere" do
  around do |example|
    Dir.mktmpdir("wf-tick-owed") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:now) { Time.utc(2026, 10, 4, 12, 0, 0) }
  let(:window) { Workspace::WorkflowTransitions::DELIVERY_WINDOW }
  let(:store) { Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now }, id_generator: -> { "wr_1" }) }
  let(:alerts) { instance_double(Workspace::WorkflowAlerts) }
  let(:change) { Workspace::WorkflowRunChange.new(store: store, attempt_record: nil, deliver: ->(*) {}, alerts: alerts, event_log: CLITestHelpers::FakeEventLog.new) }
  let(:dispatch) { RecordingDispatch.new }
  let(:recovery) do
    described_class.new(change: change, store: store, dispatch: dispatch, progress: RecordingProgress.new(dispatch: dispatch),
      evaluation: RecordingEvaluation.new({}), panes: RecordingWorkflowPanes.new, clock: -> { now + window + 60 })
  end
  let(:alert) do
    {"kind" => "alert", "key" => "wr_1/a/finished", "since" => now.utc.iso8601(3), "claimed_at" => nil,
     "episode" => {"event" => "finished", "step" => "a", "causes" => [], "undelivered" => false, "key" => "wr_1/a/finished"}}
  end

  before do
    store.create({"workflow" => "wf", "workspace" => "app", "state" => "running", "current" => "a", "reason" => nil,
                  "definition" => {"id" => "wf", "steps" => [{"id" => "a"}]},
                  "steps" => {"a" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => now.iso8601}]}}})
    store.change_owed("wr_1") { |_| [alert] }
  end

  def held_elsewhere(&block) = Workspace::FileLock.new(File.join(@dir, "runs", "wr_1.lock")).hold(&block)

  it "returns at once and settles nothing" do
    allow(alerts).to receive(:send_episode)

    answer = held_elsewhere { Timeout.timeout(5) { recovery.tick("wr_1", actor: "daemon") } }

    expect(answer).to be_nil
    expect(alerts).not_to have_received(:send_episode)
    expect(store.run("wr_1").owed).to eq([alert])
  end

  it "answers nil from the store's nonblocking change_owed, yielding nothing, while the lock is held" do
    yielded = false

    answer = held_elsewhere { Timeout.timeout(5) { store.change_owed("wr_1", nonblocking: true) { yielded = true } } }

    expect(answer).to be_nil
    expect(yielded).to be(false)
  end
end
