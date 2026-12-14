require "yaml"
require "open3"
require "shellwords"

module Workspace
  # Checks that all required dependencies are installed and configured.
  #
  # Every check adds rows through {#add_row}; {#run} prints them and
  # {#report} / {.document} hand them to `doctor --json`, so a new check
  # appears in both by adding a row with a stable `id`.
  class Doctor
    SYMBOLS = {"ok" => "✓", "warn" => "⚠", "fail" => "✗", "skipped" => "⊘"}.freeze
    STATUS_COLORS = {"ok" => "\e[32m", "warn" => "\e[33m", "fail" => "\e[31m", "skipped" => "\e[2m"}.freeze
    COLOR_RESET = "\e[0m"
    # The command that sets each key the `workflow-alerts` row reports; docs/README.workflow.md documents the same two lines.
    ALERT_FIX_COMMANDS = {
      "alerts.notify" => %q{workspace config set --scope global alerts.notify -- "osascript -e 'display notification (system attribute \"WORKSPACE_ALERT_TEXT\") with title \"workspace\"'"},
      "alerts.workflow" => "workspace config set --scope global alerts.workflow gate,failed,stalled"
    }.freeze

    # Looks a command up on PATH with `which` and reads its version output.
    class CommandProbe
      # @param name [String] the command
      # @param version_flag [String, nil] the flag that prints its version; nil runs nothing
      # @return [String, nil] nil when the command is not on PATH, else its stdout ("" without a flag)
      def call(name, version_flag)
        stdout, _, status = Open3.capture3("which", name)
        return nil if !status.success? || stdout.strip.empty?
        return "" unless version_flag

        Open3.capture3(name, version_flag).first
      end
    end

    # Looks an application up by bundle id with a Spotlight query (`mdfind`).
    class AppProbe
      # @param bundle_id [String] the application's bundle identifier
      # @return [Boolean] true when Spotlight finds an application with it
      def call(bundle_id)
        stdout, _, status = Open3.capture3("mdfind", "kMDItemCFBundleIdentifier == '#{bundle_id}'")
        status.success? && !stdout.strip.empty?
      end
    end

    # @param config [Workspace::Config] configuration for path lookups
    # @param state [Workspace::State] state persistence for health checks
    # @param hook_installer [Workspace::HookInstaller] checks agent hook installation
    # @param project_detector [Workspace::ProjectDetector] detects the current project
    # @param which [#call] returns true when an executable is on PATH; serves `LaunchMode` and the agent checks
    # @param command_probe [#call] serves the tool checks (not the agent checks, which use `which:`): given a command
    #   name and version flag (nil for none), returns nil when the command is not on PATH, else the text its
    #   version flag prints (empty without a flag)
    # @param app_probe [#call] given a bundle id, returns true when an application with it is installed
    # @param git [Workspace::Git, nil] lists worktrees to check for lock hooks; nil skips that check
    # @param permission_policy_config [Workspace::PermissionPolicyConfig, nil] checks the project's permission settings; nil skips the row
    # @param pipeline_config [Workspace::PipelineConfig, nil] validates the current project's pipeline config
    # @param hooks_config [Workspace::HooksConfig, nil] reads `codex.hooks.install`; nil reads it as on
    # @param launch_mode [Workspace::LaunchMode, nil] decides whether iTerm2 and
    #   window-tool are needed; nil builds one from +config+
    # @param project_settings [Workspace::ProjectSettings, nil] reads/writes the
    #   global config for the statusLine check and `--fix`; nil builds one from +config+
    # @param plan [Workspace::Commands::Plan, nil] reads the plans of the current project's workspaces; nil skips the plan check
    # @param snapshot_client [Workspace::AgentSnapshotClient, nil] reads the session
    #   monitor's snapshot, to diagnose the context readability of panes whose
    #   agent workspace reads by scraping the pane itself (Codex); nil skips that check
    # @param project_catalog [Workspace::ProjectCatalog, nil] lists the known projects' repositories for the leftover promote snapshot check; nil skips it
    # @param agent_commands [Workspace::AgentCommands, nil] says which program each agent's configured command
    #   starts, which is what must be on PATH; nil looks for each agent's own executable
    # @param project_config [Workspace::ProjectConfig, nil] lists and rewrites the tmuxinator configs for the
    #   stale agent pane check; nil skips that check
    # @param main_agent [Workspace::MainAgent, nil] says which agent a config's pane runs; nil skips the stale pane check
    # @param file_backup [Workspace::FileBackup, nil] copies a config aside before `--fix` rewrites it; nil builds one
    # @param skills [Workspace::Commands::Skills, nil] reads and repairs the skill links of each harness found; nil skips that check
    # @param library [Workspace::Library, nil] resolves the tmuxinator template set a new config renders from; nil skips the `templates` check
    # @param template_validator [Workspace::TemplateValidator, nil] checks that set; nil reports it unchecked
    # @param template_status [Workspace::TemplateStatus, nil] says where each config stands against that set; nil skips the `template-current` rows
    # @param template_apply [Workspace::TemplateApply, nil] what `--fix` re-renders stale configs with (without `--force`); nil fixes none
    # @param run_health [Workspace::WorkflowRunHealth, nil] reads orphaned workflow runs and leaked run locks; nil skips that check
    # @param review_orphans [Workspace::WorkflowReviewOrphans, nil] finds review windows no round uses; nil skips that check
    # @param tmux [Workspace::Tmux, nil] says whether tmux's `renumber-windows` is on; nil skips that check
    # @param daemon_stopper [Workspace::AgentDaemonStopper, nil] stops an orphaned agent daemon by workspace name for `--fix`; nil skips the `agentd-orphans` check
    # @param process_tree [Workspace::ProcessTree, nil] lists the running agent daemons for that check; nil skips it
    # @param alert_config [Workspace::AlertConfig, nil] says which of `alerts.notify` and `alerts.workflow` are unset; nil skips the `workflow-alerts` row
    # @param default_needs [Workspace::WorkflowDefaultNeeds, nil] judges the default workflow's `needs:` for the `workflow-needs` row; nil skips it
    # @param bundle_status [Workspace::BundleStatus, nil] compares the installed bundles with the disk for the `bundles` rows; nil skips them
    # @param working_dir [String] directory to detect the current project from
    # @param output [IO] output stream for results
    # @param env [Hash] the environment; a non-empty NO_COLOR turns color off
    def initialize(config:, state:, hook_installer:, project_detector:, which: nil, command_probe: CommandProbe.new, app_probe: AppProbe.new, git: nil,
      pipeline_config: nil, permission_policy_config: nil, hooks_config: nil, launch_mode: nil, project_settings: nil, plan: nil, snapshot_client: nil, project_catalog: nil, agent_commands: nil, project_config: nil, main_agent: nil, file_backup: nil, writer: nil, event_log: nil, skills: nil, library: nil, template_validator: nil, template_status: nil, template_apply: nil, run_health: nil, review_orphans: nil, tmux: nil, daemon_stopper: nil, process_tree: nil, sweep_schedule: nil, alert_config: nil, default_needs: nil, bundle_status: nil, gone_workspaces: nil, sweep_last_path: nil, sweep_log_path: nil, clock: -> { Time.now }, working_dir: Dir.pwd, output: $stdout, env: ENV)
      @launch_mode = launch_mode || LaunchMode.new(project_settings: ProjectSettings.new(config: config), which: which)
      @config = config
      @state = state
      @hook_installer = hook_installer
      @hooks_config = hooks_config
      @project_detector = project_detector
      @which = which || Workspace::Which
      @command_probe = command_probe
      @app_probe = app_probe
      @git = git
      @permission_policy_config = permission_policy_config
      @pipeline_config = pipeline_config || PipelineConfig.new(config: config)
      @project_settings = project_settings || ProjectSettings.new(config: config)
      @plan = plan
      @snapshot_client = snapshot_client
      @project_catalog = project_catalog
      @agent_commands = agent_commands
      @project_config = project_config
      @main_agent = main_agent
      @event_log = event_log
      @skills = skills
      @run_health = run_health
      @review_orphans = review_orphans
      @tmux = tmux
      @daemon_stopper = daemon_stopper
      @process_tree = process_tree
      @library = library
      @template_validator = template_validator
      @template_status = template_status
      @template_apply = template_apply
      @sweep_schedule = sweep_schedule
      @alert_config = alert_config
      @default_needs = default_needs
      @bundle_status = bundle_status
      @gone_workspaces = gone_workspaces
      @sweep_last_path = sweep_last_path
      @sweep_log_path = sweep_log_path
      @clock = clock
      @skills_fixed = []
      @skills_notes = []
      @file_backup = file_backup || FileBackup.new(output: output)
      @writer = writer || TmuxinatorConfigWriter.new(config: config)
      @working_dir = working_dir
      @output = output
      @env = env
      @rows = []
    end

    # @param headless [Boolean, nil] the `--[no-]headless` flag; nil lets
    #   {LaunchMode} decide. Headless skips the iTerm2 and window-tool checks.
    # @param fix [Boolean] install the statusLine entry (via {HookInstaller},
    #   with a backup) before running checks, so this run reports the fixed
    #   state. The only fix `doctor --fix` performs today.
    # @return [void]
    # @raise [Workspace::Error] if any issues are found
    def run(headless: nil, fix: false)
      result = report(headless: headless, fix: fix)
      @output.puts "workspace doctor"
      @output.puts ""
      @output.puts "  mode: #{result[:mode]["headless"] ? "headless" : "iTerm2"} (#{result[:mode]["reason"]})"
      result[:rows].each do |row|
        @output.puts "  #{paint(STATUS_COLORS.fetch(row[:status]), "#{SYMBOLS.fetch(row[:status])}  #{row[:message]}")}"
        row[:hints].each { |hint| @output.puts "     ↳ #{hint.gsub("\n", "\n     ")}" }
      end
      @output.puts ""
      raise Workspace::Error, "#{result[:issues]} issue(s) found." if result[:issues] > 0
      @output.puts paint(STATUS_COLORS.fetch("ok"), "Everything looks good!")
    end

    # Runs every check and returns the findings without printing them (a
    # `--fix` still prints what it did).
    #
    # @param headless [Boolean, nil] see {#run}
    # @param fix [Boolean] see {#run}
    # @return [Hash] `:mode` (`headless`, `reason`), `:rows` and `:issues`
    def report(headless: nil, fix: false)
      @rows = []
      @skills_fixed = []
      @skills_notes = []
      # Templates first: a re-render writes the agent pane too, so the pane check below finds it
      # already right and one --fix writes a config once.
      templates_fixed = fix ? fix_templates : 0
      stale = stale_agent_panes
      fixed = fix ? fix_agent_panes(stale) : []
      skills_fixed = fix ? fix_skills : 0
      orphans = orphan_daemons
      fix_orphan_daemons(orphans) if fix
      apply_fixes(fixed.size + skills_fixed + templates_fixed) if fix
      mode = @launch_mode.resolve(headless)

      dependency_checks.each { |entry| run_dependency_check(entry, mode) }
      check_templates
      check_template_current
      check_duplicate_window_ids
      check_promote_snapshots
      check_session_monitoring
      check_agent_panes(stale - fixed)
      check_skills
      check_workflow_runs
      check_review_windows
      check_renumber_windows
      check_workflow_sweep
      check_workflow_alerts
      check_workflow_needs
      check_bundles
      check_leftovers
      check_orphan_daemons(orphans, fixed: fix)
      # A failed --fix is a `fix` row, so `doctor --fix` still exits non-zero
      # when there was nothing it could actually do.
      issues = @rows.count { |row| row[:status] == "fail" }
      {mode: {"headless" => mode.headless?, "reason" => mode.reason}, rows: @rows, issues: issues}
    end

    # The document `doctor --json` prints.
    #
    # @param result [Hash] what {#report} returned
    # @return [Hash] `schema_version`, `ok`, `healthy`, `mode`, `checks`, `summary`
    def self.document(result)
      checks = result[:rows].map do |row|
        {"id" => row[:id], "ok" => row[:status] != "fail", "status" => row[:status],
         "message" => row[:message], "fix" => row[:fix], "fix_command" => row[:fix_command],
         "project" => row[:project]}.merge(row[:state] ? {"state" => row[:state], "approx" => row[:approx] || false} : {})
      end
      counts = Hash.new(0)
      checks.each { |check| counts[check["status"]] += 1 }
      summary = SYMBOLS.keys.to_h { |status| [status, counts[status]] }.merge("issues" => result[:issues])
      {"schema_version" => 1, "ok" => true, "healthy" => result[:issues].zero?, "mode" => result[:mode],
       "checks" => checks, "summary" => summary}
    end

    private

    # Wraps text in a color on a terminal, unless a non-empty NO_COLOR turns color off.
    def paint(code, text)
      return text unless @output.tty? && @env["NO_COLOR"].to_s.empty?
      "#{code}#{text}#{COLOR_RESET}"
    end

    # Adds one finding.
    #
    # @param id [String] stable machine name, e.g. "tmux" or "hooks"
    # @param status [String] ok, warn, fail or skipped; only fail is an issue
    # @param message [String] what a person reads after the symbol
    # @param fix [String, nil] how to fix it, printed as "label: fix"
    # @param fix_label [String] "fix" or "install"
    # @param fix_command [String, nil] the fix as a command to run, when it is one
    # @param hints [Array<String>] lines printed after the row, instead of the fix line
    # @param project [String, nil] the project the row is about
    # @param state [String, nil] a `template-current` row's config state (`current`, `stale`, `modified`, `untracked`); nil for other rows
    # @param approx [Boolean, nil] whether that config's render record was adopted without an exact render
    def add_row(id, status, message, fix: nil, fix_label: "fix", fix_command: nil, hints: nil, project: nil, state: nil, approx: nil)
      hints ||= fix ? ["#{fix_label}: #{fix}"] : []
      @rows << {id: id, status: status, message: message, hints: hints, fix: fix, fix_command: fix_command, project: project, state: state, approx: approx}
    end

    def dependency_checks
      [
        {id: "ruby", name: "ruby",
         check: -> { check_command("ruby", version_pattern: /(\d+)/, min_major: 3, install_hint: "Install via rbenv, asdf, or https://www.ruby-lang.org/en/downloads/") }},
        {id: "tmux", name: "tmux",
         check: -> { check_command("tmux", version_flag: "-V", version_pattern: /(\d+)/, min_major: 3, install_hint: "brew install tmux", install_command: "brew install tmux") }},
        {id: "tmuxinator", name: "tmuxinator",
         check: -> { check_command("tmuxinator", version_flag: "version", version_pattern: /(\d+)/, install_hint: "brew install tmuxinator", install_command: "brew install tmuxinator") }},
        {id: "iterm2", name: "iTerm2", gui: true,
         check: -> { check_app("iTerm2", bundle_id: "com.googlecode.iterm2", install_hint: "https://iterm2.com/") }},
        {id: "window-tool", name: "window-tool", gui: true,
         check: -> { check_command("window-tool", version_flag: nil, install_hint: "https://github.com/zdennis/window-tool", install_command: "brew install zdennis/bin/window-tool") }},
        {id: "git", name: "git",
         check: -> { check_command("git", version_pattern: /(\d+)/, min_major: 2, install_hint: "brew install git", install_command: "brew install git") }},
        {id: "gh", name: "gh",
         check: -> { check_command("gh", version_pattern: /(\d+)/, min_major: 2, install_hint: "brew install gh", install_command: "brew install gh") }},
        {id: "ascii-banner", name: "ascii-banner",
         check: -> { check_command("ascii-banner", version_flag: nil, install_hint: "https://github.com/zdennis/homebrew-bin/blob/main/docs/README.ascii-banner.md") }}
      ]
    end

    def run_dependency_check(entry, mode)
      name = entry[:name]
      if entry[:gui] && mode.headless?
        add_row(entry[:id], "skipped", "#{name} (not needed headless, skipped)")
        return
      end
      result = entry[:check].call
      install = {fix: result[:install_hint], fix_label: "install", fix_command: result[:install_command]}
      if !result[:found]
        add_row(entry[:id], "fail", "#{name} (not found)", **install)
      elsif result[:outdated]
        add_row(entry[:id], "fail", "#{name} (found #{result[:version]}, need #{result[:min_version]})", **install)
      elsif result[:version]
        add_row(entry[:id], "ok", "#{name} (#{result[:version]})")
      else
        add_row(entry[:id], "ok", name)
      end
    end

    # The tmuxinator template set a new config renders from now, for each kind: one `ok` row naming it when
    # both files resolve and validate (warnings from the validator make it a `warn`), a `fail` row for a set
    # that can't be resolved or has errors. A kind that still renders from an edited copy `workspace init`
    # once installed (`legacy`) is a `warn` pointing at `workspace template import`. Skipped without a library.
    def check_templates
      return unless @library
      workspace = @project_detector.detect(@working_dir)
      picks = {}
      failure = nil
      %i[project worktree].each do |kind|
        picks[kind] = @library.tmuxinator_template(kind, workspace: workspace)
      rescue Workspace::Error => e
        failure ||= "templates (#{kind}: #{e.message})"
      end
      if failure
        add_row("templates", "fail", failure, fix: "run 'workspace template list' to see the sets, then 'workspace config set tmuxinator.template NAME'")
        return
      end
      problems = picks.flat_map { |kind, pick| @template_validator ? @template_validator.call_file(kind, pick["path"]) : [] }
      errors = problems.select { |p| p.severity == "error" }
      names = picks.values.map { |pick| pick["name"] }.uniq
      label = "tmuxinator template set: #{names.join(" and ")} (#{workspace ? "this workspace" : "global"})"
      legacy = picks.select { |_, pick| pick["name"] == Library::LEGACY_TEMPLATE }.keys
      if errors.any?
        add_row("templates", "fail", "#{label}: #{errors.first}", hints: errors.map { |p| p.to_s } + ["fix: run 'workspace template validate' for the details"], fix: "run 'workspace template validate' for the details")
      elsif legacy.any?
        add_row("templates", "warn", "#{label}: new tmuxinator configs still use your edited copy from `workspace init`",
          fix: "run 'workspace template import' to keep it as a template set", fix_command: "workspace template import")
      elsif problems.any?
        add_row("templates", "warn", "#{label}: #{problems.first}", hints: problems.map(&:to_s))
      else
        add_row("templates", "ok", label)
      end
    end

    REASON_TEXT = {
      "template_switched" => "another template set is selected now",
      "template_changed" => "its template changed",
      "agent_changed" => "the agent settings changed",
      "template_unavailable" => "its template can't be read",
      "render_failed" => "its template can't be filled in"
    }.freeze
    private_constant :REASON_TEXT

    # The `template-current` rows, from {TemplateStatus}: a `warn` for each config a render would change and
    # that nobody edited (stale), an `ok` row for each edited by hand (left alone, never an issue), one `warn`
    # summary for the configs with no render record (pointing at `template adopt`), and one `ok` row counting
    # the current ones. Skipped without a status reader or any config.
    def check_template_current
      rows = template_rows
      return if rows.nil? || rows.empty?
      by_state = rows.group_by(&:state)
      (by_state["stale"] || []).each do |row|
        why = row.reasons.filter_map { |reason| REASON_TEXT[reason] }.join(", ")
        add_row("template-current", "warn", "#{row.workspace}: tmuxinator config is behind its template#{" (#{why})" unless why.empty?}",
          fix: "run 'workspace doctor --fix' or 'workspace template apply #{row.workspace}'", fix_command: "workspace doctor --fix", project: row.workspace, state: row.state, approx: row.approx)
      end
      (by_state["modified"] || []).each do |row|
        what = row.approx ? "adopted without an exact render, so it may hold hand edits" : "edited by hand since it was rendered"
        add_row("template-current", "ok", "#{row.workspace}: tmuxinator config #{what}; left alone",
          fix: "run 'workspace template apply --diff #{row.workspace}' to compare, '--force' to overwrite", project: row.workspace, state: row.state, approx: row.approx)
      end
      untracked = by_state["untracked"] || []
      if untracked.any?
        shown = untracked.first(5).map(&:workspace).join(", ")
        shown += ", ..." if untracked.size > 5
        add_row("template-current", "warn", "#{untracked.size} tmuxinator config(s) have no render record, so doctor can't tell if they are current (#{shown})",
          fix: "run 'workspace template adopt --all' to start tracking them", fix_command: "workspace template adopt --all", state: "untracked", approx: false)
      end
      current = (by_state["current"] || []).size
      add_row("template-current", "ok", "#{current} tmuxinator config(s) match their template", state: "current", approx: false) if current.positive?
    end

    # @return [Array<TemplateStatus::Row>, nil] nil when no status reader is wired or the read failed (a warning row says so)
    def template_rows
      return unless @template_status && @project_config
      @template_status.call(@project_config.available_projects)
    rescue Workspace::Error, SystemCallError => e
      add_row("template-current", "warn", "tmuxinator configs not compared with their template: #{e.message}")
      nil
    end

    # `--fix` for stale configs: `template apply` without `--force`, so a config edited by hand, one adopted
    # approximately and one with no render record are left alone. It backs up first (one batch) and takes each
    # workspace's startup lock. Run before the agent pane fix: a re-render writes the pane too.
    #
    # @return [Integer] how many configs were re-rendered
    def fix_templates
      return 0 unless @template_apply
      stale = (template_rows || []).select { |row| row.state == "stale" }.map(&:workspace)
      return 0 if stale.empty?
      result = @template_apply.call(stale)
      applied = result.rows.select { |row| row["outcome"] == "applied" }
      applied.each do |row|
        message = "#{row["workspace"]}: tmuxinator config re-rendered from its template"
        message += " (backup batch: #{result.backup})" if result.backup
        message += "; #{row["message"]}" if row["message"]
        @output.puts "--fix: #{message}"
        add_row("template-current", "ok", message, project: row["workspace"], state: "current", approx: false)
      end
      result.rows.select { |row| row["outcome"] == "failed" }.each do |row|
        add_row("fix", "fail", "--fix: #{row["workspace"]}'s tmuxinator config not re-rendered: #{row["message"]}")
      end
      applied.size
    rescue Workspace::Error, SystemCallError => e
      add_row("fix", "fail", "--fix: tmuxinator configs not re-rendered: #{e.message}")
      0
    end

    # `--fix` is limited to one thing today: routing Claude's statusLine
    # through `workspace statusline`, via the same {HookInstaller} used by
    # `workspace init`. Applied before the checks run, so this same call
    # reports the fixed state rather than requiring a second `doctor` run.
    # An agent whose context workspace reads by scraping its own pane (Codex)
    # needs no routing, so a machine with only that agent on PATH has nothing
    # to fix -- and no failure counted for it.
    def apply_fixes(panes_fixed = 0)
      project = @project_detector.detect(@working_dir)
      unless project
        return if panes_fixed.positive?
        add_row("fix", "fail", "--fix: not inside a workspace project here, so there's nothing to fix")
        return
      end

      capable = AgentProvider.all.select { |p| p.supports_hooks? && on_path?(p, project) }
      hooks_fixed = install_user_hooks(capable.select(&:user_scoped?))
      statusline_capable = capable.select(&:supports_statusline?)
      if statusline_capable.empty?
        return if hooks_fixed

        scraped = scraped_context_providers(project)
        if scraped.any?
          @output.puts "--fix: nothing to fix: #{scraped.map(&:label).join(", ")} " \
            "read context usage from their own panes (no statusLine to route)"
        else
          add_row("fix", "fail", "--fix: no statusLine-capable agent detected on PATH, so there's nothing to fix")
        end
        return
      end

      statusline_capable.each do |provider|
        @hook_installer.install_statusline(provider, @working_dir, command: HookInstaller::STATUSLINE_COMMAND,
          project_settings: @project_settings)
      end
      @output.puts "Restart any running Claude Code sessions for the statusLine change to take effect."
    end

    # Installs the hooks an agent keeps in its own user-level config (Codex's
    # `hooks.json`), which `init` and `start` also install. A file that can't
    # be read is a failed fix, and the other fixes still run.
    #
    # @return [Boolean] whether any file was changed
    def install_user_hooks(providers)
      providers.map do |provider|
        @hook_installer.install(provider, @working_dir, HookInstaller::HOOK_COMMAND)
      rescue Workspace::Error => e
        add_row("fix", "fail", "--fix: #{provider.label} hooks not installed: #{e.message}")
        false
      end.any?
    end

    # The providers on PATH whose context usage workspace reads by scraping
    # the pane itself (Codex), rather than through a routed status line.
    def scraped_context_providers(project)
      AgentProvider.all.select { |p| p.context_pattern && on_path?(p, project) }
    end

    # Whether the program the project's configured command starts for +provider+ is on PATH.
    def on_path?(provider, project)
      @which.call(@agent_commands ? @agent_commands.executable_for(project, provider.key) : provider.executable)
    end

    # `--fix` for the skill links: gives links to the harnesses found, not declined, that miss some or
    # hold dangling ones (a first install, or a repair). Runs with or without a project. A source it
    # can't link into (a linked worktree, an install without the skills) is a warning, not a failure.
    #
    # @return [Integer] how many harnesses were given links
    def fix_skills
      return 0 unless @skills
      result = @skills.repair
      @skills_fixed = result["fixed"]
      @skills_notes = result["warnings"]
      @skills_fixed.each { |name| @output.puts "--fix: #{name} skills linked" }
      @skills_fixed.size
    rescue Workspace::Error => e
      @skills_notes = ["skills not linked: #{e.message}"]
      0
    end

    # One row per harness found and not declined (declined get none): ok when the seven links resolve,
    # whichever install they point at; a warning when they are missing or something else sits in their
    # place (never replaced); a failure for a dangling link of ours.
    def check_skills
      return unless @skills
      blocked = @skills_notes.any?
      @skills.health.each do |entry|
        id = "skills-#{entry["key"]}"
        label = "#{entry["name"]} skills (#{entry["dir"]})"
        case entry["status"]
        when "ok"
          add_row(id, "ok", @skills_fixed.include?(entry["name"]) ? "#{label} linked now" : "#{label} linked")
        when "missing"
          add_row(id, "warn", "#{label} not installed", **skills_fix(blocked, "run 'workspace skills install' or 'workspace doctor --fix'", "workspace skills install"))
        when "dangling"
          add_row(id, "fail", "#{label} has a link to a checkout or install that no longer exists", **skills_fix(blocked, "run 'workspace doctor --fix' to relink it", "workspace doctor --fix"))
        else
          add_row(id, "warn", "#{label} holds a file, directory or foreign link where a workspace skill belongs; left alone",
            fix: "run 'workspace skills install' to see the mv that moves it aside, then run it again")
        end
      end
      @skills_notes.each { |note| add_row("skills", "warn", "--fix: #{note}") }
    end

    ROW_LIMIT = 20
    private_constant :ROW_LIMIT

    # Seconds a tmux option read may take.
    TMUX_READ_TIMEOUT = 5
    private_constant :TMUX_READ_TIMEOUT

    # Warns about workflow runs nothing can move on and run locks whose run is over. Read only, and `--fix`
    # leaves all of it: ending a run or freeing a lock is the person's call. Every value read from a run or
    # lock file is escaped before it reaches a row, and a lock name goes into a command only when it is a
    # valid lock name.
    def check_workflow_runs
      return unless @run_health
      found = @run_health.call
      pending = found[:orphans].map { |run| -> { orphan_row(run) } } +
        found[:unreadable].map { |path| -> { unreadable_row(path) } } +
        found[:leaked].map { |leak| -> { leaked_row(leak) } }
      pending.first(ROW_LIMIT).each(&:call)
      add_row("workflow-runs", "warn", "#{pending.size - ROW_LIMIT} more orphaned runs, unreadable run files or leaked run locks not shown") if pending.size > ROW_LIMIT
      found[:warnings].each { |text| add_row("workflow-runs", "warn", TerminalText.escape(text)) }
      add_row("workflow-runs", "ok", "workflow runs: none orphaned, no leaked run locks") if pending.empty? && found[:warnings].empty?
    end

    # The agent daemons (`workspace agentd`) running with no tmuxinator config for the workspace they serve,
    # from one process table read. A process whose workspace name can't be read is left out, and so is this one.
    #
    # @return [Array<Hash>, nil] `:name` and `:pid` of each; nil when the check can't run
    def orphan_daemons
      return nil unless @daemon_stopper && @process_tree && @project_config

      configured = @project_config.available_projects
      found = @process_tree.snapshot.processes.filter_map do |process|
        words = process[:args].to_s.split
        next unless agentd_daemon_words?(words) && process[:pid] != Process.pid

        name = AgentDaemonStopper.served_name(words)
        next if name.nil? || name.empty?
        next if configured.any? { |known| WorkspaceName.same?(known, name) }

        {name: name, pid: process[:pid]}
      end
      found.each_with_object([]) { |orphan, kept| kept << orphan unless kept.any? { |k| WorkspaceName.same?(k[:name], orphan[:name]) } }
    rescue Workspace::Error => e
      @orphan_scan_error = e.message
      nil
    end

    # Whether a command line is the daemon itself: the word before `agentd` is the `workspace` program,
    # and it is neither `agentd restart` nor `agentd --ensure`, which run briefly.
    def agentd_daemon_words?(words)
      index = words.index("agentd")
      return false unless index&.positive? && File.basename(words[index - 1]) == "workspace"

      args = words[(index + 1)..]
      return false if args.include?("--ensure")

      first = args.each_with_index.find { |word, i| !word.start_with?("-") && !(i.positive? && AgentDaemonStopper::VALUE_FLAGS.include?(args[i - 1])) }&.first
      !(first == "restart" && (args & %w[-f --force]).empty?)
    end

    # Stops each orphaned daemon through the stopper, one row per result. A refusal is a warning: the
    # stopper signals only the process holding this HOME's socket, so a daemon from another HOME is refused.
    #
    # @return [void]
    def fix_orphan_daemons(orphans)
      return unless orphans

      orphans.each do |orphan|
        label = "#{TerminalText.escape(orphan[:name])} (pid #{orphan[:pid]})"
        result = @daemon_stopper.call(name: orphan[:name])
        case result.status
        when :stopped
          add_row("agentd-orphans", "ok", "stopped orphaned agent daemon #{TerminalText.escape(orphan[:name])} (pid #{result.pid || orphan[:pid]})")
        when :not_running
          add_row("agentd-orphans", "warn", "pid #{orphan[:pid]} runs agentd for #{TerminalText.escape(orphan[:name])} but holds no socket for it under this HOME, " \
            "so it was not stopped (started under another HOME or a test run?)",
            fix: "check it with `ps -p #{orphan[:pid]} -o args=`; stop it by hand if it is yours")
        when :timed_out
          add_row("agentd-orphans", "fail", "orphaned agent daemon #{label} did not exit: #{TerminalText.escape(result.message.to_s)}")
        else
          add_row("agentd-orphans", "warn", "refused to stop orphaned agent daemon #{label}: #{TerminalText.escape(result.message.to_s)} " \
            "(a daemon started under another HOME has a socket this one doesn't own)")
        end
      end
    end

    # Warns about agent daemons whose workspace has no config, which `--fix` stops.
    # With `--fix`, the rows {#fix_orphan_daemons} added already say what happened to each.
    def check_orphan_daemons(orphans, fixed:)
      if orphans.nil?
        add_row("agentd-orphans", "skipped", "agent daemons: could not read the process table (#{TerminalText.escape(@orphan_scan_error)})") if @orphan_scan_error
        return
      end

      if orphans.empty?
        add_row("agentd-orphans", "ok", "agent daemons: none running without a workspace config")
      elsif !fixed
        listed = orphans.map { |orphan| "#{TerminalText.escape(orphan[:name])} (pid #{orphan[:pid]})" }.join(", ")
        add_row("agentd-orphans", "warn", "#{orphans.size} agent daemon(s) running with no workspace config: #{listed}", fix: "workspace doctor --fix", fix_command: "workspace doctor --fix")
      end
    end

    # Warns about review windows no round uses (the run is over or unknown, or its round does not record the
    # window). Read only; `--fix` leaves them, and `workflow sweep` closes them.
    def check_review_windows
      return unless @review_orphans
      found = @review_orphans.find
      found.first(ROW_LIMIT).each do |orphan|
        why = WorkflowReviewOrphans::WHY.fetch(orphan[:why])
        add_row("workflow-review-window-orphaned", "warn",
          "review window #{TerminalText.escape(orphan[:window].to_s)} in session #{TerminalText.escape(orphan[:session].to_s)} (run #{TerminalText.escape(orphan[:run_id].to_s)}, step #{TerminalText.escape(orphan[:step].to_s)}, round #{orphan[:round].to_i}) is left over: #{why}",
          **review_window_fix(orphan))
      end
      add_row("workflow-review-window-orphaned", "warn", "#{found.size - ROW_LIMIT} more left-over review windows not shown") if found.size > ROW_LIMIT
    end

    # A window this store's run says is left over is the sweep's to close; one whose run it doesn't have may be
    # another state directory's, so only a person closes it.
    def review_window_fix(orphan)
      return {fix: "run 'workspace workflow sweep', which closes it", fix_command: "workspace workflow sweep"} if orphan[:closable]
      {fix: "if no workspace on this machine runs that workflow run, close it with 'tmux kill-window -t #{TerminalText.escape(orphan[:window].to_s)}'; workflow sweep leaves it", fix_command: nil}
    end

    # Warns when tmux's `renumber-windows` is on: closing a review window (or `dev`'s) then shifts the index of every
    # window opened after it, so a pane bound in one of those reads as moved and its run waits for a person. Read only.
    def check_renumber_windows
      return unless @tmux
      where = if @tmux.renumber_windows?(timeout: TMUX_READ_TIMEOUT)
        "tmux renumber-windows is on"
      else
        sessions = @tmux.sessions.select { |session| @tmux.renumber_windows?(session, timeout: TMUX_READ_TIMEOUT) }
        return if sessions.empty?
        "tmux renumber-windows is on in session#{"s" unless sessions.size == 1} #{sessions.map { |each| TerminalText.escape(each) }.join(", ")}"
      end
      add_row("tmux-renumber-windows", "warn",
        "#{where}: when a review window (or dev's window) closes, the windows opened after it are renumbered, and a workflow pane bound in one of them reads as moved",
        fix: "turn it off with 'tmux set-option -g renumber-windows off' (for one session, 'tmux set-option -t SESSION renumber-windows off'; and in ~/.tmux.conf), or keep bound panes in window 0", fix_command: "tmux set-option -g renumber-windows off")
    end

    # Says whether the `workflow sweep` schedule is installed and loaded. Warns, never fails, and `--fix` leaves
    # it: installing a LaunchAgent is the person's call. Reads state only; a schedule that errors is one warning row.
    def check_workflow_sweep
      return unless @sweep_schedule
      status = @sweep_schedule.status
      if status["installed"] && status["loaded"] != false
        last_pass = sweep_last_pass_text
        add_row("workflow-sweep", "ok", "workflow sweep: installed#{" (launchctl could not say whether it is loaded)" if status["loaded"].nil?}#{last_pass[:text]}")
        add_row("workflow-sweep", "warn", last_pass[:warning], fix: last_pass[:fix]) if last_pass[:warning]
        if status["scheduled_flag"] == false
          add_row("workflow-sweep", "warn", "the installed workflow sweep entry predates --scheduled, so it sweeps runs the agent daemon owns",
            fix: "rewrite it: workspace workflow sweep --install", fix_command: "workspace workflow sweep --install")
        elsif status["up_to_date"] == false
          add_row("workflow-sweep", "warn", "the installed workflow sweep entry is out of date with this version of workspace",
            fix: "rewrite it after upgrading workspace or moving Ruby: workspace workflow sweep --install", fix_command: "workspace workflow sweep --install")
        end
      else
        why = status["installed"] ? "installed but not loaded" : "not installed"
        add_row("workflow-sweep", "warn", "the workflow sweep is #{why}. This matters only for workflows that set a timeout: (on the run or on a step); without the scheduled sweep, it is enforced only while the workspace's agent daemon is running (the daemon sweeps its workspace every 5 minutes while a run is going)",
          fix: "only if you use workflow timeouts: workspace workflow sweep --install", fix_command: "workspace workflow sweep --install")
      end
      warn_icloud_notes if status["installed"]
    rescue Workspace::Error => e
      add_row("workflow-sweep", "warn", "workflow sweep: could not read its schedule: #{TerminalText.escape(e.message)}",
        fix: "run 'workspace workflow sweep --installed' to see the error")
    end

    # Warns when a workflow run that stops would tell nobody: `alerts.notify` or `alerts.workflow` is set in no
    # layer. Reads for the detected workspace, or the global layer outside a project. Warns, never fails, and never
    # reads a stored value: `alerts.notify` is a command and may hold a secret. Each fix is one command per missing
    # key, so a command the person chose for the other key is never overwritten.
    def check_workflow_alerts
      return unless @alert_config
      unset = @alert_config.unset_keys(@project_detector.detect(@working_dir).to_s)
      return add_row("workflow-alerts", "ok", "workflow alerts: alerts.notify and alerts.workflow are set") if unset.empty?
      commands = unset.map { |key| ALERT_FIX_COMMANDS.fetch(key) }
      message = if unset.include?("alerts.notify")
        "no alerts.notify command is set, so a workflow run that stops tells nobody"
      else
        "alerts.workflow is not set, so no workflow event runs the alerts.notify command"
      end
      add_row("workflow-alerts", "warn", message, fix: commands.join("\n"), fix_command: commands.join(" && "), hints: commands)
    rescue Workspace::ConfigParseError => e
      add_row("workflow-alerts", "warn", "workflow alerts: could not read the config: #{TerminalText.escape(e.message)}",
        fix: "correct the file named above, then run 'workspace doctor' again")
    end

    # Warns when workspaces that are gone still have open questions, inbox items or queue items, and says which
    # command lists them. Reads only. A workspace the judge could not decide on is counted, never closed. A read
    # that fails is one warning, never a failure.
    def check_leftovers
      return unless @gone_workspaces
      verdicts = @gone_workspaces.call
      gone = verdicts.select { |v| v.status == "gone" }
      unjudged = verdicts.count { |v| v.status == "unjudged" }
      skipped = (unjudged > 0) ? "#{unjudged} could not be judged" : nil
      if gone.empty?
        return add_row("leftovers", "ok", ["leftovers: no gone workspace has open records", skipped].compact.join("; "))
      end
      records = gone.sum { |v| v.inbox + v.asks + v.queue }
      message = "leftovers: #{gone.size} gone #{(gone.size == 1) ? "workspace" : "workspaces"} still #{(gone.size == 1) ? "has" : "have"} #{records} open #{(records == 1) ? "record" : "records"}"
      command = "workspace cleanup --leftovers --dry-run"
      add_row("leftovers", "warn", [message, skipped].compact.join("; "), fix: command, fix_command: command)
    rescue Workspace::Error, SystemCallError => e
      add_row("leftovers", "warn", "leftovers: could not check for them: #{TerminalText.escape(e.message.lines.first.to_s.strip)}",
        fix: "correct what the message names, then run 'workspace doctor' again")
    end

    # Warns when the default workflow's `needs:` are not met in the checkout doctor runs in. Adds no row when no
    # default is set or it declares no needs, and a default that can't be read is one warning, never a stop.
    def check_workflow_needs
      return unless @default_needs
      answer = @default_needs.call(@working_dir)
      return unless answer
      id = TerminalText.escape(answer.id)
      skipped = answer.not_checked.empty? ? "" : "; not checked outside a git checkout: #{answer.not_checked.join(", ")}"
      if answer.unmet.empty?
        met = skipped.empty? ? "everything the default workflow #{id} needs is here" : "nothing the default workflow #{id} needs was found missing"
        return add_row("workflow-needs", "ok", "workflow needs: #{met}#{skipped}")
      end
      hints = answer.unmet.map { |item| WorkflowNeeds.lines([item]).join("\n") }
      count = (answer.unmet.size == 1) ? "1 need is" : "#{answer.unmet.size} needs are"
      add_row("workflow-needs", "warn", "the default workflow #{id} would be refused here: #{count} not met#{skipped}",
        fix: answer.unmet.map { |item| TerminalText.escape(item["fix"]) }.uniq.join("\n"), hints: hints)
    rescue Workspace::Error, SystemCallError => e
      add_row("workflow-needs", "warn", "workflow needs: could not check the default workflow: #{TerminalText.escape(e.message.lines.first.to_s.strip)}",
        fix: "correct workflows.default or the workflow it names, then run 'workspace doctor' again")
    end

    # Names the installed bundles, and warns for each one that has something missing or unreadable or whose install
    # or removal never finished. What the person changed is a hint only. Adds no row when no bundle is installed, and a record
    # that can't be read is one warning. Read only, and `--fix` leaves it: an install can bring new commands.
    def check_bundles
      return unless @bundle_status
      whole, broken = @bundle_status.call.partition { |row| row.state == BundleStore::INSTALLED && row.unreadable.empty? }
      if whole.any?
        add_row("bundles", "ok", "bundles: #{whole.map { |row| bundle_name(row) }.join(", ")}", hints: whole.flat_map { |row| bundle_changed_hints(row) })
      end
      broken.each { |row| broken_bundle_row(row) }
    rescue Workspace::Error, SystemCallError => e
      add_row("bundles", "warn", "bundles: could not check them: #{TerminalText.escape(e.message.lines.first.to_s.strip)}",
        fix: "correct what the message names, then run 'workspace doctor' again")
    end

    def bundle_name(row) = TerminalText.escape("#{row.id} #{row.version}")

    def bundle_changed_hints(row)
      return [] if row.changed.empty?
      ["#{TerminalText.escape(row.id)}: changed since the install, which is fine if you did it: #{TerminalText.escape(row.changed.join(", "))}"]
    end

    def broken_bundle_row(row)
      if row.state == BundleStore::REMOVING
        command = "workspace bundle remove #{row.id}"
        return add_row("bundles", "warn", "bundle #{bundle_name(row)} was not removed to the end", fix: "run '#{command}'", fix_command: command, hints: ["fix: run '#{command}'"])
      end
      interrupted = row.state == BundleStatus::INTERRUPTED
      state = if interrupted then "was not installed to the end"
      else
        row.missing.any? ? "is not complete" : "could not be checked in full"
      end
      parts = {"missing" => row.missing, "can't be read" => row.unreadable}.reject { |_, items| items.empty? }
      details = parts.map { |text, items| "; #{text}: #{TerminalText.escape(items.join(", "))}" }.join
      install = "workspace bundle install #{Shellwords.escape(row.source)}" if interrupted || row.missing.any?
      place = bundle_install_place(row, interrupted)
      fixes = [("run '#{TerminalText.escape(install)}'#{place}" if install),
        ("correct the files that can't be read, then run 'workspace doctor' again" if row.unreadable.any?)].compact
      add_row("bundles", "warn", "bundle #{bundle_name(row)} #{state}#{details}", fix: fixes.join("\n"), fix_command: (install if place.empty?),
        hints: fixes.map { |fix| "fix: #{fix}" } + bundle_setting_hints(row, interrupted) + bundle_changed_hints(row))
    end

    # Where the install has to run: a missing setting is put back only in the project it runs in, while an
    # interrupted install is finished in all of them.
    def bundle_install_place(row, interrupted)
      owners = interrupted ? [] : missing_bundle_settings(row).map(&:first).uniq
      names = (owners.empty? ? row.projects : owners).map { |name| TerminalText.escape(name) }
      return "" if names.empty?
      return " inside the project #{names.first}, since the bundle has settings" if names.size == 1
      " inside #{owners.empty? ? "one" : "each"} of the projects #{names.join(", ")}, since the bundle has settings"
    end

    # A setting with another value counts as changed, which is no warning.
    def bundle_setting_hints(row, interrupted)
      return [] if interrupted
      missing_bundle_settings(row).map do |project, key|
        command = "workspace config set --scope project --name #{Shellwords.escape(project)} #{Shellwords.escape(key)} VALUE"
        "if you took #{TerminalText.escape(key)} out on purpose, give it a value of your own and this warning goes away: #{TerminalText.escape(command)}"
      end
    end

    # @return [Array<Array(String, String)>] project and key of each missing setting
    def missing_bundle_settings(row)
      row.missing.filter_map { |item| item.delete_prefix("setting ").rpartition(" ").values_at(0, 2) if item.start_with?("setting ") }
    end

    # Warns when a workspace's notes directory is in iCloud Drive: launchd jobs cannot read there, so a review
    # revision command that reads notes there fails when the scheduled sweep runs it. Adds nothing when no plan
    # can be read.
    def warn_icloud_notes
      return unless @plan
      rows = @plan.rows(all: true).select { |row| row["path"] && SweepSchedule.icloud_path?(File.dirname(row["path"].to_s)) }
      return if rows.empty?
      names = rows.map { |row| "#{TerminalText.escape(row["workspace"].to_s)} (#{TerminalText.escape(File.dirname(row["path"].to_s))})" }.uniq
      add_row("workflow-sweep", "warn", "the notes directory of #{names.join(", ")} is in iCloud Drive, which macOS privacy keeps launchd jobs out of: a review revision command that reads notes there fails when the scheduled sweep runs it; the agent daemon's sweep handles those runs while it is up",
        fix: "move the notes directory out of ~/Library/Mobile Documents, or leave the run to the agent daemon")
    rescue Workspace::Error, SystemCallError
      nil
    end

    # The last full sweep pass, read from sweep-last.json, as text for the ok row and, when it is missing, older
    # than two intervals or unreadable, a warning with its own fix. Returns {text:, warning:, fix:}; nothing is
    # checked when no path is wired.
    def sweep_last_pass_text
      return {text: "", warning: nil} unless @sweep_last_path
      interval = SweepSchedule::INTERVAL
      none = {text: "", warning: "no full pass recorded yet; the first runs within #{interval / 60} minutes of install",
              fix: "wait one interval and run 'workspace doctor' again#{sweep_log_advice}"}
      return none unless File.exist?(@sweep_last_path)
      record = JSON.parse(File.read(@sweep_last_path))
      raise ArgumentError, "not a record" unless record.is_a?(Hash)
      full = record["last_full"]
      return none if full.nil?
      raise ArgumentError, "not a record" unless full.is_a?(Hash)
      at = Time.iso8601(full["at"].to_s)
      age = [(@clock.call - at).floor, 0].max
      errors = Array(full["errors"]).size
      ago = sweep_age_text(age)
      text = "; last full pass #{ago} ago (#{full["acted"].to_i} acted, #{errors} #{(errors == 1) ? "error" : "errors"})"
      return {text: text, warning: nil} unless age > 2 * interval
      {text: text, warning: "the workflow sweep's last full pass was #{ago} ago, over twice its #{interval / 60}-minute interval; the machine may have been asleep, or the entry is not running",
       fix: "wait one interval and run 'workspace doctor' again#{sweep_log_advice}"}
    rescue JSON::ParserError, ArgumentError, TypeError, NoMethodError, SystemCallError
      {text: "", warning: "#{File.basename(@sweep_last_path)} is not a valid sweep record",
       fix: "delete #{TerminalText.escape(@sweep_last_path)}; the next sweep rewrites it"}
    end

    def sweep_log_advice
      "; if it persists, run 'workspace workflow sweep' once and read #{TerminalText.escape(@sweep_log_path || "sweep.log in the workspace state directory")}"
    end

    def sweep_age_text(seconds)
      minutes = seconds / 60
      return "#{minutes} min" if minutes <= 90
      hours = minutes / 60
      (hours <= 48) ? "#{hours} h" : "#{hours / 24} days"
    end

    def orphan_row(run)
      add_row("workflow-run-orphaned", "warn",
        "workflow run #{TerminalText.escape(run.id)} (#{TerminalText.escape(run.workflow)}, #{TerminalText.escape(run.state)}) is orphaned: #{TerminalText.escape(run.why)}",
        fix: "check that the path is really gone (an unmounted volume comes back), then #{cancel_advice(run.id.to_s)}; cancelling cannot be undone",
        project: TerminalText.escape(run.workspace))
    end

    def cancel_advice(id)
      return "cancel the run (its id is not a valid run id, so delete its file instead)" unless RunLiveness::ID_PATTERN.match?(id)
      "run 'workspace workflow cancel #{Shellwords.escape(id)}'"
    end

    def unreadable_row(path)
      add_row("workflow-run-unreadable", "warn", "workflow run file #{TerminalText.escape(path)} can't be read as a run; the locks it holds stay held while it is there",
        fix: "this file needs a person to read it; nothing here can tell whether the run is over")
    end

    # Informational. A dead run's record blocks nobody: acquire, release and the daemon's sweep reap it before they decide.
    # The exception is a dev process working under the run (its delegate): the lock then goes to that process, which holds it
    # until it exits; a delegate that is already dead is removed with the record.
    def leaked_row(leak)
      subject = "lock #{TerminalText.escape(leak["lock"])} still records #{(leak["role"] == "holder") ? "run" : "a waiting run"} #{TerminalText.escape(leak["run_id"])}, " \
        "which is over (lock store #{TerminalText.escape(leak["namespace"])}); "
      outcome = if leak["role"] == "holder" && leak["delegate_pid"]
        "a dev process (pid #{leak["delegate_pid"].to_i}) was working under the run: if it still runs, the next lock operation that takes or gives up a lock " \
          "in that repository hands the lock to it and it stays held until that process exits; if not, the record is removed then"
      else
        "it blocks nothing, and the next lock operation that takes or gives up a lock in that repository, or the agent daemon's sweep, removes it"
      end
      add_row("workflow-run-lock-leaked", "ok", subject + outcome)
    end

    # Fix text for a missing or dangling link; when `--fix` was refused (a linked worktree, an install
    # without the skills) it points at the place the install can be run from instead.
    def skills_fix(blocked, text, command)
      return {fix: text, fix_command: command} unless blocked
      {fix: "run 'workspace skills install' from the main checkout or a Homebrew install"}
    end

    # Warns about each tmuxinator config whose agent pane runs a different program than the command
    # configured for its agent kind (`agent.commands.<kind>`, read for that workspace). Says nothing for a
    # config that runs the right one or one whose pane can't be found.
    def check_agent_panes(stale)
      stale.each do |entry|
        fix = "run 'workspace doctor --fix' to rewrite it to #{entry[:wanted]}; a running session keeps the old program until you relaunch it"
        add_row("agent-pane-command", "warn",
          "#{entry[:workspace]}: agent pane runs #{entry[:running]}, but agent.commands.#{entry[:kind]} is #{entry[:wanted]}",
          fix: fix, fix_command: "workspace doctor --fix", project: entry[:workspace])
      end
    end

    # Rewrites the agent pane line of each stale config through a temp file and rename, after a backup, and
    # adds an ok row for each. A config that can't be backed up or written is a failed fix and the others go on.
    #
    # @return [Array<Hash>] the entries that were rewritten
    def fix_agent_panes(stale)
      stale.select do |entry|
        backup = @file_backup.backup(entry[:path])
        written = @writer.patch(entry[:workspace], inputs: ->(text) { {agent_kind: entry[:kind], agent_command: @project_config.agent_pane_text(text, entry[:workspace])} }) do |text|
          rewritten = @project_config.rewrite_agent_pane(text, entry[:kind], entry[:workspace])
          rewritten unless rewritten == text
        end
        next false unless written
        @event_log&.record(type: "agent_pane_refreshed", project: entry[:workspace],
          data: {"workspace" => entry[:workspace], "path" => entry[:path], "running" => entry[:running], "wanted" => entry[:wanted], "backup" => backup})
        message = "#{entry[:workspace]}: agent pane now runs #{entry[:wanted]}"
        message += " (backup: #{backup})" if backup
        @output.puts "--fix: #{message}; a running session keeps the old program until you relaunch it"
        add_row("agent-pane-command", "ok", message, project: entry[:workspace])
        true
      rescue SystemCallError, IOError => e
        add_row("fix", "fail", "--fix: #{entry[:workspace]}'s agent pane not rewritten: #{e.message}")
        false
      end
    end

    # @return [Array<Hash>] for each stale config: `workspace`, `kind` and {ProjectConfig#stale_agent_pane}'s fields
    def stale_agent_panes
      return [] unless @project_config && @main_agent

      @project_config.available_projects.filter_map do |workspace|
        kind = @main_agent.kind(workspace)
        stale = @project_config.stale_agent_pane(workspace, kind)
        stale && {workspace: workspace, kind: kind, **stale}
      end
    end

    def check_duplicate_window_ids
      @state.load
      return if @state.empty?

      ids_to_projects = {}
      @state.each do |project, data|
        wid = data["iterm_window_id"]
        next unless wid
        (ids_to_projects[wid] ||= []) << project
      end

      duplicates = ids_to_projects.select { |_, projects| projects.size > 1 }
      if duplicates.any?
        fix = "run 'workspace stop --all' then 'workspace launch' for affected projects"
        hints = duplicates.map { |wid, projects| "window #{wid} claimed by: #{projects.join(", ")}" } + ["fix: #{fix}"]
        add_row("state-window-ids", "fail", "state: duplicate window IDs detected", fix: fix, hints: hints)
      else
        add_row("state-window-ids", "ok", "state: no duplicate window IDs")
      end
    end

    # Warns about a promote that stopped part way: `CheckoutMove` keeps the
    # user's work under a private ref that `git stash list` does not show, so
    # this is where a person finds it. Read-only; the ref is never deleted.
    def check_promote_snapshots
      return unless @project_catalog && @git

      projects = @project_catalog.all.select { |project| project.vcs == "git" }.uniq(&:id)
      found = 0
      unread = 0
      projects.each do |project|
        refs = @git.refs_under(project.path, CheckoutMove::REF_PREFIX)
        if refs.nil?
          add_row("promote-snapshot", "skipped", "promote snapshots for #{project.name} (could not be checked, skipped)", project: project.name)
          unread += 1
          next
        end
        next if refs.empty?
        found += refs.size
        hints = refs.first(5).flat_map do |entry|
          ["#{entry[:ref]} (#{entry[:date]})"] +
            CheckoutMove.leftover_commands(project.path, entry[:ref], entry[:sha]).map { |command| "  #{command}" }
        end
        hints << "and #{refs.size - 5} more: git -C #{Shellwords.escape(project.path)} for-each-ref #{CheckoutMove::REF_PREFIX}" if refs.size > 5
        fix = "run the apply command and check the work; delete the ref with the update-ref command only once the apply succeeded"
        add_row("promote-snapshot", "warn",
          "#{project.name}: #{refs.size} leftover promote snapshot#{"s" if refs.size > 1} (a promote stopped part way; your work is in the ref)",
          fix: fix, hints: hints + ["fix: #{fix}"], project: project.name)
      end
      add_row("promote-snapshot", "ok", "promote snapshots: none left behind") if found.zero? && unread.zero? && projects.any?
    rescue Workspace::Error, SystemCallError, IOError => e
      add_row("promote-snapshot", "skipped", "promote snapshots (could not be checked: #{e.message}, skipped)")
    end

    def check_session_monitoring
      project = @project_detector.detect(@working_dir)
      unless project
        add_row("session-monitoring", "skipped", "session monitoring (not inside a workspace project, skipped)")
        return
      end

      all_capable = AgentProvider.all.select { |p| p.supports_hooks? && on_path?(p, project) }
      user_capable, capable = all_capable.partition(&:user_scoped?)
      if all_capable.empty?
        add_row("hooks", "skipped", "session monitoring hooks (no hook-capable agent detected, skipped)", project: project)
      elsif capable.any? { |p| @hook_installer.installed?(p, @working_dir, HookInstaller::HOOK_COMMAND) }
        add_row("hooks", "ok", "session monitoring hooks installed for #{project}", project: project)
      elsif capable.any?
        add_row("hooks", "fail", "session monitoring hooks not installed for #{project}",
          fix: "run 'workspace init' from the project directory", fix_command: "workspace init", project: project)
      end
      user_capable.each { |provider| check_user_hooks(provider, project) }

      agent_running = @config.agent_running?(project)
      if agent_running
        add_row("agent", "ok", "session monitor agent running for #{project}", project: project)
      else
        command = "workspace agentd --name #{project}"
        add_row("agent", "fail", "session monitor agent not running for #{project}",
          fix: "run '#{command}' (workspace launch now does this automatically)", fix_command: command, project: project)
      end

      check_worktree_lock_hooks(capable, project) unless capable.empty?
      check_statusline(capable, project)
      check_scraped_pane_context(project) if agent_running
      check_pipeline_config(project)
      check_permission_policy(project)
      check_plans(project)
    end

    # An agent whose hooks live in its own user-level config (Codex) is
    # checked once, not per project. Missing hooks only leave its panes on
    # pane activity, so this warns rather than counting as an issue. Whether
    # the agent trusts them can't be read from outside, so the hint says how.
    def check_user_hooks(provider, project)
      id = "hooks-#{provider.key}"
      return if @rows.any? { |row| row[:id] == id }

      if @hooks_config && !@hooks_config.install_user_hooks?(provider)
        path = @hook_installer.settings_path_for(provider, @working_dir)
        message = "#{provider.label} hooks turned off by config (codex.hooks.install is false; start leaves #{path} alone)"
        hints = ["workspace config set codex.hooks.install true"]
        if @hook_installer.installed?(provider, @working_dir, HookInstaller::HOOK_COMMAND)
          message += ", but hooks from an earlier install are still there"
          hints << "workspace hooks uninstall --agent #{provider.key}"
        end
        add_row(id, "ok", message, hints: hints, project: project)
        return
      end

      path = @hook_installer.settings_path_for(provider, @working_dir)
      if @hook_installer.installed?(provider, @working_dir, HookInstaller::HOOK_COMMAND)
        add_row(id, "ok", "#{provider.label} hooks installed in #{path}", hints: [provider.hook_trust_hint].compact, project: project)
      else
        add_row(id, "warn", "#{provider.label} hooks not installed in #{path} (its panes are watched by activity only)",
          fix: "run 'workspace doctor --fix'", fix_command: "workspace doctor --fix", project: project)
      end
    rescue Workspace::Error => e
      add_row(id, "warn", "#{provider.label} hooks can't be checked: #{e.message}", project: project)
    end

    # Warns rather than counting as an issue: a status line not routed
    # through workspace only means context usage can't be read (`handoff
    # check`, `sessions --json` report the reason and this same fix), not
    # that anything else is broken. Providers whose context is scraped from
    # their own panes (Codex) have no status line to route, so when no
    # statusLine-capable agent is on PATH they are reported as read instead
    # of warned about with the Claude-centric routing fix.
    def check_statusline(capable, project)
      statusline_capable = capable.select(&:supports_statusline?)
      if statusline_capable.empty?
        scraped_context_providers(project).each do |provider|
          add_row("statusline", "ok", "#{provider.label} context usage read from its own pane (no statusLine to route)", project: project)
        end
        return
      end

      shadow = statusline_capable.each_with_object([]) do |provider, shadows|
        command = @hook_installer.local_statusline_command(provider, @working_dir)
        shadows << [provider, command] if command && !command.to_s.empty? && command != HookInstaller::STATUSLINE_COMMAND
      end.first
      if shadow
        provider, command = shadow
        local_path = @hook_installer.local_settings_path_for(provider, @working_dir)
        add_row("statusline", "warn", "statusLine shadowed by #{local_path} (routes through \"#{command}\" there)",
          fix: "remove the statusLine entry from #{local_path}", project: project)
        return
      end

      if statusline_capable.any? { |p| @hook_installer.statusline_installed?(p, @working_dir, HookInstaller::STATUSLINE_COMMAND) }
        add_row("statusline", "ok", "statusLine routed through workspace", project: project)
      else
        add_row("statusline", "warn", "statusLine not routed through workspace (context usage can't be read)",
          fix: "run 'workspace doctor --fix'", fix_command: "workspace doctor --fix", project: project)
      end
    end

    # Diagnoses the context readability of each pane whose agent workspace
    # reads by scraping the pane itself (Codex), from the session monitor's
    # own readings, so a pane whose footer no longer matches the pattern is
    # found here rather than only surfacing in `sessions --json`. The
    # statusLine check above covers the agents workspace routes (Claude
    # Code); this covers the rest. Warns rather than counting as an issue,
    # like the statusLine check; a daemon that can't be asked (not running,
    # not answering) is already reported by the agent check above.
    def check_scraped_pane_context(project)
      return unless @snapshot_client

      snapshot = begin
        @snapshot_client.fetch(project)
      rescue Workspace::Error
        return
      end
      scraped = (snapshot["panes"] || []).filter_map do |pane|
        provider = pane["kind"] && AgentProvider.find(pane["kind"])
        next unless provider&.context_pattern
        next unless pane.key?("context_pct") || pane.key?("context_error")
        [provider, pane]
      end
      scraped.group_by(&:first).each do |provider, pairs|
        panes = pairs.map(&:last)
        readable = panes.select { |pane| pane["context_error"].nil? && !pane["context_pct"].nil? }
        if readable.any?
          detail = readable.map { |pane| "pane #{pane["window"] || 0}.#{pane["index"]} (#{pane["context_pct"]}% used)" }.join(", ")
          add_row("context-#{provider.key}", "ok", "#{provider.label} context usage read from #{detail}", project: project)
        end
        panes.reject { |pane| pane["context_error"].nil? }.each do |pane|
          hint = ContextReasons.fix_hint(pane["kind"])
          add_row("context-#{provider.key}", "warn", "#{provider.label} context usage unreadable on pane #{pane["window"] || 0}.#{pane["index"]} (#{pane["context_error"]})",
            fix: hint, hints: [hint], project: project)
        end
      end
    end

    # A bad `timeout:` in the project's pipeline config would otherwise only
    # surface as the agent daemon silently exiting at startup (launch already
    # warns about that); doctor gives an operator a standing check for it.
    def check_pipeline_config(project)
      path = @config.project_config_path(project)
      return unless File.exist?(path)

      stages = @pipeline_config.stages_for(project)
      if stages
        add_row("pipeline-config", "ok", "pipeline config valid for #{project}", project: project)
        add_row("pipeline-deprecated", "warn", "pipeline is deprecated and will be removed in a later release; use `workspace workflow` (see `workspace workflow --help`)", project: project)
      elsif @pipeline_config.declared_but_empty?(project)
        add_row("pipeline-config", "warn", "pipeline config for #{project} has no panes; it won't start a pipeline", project: project)
      end
      @pipeline_config.literal_sentinel_warnings(project).each do |warning|
        add_row("pipeline-sentinel", "warn", warning, project: project)
      end
    rescue Workspace::Error => e
      add_row("pipeline-config", "fail", "pipeline config invalid for #{project}", hints: [e.message], project: project)
    end

    # The permission settings a policy is built from: ok when none are set or all parse, fail with the
    # parse message when one doesn't (the policy then decides nothing), warn on `default: allow` with no `deny` rule.
    def check_permission_policy(project)
      return unless @permission_policy_config

      found = @permission_policy_config.check(workspace: project, project: nil)
      hints = []
      hints << AgentProvider.find("codex").hook_trust_hint if @main_agent&.kind(project) == "codex"
      if found[:error]
        add_row("permission-policy", "fail", "permission policy invalid for #{project}: #{found[:error]}",
          fix: "workspace config validate --name #{project}", fix_label: "check", hints: ["check: workspace config validate --name #{project}"] + hints, project: project)
      elsif !found[:configured]
        add_row("permission-policy", "ok", "no permission policy configured for #{project}", project: project)
      elsif found[:allow_without_deny]
        add_row("permission-policy", "warn", "permission policy for #{project} has default allow and no deny rule: every tool call no rule names is allowed",
          hints: ["fix: add deny rules under agent.permissions.rules, or set agent.permissions.default to ask"] + hints, project: project)
      else
        add_row("permission-policy", "ok", "permission policy valid for #{project}", hints: hints, project: project)
      end
    rescue Workspace::Error, SystemCallError => e
      add_row("permission-policy", "fail", "permission policy for #{project} can't be read: #{e.message}", hints: ["check: workspace config validate --name #{project}"], project: project)
    end

    # Warns, and adds nothing when all is well. Two states of a plan point at a session that
    # disagrees with it: a paused plan whose owner pane is still working, and a `[~]` task in a
    # workspace with no session (the plan's `stopped` state; a paused plan reads `paused` instead).
    # A plan that can't be read is not worth failing doctor over.
    def check_plans(project)
      return unless @plan

      @plan.rows(all: true).select { |row| row["project"] == project && row["exists"] }.each do |row|
        if row["status"] == "paused" && row["pane_state"] == "working"
          add_row("plan", "warn", "plan for #{row["workspace"]} is paused, but its owner pane #{row["owner_pane"]} is working",
            fix: "tell that agent to stop, or run 'workspace plan start --name #{row["workspace"]}' to let it go on", project: project)
        elsif row["state"] == "stopped" && row.dig("counts", "in_progress").to_i.positive?
          add_row("plan", "warn", "plan for #{row["workspace"]} has a task in progress ([~]) but the workspace has no session",
            fix: "run 'workspace plan start --name #{row["workspace"]}' to resume the plan, or change the task back to [ ] in #{row["path"]}",
            project: project)
        end
      end
    rescue
      nil
    end

    # A worktree without hooks only loses edit-lock enforcement (advisory
    # elsewhere still applies via `workspace lock`), so this warns rather than
    # failing doctor.
    def check_worktree_lock_hooks(capable, project)
      return unless @git

      worktrees = @git.list_worktrees(repo: @working_dir).select { |path| File.directory?(path) }
      return if worktrees.empty?

      missing = worktrees.reject { |path| capable.any? { |p| @hook_installer.installed?(p, path, HookInstaller::HOOK_COMMAND) } }
      if missing.empty?
        add_row("edit-lock-hooks", "ok", "edit lock hooks installed in every worktree", project: project)
      else
        add_row("edit-lock-hooks", "warn", "edit lock hooks missing in #{missing.size} worktree(s): #{missing.map { |path| short_worktree_label(path, worktrees) }.join(", ")}",
          fix: "run 'workspace init' from each worktree listed above", fix_command: "workspace init", project: project)
      end
    rescue Workspace::Error, SystemCallError
      # git unavailable or not a repo here; the hooks check above already
      # covers @working_dir, so skipping the rest is not worth failing over.
    end

    # Shortens a worktree path to its basename for display, unless another
    # worktree in the list shares that basename, in which case the full path
    # is kept to avoid ambiguity.
    def short_worktree_label(path, all_worktrees)
      basename = File.basename(path)
      collides = all_worktrees.any? { |other| other != path && File.basename(other) == basename }
      collides ? path : basename
    end

    def check_command(name, version_flag: "--version", version_pattern: /(\d+)/, min_major: nil, install_hint: nil, install_command: nil)
      output = @command_probe.call(name, version_flag)
      return {found: false, install_hint: install_hint, install_command: install_command} if output.nil?

      version_str = nil
      major = nil
      if version_flag
        match = output.strip.match(version_pattern)
        if match
          major = match[1].to_i
          version_str = "#{major}+"
        end
      end

      if min_major && major && major < min_major
        return {found: true, version: version_str, outdated: true, min_version: "#{min_major}+", install_hint: install_hint, install_command: install_command}
      end

      {found: true, version: version_str}
    end

    def check_app(name, bundle_id:, install_hint:)
      if @app_probe.call(bundle_id)
        {found: true}
      else
        {found: false, install_hint: install_hint}
      end
    end
  end
end
