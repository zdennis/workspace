require "spec_helper"

RSpec.describe Workspace::ConfigSchema do
  let(:root) { PROJECT_ROOT }

  it "lists the settable keys in the order `config set` has always reported them" do
    expect(described_class.project_keys.map(&:name)).to eq(%w[dev.up dev.ready dev.stop_timeout dev.startup_timeout dev.ready_timeout dev.kill_grace dev.release_on_session_end dev.instructions locks.idle_grace locks.ps_timeout locks.reap_interval alerts.notify alerts.workflow alerts.idle_after agentd.poll_interval handoff.threshold handoff.check_prompt handoff.resume_prompt handoff.auto handoff.followup_interval handoff.followup_max handoff.followup_prompt commands.test commands.lint commands.test_files start.copy_files notes.dir notes.default_dir library.install.skills_dir library.install.agents_dir notes.instructions spine.template spine.auto tmuxinator.template tmuxinator.worktree_template plan.stall_seconds go.branch_namer.enabled go.branch_namer.timeout go.branch_namer.command agent.kind agent.recovery.enabled agent.claude.prompt_suggestion agent.permissions.default agent.permissions.hang_guard agent.permissions.hang_guard_max_denies agent.commands.claude agent.commands.codex agent.commands.opencode agent.commands.pi])
    expect(described_class.global_keys.map(&:name)).to eq(%w[library.install.user_skills_dir library.install.user_agents_dir project.defaults_dir statusline.command context.source context.pattern launch.headless agent.claude.trust_checkout launch.restore_window_position launch.window_width_percent focus.chain focus.detached_wait workflows.defaults.include workflows.sources library.sources workflows.default workflows.by_ref.jira workflows.by_ref.github_pr workflows.by_ref.github_issue workflows.by_ref.branch workflows.by_ref.prompt workflows.default_stall workflows.turn_failed_after workflows.turn_stuck_after workflows.turn_stuck workflows.permission_wait_limit workflows.downtime_after workflows.infra_retry.max workflows.recover.max_per_run workflows.archive.keep_runs workflows.archive.keep_evidence events.rotate_size event_log.compact_threshold codex.hooks.install tmuxinator.backups.keep tmuxinator.backups.max_age])
  end

  describe "Key#list?" do
    list_keys = %w[workflows.sources library.sources workflows.defaults.include commands.test_files start.copy_files]

    it "marks exactly the keys whose value is a list of entries" do
      expect(described_class::KEYS.select(&:list?).map(&:name)).to match_array(list_keys)
    end

    it "is false for a scalar key and for focus.chain" do
      expect(described_class.key("agent.kind").list?).to be(false)
      expect(described_class.key("focus.chain").list?).to be(false)
    end

    it "keeps every list key settable, parsing one entry to an Array" do
      samples = {"workflows.sources" => "~/workflows", "library.sources" => "~/library",
                 "workflows.defaults.include" => "binding", "commands.test_files" => "spec/**/*_spec.rb",
                 "start.copy_files" => ".env"}
      samples.each do |name, value|
        key = described_class.key(name)
        expect(key).to be_settable
        expect(key.parse(value)).to be_an(Array)
      end
    end
  end

  describe "agent.claude.trust_checkout" do
    it "is a global-only key that is on by default" do
      key = described_class.key("agent.claude.trust_checkout")

      expect(key.global?).to be(true)
      expect(key.overridable_in).to eq([:global])
      expect(key.default).to be(true)
    end
  end

  describe "agent.claude.prompt_suggestion" do
    let(:key) { described_class.key("agent.claude.prompt_suggestion") }

    it "is a layered boolean that defaults to false" do
      expect(key.global?).to be(false)
      expect(key.overridable_in).to eq(%i[global project worktree])
      expect(key.settable?).to be(true)
      expect(key.default).to be(false)
    end

    it "parses true and false, and refuses junk" do
      expect(%w[true false].map { |value| key.parser.call(value) }).to eq(%w[true false])
      expect { key.parser.call("yes") }.to raise_error(ArgumentError)
      expect { key.parser.call("1") }.to raise_error(ArgumentError)
    end
  end

  describe "workflows.default_stall" do
    let(:parse) { described_class.key("workflows.default_stall").parser }

    it "reads off in any case and a zero as nil, and a duration as seconds" do
      expect(%w[off OFF 0 0s].map { |v| parse.call(v) }).to eq([nil, nil, nil, nil])
      expect(parse.call("15m")).to eq(900)
      expect(parse.call(false)).to be_nil
    end

    it "refuses a negative or unreadable value" do
      expect { parse.call("-5") }.to raise_error(ArgumentError)
      expect { parse.call("soon") }.to raise_error(ArgumentError)
      expect { parse.call(true) }.to raise_error(ArgumentError)
    end
  end

  describe "workflows.turn_failed_after" do
    let(:parse) { described_class.key("workflows.turn_failed_after").parser }

    it "reads off and a zero as nil, and a duration as seconds, with a 30m default" do
      expect(described_class.key("workflows.turn_failed_after").default).to eq(1800)
      expect(%w[off 0].map { |v| parse.call(v) }).to eq([nil, nil])
      expect(parse.call("10m")).to eq(600)
      expect { parse.call("soon") }.to raise_error(ArgumentError)
    end
  end

  describe "workflows.turn_stuck_after" do
    let(:key) { described_class.key("workflows.turn_stuck_after") }

    it "reads off and a zero as nil, and a duration as seconds, with a 30m default" do
      expect(key.default).to eq(1800)
      expect(%w[off 0].map { |v| key.parser.call(v) }).to eq([nil, nil])
      expect(key.parser.call("10m")).to eq(600)
      expect { key.parser.call("soon") }.to raise_error(ArgumentError)
    end
  end

  describe "workflows.turn_stuck" do
    let(:key) { described_class.key("workflows.turn_stuck") }

    it "is a global choice of ask, the default, or interrupt" do
      expect([key.global?, key.overridable_in, key.default, key.choices]).to eq([true, [:global], "ask", %w[ask interrupt]])
      expect(%w[ask interrupt].map { |value| key.parser.call(value) }).to eq(%w[ask interrupt])
      expect { key.parser.call("press") }.to raise_error(ArgumentError, "must be one of ask, interrupt")
    end
  end

  describe "workflows.permission_wait_limit" do
    let(:key) { described_class.key("workflows.permission_wait_limit") }

    it "reads off and a zero as nil, and a duration as seconds, with a 1h default" do
      expect(key.default).to eq(3600)
      expect(%w[off 0].map { |v| key.parser.call(v) }).to eq([nil, nil])
      expect(key.parser.call("30m")).to eq(1800)
      expect { key.parser.call("soon") }.to raise_error(ArgumentError)
    end
  end

  describe "workflows.downtime_after" do
    let(:key) { described_class.key("workflows.downtime_after") }

    it "defaults to 120 seconds and reads a duration of 30s or more" do
      expect(key.default).to eq(120)
      expect(key.parser.call("5m")).to eq(300)
      expect(key.parser.call("30s")).to eq(30)
    end

    it "refuses under 30s, off, 0 and unreadable values" do
      %w[29s 0 off soon].each { |v| expect { key.parser.call(v) }.to raise_error(ArgumentError) }
      expect { key.parser.call(false) }.to raise_error(ArgumentError)
    end
  end

  describe "workflows.infra_retry.max" do
    let(:key) { described_class.key("workflows.infra_retry.max") }

    it "defaults to 2 and accepts 0 and larger integers" do
      expect(key.default).to eq(2)
      expect(key.parser.call("0")).to eq(0)
      expect(key.parser.call("5")).to eq(5)
    end

    it "refuses a negative number and non-numbers" do
      %w[-1 many 1.5].each { |v| expect { key.parser.call(v) }.to raise_error(ArgumentError) }
    end
  end

  describe "workflows.recover.max_per_run" do
    let(:key) { described_class.key("workflows.recover.max_per_run") }

    it "defaults to 2 and accepts 0 and larger integers" do
      expect(key.default).to eq(2)
      expect(key.parser.call("0")).to eq(0)
      expect(key.parser.call("5")).to eq(5)
    end

    it "refuses a negative number and non-numbers" do
      %w[-1 many 1.5].each { |v| expect { key.parser.call(v) }.to raise_error(ArgumentError) }
    end
  end

  describe "tmuxinator.template and tmuxinator.worktree_template" do
    %w[tmuxinator.template tmuxinator.worktree_template].each do |name|
      it "#{name} accepts a library name and refuses anything else" do
        parse = described_class.key(name).parser
        expect(parse.call("my-set2")).to eq("my-set2")
        ["Bad Name", "", "a_b", 5, nil].each { |bad| expect { parse.call(bad) }.to raise_error(ArgumentError, /tmuxinator template name/) }
      end
    end
  end

  describe "workflows.sources" do
    let(:parse) { described_class.key("workflows.sources").parser }

    it "accepts a URL, a shorthand and local paths, from a string or an Array" do
      expect(parse.call("https://github.com/o/r/tree/main/w, o/r/workflows\n/abs/dir, ~/dir")).to eq(%w[https://github.com/o/r/tree/main/w o/r/workflows /abs/dir ~/dir])
      expect(parse.call(["o/r/w"])).to eq(["o/r/w"])
    end

    it "drops empty entries" do
      expect(parse.call(" o/r/w ,, \n")).to eq(["o/r/w"])
      expect(parse.call("")).to eq([])
    end

    it "refuses a bare owner/repo and relative paths, naming the entry" do
      ["o/r", "sub", "./a/b/c", "../a/b/c", ".hidden/a/b", "~a/b/c", "o//r/w"].each do |bad|
        expect { parse.call("o/r/w, #{bad}") }.to raise_error(ArgumentError, /#{Regexp.escape(bad.inspect)}/)
      end
      expect { parse.call("sub/dir") }.to raise_error(ArgumentError, /"sub\/dir"/)
    end
  end

  describe "library.sources" do
    let(:key) { described_class.key("library.sources") }
    let(:parse) { key.parser }

    it "is a global-only key with no sources by default" do
      expect(key.global?).to be(true)
      expect(key.overridable_in).to eq([:global])
      expect(key.default).to eq([])
    end

    it "accepts a URL, a shorthand and local paths, from a string or an Array" do
      expect(parse.call("https://github.com/o/r/tree/main/w, o/r/entries\n/abs/dir, ~/dir")).to eq(%w[https://github.com/o/r/tree/main/w o/r/entries /abs/dir ~/dir])
      expect(parse.call(["o/r/w"])).to eq(["o/r/w"])
    end

    it "drops empty entries" do
      expect(parse.call(" o/r/w ,, \n")).to eq(["o/r/w"])
      expect(parse.call("")).to eq([])
    end

    it "refuses a bare owner/repo and relative paths, naming the entry and the library" do
      ["o/r", "sub", "./a/b/c", "../a/b/c", ".hidden/a/b", "~a/b/c", "o//r/w"].each do |bad|
        expect { parse.call("o/r/w, #{bad}") }.to raise_error(ArgumentError, /#{Regexp.escape(bad.inspect)}.*library source/)
      end
    end
  end

  it "has a workflows.by_ref key for each ref kind, and one for a prompt" do
    expect(Workspace::ConfigSchema::WORKFLOW_REF_KINDS - ["prompt"]).to eq(Workspace::WorkflowDefinition::REF_KINDS)
  end

  it "names the keys a running daemon only reads at startup" do
    expect(described_class.restart_required_names).to eq(%w[locks.ps_timeout locks.reap_interval alerts.notify alerts.idle_after agentd.poll_interval agent.recovery.enabled agent.commands.claude agent.commands.codex agent.commands.opencode agent.commands.pi events.rotate_size event_log.compact_threshold])
  end

  it "tells settable keys from keys that are only documented" do
    expect(described_class.settable?("dev.up")).to be true
    expect(described_class.settable?("hooks")).to be false
    expect(described_class.settable?("dev.bogus")).to be false
  end

  it "has a description for every key" do
    expect(described_class.all).to all(satisfy { |key| !key.doc.to_s.strip.empty? })
  end

  describe "agent.kind" do
    it "accepts a provider key and refuses anything else" do
      expect(described_class.parse("agent.kind", "codex")).to eq("codex")
      expect { described_class.parse("agent.kind", "emacs") }.to raise_error(ArgumentError, /must be one of claude, codex/)
    end
  end

  describe "notes.default_dir" do
    def parse(value) = described_class.parse("notes.default_dir", value)

    it "accepts an absolute path, ~/ and a relative path, unchanged, with placeholders" do
      expect(parse("/notes/{workspace}")).to eq("/notes/{workspace}")
      expect(parse("~/notes/{workspace}/{branch}")).to eq("~/notes/{workspace}/{branch}")
      expect(parse("tmp/my notes")).to eq("tmp/my notes")
      expect(parse("/a/../b")).to eq("/a/../b")
    end

    it "rejects a relative path with .., a bare or user ~, blank, padded or control-character values" do
      expect { parse("../x") }.to raise_error(ArgumentError, /"\.\."/)
      expect { parse("a/../x") }.to raise_error(ArgumentError, /"\.\."/)
      expect { parse("~") }.to raise_error(ArgumentError, /~\//)
      expect { parse("~bob/x") }.to raise_error(ArgumentError, /~\//)
      expect { parse("  ") }.to raise_error(ArgumentError, /blank/)
      expect { parse(" tmp") }.to raise_error(ArgumentError, /whitespace/)
      expect { parse("tmp\nx") }.to raise_error(ArgumentError, /control character/)
    end

    it "rejects an unbalanced brace and a value that names the worktree root, home or /" do
      expect { parse("/n/{workspace") }.to raise_error(ArgumentError, /unbalanced brace/)
      expect { parse("/n/workspace}") }.to raise_error(ArgumentError, /unbalanced brace/)
      %w[. ./ ~/ /].each { |value| expect { parse(value) }.to raise_error(ArgumentError, /not the worktree root/) }
    end

    it "rejects a placeholder other than {workspace} and {branch}" do
      expect { parse("/n/{project}") }.to raise_error(ArgumentError, /{project}.*{workspace}.*{branch}/)
    end
  end

  describe "commands.test_files" do
    def parse(value) = described_class.parse("commands.test_files", value)

    it "splits a whitespace-separated string into globs" do
      expect(parse("spec/**/*_spec.rb  test/*_test.rb")).to eq(%w[spec/**/*_spec.rb test/*_test.rb])
    end

    it "takes a YAML list" do
      expect(parse(["spec/**/*_spec.rb", "./test/*_test.rb"])).to eq(%w[spec/**/*_spec.rb test/*_test.rb])
    end

    it "refuses empty, absolute, escaping and non-string values" do
      ["", "  ", [], "/abs/*.rb", "~/x", "../x/*.rb", [1], ["a\u0001b"]].each do |bad|
        expect { parse(bad) }.to raise_error(ArgumentError)
      end
    end

    it "is a layered project key a worktree may override" do
      key = described_class.key("commands.test_files")
      expect([key.scope, key.resolve, key.overridable_in, key.sensitive]).to eq([:project, :layered, [:project, :worktree], false])
    end
  end

  describe "start.copy_files" do
    def parse(value) = described_class.parse("start.copy_files", value)

    it "accepts a comma-separated list of checkout-relative files, stripping spaces, a leading ./ and repeats" do
      expect(parse(".env")).to eq(%w[.env])
      expect(parse(".env, config/database.yml")).to eq(%w[.env config/database.yml])
      expect(parse("./.env")).to eq(%w[.env])
      expect(parse(".env,.env,config/database.yml")).to eq(%w[.env config/database.yml])
      expect(parse([".env", "config/database.yml"])).to eq(%w[.env config/database.yml])
    end

    it "rejects an empty list or an empty entry, naming the whole value" do
      [nil, "", " ", ", ", ".env,,config/database.yml", ".env, "].each do |bad|
        expect { parse(bad) }.to raise_error(ArgumentError, /must not be blank|must not have an empty entry/)
      end
    end

    it "rejects paths that leave the checkout or name no one file" do
      ["/etc/passwd", "~/.env", "~backup.env", "./", ".env/../x", "a/../../x"].each { |bad| expect { parse(bad) }.to raise_error(ArgumentError, /"\.\."|relative to the checkout/) }
      %w[.git/config .GIT/config a/.git].each { |bad| expect { parse(bad) }.to raise_error(ArgumentError, /\.git/) }
      %w[config/ a/].each { |bad| expect { parse(bad) }.to raise_error(ArgumentError, /must not end with/) }
      %w[. a/. a//b].each { |bad| expect { parse(bad) }.to raise_error(ArgumentError, /one plain file path/) }
      %w[*.env a[b] a?b a\\b].each { |bad| expect { parse(bad) }.to raise_error(ArgumentError, /must not contain \* \? \[ \]/) }
      expect { parse(".env\nx") }.to raise_error(ArgumentError, /control character/)
    end

    it "layers global then project and has no default" do
      key = described_class.key("start.copy_files")
      expect(key).to have_attributes(scope: :project, resolve: :layered, overridable_in: %i[global project], settable: true, default: nil)
      expect(key.overridable_in?(:worktree)).to be false
    end
  end

  describe "library.install.skills_dir and agents_dir" do
    def parse(value) = described_class.parse("library.install.skills_dir", value)

    it "tidies a relative path inside the checkout" do
      expect(parse(".agents/skills")).to eq(".agents/skills")
      expect(parse("./vendor//skills/")).to eq("vendor/skills")
      expect(described_class.parse("library.install.agents_dir", ".claude/agents")).to eq(".claude/agents")
    end

    it "rejects a path that leaves the checkout, the root, .git, blank, padded or control-character values" do
      expect { parse("../shared") }.to raise_error(ArgumentError, /"\.\."/)
      expect { parse("a/../../x") }.to raise_error(ArgumentError, /"\.\."/)
      expect { parse("/abs/skills") }.to raise_error(ArgumentError, /relative to the checkout/)
      expect { parse("~/skills") }.to raise_error(ArgumentError, /relative to the checkout/)
      expect { parse(".") }.to raise_error(ArgumentError, /not its root/)
      expect { parse(".git/hooks") }.to raise_error(ArgumentError, /\.git/)
      expect { parse(".GIT/hooks") }.to raise_error(ArgumentError, /\.git/)
      expect { parse("a/.git") }.to raise_error(ArgumentError, /\.git/)
      %w[**/x a[b] a?b a\\b].each { |glob| expect { parse(glob) }.to raise_error(ArgumentError, /pattern/) }
      expect { parse(" ") }.to raise_error(ArgumentError, /blank/)
      expect { parse(" a") }.to raise_error(ArgumentError, /whitespace/)
      expect { parse("a\nb") }.to raise_error(ArgumentError, /control character/)
    end

    it "defaults to the Claude Code directories and layers global then project" do
      expect(described_class.default("library.install.skills_dir")).to eq(".claude/skills")
      expect(described_class.default("library.install.agents_dir")).to eq(".claude/agents")
      expect(described_class.key("library.install.skills_dir").overridable_in).to eq([:global, :project])
    end
  end

  describe "library.install.user_skills_dir and user_agents_dir" do
    def parse(value) = described_class.parse("library.install.user_skills_dir", value)

    it "accepts an absolute path or one under ~/" do
      expect(parse("~/.agents/skills/")).to eq("~/.agents/skills")
      expect(parse("/srv/skills")).to eq("/srv/skills")
      expect(described_class.default("library.install.user_agents_dir")).to eq("~/.claude/agents")
    end

    it "rejects a relative path, ~user, .., the home directory and /" do
      expect { parse("skills") }.to raise_error(ArgumentError, /absolute or start with/)
      expect { parse("~bob/skills") }.to raise_error(ArgumentError, /absolute or start with/)
      expect { parse("~/a/../b") }.to raise_error(ArgumentError, /"\.\."/)
      expect { parse("~/") }.to raise_error(ArgumentError, /not the home/)
      expect { parse("~/.") }.to raise_error(ArgumentError, /not the home/)
      expect { parse("/./") }.to raise_error(ArgumentError, /not the home/)
      expect(parse("~/./x//y/")).to eq("~/x/y")
      expect { parse("/") }.to raise_error(ArgumentError, /not the home/)
    end
  end

  describe "project.defaults_dir" do
    def parse(value) = described_class.parse("project.defaults_dir", value)

    it "accepts an absolute path or one under ~/" do
      expect(parse("~/pd/")).to eq("~/pd")
      expect(parse("/srv/pd")).to eq("/srv/pd")
      expect(described_class.default("project.defaults_dir")).to be_nil
    end

    it "rejects a relative path, .., a blank value and the home directory" do
      expect { parse("pd") }.to raise_error(ArgumentError, /absolute or start with/)
      expect { parse("../pd") }.to raise_error(ArgumentError, /absolute or start with/)
      expect { parse("~/a/../b") }.to raise_error(ArgumentError, /"\.\."/)
      expect { parse(" ") }.to raise_error(ArgumentError, /blank/)
      expect { parse("~/") }.to raise_error(ArgumentError, /not the home/)
    end
  end

  describe "reading attributes" do
    it "resolves a project key from the parent project's file and a global key from the global file" do
      expect(described_class.key("dev.stop_timeout").resolve).to eq(:parent)
      expect(described_class.key("dev.up").resolve).to eq(:layered)
      expect(described_class.key("context.source").resolve).to eq(:global)
      expect(described_class.key("hooks", scope: :project).resolve).to eq(:own)
      expect(described_class.key("layouts", scope: :project).resolve).to eq(:merge)
      expect(described_class.key("notes.dir").resolve).to eq(:own_then_parent)
      expect(described_class.key("notes.default_dir")).to have_attributes(resolve: :layered, overridable_in: %i[global project], scope: :project, type: :path, settable: true, default: nil)
      expect(described_class.key("notes.dir").type).to eq(:path)
    end

    it "says global hooks are read by nothing" do
      expect(described_class.key("hooks", scope: :global).resolve).to eq(:none)
    end

    it "applies keys the daemon reads at startup on a daemon restart, hooks on the next event, the rest on the next call" do
      expect(described_class.key("alerts.notify").applies).to eq(:daemon_restart)
      expect(described_class.key("locks.ps_timeout").applies).to eq(:daemon_restart)
      expect(described_class.key("hooks", scope: :project).applies).to eq(:next_event)
      expect(described_class.key("dev.ready_timeout").applies).to eq(:next_call)
      expect(described_class.all.select { |key| key.applies == :daemon_restart }.map(&:name)).to include(*described_class.restart_required_names)
    end

    it "marks every key that holds a command or hook as sensitive and no duration or prompt" do
      sensitive = described_class.all.select(&:sensitive).map { |key| [key.name, key.scope] }
      expect(sensitive).to contain_exactly(
        ["dev.up", :project], ["dev.ready", :project], ["alerts.notify", :project], ["go.branch_namer.command", :project], ["commands.test", :project], ["commands.lint", :project], ["agent.commands.claude", :project], ["agent.commands.codex", :project], ["agent.commands.opencode", :project], ["agent.commands.pi", :project], ["statusline.command", :global],
        ["hooks", :global], ["hooks", :project], ["worktree_hooks", :project], ["pipeline", :project]
      )
    end

    it "gives every key a type" do
      expect(described_class.all.map(&:type).uniq - %i[command duration percent integer text path enum regex boolean mapping size rules]).to eq([])
      expect(described_class.key("dev.stop_timeout").type).to eq(:duration)
    end
  end

  describe ".key" do
    it "picks the key of the given scope when a name is declared under both" do
      expect(described_class.key("hooks", scope: :global).scope).to eq(:global)
      expect(described_class.key("hooks", scope: :project).scope).to eq(:project)
    end

    it "returns nil for a name not declared under that scope" do
      expect(described_class.key("dev.up", scope: :global)).to be_nil
    end

    it "prefers a settable key when no scope is given" do
      expect(described_class.key("dev.up")).to be_settable
    end
  end

  describe ".default" do
    it "holds the default every reader falls back to" do
      expect(described_class.default("dev.stop_timeout")).to eq(20)
      expect(described_class.default("dev.startup_timeout")).to eq(30)
      expect(described_class.default("dev.ready_timeout")).to eq(120)
      expect(described_class.default("dev.kill_grace")).to eq(2)
      expect(described_class.default("locks.idle_grace")).to eq(300)
      expect(described_class.default("locks.ps_timeout")).to eq(5)
      expect(described_class.default("locks.reap_interval")).to eq(30)
      expect(described_class.default("alerts.idle_after")).to eq(600)
      expect(described_class.default("agentd.poll_interval")).to eq(10)
      expect(described_class.default("handoff.threshold")).to eq(11)
      expect(described_class.default("alerts.notify")).to be_nil
      expect(described_class.default("go.branch_namer.enabled")).to be(true)
      expect(described_class.default("go.branch_namer.timeout")).to eq(30)
      expect(described_class.default("go.branch_namer.command")).to be_nil
    end

    it "gives the two handoff prompts their built-in text as the default" do
      expect(described_class.default("handoff.check_prompt")).to start_with("%{usage} Update %{doc} now with").and include("%{new_cmd}")
      expect(described_class.default("handoff.resume_prompt")).to start_with("Read %{doc} and follow its").and end_with("yourself.")
      expect { format(described_class.default("handoff.check_prompt"), usage: "u", doc: "d", new_cmd: "n") }.not_to raise_error
      expect { format(described_class.default("handoff.resume_prompt"), doc: "d") }.not_to raise_error
    end
  end

  describe ".parse" do
    it "accepts an absolute notes.dir unchanged, keeping inner spaces" do
      expect(described_class.parse("notes.dir", "/Users/me/notes")).to eq("/Users/me/notes")
      expect(described_class.parse("notes.dir", "/Users/me/My Notes")).to eq("/Users/me/My Notes")
    end

    it "rejects a padded absolute notes.dir" do
      expect { described_class.parse("notes.dir", " /x ") }.to raise_error(ArgumentError, /leading or trailing whitespace/)
      expect { described_class.parse("notes.dir", "/x ") }.to raise_error(ArgumentError, /leading or trailing whitespace/)
    end

    it "rejects a notes.dir with a newline or other control character" do
      expect { described_class.parse("notes.dir", "/x\ny") }.to raise_error(ArgumentError, /newline or other control character/)
      expect { described_class.parse("notes.dir", "/x\ty") }.to raise_error(ArgumentError, /newline or other control character/)
    end

    it "rejects a blank, relative or tilde notes.dir" do
      expect { described_class.parse("notes.dir", "  ") }.to raise_error(ArgumentError, /must not be blank/)
      expect { described_class.parse("notes.dir", "notes/app") }.to raise_error(ArgumentError, /absolute path/)
      expect { described_class.parse("notes.dir", "~/notes") }.to raise_error(ArgumentError, /absolute path.*"~" is not expanded/)
    end

    it "parses durations and returns seconds" do
      expect(described_class.parse("dev.stop_timeout", "5m")).to eq(300.0)
      expect(described_class.parse("dev.stop_timeout", "0")).to eq(0.0)
    end

    it "requires positive durations where the key says so" do
      expect { described_class.parse("dev.ready_timeout", "0") }.to raise_error(ArgumentError, /greater than 0/)
      expect { described_class.parse("locks.idle_grace", "0") }.to raise_error(ArgumentError, /greater than 0/)
      expect { described_class.parse("agentd.poll_interval", "0") }.to raise_error(ArgumentError, /greater than 0/)
      expect(described_class.parse("agentd.poll_interval", "15s")).to eq(15.0)
    end

    it "caps and ranges durations" do
      expect { described_class.parse("dev.kill_grace", "61") }.to raise_error(ArgumentError, /at most 60s/)
      expect { described_class.parse("locks.ps_timeout", "0.5") }.to raise_error(ArgumentError, /at least 1s and at most 60s/)
      expect(described_class.parse("locks.ps_timeout", "1m")).to eq(60.0)
    end

    it "parses events.rotate_size as a size of at least 64KB" do
      expect { described_class.parse("events.rotate_size", "10KB") }.to raise_error(ArgumentError, /at least 64KB/)
      expect { described_class.parse("events.rotate_size", "abc") }.to raise_error(ArgumentError, /expected a size/)
      expect(described_class.parse("events.rotate_size", "1MB")).to eq(1_048_576)
      expect(described_class.parse("events.rotate_size", "65536")).to eq(65_536)
    end

    it "parses event_log.compact_threshold as a size of at least 16KB, with off, false and 0 as nil" do
      expect(described_class.parse("event_log.compact_threshold", "100KB")).to eq(102_400)
      expect(described_class.parse("event_log.compact_threshold", "1MB")).to eq(1_048_576)
      expect(described_class.parse("event_log.compact_threshold", "16KB")).to eq(16_384)
      expect(["off", "OFF", false, "0", 0].map { |v| described_class.parse("event_log.compact_threshold", v) }).to all(be_nil)
      expect { described_class.parse("event_log.compact_threshold", "15KB") }.to raise_error(ArgumentError, /at least 16KB/)
      expect { described_class.parse("event_log.compact_threshold", "junk") }.to raise_error(ArgumentError, /expected a size/)
      expect(described_class.default("event_log.compact_threshold")).to eq(102_400)
    end

    it "checks the go.branch_namer keys" do
      expect(described_class.parse("go.branch_namer.enabled", "false")).to eq("false")
      expect { described_class.parse("go.branch_namer.enabled", "maybe") }.to raise_error(ArgumentError, /"true" or "false"/)
      expect(described_class.parse("go.branch_namer.timeout", "45s")).to eq(45)
      expect { described_class.parse("go.branch_namer.timeout", "0") }.to raise_error(ArgumentError)
      expect { described_class.parse("go.branch_namer.timeout", "soon") }.to raise_error(ArgumentError)
      expect(described_class.parse("go.branch_namer.command", "  my-namer --short ")).to eq("my-namer --short")
      expect { described_class.parse("go.branch_namer.command", " ") }.to raise_error(ArgumentError, /blank/)
    end

    it "reads the go.branch_namer keys from the global and project layers only" do
      %w[enabled timeout command].each do |leaf|
        expect(described_class.key("go.branch_namer.#{leaf}").overridable_in).to eq([:global, :project])
      end
    end

    it "checks a handoff threshold, a notify command, a prompt and launch.headless" do
      expect(described_class.parse("handoff.threshold", "42")).to eq(42)
      expect { described_class.parse("handoff.threshold", "101") }.to raise_error(ArgumentError, /between 1 and 100/)
      expect(described_class.parse("alerts.notify", "  say hi ")).to eq("say hi")
      expect { described_class.parse("alerts.notify", " ") }.to raise_error(ArgumentError, /blank/)
      expect { described_class.parse("handoff.check_prompt", " ") }.to raise_error(ArgumentError, /blank/)
      expect(described_class.parse("launch.headless", "true")).to eq("true")
      expect { described_class.parse("launch.headless", "yes") }.to raise_error(ArgumentError, /"true" or "false"/)
      expect(described_class.parse("notes.instructions", "false")).to eq("false")
      expect(described_class.parse("notes.instructions", true)).to eq("true")
      expect { described_class.parse("notes.instructions", "maybe") }.to raise_error(ArgumentError, /"true" or "false"/)
      expect(described_class.default("notes.instructions")).to be(true)
      expect(described_class.parse("dev.instructions", "false")).to eq("false")
      expect { described_class.parse("dev.instructions", "maybe") }.to raise_error(ArgumentError, /"true" or "false"/)
      expect(described_class.default("dev.instructions")).to be(true)
    end

    it "checks context.source and context.pattern" do
      expect(described_class.parse("context.source", "scrape")).to eq("scrape")
      expect { described_class.parse("context.source", "x") }.to raise_error(ArgumentError, /"statusline" or "scrape"/)
      expect { described_class.parse("context.pattern", "no group") }.to raise_error(ArgumentError, /exactly one capture group/)
      expect { described_class.parse("context.pattern", "(") }.to raise_error(RegexpError)
      expect(described_class.parse("context.pattern", "(\\d+)% ctx")).to eq("(\\d+)% ctx")
      expect { described_class.parse("context.pattern", "[(]x(a)(b)") }.to raise_error(ArgumentError, /exactly one/)
    end

    it "reads the default-workflow keys as a workflow id, and refuses anything else" do
      expect(described_class::WORKFLOW_REF_KINDS).to eq(%w[jira github_pr github_issue branch prompt]).and be_frozen
      expect(described_class.parse("workflows.default", "rpiv")).to eq("rpiv")
      expect(described_class.parse("workflows.by_ref.jira", "rpiv-auto-approve")).to eq("rpiv-auto-approve")
      ["Bad Id", "", "-x", "a" * 41].each do |bad|
        expect { described_class.parse("workflows.default", bad) }.to raise_error(ArgumentError, /must be a workflow id/)
      end
      expect(described_class.default("workflows.default")).to be_nil
    end

    it "reads workflows.defaults.include as pack names separated by commas or spaces, or as a list" do
      expect(described_class.parse("workflows.defaults.include", "binding, commits")).to eq(%w[binding commits])
      expect(described_class.parse("workflows.defaults.include", "binding play/house-rules")).to eq(%w[binding play/house-rules])
      expect(described_class.parse("workflows.defaults.include", %w[binding review])).to eq(%w[binding review])
      expect(described_class.default("workflows.defaults.include")).to eq(%w[binding orchestrator commits])
      ["", " , ", "Binding", "agent/x", "../x", [], [1], ["ok", ""]].each do |bad|
        expect { described_class.parse("workflows.defaults.include", bad) }.to raise_error(ArgumentError, /one or more pack names/)
      end
    end

    it "passes free-text keys through" do
      expect(described_class.parse("dev.up", "bin/dev")).to eq("bin/dev")
    end
  end

  describe "readers" do
    it "declares every key a reader fetches" do
      reader_keys = %w[dev_config lock_config alert_config agentd_config handoff_config].flat_map do |file|
        source = File.read(File.join(root, "lib/workspace/#{file}.rb"))
        section = {"dev_config" => "dev", "lock_config" => "locks", "alert_config" => "alerts",
                   "agentd_config" => "agentd", "handoff_config" => "handoff"}.fetch(file)
        source.scan(/ConfigSchema\.(?:key|default|parse)\("([a-z_.]+)"/).flatten.tap do |names|
          expect(names).to all(start_with("#{section}."))
        end
      end
      expect(reader_keys.uniq - described_class.all.map(&:name)).to eq([])
    end
  end
end

RSpec.describe Workspace::ConfigSchema, "layers and limits" do
  let(:legacy) { {global: %i[global], parent: %i[project], own_then_parent: %i[project worktree], own: %i[project worktree], merge: %i[project worktree], none: []} }

  it "gives every key not widened the layers its resolve mode reads today, and every widened key :layered" do
    legacy = {global: %i[global], parent: %i[project], own_then_parent: %i[project worktree], own: %i[project worktree], merge: %i[project worktree], none: []}
    expect(described_class.all.reject { |key| key.resolve == :layered }).to all(satisfy { |key| key.overridable_in == legacy.fetch(key.resolve) })
    layered = described_class.all.select { |key| key.resolve == :layered }
    expect(layered.reject { |key| %w[workflows.sources library.sources].include?(key.name) }).to all(satisfy { |key| key.overridable_in.size > 1 })
    expect(described_class.key("workflows.sources").overridable_in).to eq(%i[global])
    expect(described_class.key("library.sources").overridable_in).to eq(%i[global])
    multi = described_class.all.select { |key| key.overridable_in.size > 1 }
    expect(multi.reject { |key| key.resolve == :layered }.map(&:name)).to match_array(%w[notes.dir hooks layouts layouts pipeline])
    expect(described_class.key("notes.dir").overridable_in).to eq(%i[project worktree])
    expect(described_class.key("dev.up").overridable_in?("project")).to be true
    expect(described_class.key("dev.up").overridable_in?(:worktree)).to be true
    expect(described_class.key("dev.stop_timeout").overridable_in?(:worktree)).to be false
  end

  it "keeps the project-only, global-only and no-inherit keys as the layer table says" do
    project_only = %w[dev.stop_timeout dev.kill_grace locks.idle_grace locks.ps_timeout locks.reap_interval]
    global_only = %w[statusline.command context.source context.pattern launch.headless]
    expect(project_only.map { |n| described_class.key(n).overridable_in }).to all(eq(%i[project]))
    expect(global_only.map { |n| described_class.key(n).overridable_in }).to all(eq(%i[global]))
    expect(described_class.key("workflows.defaults.include").overridable_in).to eq(%i[global project worktree])
    default_workflow_keys = %w[workflows.default] + described_class::WORKFLOW_REF_KINDS.map { |kind| "workflows.by_ref.#{kind}" }
    expect(default_workflow_keys.map { |n| described_class.key(n).overridable_in }).to all(eq(%i[global project worktree]))
  end

  it "declares choices for closed sets, seconds for durations, and limits where the parser has them" do
    expect(described_class.key("context.source").choices).to eq(%w[statusline scrape])
    expect(described_class.key("handoff.auto").choices).to eq(%w[true false])
    expect(described_class.key("dev.up").choices).to be_nil
    expect(described_class.all.select { |k| k.type == :duration }).to all(satisfy { |k| k.unit == "seconds" })
    expect(described_class.key("dev.up").unit).to be_nil
    threshold = described_class.key("handoff.threshold")
    expect([threshold.min, threshold.max]).to eq([1, 100])
    ps = described_class.key("locks.ps_timeout")
    expect([ps.min, ps.max]).to eq([described_class::MIN_PS_TIMEOUT, described_class::MAX_PS_TIMEOUT])
    expect(described_class.key("dev.kill_grace").max).to eq(described_class::MAX_KILL_GRACE)
  end

  describe "example values" do
    it "uses a key's own examples" do
      expect(described_class.key("dev.stop_timeout").example_values).to eq(%w[20s 1m])
    end

    it "falls back to the choices, then to none" do
      expect(described_class.key("launch.headless").example_values).to eq(%w[true false])
      expect(described_class.key("context.source").example_values).to eq(%w[statusline scrape])
      expect(described_class.key("hooks").example_values).to eq([])
    end

    it "gives every example a value its parser accepts" do
      described_class.settable.each do |key|
        key.example_values.each { |value| expect { key.parse(value) }.not_to raise_error, "#{key.name}: #{value}" }
      end
    end
  end
end

RSpec.describe Workspace::ConfigSchema, "agent.permissions" do
  let(:default_key) { described_class.key("agent.permissions.default") }
  let(:rules_key) { described_class.key("agent.permissions.rules") }

  it "declares default as a settable layered enum defaulting to ask" do
    expect(default_key).to have_attributes(settable?: true, default: "ask", resolve: :layered, overridable_in: [:global, :project, :worktree], choices: %w[ask allow deny])
    expect(%w[ask allow deny].map { |v| default_key.parse(v) }).to eq(%w[ask allow deny])
    expect { default_key.parse("permit") }.to raise_error(ArgumentError)
  end

  it "declares rules as a layered key that config set refuses" do
    expect(rules_key).to have_attributes(settable?: false, resolve: :layered, overridable_in: [:global, :project, :worktree])
    expect(rules_key.parse(nil)).to eq([])
    expect(rules_key.parse([{"tool" => "Bash", "action" => "deny"}])).to eq([{"tool" => "Bash", "action" => "deny"}])
    expect { rules_key.parse("x") }.to raise_error(ArgumentError, /agent.permissions.rules must be a list/)
    expect { rules_key.parse([{"tool" => "", "action" => "deny"}]) }.to raise_error(ArgumentError, /agent.permissions.rules\[0\]/)
  end
end

RSpec.describe Workspace::ConfigSchema, "agent.permissions hang guard" do
  let(:mode_key) { described_class.key("agent.permissions.hang_guard") }
  let(:cap_key) { described_class.key("agent.permissions.hang_guard_max_denies") }

  it "declares hang_guard as a settable layered enum defaulting to deny_with_hint" do
    expect(mode_key).to have_attributes(settable?: true, default: "deny_with_hint", resolve: :layered, overridable_in: [:global, :project, :worktree], choices: %w[off deny_with_hint])
    expect(%w[off deny_with_hint].map { |v| mode_key.parse(v) }).to eq(%w[off deny_with_hint])
    expect(mode_key.parse(false)).to eq("off")
    expect { mode_key.parse("bogus") }.to raise_error(ArgumentError, /must be one of off, deny_with_hint/)
  end

  it "declares the cap as a settable layered integer of 1 or more defaulting to 2" do
    expect(cap_key).to have_attributes(settable?: true, default: 2, resolve: :layered, overridable_in: [:global, :project, :worktree], min: 1)
    expect(cap_key.parse("3")).to eq(3)
    expect { cap_key.parse("0") }.to raise_error(ArgumentError, /1 or more/)
    expect { cap_key.parse("1.5") }.to raise_error(ArgumentError)
  end
end
