require "spec_helper"

RSpec.describe Workspace::WorkflowNudger, "sweeping for an ended run that owes" do
  let(:store) { instance_double(Workspace::WorkflowRunStore, going: []) }
  let(:panes) { instance_double(Workspace::WorkflowPanes) }
  let(:spawned) { [] }
  let(:now) { Time.utc(2026, 10, 4, 12, 30, 0) }
  let(:clock_time) { {now: now} }
  let(:hook_log) do
    Class.new do
      attr_reader :lines

      def initialize = @lines = []

      def append(type, pane_id, fields) = @lines << [type, pane_id, fields]
    end.new
  end
  subject(:nudger) do
    described_class.new(store: store, panes: panes, executable: "/ws/bin/workspace", log_path: ->(workspace) { "/log/#{workspace}.log" },
      spawner: ->(argv, log) { spawned << [argv, log] and nil }, clock: -> { clock_time[:now] }, error_output: StringIO.new)
  end

  def ended(id, workspace, owed: [])
    Workspace::WorkflowRun.from_h({"id" => id, "workspace" => workspace, "state" => "completed", "owed" => owed})
  end

  def alert_entry = {"kind" => "alert", "key" => "k", "episode" => {"event" => "finished"}, "since" => now.iso8601}

  def sweeps = spawned.select { |argv, _log| argv[3] == "sweep" }

  it "sweeps when an ended run of the workspace owes, naming it in the start line" do
    allow(store).to receive(:finished_since).with(now - Workspace::WorkflowOwed::OWED_MAX_AGE)
      .and_return([ended("wr_1", "app", owed: [alert_entry]), ended("wr_2", "other", owed: [alert_entry]), ended("wr_3", "app")])

    nudger.tick("app", hook_log: hook_log)

    expect(sweeps.map(&:first)).to eq([[RbConfig.ruby, "/ws/bin/workspace", "workflow", "sweep", "--name", "app"]])
    expect(hook_log.lines.select { |type, *| type == "workflow_sweep_started" }).to eq([["workflow_sweep_started", nil, {"run_ids" => ["wr_1"]}]])
  end

  it "does not sweep when the ended runs owe nothing" do
    allow(store).to receive(:finished_since).and_return([ended("wr_1", "app")])

    nudger.tick("app", hook_log: hook_log)

    expect(sweeps).to be_empty
    expect(hook_log.lines).to be_empty
  end

  it "reads the archive at most once per sweep interval" do
    expect(store).to receive(:finished_since).once.and_return([])

    nudger.tick("app", hook_log: hook_log)
    clock_time[:now] = now + Workspace::WorkflowNudger::SWEEP_INTERVAL - 1
    nudger.tick("app", hook_log: hook_log)
  end

  it "reads it again once the interval has passed" do
    expect(store).to receive(:finished_since).twice.and_return([])

    nudger.tick("app", hook_log: hook_log)
    clock_time[:now] = now + Workspace::WorkflowNudger::SWEEP_INTERVAL
    nudger.tick("app", hook_log: hook_log)
  end

  describe "a going run that appears after an idle tick" do
    let(:going_run) { Workspace::WorkflowRun.from_h({"id" => "wr_9", "workspace" => "app", "state" => "going", "owed" => []}) }

    it "sweeps at once, and the archive was read only once" do
      expect(store).to receive(:finished_since).once.and_return([ended("wr_1", "app")])
      nudger.tick("app", hook_log: hook_log)
      expect(sweeps).to be_empty

      clock_time[:now] = now + Workspace::WorkflowNudger::SWEEP_INTERVAL - 1
      allow(store).to receive(:going).and_return([going_run])
      nudger.tick("app", hook_log: hook_log)

      expect(sweeps.size).to eq(1)
    end
  end
end
