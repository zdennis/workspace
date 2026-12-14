require "spec_helper"
require "tmpdir"
require "open3"
require "json"
require "fileutils"

RSpec.describe "workspace workflow learn backfill through bin/workspace" do
  around do |example|
    Dir.mktmpdir("wf-backfill-cli") do |dir|
      @home = File.realpath(dir)
      example.run
    end
  end

  let(:archive_dir) { File.join(@home, ".local", "state", "workspace", ".workflows", "archive") }
  let(:summary_path) { File.join(File.dirname(archive_dir), "runs-summary.jsonl") }

  def workspace(*args)
    env = {"HOME" => @home, "PATH" => ENV.fetch("PATH"), "XDG_CONFIG_HOME" => nil, "XDG_STATE_HOME" => nil, "XDG_DATA_HOME" => nil}
    Open3.capture3(env, RbConfig.ruby, File.join(PROJECT_ROOT, "bin", "workspace"), *args)
  end

  def archive(id)
    FileUtils.mkdir_p(archive_dir)
    run = {"id" => id, "workflow" => "rpiv", "workspace" => "app", "state" => "completed", "created_at" => "2026-10-04T12:00:00Z",
           "ended_at" => "2026-10-04T12:00:00Z", "current" => "plan", "steps" => {"plan" => {"state" => "passed", "attempts" => []}},
           "definition" => {"steps" => [{"id" => "plan"}]}}
    File.write(File.join(archive_dir, "#{id}.json"), JSON.generate(run))
  end

  it "adds a line for each archived run, then adds nothing and leaves the file as it was" do
    archive("wr_2610041200aaaaaa")
    archive("wr_2610041200bbbbbb")

    out, _err, status = workspace("workflow", "learn", "backfill")
    expect(status.exitstatus).to eq(0)
    expect(out).to eq("Run summaries: 2 added, 0 already there. File: #{summary_path}\n")
    expect(File.readlines(summary_path).map { |line| JSON.parse(line)["id"] }).to contain_exactly("wr_2610041200aaaaaa", "wr_2610041200bbbbbb")
    first = File.binread(summary_path)

    out, _err, status = workspace("workflow", "learn", "backfill", "--json")
    expect(status.exitstatus).to eq(0)
    expect(JSON.parse(out)).to eq("schema_version" => 1, "ok" => true, "status" => "ok", "added" => 0, "present" => 2, "unreadable" => 0, "failed" => 0, "unsummarised" => [], "path" => summary_path)
    expect(File.binread(summary_path)).to eq(first)
    expect(Dir.children(archive_dir).sort).to eq(%w[wr_2610041200aaaaaa.json wr_2610041200bbbbbb.json])
  end

  it "exits 3 and says what could not be summarised when an archived file is not a run" do
    archive("wr_2610041200aaaaaa")
    File.write(File.join(archive_dir, "wr_2610041200cccccc.json"), "{broken")

    out, _err, status = workspace("workflow", "learn", "backfill")

    expect(status.exitstatus).to eq(3)
    expect(out).to include("Run summaries: 1 added, 0 already there.")
    expect(out).to include("1 finished run could not be read, so it has no summary line.")
    expect(out).to include("Not summarised: wr_2610041200cccccc")
  end

  it "refuses a RUN id with a usage error" do
    _out, err, status = workspace("workflow", "learn", "backfill", "wr_1")

    expect(err).to include("workflow learn backfill takes no RUN")
    expect(status.exitstatus).to eq(1)
  end

  it "shows its help page" do
    out, _err, status = workspace("workflow", "learn", "backfill", "--help")

    expect(out).to start_with("Usage: workspace workflow learn backfill [--json]")
    expect(status.exitstatus).to eq(0)
  end
end
