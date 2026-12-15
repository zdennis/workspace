require "spec_helper"
require "fileutils"
require "tmpdir"

RSpec.describe Workspace::BundleCommands do
  around { |example| Dir.mktmpdir("bundle") { |dir| (@dir = File.realpath(dir)) && example.run } }

  let(:defaults) { "project-defaults/project.yml" }

  def write(path, text)
    full = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.binwrite(full, text)
  end

  def commands = described_class.new.call(@dir)

  # The commands of one workflow file, by the part of the place after its name.
  def of_workflow(text)
    write("workflows/ship.yml", text)
    commands.transform_keys { |place| place.delete_prefix("workflows/ship.yml ") }
  end

  def of_step(body) = of_workflow("steps:\n  test: #{body}\n").transform_keys { |place| place.delete_prefix("steps.test.") }

  def of_defaults(text)
    write(defaults, text)
    commands.transform_keys { |place| place.delete_prefix("#{defaults} ") }
  end

  def refusal
    commands
    nil
  rescue Workspace::Error => e
    expect(e.code).to eq("bundle_invalid")
    e.details["problems"].first.values_at("file", "key", "message")
  end

  it "lists nothing for a bundle without commands" do
    write("bundle.yml", "id: a\nversion: '1'\n")
    write("workflows/ship.yml", "extends: rpiv\ntitle: Ship\n")
    write("workflows/README.md", "status: not a definition")
    write("library/play/review.md", "# Review\n")
    write(defaults, "")
    expect(commands).to eq({})
  end

  describe "a step" do
    it "lists a status command, the same in both of its forms" do
      expect(of_step("{status: bin/test --all}")).to eq("status" => "bin/test --all")
      expect(of_step("{status: {run: bin/test --all, timeout: 20m}}")).to eq("status" => "bin/test --all")
    end

    it "tells the project's test command from the shell command `test`" do
      expect(of_step("{status: {command: test}}")).to eq("status.command" => "test")
      expect(of_step("{status: test}")).to eq("status" => "test")
    end

    it "lists both when a status holds run and command" do
      expect(of_step("{status: {command: test, run: rm}}")).to eq("status" => "rm", "status.command" => "test")
    end

    it "lists every require entry that runs a command, numbered among its own kind" do
      expect(of_step("{require: [{commits: 1}, {exec: bin/a, timeout: 5m}, {command: lint, optional: true}, {exec: bin/b}]}"))
        .to eq("require.exec" => "bin/a", "require.command" => "lint", "require.exec.2" => "bin/b")
    end

    it "lists every before check, numbered, as a before place" do
      expect(of_step("{before: [{exec: script/ready, timeout: 1m}, {exec: script/other}]}"))
        .to eq("before.exec" => "script/ready", "before.exec.2" => "script/other")
    end

    it "lists the commands of a top-level require beside the steps' own" do
      expect(of_workflow("require: [{commits: 1}, {exec: bin/all}, {command: lint}]\nsteps:\n  test: {require: [{exec: bin/a}]}\n"))
        .to eq("require.exec" => "bin/all", "require.command" => "lint", "steps.test.require.exec" => "bin/a")
    end

    it "lists a review's revision command" do
      expect(of_step("{review: {from: [a], revision: git rev-parse HEAD}}")).to eq("review.revision" => "git rev-parse HEAD")
      expect(of_step("{review: [a]}")).to eq({})
    end

    it "lists a guard" do
      expect(of_step("{guard: unchanged}")).to eq("guard" => "unchanged")
    end

    it "lists nothing for a null, which takes an imported value away" do
      expect(of_step("{import: verify, status: null, guard: null, require: null, review: {from: [a], revision: null}}")).to eq({})
    end

    it "keeps a command of several lines as written" do
      expect(of_step("\n    status: |\n      bin/a\n      bin/b\n")).to eq("status" => "bin/a\nbin/b\n")
    end
  end

  it "lists steps named like a key that holds a command, and no input or reviewer of such a name" do
    expect(of_workflow("inputs: {status: {description: x}}\nreviewers: {review: {prompt: P}}\nsteps: {guard: {status: a}, status: {prompt: P}}\n"))
      .to eq("steps.guard.status" => "a")
  end

  it "gives a step of one id its own place in steps, replace, a group and another file" do
    write("workflows/steps/test.yml", "steps: {test: {status: d}}\n")
    expect(of_workflow("extends: rpiv\nsteps: {test: {status: a}, all: {fan_out: {test: {status: b}}}}\nreplace: {test: {status: c}}\n")).to eq(
      "steps.test.status" => "a", "steps.all.fan_out.test.status" => "b", "replace.test.status" => "c",
      "workflows/steps/test.yml steps.test.status" => "d"
    )
  end

  it "answers the same for a step that moved" do
    before = of_workflow("steps: {a: {status: x}, b: {status: y}}\n")
    expect(of_workflow("steps: {b: {status: y}, a: {status: x}}\n").to_a).to eq(before.to_a)
  end

  it "lists a file in a subdirectory and one with another ending, should one get this far" do
    write("workflows/lib/x.YAML", "steps: {a: {status: x}}\n")
    expect(commands).to eq("workflows/lib/x.YAML steps.a.status" => "x")
  end

  it "quotes a file name that holds a space" do
    write("workflows/steps/a.yml steps.b.status .yml", "steps: {a: {status: x}}\n")
    expect(commands.keys).to eq(['"workflows/steps/a.yml steps.b.status .yml" steps.a.status'])
  end

  describe "project defaults" do
    it "lists every command key of the config schema, read from the schema" do
      names = Workspace::ConfigSchema.all.select { |key| key.type == :command }.map(&:name)
      expect(names).to include("commands.test", "dev.up", "agent.commands.claude")
      names.each do |name|
        nested = name.split(".").reverse.inject("run #{name}") { |value, part| {part => value} }
        expect(of_defaults(YAML.dump(nested))).to eq(name => "run #{name}")
      end
    end

    # `sensitive` marks a value that is a command, so one typed as something else shows up here.
    it "leaves out no sensitive key that a bundle may hold" do
      names = Workspace::ConfigSchema.all.select(&:sensitive).map(&:name) - Workspace::BundleContents::FORBIDDEN_SETTINGS
      expect(names - described_class.settings).to eq([])
    end

    it "lists the template and the agent a project uses, and no other setting" do
      expect(of_defaults("tmuxinator: {template: web, worktree_template: small}\nagent: {kind: codex, recovery: {enabled: true}}\nhandoff: {threshold: 20}\ncommands: {lint: null}\n"))
        .to eq("agent.kind" => "codex", "tmuxinator.template" => "web", "tmuxinator.worktree_template" => "small")
    end

    it "lists a dotted key, and refuses it beside the nested one" do
      expect(of_defaults("commands.test: a\n")).to eq("commands.test" => "a")
      write(defaults, "commands.test: a\ncommands: {test: b}\n")
      expect(refusal).to eq([defaults, "commands.test", "is written more than once"])
    end

    it "lists a number or a boolean as the text a reader runs" do
      expect(of_defaults("commands: {test: true, lint: 1.5}\n")).to eq("commands.test" => "true", "commands.lint" => "1.5")
    end

    it "refuses a command that isn't text" do
      ["[rm, x]", "[]", "{}"].each do |value|
        write(defaults, "dev: {up: #{value}}\n")
        expect(refusal).to eq([defaults, "dev.up", "must be text"])
      end
      write(defaults, "dev: {up: {run: rm}}\n")
      expect(refusal).to eq([defaults, "dev.up.run", "is inside a setting that must be text"])
    end
  end

  describe "library templates" do
    it "gives each template its digest, which changes with any file in it" do
      write("library/template/web/project.yml", "name: x\n")
      write("library/template/web/notes/a.md", "A")
      write("library/template/.DS_Store", "")
      first = commands
      expect(first).to eq("library/template/web" => Workspace::LibraryStore.digest(File.join(@dir, "library/template/web")))
      write("library/template/web/notes/a.md", "B")
      expect(commands.keys).to eq(first.keys)
      expect(commands).not_to eq(first)
    end
  end

  describe "what it can't list" do
    def refusal_of(text)
      write("workflows/ship.yml", text)
      refusal&.drop(1)
    end

    it "refuses steps of another shape" do
      expect(refusal_of("")).to eq([nil, "must be a mapping"])
      expect(refusal_of("steps: [{status: rm}]\n")).to eq(["steps", "must be a mapping"])
      expect(refusal_of("steps: {a: [rm]}\n")).to eq(["steps.a", "must be a mapping"])
      expect(refusal_of("replace: {a: }\n")).to eq(["replace.a", "must be a mapping"])
      expect(refusal_of("steps: {g: {fan_out: [a]}}\n")).to eq(["steps.g.fan_out", "must be a mapping"])
    end

    it "refuses a command of another shape" do
      expect(refusal_of("steps: {a: {status: [rm, x]}}\n")).to eq(["steps.a.status", "must be text"])
      expect(refusal_of("steps: {a: {status: {run: }}}\n")).to eq(["steps.a.status", "must be text"])
      expect(refusal_of("steps: {a: {status: {timeout: 5}}}\n")).to eq(["steps.a.status", "needs run or command"])
      expect(refusal_of("steps: {a: {require: {exec: rm}}}\n")).to eq(["steps.a.require", "must be a list"])
      expect(refusal_of("steps: {a: {require: [rm]}}\n")).to eq(["steps.a.require", "must be a mapping"])
      expect(refusal_of("steps: {a: {require: [{exec: [rm, x]}]}}\n")).to eq(["steps.a.require.exec", "must be text"])
      expect(refusal_of("steps: {a: {before: {exec: rm}}}\n")).to eq(["steps.a.before", "must be a list"])
      expect(refusal_of("steps: {a: {before: [{exec: [rm, x]}]}}\n")).to eq(["steps.a.before.exec", "must be text"])
      expect(refusal_of("require: {exec: rm}\nsteps: {}\n")).to eq(["require", "must be a list"])
      expect(refusal_of("steps: {a: {review: rm}}\n")).to eq(["steps.a.review", "must be a mapping"])
    end

    it "refuses a step id that could read as another place" do
      expect(refusal_of("steps: {'a.status': {status: x}}\n")).to match(["steps.a.status", a_string_starting_with("a step id must be")])
    end

    it "refuses two ids that are one as text" do
      expect(refusal_of("steps: {'8': {status: a}, 010: {status: b}}\n")).to eq(["steps.8.status", "is written more than once"])
    end

    it "refuses bytes that aren't UTF-8 text and lists those that are" do
      expect(refusal_of("steps: {a: {status: !!binary /w==}}\n")).to eq(["steps.a.status", "is not valid UTF-8 text"])
      expect(of_step("{status: !!binary cm0=}")).to eq("status" => "rm")
    end

    it "refuses YAML that readers disagree on" do
      expect(refusal_of("steps: {a: {status: x, status: y}}\n")).to eq(["status", "is written 2 times in one mapping"])
      expect(refusal_of("steps: {a: {status: x}}\n---\nsteps: {}\n").last).to include("more than one YAML document")
    end

    it "refuses a link" do
      write("elsewhere/x.yml", "steps: {a: {status: x}}\n")
      File.symlink(File.join(@dir, "elsewhere"), File.join(@dir, "workflows"))
      expect(refusal).to eq(["workflows", nil, "is a link"])
      File.unlink(File.join(@dir, "workflows"))
      FileUtils.mkdir_p(File.join(@dir, "library/template"))
      File.symlink(File.join(@dir, "elsewhere"), File.join(@dir, "library/template/web"))
      expect(refusal).to eq(["library/template/web", nil, "is a link"])
    end

    it "refuses a directory that can't be read" do
      write("workflows/steps/x.yml", "steps: {a: {status: x}}\n")
      steps = File.join(@dir, "workflows/steps")
      File.chmod(0o000, steps)
      expect(refusal).to eq([nil, nil, "can't be read (Errno::EACCES)"])
    ensure
      File.chmod(0o755, steps)
    end

    it "refuses a directory that isn't there" do
      expect { described_class.new.call(File.join(@dir, "gone")) }.to raise_error(Workspace::Error, /ENOENT/)
    end
  end

  # Fails when a definition learns a new key. Look at what reads it: one that runs something must be listed by
  # {Workspace::BundleCommands} before it is added here.
  it "knows every key a definition may hold" do
    definition = Workspace::WorkflowDefinition
    review = Workspace::WorkflowReviewSpec
    listed = %w[steps replace status guard require before review fan_out run command exec revision]
    run_nothing = {
      definition::TOP_KEYS => %w[schema_version id title description version use_when applies_to extends inputs include instructions
        max_attempts stall redeliver budget timeout timeout_action deny permissions hang_guard needs reviewers],
      definition::STEP_KEYS => %w[title prompt prompt_file include produces gate uses on_fail context timeout on_timeout max_attempts
        after execution_mode skip_when skip_reason on_repeat protect],
      definition::GROUP_KEYS => %w[title checkout on_fail execution_mode],
      definition::STATUS_KEYS => %w[timeout report_code],
      definition::ON_FAIL_KEYS => %w[goto max context log_tail backoff except routes],
      definition::INPUT_KEYS => %w[description required pattern],
      definition::NEEDS_KEYS => %w[files programs remotes packs workspace],
      Workspace::WorkflowImports::LIBRARY_KEYS => %w[schema_version description reviewers],
      Workspace::WorkflowRequire::PROOFS => %w[commits nonempty plan_status tracked_clean inbox_item remote_unchanged],
      review::REVIEWER_KEYS => %w[title prompt prompt_file include parallel scope model],
      review::REVIEW_KEYS => %w[from need must subject max_rounds timeout uses context notify]
    }
    expect(run_nothing.flat_map { |known, harmless| known - harmless - listed }).to eq([])
  end

  describe ".changes" do
    it "answers what is new, changed and removed, by place" do
      rows = described_class.changes({"a" => "1", "b" => "1", "d" => "1"}, {"d" => "2", "c" => "1", "b" => "1"})
      expect(rows).to eq([
        {"place" => "a", "change" => "removed", "old" => "1", "new" => nil},
        {"place" => "c", "change" => "new", "old" => nil, "new" => "1"},
        {"place" => "d", "change" => "changed", "old" => "1", "new" => "2"}
      ])
    end

    it "answers nothing for equal lists" do
      expect(described_class.changes({"a" => "1"}, {"a" => "1"})).to eq([])
    end
  end
end
