require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe "workspace workflow attempts through build_cli" do
  around do |example|
    Dir.mktmpdir("wf-attempts-cli") do |dir|
      saved = ENV.to_h
      begin
        ENV.replace("HOME" => File.realpath(dir), "PATH" => File.dirname(RbConfig.ruby))
        example.run
      ensure
        ENV.replace(saved)
      end
    end
  end

  it "reads a run from the real run store" do
    config = Workspace::Config.new
    store = Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir, id_generator: -> { "wr_2611010900abcd" })
    store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan", "definition" => {"steps" => [{"id" => "plan"}]},
      "steps" => {"plan" => {"attempts" => [{"n" => 1, "outcome" => "failed", "code" => "check_failed"}]}})
    out = StringIO.new

    Workspace.build_cli(output: out, error_output: StringIO.new, input: StringIO.new, env: {}).run(["workflow", "attempts", "wr_2611010900abcd", "--json"])

    row = JSON.parse(out.string)["attempts"].first
    expect(row).to include("step" => "plan", "attempt" => 1, "outcome" => "failed", "code" => "check_failed")
  end
  it "copies an open attempt's produced files as evidence when a run is cancelled" do
    config = Workspace::Config.new
    art = File.join(ENV.fetch("HOME"), "art")
    FileUtils.mkdir_p(art)
    File.write(File.join(art, "plan.md"), "plan")
    store = Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir, id_generator: -> { "wr_2611010900wired" })
    store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan", "artifacts_dir" => art, "worktree" => art,
      "definition" => {"steps" => [{"id" => "plan", "produces" => ["plan.md"]}]}, "steps" => {"plan" => {"attempts" => [{"n" => 1}]}})
    out = StringIO.new
    cli = Workspace.build_cli(output: out, error_output: StringIO.new, input: StringIO.new, env: {}, exit_handler: FakeExitHandler)

    cli.run(["workflow", "cancel", "wr_2611010900wired"])
    out.truncate(0)
    out.rewind
    cli.run(["workflow", "attempts", "wr_2611010900wired", "--json"])

    evidence = JSON.parse(out.string)["attempts"].first["evidence"].first
    expect(evidence).to include("name" => "plan.1.out.0.plan.md", "sha256" => Digest::SHA256.hexdigest("plan"))
    expect(File.read(File.join(config.workflow_evidence_dir, "wr_2611010900wired", "plan.1.out.0.plan.md"))).to eq("plan")
  end
  def seed_archive(config, count)
    FileUtils.mkdir_p(config.workflow_archive_dir)
    count.times do |n|
      id = format("wr_old%03d", n)
      File.write(File.join(config.workflow_archive_dir, "#{id}.json"), JSON.generate("id" => id, "workflow" => "rpiv", "state" => "completed", "current" => "plan", "definition" => {"steps" => [{"id" => "plan"}]}, "ended_at" => format("2026-01-01T00:%02d:%02dZ", n / 60, n % 60), "steps" => {"plan" => {"attempts" => []}}))
      File.utime(Time.utc(2026, 1, 1, 0, n), Time.utc(2026, 1, 1, 0, n), File.join(config.workflow_archive_dir, "#{id}.json"))
    end
  end

  def start_running_run(config, id)
    store = Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir, id_generator: -> { id })
    store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan", "worktree" => ENV.fetch("HOME"), "definition" => {"steps" => [{"id" => "plan"}]}, "steps" => {"plan" => {"attempts" => []}})
  end

  def cancel(id, error_output = StringIO.new)
    Workspace.build_cli(output: StringIO.new, error_output: error_output, input: StringIO.new, env: {}, exit_handler: FakeExitHandler).run(["workflow", "cancel", id])
  end

  it "prunes the oldest run and its evidence, leaving its summary line, when a run ends past keep_runs" do
    config = Workspace::Config.new
    Workspace::ProjectSettings.new(config: config).save_global("workflows" => {"archive" => {"keep_runs" => 3}})
    seed_archive(config, 3)
    evidence = File.join(config.workflow_evidence_dir, "wr_old000")
    FileUtils.mkdir_p(evidence)
    File.write(File.join(evidence, "plan.1.out.0.plan.md"), "plan")
    start_running_run(config, "wr_2611010900prune")

    cancel("wr_2611010900prune")

    expect(Dir.children(config.workflow_archive_dir).grep(/\.json\z/).sort).to eq(%w[wr_2611010900prune.json wr_old001.json wr_old002.json])
    expect(File.exist?(evidence)).to be(false)
    expect(File.read(config.workflow_runs_summary_path)).to include("wr_old000").and include("wr_2611010900prune")
  end

  it "says the evidence was pruned in audit, trace and insights, each exiting 0, on a run pruned by keep_evidence 1" do
    config = Workspace::Config.new
    Workspace::ProjectSettings.new(config: config).save_global("workflows" => {"archive" => {"keep_evidence" => 1}})
    art = File.join(ENV.fetch("HOME"), "art")
    FileUtils.mkdir_p(art)
    File.write(File.join(art, "plan.md"), "plan")
    %w[wr_2611010900older wr_2611010901newer].each do |id|
      store = Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir, id_generator: -> { id })
      store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan", "artifacts_dir" => art, "worktree" => art,
        "definition" => {"steps" => [{"id" => "plan", "produces" => ["plan.md"]}]}, "steps" => {"plan" => {"attempts" => [{"n" => 1}]}})
      cancel(id)
      File.utime(Time.utc(2026, 1, 1), Time.utc(2026, 1, 1), File.join(config.workflow_archive_dir, "#{id}.json")) if id.end_with?("older")
    end
    pruned = "wr_2611010900older"
    expect(Dir.children(config.workflow_evidence_dir)).not_to include(pruned)
    expect(Dir.children(config.workflow_evidence_dir)).to include("wr_2611010901newer")

    runs = lambda do |*argv|
      out = StringIO.new
      status = 0
      begin
        Workspace.build_cli(output: out, error_output: StringIO.new, input: StringIO.new, env: {}, exit_handler: FakeExitHandler).run(argv)
      rescue FakeSystemExit => e
        status = e.status
      end
      [status, out.string]
    end

    status, text = runs.call("workflow", "audit", pruned)
    expect(status).to eq(0)
    expect(text).to include("PRUNED", "The evidence was pruned at ", "workflows.archive.keep_evidence sets how many runs keep theirs.")
    expect(text).not_to include("Evidence kept in")

    status, text = runs.call("workflow", "audit", pruned, "--json")
    expect(status).to eq(0)
    doc = JSON.parse(text)
    expect(doc).to include("clean" => true, "counts" => {"pruned" => 1})
    expect(doc["evidence_pruned_at"]).to match(/\A\d{4}-\d\d-\d\dT/)
    expect(doc["files"].first).to include("status" => "pruned", "reason" => "evidence_pruned")

    status, text = runs.call("workflow", "trace", pruned)
    expect(status).to eq(0)
    expect(text).to include("Warning: The run's evidence was pruned at ")

    status, text = runs.call("workflow", "trace", pruned, "--json")
    expect(status).to eq(0)
    expect(JSON.parse(text)["warnings"].map { |each| each["code"] }).to include("evidence_pruned")

    status, text = runs.call("workflow", "insights", "rpiv")
    expect(status).to eq(0)
    expect(text).to include("1 of these runs had their evidence pruned; workflows.archive.keep_evidence sets how many runs keep theirs.")

    status, text = runs.call("workflow", "insights", "rpiv", "--json")
    expect(status).to eq(0)
    expect(JSON.parse(text)["evidence_pruned"]).to eq(1)
  end

  it "cancels, warns and prunes nothing when the global config can't be read" do
    config = Workspace::Config.new
    seed_archive(config, 3)
    start_running_run(config, "wr_2611010900broken")
    path = Workspace::ProjectSettings.new(config: config).global_config_path
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "workflows: [unclosed\n")
    errors = StringIO.new

    cancel("wr_2611010900broken", errors)

    expect(File.exist?(File.join(config.workflow_archive_dir, "wr_2611010900broken.json"))).to be(true)
    expect(Dir.children(config.workflow_archive_dir).grep(/\.json\z/).size).to eq(4)
    expect(errors.string).to match(/kept until the config is fixed/)
  end
  describe "workflow audit" do
    let(:config) { Workspace::Config.new }
    let(:art) { File.join(ENV.fetch("HOME"), "art") }
    let(:out) { StringIO.new }
    let(:cli) do
      Workspace.build_cli(output: out, error_output: StringIO.new, input: StringIO.new, env: {}, exit_handler: FakeExitHandler)
    end

    before do
      FileUtils.mkdir_p(art)
      File.write(File.join(art, "plan.md"), "plan")
      store = Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir, id_generator: -> { "wr_2611010900abcd" })
      run = store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan", "artifacts_dir" => art,
        "definition" => {"steps" => [{"id" => "plan", "produces" => ["plan.md"]}]}, "steps" => {"plan" => {"attempts" => [{"n" => 1}]}})
      @id = run["id"]
      attempt = {"n" => 1}
      Workspace::WorkflowEvidence.new(dir: config.workflow_evidence_dir).copy(run: run.merge("id" => @id), step: {"id" => "plan", "produces" => ["plan.md"]}, attempt: attempt)
        .then { |entries| edit_run(store, @id) { |stored| stored["steps"]["plan"]["attempts"][0]["evidence"] = entries } }
    end

    it "exits 0 and prints the table when every copy matches" do
      expect { cli.run(["workflow", "audit", @id]) }.not_to raise_error

      expect(out.string).to include("OK", "plan.1.out.0.plan.md", "No copy differs from its record.")
    end

    it "exits 1 with the document still printed when a copy changed" do
      File.write(File.join(config.workflow_evidence_dir, @id, "plan.1.out.0.plan.md"), "edited")

      expect { cli.run(["workflow", "audit", @id, "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }

      doc = JSON.parse(out.string)
      expect(doc).to include("ok" => true, "clean" => false, "counts" => {"changed" => 1})
    end

    it "reads an archived run" do
      edit_run(Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir), @id) { |run| run.merge!("state" => "completed") }

      cli.run(["workflow", "audit", @id, "--json"])

      expect(File.exist?(File.join(config.workflow_archive_dir, "#{@id}.json"))).to be(true)
      expect(File.exist?(File.join(config.workflow_runs_dir, "#{@id}.json"))).to be(false)
      expect(JSON.parse(out.string)).to include("clean" => true, "step" => nil)
    end
  end
end
