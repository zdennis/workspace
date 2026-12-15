require "spec_helper"
require "json"

RSpec.describe Workspace::WorkflowAlerts, "#episodes and #send_episode" do
  let(:sent) { [] }
  let(:lines) { [] }
  let(:errors) { StringIO.new }
  let(:settings) { {notify: "notify-me", workflow: %w[gate failed stalled finished]} }
  let(:alert_config) { instance_double(Workspace::AlertConfig, for_workspace: settings) }
  let(:event_log) { double("event_log").tap { |log| allow(log).to receive(:record) { |**line| lines << line } } }
  let(:now) { Time.utc(2026, 12, 5, 10, 0, 0) }
  subject(:alerts) do
    described_class.new(alert_config: alert_config, spawner: ->(_argv, env, _log) { sent << env }, error_output: errors, event_log: event_log, clock: -> { now })
  end

  def plain(**extra)
    {"id" => "wr_1", "workspace" => "app", "current" => "plan", "state" => "running", "steps" => {"plan" => {"attempts" => [{"n" => 1}]}}}.merge(extra)
  end

  def gated = plain("state" => "waiting", "steps" => {"plan" => {"attempts" => [{"n" => 1}], "gate" => {"state" => "waiting", "since" => "2026-12-05T09:00:00Z"}}})

  def stalled = plain("sweep" => {"step" => "plan", "attempt" => 1, "stalled" => {"pane_gone" => "2026-12-05T09:10:00Z", "agent_gone" => "2026-12-05T09:11:00Z"}})

  def sibling_failed
    definition = {"steps" => %w[lint spec].map { |id| {"id" => id, "group" => "checks"} }}
    plain("current" => "lint", "state" => "waiting", "definition" => definition,
      "steps" => {"lint" => {"attempts" => [{"n" => 1}]}, "spec" => {"attempts" => [{"n" => 1}], "reason" => {"code" => "failed_check"}}})
  end

  # What one alert path left behind: the notify environments and the event lines.
  def told
    [sent.dup, lines.dup].tap do
      sent.clear
      lines.clear
    end
  end

  it "gives each new episode as a plain Hash a run file can keep, keyed by its alert line's dedupe key" do
    expect(alerts.episodes(alerts.marks(plain), gated)).to eq([{"event" => "gate", "step" => "plan", "causes" => [], "undelivered" => false, "key" => "wr_1/plan/gate"}])
    expect(alerts.episodes(alerts.marks(plain), plain("state" => "completed")).map { |each| each["key"] }).to eq(["wr_1/plan/finished"])
    expect(alerts.episodes(alerts.marks(plain), stalled)).to eq([{"event" => "stalled", "step" => "plan", "causes" => %w[pane_gone agent_gone], "undelivered" => false,
                                                                  "key" => "wr_1/plan/stalled:pane_gone,agent_gone"}])
    expect(alerts.episodes(alerts.marks(plain), sibling_failed).map { |each| each.values_at("event", "step", "key") }).to eq([%w[failed spec wr_1/spec/failed_check]])
    expect(alerts.episodes(alerts.marks(gated), gated)).to eq([])
    expect(sent).to eq([])
    expect(lines).to eq([])
  end

  it "sends and records with send_episode, after a JSON round trip, exactly what fire does" do
    [[plain, gated], [plain, plain("state" => "completed", "ended_at" => "2026-12-05T09:59:00Z")], [plain, stalled], [plain, sibling_failed]].each do |before, after|
      alerts.fire(alerts.marks(before), after)
      fired = told
      alerts.episodes(alerts.marks(before), after).each { |episode| alerts.send_episode(JSON.parse(JSON.generate(episode)), after) }

      expect(told).to eq(fired)
      expect(fired.first).not_to be_empty
    end
  end

  it "records the alert line but runs no notify command for an event alerts.workflow leaves out" do
    settings[:workflow] = %w[finished]
    alerts.send_episode(alerts.episodes(alerts.marks(plain), gated).first, gated)

    expect(sent).to eq([])
    expect(lines.map { |line| line[:data]["dedupe_key"] }).to eq(["wr_1/plan/gate"])
  end

  it "reports an error and gives no episodes, never raising" do
    expect(alerts.episodes(nil, gated)).to eq([])
    expect(errors.string).to include("could not send alerts for wr_1")
  end

  it "reports a failed send, never raising" do
    failing = described_class.new(alert_config: alert_config, spawner: ->(*) { raise "spawn failed" }, error_output: errors)

    expect { failing.send_episode({"event" => "gate", "step" => "plan", "causes" => []}, gated) }.not_to raise_error
    expect(errors.string).to include("could not send alerts for wr_1", "spawn failed")
  end
end
