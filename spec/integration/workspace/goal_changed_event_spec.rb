require "spec_helper"
require "tmpdir"

RSpec.describe "the goal_changed event line" do
  let(:home) { Dir.mktmpdir("goal-changed-event", "/tmp") }
  let(:config) { Workspace::Config.new(workspace_dir: home) }
  let(:event_log) { Workspace::EventLog.new(config: config, error_output: StringIO.new) }
  let(:output) { StringIO.new }
  let(:goals) do
    [{"state" => "working", "waiting_on" => "agent", "step" => "implement", "next_event" => "turn_ended", "reason_code" => nil},
      {"state" => "waiting", "waiting_on" => "person", "step" => "review", "next_event" => "approved", "reason_code" => "waiting_you"}]
  end
  let(:reader) do
    reads = goals.dup
    double("reader").tap { |stub| allow(stub).to receive(:read) { (reads.size > 1) ? reads.shift : reads.first } }
  end
  let(:now) { [100.0] }
  let(:watch) { Workspace::GoalWatch.new(workspace: "app", reader: reader, event_log: event_log, clock: -> { now.first }) }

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

  it "writes goal_changed when the goal moves, and events prints it with its source, time, workspace and payload" do
    watch.scan
    now[0] += Workspace::GoalWatch::DEBOUNCE
    watch.tick

    events = Workspace::Commands::Events.new(output: output, clock: Time,
      stream_factory: -> { Workspace::EventStream.new(lifecycle_path: config.event_log_file, hook_dir: config.hook_events_dir) })
    events.call(json: true, types: ["goal_changed"])

    printed = JSON.parse(output.string)["events"]
    expect(printed.size).to eq(1)
    line = printed.first
    expect(line).to include("type" => "goal_changed", "source" => "lifecycle", "workspace" => "app")
    expect(line["at"]).to match(/\A\d{4}-\d{2}-\d{2}T/)
    expect(line["data"]).to eq("workspace" => "app", "state" => "waiting", "waiting_on" => "person", "step" => "review",
      "next_event" => "approved", "reason" => {"code" => "waiting_you"})
  end
end
