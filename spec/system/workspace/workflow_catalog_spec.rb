require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkflowCatalog do
  around do |example|
    Dir.mktmpdir("wf-catalog") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:global_dir) { File.join(@dir, "global") }
  let(:builtin_dir) { File.join(@dir, "builtin") }
  let(:config) do
    instance_double(Workspace::Config, workflows_dir: global_dir, builtin_workflows_dir: builtin_dir, workspace_projects_dir: File.join(@dir, "projects")).tap do |double|
      allow(double).to receive(:project_workflows_dir) { |name| Workspace::Config::PROJECT_DIR_NAME.match?(name) ? File.join(@dir, "projects", name, "workflows") : nil }
    end
  end
  subject(:catalog) { described_class.new(config: config) }

  def write(dir, id, yaml)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "#{id}.yml"), yaml)
  end

  before { write(builtin_dir, "rpiv", "title: Shipped\nsteps:\n  a:\n    prompt: P\n") }

  it "finds a preset that ships with workspace" do
    definition = catalog.find("rpiv")

    expect([definition.source, definition.path, definition.to_h["title"]]).to eq(["builtin", File.join(builtin_dir, "rpiv.yml"), "Shipped"])
  end

  it "prefers the user's file of the same id" do
    write(global_dir, "rpiv", "title: Mine\nsteps:\n  a:\n    prompt: P\n")

    expect(catalog.find("rpiv").source).to eq("global")
    expect(catalog.find("rpiv").to_h["title"]).to eq("Mine")
  end

  describe "project scope" do
    let(:project_dir) { File.join(@dir, "projects", "app", "workflows") }
    let(:yaml) { "title: Team\nsteps:\n  a:\n    prompt: P\n" }

    it "finds a project's file before the user's and the preset" do
      write(project_dir, "rpiv", yaml)
      write(global_dir, "rpiv", "title: Mine\nsteps:\n  a:\n    prompt: P\n")

      expect(catalog.find("rpiv", project: "app").source).to eq("project")
      expect(catalog.find("rpiv", project: "app").to_h["title"]).to eq("Team")
      expect(catalog.find("rpiv", project: "other").source).to eq("global")
      expect(catalog.find("rpiv").source).to eq("global")
    end

    it "lists one row per id, the project's winning and naming the project" do
      write(project_dir, "rpiv", yaml)
      write(project_dir, "team", yaml)

      rows = catalog.list(project: "app").to_h { |row| [row["id"], row.values_at("source", "project")] }
      expect(rows).to eq("rpiv" => %w[project app], "team" => %w[project app])
      expect(catalog.list.map { |row| row["id"] }).to eq(%w[rpiv])
      expect(catalog.list.first["project"]).to be_nil
    end

    it "does not know a project's id from another project or from no project" do
      write(project_dir, "team", yaml)

      expect { catalog.find("team") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_workflow") }
      expect { catalog.find("team", project: "other") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_workflow") }
      expect(catalog.find("team", project: "app").path).to eq(File.join(project_dir, "team.yml"))
    end

    it "lists a broken project file with its problems instead of falling back to the user's" do
      write(project_dir, "rpiv", "steps: nope\n")
      write(global_dir, "rpiv", yaml)

      row = catalog.list(project: "app").first
      expect(row["source"]).to eq("project")
      expect(row["problems"]).not_to be_empty
      expect { catalog.find("rpiv", project: "app") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("invalid_workflow") }
    end

    it "reads a project file's bytes through source" do
      write(project_dir, "team", yaml)

      found = catalog.source("team", project: "app")
      expect([found["source"], found["project"], found["text"]]).to eq(["project", "app", yaml])
    end

    it "ignores a project name that could not be one directory" do
      ["../x", "a/b", ".hidden", "..", "", "a\nb"].each do |name|
        expect(catalog.find("rpiv", project: name).source).to eq("builtin")
        expect(catalog.list(project: name).map { |row| row["source"] }).to eq(%w[builtin])
      end
    end

    it "does not read a project file through a name that climbs out of the projects directory" do
      write(File.join(@dir, "projects"), "escaped", yaml)

      expect { catalog.find("escaped", project: "../projects") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_workflow") }
    end

    it "names a project's ids among the known ones when an id is unknown" do
      write(project_dir, "team", yaml)

      expect { catalog.find("nope", project: "app") }.to raise_error(Workspace::Error, 'No workflow named "nope". Known: rpiv, team.') { |error|
        expect(error.details["known"]).to eq(%w[rpiv team])
      }
      expect { catalog.find("nope") }.to raise_error(Workspace::Error) { |error| expect(error.details["known"]).to eq(%w[rpiv]) }
    end

    it "lists an entry of a project's directory that can't be a definition, with why and its project" do
      write(project_dir, "Bad Name", yaml)
      FileUtils.mkdir_p(File.join(project_dir, "dir.yml"))

      rows = catalog.list(project: "app").reject { |row| row["id"] == "rpiv" }

      expect(rows.map { |row| row.values_at("id", "source", "project") }).to eq([["Bad Name", "project", "app"], ["dir", "project", "app"]])
      expect(rows.first["path"]).to eq(File.join(project_dir, "Bad Name.yml"))
      expect(rows.first["problems"]).to eq(["the file's name must be a workflow id: lowercase letters, digits, '-' and '_', at most 40 characters"])
      expect(rows.last["problems"]).to eq(["#{File.join(project_dir, "dir.yml")} is not a file"])
      expect(catalog.list.map { |row| row["id"] }).to eq(%w[rpiv])
    end

    it "looks a parent up project first, and below the source that asks" do
      write(project_dir, "rpiv", yaml)
      write(global_dir, "rpiv", "title: Mine\nsteps:\n  a:\n    prompt: P\n")

      expect(catalog.parent("rpiv", project: "app")["source"]).to eq("project")
      expect(catalog.parent("rpiv", below: "project", project: "app")["source"]).to eq("global")
      expect(catalog.parent("rpiv", below: "global", project: "app")["source"]).to eq("builtin")
      expect(catalog.parent("rpiv", below: "file", project: "app")["source"]).to eq("builtin")
      expect(catalog.parent("rpiv", below: "builtin", project: "app")).to be_nil
      expect(catalog.parent("rpiv", project: "other")["source"]).to eq("global")
      expect(catalog.parent("rpiv")["source"]).to eq("global")
    end

    it "lets a project file extend the id it hides, and be read through find, list and source" do
      write(global_dir, "team", "title: User\nsteps:\n  a:\n    prompt: P\n")
      write(project_dir, "team", "extends: team\ntitle: Project\n")

      found = catalog.find("team", project: "app")
      expect([found.source, found.to_h["title"], found.to_h["steps"].map { |step| step["id"] }]).to eq(["project", "Project", ["a"]])
      expect(catalog.list(project: "app").find { |row| row["id"] == "team" }["problems"]).to eq([])
      expect(catalog.source("team", project: "app")["problems"]).to eq([])
      expect(catalog.source("team")["source"]).to eq("global")
    end

    it "names the definitions of every project that extend an id, whichever project the caller is in" do
      other_dir = File.join(@dir, "projects", "other", "workflows")
      write(global_dir, "base", yaml)
      write(global_dir, "mid", "extends: base\n")
      write(project_dir, "kid", "extends: mid\n")
      write(other_dir, "pk", "extends: base\n")

      expect(catalog.extended_by("base")).to eq(["mid", "kid (project app)", "pk (project other)"])
    end

    it "leaves out a project that has its own definition of the id, which its children extend instead" do
      other_dir = File.join(@dir, "projects", "other", "workflows")
      write(global_dir, "base", yaml)
      write(other_dir, "base", yaml)
      write(other_dir, "pk", "extends: base\n")

      expect(catalog.extended_by("base")).to eq([])
    end

    it "keeps a project whose own definition of the id extends it, with the project definitions that extend that one" do
      other_dir = File.join(@dir, "projects", "other", "workflows")
      write(global_dir, "team", yaml)
      write(project_dir, "team", "extends: team\n")
      write(project_dir, "kid", "extends: team\n")
      write(other_dir, "team", yaml)

      expect(catalog.extended_by("team")).to eq(["team (project app)", "kid (project app)"])
    end

    it "ignores a directory under projects/ that could not be a project name" do
      write(File.join(@dir, "projects", "bad name", "workflows"), "pk", "extends: base\n")
      write(global_dir, "base", yaml)

      expect(catalog.extended_by("base")).to eq([])
    end

    it "says which directory a file path sits in" do
      expect(catalog.scope_of(File.join(project_dir, "x.yml"), project: "app")).to eq("project")
      expect(catalog.scope_of(File.join(global_dir, "x.yml"), project: "app")).to eq("global")
      expect(catalog.scope_of(File.join(project_dir, "x.yml"))).to be_nil
      expect(catalog.scope_of(File.join(builtin_dir, "x.yml"))).to eq("builtin")
    end

    it "takes the parent project of a worktree workspace" do
      expect(described_class.project_of("app.worktree-fix")).to eq("app")
      expect(described_class.project_of("app")).to eq("app")
      expect(described_class.project_of(nil)).to be_nil
    end
  end

  it "raises unknown_workflow, naming the ids it has" do
    write(global_dir, "ship", "steps:\n  a:\n    prompt: P\n")

    expect { catalog.find("nope") }.to raise_error(Workspace::Error, 'No workflow named "nope". Known: rpiv, ship.') { |error|
      expect(error.code).to eq("unknown_workflow")
      expect(error.details).to eq("workflow" => "nope", "known" => %w[rpiv ship])
    }
  end

  it "does not look outside its directories for an id that is a path" do
    write(@dir, "outside", "steps:\n  a:\n    prompt: P\n")

    expect { catalog.find("../outside") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_workflow") }
  end

  it "raises invalid_workflow for a file that doesn't pass the checks" do
    write(global_dir, "bad", "steps: {}\n")

    expect { catalog.find("bad") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("invalid_workflow") }
  end

  it "lists every definition by id, a user's file hiding the preset, and an invalid file with its problems" do
    write(global_dir, "rpiv", "title: Mine\ndescription: My copy.\nsteps:\n  a:\n    prompt: P\n")
    write(global_dir, "bad", "steps: {}\n")
    write(builtin_dir, "ship", "steps:\n  a:\n    prompt: P\n")

    list = catalog.list

    expect(list.map { |entry| entry.values_at("id", "source", "title") }).to eq([%w[bad global bad], %w[rpiv global Mine], %w[ship builtin ship]])
    expect(list[0]).to include("problems" => ["steps must be a mapping of step id to step, with at least one step"], "sha256" => Digest::SHA256.hexdigest("steps: {}\n"))
    expect(list[1]).to include("description" => "My copy.", "path" => File.join(global_dir, "rpiv.yml"), "problems" => [])
    expect(list[1]["sha256"]).to match(/\A\h{64}\z/)
  end

  it "lists an entry that can't be a definition with why, beside the valid ones, and no id finds it" do
    write(global_dir, "Bad", "steps:\n  a:\n    prompt: P\n")
    write(global_dir, "rpiv.v2", "steps:\n  a:\n    prompt: P\n")
    FileUtils.mkdir_p(File.join(global_dir, "dir.yml"))

    list = catalog.list

    name_problem = "the file's name must be a workflow id: lowercase letters, digits, '-' and '_', at most 40 characters"
    expect(list.map { |entry| entry.values_at("id", "source", "problems") }).to eq([
      ["Bad", "global", [name_problem]],
      ["dir", "global", ["#{File.join(global_dir, "dir.yml")} is not a file"]],
      ["rpiv", "builtin", []],
      ["rpiv.v2", "global", [name_problem]]
    ])
    expect(list.first).to include("path" => File.join(global_dir, "Bad.yml"), "sha256" => nil, "title" => "Bad")
    expect { catalog.find("Bad") }.to raise_error(Workspace::Error, 'No workflow named "Bad". Known: rpiv.') { |error|
      expect(error.details).to eq("workflow" => "Bad", "known" => ["rpiv"])
    }
    expect { catalog.find("dir") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_workflow") }
  end

  it "lists a link to a file that is gone with why, and does not find it" do
    FileUtils.mkdir_p(global_dir)
    File.symlink(File.join(@dir, "nowhere.yml"), File.join(global_dir, "mine.yml"))

    entry = catalog.list.find { |each| each["id"] == "mine" }

    expect(entry).to eq("id" => "mine", "title" => "mine", "description" => nil, "use_when" => nil, "applies_to" => [], "source" => "global", "project" => nil, "path" => File.join(global_dir, "mine.yml"),
      "sha256" => nil, "problems" => ["#{File.join(global_dir, "mine.yml")} is a link to a file that is not there"])
    expect { catalog.find("mine") }.to raise_error(Workspace::Error, 'No workflow named "mine". Known: rpiv.')
  end

  it "says a link to a directory is not a file, and skips an entry removed since the directory was listed" do
    FileUtils.mkdir_p(File.join(@dir, "elsewhere"))
    FileUtils.mkdir_p(global_dir)
    File.symlink(File.join(@dir, "elsewhere"), File.join(global_dir, "linked.yml"))
    pattern = File.join(global_dir, "*.yml")
    racing = lambda do |glob|
      (glob == pattern) ? [File.join(global_dir, "linked.yml"), File.join(global_dir, "vanished.yml")] : Dir.glob(glob)
    end

    list = described_class.new(config: config, globber: racing).list

    expect(list.map { |entry| entry["id"] }).to eq(%w[linked rpiv])
    expect(list.first["problems"]).to eq(["#{File.join(global_dir, "linked.yml")} is not a file"])
  end

  it "finds and lists a definition holding non-ASCII text from a process with no UTF-8 locale" do
    FileUtils.mkdir_p(global_dir)
    File.write(File.join(global_dir, "cafe.yml"), "title: Café\nsteps:\n  a:\n    prompt: Écris.\n", encoding: "UTF-8")

    without_utf8_locale do
      expect(catalog.find("cafe").to_h["title"]).to eq("Café")
      expect(catalog.list.find { |entry| entry["id"] == "cafe" }).to include("title" => "Café", "problems" => [])
    end
  end

  it "lists nothing when neither directory exists" do
    FileUtils.rm_rf(builtin_dir)

    expect(catalog.list).to eq([])
  end

  describe "#locate" do
    it "answers the global file, the builtin one, the global one over a builtin, and nil for a missing or malformed id" do
      write(builtin_dir, "only-builtin", "steps:\n  a:\n    prompt: P\n")
      write(global_dir, "only-global", "steps:\n  a:\n    prompt: P\n")
      write(global_dir, "rpiv", "steps:\n  a:\n    prompt: P\n")

      expect(catalog.locate("only-global")).to eq(["global", File.join(global_dir, "only-global.yml")])
      expect(catalog.locate("only-builtin")).to eq(["builtin", File.join(builtin_dir, "only-builtin.yml")])
      expect(catalog.locate("rpiv")).to eq(["global", File.join(global_dir, "rpiv.yml")])
      expect(catalog.locate("missing")).to be_nil
      expect(catalog.locate("../x")).to be_nil
    end
  end

  describe "#known? and #known_ids" do
    it "counts a project's own definitions only for that project" do
      project_dir = File.join(@dir, "projects", "app", "workflows")
      write(project_dir, "team", "steps:\n  a:\n    prompt: P\n")

      expect(catalog.known?("team")).to be(false)
      expect(catalog.known?("team", project: "app")).to be(true)
      expect(catalog.known_ids(project: "app")).to include("team")
      expect(catalog.known_ids).not_to include("team")
    end

    it "is true for a preset, a user file and a file that fails its checks" do
      write(global_dir, "mine", "steps:\n  a:\n    prompt: P\n")
      write(global_dir, "broken", "title: [\n")

      expect(%w[rpiv mine broken].map { |id| catalog.known?(id) }).to eq([true, true, true])
    end

    it "is false for an unknown id, a ticket key, an issue number and a URL" do
      expect(["nope", "PROJ-101", "#12", "https://example.com/o/r/issues/1"].map { |id| catalog.known?(id) }).to eq([false] * 4)
    end

    it "lists ids but leaves out a .yml entry no id can find" do
      write(global_dir, "mine", "steps:\n  a:\n    prompt: P\n")
      write(global_dir, "Bad Name", "x: 1\n")
      FileUtils.mkdir_p(File.join(global_dir, "dir.yml"))

      expect(catalog.known_ids).to eq(%w[mine rpiv])
    end
  end

  describe "#global_path" do
    it "names the user's file for an id" do
      expect(catalog.global_path("ship")).to eq(File.join(global_dir, "ship.yml"))
    end

    it "refuses an id that could not be a file name" do
      expect { catalog.global_path("../evil") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
    end
  end

  describe "#source" do
    it "answers a valid file's text, raw-byte digest and no problems" do
      yaml = "steps:\n  a:\n    prompt: P\n"
      write(global_dir, "ship", yaml)

      expect(catalog.source("ship")).to eq("source" => "global", "project" => nil, "path" => File.join(global_dir, "ship.yml"), "text" => yaml,
        "sha256" => Digest::SHA256.hexdigest(yaml), "problems" => [])
    end

    it "answers an invalid global file without raising, with every problem" do
      yaml = "schema_version: 9\nsteps: nope\n"
      write(global_dir, "bad", yaml)

      result = catalog.source("bad")

      expect(result).to include("text" => yaml, "sha256" => Digest::SHA256.hexdigest(yaml), "source" => "global")
      expect(result["problems"].size).to be >= 2
    end

    it "gives text nil, the digest of the bytes and a problem for bytes that are not UTF-8" do
      bytes = "steps:\n  a:\n    prompt: \xFF\xFE\n".b
      FileUtils.mkdir_p(global_dir)
      File.binwrite(File.join(global_dir, "bin.yml"), bytes)

      result = catalog.source("bin")

      expect(result["text"]).to be_nil
      expect(result["sha256"]).to eq(Digest::SHA256.hexdigest(bytes))
      expect(result["problems"]).to include(/not valid UTF-8/)
    end

    it "raises unknown_workflow naming the known ids" do
      expect { catalog.source("nope") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_workflow")
        expect(e.details["known"]).to eq(["rpiv"])
      }
    end
  end

  describe "#list of an invalid file" do
    it "reports the raw-byte sha256 with its problems" do
      yaml = "steps: nope\n"
      write(global_dir, "bad", yaml)

      row = catalog.list.find { |each| each["id"] == "bad" }

      expect(row["sha256"]).to eq(Digest::SHA256.hexdigest(yaml))
      expect(row["problems"]).not_to be_empty
    end
  end

  it "lists a file that can't be read with sha256 nil and a problem" do
    skip "root reads any file" if Process.uid.zero?
    write(global_dir, "locked", "steps:\n  a:\n    prompt: P\n")
    File.chmod(0o000, File.join(global_dir, "locked.yml"))

    row = catalog.list.find { |each| each["id"] == "locked" }

    expect(row["sha256"]).to be_nil
    expect(row["problems"]).to match([/can't be read/])
  ensure
    File.chmod(0o644, File.join(global_dir, "locked.yml")) if File.exist?(File.join(global_dir, "locked.yml"))
  end

  describe "the rpiv preset that ships" do
    let(:config) { Workspace::Config.new }

    it "is valid: research, plan (gated), implement, verify (checked with the project's test command, back to implement)" do
      allow(config).to receive(:workflows_dir).and_return(global_dir)
      definition = catalog.find("rpiv")
      steps = definition.steps

      expect(definition.source).to eq("builtin")
      expect(definition.to_h["inputs"].transform_values { |input| input["required"] }).to eq("task" => true, "spec" => false)
      expect(steps.map { |step| step["id"] }).to eq(%w[research plan implement verify])
      expect(steps.map { |step| step["produces"] }).to eq([%w[research.md requirements.md], ["plan.md"], ["implement.md"], ["verify.md"]])
      expect(steps[1]["gate"]).to eq("approve")
      # Room for four steps, one rejected plan and all three trips back from verify.
      expect(definition.to_h["max_attempts"]).to be >= 4 + 1 + 2 * steps[3]["on_fail"]["max"] - 1
      expect(steps[3]).to include("uses" => ["test-db"], "status" => {"command" => "test", "timeout" => 2400},
        "on_fail" => {"goto" => "implement", "max" => 3, "context" => "continue"}, "include" => ["review"])
    end

    it "has the plan and implement steps work the workspace plan, with the implementation-plan syntax composed in" do
      allow(config).to receive(:workflows_dir).and_return(global_dir)
      steps = catalog.find("rpiv").steps.to_h { |step| [step["id"], step] }

      expect(steps["plan"]["include"]).to eq(%w[notes implementation-plan])
      expect(steps["plan"]["prompt"]).to include("workspace plan path").and include("IMPLEMENTATION_PLAN.md")
      expect(steps["implement"]["include"]).to eq(%w[notes implementation-plan])
      expect(steps["implement"]["prompt"]).to include("workspace plan path")
    end
  end

  describe "workflow sources" do
    let(:src1) { File.join(@dir, "src1") }
    let(:src2) { File.join(@dir, "src2") }
    let(:slots) { [src1, src2] }
    let(:with_sources) { described_class.new(config: config, sources: -> { slots }) }
    let(:body) { "steps:\n  a:\n    prompt: P\n" }

    it "finds a definition in a source directory and reports its source:N scope" do
      write(src2, "extra", body)

      expect(with_sources.locate("extra")).to eq(["source:2", File.join(src2, "extra.yml")])
      expect(with_sources.find("extra").source).to eq("source:2")
      expect(with_sources.list.find { |row| row["id"] == "extra" }["source"]).to eq("source:2")
      expect(with_sources.scope_of(File.join(src2, "extra.yml"))).to eq("source:2")
    end

    it "orders project, global, sources, then builtin" do
      project_dir = File.join(@dir, "projects", "app", "workflows")
      [project_dir, global_dir, src1, src2].each { |dir| write(dir, "rpiv", body) }

      expect(with_sources.ordered_sources("app")).to eq(%w[project global source:1 source:2 builtin])
      expect(with_sources.locate("rpiv", project: "app").first).to eq("project")
      FileUtils.rm(File.join(project_dir, "rpiv.yml"))
      expect(with_sources.locate("rpiv", project: "app").first).to eq("global")
      FileUtils.rm(File.join(global_dir, "rpiv.yml"))
      expect(with_sources.locate("rpiv").first).to eq("source:1")
      FileUtils.rm(File.join(src1, "rpiv.yml"))
      expect(with_sources.locate("rpiv").first).to eq("source:2")
      FileUtils.rm(File.join(src2, "rpiv.yml"))
      expect(with_sources.locate("rpiv").first).to eq("builtin")
    end

    it "resolves the same id in list order" do
      write(src1, "shared", "title: One\n" + body)
      write(src2, "shared", "title: Two\n" + body)

      expect(with_sources.find("shared").to_h["title"]).to eq("One")
    end

    it "skips a missing slot and keeps the numbers of the listed sources" do
      write(src2, "extra", body)
      catalog = described_class.new(config: config, sources: -> { [nil, src2] })

      expect(catalog.ordered_sources).to eq(%w[global source:2 builtin])
      expect(catalog.locate("extra").first).to eq("source:2")
    end

    it "adds no layer without a sources callable" do
      expect(catalog.ordered_sources).to eq(%w[global builtin])
    end

    it "lets a source workflow extend a preset" do
      write(src1, "child", "extends: rpiv\ntitle: Child\n")

      expect(with_sources.find("child").to_h["steps"].map { |step| step["id"] }).to eq(["a"])
    end

    it "reaches the preset, not itself, for a source rpiv extending rpiv" do
      write(src1, "rpiv", "extends: rpiv\ntitle: Mine\nsteps:\n  b:\n    prompt: Q\n")

      data = with_sources.find("rpiv").to_h
      expect([data["title"], data["steps"].map { |step| step["id"] }]).to eq(["Mine", %w[a b]])
    end

    it "lets a source rpiv reach a later source before the preset" do
      write(src1, "rpiv", "extends: rpiv\nsteps:\n  b:\n    prompt: Q\n")
      write(src2, "rpiv", "title: Later\nsteps:\n  c:\n    prompt: R\n")

      expect(with_sources.find("rpiv").to_h["steps"].map { |step| step["id"] }).to eq(%w[c b])
    end

    it "resolves a sibling extend of a different id inside the source directory" do
      write(src1, "base", "title: Base\n" + body)
      write(src1, "derived", "extends: base\n")

      data = with_sources.find("derived").to_h
      expect(data["steps"].map { |step| step["id"] }).to eq(["a"])
      expect(with_sources.parent("base", project: nil)["source"]).to eq("source:1")
    end
  end

  describe "#file_argument? and #resolve" do
    def file(name, yaml)
      path = File.join(@dir, name)
      File.write(path, yaml)
      path
    end

    it "says an existing file is a file argument and an id is not" do
      path = file("mine.yml", "id: mine\nsteps:\n  a:\n    prompt: P\n")

      expect(catalog.file_argument?(path)).to be(true)
      expect(catalog.file_argument?("rpiv")).to be(false)
      expect(catalog.file_argument?("./no-such.yml")).to be(false)
      expect(catalog.file_argument?(builtin_dir)).to be(false)
    end

    it "never says - or a #-holding argument is a file, even when one exists" do
      file("-", "steps:\n  a:\n    prompt: P\n")
      hash_path = file("a.yml#b", "steps:\n  a:\n    prompt: P\n")

      expect(catalog.file_argument?("-")).to be(false)
      expect(catalog.file_argument?("lib.yml#verify")).to be(false)
      expect(catalog.file_argument?(hash_path)).to be(false)
    end

    it "resolves a file to a file-sourced definition and an id to its catalog layer" do
      path = file("mine.yml", "id: mine\nsteps:\n  a:\n    prompt: P\n")

      resolved = catalog.resolve(path)
      expect([resolved.source, resolved.path, resolved.id]).to eq(["file", path, "mine"])

      found = catalog.resolve("rpiv")
      expect([found.source, found.path]).to eq(["builtin", File.join(builtin_dir, "rpiv.yml")])
    end

    it "resolves a relative path against the current directory" do
      file("mine.yml", "id: mine\nsteps:\n  a:\n    prompt: P\n")

      definition = Dir.chdir(@dir) { catalog.resolve("./mine.yml") }

      expect(definition.source).to eq("file")
      expect(definition.path).to eq(File.realpath(File.join(@dir, "mine.yml")))
    end

    it "expands a leading ~" do
      home_file = File.join(@dir, "home-mine.yml")
      File.write(home_file, "id: home-mine\nsteps:\n  a:\n    prompt: P\n")

      definition = with_home(@dir) { catalog.resolve("~/home-mine.yml") }

      expect([definition.source, definition.path]).to eq(["file", home_file])
    end

    it "lets an existing file win over a catalog id of the same name" do
      write(global_dir, "rpiv", "title: Installed\nsteps:\n  a:\n    prompt: P\n")
      path = file("rpiv", "id: rpiv\ntitle: From the file\nsteps:\n  a:\n    prompt: P\n")

      resolved = catalog.resolve(path)

      expect([resolved.source, resolved.to_h["title"]]).to eq(["file", "From the file"])
    end

    it "lets a bare name that exists in the current directory win over the id, too" do
      write(global_dir, "rpiv", "title: Installed\nsteps:\n  a:\n    prompt: P\n")
      file("rpiv", "id: rpiv\ntitle: From the file\nsteps:\n  a:\n    prompt: P\n")

      resolved = Dir.chdir(@dir) { catalog.resolve("rpiv") }

      expect([resolved.source, resolved.to_h["title"]]).to eq(["file", "From the file"])
    end

    it "resolves a file's extends: with the project's layer first" do
      write(File.join(@dir, "projects", "proj", "workflows"), "rpiv", "title: Project's\nsteps:\n  p:\n    prompt: P\n")
      path = file("child.yml", "extends: rpiv\n")

      definition = catalog.resolve(path, project: "proj")

      expect(definition.to_h["steps"].map { |step| step["id"] }).to eq(["p"])
      expect(catalog.resolve(path).to_h["steps"].map { |step| step["id"] }).to eq(["a"])
    end

    it "falls through to find for a path that is not there, which reports unknown_workflow" do
      expect { catalog.resolve("./typo.yml") }.to raise_error(Workspace::Error, 'No workflow named "./typo.yml". Known: rpiv.') { |error|
        expect(error.code).to eq("unknown_workflow")
      }
    end

    it "refuses a file argument that names no id, as a run must" do
      path = file("My Flow.yml", "steps:\n  a:\n    prompt: P\n")

      expect { catalog.resolve(path) }.to raise_error(Workspace::UsageError, /has no workflow id/)
    end

    it "reads a file argument as the bytes say, with the id the file claims" do
      path = file("mine.yml", "id: mine\ntitle: Mine\nsteps:\n  a:\n    prompt: P\n")

      found = catalog.source(path)

      expect(found).to include("id" => "mine", "source" => "file", "path" => path, "text" => File.read(path), "problems" => [])
      expect(found["sha256"]).to eq(Digest::SHA256.hexdigest(File.binread(path)))
    end

    it "reports a file argument's problems instead of raising" do
      path = file("broken.yml", "extends: no-such-parent\n")

      found = catalog.source(path)

      expect(found).to include("id" => "broken", "source" => "file", "problems" => ["extends no-such-parent: no workflow has that id"])
    end

    it "reads a non-UTF-8 file argument as text nil, with the id its name gives" do
      path = File.join(@dir, "binary.yml")
      File.binwrite(path, "id: bin\xFF".b)

      found = catalog.source(path)

      expect(found).to include("id" => "binary", "source" => "file", "text" => nil)
      expect(found["sha256"]).to eq(Digest::SHA256.hexdigest(File.binread(path)))
    end

    it "still reports unknown_workflow for a path that is not there" do
      expect { catalog.source("./typo.yml") }.to raise_error(Workspace::Error, 'No workflow named "./typo.yml". Known: rpiv.') { |error|
        expect(error.code).to eq("unknown_workflow")
      }
    end

    def with_home(dir)
      old_home = ENV.fetch("HOME", nil)
      ENV["HOME"] = dir
      yield
    ensure
      ENV["HOME"] = old_home
    end
  end

  describe "#load_file" do
    def file(name, yaml)
      path = File.join(@dir, name)
      File.write(path, yaml)
      path
    end

    it "reads a definition by path, with its extends: resolved from an installed layer" do
      path = file("mine.yml", "extends: rpiv\n")

      definition = catalog.load_file(path)

      expect([definition.source, definition.path, definition.id]).to eq(["file", path, "mine"])
      expect(definition.to_h["steps"].map { |step| step["id"] }).to eq(["a"])
    end

    it "expands a relative path to an absolute one" do
      path = file("rel.yml", "steps:\n  a:\n    prompt: P\n")

      definition = Dir.chdir(@dir) { catalog.load_file("rel.yml") }

      expect(definition.path).to eq(File.realpath(path))
    end

    it "takes the id from a string id: key over the file name" do
      definition = catalog.load_file(file("whatever.yml", "id: claimed\nsteps:\n  a:\n    prompt: P\n"))

      expect(definition.id).to eq("claimed")
    end

    it "falls back to the file id when the name is not a workflow id and the file names none" do
      definition = catalog.load_file(file("My Flow.yml", "steps:\n  a:\n    prompt: P\n"))

      expect(definition.id).to eq(Workspace::IdPatterns::FILE_ID)
    end

    it "load_file! reads a file that names its id" do
      definition = catalog.load_file!(file("ok.yml", "id: claimed\nsteps:\n  a:\n    prompt: P\n"))

      expect(definition.id).to eq("claimed")
    end

    it "load_file! refuses a file whose id fell back to the file id, as a run must" do
      path = file("My Flow.yml", "steps:\n  a:\n    prompt: P\n")

      expect { catalog.load_file!(path) }.to raise_error(Workspace::UsageError, "#{path} has no workflow id: add an `id:` key to the YAML, or name the file after its id (ID.yml).")
    end

    it "raises a UsageError for a file that is not there" do
      expect { catalog.load_file(File.join(@dir, "nope.yml")) }.to raise_error(Workspace::UsageError, /Can't read .*nope\.yml/) { |e| expect(e.message).not_to match(/@ rb_sysopen/) }
    end

    it "raises invalid_workflow for a file that fails the checks" do
      expect { catalog.load_file(file("bad.yml", "steps: 3\n")) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
    end
    it "raises invalid_workflow for invalid YAML in a file with a valid name" do
      expect { catalog.load_file(file("broken.yml", "steps: [unclosed\n")) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
    end

    it "does not take a non-string id: for the id, so the definition's own id check rejects it" do
      expect { catalog.load_file(file("named.yml", "id: 3\nsteps:\n  a:\n    prompt: P\n")) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("invalid_workflow")
        expect(e.message).to include('"named"')
      }
    end

    it "finds an extends: in the project's layer first" do
      write(File.join(@dir, "projects", "proj", "workflows"), "rpiv", "title: Project's\nsteps:\n  p:\n    prompt: P\n")
      path = file("child.yml", "extends: rpiv\n")

      expect(catalog.load_file(path, project: "proj").to_h["steps"].map { |step| step["id"] }).to eq(["p"])
      expect(catalog.load_file(path).to_h["steps"].map { |step| step["id"] }).to eq(["a"])
    end

    it "names the file's id in invalid_workflow for empty or non-mapping YAML" do
      ["", "- a\n"].each_with_index do |text, index|
        expect { catalog.load_file(file("odd#{index}.yml", text)) }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("invalid_workflow")
          expect(e.message).to include("'odd#{index}'", "must be a YAML mapping")
        }
      end
    end
  end

  describe "installed bundles" do
    let(:src1) { File.join(@dir, "src1") }
    let(:bun_a) { File.join(@dir, "bundles", "a") }
    let(:bun_b) { File.join(@dir, "bundles", "b") }
    let(:answer) { {"a" => bun_a, "b" => bun_b} }
    let(:with_bundles) { described_class.new(config: config, sources: -> { [src1] }, bundles: -> { answer }) }
    let(:body) { "steps:\n  a:\n    prompt: P\n" }

    it "orders project, global, sources, bundles, then builtin" do
      project_dir = File.join(@dir, "projects", "app", "workflows")
      [project_dir, global_dir, src1, bun_a, bun_b].each { |dir| write(dir, "rpiv", body) }

      expect(with_bundles.ordered_sources("app")).to eq(%w[project global source:1 bundle:a bundle:b builtin])
      dirs = {"project" => project_dir, "global" => global_dir, "source:1" => src1, "bundle:a" => bun_a, "bundle:b" => bun_b}
      dirs.each do |layer, dir|
        expect(with_bundles.locate("rpiv", project: "app").first).to eq(layer)
        FileUtils.rm(File.join(dir, "rpiv.yml"))
      end
      expect(with_bundles.locate("rpiv", project: "app").first).to eq("builtin")
    end

    it "reads the callable on every lookup and adds no layer without one" do
      write(bun_a, "extra", body)

      expect(catalog.ordered_sources).to eq(%w[global builtin])
      answer.delete("a")
      expect(with_bundles.locate("extra")).to be_nil
      answer["a"] = bun_a
      expect(with_bundles.locate("extra")).to eq(["bundle:a", File.join(bun_a, "extra.yml")])
      expect(with_bundles.list.find { |row| row["id"] == "extra" }["source"]).to eq("bundle:a")
      expect(with_bundles.scope_of(File.join(bun_a, "extra.yml"))).to eq("bundle:a")
    end

    it "lets a bundle definition extend a preset, and a project definition extend a bundle's" do
      write(bun_a, "child", "extends: rpiv\ntitle: Child\n")
      write(File.join(@dir, "projects", "app", "workflows"), "mine", "extends: child\ntitle: Mine\n")

      expect(with_bundles.find("child").to_h["steps"].map { |step| step["id"] }).to eq(["a"])
      expect(with_bundles.find("mine", project: "app").to_h["title"]).to eq("Mine")
    end

    it "lets a bundle rpiv extend the preset rpiv" do
      write(bun_a, "rpiv", "extends: rpiv\ntitle: Bundled\nsteps:\n  b:\n    prompt: Q\n")

      data = with_bundles.find("rpiv").to_h
      expect([data["title"], data["steps"].map { |step| step["id"] }]).to eq(["Bundled", %w[a b]])
    end

    it "finds a bare import in the bundle's own steps/, and not in another bundle's" do
      write(File.join(bun_a, "steps"), "verify", "steps:\n  verify:\n    prompt: A\n")
      write(File.join(bun_b, "steps"), "verify", "steps:\n  verify:\n    prompt: B\n")
      write(File.join(bun_b, "steps"), "only-b", "steps:\n  only-b:\n    prompt: B\n")
      write(bun_a, "host", "steps:\n  check:\n    import: verify\n")
      write(bun_a, "lost", "steps:\n  check:\n    import: only-b\n")

      definition = with_bundles.find("host")
      expect(definition.imports.first.values_at("layer", "path")).to eq(["bundle:a", File.join(bun_a, "steps", "verify.yml")])
      expect(definition.imports.first["shadows"]).to eq([])
      expect { with_bundles.find("lost") }.to raise_error(Workspace::Error, /no layer has steps\/only-b.yml/)
      expect(with_bundles.library_scope_of(File.join(bun_a, "steps", "verify.yml"))).to eq("bundle:a")
    end

    it "refuses a file reference that leaves the bundle directory, by path or by link" do
      write(File.join(@dir, "outside"), "lib", "steps:\n  verify:\n    prompt: P\n")
      FileUtils.mkdir_p(bun_a)
      File.symlink(File.join(@dir, "outside", "lib.yml"), File.join(bun_a, "lib.yml"))
      write(bun_a, "linked", "steps:\n  check:\n    import: lib.yml#verify\n")
      write(bun_a, "absolute", "steps:\n  check:\n    import: #{File.join(@dir, "outside", "lib.yml")}#verify\n")

      expect { with_bundles.find("linked") }.to raise_error(Workspace::Error, /outside this workflow's directory/)
      expect { with_bundles.find("absolute") }.to raise_error(Workspace::Error, /inside its own directory/)
      expect(with_bundles.parent("linked")["confine_dir"]).to eq(File.realpath(bun_a))
      expect(with_bundles.confine_dir("bundle:a")).to eq(File.realpath(bun_a))
    end

    it "keeps a listed source's definition ahead of a bundle's, and lets it extend the bundle's" do
      write(bun_a, "shared", "title: Bundle\n" + body)
      write(src1, "shared", "extends: shared\ntitle: Source\n")

      expect(with_bundles.find("shared").source).to eq("source:1")
      expect(with_bundles.find("shared").to_h["title"]).to eq("Source")
      expect(with_bundles.parent("shared", below: "source:1")["source"]).to eq("bundle:a")
    end
  end

  describe "step imports" do
    let(:project_dir) { File.join(@dir, "projects", "app", "workflows") }
    let(:src1) { File.join(@dir, "src1") }
    let(:with_sources) { described_class.new(config: config, sources: -> { [src1] }) }
    let(:host) { "steps:\n  check:\n    import: verify\n" }

    def library(dir, title)
      write(File.join(dir, "steps"), "verify", "steps:\n  verify:\n    prompt: #{title}\n")
    end

    def imported(definition)
      [definition.imports.first.values_at("layer", "path"), definition.to_h["steps"].first["prompt"]]
    end

    it "resolves a bare name from the host's own layer, a project's library shadowing the user's" do
      [project_dir, global_dir].each { |dir| library(dir, dir) }
      write(project_dir, "team", host)
      write(global_dir, "mine", host)

      expect(imported(catalog.find("team", project: "app"))).to eq([["project", File.join(project_dir, "steps", "verify.yml")], project_dir])
      expect(catalog.find("team", project: "app").imports.first["shadows"]).to eq([File.join(global_dir, "steps", "verify.yml")])
      expect(imported(catalog.find("mine", project: "app"))).to eq([["global", File.join(global_dir, "steps", "verify.yml")], global_dir])
    end

    it "keeps a user's or project's library from changing what a preset or a source workflow imports" do
      [project_dir, global_dir, src1, builtin_dir].each { |dir| library(dir, dir) }
      write(builtin_dir, "shipped", host)
      write(src1, "shared", host)

      expect(imported(with_sources.find("shipped", project: "app"))).to eq([["builtin", File.join(builtin_dir, "steps", "verify.yml")], builtin_dir])
      expect(imported(with_sources.find("shared", project: "app"))).to eq([["source:1", File.join(src1, "steps", "verify.yml")], src1])
    end

    it "searches a draft read from stdin or a file from the layer it will be written to, not the project's" do
      library(project_dir, project_dir)
      lookup = catalog.import_lookup("app", file_layer: "global")

      %w[stdin file].each { |source| expect(lookup.call("verify", layer: source)["path"]).to be_nil }
      expect(catalog.import_lookup("app").call("verify", layer: "stdin")["path"]).to eq(File.join(project_dir, "steps", "verify.yml"))
    end

    it "lists every layer searched when no layer has the library" do
      write(global_dir, "mine", host)

      expect { catalog.find("mine") }.to raise_error(Workspace::Error) { |error|
        expect(error.message).to include("searched: global #{File.join(global_dir, "steps", "verify.yml")}, builtin #{File.join(builtin_dir, "steps", "verify.yml")}")
      }
    end

    it "reads a file by path from the layer its directory matches, and from the top outside every layer" do
      [global_dir, src1].each { |dir| library(dir, dir) }
      write(src1, "shared", host)
      outside = File.join(@dir, "elsewhere")
      write(outside, "loose", host)

      expect(imported(with_sources.load_file(File.join(src1, "shared.yml")))).to eq(imported(with_sources.find("shared")))
      expect(imported(with_sources.load_file(File.join(src1, "shared.yml"))).first.first).to eq("source:1")
      expect(imported(with_sources.load_file(File.join(outside, "loose.yml"))).first.first).to eq("global")
    end

    it "refuses a source workflow's file reference that a link takes outside the source" do
      write(File.join(@dir, "outside"), "lib", "steps:\n  verify:\n    prompt: P\n")
      FileUtils.mkdir_p(src1)
      File.symlink(File.join(@dir, "outside", "lib.yml"), File.join(src1, "lib.yml"))
      write(src1, "shared", "steps:\n  check:\n    import: lib.yml#verify\n")

      expect { with_sources.find("shared") }.to raise_error(Workspace::Error) { |error| expect(error.message).to include("outside this workflow's directory") }
      expect { with_sources.load_file(File.join(src1, "shared.yml")) }.to raise_error(Workspace::Error) { |error| expect(error.message).to include("outside this workflow's directory") }
      expect(with_sources.list.find { |row| row["id"] == "shared" }["problems"].join).to include("outside this workflow's directory")
      expect(with_sources.parent("shared")["confine_dir"]).to eq(File.realpath(src1))
      expect(catalog.parent("rpiv")["confine_dir"]).to eq(File.realpath(builtin_dir))
    end

    it "lets a user's file reference follow a link out of its directory" do
      write(File.join(@dir, "outside"), "lib", "steps:\n  verify:\n    prompt: P\n")
      FileUtils.mkdir_p(global_dir)
      File.symlink(File.join(@dir, "outside", "lib.yml"), File.join(global_dir, "lib.yml"))
      write(global_dir, "mine", "steps:\n  check:\n    import: lib.yml#verify\n")

      expect(catalog.find("mine").to_h["steps"].first["prompt"]).to eq("P")
      expect(catalog.parent("mine")["confine_dir"]).to be_nil
    end

    it "never lists a steps/ library as a workflow" do
      [global_dir, builtin_dir].each { |dir| library(dir, dir) }

      expect(catalog.list.map { |row| row["id"] }).to eq(%w[rpiv])
      expect(catalog.known?("verify")).to be(false)
    end

    it "tells a library file by its layer's steps/ directory" do
      [project_dir, global_dir, src1].each { |dir| library(dir, dir) }

      expect(with_sources.library_scope_of(File.join(global_dir, "steps", "verify.yml"))).to eq("global")
      expect(with_sources.library_scope_of(File.join(src1, "steps", "verify.yml"))).to eq("source:1")
      expect(with_sources.library_scope_of(File.join(project_dir, "steps", "verify.yml"))).to eq("project")
      expect(with_sources.library_scope_of(File.join(global_dir, "rpiv.yml"))).to be_nil
      expect(with_sources.library_scope_of(File.join(@dir, "steps", "verify.yml"))).to be_nil
    end

    it "passes over a directory under projects/ that could not be a project name" do
      FileUtils.mkdir_p(File.join(@dir, "projects", "bad name", "workflows", "steps"))

      expect(catalog.library_scope_of(File.join(@dir, "projects", "bad name", "workflows", "steps", "verify.yml"))).to be_nil
      expect(catalog.importers_of(File.join(@dir, "projects", "bad name", "workflows", "steps", "verify.yml"))).to eq([])
    end

    it "finds the importers of a library across layers and projects, by realpath, even while it is broken" do
      library(global_dir, "G")
      library(project_dir, "P")
      write(project_dir, "team", host)
      write(global_dir, "mine", host)
      write(global_dir, "byfile", "steps:\n  check:\n    import: steps/verify.yml#verify\n")
      write(global_dir, "plain", "steps:\n  a:\n    prompt: P\n")
      write(File.join(@dir, "projects", "other", "workflows"), "theirs", host)
      File.write(File.join(global_dir, "steps", "verify.yml"), "steps: [broken\n")

      found = catalog.importers_of(File.join(global_dir, "steps", "verify.yml"))
      expect(found.map { |row| row.values_at("id", "source", "project") }).to eq([["byfile", "global", nil], ["mine", "global", nil], %w[theirs project other]])
      expect(catalog.importers_of(File.join(project_dir, "steps", "verify.yml")).map { |row| row["id"] }).to eq(%w[team])
    end
  end
end
