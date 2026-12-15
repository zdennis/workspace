require "spec_helper"
require "tmpdir"
require "json"

# `workflow validate` through the real CLI on an on_fail routes definition: it refuses a route to an unknown step and warns
# on a route code nothing could report.
RSpec.describe "workflow validate with on_fail routes" do
  around do |example|
    Dir.mktmpdir("wf-routes-cli") do |dir|
      saved = ENV.to_h
      @home = File.realpath(dir)
      begin
        ENV.replace("HOME" => @home, "PATH" => ENV["PATH"])
        ENV.delete("TMUX")
        ENV.delete("TMUX_PANE")
        Dir.chdir(@home) { example.run }
      ensure
        ENV.replace(saved)
      end
    end
  end

  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  def definition_file(goto, status)
    File.join(@home, "flow.yml").tap do |path|
      File.write(path, <<~YAML)
        title: Flow
        steps:
          plan:
            prompt: Plan.
            gate: approve
          build:
            prompt: Build.
            status: #{status}
            on_fail: {routes: {flaky: {goto: #{goto}}}}
      YAML
    end
  end

  def run_cli(*args)
    Workspace.build_cli(output: out, error_output: err, input: StringIO.new, env: {}).run(["workflow", "validate", *args])
  rescue SystemExit => e
    e.status
  end

  it "refuses a route to an unknown step" do
    status = run_cli(definition_file("nowhere", '"true"'), "--json")

    expect(status).to eq(1)
    error = JSON.parse(out.string)
    expect(error).to include("code" => "invalid_workflow")
    expect(error["details"]["problems"]).to eq(["step build: on_fail routes flaky: goto must name this step or an earlier one (plan, build), got \"nowhere\""])
  end

  it "warns on a route code nothing but the agent could report, and not once the check has report_code: true" do
    run_cli(definition_file("plan", '"true"'), "--json")
    expect(JSON.parse(out.string)).to include("ok" => true, "warnings" => [include("code" => "route_code_unreportable", "step" => "build")])

    out.truncate(0)
    out.rewind
    run_cli(definition_file("plan", '{run: "true", report_code: true}'), "--json")
    expect(JSON.parse(out.string)["warnings"]).to eq([])
  end
end
