require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::Library do
  around do |example|
    Dir.mktmpdir("library") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:config) { instance_double(Workspace::Config, library_dir: File.join(@dir, "library"), builtin_library_dir: File.join(@dir, "builtin")) }
  let(:lineage) { instance_double(Workspace::WorkspaceLineage) }
  let(:project_config) { instance_double(Workspace::ProjectConfig) }
  subject(:library) { described_class.new(config: config, lineage: lineage, project_config: project_config) }

  def resolve_cwd_to(name)
    allow(lineage).to receive(:resolve).with(cwd: "/work/app").and_return(Workspace::WorkspaceLineage::Lineage.new(name: name))
  end

  before do
    allow(project_config).to receive(:exists?) { |name| %w[app other].include?(name) }
  end

  describe "#stores" do
    it "searches the project of cwd, then global, then built-in, when cwd is a known workspace" do
      resolve_cwd_to("app")

      stores = library.stores(cwd: "/work/app")
      expect(stores.map { |s| [s.scope, s.project] }).to eq([["project", "app"], ["global", nil], ["builtin", nil]])
      expect(stores[0].dir).to eq(File.join(@dir, "library/projects/app"))
      expect(stores[1].dir).to eq(File.join(@dir, "library/global"))
      expect(stores[2].dir).to eq(File.join(@dir, "builtin"))
    end

    it "skips the project scope when cwd is not a known workspace" do
      resolve_cwd_to("Downloads")

      expect(library.stores(cwd: "/work/app").map(&:scope)).to eq(%w[global builtin])
    end

    it "narrows to one scope with --global, --builtin or --project NAME" do
      expect(library.stores(scope: "global", cwd: "/work/app").map(&:scope)).to eq(["global"])
      expect(library.stores(scope: "builtin", cwd: "/work/app").map(&:scope)).to eq(["builtin"])
      expect(library.stores(scope: "project", project: "other").map(&:project)).to eq(["other"])
      expect(library.stores(project: "other").map(&:project)).to eq(["other", nil, nil])
    end

    it "rejects --project for a workspace list doesn't know, including the one resolved from cwd" do
      resolve_cwd_to("Downloads")

      expect { library.stores(scope: "project", project: "nope") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_workspace")
        expect(e.details).to eq("name" => "nope")
      }
      expect { library.stores(scope: "project", cwd: "/work/app") }.to raise_error(Workspace::Error, /Downloads/)
    end
  end

  describe "#write_store" do
    it "refuses the built-in scope, which is read-only" do
      expect { library.write_store(scope: "builtin", cwd: "/work/app") }.to raise_error(Workspace::UsageError, /can't be changed/)
    end

    it "is global unless the scope is project" do
      resolve_cwd_to("app")

      expect(library.write_store(cwd: "/work/app").scope).to eq("global")
      expect(library.write_store(scope: "global").scope).to eq("global")
      expect(library.write_store(scope: "project", cwd: "/work/app").project).to eq("app")
      expect(library.write_store(scope: "project", project: "other").project).to eq("other")
    end
  end

  describe "#entries and #resolve" do
    let(:global) { library.global_store }
    let(:project) { library.project_store("app") }

    before do
      global.write("play", "kickoff", "# Global kickoff\n")
      global.write("play", "review", "# Review\n")
      global.write("prompt", "kickoff", "Prompt kickoff\n")
      project.write("play", "kickoff", "# Project kickoff\n")
    end

    it "sorts by kind then name with the project entry before and effective over the global one" do
      entries = library.entries([project, global])

      expect(entries.map { |e| [e["ref"], e["scope"], e["effective"]] }).to eq([
        ["play/kickoff", "project", true], ["play/kickoff", "global", false],
        ["play/review", "global", true], ["prompt/kickoff", "global", true]
      ])
      expect(library.entries([project, global], kind: "prompt").map { |e| e["ref"] }).to eq(["prompt/kickoff"])
    end

    it "resolves kind/name to the effective entry" do
      expect(library.resolve("play/kickoff", [project, global])).to include("scope" => "project", "effective" => true)
      expect(library.resolve("play/kickoff", [global])).to include("scope" => "global")
      expect(library.resolve("review", [project, global])).to include("ref" => "play/review")
    end

    it "fails a bare name two kinds have, naming both" do
      expect { library.resolve("kickoff", [project, global]) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("ambiguous_library_entry")
        expect(e.details).to eq("ref" => "kickoff", "candidates" => ["play/kickoff", "prompt/kickoff"])
      }
    end

    it "fails an unknown ref, naming the scopes searched" do
      expect { library.resolve("play/nope", [project, global]) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_library_entry")
        expect(e.details).to eq("ref" => "play/nope", "scopes" => ["project:app", "global"])
      }
    end

    it "rejects a bad kind or name as usage" do
      expect { library.resolve("tool/x", [global]) }.to raise_error(Workspace::UsageError, /Unknown kind 'tool'/)
      expect { library.resolve("play/Bad Name", [global]) }.to raise_error(Workspace::UsageError, /not a valid library name/)
      expect { library.resolve("../x", [global]) }.to raise_error(Workspace::UsageError, /Unknown kind/)
      expect { library.resolve("", [global]) }.to raise_error(Workspace::UsageError, /not a valid library name/)
    end
  end
  describe "the shipped default tmuxinator template set" do
    let(:config) { instance_double(Workspace::Config, library_dir: File.join(@dir, "library"), builtin_library_dir: File.join(PROJECT_ROOT, "lib", "library")) }

    it "is the built-in template/default, readable, holding project.yml and worktree.yml" do
      resolve_cwd_to("app")

      entry = library.resolve("template/default", library.stores(cwd: "/work/app"))

      expect(entry).to include("ref" => "template/default", "scope" => "builtin", "readable" => true)
      expect(entry["files"]).to include("project.yml", "worktree.yml", "README.md")
    end
  end

  describe "the shipped plain-command rule" do
    let(:config) { instance_double(Workspace::Config, library_dir: File.join(@dir, "library"), builtin_library_dir: File.join(PROJECT_ROOT, "lib", "library")) }

    it "is in the binding, orchestrator and review packs, so agents, sub-agents and reviewers keep Bash calls readable" do
      %w[binding orchestrator review].each do |name|
        text = library.builtin_store.read("play", name)

        expect(text).to match(/keep each Bash call to one plain command/i), "play/#{name} lacks the rule"
        expect(text).to include("bash <path>")
      end
    end
  end

  describe "the shipped ai-monitor pack" do
    let(:config) { instance_double(Workspace::Config, library_dir: File.join(@dir, "library"), builtin_library_dir: File.join(PROJECT_ROOT, "lib", "library")) }
    let(:pack) { library.pack("ai-monitor", cwd: "/work/app") }
    let(:text) { pack.last }

    before { resolve_cwd_to("app") }

    it "resolves to the built-in file with a description" do
      expect(pack.first).to include("ref" => "play/ai-monitor", "scope" => "builtin")
      expect(pack.first["path"]).to end_with("lib/library/play/ai-monitor.md")
      expect(text).to match(/\A---\ndescription: \S/)
    end

    it "names the commands the monitor runs each tick" do
      expect(text).to include("sessions --json", "handoff check --pane", "agent-run send", "--when-idle", "capture --pane")
    end

    it "starts with the rule that re-creates the schedule on every read" do
      first = text.lines.find { |line| line.start_with?("- ") }

      expect(first).to include("five minutes")
      expect(first).to include("schedule")
    end

    it "never types into a pane bound to a workflow run" do
      expect(text).to include("binding show --pane")
      expect(text).to match(/never type into it/i)
    end

    it "keeps Bash calls to one plain command" do
      expect(text).to match(/keep each Bash call to one plain command/i)
    end

    it "deliberates with a supportive and a skeptical subagent for at most 2 iterations before the safer choice" do
      expect(text).to match(/one supportive and one skeptical/i)
      expect(text).to match(/at most 2 iterations/i)
      expect(text).to match(/take the safer choice/i)
    end

    it "notifies the person and cancels its schedule when the work is done" do
      expect(text).to include("send-message")
      expect(text).to include("workspace inbox add")
      expect(text).to match(/delete the schedule/i)
      expect(text).to include("`completed`, `cancelled` or `failed`")
      expect(text).to include("`done: true`")
      expect(text).to match(/fall back to `workspace inbox add`/i)
      writes = text.index("`done: true`")
      notifies = text.index("send-message")
      deletes = text.index("delete the schedule")
      expect(writes).to be < notifies
      expect(notifies).to be < deletes
    end

    it "detects a done run only by a terminal workflow status, never a stale binding" do
      expect(text).to include("workspace workflow status --json")
      expect(text).to match(/never done/i)
      expect(text).to match(/going run is not done/i)
    end

    it "stops re-creating the schedule and notifying once the memory file records the work done" do
      first = text.lines.find { |line| line.start_with?("- ") }

      expect(first).to match(/memory file/i)
      expect(first).to match(/work done/i)
      expect(first).to match(/notify no one again/i)
      expect(first).to match(/end the turn/i)
      expect(first).to match(/clear the done mark/i)
    end

    it "carries the monitor instructions into every handoff doc or prompt it writes" do
      expect(text).to match(/handoff doc you write or prompt you compose/i)
      expect(text).to match(/schedule to re-create/i)
      expect(text).to match(/which main pane to watch/i)
    end

    it "answers an ask on the person's behalf only on a pane not bound to a run" do
      expect(text).to include("ask answer")
      expect(text).to match(/not bound to a run/i)
      expect(text).to match(/neither `waiting` nor `working`/)
      expect(text).to match(/--deliver/)
      expect(text).to match(/never run `workflow resume`, `approve` or `reject`/i)
    end
  end

  describe "#play and #play_prompt" do
    let(:global) { library.global_store }
    let(:project) { library.project_store("app") }

    before do
      resolve_cwd_to("app")
      global.write("play", "kickoff", "# Global kickoff\n")
      global.write("prompt", "kickoff", "Prompt kickoff\n")
      global.write("play", "review", "# Review\n")
    end

    it "resolves a bare name to the effective play, project before global, with the body hash" do
      project.write("play", "kickoff", "# Project kickoff\n")

      play = library.play("kickoff", cwd: "/work/app")

      expect(play).to eq("ref" => "play/kickoff", "scope" => "project", "path" => project.path_for("play", "kickoff"),
        "sha256" => Digest::SHA256.hexdigest("# Project kickoff\n"))
      expect(library.play("play/review", cwd: "/work/app")).to include("scope" => "global", "path" => global.path_for("play", "review"))
    end

    it "expands a ~ root before naming its project" do
      project.write("play", "kickoff", "# Project kickoff\n")
      allow(lineage).to receive(:resolve).with(cwd: File.expand_path("~/Code/app"))
        .and_return(Workspace::WorkspaceLineage::Lineage.new(name: "app"))

      expect(library.play("kickoff", cwd: "~/Code/app")).to include("scope" => "project")
    end

    it "searches only global without a cwd" do
      project.write("play", "kickoff", "# Project kickoff\n")

      expect(library.play("kickoff", cwd: nil)).to include("scope" => "global")
    end

    it "falls back to a built-in play, which a global play of the same name hides" do
      builtin = library.builtin_store
      builtin.write("play", "orchestrator", "Delegate.\n")
      builtin.write("play", "review", "Built-in review.\n")

      expect(library.play("orchestrator", cwd: "/work/app")).to eq("ref" => "play/orchestrator", "scope" => "builtin",
        "path" => builtin.path_for("play", "orchestrator"), "sha256" => Digest::SHA256.hexdigest("Delegate.\n"))
      expect(library.play("review", cwd: "/work/app")).to include("scope" => "global")
      expect(library.entries(library.stores(cwd: "/work/app"), kind: "play").map { |e| [e["name"], e["scope"], e["effective"]] })
        .to eq([["kickoff", "global", true], ["orchestrator", "builtin", true], ["review", "global", true], ["review", "builtin", false]])
    end

    it "refuses a prompt as usage, pointing at --prompt" do
      expect { library.play("prompt/kickoff", cwd: "/work/app") }
        .to raise_error(Workspace::UsageError, /--play takes a play.*--prompt "\$\(workspace library show prompt\/kickoff\)"/m)
    end

    it "refuses an agent or skill as usage, without the --prompt hint" do
      global.write("skill", "kickoff", "# Skill\n")

      expect { library.play("skill/kickoff", cwd: "/work/app") }.to raise_error(Workspace::UsageError) { |e|
        expect(e.message).to eq("--play takes a play, and 'skill/kickoff' is a skill.")
      }
    end

    it "fails an unknown play with unknown_library_entry" do
      expect { library.play("nope", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_library_entry")
        expect(e.details).to eq("ref" => "play/nope", "scopes" => ["project:app", "global", "builtin"])
      }
    end

    it "fails a play whose link target is gone with library_source_missing" do
      global.link("play", "gone", File.join(@dir, "evicted.md"))

      expect { library.play("gone", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("library_source_missing")
        expect(e.details).to eq("ref" => "play/gone", "path" => global.path_for("play", "gone"))
      }
    end

    it "fails a play that exists but can not be read" do
      global.write("play", "locked", "secret\n")
      File.chmod(0o000, global.path_for("play", "locked"))
      skip "running as root reads anything" if File.readable?(global.path_for("play", "locked"))

      expect { library.play("locked", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("library_source_missing") }
    end

    it "points the agent at the path, then adds the prompt text after a blank line" do
      play = {"path" => "/lib/play/kickoff.md"}

      expect(library.play_prompt(play, nil)).to eq("Read \"/lib/play/kickoff.md\" and follow it.")
      expect(library.play_prompt(play, "Start at CLI27.")).to eq("Read \"/lib/play/kickoff.md\" and follow it.\n\nStart at CLI27.")
    end

    it "puts the play line first, then the packs, then the prompt" do
      play = {"path" => "/lib/play/kickoff.md"}
      expect(library.play_prompt(play, "Start at CLI27.", packs: "## From pack notes (built-in)\n\nNotes.\n"))
        .to eq("Read \"/lib/play/kickoff.md\" and follow it.\n\n## From pack notes (built-in)\n\nNotes.\n\nStart at CLI27.")
      expect(library.play_prompt(nil, nil, packs: "## Pack\n")).to eq("## Pack")
      expect(library.play_prompt(nil, "Go.", packs: "## Pack\n")).to eq("## Pack\n\nGo.")
      expect(library.play_prompt(nil, "  ")).to be_nil
    end

    it "sends one line per play, in order, as one block before the packs and the prompt" do
      plays = [{"path" => "/lib/play/a.md"}, {"path" => "/lib/play/b.md"}]

      expect(library.play_prompt(plays, nil)).to eq("Read \"/lib/play/a.md\" and follow it.\nRead \"/lib/play/b.md\" and follow it.")
      expect(library.play_prompt(plays, "Go.", packs: "## Pack\n")).to eq("Read \"/lib/play/a.md\" and follow it.\nRead \"/lib/play/b.md\" and follow it.\n\n## Pack\n\nGo.")
      expect(library.play_prompt([], nil)).to be_nil
    end

    it "binds several plays with the first as id and instructions" do
      plays = [{"ref" => "play/a", "path" => "/lib/play/a.md"}, {"ref" => "play/b", "path" => "/lib/play/b.md"}]

      expect(library.play_binding(plays)).to eq("kind" => "play", "id" => "play/a", "instructions" => "/lib/play/a.md",
        "plays" => [{"id" => "play/a", "instructions" => "/lib/play/a.md"}, {"id" => "play/b", "instructions" => "/lib/play/b.md"}])
    end

    describe ".split_plays" do
      it "splits commas and repeats, strips whitespace, drops empty items and repeats, keeping first-seen order" do
        expect(described_class.split_plays(["a, b", " c ,,", "b", "a,d", ""])).to eq(%w[a b c d])
        expect(described_class.split_plays(nil)).to eq([])
      end

      it "refuses a value that names no play" do
        ["", ",", " , "].each do |value|
          expect { described_class.split_plays([value]) }.to raise_error(Workspace::UsageError, "--play needs at least one play name")
        end
      end

      it "refuses more plays than a binding can list" do
        expect { described_class.check_play_count!(Array.new(21) { |i| "p#{i}" }) }.to raise_error(Workspace::UsageError, /at most 20 plays, not 21/)
        expect { described_class.check_play_count!(Array.new(20) { |i| "p#{i}" }) }.not_to raise_error
      end
    end

    it "binds the pane a play was sent to by the play ref, with its path as the instructions" do
      play = {"ref" => "play/kickoff", "scope" => "global", "path" => "/lib/play/kickoff.md", "sha256" => "abc"}

      listed = [{"id" => "play/kickoff", "instructions" => "/lib/play/kickoff.md"}]
      expect(library.play_binding(play)).to eq("kind" => "play", "id" => "play/kickoff", "instructions" => "/lib/play/kickoff.md", "plays" => listed)
      expect(library.play_binding(play, packs: %w[notes])).to eq("kind" => "play", "id" => "play/kickoff", "instructions" => "/lib/play/kickoff.md", "plays" => listed, "packs" => %w[notes])
      expect(library.packs_binding(%w[notes handoff])).to eq("kind" => "play", "id" => "play/notes", "packs" => %w[notes handoff], "keep_existing" => true)
    end
  end

  describe "a bare name beside a built-in entry" do
    before do
      resolve_cwd_to("app")
      library.builtin_store.write("play", "review", "Built-in review.\n")
    end

    it "prefers a project or global entry of another kind to the built-in one" do
      library.global_store.write("prompt", "review", "Review this.\n")
      stores = library.stores(cwd: "/work/app")

      expect(library.resolve("review", stores)).to include("ref" => "prompt/review", "scope" => "global")
      expect(library.resolve("play/review", stores)).to include("ref" => "play/review", "scope" => "builtin")
    end

    it "resolves to the built-in entry when no other scope has the name" do
      expect(library.resolve("review", library.stores(cwd: "/work/app"))).to include("ref" => "play/review", "scope" => "builtin")
    end

    it "is still ambiguous between two kinds of the user's own, naming only those" do
      library.global_store.write("prompt", "review", "Review this.\n")
      library.project_store("app").write("agent", "review", "You review.\n")

      expect { library.resolve("review", library.stores(cwd: "/work/app")) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("ambiguous_library_entry")
        expect(e.details["candidates"]).to eq(%w[agent/review prompt/review])
      }
    end
  end

  describe "#pack" do
    let(:global) { library.global_store }
    let(:project) { library.project_store("app") }
    let(:builtin) { library.builtin_store }

    before do
      resolve_cwd_to("app")
      builtin.write("play", "review", "Built-in review.\n")
      global.write("play", "review", "My own review.\n")
      global.write("play", "house-rules", "Global rules.\n")
      global.write("prompt", "kickoff", "Go.\n")
    end

    it "uses the built-in pack even when a project or global play has its name" do
      project.write("play", "review", "The project's review.\n")

      pack, body = library.pack("review", cwd: "/work/app")

      expect(pack).to eq("ref" => "play/review", "scope" => "builtin", "project" => nil,
        "path" => builtin.path_for("play", "review"), "sha256" => Digest::SHA256.hexdigest("Built-in review.\n"))
      expect(body).to eq("Built-in review.\n")
      expect(library.play("review", cwd: "/work/app")).to include("scope" => "project")
    end

    it "takes any other play as a pack, project before global" do
      expect(library.pack("play/house-rules", cwd: "/work/app").first).to include("scope" => "global", "project" => nil)

      project.write("play", "house-rules", "Project rules.\n")

      pack, body = library.pack("house-rules", cwd: "/work/app")
      expect(pack).to include("scope" => "project", "project" => "app", "path" => project.path_for("play", "house-rules"))
      expect(body).to eq("Project rules.\n")
      expect(library.pack("house-rules", cwd: nil).first).to include("scope" => "global")
    end

    it "refuses another kind as usage, naming --pack and without the --prompt hint" do
      expect { library.pack("prompt/kickoff", cwd: "/work/app") }.to raise_error(Workspace::UsageError) { |e|
        expect(e.message).to eq("--pack takes a play, and 'prompt/kickoff' is a prompt.")
      }
    end

    it "fails an unknown pack with unknown_library_entry, naming the scopes in the order searched" do
      expect { library.pack("nope", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_library_entry")
        expect(e.details).to eq("ref" => "play/nope", "scopes" => ["builtin", "project:app", "global"])
      }
    end

    it "fails a pack whose link target is gone with library_source_missing" do
      global.link("play", "gone", File.join(@dir, "evicted.md"))

      expect { library.pack("gone", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("library_source_missing")
        expect(e.details).to eq("ref" => "play/gone", "path" => global.path_for("play", "gone"))
      }
    end
  end

  describe "#copyable" do
    let(:global) { library.global_store }
    let(:project) { library.project_store("app") }

    before do
      resolve_cwd_to("app")
      global.write("agent", "reviewer", "global\n")
      global.write("skill", "tests", "# Tests\n")
      global.write("play", "tests", "# A play\n")
    end

    it "resolves a bare name in the flag's kind, project before global" do
      project.write("agent", "reviewer", "project\n")

      expect(library.copyable("agent", "reviewer", cwd: "/work/app")).to eq("ref" => "agent/reviewer", "kind" => "agent",
        "name" => "reviewer", "scope" => "project", "path" => project.path_for("agent", "reviewer"))
      expect(library.copyable("skill", "tests", cwd: "/work/app")).to include("ref" => "skill/tests",
        "path" => global.path_for("skill", "tests"))
      expect(library.copyable("skill", "skill/tests", cwd: nil)).to include("scope" => "global")
    end

    it "refuses an entry of another kind as usage" do
      expect { library.copyable("agent", "play/tests", cwd: "/work/app") }
        .to raise_error(Workspace::UsageError, /--agent takes an agent, and 'play\/tests' is a play/)
      expect { library.copyable("play", "tests", cwd: "/work/app") }.to raise_error(ArgumentError)
    end

    it "fails an unknown name with unknown_library_entry" do
      expect { library.copyable("skill", "nope", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_library_entry")
        expect(e.details).to eq("ref" => "skill/nope", "scopes" => ["project:app", "global"])
      }
    end

    it "never copies from the built-in store, which holds plays only" do
      library.builtin_store.write("agent", "shipped", "built-in\n")

      expect { library.copyable("agent", "shipped", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_library_entry")
        expect(e.details["scopes"]).to eq(["project:app", "global"])
      }
    end

    it "fails an entry whose link target is gone with library_source_missing" do
      global.link("skill", "gone", File.join(@dir, "evicted"))

      expect { library.copyable("skill", "gone", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("library_source_missing")
        expect(e.details).to eq("ref" => "skill/gone", "path" => global.path_for("skill", "gone"))
      }
    end
  end

  describe "#recipe" do
    before { resolve_cwd_to("app") }

    it "reads a recipe, the project one hiding the global one" do
      library.global_store.write("recipe", "pass", "packs: [review]\n")
      library.project_store("app").write("recipe", "pass", "plays: [kickoff]\n")

      found = library.recipe("pass", cwd: "/work/app")

      expect(found).to include("ref" => "recipe/pass", "scope" => "project", "fields" => {"plays" => ["kickoff"]})
    end

    it "accepts the recipe/ prefix and refuses another kind" do
      library.global_store.write("recipe", "pass", "packs: [review]\n")

      expect(library.recipe("recipe/pass", cwd: "/work/app")["fields"]).to eq("packs" => ["review"])
      expect { library.recipe("play/pass", cwd: "/work/app") }.to raise_error(Workspace::UsageError, /takes a recipe/)
    end

    it "fails an unknown recipe, an unreadable one and an invalid one with their codes" do
      expect { library.recipe("nope", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_library_entry") }

      library.global_store.link("recipe", "gone", File.join(@dir, "missing.md"))
      expect { library.recipe("gone", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("library_source_missing") }

      library.global_store.write("recipe", "bad", "bogus: 1\n")
      expect { library.recipe("bad", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_recipe") }
    end
  end

  describe "#spine_template" do
    let(:global) { library.global_store }
    let(:project) { library.project_store("app") }

    before do
      resolve_cwd_to("app")
      FileUtils.mkdir_p(File.join(@dir, "builtin/spine/default"))
      File.write(File.join(@dir, "builtin/spine/default/10-research.md"), "b\n")
    end

    def folder(store, name)
      FileUtils.mkdir_p(File.join(store.dir, "spine", name))
      File.write(File.join(store.dir, "spine", name, "10-a.md"), "x\n")
    end

    it "finds the built-in default" do
      expect(library.spine_template("default", cwd: "/work/app")).to include("ref" => "spine/default", "scope" => "builtin", "files" => ["10-research.md"])
    end

    it "layers project over global over built-in" do
      folder(global, "default")
      folder(global, "team")
      expect(library.spine_template("default", cwd: "/work/app")["scope"]).to eq("global")

      folder(project, "team")
      expect(library.spine_template("team", cwd: "/work/app")["scope"]).to eq("project")
    end

    it "does not see a project template from outside the project" do
      folder(project, "mine")
      expect { library.spine_template("mine", cwd: nil) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_template") }
    end

    it "answers unknown_template with the scopes searched, also for a bad name, and ignores other kinds" do
      global.write("play", "other", "# P\n")

      expect { library.spine_template("other", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_template")
        expect(e.details).to eq("template" => "other", "kind" => "spine", "scopes" => ["project:app", "global", "builtin"])
      }
      expect { library.spine_template("Bad Name", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_template") }
    end

    it "reports an unreadable link as library_source_missing" do
      FileUtils.mkdir_p(File.join(global.dir, "spine"))
      File.symlink(File.join(@dir, "gone"), global.path_for("spine", "dead"))

      expect { library.spine_template("dead", cwd: "/work/app") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("library_source_missing") }
    end
  end

  describe "#tmuxinator_template" do
    let(:tmuxinator_dir) { File.join(@dir, "tmuxinator") }
    let(:template_config) { instance_double(Workspace::TmuxinatorTemplateConfig) }
    let(:chosen) { {project: {"name" => "default", "source" => "default"}, worktree: {"name" => "default", "source" => "default"}} }
    subject(:library) { described_class.new(config: config, lineage: lineage, project_config: project_config, template_config: template_config) }

    before do
      allow(config).to receive(:tmuxinator_dir).and_return(tmuxinator_dir)
      allow(template_config).to receive(:name) { |kind, **| chosen.fetch(kind) }
      set(File.join(@dir, "builtin"), "default")
    end

    def set(store_dir, name)
      dir = File.join(store_dir, "template", name)
      FileUtils.mkdir_p(dir)
      %w[project worktree].each { |kind| File.write(File.join(dir, "#{kind}.yml"), "#{name} #{kind}\n") }
      dir
    end

    def pick(name, source: "global", kinds: %i[project worktree])
      kinds.each { |kind| chosen[kind] = {"name" => name, "source" => source} }
    end

    def install(kind, text)
      FileUtils.mkdir_p(tmuxinator_dir)
      File.write(Workspace::LegacyTmuxinatorTemplates.path(kind, tmuxinator_dir), text)
    end

    def shipped(kind) = File.read(File.join(PROJECT_ROOT, "lib", "library", "template", "default", "#{kind}.yml"))

    it "answers the built-in default's file for each kind" do
      expect(library.tmuxinator_template(:project, workspace: "app")).to eq(
        "ref" => "template/default", "name" => "default", "scope" => "builtin", "source" => "default",
        "path" => File.join(@dir, "builtin", "template", "default", "project.yml")
      )
      expect(library.tmuxinator_template(:worktree, workspace: "app.worktree-x")["path"]).to end_with("default/worktree.yml")
    end

    it "layers the workspace's project over global over built-in" do
      pick("team")
      set(File.join(@dir, "builtin"), "team")
      expect(library.tmuxinator_template(:project, workspace: "app")["scope"]).to eq("builtin")

      set(File.join(@dir, "library", "global"), "team")
      expect(library.tmuxinator_template(:project, workspace: "app")["scope"]).to eq("global")

      set(File.join(@dir, "library", "projects", "app"), "team")
      expect(library.tmuxinator_template(:worktree, workspace: "app.worktree-x")).to include("scope" => "project", "source" => "global")
      expect(library.tmuxinator_template(:project, workspace: "unknown")["scope"]).to eq("global")
    end

    it "raises unknown_template with details.kind tmuxinator for a name no set has" do
      pick("gone", source: "project")

      expect { library.tmuxinator_template(:project, workspace: "app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_template")
        expect(e.details).to eq("template" => "gone", "kind" => "tmuxinator", "scopes" => ["project:app", "global", "builtin"], "source" => "project")
      }
    end

    it "raises library_source_missing for a set without the kind's file" do
      pick("half")
      dir = set(File.join(@dir, "library", "global"), "half")
      File.delete(File.join(dir, "worktree.yml"))

      expect(library.tmuxinator_template(:project, workspace: "app")["name"]).to eq("half")
      expect { library.tmuxinator_template(:worktree, workspace: "app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("library_source_missing")
        expect(e.details).to eq("ref" => "template/half/worktree.yml", "path" => File.join(dir, "worktree.yml"))
        expect(e.message).to include(File.join(dir, "worktree.yml"))
      }
    end

    describe "the legacy fallback" do
      def fresh = described_class.new(config: config, lineage: lineage, project_config: project_config, template_config: template_config)

      it "renders from an edited installed copy while no key is set" do
        install(:project, shipped(:project) + "# mine\n")

        expect(fresh.tmuxinator_template(:project, workspace: "app")).to eq(
          "ref" => "legacy", "name" => "legacy", "scope" => "legacy", "source" => "legacy",
          "path" => File.join(tmuxinator_dir, "workspace.project-template.yml")
        )
      end

      it "is off for a stock copy of today's version or an older one" do
        install(:project, shipped(:project))
        install(:worktree, File.read(File.join(PROJECT_ROOT, "spec", "fixtures", "legacy_templates", "worktree.yml")))

        expect(fresh.tmuxinator_template(:project, workspace: "app")["name"]).to eq("default")
        expect(fresh.tmuxinator_template(:worktree, workspace: "app")["name"]).to eq("default")
      end

      it "is off with no installed copies" do
        expect(fresh.tmuxinator_template(:project, workspace: "app")["name"]).to eq("default")
      end

      it "is off once a key names a set, at any layer" do
        install(:project, "edited\n")
        pick("default", source: "worktree")

        expect(fresh.tmuxinator_template(:project, workspace: "app")).to include("name" => "default", "scope" => "builtin")
      end

      it "is decided per kind" do
        install(:project, shipped(:project))
        install(:worktree, "edited\n")

        library = fresh
        expect(library.tmuxinator_template(:project, workspace: "app")["name"]).to eq("default")
        expect(library.tmuxinator_template(:worktree, workspace: "app")["name"]).to eq("legacy")
      end

      it "reads each copy once per instance" do
        install(:worktree, "edited\n")
        library = fresh
        library.tmuxinator_template(:worktree, workspace: "app")
        File.write(Workspace::LegacyTmuxinatorTemplates.path(:worktree, tmuxinator_dir), shipped(:worktree))

        expect(library.tmuxinator_template(:worktree, workspace: "app")["name"]).to eq("legacy")
        expect(fresh.tmuxinator_template(:worktree, workspace: "app")["name"]).to eq("default")
      end
    end
  end
end
