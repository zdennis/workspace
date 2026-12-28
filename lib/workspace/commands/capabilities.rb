require "json"

module Workspace
  module Commands
    # Prints what this CLI can do, so a caller can ask instead of comparing
    # version numbers. Cheap and offline: it reads constants, config paths and
    # the PATH, and never starts a process or touches git, tmux or a daemon.
    class Capabilities
      # Feature name to integer revision; 0 means this CLI doesn't have it. A
      # revision goes up when the feature's output changes in a way a reader
      # must handle. Names that are 0 are listed so a caller sees them
      # explicitly; the item that adds the feature raises it to 1.
      FEATURES = {
        "envelope" => 1,
        "error_codes" => 1,
        "name_scope" => 1,
        "name_suffix" => 1,
        "no_input" => 1,
        "action_json" => 1,
        "sessions" => 8,
        "locks_json" => 2,
        "git_facts" => 1,
        "prune_safe" => 3,
        "snapshot" => 7,
        "waiting_detail" => 1,
        "events_follow" => 1,
        "events_limit" => 1,
        "events_tool_input" => 1,
        "events_permission_wait" => 1,
        "digest" => 1,
        "cockpit" => 1,
        "actions_manifest" => 0,
        "agent_send" => 1,
        "agent_spawn" => 1,
        "spawn_cleanup" => 2,
        "focus_pane" => 1,
        "focus_cycle" => 1,
        "focus_chain" => 1,
        "state_done" => 1,
        "doctor_json" => 1,
        "daemon_control" => 5,
        "daemon_watch" => 1,
        "config_json" => 2,
        "config_scopes" => 2,
        "config_list" => 1,
        "tmux_show" => 1,
        "tasks" => 1,
        "event_emitters" => 2,
        "ui_open" => 5,
        "ui_status" => 1,
        "pane_bindings" => 3,
        "library" => 6,
        "library_play" => 3,
        "library_recipes" => 2,
        "library_copy" => 4,
        "library_installed" => 1,
        "instructions" => 1,
        "restore" => 1,
        "workflow" => 80,
        "workflow_trace" => 2,
        "workflow_events_follow" => 2,
        "window_state" => 1,
        "window_position" => 1,
        "cleanup_dry_run" => 1,
        "cleanup_leftovers" => 1,
        "notes" => 2,
        "start_packs" => 2,
        "start_agent" => 1,
        "agent_commands" => 1,
        "ahead_of_base" => 1,
        "agent_executables" => 1,
        "agent_pane_refresh" => 1,
        "start_plan" => 1,
        "handoff_auto" => 2,
        "handoff_codex" => 1,
        "handoff_wait" => 1,
        "dev_queue" => 2,
        "dev_down_holder" => 1,
        "plan" => 8,
        "ticket" => 2,
        "skills" => 1,
        "template" => 1,
        "project_defaults" => 1,
        "bundle" => 1,
        "goal" => 3,
        "work" => 1,
        "next" => 1,
        "work_queue" => 10,
        "spine" => 3,
        "spine_eval" => 3,
        "spine_set" => 3,
        "spine_verify" => 1,
        "spine_start" => 3,
        "spine_fanout" => 1,
        "spine_check" => 1,
        "spine_goal" => 1,
        "spine_init" => 2,
        "spine_pack" => 4,
        "spine_report" => 1,
        "pr_create" => 2,
        "pr_feedback" => 1,
        "rebase" => 4,
        "inbox" => 6,
        "ask_withdraw" => 1,
        "ask_deliver" => 1,
        "review" => 1,
        "review_patch" => 1,
        "add_json" => 1,
        "plan_progress" => 1,
        "spine_events" => 2,
        "plan_review_pack" => 1,
        "agent_status" => 1,
        "agent_queue" => 2,
        "agent_recovery" => 1,
        "ai_restart" => 1,
        "ai_monitor" => 1,
        "agent_send_interrupt" => 1,
        "plan_tasks" => 3,
        "agent_hooks" => 1,
        "codex_waiting" => 1,
        "projects_multi" => 1,
        "json_envelope" => 1,
        "remove" => 1,
        "lifecycle_current" => 1,
        "promote" => 1,
        "go" => 7,
        "bookkeeping_excluded" => 1,
        "split_cwd" => 1,
        "launch_prompt_status" => 1,
        "kill_branches" => 1,
        "rename" => 1,
        "help_json" => 1,
        "step_expect_fail" => 1,
        "step_check_ids" => 1,
        "capture_json" => 1,
        "capture_follow" => 1,
        "fan_out" => 1
      }.freeze

      # The exit statuses commands use, by meaning.
      EXIT_CODES = {
        "ok" => 0,
        "failed" => 1,
        "not_submitted" => 2,
        "partial" => 3,
        "lock_cleared" => 4,
        "timeout" => 75
      }.freeze

      # Dependency key to the executable name looked up on the PATH.
      DEPENDENCIES = {
        "window_tool" => "window-tool",
        "gh" => "gh",
        "tmux" => "tmux"
      }.freeze

      # @param config [Workspace::Config] source of the event log and run directory paths
      # @param path_env [String, nil] the PATH to search for dependencies
      # @param output [IO] output stream
      def initialize(config:, path_env: ENV["PATH"], output: $stdout)
        @config = config
        @path_env = path_env.to_s
        @output = output
      end

      # @param json [Boolean] print one JSON document instead of text
      # @return [void]
      def call(json: false)
        json ? @output.puts(JSON.generate(document)) : print_text
      end

      private

      def document
        {
          "schema_version" => JsonEnvelope::SCHEMA_VERSION,
          "ok" => true,
          "version" => Workspace::VERSION,
          "features" => FEATURES,
          "exit_codes" => EXIT_CODES,
          "paths" => {"event_log" => @config.event_log_file, "hook_events" => @config.hook_events_dir, "run_dir" => @config.run_dir, "library" => @config.library_dir},
          "dependencies" => dependencies.transform_values { |path| {"path" => path} }
        }
      end

      def dependencies
        DEPENDENCIES.transform_values { |exe| find_executable(exe) }
      end

      def find_executable(exe)
        @path_env.split(File::PATH_SEPARATOR).reject(&:empty?).each do |dir|
          candidate = File.join(dir, exe)
          return candidate if File.file?(candidate) && File.executable?(candidate)
        end
        nil
      end

      def print_text
        @output.puts "workspace #{Workspace::VERSION}"
        @output.puts
        @output.puts "features (0 = not available):"
        width = FEATURES.keys.map(&:length).max + 1
        FEATURES.each { |name, revision| @output.puts "  #{name.ljust(width)}#{revision}" }
        @output.puts
        @output.puts "dependencies:"
        dependencies.each { |name, path| @output.puts "  #{DEPENDENCIES.fetch(name).ljust(12)}#{path || "not found"}" }
      end
    end
  end
end
