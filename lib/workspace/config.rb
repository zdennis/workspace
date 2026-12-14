require "fileutils"
require "socket"

module Workspace
  # Centralizes all path constants and configuration for the workspace CLI.
  class Config
    # Cap for socket paths: macOS sockaddr_un allows 104 bytes for the full
    # expanded path, so agent socket paths are kept under this with headroom.
    # A project name that is one safe directory name: it starts with a letter, digit or underscore, so
    # never `.` or `..`, and holds no separator.
    PROJECT_DIR_NAME = /\A[A-Za-z0-9_][A-Za-z0-9._-]{0,127}\z/
    MAX_SOCKET_PATH_BYTES = 100

    # Cap for the log filename component: macOS NAME_MAX allows 255 bytes per
    # path component (the log path itself is not length-limited).
    MAX_LOG_PATH_BYTES = 250

    # @param workspace_dir [String] override for the workspace installation directory
    def initialize(workspace_dir: nil)
      @workspace_dir = workspace_dir || File.expand_path("../..", __dir__)
    end

    # @return [String] the workspace installation directory
    attr_reader :workspace_dir

    # @return [String] path to the tmuxinator config directory
    def tmuxinator_dir
      File.expand_path("~/.config/tmuxinator")
    end

    # @return [String] path to the JSON state file
    def state_file
      File.expand_path("~/.workspace-state.json")
    end

    # @return [String] path to the event log file
    def event_log_file
      File.expand_path("~/.workspace-events.jsonl")
    end

    # @return [String] path to the shipped default tmuxinator template set (until the library resolves it)
    def templates_dir
      File.join(workspace_dir, "lib", "library", "template", "default")
    end

    # @return [String] path to the workspace config directory
    def workspace_config_dir
      File.expand_path("~/.config/workspace")
    end

    # @return [String] path to the per-project workspace config directory
    def workspace_projects_dir
      File.join(workspace_config_dir, "projects")
    end

    # @param name [String] the workspace name
    # @return [String] path to the project's workspace config file
    def project_config_path(name)
      File.join(workspace_projects_dir, "#{name}.yml")
    end

    # @return [String] path to the project groups directory, one `<slug>.yml` each
    def groups_dir
      File.join(workspace_config_dir, "groups")
    end

    # @param slug [String] the group slug
    # @return [String] path to the group's file
    def group_path(slug)
      File.join(groups_dir, "#{slug}.yml")
    end

    # @return [String] path to the library of named plays and prompts (`library`)
    def library_dir
      File.join(workspace_config_dir, "library")
    end

    # @return [String] path to the library entries that ship with workspace (the instruction packs)
    def builtin_library_dir
      File.join(workspace_dir, "lib", "library")
    end

    # @return [String] path to the user's workflow definitions, one `<id>.yml` each
    def workflows_dir
      File.join(workspace_config_dir, "workflows")
    end

    # A project's workflow definitions, in the user's config and never in a repository.
    #
    # @param name [String] the project's name
    # @return [String, nil] `projects/NAME/workflows`, or nil when NAME could not be one directory under
    #   `projects/` (a separator, a leading dot, control or other odd characters)
    def project_workflows_dir(name)
      return nil unless name.is_a?(String) && PROJECT_DIR_NAME.match?(name)
      File.join(workspace_projects_dir, name, "workflows")
    end

    # @return [String] path to the workflow presets that ship with workspace
    def builtin_workflows_dir
      File.join(workspace_dir, "lib", "workflows")
    end

    # Handoff files carry one pipeline stage's output to the next, so they live
    # under the user's own config directory rather than in shared /tmp.
    #
    # @return [String] path to the directory holding pipeline handoff files
    def handoff_dir
      File.join(workspace_config_dir, "handoffs")
    end

    # Socket files live outside /tmp so they are never touched by OS temp-file
    # sweeps (macOS clears /tmp files older than 3 days; a reboot wipes it).
    #
    # @return [String] path to the directory holding the agent's runtime socket files
    def socket_dir
      dir = run_dir
      FileUtils.mkdir_p(dir)
      dir
    end

    # @return [String] path to the agent's runtime directory, created on first use by {#socket_dir}
    def run_dir
      File.expand_path("~/.local/workspace/run")
    end

    # @return [String] path to the directory where work-coordinator stores its sockets
    def work_coordinator_run_dir
      File.expand_path("~/.local/run/work-coordinator")
    end

    # @param name [String] the workspace name
    # @return [String] path to the agent's own Unix socket
    def agent_socket_path(name)
      agent_file_path(name, ".sock", MAX_SOCKET_PATH_BYTES)
    end

    # @param name [String] the workspace name
    # @return [String] path to the agent's daemon log file, when launched in the background
    def agent_log_path(name)
      agent_file_path(name, ".log", MAX_LOG_PATH_BYTES, component_only: true)
    end

    # Held while `agentd --ensure` checks for, starts, and waits on a daemon,
    # so concurrent callers never start two.
    #
    # @param name [String] the workspace name
    # @return [String] path to the lock file guarding daemon startup
    def agent_lock_path(name)
      agent_file_path(name, ".lock", MAX_LOG_PATH_BYTES, component_only: true)
    end

    # @param name [String] the workspace name
    # @return [Boolean] whether an agent is currently listening on this workspace's socket
    def agent_running?(name)
      UNIXSocket.open(agent_socket_path(name), &:close)
      true
    rescue SystemCallError, ArgumentError
      false
    end

    # State that outlives the agent process lives under the XDG state
    # directory rather than in /tmp, where a reboot would take it.
    #
    # @return [String] path to workspace's own XDG state directory
    def state_dir
      File.join(File.expand_path(ENV.fetch("XDG_STATE_HOME", "~/.local/state")), "workspace")
    end

    # @param name [String] the workspace name
    # @return [String] path to the project's pipeline state directory
    def pipeline_state_dir(name)
      File.join(state_dir, name)
    end

    # Lock files are shared across every worktree of a repository, so they are
    # keyed by namespace rather than by workspace name.
    #
    # @return [String] path to the directory holding per-namespace lock stores
    def lock_dir
      File.join(state_dir, "locks")
    end

    # @param name [String] the workspace name
    # @return [String] path to the project's persisted pipeline state file
    def pipeline_state_path(name)
      File.join(pipeline_state_dir(name), "pipeline.json")
    end

    # Dotted, like {#task_dir}, so no workspace name (whose state directory sits
    # beside it) can produce it.
    #
    # @return [String] path to the directory holding one JSON file per inbox scope
    def inbox_dir
      File.join(state_dir, ".inbox")
    end

    # Dotted, like {#inbox_dir}, so no workspace name can produce it. Holds the digest's `situations.json`.
    #
    # @return [String] path to the directory holding the digest's state
    def digest_dir
      File.join(state_dir, ".digest")
    end

    # Dotted, like {#inbox_dir}, so no workspace name can produce it. Holds the lock files `spine set`
    # takes per workspace; the notes directory never holds one.
    #
    # @return [String] path to the directory holding one lock file per workspace
    def spine_lock_dir
      File.join(state_dir, ".spine")
    end

    # Dotted, like {#inbox_dir}, so no workspace name can produce it. Holds one log per
    # `relaunch` that went on in the background (`<time>-<pid>.log`): what the detached run printed,
    # a `<name>.pid` record per workspace it is relaunching, its `relaunch.lock`,
    # and the line its exit added.
    #
    # @return [String] path to the directory holding the background relaunch logs
    def relaunch_log_dir
      File.join(state_dir, ".relaunch")
    end

    # @param kind [String] `"workspace"`, `"project"` or `"global"`
    # @param key [String, nil] the workspace name; for a project the realpath of
    #   its git common dir (or its name when it has none); unused for global
    # @param name [String, nil] a project's display name, for the readable part of its file name
    # @return [String] path to the scope's inbox file; a project's is slugged as
    #   {LockNamespace} slugs its lock directory
    def inbox_path(kind, key = nil, name: nil)
      case kind
      when "global"
        File.join(inbox_dir, "global.json")
      when "workspace"
        raise ArgumentError, "invalid workspace name #{key.inspect}" if key.to_s.empty? || key.include?("/") || key.start_with?(".")
        File.join(inbox_dir, "workspace", "#{key}.json")
      when "project"
        raise ArgumentError, "invalid project key #{key.inspect}" if key.to_s.empty?
        slug = (name || key).to_s.gsub(/[^A-Za-z0-9_-]+/, "-").gsub(/-{2,}/, "-").gsub(/^-|-$/, "")
        slug = "namespace" if slug.empty?
        require "digest"
        File.join(inbox_dir, "project", "#{slug}-#{Digest::SHA1.hexdigest(key.to_s)[0, 12]}.json")
      else
        raise ArgumentError, "unknown inbox scope kind #{kind.inspect}"
      end
    end

    # @return [String] path to the JSON file of acknowledged derived inbox items
    def inbox_acks_path
      File.join(inbox_dir, "acks.json")
    end

    # @return [String] path to the JSON store of per-pane context-window readings
    def context_store_path
      File.join(state_dir, "context.json")
    end

    # Dotted, so no workspace name (whose state directory sits beside it) can produce it.
    #
    # @return [String] path to the directory holding one JSON file per task
    def task_dir
      File.join(state_dir, ".tasks")
    end

    # Dotted, like {#task_dir}, so no workspace name can produce it. A run
    # that holds locks is alive while its `<run id>.json` here is not finished.
    #
    # @return [String] path to the directory holding one JSON file per workflow run
    def workflow_runs_dir
      File.join(state_dir, ".workflows", "runs")
    end

    # The log of workflow history lines that could not be written, one JSON line each.
    #
    # @return [String] path to the event errors log
    def workflow_event_errors_path
      File.join(state_dir, ".workflows", "event-errors.log")
    end

    # The file the launchd sweep entry writes its output to.
    #
    # @return [String] path to `sweep.log` in the state directory
    def sweep_log_path
      File.join(state_dir, "sweep.log")
    end

    # Finished runs are moved here, so the runs directory holds only runs still going.
    #
    # @return [String] path to the directory holding finished workflow runs
    def workflow_archive_dir
      File.join(state_dir, ".workflows", "archive")
    end

    # Copies of each attempt's prompt, check log and outputs, one directory per run, kept while the run's
    # archive entry is, unless `workflows.archive.keep_evidence` prunes it first (see {WorkflowEvidence}).
    #
    # @return [String] path to the directory holding workflow evidence
    def workflow_evidence_dir
      File.join(state_dir, ".workflows", "evidence")
    end

    # One summary line per finished run, appended and never rewritten (see {WorkflowRunSummaryLog}).
    #
    # @return [String] path to `runs-summary.jsonl`
    def workflow_runs_summary_path
      File.join(state_dir, ".workflows", "runs-summary.jsonl")
    end

    # The lock the keeper takes, without waiting, while it prunes the archive (see {WorkflowArchiveKeeper}).
    #
    # @return [String] path to `archive-prune.lock`
    def workflow_archive_prune_lock_path
      File.join(state_dir, ".workflows", "archive-prune.lock")
    end

    # The record of the last sweep pass and the last unfiltered one.
    #
    # @return [String] path to `sweep-last.json`
    def workflow_sweep_last_path
      File.join(state_dir, ".workflows", "sweep-last.json")
    end

    # The daemon's heartbeat: the time of its last beat, one file for the machine.
    #
    # @return [String] path to the heartbeat file
    def workflow_heartbeat_path
      File.join(state_dir, ".workflows", "heartbeat")
    end

    # Spans in which the heartbeat went unbeaten, one JSON line each.
    #
    # @return [String] path to the machine downtime file
    def workflow_downtime_path
      File.join(state_dir, ".workflows", "downtime.jsonl")
    end

    # Dotted, like {#task_dir}, so no workspace name can produce it. Each agent
    # daemon appends its hook events to `<workspace>.jsonl` here.
    #
    # @return [String] path to the directory holding every daemon's hook event file
    def hook_events_dir
      File.join(state_dir, ".events")
    end

    # Dotted, like {#task_dir}, so no workspace name can produce it. Holds one render record per
    # tmuxinator config (see {TmuxinatorConfigWriter}).
    #
    # @return [String] path to the directory of render records
    def render_state_dir
      File.join(state_dir, ".render")
    end

    # Holds one directory per batch of tmuxinator config backups, each with its `manifest.json`. `backups`
    # is not a workspace-name-shaped directory of its own, so no workspace's state directory collides with it.
    #
    # @return [String] path to the directory of tmuxinator backup batches
    def tmuxinator_backups_dir
      File.join(state_dir, "backups", "tmuxinator")
    end

    # Dotted, like {#task_dir}, so no workspace name can produce it. Holds one journal per rename under way.
    #
    # @return [String] path to the directory of rename journals
    def rename_journal_dir
      File.join(state_dir, ".renames")
    end

    # @param name [String] the workspace's old name
    # @return [String] path to the journal of its rename
    def rename_journal_path(name)
      File.join(rename_journal_dir, "#{name}.json")
    end

    # @return [String] path to the JSON file binding tmux panes to a run, review or play
    def pane_bindings_path
      File.join(state_dir, "bindings.json")
    end

    # @param name [String] the workspace name
    # @return [String] path to the workspace's recorded-question store
    def ask_state_path(name)
      File.join(pipeline_state_dir(name), "asks.json")
    end

    # @param name [String] the workspace name
    # @return [String] path to the workspace's queue of prompts waiting for a pane to be idle
    def prompt_queue_path(name)
      File.join(pipeline_state_dir(name), "prompt-queue.json")
    end

    # @param name [String] the workspace name
    # @return [String] path to the workspace's work queue of pending items
    def work_queue_path(name)
      File.join(pipeline_state_dir(name), "work-queue.json")
    end

    # @param name [String] the workspace name
    # @return [String] path to the workspace's log of finished work queue items
    def work_queue_history_path(name)
      File.join(pipeline_state_dir(name), "work-queue-history.jsonl")
    end

    # @param name [String] the project name
    # @return [String] path to the project's queue of pending items
    def project_work_queue_path(name)
      File.join(project_queue_dir(name), "work-queue.json")
    end

    # @param name [String] the project name
    # @return [String] path to the project's log of finished work queue items
    def project_work_queue_history_path(name)
      File.join(project_queue_dir(name), "work-queue-history.jsonl")
    end

    # @return [Array<String>] the projects that have a work queue file, sorted; read from the state directory alone
    def project_work_queue_names
      Dir.glob("*/work-queue.json", File::FNM_DOTMATCH, base: projects_state_dir).map { |path| File.dirname(path) }.reject { |name| name == "." }.sort
    end

    # @param name [String] the workspace name
    # @return [String] path to the workspace's record of panes waiting for an agent recovery
    def agent_recovery_path(name)
      File.join(pipeline_state_dir(name), "agent-recovery.json")
    end

    # @return [String] path to the work-coordinator main socket
    def work_coordinator_socket
      File.join(work_coordinator_run_dir, "work-coordinator.sock")
    end

    # @return [String] path to the work-coordinator status socket
    def work_coordinator_status_socket
      File.join(work_coordinator_run_dir, "work-coordinator-status.sock")
    end

    # @return [String] the window-tool binary name
    def window_tool
      "window-tool"
    end

    # @param name [String] the project name
    # @return [String] path to the tmuxinator config file for the given project
    def config_path_for(name)
      File.join(tmuxinator_dir, "workspace.#{name}.yml")
    end

    # @return [String] path to the directory that stores run-result files
    def run_results_dir
      File.expand_path("~/.workspace-runs")
    end

    # @param uuid [String]
    # @return [String]
    def run_result_path(uuid)
      File.join(run_results_dir, "#{uuid}.json")
    end

    # @param uuid [String]
    # @return [String]
    def run_stdout_path(uuid)
      File.join(run_results_dir, "#{uuid}.stdout")
    end

    # @param uuid [String]
    # @return [String]
    def run_stderr_path(uuid)
      File.join(run_results_dir, "#{uuid}.stderr")
    end

    private

    # A project's queue state lives in its own project-namespaced directory,
    # deliberately not under {#pipeline_state_dir}: a project's name is often
    # its main member's workspace name, so project `X` and workspace `X` would
    # share one file. It is keyed by the project's name rather than the opaque
    # {ProjectCatalog} id so the path stays stable and human-findable.
    #
    # @param name [String] the project name
    # @return [String] path to the project's queue state directory
    def project_queue_dir(name)
      File.join(projects_state_dir, name)
    end

    def projects_state_dir
      File.join(state_dir, "projects")
    end

    # Builds the agent's per-name runtime file path ("workspace-<name><ext>")
    # under the socket directory. Short names keep their literal path; long
    # names are truncated and suffixed with a deterministic SHA-256 prefix so
    # distinct names still map to distinct files.
    #
    # Length caps keep the path within what the OS accepts: macOS caps unix
    # socket paths at 104 bytes (sockaddr_un, a full-path limit) and file
    # names at 255 bytes (NAME_MAX, a per-component limit). When +component_only+
    # is false the cap applies to the full expanded path, otherwise only to
    # the filename component.
    #
    # @param name [String] the workspace name
    # @param ext [String] the file extension, including the leading dot
    # @param limit [Integer] maximum byte length of the capped portion
    # @param component_only [Boolean] cap the filename component rather than
    #   the full path
    # @raise [Workspace::Error] when the socket directory is too deep for
    #   even the minimal hashed path to fit within +limit+
    # @return [String] the length-capped file path
    def agent_file_path(name, ext, limit, component_only: false)
      dir = socket_dir
      filename = "workspace-#{name}#{ext}"
      path = File.join(dir, filename)
      return path if capped_bytesize(path, filename, component_only) <= limit

      require "digest"
      hash = Digest::SHA256.hexdigest(name)[0, 10]
      min_filename = "workspace-#{hash}#{ext}"
      min_path = File.join(dir, min_filename)
      min_bytesize = capped_bytesize(min_path, min_filename, component_only)
      if min_bytesize > limit
        raise Workspace::Error,
          "socket dir is too deep for an agent file to fit within #{limit} bytes: #{dir}"
      end

      name_budget = limit - min_bytesize - 1
      return min_path if name_budget < 1

      truncated = truncate_to_bytes(name, name_budget)
      File.join(dir, "workspace-#{truncated}-#{hash}#{ext}")
    end

    # Returns the byte size the length cap applies to: the full path, or just
    # its filename component.
    def capped_bytesize(path, filename, component_only)
      component_only ? filename.bytesize : path.bytesize
    end

    # Truncates +string+ to at most +budget+ bytes without splitting a
    # multibyte character (an invalid-encoding filename would fail to create).
    def truncate_to_bytes(string, budget)
      truncated = +""
      string.each_char do |char|
        break if truncated.bytesize + char.bytesize > budget

        truncated << char
      end
      truncated
    end
  end
end
