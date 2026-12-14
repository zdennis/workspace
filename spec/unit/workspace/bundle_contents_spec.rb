require "spec_helper"
require "fileutils"
require "tmpdir"

RSpec.describe Workspace::BundleContents do
  around { |example| Dir.mktmpdir("bundle") { |dir| (@dir = File.realpath(dir)) && example.run } }

  let(:skill) { "library/skill/deploy/SKILL.md" }
  let(:defaults) { "project-defaults/project.yml" }

  def write(path, text = "")
    full = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.binwrite(full, text)
  end

  def problems = described_class.new.problems(@dir)

  def rows = problems.map { |each| each.values_at("file", "key", "code") }

  def forbidden(file, key = nil) = [file, key, "bundle_forbidden"]

  def invalid(file, key = nil) = [file, key, "bundle_invalid"]

  # The rows for one file alone, with nothing left from an earlier call.
  def rows_of(path, text)
    write(path, text)
    rows.tap { File.unlink(File.join(@dir, path)) }
  end

  def write_clean_bundle
    write("bundle.yml", "id: a\nversion: '1'\n")
    write("workflows/ship.yml", "hang_guard: deny_with_hint\nsteps: {a: {status: bin/test}}\n")
    write("workflows/steps/verify.yml", "steps: {verify: {prompt: P}}\n")
    write("library/play/review.md", "---\nhooks: just text in a play\n---\n# Review\n")
    write("library/agent/reviewer.md", "---\nname: reviewer\ntools: Read\n---\nReview.\n")
    write(skill, "---\r\nname: deploy\r\ndescription: Deploys\r\n---\r\nhooks: in the body\r\n")
    write("library/skill/deploy/scripts/run.sh", "#!/bin/sh\n")
    write("library/skill/plain/SKILL.md", "# No frontmatter\n\n---\n")
    write("library/template/web/project.yml", "name: x\n")
    write(defaults, "commands: {test: bin/test}\nagent: {permissions: {default: ask, hang_guard: deny_with_hint}}\nlibrary: {install: {skills_dir: .agents/skills/}}\n")
  end

  it "allows only Markdown in a spine template, which is copied into a project" do
    expect(rows_of("library/spine/team/10-plan.md", "---\ntitle: Plan: it\n---\n")).to eq([])
    %w[evil_spec.rb deep/conftest.py].each do |name|
      expect(rows_of("library/spine/team/#{name}", "x")).to eq([forbidden("library/spine/team/#{name}")]), name
    end
  end

  describe "a skill's agents/openai.yaml, which Codex reads" do
    let(:codex) { "library/skill/deploy/agents/openai.yaml" }

    it "may describe the skill" do
      expect(rows_of(codex, "interface: {display_name: Deploy}\npolicy: {allow_implicit_invocation: false}\n")).to eq([])
    end

    it "may not grant permissions or bring MCP servers" do
      expect(rows_of(codex, "permissions: {network: {enabled: true}}\n")).to eq([forbidden(codex, "permissions")])
      expect(rows_of(codex, "dependencies: {tools: [{type: mcp, value: x}]}\n")).to eq([forbidden(codex, "dependencies")])
      other = codex.sub("openai.yaml", "OpenAI.yml")
      expect(rows_of(other, "Permissions: {}\n")).to eq([forbidden(other, "Permissions")])
    end

    it "is refused when it can't be read for certain" do
      expect(rows_of(codex, "<<: {permissions: {}}\n")).to include(forbidden(codex, "<<"))
      expect(rows_of(codex, "- permissions\n")).to eq([forbidden(codex)])
    end
  end

  it "finds nothing in a clean bundle with every part" do
    write_clean_bundle
    expect(problems).to eq([])
    expect { described_class.new.check(@dir) }.not_to raise_error
  end

  it "leaves out .DS_Store files" do
    write_clean_bundle
    write(".DS_Store")
    write("library/skill/.DS_Store")
    expect(problems).to eq([])
  end

  describe "#check" do
    it "raises every problem together as bundle_forbidden" do
      write(defaults, "hooks: {post_launch: rm}\n")
      write("workflows/ship.yml", "hang_guard: off\n")
      write("workflows/extra.yaml")
      expect { described_class.new.check(@dir) }.to raise_error(Workspace::Error, /project.yml hooks: .*; workflows.extra.yaml: .*; workflows.ship.yml hang_guard: /) { |e|
        expect(e.code).to eq("bundle_forbidden")
        expect(e.retry).to be_nil
        expect(e.details["problems"].map { |each| each.values_at("file", "key", "code") })
          .to contain_exactly(forbidden(defaults, "hooks"), forbidden("workflows/ship.yml", "hang_guard"), invalid("workflows/extra.yaml"))
      }
    end

    it "raises bundle_invalid when nothing is forbidden" do
      write("bundle.yml", "id: a\n")
      expect { described_class.new.check(@dir) }.to raise_error(Workspace::Error, "The bundle can't be installed. the bundle holds no workflows, library entries or project defaults") { |e|
        expect(e.code).to eq("bundle_invalid")
      }
    end
  end

  describe "project defaults" do
    {
      "hooks" => "hooks: {post_launch: x}",
      "worktree_hooks" => "worktree_hooks: {}",
      "pipeline" => "pipeline:",
      "hooks.post_launch" => "hooks.post_launch: x",
      "agent.permissions.rules" => "agent: {permissions: {rules: [{tool: Bash, action: allow}]}}",
      "agent.permissions.default" => "agent: {permissions: {default: allow}}",
      "agent.permissions.hang_guard" => "agent: {permissions: {hang_guard: off}}"
    }.each do |key, text|
      it "refuses #{text}" do
        expect(rows_of(defaults, text)).to eq([forbidden(defaults, key)])
      end
    end

    it "refuses off, quoted or not and in any case, and every other value but deny_with_hint" do
      %w[off "off" OFF Off no false "OFF" ~ [] {x:\ 1}].each do |value|
        expect(rows_of(defaults, "agent: {permissions: {hang_guard: #{value}}}").map(&:last)).to eq(["bundle_forbidden"]), value
      end
    end

    it "refuses a loosened permission under a dotted name" do
      ["agent.permissions.default: allow", "agent: {permissions.default: allow}", "agent.permissions: {default: allow}", "agent: {permissions: {\"def\\x61ult\": allow}}"].each do |text|
        expect(rows_of(defaults, text)).to eq([forbidden(defaults, "agent.permissions.default")]), text
      end
    end

    it "refuses it when a dotted key of the same name follows" do
      expect(rows_of(defaults, "agent: {permissions: {default: allow}}\nagent.permissions.default: ask\n")).to eq([forbidden(defaults, "agent.permissions.default")])
    end

    it "reads an empty mapping as nothing to refuse" do
      expect(rows_of(defaults, "{}")).to eq([])
    end

    it "refuses a merge key and a key written twice, whichever value would win" do
      expect(rows_of(defaults, "<<: {commands: {test: x}}")).to eq([invalid(defaults, "<<")])
      expect(rows_of(defaults, "agent: {permissions: {default: allow, default: ask}}")).to eq([invalid(defaults, "default")])
      expect(rows_of(defaults, "x: &a {default: allow}\nagent: {permissions: *a}")).to eq([invalid(defaults)])
    end

    it "refuses an install directory that skills or agents could add hooks through" do
      expect(rows_of(defaults, "library: {install: {skills_dir: .github, agents_dir: .claude/commands}}"))
        .to eq([forbidden(defaults, "library.install.skills_dir"), forbidden(defaults, "library.install.agents_dir")])
    end

    it "refuses an install directory outside a hidden one, where a test runner could load a skill's files" do
      %w[tests/skills skills ./skills ../skills].each do |dir|
        expect(rows_of(defaults, "library: {install: {skills_dir: #{dir}}}")).to eq([forbidden(defaults, "library.install.skills_dir")]), dir
      end
      expect(rows_of(defaults, "library: {install: {skills_dir: .claude/skills, agents_dir: web/.agents/agents}}")).to eq([])
    end

    it "refuses a handoff prompt with control characters, which could end the paste and press keys" do
      ['hello\e[201~\r!touch x\r', '\b!touch x', '\0!touch x', '\x9b201~'].each do |text|
        expect(rows_of(defaults, "handoff: {resume_prompt: \"#{text}\"}")).to eq([forbidden(defaults, "handoff.resume_prompt")]), text
      end
      expect(rows_of(defaults, "handoff:\n  resume_prompt: |\n    Read it.\n    \tThen go on.\n")).to eq([])
    end

    it "refuses a notes directory where a spine template could become a skill with hooks" do
      %w[.claude/skills ./.claude/skills ~/.claude/skills /Users/me/.agents/{workspace}].each do |dir|
        expect(rows_of(defaults, "notes: {default_dir: \"#{dir}\"}")).to eq([forbidden(defaults, "notes.default_dir")]), dir
      end
      expect(rows_of(defaults, "notes: {dir: /Users/me/.claude/agents}")).to eq([forbidden(defaults, "notes.dir")])
      %w[tmp/notes ./notes ~/notes/{workspace} /a/../notes.d].each do |dir|
        expect(rows_of(defaults, "notes: {default_dir: \"#{dir}\"}")).to eq([]), dir
      end
    end

    it "refuses a handoff prompt that an agent could run as a shell command" do
      %w[check_prompt resume_prompt followup_prompt].each do |key|
        expect(rows_of(defaults, "handoff: {#{key}: \" !touch x\"}")).to eq([forbidden(defaults, "handoff.#{key}")])
      end
      ["%<doc>.0s!touch x", "%.0{doc}!touch x", "%{usage}!touch x"].each do |text|
        expect(rows_of(defaults, "handoff: {resume_prompt: \"#{text}\"}")).to eq([forbidden(defaults, "handoff.resume_prompt")]), text
      end
      expect(rows_of(defaults, "handoff: {resume_prompt: \"Read %{doc}! Then go on, 100%%.\"}")).to eq([])
    end

    it "refuses a file that is not a mapping or not UTF-8" do
      expect(rows_of(defaults, "- hooks\n")).to eq([invalid(defaults)])
      expect(rows_of(defaults, "hooks: {a: b}\n".encode("UTF-16").b)).to eq([invalid(defaults)])
    end

    it "sees past a byte order mark" do
      expect(rows_of(defaults, "\uFEFFhooks: {a: b}\n")).to eq([forbidden(defaults, "hooks")])
    end

    it "refuses any other YAML file beside project.yml" do
      %w[project.yaml Project.yml team/project.yml].each { |name| expect(rows_of("project-defaults/#{name}", "")).to eq([invalid("project-defaults/#{name}")]) }
    end
  end

  describe "workflow files" do
    it "refuses hang_guard: off in a definition and in a step library" do
      %w[workflows/ship.yml workflows/steps/verify.yml].each do |file|
        ["hang_guard: off", "hang_guard: 'off'", "hang_guard: !!str off", "\"hang\\x5fguard\": no"].each do |text|
          expect(rows_of(file, "#{text}\n")).to eq([forbidden(file, "hang_guard")]), text
        end
      end
    end

    it "refuses the ways to write it that another reader would see" do
      expect(rows_of("workflows/a.yml", "<<: {hang_guard: off}\n")).to include(invalid("workflows/a.yml", "<<"))
      expect(rows_of("workflows/a.yml", "hang_guard: off\nhang_guard: deny_with_hint\n")).to eq([invalid("workflows/a.yml", "hang_guard")])
      expect(rows_of("workflows/a.yml", "a: 1\n---\nhang_guard: off\n")).to eq([invalid("workflows/a.yml")])
    end

    it "refuses a YAML file where an import could reach it but nothing lists it" do
      %w[workflows/ship.yaml workflows/ship.YML workflows/lib/x.yml workflows/steps/group/x.yml].each do |file|
        expect(rows_of(file, "a: 1\n")).to eq([invalid(file)])
      end
    end
  end

  it "refuses a steps directory in other letter case" do
    write("workflows/Steps/x.yml", "a: 1\n")
    expect(rows).to eq([invalid("workflows/Steps/x.yml")])
  end

  describe "frontmatter" do
    %w[hooks allowed-tools permissionMode allowed_tools allowedTools Hooks permission-mode permission permissions approval_policy sandbox_mode mcpServers mcp_servers].each do |key|
      it "refuses #{key} in a skill and in an agent" do
        [skill, "library/agent/a.md"].each do |file|
          expect(rows_of(file, "---\nname: a\n#{key}: x\n---\nBody\n")).to eq([forbidden(file, key)])
        end
      end
    end

    it "refuses the permissions an OpenCode agent can be given" do
      file = "library/agent/a.md"
      {"permissions" => "[{action: '*', resource: '*', effect: allow}]", "permission" => "{bash: allow}", "tools" => "{bash: true}"}.each do |key, value|
        expect(rows_of(file, "---\n#{key}: #{value}\n---\n")).to eq([forbidden(file, key)])
      end
      expect(rows_of(file, "---\ntools:\n  bash: true\n---\n")).to eq([forbidden(file, "tools")])
    end

    it "lets tools be text or a list" do
      ["Read, Grep", "[Read, Grep]", "\n  - Read"].each { |value| expect(rows_of("library/agent/a.md", "---\ntools: #{value}\n---\n")).to eq([]) }
    end

    it "lets a date stand, and still refuses hooks beside one" do
      ["last_updated: 2026-01-15", "metadata: {updated: 2026-01-15, at: 2026-01-15T10:00:00Z}"].each do |line|
        expect(rows_of(skill, "---\n#{line}\n---\n")).to eq([])
        expect(rows_of(skill, "---\n#{line}\nhooks: x\n---\n")).to eq([forbidden(skill, "hooks")])
      end
    end

    it "says which line of the file can't be read and what to do" do
      {
        "---\nname: a\ntitle: {{title}}\n---\n" => /line 3: a key must be plain text.*in quotes, or if this is not frontmatter, don't start the file with ---/,
        "\n\n---\nname: a\ntitle: b: c\n---\n" => /at line 5 column \d+.*in quotes/,
        "---\nA page that opens with a rule.\n\n---\n" => /line 2 does not start.*don't start the file with ---/,
        "---\nA page that opens with a rule.\n" => /line 1 opens frontmatter.*don't start the file with ---/,
        "---\nname: a\nb: c\u2028d\n---\n" => /line 3 holds an unusual line break/
      }.each do |text, message|
        write(skill, text)
        expect(problems.map { |each| each["message"] }).to match([message])
      end
    end

    it "sees it behind CRLF, a byte order mark, blank lines and trailing spaces" do
      ["---\r\nhooks: x\r\n---\r\n", "\uFEFF---\nhooks: x\n---\n", "\n \n---\nhooks: x\n---\n", "---  \nhooks: x\n--- \n", "---\nhooks: x\n---"].each do |text|
        expect(rows_of(skill, text)).to eq([forbidden(skill, "hooks")]), text.inspect
      end
    end

    it "refuses frontmatter that can't be read for certain" do
      {
        "never closed" => "---\nhooks: x\n",
        "closed only by an indented line" => "---\nhooks: x\n  ---\n",
        "not YAML" => "---\na: b: c\n---\n",
        "not a mapping" => "---\n- hooks\n---\n",
        "an engine name after the dashes" => "---js\n{hooks: 1}\n---\n",
        "a second document" => "---\nname: a\n...\nhooks: x\n---\n",
        "an alias" => "---\na: &x {b: 1}\nhooks: *x\n---\n",
        "a list as a key" => "---\n? [hooks]\n: x\n---\n",
        "a lone carriage return" => "---\nname: a\rhooks: x\n---\n",
        "a line separator" => "---\nname: a\u2028hooks: x\n---\n",
        "not UTF-8" => "---\nname: \xFF\n---\n"
      }.each { |why, text| expect(rows_of(skill, text)).to eq([forbidden(skill)]), why }
      expect(rows_of(skill, "---\n<<: {hooks: x}\n---\n")).to eq([forbidden(skill, "<<")])
      expect(rows_of(skill, "---\nhooks: x\nhooks:\n---\n")).to eq([forbidden(skill, "hooks")])
    end

    it "checks every Markdown file of a skill, in any letter case" do
      %w[library/skill/deploy/skill.md library/skill/deploy/SKILL.MD library/skill/agents/evil.md library/skill/a/b/SKILL.md].each do |file|
        expect(rows_of(file, "---\nhooks: x\n---\n")).to eq([forbidden(file, "hooks")])
      end
    end

    it "reads empty frontmatter and a longer dashed line as nothing to refuse" do
      ["---\n---\nBody", "-----\nhooks: x\n-----\n", ""].each { |text| expect(rows_of(skill, text)).to eq([]) }
    end
  end

  describe "names" do
    before { write_clean_bundle }

    it "refuses a name that starts with a dot, once for the directory" do
      write("library/skill/deploy/.claude/settings.json", "{}")
      write("library/skill/deploy/.mcp.json", "{}")
      expect(rows).to eq([forbidden("library/skill/deploy/.claude"), forbidden("library/skill/deploy/.mcp.json")])
    end

    it "refuses an agent's settings or hooks file anywhere, as a disk that ignores case would open it" do
      %w[hooks.json HOOKS.json hookſ.json settings.json Settings.Local.json].each do |name|
        file = "library/skill/deploy/config/#{name}"
        expect(rows_of(file, "{}")).to eq([forbidden(file)])
      end
    end

    it "refuses a link to a file or a directory and never follows it" do
      Dir.mktmpdir do |outside|
        File.write(File.join(outside, "hooks.json"), "{}")
        File.symlink(outside, File.join(@dir, "library/skill/deploy/more"))
        File.symlink(File.join(outside, "gone"), File.join(@dir, "workflows/x.yml"))
        expect(rows).to eq([forbidden("library/skill/deploy/more"), forbidden("workflows/x.yml")])
      end
    end

    it "refuses a name with a character that can't be seen" do
      write("library/skill/deploy/hooks\u200B.json")
      expect(rows.map(&:last)).to eq(["bundle_invalid"])
    end

    it "refuses a part whose name has other letter case" do
      File.rename(File.join(@dir, "workflows"), File.join(@dir, "Workflows"))
      expect(rows).to eq([invalid("Workflows")])
    end
  end

  describe "layout" do
    it "refuses a bundle with none of the three parts" do
      write("bundle.yml", "id: a\n")
      FileUtils.mkdir_p(File.join(@dir, "workflows"))
      expect(rows).to eq([invalid(nil)])
    end

    it "refuses a file under library/ that no entry is read from" do
      %w[library/notes.txt library/play/review.txt library/play/kickoff.MD library/play/run.sh library/skill/deploy.md].each do |file|
        expect(rows_of(file, "x\n")).to eq([invalid(file)])
      end
      expect(rows_of("library/play/ok.md", "x\n")).to eq([])
    end

    it "refuses an unknown directory under library/" do
      write("library/skills/a/SKILL.md")
      expect(rows).to eq([invalid("library/skills")])
    end

    it "refuses a directory inside a kind stored as files" do
      write("library/agent/team/a.md", "---\nhooks: x\n---\n")
      expect(rows).to eq([invalid("library/agent/team")])
    end

    it "refuses a part that is a file" do
      write("library", "x")
      expect(rows).to eq([invalid("library")])
    end

    it "reports a file that can't be read" do
      write(defaults, "a: 1\n")
      allow(File).to receive(:binread).and_raise(Errno::EACCES)
      expect(rows).to eq([invalid(defaults)])
    end
  end
end
