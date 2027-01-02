module Workspace
  # The help page of each verb of the commands that share one option parser.
  # Data only: a table per command, keyed by the verb (`"status"`, or two words
  # such as `"task add"`), each page a Hash of
  #
  #   usage:    ["plan status [--json]", ...]  lines after `workspace `
  #   summary:  one sentence without its period: the page's first line, and the overview's line for the verb
  #   about:    further paragraphs, as lines (may be empty)
  #   options:  [["--name NAME", "text"], ...] a metavar marks a flag that takes a value
  #   examples: [["workspace plan status", "what it is for"], ...]
  #
  # {render} is the only writer of a page and of the example separator;
  # {overview_usage} and {overview_verbs} build the bare command's page from
  # the same tables.
  module HelpPages
    EXAMPLE_SEPARATOR = "    # ".freeze

    JSON_OPT = ["--json", "Print one JSON document"].freeze

    # The --name option; +text+ says what it picks where the default wording does not fit.
    #
    # @param text [String]
    # @return [Array<String>] label and text
    def self.name_opt(text = "Workspace (default: detected from the current directory)")
      ["--name NAME", text].freeze
    end

    NAME_OPT = name_opt
    RUN_ID = "RUN is a workflow run id (see `workspace workflow status`).".freeze
    # What a workflow argument may be, for the verbs that read one through the catalog's resolution.
    WORKFLOW_ARG = "ID may also be a path to a definition file: an existing file wins over the id lookup (a relative path is read from the current directory, ~ expands), and the file must name its id (an `id:` key, or an ID.yml name). A path that is not there falls back to the id lookup and fails as unknown_workflow.".freeze
    # The defaulting rule the run-id verbs' pages share: a left-out RUN resolves as {Commands::Workflow#default_run}.
    DEFAULT_RUN = "With RUN left out, the run this pane is bound to is used, else the one run going in this checkout; several going runs refuse with ambiguous_run and RUN is needed.".freeze
    PANE_OPT = ["--pane PANE", "The pane to run in (%19 or 0.1) instead of the workspace's Claude pane"].freeze
    REVISION_OPT = ["--if-revision REV", "Refuse with stale_revision unless the plan's revision is REV"].freeze
    AGENT_KINDS = "claude, codex, opencode, pi".freeze

    PLAN = {
      "status" => {
        usage: ["plan status [--name WORKSPACE | --project [NAME] | --all | --file PATH | --group GROUP] [--summary] [--json]"],
        summary: "Count the plan and report its state",
        about: [
          "A workspace with no plan is a row, not an error. With no scope flag it is the current workspace's row",
          "(outside any workspace: not_in_workspace). Give at most one of --name, --project, --all, --file and",
          "--group.",
          "A stalled or blocked row prints a 'next:' line with the first command that helps. In --json every row has",
          "next_actions (empty for other states and for --file), and the top level lists them all in row order.",
          "A row whose owner pane a going workflow run owns prints a 'run RUN is going in pane PANE' line; in --json it",
          "is the row's run (null otherwise). A paused plan in such a pane says the run's agent stops, and names plan start."
        ],
        options: [NAME_OPT,
          ["--project [NAME]", "Every workspace of a project (NAME, or the project of the current workspace)"],
          ["--all", "Every workspace"],
          ["--group GROUP", "Every workspace of every repository in a group (group:billing, billing or Billing; see projects group list)"],
          ["--file PATH", "Read any file, with no workspace and a state from the file alone"],
          ["--summary", "JSON: leave out each row's tasks; text: leave out the next-step hint"],
          JSON_OPT],
        examples: [
          ["workspace plan status", "the plan of the workspace you are in: state, counts and the current task"],
          ["workspace plan status --name api.worktree-x", "one workspace by name"],
          ["workspace plan status --project", "the plans of the main checkout and its worktrees, such as to see which one is stalled"],
          ["workspace plan status --all", "every workspace, one line each (no plan reads \"no plan\")"],
          ["workspace plan status --group billing", "every workspace of every repository in the billing group"],
          ["workspace plan status --file IMPLEMENTATION_PLAN.md", "a plan file in the current directory, with no workspace"],
          ["workspace plan status --json", "one JSON document, with the revision that --if-revision takes"]
        ]
      },
      "path" => {
        usage: ["plan path [--name WORKSPACE] [--json]"],
        summary: "Print where the plan is (or would be)",
        about: [],
        options: [NAME_OPT, JSON_OPT],
        examples: [
          ["workspace plan path", "where the plan of the workspace you are in is, whether or not the file exists"],
          ["workspace plan path --name api.worktree-x", "the same for one workspace by name"],
          ["workspace plan path --json", "adds exists (is the file there?) and notes_dir"]
        ]
      },
      "show" => {
        usage: ["plan show [--name WORKSPACE]"],
        summary: "Print the plan file",
        about: ["Exits 1 with an error when there is no plan."],
        options: [NAME_OPT],
        examples: [
          ["workspace plan show", "print the plan of the workspace you are in"],
          ["workspace plan show --name api.worktree-x", "print the plan of one workspace by name"],
          ["workspace plan show --name api.worktree-x | grep '\\[!\\]'", "list the blocked tasks of that plan"]
        ]
      },
      "init" => {
        usage: ["plan init [--name WORKSPACE] [--title TITLE] [--from FILE] [--force] [--json]"],
        summary: "Write a new plan, or import an existing document with --from",
        about: ["Writes the plan file for real. A plan that is already there is an error (exit 1, plan_exists) unless --force replaces it."],
        options: [NAME_OPT,
          ["--title TITLE", "The plan's title (default: the workspace task's title)"],
          ["--from FILE", "Import this document as the plan"],
          ["--force", "Replace a plan that is already there"],
          JSON_OPT],
        examples: [
          ["workspace plan init", "write a new plan, titled after the workspace's task if it has one, in the notes directory (it makes the directory)"],
          ["workspace plan init --title \"Auth rewrite\"", "write a new plan with your own title"],
          ["workspace plan init --from design.md", "import design.md (read from the current directory) as the plan"],
          ["workspace plan init --from design.md --force", "replace the plan that is already there with design.md (the old plan is overwritten)"],
          ["workspace plan init --name api.worktree-x --json", "write the plan of another workspace; with a plan there and no --force it exits 1 with plan_exists"]
        ]
      },
      "start" => {
        usage: ["plan start [--name WORKSPACE] [--task ID [--pane PANE | --spawn KIND]] [--headless | --no-headless] [--json]"],
        summary: "Set status: active, then launch the workspace or send its agent the plan",
        about: [
          "Launches the workspace with the implementation-plan play, or sends the main agent pane the play",
          "and \"Continue the plan.\" (a working pane is left alone).",
          "",
          "With --task, sends that one task to --pane, a new agent pane (--spawn), the task's owner, or the",
          "main agent pane; the pane is written onto the task line as its owner.",
          "",
          "A pane a going workflow run owns is never typed into: both forms exit 1 with pane_bound_to_run and",
          "name the workflow command to use. A paused plan is first set back to active, so the run's agent takes it."
        ],
        options: [NAME_OPT,
          ["--task ID", "Send only this task (its id, such as T3)"],
          ["--pane PANE", "With --task: the pane to send it to, a pane id (%19) or window.pane (0.1)"],
          ["--spawn KIND", "With --task: start a new agent pane for it (#{AGENT_KINDS})"],
          ["--[no-]headless", "Launch a stopped workspace in plain tmux, or not. Default as for `workspace launch` (launch.headless, else the platform rule). No effect when the workspace already has a running session"],
          JSON_OPT],
        examples: [
          ["workspace plan start --headless", "launch a stopped workspace in plain tmux, with no iTerm2 window, then send it the plan"],
          ["workspace plan start", "set the plan active, then launch the workspace or type the play into its main agent pane"],
          ["workspace plan start --name api.worktree-x --json", "the same for one workspace by name, with a JSON action document"],
          ["workspace plan start --task T4", "type task T4 into the task's owner pane, else the main agent pane, and write the pane onto the task"],
          ["workspace plan start --task T4 --pane %23", "type task T4 into pane %23 of the workspace's session"],
          ["workspace plan start --task T5 --spawn claude", "split a new pane, start Claude Code in it and type task T5 there"]
        ]
      },
      "pause" => {
        usage: ["plan pause [--name WORKSPACE] [--interrupt] [--json]"],
        summary: "Set status: paused; the agent stops before its next task",
        about: ["Writes status: paused into the plan file for real. --interrupt also presses the agent's interrupt key (Escape for Claude Code and Codex) in each owner pane that works.",
          "An owner pane a going workflow run owns is refused (exit 1, pane_bound_to_run) and nothing is written: pausing the plan would not stop the run, so the error names the workflow command to use."],
        options: [NAME_OPT, ["--interrupt", "Interrupt the owner panes that are working"], JSON_OPT],
        examples: [
          ["workspace plan pause", "set status: paused; the agent stops before its next task and nothing is interrupted"],
          ["workspace plan pause --interrupt", "also press the interrupt key in each owner pane that is working"],
          ["workspace plan pause --name api.worktree-x --json", "pause one workspace by name, with a JSON action document"]
        ]
      },
      "delete" => {
        usage: ["plan delete [--name WORKSPACE] --yes [--json]"],
        summary: "Rename the plan to IMPLEMENTATION_PLAN.md.deleted-<time>",
        about: ["Needs --yes, and then renames the plan file for real; the session and worktree stay."],
        options: [NAME_OPT, ["--yes", "Confirm the delete"], JSON_OPT],
        examples: [
          ["workspace plan delete --yes", "rename the plan of the workspace you are in to IMPLEMENTATION_PLAN.md.deleted-<time> for real"],
          ["workspace plan delete --name api.worktree-x --yes", "the same for one workspace by name"],
          ["workspace plan delete --yes --json", "the same, with a JSON action document; with a plan there and no --yes it exits 1 with confirmation_required (no plan: no_plan)"]
        ]
      },
      "task add" => {
        usage: ["plan task add --title TEXT [--id ID] [--state STATE] [--reason TEXT] [--phase NAME | --after ID] [--if-revision REV] [--name WORKSPACE] [--json]"],
        summary: "Add one task line to the plan",
        about: ["Writes one task line into the plan file for real. Blocked and skipped tasks need --reason."],
        options: [NAME_OPT,
          ["--title TITLE", "The new task's title"],
          ["--id ID", "The new task's id (default: the next number after the plan's last id)"],
          ["--state STATE", "The task's state: done, in_progress, skipped, blocked or todo (default: todo)"],
          ["--reason TEXT", "Why a task is blocked or skipped"],
          ["--phase NAME", "The ### heading to add under"],
          ["--after ID", "Place the task after this task"],
          REVISION_OPT,
          JSON_OPT],
        examples: [
          ["workspace plan task add --title \"Write the docs\"", "add a to-do task with the next free id to the plan of this workspace"],
          ["workspace plan task add --title \"Write the docs\" --phase Docs", "add it under the ### Docs heading"],
          ["workspace plan task add --title \"Add the index\" --id T7 --after T3", "give it the id T7 and put it after task T3"],
          ["workspace plan task add --title \"Wait for CI\" --state blocked --reason \"CI is down\"", "add a blocked task; blocked and skipped need --reason"],
          ["workspace plan task add --title \"Write the docs\" --if-revision 41ec0bd7d8c4ac1b1fb22f22d36eba02a1c9aa56022052bfd20e2b3bf8c030a9 --json", "refuse with stale_revision unless the plan is still at that revision (from plan status --json)"]
        ]
      },
      "task set-state" => {
        usage: ["plan task set-state --task ID --state STATE [--reason TEXT] [--if-revision REV] [--name WORKSPACE] [--json]"],
        summary: "Set one task's state",
        about: ["Rewrites one task line of the plan file for real. Blocked and skipped tasks need --reason."],
        options: [NAME_OPT,
          ["--task ID", "The task (its id, such as T3)"],
          ["--state STATE", "The new state: done, in_progress, skipped, blocked or todo"],
          ["--reason TEXT", "Why a task is blocked or skipped"],
          REVISION_OPT,
          JSON_OPT],
        examples: [
          ["workspace plan task set-state --task T3 --state done", "mark task T3 done in the plan of this workspace"],
          ["workspace plan task set-state --task T3 --state in_progress", "mark it in progress"],
          ["workspace plan task set-state --task T3 --state blocked --reason \"needs the dev database\"", "block it; blocked and skipped need --reason"],
          ["workspace plan task set-state --task T3 --state done --if-revision 41ec0bd7d8c4ac1b1fb22f22d36eba02a1c9aa56022052bfd20e2b3bf8c030a9 --json", "refuse with stale_revision unless the plan is still at that revision (from plan status --json)"]
        ]
      },
      "task set-title" => {
        usage: ["plan task set-title --task ID --title TEXT [--if-revision REV] [--name WORKSPACE] [--json]"],
        summary: "Change one task's title",
        about: ["Rewrites one task line of the plan file for real."],
        options: [NAME_OPT,
          ["--task ID", "The task (its id, such as T3)"],
          ["--title TITLE", "The new title"],
          REVISION_OPT,
          JSON_OPT],
        examples: [
          ["workspace plan task set-title --task T3 --title \"Write the token store docs\"", "change the title of task T3; its id, state and place stay"],
          ["workspace plan task set-title --name api.worktree-x --task T3 --title \"Write the docs\"", "the same in the plan of one workspace by name"],
          ["workspace plan task set-title --task T3 --title \"Write the docs\" --if-revision 41ec0bd7d8c4ac1b1fb22f22d36eba02a1c9aa56022052bfd20e2b3bf8c030a9 --json", "refuse with stale_revision unless the plan is still at that revision (from plan status --json)"]
        ]
      },
      "task move" => {
        usage: ["plan task move --task ID (--after ID | --before ID | --phase NAME) [--if-revision REV] [--name WORKSPACE] [--json]"],
        summary: "Move one task line",
        about: ["Moves it after or before another task, or to the end of a phase, in the plan file for real."],
        options: [NAME_OPT,
          ["--task ID", "The task (its id, such as T3)"],
          ["--after ID", "Place the task after this task"],
          ["--before ID", "Place the task before this task"],
          ["--phase NAME", "Move to the end of this phase"],
          REVISION_OPT,
          JSON_OPT],
        examples: [
          ["workspace plan task move --task T5 --after T1", "move task T5 to just after task T1"],
          ["workspace plan task move --task T5 --before T2", "move task T5 to just before task T2"],
          ["workspace plan task move --task T5 --phase Docs", "move task T5 to the end of the ### Docs phase"],
          ["workspace plan task move --task T5 --after T1 --if-revision 41ec0bd7d8c4ac1b1fb22f22d36eba02a1c9aa56022052bfd20e2b3bf8c030a9 --json", "refuse with stale_revision unless the plan is still at that revision (from plan status --json)"]
        ]
      }
    }.freeze

    DAEMON_NAME = name_opt("Same as the WORKSPACE argument (default: the project detected from the current directory)")

    DAEMON = {
      "status" => {
        usage: ["daemon status [WORKSPACE] [--name NAME] [--json]"],
        summary: "Say whether a workspace's agent daemon answers",
        about: [
          "The agent daemon (`workspace agentd`) watches a workspace's panes. This shows whether it answers on",
          "its socket, its pid, and its socket and log paths."
        ],
        options: [DAEMON_NAME, JSON_OPT],
        examples: [
          ["workspace daemon status", "is the daemon of the project in the current directory answering"],
          ["workspace daemon status my-app", "the same for a named workspace; not running is an answer (exit 0)"],
          ["workspace daemon status --name my-app --json", "one JSON document with running, pid, socket and log"]
        ]
      },
      "restart" => {
        usage: ["daemon restart [WORKSPACE] [--name NAME] [--wc-socket PATH] [--json]", "daemon restart --all [--json]"],
        summary: "Stop a workspace's agent daemon and start a new one in the background",
        about: [
          "The agent daemon (`workspace agentd`) watches a workspace's panes. Restart stops the daemon holding",
          "the socket (SIGTERM, even a hung one) and starts a new one in the background; a daemon run in a",
          "terminal is replaced by a detached one. With none running, it just starts one.",
          "",
          "--all restarts every running daemon, one after another, so each runs the code that is installed",
          "now; one that fails does not stop the rest, and the exit status is non-zero if any failed. It takes",
          "no workspace, --name or --wc-socket."
        ],
        options: [DAEMON_NAME,
          ["--wc-socket PATH", "Work-coordinator socket for the new daemon (default: the old daemon's)"],
          ["--all", "Restart every running daemon instead of one workspace"],
          JSON_OPT],
        examples: [
          ["workspace daemon restart", "SIGTERM this project's daemon, then start a new one in the background (just start one if none runs)"],
          ["workspace daemon restart my-app --wc-socket /tmp/wc-dev.sock", "the new daemon uses another coordinator socket"],
          ["workspace daemon restart --all", "SIGTERM each running daemon and start it again, so each runs the installed version"],
          ["workspace daemon restart my-app --json", "one JSON action document; exits 1 if the restart failed"]
        ]
      },
      "log" => {
        usage: ["daemon log [WORKSPACE] [--name NAME] [--lines N] [--json]"],
        summary: "Show the last lines of a workspace's agent daemon log",
        about: ["Only a background daemon writes this log; a daemon run in a terminal logs to that terminal instead."],
        options: [DAEMON_NAME, ["--lines N", "How many trailing lines, 1 to 10000 (default: 40)"], JSON_OPT],
        examples: [
          ["workspace daemon log", "the last 40 lines for the project in the current directory"],
          ["workspace daemon log my-app --lines 100", "more of a named workspace's log"],
          ["workspace daemon log --name my-app --json", "the lines, the log's path and whether the file exists, as JSON"]
        ]
      },
      "list" => {
        usage: ["daemon list [--json]"],
        summary: "List every running agent daemon",
        about: ["Shows each daemon's workspace, pid, start time and socket. It takes no workspace."],
        options: [JSON_OPT],
        examples: [
          ["workspace daemon list", "every running daemon; prints a message and exits 0 when none run"],
          ["workspace daemon list --json", "one JSON document with a row per daemon"],
          ["workspace daemon list --json | jq -r '.daemons[].workspace'", "the workspaces that have a daemon running"]
        ]
      },
      "watch" => {
        usage: ["daemon watch [WORKSPACE] [--name NAME] [--run RUN] [--since CURSOR] [--json]"],
        summary: "Follow a workspace's workflow decisions and run events as one stream",
        about: [
          "Prints, as they happen, what the agent daemon decides about the workspace's workflow runs (advance",
          "started, run skipped, sweep started, process exited) and each run's own events, oldest first. It",
          "starts from now and runs until Ctrl-C; with --run it follows that run alone and stops once the run",
          "has finished. It only reads files, so it needs no running daemon. Times are local clock times; --json",
          "has UTC ISO times. For what happened before, use `workspace workflow events RUN`.",
          "",
          "With --json each line is one JSON object with source, at, type, workspace, run_id, event and a cursor;",
          "pass the last cursor as --since to resume without a repeat. See docs/README.daemon.md."
        ],
        options: [DAEMON_NAME, ["--run RUN", "Follow only this run, and stop when it has finished"],
          ["--since CURSOR", "Resume after the line that printed this cursor (same workspace and --run)"],
          ["--json", "Print one JSON object per line, each with a cursor"]],
        examples: [
          ["workspace daemon watch", "follow the project in the current directory until Ctrl-C"],
          ["workspace daemon watch my-app --run wr_20261115_x", "follow one run to its end"],
          ["workspace daemon watch my-app --json --since CURSOR", "resume after the line that printed CURSOR"]
        ]
      }
    }.freeze

    WORKFLOW_NOTE = ["--note TEXT", "Added to the next attempt's instructions"].freeze
    EXTRA_ATTEMPTS_OPT = ["--extra-attempts N", "Add N (a whole number from 1 up) to the run's attempt allowance, for a run or step that has spent max_attempts; N must cover the overrun (1 for a run exactly spent), and the refusal names the least"].freeze

    EXTRA_ROUNDS_OPT = ["--extra-rounds N", "Add N (a whole number from 1 up) to the review rounds the step may spend (its review.max_rounds), for a step that has spent them all; N must cover the overrun (1 for a step exactly spent), and the refusal names the least. Ignored, and nothing added, when the step still has rounds left or the resume does nothing. A usage error for a step with no review:"].freeze

    EXTRA_TOKENS_OPT = ["--extra-tokens N", "Add N (a whole number from 1 up) to the run's token budget, for a run that has used budget.tokens; N must cover the overrun, and the refusal names the least and a round figure"].freeze

    EXTRA_TIME_OPT = ["--extra-time DURATION", "Add DURATION (30m, 2h, or seconds) to the run's timeout, for a run that has used its timeout: (active time is the time the machine was up, less waits for a person, stalls and downtime); DURATION must cover the overrun, and the refusal names the least and a round figure"].freeze

    WORKFLOW = {
      "list" => {
        usage: ["workflow list [--table] [--json]"],
        summary: "List the workflow definitions: their ids, or a table with --table",
        about: [
          "Each id on its own line, in the order the ids resolve (alphabetical). --table prints one row",
          "per definition instead: the id, the source naming where the file was found (project, global,",
          "source:N, bundle:ID or builtin) and the description: key, else the title. A definition that can't be read",
          "says INVALID with its first problem. The file each id resolves to is in --json and in",
          "`workflow show ID --source`. See docs/README.workflow.md."
        ],
        options: [name_opt("The workspace whose project's definitions are read first (default: the current workspace)"), ["--table", "One grid row per definition (id, source, description) instead of the bare ids"], JSON_OPT],
        examples: [
          ["workspace workflow list", "the workflows you can run"],
          ["workspace workflow list --table", "each one beside its source and what it is for"],
          ["workspace workflow list --json", "every definition as one document, for a script"],
          ["workspace workflow list --name app", "the definitions the app workspace's project reads first"]
        ]
      },
      "uninstall" => {
        usage: ["workflow uninstall [--yes] [--dry-run] [--json]"],
        summary: "Remove every workflow installed from the workflows.sources entries",
        about: [
          "Deletes the cache directory of each GitHub source, so its workflows are no longer found",
          "(the presets and your own files in ~/.config/workspace/workflows/ are never touched). A local",
          "source is read where it is, so there is nothing to remove and it is only reported. The",
          "entries stay listed in workflows.sources; unset them with `workspace config unset",
          "workflows.sources` (the report says so). Asks before it deletes; --yes skips the question.",
          "See docs/README.workflow.md."
        ],
        options: [["--yes", "Do not ask before deleting"],
          ["--dry-run", "Report what would be removed and delete nothing; asks nothing"], JSON_OPT],
        examples: [
          ["workspace workflow uninstall", "ask, then remove every source's installed workflows"],
          ["workspace workflow uninstall --dry-run", "see which sources have a cache, and remove nothing"],
          ["workspace workflow uninstall --yes --json", "remove without asking, as one document, for a script"]
        ]
      },
      "show" => {
        usage: ["workflow show [ID | PATH] [--source] [--json]"],
        summary: "Print one workflow (its inputs and steps)",
        about: [
          "With ID left out, every definition is listed. Bare `show` never defaults to a run's workflow:",
          "a listing command cannot fail because two runs are going.",
          "",
          WORKFLOW_ARG,
          "",
          "--source gives the file's text, its sha256 and its problems even when it is invalid (exit 0), for",
          "an editor. With a path it is the file's own, and the problems a run of it would find.",
          "",
          "Definitions are YAML files, found in this order: ~/.config/workspace/projects/NAME/workflows/ID.yml (the",
          "project of the current workspace or --name; a worktree reads its parent project's), then",
          "~/.config/workspace/workflows/ID.yml, then each directory of the workflows.sources config key in list order",
          "(source:1, source:2, ...), then each installed bundle's workflows (bundle:ID), then the presets that ship with workspace (rpiv, rpiv-auto-approve,",
          "rpiv-auto-approve-v2, pr-feedback, investigate, explore, explore-to-queue, explore-parallel, bugfix, deliver). A file in an earlier place hides the same id in a later one; each row",
          "says which (project, global, source:N, bundle:ID or builtin). Nothing is read from a repository. See docs/README.workflow.md.",
          "",
          "A definition with extends: ID starts from another workflow's steps; show prints the result, with an",
          "\"Extends:\" line for each parent (source and path). --json adds \"extends\" and \"resolved_sha256\", the digest",
          "a run started now would record.",
          "",
          "A step with import: NAME is copied from a step library file (steps/NAME.yml) and merged with the step's own",
          "keys; an \"Imports:\" block names each one's library file and layer, the keys the step sets, the library keys",
          "it removes, the lower-layer files of that name it hides, the library reviewers it brings in and the",
          "reviewer overrides, the ones the host's own reviewers: replace. --json adds \"imports\" (absent when there are none).",
          "",
          "A \"Stall:\" line gives the idle time after which the sweep decides a step, and shows only when the",
          "definition's own stall: differs from the workflows.default_stall config value. --json adds \"effective_stall\"",
          "(seconds, or null when off) and \"stall_source\" (definition or default)."
        ],
        options: [["--source", "The file's text, sha256 of its bytes and problems, valid or not (needs ID or PATH)"],
          name_opt("The workspace whose project's definitions are read first (default: the current workspace)"), JSON_OPT],
        examples: [
          ["workspace workflow show rpiv", "see the inputs and steps of one before running it"],
          ["workspace workflow show rpiv --source", "read the file's text, to start your own copy"],
          ["workspace workflow show rpiv --source --json", "the text and its sha256 as one document, for a script"],
          ["workspace workflow show ./scratch/mine.yml --source", "read a definition file's text without installing it"],
          ["workspace workflow show --json", "every definition as one document, for a script"]
        ]
      },
      "graph" => {
        usage: ["workflow graph [ID | PATH] [--run RUN [--watch [--interval SECONDS]]] [--format mermaid|dot|ascii|line|json] [--json]"],
        summary: "Draw a workflow's steps, gates, reviews and loops",
        about: [
          "With ID left out and --run RUN, that run's workflow is the ID. With ID left out and no --run, the",
          "current run's graph is drawn — the pane's run, else the one going in this checkout — marked and, under",
          "--json, with a now block, exactly as if its RUN had been passed; when nothing resolves, ID is needed.",
          "An id reached through a run that is not stored fails as unknown_run.",
          "",
          WORKFLOW_ARG,
          "",
          "--json (or --format json) also names where the definition came from: \"source\" (file, project, global,",
          "source:N, bundle:ID or builtin) and \"path\". A --run graph carries neither.",
          "Draws the definition as a graph: a node for each step, a gate node after a step with gate: approve,",
          "a review node after a step with review:, and an edge for each way a run moves between them (next,",
          "fail with its max, reject, review_rejected). With an ID and no --run this reads the definition only;",
          "no run is needed.",
          "",
          "--run RUN draws the definition that run stored (not the catalog's file, which may have changed since)",
          "and marks each step, gate and review node passed, current, waiting, failed or pending, with each step's",
          "passes and attempts, and each fail edge with the loops the run took. The run must be of workflow ID:",
          "another workflow's run is refused with usage, and an unknown RUN with unknown_run.",
          "",
          "In the ascii drawing of a --run graph each node title starts with a mark: ▶ current, ✓ passed, ✗ failed,",
          "◆ waiting, · pending, - skipped. ▶ ◆ · are ambiguous width: in a terminal set to draw ambiguous characters",
          "wide they take two columns and a marked title's right border shifts by one. ✓ and ✗ are one column.",
          "",
          "--run RUN with --json (or --format json) also puts a \"now\" block on the step node named by the run's",
          "current step while the run goes on, whatever that node's state (a gate or review wait is told by now.reason;",
          "the step's gate and review nodes get no now). Its fields: since (when the step's current reason or attempt",
          "began, or null), reason {code, text} (the code is the one `workflow status` shows, the text a short",
          "sentence), waiting_on (who must act next: person, agent, lock or ci), attempt, max_attempts (null when",
          "none is set), turn (always null; reserved), pane (the review pane while reviewing, else the step's pane)",
          "and uses_free (null when the step has no uses:, false while it waits for a lock, else true). now is absent",
          "when the status can't be read or the run has ended. The mark and waiting_on answer different questions:",
          "the mark says what the step is doing, waiting_on who must act. At a gate the step node is ✓ passed, the",
          "gate node ◆ waiting and waiting_on person.",
          "",
          "--watch redraws the marked graph every --interval seconds (default 2) and ends after the frame",
          "that shows the run completed, failed or cancelled, or on Ctrl-C, both with exit 0. It needs a run —",
          "--run RUN, or one that resolves with the ID left out — draws ascii only, and is refused with --json or",
          "another --format, because a redrawn screen is not a document. A run pruned while watching ends the watch with unknown_run.",
          "",
          "--format picks the drawing: ascii (the default, readable with no tools), mermaid (a stateDiagram-v2 to",
          "paste into a Markdown file), dot (Graphviz), line (one line: the workflow id, then one mark for each step,",
          "gate and review node, such as `rpiv ✓ ✓ ✓ ▶ ·`) or json (the model the others draw). --json is the same as",
          "--format json: one document with the model under \"graph\" as {nodes, edges, legend}. --json with another",
          "--format is refused. line names no run: it prints the workflow id, so use --json when a script needs the run or",
          "step identity. Its · means a pending step, or any node when no --run is given. An unknown ID is refused with",
          "unknown_workflow."
        ],
        options: [["--run RUN", "Mark where that run of ID stands, on the definition it stored"], ["--watch", "With --run or the resolved run: redraw where the run stands until it finishes or Ctrl-C"], ["--interval SECONDS", "With --watch: seconds between redraws (default 2; above 0)"],
          ["--format FMT", "mermaid, dot, ascii (default), line or json"],
          name_opt("The workspace whose project's definitions are read first (default: the current workspace)"), JSON_OPT],
        examples: [
          ["workspace workflow graph", "where the current run of this checkout stands"],
          ["workspace workflow graph rpiv", "see the steps, the gate and the verify loop as text"],
          ["workspace workflow graph rpiv --format mermaid", "a diagram to paste into a README"],
          ["workspace workflow graph rpiv --format dot", "Graphviz input: pipe it to `dot -Tsvg`"],
          ["workspace workflow graph rpiv --json", "the nodes and edges as one document, for a script"],
          ["workspace workflow graph rpiv --run wr_261117123627abcd", "where that run is, and how often verify sent it back"],
          ["workspace workflow graph rpiv --run wr_261117123627abcd --format line", "one line of marks: where that run stands"],
          ["workspace workflow graph rpiv --run wr_261117123627abcd --json", "the graph with a now block on the current step"],
          ["workspace workflow graph rpiv --run wr_261117123627abcd --watch", "keep that run's graph on screen until it finishes"]
        ]
      },
      "validate" => {
        usage: ["workflow validate PATH|- [--id ID] [--json]"],
        summary: "Check a definition's text and list every problem",
        about: [
          "Checks a definition (a file, or - for stdin) the way a definition on disk is checked, listing every",
          "problem at once; writes nothing. The id is --id, else its id: key, else the file's name (stdin:",
          "\"stdin\"); a relative prompt_file: is read from the file's directory (stdin: the current directory).",
          "A valid definition can still get warnings (exit 0): a step with no produces, status, require or gate passes on any",
          "turn end, so it is named with what to add. It also warns of an include: pack the library can't find, a status or",
          "require command the project has no `commands.test`/`commands.lint` for, and an on_fail max that max_attempts can't",
          "fit. An extends: ID is looked up as any workflow id (the project's file first, then your own, then the presets), so a draft that",
          "extends another is checked against the ones you have; a missing parent, a cycle, a chain over 4, a replace: of a",
          "step the parent lacks and an added step that the parent already has are problems. The library and the commands",
          "are read for the project of the current directory; outside a git checkout they",
          "are listed as \"not checked\" instead. --json lists warnings (code, step, message) and not_checked (same shape).",
          "A PATH inside the project's workflows directory, the user's, or the presets is reported with its scope, and a",
          "`shadowed` warning says when another file of that id is found first.",
          "A step with import: is checked after it is merged; a valid definition prints an \"Imports:\" block (--json:",
          "\"imports\", absent when there are none), and a key the step sets to null or a list that leaves out library",
          "entries is a warning.",
          "A PATH in a steps/ directory of a definitions folder (such as ~/.config/workspace/workflows/steps/NAME.yml) is",
          "checked as a step library, then every workflow in every folder and project that imports it is checked again",
          "and listed with its result; it exits 1 (invalid_step_library) when the library or any of them fails. --json:",
          "\"library\" (path, scope, valid, steps, problems) and \"importers\" (id, source, project, path, valid, problems).",
          "",
          "A step's guard: (unchanged or config) checks the checkout when the turn ends, on_fail's context: (fresh or continue)",
          "sets the conversation of the step it goes back to, a skip_when: {INPUT: VALUE-or-list} skips the step when the run's",
          "input equals a value, \"\" for one left out (skip_reason: says why), and a status: check gets WORKSPACE_RUN_ID,",
          "WORKSPACE_RUN_ARTIFACTS, WORKSPACE_RUN_BASE_SHA and WORKSPACE_WORKFLOW_DIR (the directory holding the run's",
          "definition, so a step can read a file its source installed beside it). See docs/README.workflow.md."
        ],
        options: [["--id ID", "Check the text as this workflow id"],
          name_opt("The workspace whose project's definitions the scope and shadowed check read (default: the current workspace)"), JSON_OPT],
        examples: [
          ["workspace workflow validate draft.yml", "check a definition you are writing: prints valid, or exits 1 with an error listing every problem"],
          ["workspace workflow validate - < draft.yml", "check text read from stdin"],
          ["workspace workflow validate draft.yml --id ship", "check it as the workflow \"ship\" when the file is named otherwise"],
          ["workspace workflow validate draft.yml --json", "the checked definition and its warnings as one document, or an error document with the problems"],
          ["workspace workflow validate ~/.config/workspace/workflows/steps/verify.yml", "check a step library and every workflow that imports it"]
        ]
      },
      "add" => {
        usage: ["workflow add ID PATH|- [--dry-run] [--json]"],
        summary: "Save a definition as ID.yml",
        about: [
          "Saves a definition (a file, or - for stdin) as ID.yml in ~/.config/workspace/workflows/, after the",
          "checks `workflow validate` makes; refused with workflow_exists when that file is there. A preset of",
          "the same id is left alone and the copy shadows it. A relative prompt_file: is read from that directory.",
          "Without --dry-run it writes that file. Only that directory is written, never a project's: when the",
          "project has its own ID.yml, the message says it hides yours there."
        ],
        options: [["--dry-run", "Check, and write no definition (the lock file may be created)"], name_opt("The workspace whose project is told about when its own definition of the ID hides or replaces yours (default: the current workspace)"), JSON_OPT],
        examples: [
          ["workspace workflow add ship draft.yml", "save draft.yml as your workflow \"ship\""],
          ["workspace workflow add ship draft.yml --dry-run", "check it and see where it would go, saving nothing"],
          ["workspace workflow add ship - < draft.yml", "save text read from stdin"],
          ["workspace workflow add rpiv draft.yml", "keep your own rpiv that shadows the preset"],
          ["workspace workflow add ship draft.yml --json", "report the saved path and sha256 as one document, for a script"]
        ]
      },
      "update" => {
        usage: ["workflow update ID PATH|- --if-sha256 SHA [--dry-run] [--json]"],
        summary: "Replace your ID.yml if it is unchanged since you read it",
        about: [
          "Replaces your ID.yml (a file, or - for stdin) after the same checks as `workflow add`, only if the",
          "file's raw bytes still hash to --if-sha256 (from `workflow show ID --source`; a broken file can be",
          "replaced). Refused with stale_workflow when it changed, builtin_workflow for a preset with no file",
          "of yours. Without --dry-run it overwrites that file. Only your directory is edited: an id only the",
          "project has is refused (unknown_workflow, naming the project's file); when both have it, `show ID",
          "--source` reads the project's file, so a stale_workflow answer names both files and their shas."
        ],
        options: [["--if-sha256 SHA", "The sha256 of the file's raw bytes you read; refuse with stale_workflow unless it still matches"],
          ["--dry-run", "Check, and write no definition (the lock file may be created)"], name_opt("The workspace whose project is told about when its own definition of the ID hides or replaces yours (default: the current workspace)"), JSON_OPT],
        examples: [
          ["workspace workflow update ship draft.yml --if-sha256 SHA", "replace your ship.yml; SHA is the sha256 that `workflow show ship --source --json` gave"],
          ["workspace workflow update ship draft.yml --if-sha256 SHA --dry-run", "check the replacement and write nothing"],
          ["workspace workflow update ship - --if-sha256 SHA < draft.yml", "replace it with text read from stdin"],
          ["workspace workflow update ship draft.yml --if-sha256 SHA --json", "report the new sha256 as one document, for a script"]
        ]
      },
      "edit" => {
        usage: ["workflow edit ID [--name WORKSPACE] [--json]"],
        summary: "Open a workflow's definition file in your editor",
        about: [
          "Finds ID the way the other verbs do (the project's workflows, then your own, then each source, then",
          "the presets) and opens that file in $VISUAL, else $EDITOR, then prints its path. A file that is",
          "invalid YAML still opens, so you can fix it. No editor runs when neither variable is set, when you",
          "are not in a terminal, or under --no-input; only the path is printed, so set $VISUAL or $EDITOR",
          "(for example `export EDITOR=vim`) to edit from here.",
          "",
          "--json opens no editor and answers one action row (workflow, path, source) for a script. An id no",
          "file has is unknown_workflow. A preset's or a source's file is not yours to change: copy the text",
          "with `workflow show ID --source` and `workflow add` a copy under the same id, which shadows it."
        ],
        options: [name_opt("The workspace whose project's definitions are read first (default: the current workspace)"), JSON_OPT],
        examples: [
          ["workspace workflow edit ship", "open ship's file in $VISUAL or $EDITOR, or print its path with neither set"],
          ["workspace workflow edit rpiv --json", "the file that `rpiv` resolves to, as one document; no editor opens"],
          ["workspace workflow edit ship --name app", "read the app workspace's project's definitions first"]
        ]
      },
      "remove" => {
        usage: ["workflow remove ID [--yes] [--dry-run] [--json]"],
        summary: "Delete your ID.yml",
        about: [
          "Deletes your ID.yml (a link itself, never its target). Asks first unless --yes or --dry-run, and",
          "refuses with confirmation_required under --no-input. A preset of the same id is then in effect",
          "again, unless the project has its own ID.yml, which stays in effect there (it is never deleted);",
          "unknown_workflow when you have no file, builtin_workflow for a preset alone."
        ],
        options: [["--yes", "Do not ask before deleting the file"], ["--dry-run", "Check and delete nothing"], name_opt("The workspace whose project is told about when its own definition of the ID hides or replaces yours (default: the current workspace)"), JSON_OPT],
        examples: [
          ["workspace workflow remove ship", "delete your ship.yml after a y/N question"],
          ["workspace workflow remove ship --dry-run", "see which file would be deleted, deleting nothing"],
          ["workspace workflow remove ship --yes", "delete it without asking, for a script"],
          ["workspace workflow remove ship --yes --json", "delete it and report one document (--json never asks, so it needs --yes)"]
        ]
      },
      "install" => {
        usage: ["workflow install [--source N] [--json]"],
        summary: "Fetch and check the workflows.sources definitions",
        about: [
          "Reads each entry of the workflows.sources config key (a local directory, or a GitHub repository read",
          "with gh), carries its whole source tree (every file and subdirectory, any extension; hidden files and",
          "directories are skipped, and a link, a submodule or a source-owned manifest.json refuses the source),",
          "checks every .yml file in it with the lookup a run will use, so an extends: finds a preset or a sibling",
          "as it will later, and caches a GitHub source under the state directory. Other files are auxiliary:",
          "carried but never parsed. A local source is checked in place and never copied. One invalid file refuses",
          "its whole source (the report lists each problem, and the cache keeps its previous version); the other",
          "sources still install. A definition may not set prompt_file:. The report names the workflows new,",
          "changed or gone since the cached version, and warns when a source hides a preset. A step's status:",
          "command gets WORKSPACE_WORKFLOW_DIR, the directory holding its run's definition, so it can read an",
          "auxiliary file installed beside it. Run it again to update. Only the cache is written, never",
          "~/.config/workspace/workflows/. To drop a source, remove it from workflows.sources and delete its",
          "cache directory (the report prints the path). Each carried file costs one gh call, so a big tree",
          "installs slowly."
        ],
        options: [["--source N", "Install only the source at position N of workflows.sources (1 is the first); write the number after the flag"], JSON_OPT],
        examples: [
          ["workspace workflow install", "fetch, check and cache every listed source"],
          ["workspace workflow install --source 2", "update only the second source"],
          ["workspace workflow install --json", "the per-source rows (installed, changed, removed, aux_installed, problems) and warnings as one document, for a script"]
        ]
      },
      "run" => {
        usage: ["workflow run [ID | PATH | --file PATH] [--name WORKSPACE] [--input KEY=VALUE]... [--note TEXT] [--pane PANE | --headless [--no-packs] [--prompt-timeout DURATION]] [--dry-run] [--json]"],
        summary: "Start a run of a workflow in a workspace",
        about: [
          WORKFLOW_ARG,
          "",
          "A run is an ordered list of steps, each done by the agent in the workspace's Claude pane. --dry-run",
          "checks the inputs, the project's commands and the pane, and starts nothing.",
          "",
          "Without --dry-run this really starts the run: the first step is typed into the pane, and the",
          "workspace's agent daemon is started if it is not running. Run from the pane it would type into, it",
          "parks like `workflow resume`: the answer is `parked`, and the caller should end its turn.",
          "",
          "A `task` or `pr` input you leave out is filled from the checkout's branch: from its open pull request,",
          "else `task` is `Branch NAME`. Nothing is filled on the default branch, in the main checkout, on a",
          "detached HEAD or during a rebase, so a required input is refused with `input_required`. --dry-run",
          "says what it would fill.",
          "",
          "--file PATH takes the place of ID: the workflow is read from that YAML file, not from an installed",
          "definition. The file names itself (a string `id:` key, else its file name); a file that names no id is",
          "refused. Its `extends:` parents resolve from the installed definitions. You vouch for the file.",
          "",
          "--headless runs in a workspace whose agent is not up yet. A live Claude Code pane is reused. A live",
          "session with no Claude pane yet is waited on. A session that is not running is launched in plain tmux",
          "first, then waited on. The session is kept when a later step fails. With --json the row also has",
          "`launched`, `pane_id`, `waited_seconds` and `run_id`; --dry-run has `would_launch` and `would_wait`",
          "instead, and starts nothing."
        ],
        options: [name_opt("The workspace to run in (default: detected from the current directory)"),
          ["--file PATH", "Run the workflow definition in this YAML file instead of an installed ID (it names itself: an `id:` key, or its file name); you vouch for the file"],
          ["--input KEY=VALUE", "A value for one of the workflow's inputs (repeatable); wins over a value filled from the branch"],
          ["--note TEXT", "Added to every step's instructions"],
          PANE_OPT,
          ["--[no-]headless", "Launch the workspace's session in plain tmux when it has none, and wait for its Claude Code agent before the run starts; not with --pane"],
          ["--no-packs", "With --headless: send no instruction packs to the agent it launches"],
          ["--prompt-timeout DURATION", "With --headless: how long to wait for the agent (default 60s). The wait covers the startup pack turn when packs are sent, so a launch with packs needs a longer timeout than one with --no-packs. A launch waits up to this long for the pack prompt to be typed, then again for the agent. A pack prompt that is not delivered in time ends in `agent_not_ready`, and the session is kept"],
          ["--dry-run", "Report what would start and start nothing"], JSON_OPT],
        examples: [
          ["workspace workflow run rpiv --input task=\"PROJ-101 invoice PDF export\"", "start rpiv in this workspace; its first step is typed into the Claude pane"],
          ["workspace workflow run rpiv --name my-app --headless --prompt-timeout 3m --input task=\"PROJ-101 invoice PDF export\"", "launch my-app headless if it is not running, wait for its agent, then start rpiv"],
          ["workspace workflow run --file ./scratch/rpiv.yml --input task=\"PROJ-101 invoice PDF export\"", "run a definition file that is not installed anywhere"],
          ["workspace workflow run pr-feedback", "on a pull request's branch: fill task and pr from that pull request"],
          ["workspace workflow run rpiv --input task=\"PROJ-101 invoice PDF export\" --dry-run", "check the inputs and the pane first and start nothing"],
          ["workspace workflow run rpiv --name my-app --input task=\"PROJ-101 invoice PDF export\"", "run in another workspace than the one you are standing in"],
          ["workspace workflow run rpiv --input task=\"PROJ-101 invoice PDF export\" --note \"Keep the change small.\"", "tell every step something extra"],
          ["workspace workflow run rpiv --input task=\"PROJ-101 invoice PDF export\" --pane %19", "run in a pane other than the workspace's Claude pane"]
        ]
      },
      "render" => {
        usage: ["workflow render [ID | PATH] STEP [--input KEY=VALUE]... [--name WORKSPACE] [--json]"],
        summary: "Print the instructions a step's agent would be sent, without a run",
        about: [
          WORKFLOW_ARG,
          "",
          "Composes the packs, the workflow's text and the step's prompt as a delivered attempt does (the same code),",
          "for the step's first attempt, and prints them. Writes nothing: no run, event, binding, lock, worktree or",
          "file, and no call to tmux or the agent daemon, so it works outside a tmux session. Packs and commands are",
          "read from this workspace's checkout (--name picks another), and ID is looked up in that workspace's project first; outside a git checkout the project's own",
          "packs and commands are not read, and a warning says so.",
          "",
          "Inputs are checked as `start` checks them: a required input you leave out is refused with input_required,",
          "an unknown one is a usage error, a value that misses its pattern is invalid_input. An unknown step is",
          "refused with unknown_step, listing the steps.",
          "",
          "A real run's values are not known yet, so {{run}} is wr_preview, {{artifacts}} is a path under it and,",
          "outside any workspace, {{workspace}} is <workspace>; stderr lists them. What a run adds under \"For this attempt\"",
          "is not added: its --note, retry text, and after a gate the approval's note and the line naming the gate's note",
          "(also a resume --note). On a terminal control, bidi and zero-width",
          "characters are shown escaped; piped, the text is written as it is."
        ],
        options: [["--input KEY=VALUE", "A value for one of the workflow's inputs (repeatable)"],
          name_opt("The workspace whose packs and commands are read"), JSON_OPT],
        examples: [
          ["workspace workflow render rpiv plan --input task=\"add a hello script\"", "read the plan step's instructions before running rpiv"],
          ["workspace workflow render rpiv plan --input task=x > plan-prompt.md", "write them to a file, with the preview note on stderr"],
          ["workspace workflow render rpiv verify --input task=x --json", "one document: text, packs, the preview values and warnings"]
        ]
      },
      "check" => {
        usage: ["workflow check [ID | PATH] STEP [--artifacts DIR] [--name WORKSPACE] [--json]"],
        summary: "Run one step's status: check once, without a run",
        about: [
          WORKFLOW_ARG,
          "",
          "Runs the step's `status:` command in this workspace's checkout (--name picks another) through the code a run's",
          "check goes through: `sh -c` in the checkout's root, the step's timeout, and WORKSPACE_RUN_ID (wr_preview), WORKSPACE_RUN_ARTIFACTS,",
          "WORKSPACE_RUN_BASE_SHA (the checkout's HEAD, so a BASE..HEAD check sees no commits) and WORKSPACE_WORKFLOW_DIR (the definition's directory) set. A `status:` command is never rendered, so it takes no inputs. The command is a shell command from the definition, so it has",
          "the same trust as a run. It takes no lock (a step's `uses:` is not held) and writes no run file, event or",
          "binding. Prints the last 40 lines of its output; the summary, the log path and the artifacts path go to stderr.",
          "",
          "--artifacts DIR is what WORKSPACE_RUN_ARTIFACTS is (a relative path is taken from here); it must exist and",
          "workspace never writes to it. Without it an empty temporary directory is made and named. The log is always in",
          "a new temporary directory, never in a run's area; one a day old is removed by the next check.",
          "",
          "A step with no `status:` is refused as step_without_status; `status: {command: test}` runs the project's",
          "commands.test, and is workflow_command_unset when it is not set.",
          "Exits 0 when the check passes, 1 when it fails or times out; --json prints `passed` with ok: true."
        ],
        options: [["--artifacts DIR", "An existing directory standing for the run's artifacts"],
          name_opt("The workspace whose checkout the check runs in and whose commands are read"), JSON_OPT],
        examples: [
          ["workspace workflow check rpiv-auto-approve plan_review --artifacts ./fixture", "try the plan_review check against a fixture directory"],
          ["workspace workflow check rpiv verify", "run verify's check in this checkout"],
          ["workspace workflow check rpiv verify --json", "one document: passed, exit_code, log and artifacts"]
        ]
      },
      "simulate" => {
        usage: ["workflow simulate [ID | PATH] --script FILE [--input KEY=VALUE]... [--json]"],
        summary: "Play a workflow through the real engine with a scripted fake agent and print the transitions",
        about: [
          WORKFLOW_ARG,
          "",
          "Tests a workflow's loops, gates, retries and token budget without spending a run. The real engine moves the",
          "run; a fake agent acts when a step waits for it: it writes the step's `produces` files, reports if the script",
          "says so, and ends its turn. A fake person approves or rejects each gate. The simulation ends when the run",
          "finishes, when it waits for a person (a failed check, a spent budget, a missing file), or after 200 actions,",
          "which it says.",
          "",
          "Nothing real is touched: the run, checkout and files live in a temporary directory that is removed, the pane",
          "is only a name, and no tmux, agent daemon, lock, inbox, notification or event log is used. `status:` checks",
          "and `require:` proofs are never run; the script states how each comes out. A stop is the answer, not an",
          "error: the exit code is 0. Time moves a second per agent turn and when a retry's backoff is waited out.",
          "",
          "The script is YAML with `inputs:` (values for the workflow's inputs; --input wins) and `steps:`, a list per",
          "step with one entry per attempt, in order. An attempt with no entry does the plain thing: writes every file,",
          "passes its check and proofs, approves its gate, uses no tokens. Keys of an attempt:",
          "  writes: [FILE]   the files written (default: all of the step's produces:)",
          "  report: pass|fail, summary: TEXT, code: WORD   what `step done` says",
          "  check: pass|fail|timeout|error, log: TEXT   how the `status:` check ends, and its log",
          "  require: {NAME: pass|fail}   how each `require:` proof ends; `exec: [pass, fail]` answers the step's exec",
          "                               entries in order (one result each), a bare `exec: fail` answers all of them",
          "  gate: approve|reject, note: TEXT   the person's decision at the step's gate",
          "  tokens: N   the attempt's tokens, counted against `budget:`",
          "A script with an unknown key, a step, input, file or proof the workflow lacks, or a bad value is refused with",
          "invalid_script, listing every problem."
        ],
        options: [["--script FILE", "The script (required; at most 64 KiB)"], ["--input KEY=VALUE", "A value for one of the workflow's inputs (repeatable)"], JSON_OPT],
        examples: [
          ["workspace workflow simulate rpiv --script fail-verify-twice.yml", "see the verify loop send the run back to implement twice"],
          ["workspace workflow simulate rpiv --script spend-tokens.yml --input task=x", "see a budget hold the run before an attempt"],
          ["workspace workflow simulate explore --script gate-reject.yml --json", "one document: the outcome, each step's attempts and every transition"]
        ]
      },
      "start" => {
        usage: ["workflow start --ref REF [--force] [--dry-run] [--json]", "workflow start [ID | PATH | --file PATH] [REF | --prompt TEXT] [--branch BRANCH] [--slug] [--base REF] [--input KEY=VALUE]... [--note TEXT] [--agent-kind KIND] [--[no-]headless] [--prompt-timeout DURATION] [--force] [--dry-run] [--json]"],
        summary: "Make a workspace from a ticket, pull request or prompt and run a workflow in it",
        about: [
          "Run it inside the project's git checkout; the main agent must be Claude Code.",
          "",
          WORKFLOW_ARG,
          "A lone positional that names an existing file is the workflow, before it is read as a REF.",
          "",
          "With no ID, the workflow comes from config: `workflows.by_ref.<kind>` for the kind of REF (jira,",
          "github_pr, github_issue, branch, or prompt for --prompt), else `workflows.default`. A lone word that is",
          "not a known workflow is read as a branch; with a default set it starts on that branch and warns. With",
          "neither key set it is refused as no_default_workflow. Beside --prompt, a branch-shaped word is a",
          "mistyped ID and is refused as unknown_workflow.",
          "",
          "REF is a JIRA key or URL, a pull request, an issue or a branch. Waits for the workspace's agent, then",
          "runs ID in it. A workflow that lists the kinds of REF it is for (applies_to:) refuses another kind with",
          "workflow_not_for_ref unless --force; a --prompt has no REF and is not checked. `workflow show ID` lists the workflow's inputs (--input KEY=VALUE); --dry-run checks them. A fork's pull request, or a branch tracking another repository, is refused with",
          "fork_pull_request before anything is made.",
          "",
          "A --prompt that names exactly one ref - a GitHub pull request or issue URL, an Atlassian ticket URL or a",
          "bare JIRA key - starts that ref, with the whole sentence kept as the prompt (and the task input). A prompt",
          "naming two or more refs is refused with the start line that picks one. With the workflow named (ID or",
          "--file), --input values alone start it when every required input is given; one missing is input_required,",
          "whose details.next names the `workflow run` command that fills task or pr from the branch (run it in\nthe checkout whose branch holds that pull request).",
          "",
          "Without --dry-run this makes things for real: a worktree and its workspace (as `workspace start`",
          "does), then the first step is typed into the new workspace's agent pane.",
          "",
          "--ref REF takes the place of ID: the workflow comes from a table, not a guess. The config key",
          "workflows.by_ref.<kind> (jira, github_pr, github_issue or branch), then workflows.default, names it; with no",
          "default, the one workflow whose applies_to: lists the kind (or has none) is used. The project's own",
          "definitions count first (a project file hides the same id elsewhere); the routing line and routed.definition_source",
          "say where the one chosen was found. Several fit: refused with",
          "no_default_workflow, listing them. A default that names no workflow, or one whose applies_to: leaves out the",
          "kind, is refused with invalid_workflow_default (--force starts the second kind anyway). The rest is a normal start.",
          "",
          "--file PATH takes the place of ID: the workflow is read from that YAML file, not from an installed",
          "definition. The file names itself (a string `id:` key, else its file name); a file that names no id is",
          "refused. Its `extends:` parents resolve from the installed definitions, and an installed definition of the",
          "same id draws a warning that this run uses the file instead. You vouch for the file."
        ],
        options: [["--ref REF", "Route REF to a workflow by its kind instead of naming an ID; not with an ID, a REF or --prompt"],
          ["--file PATH", "Run the workflow definition in this YAML file instead of an installed ID (it names itself: an `id:` key, or its file name); you vouch for the file; not with --ref or an ID"],
          ["--prompt TEXT", "The task as free text (the workflow's task input, and the branch's name when there is no REF); a ref the sentence names - a GitHub pull request or issue URL, an Atlassian ticket URL or a bare JIRA key - becomes the REF, with the whole sentence kept"],
          ["--branch BRANCH", "The branch for a --prompt (default: the prompt's words), or for an input-only start (default: the task input's words); refused with a REF"],
          ["--slug", "Add the ticket title's words to a JIRA or issue branch, as `workspace start --slug`"],
          ["--base REF", "The branch or ref a new branch starts from"],
          ["--input KEY=VALUE", "A value for one of the workflow's inputs (repeatable); with an ID or --file, inputs alone start the workflow when every required one is given"],
          ["--note TEXT", "Added to every step's instructions"],
          ["--agent-kind KIND", "The coding agent the main agent pane runs: #{AGENT_KINDS}"],
          ["--[no-]headless", "Start the session in plain tmux, as `workspace start --headless`"],
          ["--prompt-timeout DURATION", "How long to wait for the coding agent to be ready (default 60s)"],
          ["--force", "Start although the workflow's applies_to: does not list the REF's kind (workflow_not_for_ref otherwise)"],
          ["--dry-run", "Check everything and make nothing"], JSON_OPT],
        examples: [
          ["workspace workflow start rpiv PROJ-101", "make a workspace for the ticket and run rpiv in it"],
          ["workspace workflow start rpiv --prompt \"https://github.com/o/r/pull/12 fix the login bug\"", "the pull request the sentence names becomes the REF, and the whole sentence the task"],
          ["workspace workflow start rpiv --input pr=12 --input task=\"fix the login bug\"", "no REF and no --prompt: start when every required input is given"],
          ["workspace workflow start --prompt \"add a hello script\"", "no ID and no ticket: the configured prompt workflow, started from a sentence"],
          ["workspace workflow start --ref PROJ-101", "the same, and with no key set, the one workflow that fits a JIRA ref"],
          ["workspace workflow start --file ./scratch/rpiv.yml PROJ-101", "make a workspace for the ticket and run a definition file that is not installed anywhere"],
          ["workspace workflow start rpiv --prompt \"add a hello script\"", "no ticket: start from a sentence, with the branch named from its words"],
          ["workspace workflow start rpiv --prompt \"add a hello script\" --branch hello-script", "choose the branch's name yourself"],
          ["workspace workflow start pr-feedback '#123'", "work through the review feedback on pull request 123 (needs gh)"],
          ["workspace workflow start rpiv-auto-approve-v2 --prompt \"add a hello script\"", "the recommended preset for a run no person watches: reviewers the engine runs approve the plan in place of the gate, then the built branch"]
        ]
      },
      "status" => {
        usage: ["workflow status [RUN | --name WORKSPACE | --project [NAME] | --all] [--going | --since DURATION] [--table] [--json]", "workflow status --needs-me [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Show the runs still going, each with its step and why it is stuck",
        about: [
          RUN_ID + " With RUN, shows that one run.",
          "RUN names its own workspace, so it takes no --name, --project or --all. Without RUN, give at most one of",
          "them: no flag shows this workspace's runs still going, --name another workspace's, --project the main",
          "checkout's and its worktrees' runs, finished ones too, and --all every workspace's, finished ones too.",
          "",
          "A run that is not moving says why: waiting_lock, waiting_you, turn_ended_incomplete, failed_check,",
          "budget_spent (the definition's token budget is used up), run_timed_out (its timeout is used up), retry_backoff (a failed step's retry is waiting",
          "out its on_fail backoff) or pane_gone, with the",
          "commands that resolve it. A parked resume shows as the flag `parked`.",
          "",
          "When a step's agent exited or its pane is gone, it may restart on its own (workflows.infra_retry.max,",
          "default 2). Turn that off with `workspace config set workflows.infra_retry.max 0`. While it waits,",
          "status prints `step restarts on its own: restart 1 of 2 in 4m` (`step restart held (run paused)` when",
          "paused, `restarting the step now` while one runs), and --needs-me leaves the run out. When the",
          "restarts are used up (`automatic restarts used up (agent exited)`) or one stopped",
          "(`automatic restart stopped (agent exited): WHY`), run `workflow resume RUN` (`--restart-step` starts the",
          "step again in a new attempt) or `workflow cancel RUN`. With --json this is `current.infra_retry`:",
          "cause, n, max, due, state (scheduled, restarting or exhausted) and reason; null when there is none.",
          "",
          "--needs-me lists only the runs that wait for you, in every workspace, longest wait first: a gate, an open",
          "question, a permission prompt, a failed check, a gone pane, or a stall (idle, or noted by `workflow sweep`),",
          "each with the next command from the run's own actions. A run that is working, queued for a lock, waiting out a",
          "backoff, parked or holding for background tasks is left out; so are finished runs. --name or --project narrows",
          "it; --all, RUN and --table are refused. Nothing waiting prints a line and exits 0.",
          "",
          "--going leaves out finished runs; --since D adds the runs that ended within D (2d, 12h, 90m) to those going,",
          "at every scope. Each takes no RUN or --needs-me, and they do not go together.",
          "",
          "--table shows one row per run, finished ones too at every scope, with its workspace as it is now: live, stopped",
          "or gone, and whether its config, tmux session, worktree and state directory exist (? when that could not be read).",
          "Stopped keeps its config with no tmux session; gone has no config left."
        ],
        options: [name_opt("Only this workspace's runs (default: the current workspace)"), ["--project [NAME]", "All runs of a project, finished too (NAME, or the project of the current workspace)"], ["--all", "Every workspace's runs, finished too"], ["--going", "Only the runs still going, leaving out finished ones"], ["--since DURATION", "The runs still going plus those that ended within DURATION (2d, 12h, 90m), at every scope"], ["--table", "One row per run with its workspace's status and what still exists, finished runs too"], ["--needs-me", "Only the runs still going that wait for you, in every workspace, with the next command"], JSON_OPT],
        examples: [
          ["workspace workflow status", "the runs still going in this workspace, each with its step and why it is stuck"],
          ["workspace workflow status RUN", "one run, going or finished"],
          ["workspace workflow status --name my-app", "only the runs of one workspace"],
          ["workspace workflow status --project", "the main checkout's and its worktrees' runs, finished too"],
          ["workspace workflow status --all", "every workspace's runs, finished too"],
          ["workspace workflow status --all --since 2d", "the runs going and those that ended in the last two days"],
          ["workspace workflow status --all --table", "each run beside whether its workspace is live, stopped or gone"],
          ["workspace workflow status --needs-me", "what is waiting for you across every workspace, with the command that moves each on"],
          ["workspace workflow status --needs-me --json", "the same rows for a script: code, waiting_seconds and next_action"],
          ["workspace workflow status --json", "for a script: each run's state, reason and the commands that resolve it"]
        ]
      },
      "attempts" => {
        usage: ["workflow attempts [RUN] [--attempt-of STEP] [--json]"],
        summary: "Show what a run recorded about each attempt",
        about: [
          RUN_ID,
          DEFAULT_RUN,
          "",
          "A going or finished run, oldest attempt first: step, attempt, outcome, code, HEAD before>after, how long it",
          "took and the main thread's tokens (in/out). --json adds the agent, session, hashes, packs, outputs, the",
          "check that ran and each attempt's reasons. A field an older run never recorded is - (null). Waits that no",
          "attempt owned are listed after the table (unowned_reasons). Reads the run file and writes nothing."
        ],
        options: [["--attempt-of STEP", "Only this step's attempts (an unknown step is refused as unknown_step)"], JSON_OPT],
        examples: [
          ["workspace workflow attempts RUN", "why a run took seven resumes: each attempt, how it ended and what it cost"],
          ["workspace workflow attempts RUN --attempt-of implement", "only the implement step's attempts"],
          ["workspace workflow attempts RUN --json", "for a script: one row per attempt, with sessions, hashes and reasons"]
        ]
      },
      "trace" => {
        usage: ["workflow trace RUN [--table] [--json]"],
        summary: "Show a run as a timeline: every transition, its spans and where the time went",
        about: [
          RUN_ID,
          "",
          "A going or finished run, oldest event first. The default is text: one line per transition (time in UTC,",
          "step, attempt, what happened), then the totals. --table prints one grid row per transition instead.",
          "A row ends with the time since the step's previous row. A row with no #N is a step-level transition, such as plan",
          "passed -> waiting at a gate. A running -> running row is a stamped event that did not change state.",
          "--json prints one document: run, trace_id, transitions, spans (attempt, review_round, gate, wait, stall",
          "and downtime), totals and warnings; with both --json and --table, --json wins. A value the run never",
          "recorded is - (null), never 0.",
          "",
          "Totals: wall is start to end (or now); active is the time the run's clock ran; stopped is the time it",
          "stood still (wall minus active, including daemon downtime). The waiting reasons (a gate, a question, a",
          "failed check and so on) can overlap, so together they can add up to more than stopped. Machine waits",
          "(a lock, a retry backoff) sit inside active. Tokens, loops and attempts are counted over the run.",
          "Reads the run file and its events and writes nothing."
        ],
        options: [["--table", "One grid row per transition instead of the text timeline"], JSON_OPT],
        examples: [
          ["workspace workflow trace RUN", "where a run's time went: the timeline, then the totals"],
          ["workspace workflow trace RUN --table", "the same transitions as a grid"],
          ["workspace workflow trace RUN --json", "for a script: transitions, spans, totals and warnings"]
        ]
      },
      "audit" => {
        usage: ["workflow audit [RUN] [--attempt-of STEP] [--json]"],
        summary: "Check a run's kept evidence against the hashes recorded for it",
        about: [
          RUN_ID,
          DEFAULT_RUN,
          "",
          "Compares each prompt, check log and output the engine copied to the state directory with the SHA-256 it",
          "recorded, for a going or finished run. OK: the copy matches. CHANGED, MISSING, REPLACED: the copy no longer",
          "holds what was recorded, and the command exits 1. PRUNED: the run's evidence was removed on purpose (see",
          "`workflows.archive.keep_evidence`), so the copy is gone; that is not a mismatch and exits 0.",
          "NOT COPIED, TOO LARGE: nothing was kept, which is not tampering. 'checkout copy differs' notes a prompt or check log edited",
          "since it was copied (a cancelled check may legitimately differ). An attempt from before evidence existed is listed as having none.",
          "History lines the run could not write (logged to event-errors.log) are reported on one line and in",
          "event_errors with --json; they change neither the result nor the exit code.",
          "Reads the run file, the evidence directory and the error log, and writes nothing.",
          "",
          "With --json, next_actions is empty when clean; after a mismatch it offers `workflow files RUN` and one",
          "`workflow attempts RUN --attempt-of STEP` per mismatched step, each with a why naming the counts."
        ],
        options: [["--attempt-of STEP", "Only this step's attempts (an unknown step is refused as unknown_step)"], JSON_OPT],
        examples: [
          ["workspace workflow audit RUN", "has anything the run kept been changed since it was copied?"],
          ["workspace workflow audit RUN --attempt-of implement", "only the implement step's files"],
          ["workspace workflow audit RUN --json", "for a script: one row per file, clean true or false, and event_errors"]
        ]
      },
      "stats" => {
        usage: ["workflow stats [ID] [--last DURATION] [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Show how each step of a workflow went across its runs",
        about: [
          "ID is a workflow definition id (see `workspace workflow show`); it need not exist now, only its runs do.",
          "With ID left out and no --name or --project, the workflow of the resolved run is used (the pane's run,",
          "else the one going in this checkout); with a narrowing flag an explicit ID is needed. An id reached",
          "through a run that is not stored fails as unknown_run.",
          "The runs of one id are counted together, even when two projects have each their own definition of it; with --name or",
          "--project, --json `definition` and a text line say where that project's definition of the id is found now.",
          "Covers the runs going and finished, in every workspace unless --name or --project narrows it. One row",
          "per step, in the order the newest run ran them.",
          "",
          "ATTEMPTS is PASSED + FAILED: the attempts that reached the agent and ended. An attempt never delivered to the",
          "agent did no work and is counted apart (not_delivered in --json), as is one that had not ended",
          "(unfinished); neither is in PASSED, FAILED, MEDIAN or TOKENS/RUN. MEDIAN is the middle time of the ended",
          "attempts. RESUMES counts `workflow resume` on the step (--from names the step it restarted at); a resume does not",
          "say why it was needed. TOKENS/RUN is the mean of the main thread's input, output and cache-creation tokens per run,",
          "over the runs that recorded them: an attempt with no token count (another agent than Claude Code, or a",
          "run from before tokens were recorded) makes its run uncounted for that step, shown as - when no run",
          "has one and with * when only some do. Sub-agents and cache reads are never counted. An attempt that ended with",
          "no result (cancelled, or restarted by a resume) is not in ATTEMPTS, but its tokens are in TOKENS/RUN, as in the",
          "run's budget, so a step can show tokens with no finished attempts; a note under the table says when that happens.",
          "",
          "--last counts the runs that started in the last DURATION (30d, 2w, 12h, 90m). Only the newest finished runs are",
          "kept (`workflows.archive.keep_runs`), so a long window may hold fewer than were made. A run file that cannot be read",
          "is counted in unreadable (a damaged file of another workflow too, since its workflow cannot be told) and the command exits 3 (status partial) because the figures are then incomplete."
        ],
        options: [
          ["--last DURATION", "Only runs started in the last DURATION (30d, 2w, 12h, 90m); a bare number means seconds"],
          name_opt("Only that workspace's runs"),
          ["--project [NAME]", "Only that project's runs (NAME, or the project of the current workspace)"],
          JSON_OPT
        ],
        examples: [
          ["workspace workflow stats rpiv", "how every step of rpiv has gone, in every workspace"],
          ["workspace workflow stats rpiv-auto-approve --last 30d", "only the runs of the last 30 days"],
          ["workspace workflow stats rpiv --project", "only this project's runs"],
          ["workspace workflow stats rpiv --json", "for a script: counts, median_seconds and tokens per step"]
        ]
      },
      "compare" => {
        usage: ["workflow compare [ID] [--by definition | --by version | --by pack:NAME] [--last DURATION] [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Set a workflow's runs side by side, grouped by definition, version or pack text",
        about: [
          "ID is a workflow definition id; it need not exist now. Covers the runs going and finished, in every workspace unless",
          "--name or --project narrows it. --by definition (the default) groups runs by the sha256 of the definition they ran;",
          "--by version groups them by the `version:` of the definition they stored (a run with none is in the unknown group; numeric order);",
          "--by pack:NAME groups them by the sha256 of that pack's text in the instructions their agent was sent. A run counts in one",
          "group. If a pack's text changed between a run's attempts, the run is in the mixed group; a run stored without the hash",
          "is in the unknown group. A run that did not use the pack, or never delivered an attempt, is counted apart and in no group,",
          "and a pack no run used gives no groups (exit 0), since archived runs may not have kept it.",
          "",
          "RUNS is every run in the group. PASS-1ST is the share of settled runs that were a first try: they completed and every",
          "step they reached had one delivered attempt, which passed (a rejected gate, a `resume --from` rerun or a loop is a miss;",
          "an attempt that never reached the agent is not). Settled runs: every completed run, every run ended as failed, plus a cancelled run or a run waiting",
          "on failed_check, budget_spent or run_timed_out that missed. A clean cancelled run and a run still going are left out. A stuck run counts",
          "as a miss while it waits; resuming it can only make it a completed miss, never a first try.",
          "RESUMES/RUN is the group's `workflow resume` count (every run in it) divided by its runs. SHA is the first 8 characters; --json has all 64.",
          "",
          "This shows a direction and proves nothing: the tasks differ between runs. The result always ends with a warning saying",
          "so (the `warning` key of --json), and says the sample is too small while any group has fewer than 20 settled runs or there",
          "is only one group. A run file that cannot be read exits 3 (status partial), as in `workflow stats`.",
          "With ID left out and no --name or --project, the workflow of the resolved run is used (the pane's run,",
          "else the one going in this checkout); with a narrowing flag an explicit ID is needed. An id reached",
          "through a run that is not stored fails as unknown_run."
        ],
        options: [
          ["--by GROUP", "definition (default), version or pack:NAME, a pack's name such as plan-review"],
          ["--last DURATION", "Only runs started in the last DURATION (30d, 2w, 12h, 90m); a bare number means seconds"],
          name_opt("Only that workspace's runs"),
          ["--project [NAME]", "Only that project's runs (NAME, or the project of the current workspace)"],
          JSON_OPT
        ],
        examples: [
          ["workspace workflow compare rpiv-auto-approve", "runs grouped by the definition they ran"],
          ["workspace workflow compare rpiv --by version", "did a newer version of the definition change the results?"],
          ["workspace workflow compare rpiv-auto-approve --by pack:plan-review", "did changing that pack's text change the results?"],
          ["workspace workflow compare rpiv --by pack:commits --last 30d --json", "for a script: groups with full shas, counts and the warning"]
        ]
      },
      "insights" => {
        usage: ["workflow insights ID [--limit N] [--last DURATION] [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Show where a workflow's recent runs keep retrying, being rejected or stopping",
        about: [
          "ID is a workflow definition id; it need not exist now. Reads the newest runs of that id (--limit, default 20), going and",
          "finished, in every workspace unless --name or --project narrows it. Read only: it writes nothing and prints counts and run",
          "ids, never a reviewer's write-up, a summary or a prompt. Use the ids with `workflow trace RUN`.",
          "",
          "Sections: hot steps (retried or resumed, with the runs and the token mean), repeated rejections (a step, a reviewer and",
          "the blocking verdict comment, or a reviewer's problem code), failed attempts by step and code, holds (budget_spent, run_timed_out,",
          "failed_check) and the effect of each definition, version and pack text, from `workflow compare`, with its warning.",
          "",
          "Thresholds: with fewer than 3 runs it prints \"Not enough runs\" and no rankings. A rejection theme needs the same key in",
          "3 different runs; three rejections in one run count once, and anything less is listed as a single observation.",
          "The store keeps the newest finished runs (`workflows.archive.keep_runs`) across all workflows, so older runs may be gone.",
          "",
          "Exit codes: 0 (also when the workflow has no runs), 1 for a usage error, 3 with status partial when a run file cannot be read,",
          "since the figures are then incomplete."
        ],
        options: [
          ["--limit N", "Read this many of the newest runs (a whole number from 1; default 20)"],
          ["--last DURATION", "Only runs started in the last DURATION (30d, 2w, 12h, 90m); a bare number means seconds"],
          name_opt("Only that workspace's runs"),
          ["--project [NAME]", "Only that project's runs (NAME, or the project of the current workspace)"],
          JSON_OPT
        ],
        examples: [
          ["workspace workflow insights rpiv", "where the last 20 runs of rpiv went wrong"],
          ["workspace workflow insights rpiv --limit 50 --last 30d", "up to 50 runs, from the last 30 days"],
          ["workspace workflow insights rpiv --project --json", "for a script: sections with run ids and next_actions"]
        ]
      },
      "learn reflect" => {
        usage: ["workflow learn reflect RUN [--agent KIND] [--json]"],
        summary: "Ask an agent in a new pane to look back at a finished run and write reflection.md",
        about: [
          RUN_ID,
          "",
          "RUN must be finished (completed, failed or cancelled; a run still going is refused with run_not_finished). Opens a new split",
          "pane in the run's workspace and types one line into it that points at instructions the command writes to",
          "reflection.prompt.md in the run's evidence directory. The agent reads the run's recorded evidence, which the instructions fence as",
          "data, and writes reflection.md next to it. The run's own pane is never used and the run is not changed.",
          "",
          "The pane is bound with kind reflection and a guard keeps its file tools to that one reflection.md. This is a tripwire,",
          "not a sandbox: shell commands are not covered. The binding ends when the agent's turn ends with the file written, or",
          "with the session; end it sooner with `workspace binding clear --pane ID` or by closing the pane. While it lasts, a second",
          "reflection on the same run is refused with reflection_in_progress and plan start and spine start do not type into the pane.",
          "",
          "When reflection.md already exists the command prints its text and path and starts nothing; delete the file to reflect again.",
          "reflection.md and reflection.prompt.md live in the run's evidence directory, <state dir>/.workflows/evidence/RUN/ (the",
          "state dir is ~/.local/state/workspace unless XDG_STATE_HOME says otherwise). Nothing ever reads reflection.md into another",
          "prompt. Both files stay when the run's other evidence is pruned, and go when the run is (`workflows.archive.keep_runs`)."
        ],
        options: [
          ["--agent KIND", "The coding agent the pane runs: #{AGENT_KINDS} (default: the workspace's main agent)"],
          JSON_OPT
        ],
        examples: [
          ["workspace workflow learn reflect wr_261117195535omsd", "start a reflection pane on a finished run, or print the one already written"],
          ["workspace workflow learn reflect wr_261117195535omsd --agent claude", "choose the agent kind instead of the workspace's main agent"],
          ["workspace workflow learn reflect wr_261117195535omsd --agent codex --json", "for a script: the pane id and the path the agent will write"]
        ]
      },
      "learn backfill" => {
        usage: ["workflow learn backfill [--json]"],
        summary: "Give every archived run that has none a line in the permanent runs summary file",
        about: [
          "Reads every archived run and, for each one the runs summary file (<state dir>/.workflows/runs-summary.jsonl) holds no",
          "readable line for, builds the line and adds them all in one append. Takes no RUN. It deletes nothing, and a second run",
          "adds nothing. A damaged line is never taken as proof, so a run with only a damaged line counts as failed, since the",
          "file will not take a second line for that id. Lines added here carry no workspace version, because the version that",
          "ran them is unknown. `workspace self-update` runs this as its last step.",
          "",
          "It prints four counts that add up to the archived runs: added (lines written now), present (runs that already had a",
          "readable line), unreadable (archived files that are not readable runs, so no line can be built) and failed (runs whose",
          "line could not be built or written). The runs behind the last two are named. With --json the document holds",
          "schema_version, ok, status (ok or partial), the four counts, unsummarised (the ids of those runs) and path.",
          "",
          "Exit codes: 0 when every archived run has a line, 3 when some could not be summarised (unreadable or failed above 0),",
          "1 for a usage error or when the summary file cannot be written (the error says why; no partial result is printed)."
        ],
        options: [
          JSON_OPT
        ],
        examples: [
          ["workspace workflow learn backfill", "add the missing summary lines and say how many runs were added, already there or not summarised"],
          ["workspace workflow learn backfill --json", "for a script: the counts, the status and the summary file's path"],
          ["workspace workflow learn backfill --json | jq .status", "ok when every run has a line, partial when some could not be summarised"]
        ]
      },
      "sweep" => {
        usage: ["workflow sweep [RUN | --name WORKSPACE] [--budget-only | --scheduled] [--dry-run] [--json]", "workflow sweep --install | --uninstall [--dry-run] [--json]", "workflow sweep --installed [--json]"],
        summary: "One pass over the runs going: act on the ones that have stopped",
        about: [
          "Looks at every run still going (or one RUN, or one workspace's) and, for a step an agent should be",
          "working on: records a pane or agent that is gone (`step_stalled`; the run keeps its checkout until you",
          "resume or cancel it), starts a workspace's agent daemon that is not running, decides a step whose agent",
          "ended its turn unseen, and applies the step's `on_timeout` (`interrupt` presses the agent's interrupt",
          "keys once; `fail` fails the step; `warn`, the default, does nothing). A turn counts as unseen once the pane has",
          "been idle for the definition's `stall`; with no `stall` and no `on_timeout`, only a gone pane or agent and",
          "a missing daemon are acted on. A step whose line was never delivered, when the failure proves the step line",
          "was not typed (pane busy, no daemon socket, a `/clear` not confirmed), is typed again once the pane is idle,",
          "after 15 seconds for a busy pane or 1 minute for the rest, then 5, then 15 minutes, up to the",
          "definition's `redeliver` times (default 10, 0 turns it off); a retried attempt does not count against",
          "max_attempts, and when the retries run out the run waits for you. Nothing retries",
          "unless something runs the sweep; the installed entry and an agent daemon with a run going each run it",
          "every 300 seconds, so the 1 minute backoff can wait up to 5. A held step, a parked resume and a",
          "running check are left alone.",
          "",
          "When a step's agent exited or its pane is gone and its tmux session runs, the sweep schedules a restart",
          "(row action infra_retry_scheduled). After 60 seconds, then 300 and 900, the step starts again in a new",
          "Claude Code pane (the agent daemon's `workflow advance` does it), up to workflows.infra_retry.max times",
          "(default 2, 0 turns it off). When they run out the row action is infra_retries_exhausted: run",
          "`workflow resume RUN` (`--restart-step` for a new attempt) or `workflow cancel RUN`.",
          "",
          "It needs no agent daemon, so a scheduler can run it; a workspace's agent daemon also runs it for its",
          "own workspace every 5 minutes while a run is going. Running it twice records nothing twice. A run",
          "that another process is changing is skipped and looked at on the next pass. A daemon that could not be",
          "started, a failed interrupt, a missing program or an unreadable run file is a failed result (exit 3, or",
          "1 when every result failed). See docs/README.workflow.md.",
          "",
          "To run it on a schedule even with no agent daemon, --install writes a per-user LaunchAgent (every 5",
          "minutes) and loads it; it is never done for you. --uninstall unloads and removes it, --installed says whether it is there and loaded.",
          "The entry records the absolute Ruby, program and PATH it was installed with, so run --install again",
          "after a Ruby or install move. The entry's output goes to sweep.log in the state directory",
          "(~/.local/state/workspace, or $XDG_STATE_HOME/workspace); a pass trims that log to its last 256 KiB when it is over 1 MiB, and writes",
          ".workflows/sweep-last.json there (the last pass, and the last unfiltered one). An entry",
          "installed before that reads as out of date (up_to_date false) until --install runs again.",
          "A plist that is not ours is never touched.",
          "",
          "Next actions:",
          "With --json, next_actions (always present, empty when nothing needs a person) lists what a person can run.",
          "`workflow resume RUN` for a held step or a recorded stall (with the extra-tokens or extra-time need when a",
          "limit is spent, or a pane need for a held retry), `workflow cancel RUN`, `launch WORKSPACE` for a stopped",
          "workspace, `focus WORKSPACE --pane PANE` for a pane waiting on an answer, and `workflow sweep` after a",
          "--dry-run. Each carries the result's reason (or cause) as why."
        ],
        options: [["--name WORKSPACE", "Only this workspace's runs (default: every run going)"],
          ["--dry-run", "Say what would be done and do nothing (also for --install and --uninstall; refused with --installed)"],
          ["--install", "Install and load the launchd entry that runs the sweep every 5 minutes (opt-in)"],
          ["--uninstall", "Unload and remove that entry"],
          ["--installed", "Say whether that entry is installed and loaded; changes nothing"],
          ["--json", "Print one action document (see docs/README.json.md), one result per run looked at, and next_actions"]],
        examples: [
          ["workspace workflow sweep --dry-run", "which stopped runs would a sweep act on?"],
          ["workspace workflow sweep", "act on every run that has stopped"],
          ["workspace workflow sweep RUN", "only this run"],
          ["workspace workflow sweep --name app.worktree-x --json", "for a script: one result per run in that workspace"],
          ["workspace workflow sweep --install --dry-run", "what would installing the 5-minute schedule do?"],
          ["workspace workflow sweep --installed", "is the schedule installed and loaded?"]
        ]
      },
      "recover" => {
        usage: ["workflow recover [--dry-run] [--json]"],
        summary: "Bring going runs back after a reboot",
        about: [
          "After a reboot or the loss of the tmux server, restores each workspace that has a going run no person",
          "is holding, restarts a step that was mid-turn (a new attempt with a fresh conversation, in the run's own pane), and wakes a run that was",
          "between turns (reviewing, checking, a retry backoff). It goes through runs oldest first, one workspace at a time.",
          "",
          "Run `workspace workflow recover --dry-run` first: it lists each run and what would happen, and changes nothing.",
          "Restoring a workspace also brings back its other recorded agent panes, not only the run's.",
          "",
          "Each run gets one result (restarted, restored, skipped, refused, failed). Skipped means nothing needed",
          "doing or a person holds the run. Refused and failed mean the run is still stopped, and the row names the",
          "command to run. With --json, next_actions lists those commands. Exit status: 0, 3 when some results",
          "failed or were refused, 1 when all were.",
          "",
          "A run is restarted at most workflows.recover.max_per_run times (default 2; set it with `workspace config",
          "set workflows.recover.max_per_run N`), so a run that keeps dying is left for you."
        ],
        options: [["--dry-run", "Say what would be done and do nothing"],
          ["--json", "Print one action document (see docs/README.json.md), one result per going run, and next_actions"]],
        examples: [
          ["workspace workflow recover --dry-run", "which going runs would be brought back?"],
          ["workspace workflow recover", "restore their workspaces and restart or wake them"],
          ["workspace workflow recover --json", "for a script: one result per run"]
        ]
      },
      "events" => {
        usage: ["workflow events [RUN] [--since N] [--types A,B] [--follow [--timeout DURATION]] [--json]"],
        summary: "Show a run's history, one line per event",
        about: [
          RUN_ID,
          DEFAULT_RUN,
          "",
          "A going or finished run: n (its line number), ts, type and the rest; oldest first, at most 1000 after",
          "--since N. --json adds truncated and next_since to continue from.",
          "",
          "--follow keeps reading and prints each event as it is appended. It stops by itself once the run has",
          "finished and its history is drained, and prints a last line. With --json it opens with",
          "{\"type\":\"follow_started\",\"run\",\"since\",\"state\",\"current\",\"definition_sha256\"}, each event is one JSON",
          "line, a {\"type\":\"gap\",\"reason\",\"next_since\"} line says lines were lost, and the last is",
          "{\"type\":\"follow_ended\",\"run\",\"state\",\"reason\",\"next_since\"}. reason is completed, cancelled, killed,",
          "failed, pruned (the run was archived and removed; its state is unknown) or timeout.",
          "",
          "--types A,B prints only events of those types (a plain read or --follow); n and next_since still count every",
          "line, so a --since resume neither repeats nor skips. follow_started, gap and follow_ended always print.",
          "--timeout DURATION (30s, 5m, 1h; only with --follow) stops waiting that long after the follow began, even in",
          "the middle of a long backlog, unless the run has already finished.",
          "",
          "Exit codes: 0 completed, pruned, a plain read, Ctrl-C; 1 the run ended cancelled, killed or failed (a",
          "cancelled run used to exit 0); 75 the --timeout ran out while the run was still going."
        ],
        options: [["--since N", "Only events after line N of the history (default 0)"],
          ["--types A,B", "Only events of these types (repeatable, or comma-separated)"],
          ["--follow", "Keep reading until the run has finished and its history is drained"],
          ["--timeout DURATION", "With --follow: stop waiting after this long (30s, 5m, 1h); exit 75"], JSON_OPT],
        examples: [
          ["workspace workflow events RUN --follow", "watch a run's history as it grows"],
          ["workspace workflow events RUN --follow --types step_passed,run_completed --timeout 30m --json", "wait for steps to finish, for at most 30 minutes"],
          ["workspace workflow events RUN --follow --since 40 --json", "one JSON line per new event, then follow_ended"],
          ["workspace workflow events RUN", "a run's history, oldest first"],
          ["workspace workflow events RUN --since 40", "only what happened after line 40"],
          ["workspace workflow events RUN --json", "as one document, for a script"],
          ["workspace workflow events RUN --since 40 --json", "poll for news: pass the document's next_since as --since next time"]
        ]
      },
      "files" => {
        usage: ["workflow files [RUN] [--json]"],
        summary: "List the files a run keeps",
        about: [
          RUN_ID,
          DEFAULT_RUN,
          "",
          "Each attempt's prompt and check log, and each step's produces entries, with whether each exists and",
          "its size (a link is reported, never followed)."
        ],
        options: [JSON_OPT],
        examples: [
          ["workspace workflow files RUN", "what a run kept: prompts, check logs and the files each step writes, with sizes"],
          ["workspace workflow files RUN", "a step ended without its files: the ones shown as missing are what it still owes"],
          ["workspace workflow files RUN --json", "for a script: artifacts_dir and one row per file"]
        ]
      },
      "resume" => {
        usage: ["workflow resume [RUN] [--from STEP | --restart-step] [--note TEXT] [--pane PANE] [--extra-attempts N] [--extra-tokens N] [--extra-time DURATION] [--extra-rounds N] [--json]",
          "workflow resume [RUN] --accept-guard --note WHY [--retry] [--pane PANE] [--extra-attempts N] [--extra-tokens N] [--extra-time DURATION] [--json]"],
        summary: "Get a run going again",
        about: [
          RUN_ID,
          DEFAULT_RUN,
          "",
          "Asks for its lock again, runs a failed or undelivered step again, looks again at a step whose files",
          "were missing, or moves it to the workspace's Claude pane when its own is gone. --from at a waiting",
          "gate is refused from a pane a run is bound to.",
          "",
          "A run waiting at a gate is approved or rejected instead; resume needs --from there. It types the",
          "step into the run's pane again unless an agent is still working on it, or its check is running (then",
          "it does nothing and says so). Use it for a run `workflow status` shows as stuck.",
          "",
          "While the run is paused, resume is refused with `run_paused`: run `workspace workflow unpause RUN` instead.",
          "",
          "Run from the pane it would type into (an agent resuming its own run) it types nothing: the answer is",
          "`parked`, exit 0, and the caller should end its turn. The agent daemon carries it out once the turn",
          "is over, within 1 hour, else the run reads waiting_you / parked_timeout. It needs a daemon started",
          "after the upgrade (workspace daemon restart) and a pane in window 0. With a draft in a Claude pane's",
          "input box nothing is typed and the draft stays (pane_busy, input_not_empty).",
          "",
          "After a resume that did not go straight through, one sentence says what the run waits for: a parked",
          "resume (the pane and when the park expires), a retry backoff (when the step starts again), a pane that",
          "looked busy (why), or nothing (the \"Nothing was done\" message stands in for the sentence). The sentence is the",
          "only place the pane, the time and the refusal are said; times are local. --json has the same as `waits`,",
          "null when the resume went through.",
          "",
          "On a step being reviewed (reviewing) it never runs the author again: a round still running is left",
          "alone, a round stopped for a person starts again as a fresh round (spending one of the step's",
          "rounds), and --from ends the round and closes its review window first. It is not parked then, and",
          "--from from the run's own pane is refused (step_reviewing). Once the step has spent its",
          "review.max_rounds, a resume that would start another round, or run again a step its last round",
          "rejected, is refused (review_rounds_spent) unless --extra-rounds N adds N to the step's rounds (N",
          "must cover the overrun; the refusal names the least). --from still goes on, and cancel ends the run.",
          "",
          "A resume that would start an attempt is refused (attempts_spent) when the run has made all its",
          "max_attempts, or (step_attempts_spent) when the step it would run has made all its own max_attempts;",
          "--extra-attempts N adds N to the run's allowance and to that step's, and goes on. N must cover the overrun",
          "(1 for a run exactly spent; the refusal names the least). It is ignored when the resume starts no attempt.",
          "",
          "A run held by its definition's budget (reason budget_spent) is refused the same way (budget_spent)",
          "until --extra-tokens N adds N to its token budget; the total counted is a minimum, since sub-agents",
          "and attempts with no usage are left out.",
          "",
          "A run held by its definition's timeout: (reason run_timed_out) is refused the same way (run_timed_out)",
          "until --extra-time DURATION adds to its timeout. Only active time counts against it: time a person",
          "is waited on (a gate, a parked resume, a held budget, a failed check), time the machine was off or",
          "asleep, and time a step spent stalled do not. With the budget and the timeout both spent, pass both",
          "flags.",
          "",
          "--restart-step is for a step whose agent or pane crashed. It ends the unfinished attempt as interrupted (it",
          "still counts toward max_attempts and the budget) and types the step again into a Claude Code pane in a fresh",
          "conversation, starting with a short summary of the current commit and the plan's tasks. It is typed into the",
          "run's pane if its agent is idle there, otherwise into the one free idle Claude Code pane of the workspace, or",
          "the one named with --pane. Run it as a person from another pane than the run's own. --note, --pane and",
          "--extra-attempts, --extra-tokens and --extra-time still work. It can not be combined with --from,",
          "--accept-guard, --retry or --extra-rounds (use one or the other). Refusals, each ending \"Nothing was changed.\":",
          "  the step has nothing running to restart (no_open_attempt);",
          "  its agent is still working, or its line is still being typed (step_still_working): wait, then run it again;",
          "  several idle Claude Code panes could take it (pane_ambiguous): name one with --pane;",
          "  no Claude Code pane is free to take it (no_agent_pane): start one, or name one with --pane;",
          "  the pane is mid-turn, or a pane named with --pane is the caller's, a review pane or another run's (pane_busy);",
          "  the unfinished attempt could not be closed (restart_not_closed): run it again;",
          "  the run or the step has used all its attempts (attempts_spent, step_attempts_spent) or the token budget",
          "  (budget_spent): add --extra-attempts or --extra-tokens.",
          "",
          "A plain resume of such a crashed step prints a hint to use --restart-step (stderr; `hint` with --json).",
          "A person's resume also gives the step a fresh set of automatic restarts (workflows.infra_retry.max).",
          "",
          "--accept-guard takes a guard stop (failed_check by head_moved, hooks_changed, hidden_changed,",
          "no_commit, operation_in_progress, tracked_changed or protected_changed) as a person's decision; any other stop is",
          "refused (guard_not_stopped). It needs --note WHY, and is refused from a pane bound to a run. HEAD",
          "now becomes the run's base_sha and the guard's snapshot is taken again (guard_base_unreadable, and",
          "nothing changed, when it can't be read). Only the guard is accepted: the step's produces files,",
          "require: proofs and status: check still run, and only when they pass does its attempt read overridden",
          "and the step pass (its review round or gate still applies); else it stops on their reason. With",
          "--retry the step runs again as a new attempt instead, counted against max_attempts; refused",
          "(guard_cannot_pass) while no_commit or operation_in_progress would stop it again. --from can't go",
          "with it. Later guarded steps measure from the new base. The note is recorded on a guard_overridden",
          "event and given to the next attempt, after a line naming the guard and the new base. A protected_changed",
          "stop leaves the base alone: every protected file that differs now (not only those the stop names) is",
          "hashed again as it is, a deleted one is no longer protected, and a protected_accepted event records each",
          "path with its old and new sha256 and its owner step."
        ],
        options: [["--from STEP", "Start again at this step"], ["--restart-step", "Start a crashed step again in a fresh conversation"], WORKFLOW_NOTE, PANE_OPT, EXTRA_ATTEMPTS_OPT, EXTRA_TOKENS_OPT, EXTRA_TIME_OPT, EXTRA_ROUNDS_OPT,
          ["--accept-guard", "Accept the guard stop the run waits on (needs --note WHY)"],
          ["--retry", "With --accept-guard: run the stopped step again instead of passing it"], JSON_OPT],
        examples: [
          ["workspace workflow resume RUN", "pick a stuck run up again: its lock is asked for again, a failed step runs again"],
          ["workspace workflow resume RUN --from implement", "start again at the implement step of rpiv"],
          ["workspace workflow resume RUN --note \"The migration is already applied.\"", "tell the next attempt something"],
          ["workspace workflow resume RUN --pane %19", "the run's pane is gone: carry on in another pane of the workspace"],
          ["workspace workflow resume RUN --restart-step", "the step's agent or pane crashed: start it again in a fresh conversation"],
          ["workspace workflow resume RUN --extra-rounds 2", "a review spent its max_rounds: allow two more rounds and go on"],
          ["workspace workflow resume RUN --accept-guard --note \"I rebased on purpose.\"", "accept a head_moved stop: the step's other checks run, measured from HEAD now"],
          ["workspace workflow resume RUN --accept-guard --retry --note \"Hooks were updated upstream.\"", "accept the stop and run the step again"]
        ]
      },
      "cancel" => {
        usage: ["workflow cancel [RUN] [--reason TEXT] [--json]"],
        summary: "End a run and release the locks it holds",
        about: [RUN_ID, DEFAULT_RUN, "", "It does not type into the pane: the agent there is left as it is. A run that has ended is refused.",
          "A step being reviewed has its round ended (the round's usage recorded) and its review window closed.",
          "An agent must give --reason; a person may. The reason is kept on the run and its run_cancelled event and shown in status."],
        options: [["--reason TEXT", "Why (1 to 4000 characters); required from an agent"], JSON_OPT],
        examples: [
          ["workspace workflow cancel RUN", "give up on a run that is going wrong; its locks are released"],
          ["workspace workflow cancel RUN", "end a run that waits at a gate you will not pass or for a lock you no longer need"],
          ["workspace workflow cancel RUN --reason \"The plan changed.\"", "say why; an agent must"],
          ["workspace workflow cancel RUN --json", "for a script: one action document"]
        ]
      },
      "pause" => {
        usage: ["workflow pause [RUN] [--interrupt] [--reason TEXT] [--json]"],
        summary: "Hold a run: nothing new starts until you unpause it",
        about: [RUN_ID, DEFAULT_RUN, "",
          "Pausing does not stop the agent's current turn unless you give --interrupt. When that turn ends, the run",
          "holds instead of starting the next step. While paused, no step, retry or review round starts, and the",
          "step's and round's time limits stop counting. Run `workflow unpause` to let it go on.",
          "",
          "While paused, `workflow resume` (also one made from the run's own pane, which would wait for the",
          "agent's turn to end) is refused (run_paused): unpause first. A resume already waiting is dropped. A run that has ended is refused (run_not_active), and so is one",
          "already paused (already_paused).",
          "",
          "With --interrupt, the agent's interrupt keys are pressed in the run's pane if the agent is working there, and",
          "`interrupted` in --json says whether they were. `workflow unpause` then tells the agent to continue.",
          "--interrupt is refused (bound_pane) from a pane bound to a run and from a process under the run's own pane."],
        options: [["--interrupt", "Also press the agent's interrupt keys in the run's pane if the agent is working"],
          ["--reason TEXT", "Why (1 to 4000 characters); kept with the pause and shown in status"],
          JSON_OPT],
        examples: [
          ["workspace workflow pause RUN", "hold a run while you look at what it did"],
          ["workspace workflow pause RUN --interrupt --reason \"wrong branch\"", "stop the agent's turn too, and say why"],
          ["workspace workflow pause RUN --json", "for a script: one action document with outcome `paused` and `interrupted`"]
        ]
      },
      "unpause" => {
        usage: ["workflow unpause [RUN] [--json]"],
        summary: "Let a paused run go on, doing what the pause held",
        about: [RUN_ID, DEFAULT_RUN, "",
          "Starts the step, line or review round the pause held back, or looks at a turn that ended while paused. If",
          "`pause --interrupt` stopped the agent, it is told to continue once its pane is idle. An agent that is still",
          "working is left alone. `unpaused` in --json says what was done: `action`, `held`, and `continued` or",
          "`warning` when the agent was told to continue. It exits 0 even when that is still waiting for the pane, so a",
          "script should check `continued` and `warning`. A run that is not paused is refused (not_paused), and so is",
          "one that has ended (run_not_active). It is refused (bound_pane) from a pane bound to a run and from a",
          "process under the run's own pane, so the run's agent cannot lift a person's pause."],
        options: [JSON_OPT],
        examples: [
          ["workspace workflow unpause RUN", "let a run you paused carry on"],
          ["workspace workflow unpause RUN && workspace workflow status RUN", "carry on, then see what the unpause started"],
          ["workspace workflow unpause RUN --json", "for a script: one action document with the `unpaused` block"]
        ]
      },
      "approve" => {
        usage: ["workflow approve [RUN] [--step STEP [--attempt N]] [--note-sha256 HEX] [--note TEXT] [--json]"],
        summary: "Pass a run's gate",
        about: [
          RUN_ID,
          DEFAULT_RUN,
          "",
          "Refused from a pane a run is bound to and from a process under the run's own pane, so an agent",
          "doesn't pass its own plan by mistake. When the gated step's first file starts with `note: FILE`, the",
          "note's sha256 is recorded and given to the next step. With --step (and --attempt) it is refused with",
          "gate_not_waiting unless the run waits at that step's gate."
        ],
        options: [["--step STEP", "The gated step you saw (current.step in status --json); refused unless the run waits there"],
          ["--attempt N", "That step's attempt you saw (current.attempt); needs --step"],
          ["--note-sha256 HEX", "The sha256 of the gate's note you read (gate_file.sha256); refused with stale_revision when it changed"],
          WORKFLOW_NOTE, JSON_OPT],
        examples: [
          ["workspace workflow approve RUN", "pass the gate a run waits at (`workflow status` shows it as waiting_you)"],
          ["workspace workflow approve RUN --note \"Skip the migration.\"", "pass it and tell the next step something"],
          ["workspace workflow approve RUN --step plan --attempt 2", "pass it only if the run still waits at the plan step, attempt 2"],
          ["workspace workflow approve RUN --step plan --attempt 2 --note-sha256 HEX", "pass it only if the plan note is still the one you read (HEX is gate_file.sha256)"]
        ]
      },
      "reject" => {
        usage: ["workflow reject [RUN] --note TEXT [--step STEP [--attempt N]] [--to STEP] [--extra-attempts N] [--extra-tokens N] [--extra-time DURATION] [--json]"],
        summary: "Turn a run's gate down",
        about: [
          RUN_ID,
          DEFAULT_RUN,
          "",
          "The gated step (or --to an earlier one) runs again with the note. Refused from a pane a run is bound",
          "to and from a process under the run's own pane, as approve is. It is refused (attempts_spent) when",
          "the run, or the step it would run, has made all its max_attempts (step_attempts_spent), unless",
          "--extra-attempts N adds to the allowances; N must cover the overrun (1 for a run exactly spent). The",
          "same goes for a spent token budget (budget_spent) and --extra-tokens N, and a spent run timeout",
          "(run_timed_out) and --extra-time DURATION."
        ],
        options: [["--note TEXT", "Why; given to the next attempt"],
          ["--to STEP", "The step to run again (the gated step, or one before it)"],
          ["--step STEP", "The gated step you saw (current.step in status --json); refused unless the run waits there"],
          ["--attempt N", "That step's attempt you saw (current.attempt); needs --step"], EXTRA_ATTEMPTS_OPT, EXTRA_TOKENS_OPT, EXTRA_TIME_OPT, JSON_OPT],
        examples: [
          ["workspace workflow reject RUN --note \"Too big; split it.\"", "send the gated step back; it runs again with the note"],
          ["workspace workflow reject RUN --note \"Research the API first.\" --to research", "go back to an earlier step of rpiv instead"],
          ["workspace workflow reject RUN --note \"Too big; split it.\" --step plan --attempt 2", "turn it down only if the run still waits at the plan step, attempt 2"]
        ]
      },
      "advance" => {
        hidden: true,
        usage: ["workflow advance RUN [--turn-ended --pane ID [--turn-started AT] [--stopped-at AT] [--background-task TYPE:ID]... [--transcript-path PATH]]"],
        summary: "Move a run on; the agent daemon runs this when a turn ends",
        about: ["It is not meant to be typed. #{RUN_ID} It prints nothing.", "",
          "Typed by hand it decides the run's step as the daemon would, so use `workflow resume` instead."],
        options: [["--turn-ended", "A turn ended in the run's pane"],
          ["--pane PANE", "The run's pane"],
          ["--turn-started AT", "When that turn began (ISO 8601)"],
          ["--stopped-at AT", "When the daemon saw that turn end (ISO 8601)"],
          ["--background-task TYPE:ID", "A background task still going when the turn ended (repeatable)"],
          ["--transcript-path PATH", "The agent's transcript, for the status line its last message ends with"]],
        examples: [
          ["workspace workflow advance RUN", "nudge a stuck run: it waits on a lock, or its check never finished; it moves on if it can"],
          ["workspace workflow advance RUN --turn-ended --pane %19", "what the agent daemon runs when the agent in pane %19 finishes answering, so the run can go to its next step"],
          ["workspace workflow advance RUN --turn-ended --pane %19 --turn-started \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"", "the same, saying when that answer began"]
        ]
      }
    }.freeze

    PIPELINE_ABOUT = "This command will be removed in a later release; use `workspace workflow`.".freeze
    PIPELINE_WORK_ITEM = ["--work-item REF", "Work item reference (e.g. WC-42)"].freeze

    PIPELINE = {
      "start" => {
        usage: ["pipeline start PROJECT --work-item REF [--body TEXT] [--json]"],
        summary: "Send a work item into a project's pipeline",
        about: [
          PIPELINE_ABOUT,
          "",
          "Sends the item to the project's running agent daemon (no_daemon when none runs), which takes it",
          "from there. This changes the project's pipeline state for real."
        ],
        options: [PIPELINE_WORK_ITEM,
          ["--body TEXT", "The message to send (default: \"Begin work on REF.\")"],
          ["--json", "Print one action document (see docs/README.json.md) instead of text"]],
        examples: [
          ["workspace pipeline start myapp --work-item WC-42", "hand WC-42 to myapp's agent with the default message"],
          ["workspace pipeline start myapp --work-item WC-42 --body \"/build add OAuth support\"", "say what the first stage should do"],
          ["workspace pipeline start myapp --work-item WC-42 --json", "for a script: one action document, with an error document and code when no agent runs"]
        ]
      },
      "advance" => {
        usage: ["pipeline advance PROJECT --work-item REF [--body TEXT] [--json]"],
        summary: "Mark a work item's running stage complete and move on",
        about: [
          PIPELINE_ABOUT,
          "",
          "Interrupts whatever the stage's pane is doing (Ctrl-C), then types the completion sentinel, even if",
          "the stage has not finished. Needs the project's agent daemon and a stage running for REF."
        ],
        options: [PIPELINE_WORK_ITEM,
          ["--body TEXT", "The text after the sentinel (default: \"manual advance\")"],
          ["--json", "Print one action document (see docs/README.json.md) instead of text"]],
        examples: [
          ["workspace pipeline advance myapp --work-item WC-42", "push WC-42 past a stage that is done but did not say so"],
          ["workspace pipeline advance myapp --work-item WC-42 --body \"done by hand\"", "record why you pushed it on, e.g. a stage you finished by hand"],
          ["workspace pipeline advance myapp --work-item WC-42 --json", "for a script: one action document"]
        ]
      },
      "status" => {
        usage: ["pipeline status PROJECT [--json]"],
        summary: "Show what a project has in flight",
        about: [
          PIPELINE_ABOUT,
          "",
          "Reads the project's saved pipeline state, so it works with no agent running. A project with nothing",
          "in flight says so and exits 0."
        ],
        options: [["--json", "Print JSON ({schema_version, ok, entries}; failures print {schema_version, ok: false, error, code}) instead of a table"]],
        examples: [
          ["workspace pipeline status myapp", "what is myapp working on, and when is each stage due"],
          ["workspace pipeline status myapp --json", "the same as one document, for a script"],
          ["workspace pipeline status api", "a project with nothing in flight says so and exits 0"]
        ]
      },
      "reset" => {
        usage: ["pipeline reset PROJECT [--json]"],
        summary: "Clear a stopped project's pipeline state",
        about: [
          PIPELINE_ABOUT,
          "",
          "Deletes the project's saved pipeline state. Refused while its agent daemon is running."
        ],
        options: [["--json", "Print one action document (see docs/README.json.md) instead of text"]],
        examples: [
          ["workspace pipeline reset myapp", "clear leftover state after stopping myapp's agent"],
          ["workspace pipeline reset myapp --json", "for a script: one action document, an error document if the agent still runs"],
          ["workspace pipeline reset api", "a project with no saved state succeeds too, printing the same line"]
        ]
      }
    }.freeze

    LIBRARY_SCOPES = [
      ["--global", "Only the global store"],
      ["--builtin", "Only the entries that ship with workspace"],
      ["--project [NAME]", "The project's store (NAME, or the project of the current directory)"]
    ].freeze
    LIBRARY_PROJECT = ["--project [NAME]", "The project's store (NAME, or the project of the current directory)"].freeze
    LIBRARY_WORKSPACE = name_opt("The workspace to act on (default: the one of the current directory)")
    LIBRARY_DRY_RUN = ["--dry-run", "Report what would happen and write nothing"].freeze

    LIBRARY = {
      "list" => {
        usage: ["library list [--kind KIND] [--global | --builtin | --project [NAME]] [--json]"],
        summary: "List every library entry visible from here, sorted by kind then name",
        about: [
          "Entries are global unless a project narrows them; a project entry hides a global one of the same",
          "name. `workspace library` alone lists."
        ],
        options: [["--kind KIND", "Only this kind: agent, play, prompt, recipe, skill, spine or tmuxinator template (kind name: template)"], *LIBRARY_SCOPES, JSON_OPT],
        examples: [
          ["workspace library list", "see everything you can use from here: your project's entries, the global ones and the built-in packs"],
          ["workspace library list --kind skill --global", "only the skills in the global store, e.g. before installing one"],
          ["workspace library list --builtin --kind play", "the packs that ship with workspace and that instructions compose can name"],
          ["workspace library list --kind prompt --json", "for a script: the same rows as one JSON document"]
        ]
      },
      "show" => {
        usage: ["library show REF [--global | --builtin | --project [NAME]] [--json]"],
        summary: "Print a library entry's body",
        about: [
          "REF is kind/name, or a bare name when one kind has it. The body is printed as it is, so you can pass",
          "it on, e.g. workspace start BRANCH --prompt \"$(workspace library show prompt/kickoff)\"."
        ],
        options: [*LIBRARY_SCOPES, JSON_OPT],
        examples: [
          ["workspace library show prompt/kickoff", "read back a prompt you saved, exactly as it will be sent"],
          ["workspace library show kickoff", "the same with a bare name, when only one kind has an entry called kickoff"],
          ["workspace library show play/commits --builtin", "read a pack that ships with workspace before you rely on it"],
          ["workspace library show kickoff --json", "for a script: the entry and its body as one JSON document; a name nothing has exits 1 with unknown_library_entry"]
        ]
      },
      "info" => {
        usage: ["library info REF [--global | --builtin | --project [NAME]] [--json]"],
        summary: "Show a library entry's kind, scope, path, link target, description and modified time",
        about: [
          "REF is kind/name, or a bare name when one kind has it. effective says whether this entry is the one",
          "`library show` prints; it is false when a project entry of the same name hides a global one."
        ],
        options: [*LIBRARY_SCOPES, JSON_OPT],
        examples: [
          ["workspace library info kickoff", "find out where an entry lives and whether it is a link, and whether it is the one `library show` prints"],
          ["workspace library info play/commits --builtin", "see the path and description of a built-in pack"],
          ["workspace library info skill/write-tests --global --json", "for a script: the global copy's details as one JSON document"]
        ]
      },
      "add" => {
        usage: ["library add PATH|- --kind KIND [--as NAME] [--link] [--force] [--project [NAME]] [--dry-run] [--json]"],
        summary: "Copy a file or directory into the library",
        about: [
          "Copies PATH in (or links it with --link, or reads - from stdin with --as NAME). The name defaults to",
          "the file name in kebab case; identical content is a no-op, different content under the same name",
          "needs --force.",
          "",
          "--kind recipe takes a YAML file of plays, packs, agents, skills, agent_kind and prompt, or of workflow and workflow_inputs (for 'start",
          "--recipe'); --kind skill takes a directory holding SKILL.md; --kind spine takes a folder of",
          "plan-spine stage files (a template for 'spine init'); --kind template takes a folder holding project.yml and",
          "worktree.yml (a tmuxinator template set).",
          "",
          "This writes to the library for real (the global store, or the project's with --project); --dry-run",
          "says what would happen and writes nothing."
        ],
        options: [["--kind KIND", "agent, play, prompt, recipe, skill, spine or tmuxinator template (kind name: template) (required)"],
          ["--as NAME", "The entry name (lowercase letters, digits and hyphens)"],
          ["--link", "Store a symlink to PATH instead of a copy"],
          ["--force", "Replace an entry that has different content"],
          ["--project [NAME]", "Add to the project's store (NAME, or the project of the current directory)"],
          LIBRARY_DRY_RUN, JSON_OPT],
        examples: [
          ["workspace library add kickoff.md --kind prompt", "save a file as the global prompt kickoff, named after the file"],
          ["workspace library add kickoff.md --kind prompt --dry-run", "check first: it reports added, unchanged or the refusal and writes nothing"],
          ["workspace library add kickoff.md --kind prompt --project", "keep it for the project of the current directory only"],
          ["workspace library add ~/Notes/playbook.md --kind play --link", "link a note, so edits to the note show up in the library at once"],
          ["workspace library add ~/Notes/spine-template --kind spine --as team --link", "keep a folder of stage files as a template for 'spine init'"],
          ["workspace library add - --kind prompt --as resume-note < resume.txt", "save text from stdin, which needs --as for the name"],
          ["workspace library add kickoff.md --kind prompt --force", "replace kickoff after you changed the file; without --force a different file under that name exits 1 with an error"]
        ]
      },
      "update" => {
        usage: ["library update REF PATH|- [--link] [--project [NAME]] [--dry-run] [--json]"],
        summary: "Replace a library entry's content, or repoint its link",
        about: [
          "REF is kind/name, or a bare name when one kind has it. The entry must already exist in the global",
          "store, or in the project's with --project; this writes it for real unless --dry-run."
        ],
        options: [["--link", "Store a symlink to PATH instead of a copy"], LIBRARY_PROJECT, LIBRARY_DRY_RUN, JSON_OPT],
        examples: [
          ["workspace library update prompt/kickoff kickoff.md", "replace the global prompt with the edited file"],
          ["workspace library update prompt/kickoff kickoff.md --dry-run", "see whether the file differs from the stored prompt: updated or unchanged, nothing written"],
          ["workspace library update kickoff kickoff.md --project", "replace the project's copy only, by bare name"],
          ["workspace library update play/playbook ~/Notes/new-playbook.md --link", "point a linked play at another note"]
        ]
      },
      "remove" => {
        usage: ["library remove REF [--yes] [--force] [--project [NAME]] [--dry-run] [--json]"],
        summary: "Delete a library entry or its link",
        about: [
          "Deletes the entry or its link from the global store, or the project's with --project, for real; the",
          "source file is never touched. It asks first on a terminal. With --json it never asks, so pass --yes",
          "or --dry-run. A tmuxinator template that a tmuxinator.template or tmuxinator.worktree_template key",
          "selects is refused (template_in_use) unless --force, which removes it and warns which keys still name it."
        ],
        options: [["--yes", "Don't ask"], ["--force", "Remove a tmuxinator template a config key still selects"], LIBRARY_PROJECT, LIBRARY_DRY_RUN, JSON_OPT],
        examples: [
          ["workspace library remove prompt/kickoff", "delete a global entry, answering the question on the terminal"],
          ["workspace library remove prompt/kickoff --dry-run", "see what would go before anything does"],
          ["workspace library remove play/playbook --yes", "delete a linked play without being asked, as a script must; the note it linked stays"],
          ["workspace library remove kickoff --project --yes", "delete the project's copy and let the global one show through again"],
          ["workspace library remove template/team --yes --force", "delete a tmuxinator template even though new configs are set to render from it"]
        ]
      },
      "install" => {
        usage: ["library install REF [--name WS | --user] [--from global|project] [--force] [--dry-run] [--json]",
          "library install [--source N] [--force] [--dry-run] [--json]"],
        summary: "Copy a library skill or agent into a workspace's checkout, or install every library.sources source into the global library",
        about: [
          "With REF: copies to .claude/skills/NAME/ or .claude/agents/NAME.md unless library.install.skills_dir or",
          "agents_dir says otherwise, as start --skill/--agent does for a new workspace: identical content is",
          "unchanged, different content needs --force, a path the repo tracks is never overwritten; the copy is",
          "listed in info/exclude. --user copies to your home-level directory instead",
          "(library.install.user_skills_dir, user_agents_dir; ~/.claude/... by default).",
          "Without REF: fetches each source in `library.sources` (a local directory or a GitHub source), checks",
          "every entry, and writes them to the global store. A source with an invalid entry, or one that would",
          "replace a different global entry, is refused whole (--force replaces); the other sources still install.",
          "This writes files for real; --dry-run reports what it would do and writes nothing."
        ],
        options: [LIBRARY_WORKSPACE,
          ["--user", "Copy to the user-level directory instead of a workspace"],
          ["--from STORE", "Copy the entry of this store, global or project (default: the project's, else global)"],
          ["--source N", "Without a REF: only the Nth source of library.sources (1 is the first)"],
          ["--force", "Replace a copy that has different content; without a REF, a global entry"],
          LIBRARY_DRY_RUN, JSON_OPT],
        examples: [
          ["workspace library install skill/write-tests", "give the workspace you are in a skill from the library"],
          ["workspace library install skill/write-tests --dry-run", "check what would be copied into this workspace's checkout and write nothing"],
          ["workspace library install agent/reviewer --name my-app", "give another workspace a subagent without leaving your directory"],
          ["workspace library install skill/write-tests --user", "make a skill available in every project, from your home directory"],
          ["workspace library install", "install or update everything the configured library.sources hold"],
          ["workspace library install --source 2 --json", "for a script: only the second source, as one JSON document"]
        ]
      },
      "uninstall" => {
        usage: ["library uninstall REF [--name WS | --user] [--force] [--dry-run] [--json]"],
        summary: "Delete the copy of a library entry that `library install` made",
        about: [
          "Deletes the copy of REF that `library install` made in a workspace's checkout, or with --user from",
          "the home-level directory. A copy that differs from the library entry needs --force; the library entry",
          "and the info/exclude line stay. This deletes files for real; --dry-run reports and deletes nothing."
        ],
        options: [LIBRARY_WORKSPACE,
          ["--user", "Remove the user-level copy"],
          ["--force", "Remove a copy that differs from the library entry"],
          LIBRARY_DRY_RUN, JSON_OPT],
        examples: [
          ["workspace library uninstall skill/write-tests", "take a skill back out of the workspace you are in"],
          ["workspace library uninstall skill/write-tests --dry-run", "see which copy would be deleted from this workspace's checkout"],
          ["workspace library uninstall agent/reviewer --name my-app", "take a subagent out of another workspace"],
          ["workspace library uninstall skill/write-tests --force", "delete a copy you edited, which would otherwise be refused"],
          ["workspace library uninstall agent/reviewer --user", "remove the copy from your home directory"]
        ]
      },
      "installed" => {
        usage: ["library installed [--name WS | --user] [--kind skill|agent] [--json]"],
        summary: "List the skills and agents installed from the library into a workspace's checkout or your home directory",
        about: [
          "Reads a workspace's checkout (--name WS, default: the current directory's) or the user level",
          "(--user); writes nothing. A copy counts when its name is a library entry's or the repo's",
          "info/exclude lists it; modified = differs from that entry."
        ],
        options: [LIBRARY_WORKSPACE,
          ["--user", "List the user-level copies"],
          ["--kind KIND", "Only skills or only agents"], JSON_OPT],
        examples: [
          ["workspace library installed", "see which skills and agents the workspace you are in got from the library, and which you edited"],
          ["workspace library installed --name my-app --kind skill", "only the skills of another workspace"],
          ["workspace library installed --user --json", "for a script: the copies in your home directory as one JSON document"]
        ]
      }
    }.freeze

    SPINE_IF_REVISION = ["--if-revision REV", "Refuse with stale_revision unless the stage file's revision (from show) is REV"].freeze
    SPINE_BY = ["--by LABEL", "The updated_by label (default: the agent and pane id of $TMUX_PANE, else person)"].freeze

    SPINE = {
      "show" => {
        usage: ["spine show [WORKSPACE] [--name WORKSPACE] [--stage STAGE-PATH] [--body] [--evaluate] [--json]"],
        summary: "Read a workspace's stages",
        about: [
          "The stages are the Markdown files in spine/ of the workspace's notes directory, one per stage",
          "(10-research.md, 20-plan.md, ...), with sub-stages in a folder named like a stage file without .md.",
          "Statuses are read as one of not_started, in_progress, blocked, completed, skipped or unknown. A bad",
          "file is a warning in the answer, never an error, and nothing is written, created or followed through",
          "a link."
        ],
        options: [NAME_OPT,
          ["--stage STAGE-PATH", "Only that stage (with its sub-stages); unknown_stage when there is none"],
          ["--body", "Add the text after the frontmatter (16 KB at most) to the stage, or to the goal without --stage"],
          ["--evaluate", "Judge each stage against the plan, git, the pull request, the review agent and the panes (reads gh and the agent daemon, up to about 5s; an unreadable source leaves its gates unchecked)"],
          JSON_OPT],
        examples: [
          ["workspace spine show", "the stages of the workspace you are in"],
          ["workspace spine show api.worktree-login", "the stages of one workspace by name"],
          ["workspace spine show --stage implement/api --body", "one stage and its sub-stages, with the text after the frontmatter"],
          ["workspace spine show --evaluate", "judge each stage against the plan, git, the pull request and the panes (may take up to about 5s)"],
          ["workspace spine show --json", "one JSON document, with each stage file's revision for --if-revision"]
        ]
      },
      "set" => {
        usage: ["spine set [WORKSPACE] STAGE-PATH [--status VALUE] [--note TEXT] [--owner VALUE] [--if-revision REV] [--recursive] [--by LABEL] [--json]"],
        summary: "Change one stage's status, note or owner",
        about: [
          "Give at least one of --status, --note and --owner. STAGE-PATH is the ids joined with /, as show",
          "reports `path`, such as verify or implement/api. Only the status, note, owner, updated and",
          "updated_by lines of the stage file are rewritten, and a spine_changed event is written. Writers of a",
          "workspace take turns."
        ],
        options: [NAME_OPT,
          ["--status VALUE", "not_started, in_progress, blocked, completed or skipped (or an alias such as done)"],
          ["--note TEXT", "One line of at most 300 characters; alone it changes only the note (empty clears it). With a new status and no --note the note is cleared"],
          ["--owner VALUE", "Who works the stage: a pane id such as %6, you, or an agent label; one line of at most 64 characters (empty clears it). Not with --recursive"],
          SPINE_IF_REVISION,
          ["--recursive", "Also set every sub-stage that is not completed or skipped"],
          SPINE_BY, JSON_OPT],
        examples: [
          ["workspace spine set verify --status in_progress", "mark the verify stage of the workspace you are in as started"],
          ["workspace spine set verify --owner %6 --note \"waiting on CI\"", "record who works the stage and a one-line note, leaving the status alone"],
          ["workspace spine set api.worktree-login review --status completed --note \"2 nits, fixed\"", "mark a stage of one workspace by name completed, with a note"],
          ["workspace spine set implement --status completed --recursive", "complete the stage and every sub-stage that is not completed or skipped"],
          ["workspace spine set verify --status blocked --if-revision 9f8e7d6c --json", "refuse with stale_revision unless the stage file is still at that revision (from spine show --json)"]
        ]
      },
      "check" => {
        usage: ["spine check [WORKSPACE] STAGE-PATH --item N [--item N ...] (--done | --undone) [--if-revision REV] [--by LABEL] [--json]"],
        summary: "Tick or untick items of a stage's Done when checklist",
        about: [
          "N is the item's 1-based position in the stage's '## Done when' checklist, as show lists them. Only",
          "the [ ] or [x] on that item's line changes, not the frontmatter. An item already in the asked state",
          "is left alone. A spine_changed event with change done_when is written. Refuses an item that is not",
          "there (unknown_item)."
        ],
        options: [NAME_OPT,
          ["--item N", "The checklist item, 1-based; repeat for several"],
          ["--done", "Tick the items"],
          ["--undone", "Untick the items"],
          SPINE_IF_REVISION, SPINE_BY, JSON_OPT],
        examples: [
          ["workspace spine check verify --item 2 --done", "tick item 2 of the verify stage's Done when list"],
          ["workspace spine check implement/api --item 1 --item 3 --done", "tick items 1 and 3 of a sub-stage"],
          ["workspace spine check api.worktree-login verify --item 2 --undone", "untick item 2 in one workspace by name"],
          ["workspace spine check verify --item 2 --done --if-revision 9f8e7d6c --json", "refuse with stale_revision unless the stage file is still at that revision (from spine show --json)"]
        ]
      },
      "verify" => {
        usage: ["spine verify [WORKSPACE] STAGE-PATH (--pass | --fail) --note TEXT [--by LABEL] [--if-revision REV] [--json]"],
        summary: "Record a separate check of a completed stage",
        about: [
          "Writes check (passed with --pass, failed with --fail), checked_by, checked_at and check_note, and no",
          "other line. A stage opts in with a check: line in its file (check: required); 'set --status",
          "completed' then makes it check: pending, and any other status resets it to required. Refuses a stage",
          "that has not opted in (check_not_required) and one that is not completed (stage_not_completed). A",
          "spine_changed event with change check is written. The verdict is the checker's: run it from a",
          "different pane or sub-agent than the one that did the stage, never on your own stage (nothing",
          "enforces this)."
        ],
        options: [NAME_OPT,
          ["--pass", "The stage passed its check"],
          ["--fail", "The stage failed its check"],
          ["--note TEXT", "The verdict's note, required, 300 characters at most"],
          ["--by LABEL", "The checked_by label (default: the agent and pane id of $TMUX_PANE, else person)"],
          SPINE_IF_REVISION, JSON_OPT],
        examples: [
          ["workspace spine verify implement --pass --note \"CI green, all 4 items met\"", "record that the completed implement stage passed its check"],
          ["workspace spine verify implement --fail --note \"item 2 is not in the diff\"", "record that it failed its check; the note says why"],
          ["workspace spine verify api.worktree-login review --pass --note \"2 nits, fixed\" --by \"claude %27\"", "check a stage of one workspace by name, under your own label"],
          ["workspace spine verify implement --pass --note \"CI green\" --if-revision 9f8e7d6c --json", "refuse with stale_revision unless the stage file is still at that revision (from spine show --json)"]
        ]
      },
      "goal set" => {
        usage: ["spine goal set [WORKSPACE] TEXT [--if-revision REV] [--by LABEL] [--json]"],
        summary: "Write the goal's title",
        about: [
          "Writes title: in spine/goal.md (one line, at most 120 characters), keeping the rest of an existing",
          "file, and makes the file (spine: 1, title, a '# TEXT' heading) when it is missing. Refuses a",
          "workspace with no spine/ (no_spine). A spine_changed event with change goal is written."
        ],
        options: [NAME_OPT,
          ["--if-revision REV", "Refuse with stale_revision unless goal.md's revision (from show) is REV"],
          SPINE_BY, JSON_OPT],
        examples: [
          ["workspace spine goal set \"Fix the OAuth refresh race\"", "write the goal's title in spine/goal.md of the workspace you are in"],
          ["workspace spine goal set api.worktree-login \"Fix the OAuth refresh race\"", "the same for one workspace by name"],
          ["workspace spine goal set \"Fix the OAuth refresh race\" --if-revision 9f8e7d6c --json", "refuse with stale_revision unless goal.md is still at that revision"]
        ]
      },
      "start" => {
        usage: ["spine start [WORKSPACE] STAGE-PATH [--pane PANE | --spawn KIND] [--play REF] [--headless | --no-headless] [--if-revision REV] [--json]",
          "spine start [WORKSPACE] STAGE-PATH --fan-out [--spawn KIND] [--max N] [--json]"],
        summary: "Get an agent working on one stage",
        about: [
          "Uses the pane named, a new one (--spawn), the stage's owner when it is a live agent pane, else the",
          "main Claude Code or Codex pane; a workspace with no session is launched. It first sets the stage",
          "in_progress with that pane as its owner, then types the brief (the play, the spine pack, and the",
          "stage's path and file), then binds the pane. Refuses a stage that is completed or skipped",
          "(stage_done) or whose depends_on stages are not (stage_waiting), and a pane that is busy (pane_busy).",
          "A pane a going workflow run owns is never typed into (pane_bound_to_run); nothing is written.",
          "",
          "--fan-out starts every sub-stage of STAGE-PATH (the folder named like its file) that is not started",
          "and has no unmet depends_on, each in its own new pane (--spawn, default the main agent's kind), at",
          "most --max; the rest are skipped. It cannot be combined with --pane, --play or --if-revision. One",
          "result per sub-stage: spawned, refused or skipped. Exit status 1 only when nothing was spawned and",
          "something was refused."
        ],
        options: [NAME_OPT,
          ["--pane PANE", "The pane to send the stage to, a pane id (%21) or window.pane (0.1) of the workspace's session"],
          ["--spawn KIND", "Split a new pane and start that agent in it (#{AGENT_KINDS})"],
          ["--play REF", "The play to send (default: the stage's play:, else research, implementation-plan or review by its kind)"],
          ["--[no-]headless", "Launch a workspace that has no session in plain tmux, or not. Default as for `workspace launch` (launch.headless, else the platform rule). No effect when the workspace already has a running session; not with --fan-out"],
          ["--fan-out", "Start every startable sub-stage of STAGE-PATH, each in a new pane"],
          ["--max N", "With --fan-out: spawn at most N panes (default 3)"],
          SPINE_IF_REVISION, JSON_OPT],
        examples: [
          ["workspace spine start verify --headless", "launch a stopped workspace in plain tmux, with no iTerm2 window, then send it the stage's brief"],
          ["workspace spine start verify", "set the verify stage in_progress and type its brief into the stage's owner pane, else the main agent pane"],
          ["workspace spine start api.worktree-login implement/api --spawn codex", "split a new pane, start Codex in it and type the brief there"],
          ["workspace spine start research --pane %21 --play review", "type the brief into pane %21 with the review play instead of the research one"],
          ["workspace spine start implement --fan-out --max 2", "start up to two ready sub-stages, each in a new pane"],
          ["workspace spine start verify --if-revision 9f8e7d6c --json", "refuse with stale_revision unless the stage file is still at that revision (from spine show --json)"]
        ]
      },
      "init" => {
        usage: ["spine init [WORKSPACE] [--name WORKSPACE] [--template NAME] [--dry-run] [--json]"],
        summary: "Create the spine/ folder from a template",
        about: [
          "Creates spine/ in the workspace's notes directory from a spine template (a library entry of kind",
          "spine; the built-in 'default' has the stages research to ship, and a main checkout gets no ship",
          "stage). {{WORKSPACE}}, {{BRANCH}} and {{TITLE}} in the template are filled in. Nothing is overwritten:",
          "when spine/ exists the answer is 'exists' and nothing is written. The notes directory is made if",
          "needed, as 'notes dir --create' does."
        ],
        options: [NAME_OPT,
          ["--template NAME", "The spine template (default: the spine.template config, else default). See: workspace library list --kind spine"],
          ["--dry-run", "Say what would be written and write nothing"], JSON_OPT],
        examples: [
          ["workspace spine init --dry-run", "preview the files for the workspace you are in; nothing is written"],
          ["workspace spine init", "write spine/ from the default template for real, unless spine/ exists (then it says exists)"],
          ["workspace spine init api.worktree-login --template team", "write it for one workspace by name from your spine template named team (workspace library list --kind spine shows them)"],
          ["workspace spine init --json", "the same as one JSON document"]
        ]
      }
    }.freeze

    BINDING_PANE = ["--pane PANE", "Pane id (%19); defaults to $TMUX_PANE, the pane the command runs in"].freeze
    BINDING_JSON = ["--json", "Print one JSON action document"].freeze
    BINDING_ABOUT = "A binding ties a tmux pane to a workflow run, a PR review or a library play, so session-event can remind the agent in it of its subject.".freeze

    BINDING = {
      "set" => {
        usage: ["binding set [WORKSPACE] [--pane PANE] --kind run|review|play|reflection --id ID [--step STEP] [--attempt N] [--focus TEXT] [--instructions PATH] [--artifacts PATH] [--pack NAME]... [--name NAME] [--json]"],
        summary: "Bind a pane to a workflow run, a PR review or a library play",
        about: [
          "When the agent in a bound pane starts a session (startup, /clear, resume or compact), session-event",
          "reminds it of its subject, so it survives a lost context. Nothing is typed into the pane. A pane is",
          "stored by its tmux pane id (%19) and only counts in the tmux session it was bound in. Setting a",
          "binding replaces the whole earlier one, its packs included. This records the binding for real, in",
          "bindings.json; there is no dry run."
        ],
        options: [name_opt("Workspace name (default: the project detected from the current directory)"),
          ["--pane PANE", "Pane id (%19) or window.pane (0.1) of the workspace's own session; defaults to $TMUX_PANE"],
          ["--kind KIND", "run, review, play or reflection"],
          ["--id ID", "Run id, review id such as acme/api#835, or play/NAME"],
          ["--step STEP", "Step name"],
          ["--attempt N", "Step attempt, 1 or more"],
          ["--focus TEXT", "Review focus, e.g. security"],
          ["--instructions PATH", "File holding the pane's instructions; stored as an absolute path"],
          ["--artifacts PATH", "Directory holding the subject's artifacts; stored as an absolute path"],
          ["--pack NAME", "Library pack the agent is also reminded of (repeatable; replaces the stored list; see `workspace instructions --help`)"],
          BINDING_JSON],
        examples: [
          ["workspace binding set --kind play --id play/orchestrator", "from inside the agent's own pane: remind it of a play after a /clear"],
          ["workspace binding set my-app --pane %5 --kind run --id wr_01 --step implement --attempt 2", "bind the pane of a workflow run's second implement attempt"],
          ["workspace binding set my-app --pane 0.1 --kind review --id acme/api#835 --focus security", "bind a review pane by window.pane, with the focus the reviewer was given"],
          ["workspace binding set --pane %5 --kind play --id play/research --pack commits --pack notes", "also remind the agent of two packs, which replaces any packs stored before"],
          ["workspace binding set --pane %5 --kind run --id wr_01 --json", "for a script: the stored binding as one JSON action document"]
        ]
      },
      "show" => {
        usage: ["binding show [--pane %ID] [--json]"],
        summary: "Print a pane's binding",
        about: [BINDING_ABOUT, "It is marked stale when the pane is no longer in the tmux session and slot it was bound in; a stale binding is not announced."],
        options: [BINDING_PANE, BINDING_JSON],
        examples: [
          ["workspace binding show", "from inside an agent's pane: what it is reminded of after a /clear"],
          ["workspace binding show --pane %5", "check a pane after a restore: is its binding stale?"],
          ["workspace binding show --pane %5 --json", "for a script: stale, packs and plays as fields; a pane with no binding exits 1 with not_bound"]
        ]
      },
      "clear" => {
        usage: ["binding clear [--pane %ID] [--json]"],
        summary: "Remove a pane's binding",
        about: [BINDING_ABOUT, "This removes the pane's entry from bindings.json for real; nothing is typed into the pane."],
        options: [BINDING_PANE, BINDING_JSON],
        examples: [
          ["workspace binding clear", "from inside the agent's pane: stop reminding it once its work is done"],
          ["workspace binding clear --pane %5", "unbind another pane, e.g. one whose run was cancelled"],
          ["workspace binding clear --pane %5 --json", "for a script: the removed binding as one JSON action document; a pane with no binding exits 1 with not_bound"]
        ]
      }
    }.freeze

    STEP = {
      "done" => {
        usage: ["step done [--status pass|fail|done|running|needs_input|stuck] [--step STEP] [--summary TEXT] [--code WORD] [--run RUN_ID] [--json]"],
        summary: "Record what you say about a workflow step, then end your turn",
        about: [
          "For the agent working on a workflow step, run from the pane the run is bound to. --status fail fails",
          "the step at the turn's end without running its check. It is not required: a step is decided when the",
          "agent's turn ends, from the files it was told to leave and the step's check (see `workspace",
          "workflow --help`)."
        ],
        options: [["--status STATUS", "pass (default), fail, or a stated status: done, running, needs_input, stuck (--summary is its detail)"],
          ["--step STEP", "The fan_out sibling to report on, when this pane is bound to its group"],
          ["--summary TEXT", "One line about what was done, or what is left"],
          ["--code WORD", "A word for why, kept with a failed step: starts with a lowercase letter, then lowercase letters, digits, _ (at most 40); not one the engine uses (e.g. check_failed, head_moved)"],
          ["--run RUN_ID", "The run to report on, when this process has no pane binding (a subagent or background run, no $TMUX_PANE); with no --run, the checkout's one going run is used when unambiguous"],
          JSON_OPT],
        examples: [
          ["workspace step done", "record a pass for the step your pane is on; then end your turn"],
          ["workspace step done --summary \"Plan written; three commits.\"", "record a pass with one line on what was done"],
          ["workspace step done --status fail --summary \"Two specs still fail in billing.\"", "fail the step when the turn ends, without running its check"],
          ["workspace step done --status fail --code not_reproduced --summary \"The failure did not happen locally.\"", "fail it with a word for why, kept with the failed step"],
          ["workspace step done --summary \"Docs written\" --json", "the same as one JSON document; outside a run's pane it exits 1 with not_bound"]
        ]
      },
      "status" => {
        usage: ["step status [--run RUN_ID] [--json]"],
        summary: "Show which workflow run, step and attempt this pane is on",
        about: [
          "Also shows where the step's instructions are, and whether the files the step must leave are there: written this attempt, non-empty, regular files and not links (problem names the rule broken). Run",
          "from the pane the run is bound to. With no pane binding (no $TMUX_PANE), the checkout's one going run is used when unambiguous; name it with --run."
        ],
        options: [["--run RUN_ID", "The run to read, when this process has no pane binding (a subagent or background run, no $TMUX_PANE); with no --run, the checkout's one going run is used when unambiguous"], JSON_OPT],
        examples: [
          ["workspace step status", "which workflow run, step and attempt this pane is on, and the files the step must leave"],
          ["workspace step status --json", "the same as one JSON document, with whether each file is there (produces); outside a run's pane it exits 1 with not_bound"],
          ["workspace step status --json | jq '.step.produces'", "list the files the step must leave, and whether each was written this attempt (current)"]
        ]
      },
      "expect-fail" => {
        usage: ["step expect-fail [--match-file PATH] [--timeout SECONDS] [--] FILE..."],
        summary: "Check that the given tests fail (a fail-first proof)",
        about: [
          "Run by a step's `require: exec:` proof, from no pane: it finds the workspace from the directory it runs",
          "in (the checkout) and never reads TMUX_PANE or a pane binding. Runs the workspace's commands.test with the",
          "FILEs appended (shell-escaped) through `sh -c` in its own process group, prints the tests' output, then one",
          "line starting `expect-fail:` (only the last 1 MB of output is printed, with a line saying when it was cut).",
          "Exits 0 only when the tests fail and, with --match-file, their stdout and stderr together hold the file's",
          "text (trimmed) as one exact substring. Exits 1 when no FILE is given, the match file is missing, a link, empty",
          "or over 4096 bytes, the tests pass, or the text is missing. Exits 126 (no verdict) when commands.test is",
          "unset, the tests could not start, or they run past --timeout.",
          "commands.test must take test files as arguments. It does not prove the tests fail for the right reason."
        ],
        options: [["--match-file PATH", "A file (at most 4096 bytes, not a link) whose text, trimmed, the failing tests' output must hold as one exact substring; relative to the working directory"],
          ["--timeout SECONDS", "Seconds the tests may run before they are stopped (default 240)"]],
        examples: [
          ["workspace step expect-fail -- spec/models/invoice_spec.rb", "exits 0 only when the test fails"],
          ["workspace step expect-fail --match-file .workflow/RUN/failure.txt -- spec/models/invoice_spec.rb", "exits 0 only when it fails with the text of failure.txt"],
          ["workspace step expect-fail --match-file {{artifacts}}/failure.txt --timeout 840 -- {{changed.tests}}", "the exec: line of a fail-first proof (with timeout: 15m on the entry)"]
        ]
      },
      "check-ids" => {
        usage: ["step check-ids --prefix P[,P...] --defined FILE (--covered FILE [--each-line-matches REGEX] | --plan-details [--name WORKSPACE]) [--allow-missing] [--json]"],
        summary: "Check that every numbered ID one file defines is covered (a coverage check)",
        about: [
          "Reads the IDs at the start of a line of --defined: a prefix, an optional `-`, then digits (R1, AC-3). AC-3 and",
          "AC3 are the same ID; R1 is not R10 or R1a. Each must be named, anywhere, by the --covered file, or",
          "by the `## Task details` section of the workspace's plan with --plan-details (the plan must exist and have",
          "tasks). Relative files resolve against $WORKSPACE_RUN_ARTIFACTS when it is set and not empty, else the",
          "working directory. Files must be regular files (not links) of at most 1 MiB. No IDs defined passes.",
          "Prints one line (stdout when covered, stderr otherwise), or with --json one document on stdout; read --json's",
          "reason, not the line. The line starts `check-ids:`, except that uncovered IDs with --plan-details print",
          "`In no task of ## Task details: R2 R3`, as the rpiv presets always have. Exits 0 when every ID is covered, 1 when one is not or the check can't run (missing plan, missing",
          "--defined without --allow-missing, missing --covered), 126 when it gave no answer (a file or the plan exists but can't be read, or a line matches too slowly). A usage",
          "error (a bad or missing flag, an invalid regex) exits 1 with code usage, as for any command."
        ],
        options: [["--prefix P", "Letters an ID starts with, such as R or AC; repeat the flag or separate with commas"],
          ["--defined FILE", "The file whose lines start with the IDs"],
          ["--covered FILE", "The file that must name every ID (with --each-line-matches, on a matching line)"],
          ["--plan-details", "Use the plan's `## Task details` section instead of --covered"],
          ["--each-line-matches REGEX", "With --covered: an ID counts as covered only on a line that names it and matches REGEX (1 second limit per line)"],
          ["--allow-missing", "Pass when the --defined file does not exist"],
          ["--name WORKSPACE", "With --plan-details: the workspace whose plan to read (default: the current one; not_in_workspace outside any)"],
          ["--json", "Print {schema_version, ok, prefixes, defined, covered, missing, reason, undecided, defined_path, covered_path}; reason is null on a pass (defined_absent when --allow-missing passed an absent file), else uncovered, no_plan, unreadable, defined_absent, covered_absent or regex_timeout"]],
        examples: [
          ["workspace step check-ids --prefix R --defined requirements.md --plan-details --allow-missing", "the plan check: every R of requirements.md is in a task's details"],
          ["workspace step check-ids --prefix AC --defined spec.md --covered report.md --each-line-matches PASS", "every AC-n has a PASS line in the report"],
          ["workspace step check-ids --prefix R,AC --defined spec.md --covered plan.md --json", "the same as one JSON document"]
        ]
      }
    }.freeze

    REVIEW = {
      "show" => {
        usage: ["review show [WORKSPACE | --name WS] [--patch [--max-bytes N]] [--json]"],
        summary: "Show one workspace's review summary; the default when no verb is given",
        about: [
          "The summary has the agent state, task, diffstat and commits against the base, the pull request and",
          "its checks (read with `gh pr view`), open questions, session count and the agent's last message.",
          "WORKSPACE defaults to the one for the current directory. A workspace named \"list\" is reviewed with",
          "`review show list`. A stopped workspace is judged by its agent's last recorded state. Reads only; a",
          "source that can't answer (no agent daemon, git or gh failing or too slow) is reported as",
          "unavailable, never as clean."
        ],
        options: [name_opt("The workspace, as an option (same as the positional WORKSPACE)"),
          ["--patch", "Include the unified patch of the diffstat's range (git.patch in --json)"],
          ["--max-bytes N", "With --patch: most patch bytes to return, 1 to 5242880 (default 200000)"],
          ["--json", "Print schema-versioned JSON (see docs/README.review.md)"]],
        examples: [
          ["workspace review show", "the review packet of the workspace in the current directory"],
          ["workspace review show my-app.worktree-fix-login", "the packet of one workspace by name"],
          ["workspace review show --name my-app.worktree-fix-login --json", "the same, with the workspace as an option and one JSON document"],
          ["workspace review show --patch", "include the unified patch of the branch (cut at 200000 bytes)"],
          ["workspace review show --patch --max-bytes 50000 --json", "the patch cut at 50000 bytes, in git.patch of the JSON document"]
        ]
      },
      "list" => {
        usage: ["review list [PROJECT] [--json]"],
        summary: "List the project's workspaces that are ready for review",
        about: [
          "A workspace is ready when its agent is done (the Stop hook fired and no pane is working or waiting)",
          "and its branch has commits its base branch (origin's default branch) lacks. PROJECT is a project",
          "name, a member workspace name or a path; it defaults to the current directory's. Runs git only for",
          "workspaces whose agent is done, and never calls gh. Reads only."
        ],
        options: [["--json", "Print schema-versioned JSON (see docs/README.review.md)"]],
        examples: [
          ["workspace review list", "the workspaces of the current directory's project that are ready for review"],
          ["workspace review list my-app", "the same for the project my-app"],
          ["workspace review list my-app --json", "one JSON document, for a script that picks the next workspace to review"]
        ]
      }
    }.freeze

    PR = {
      "create" => {
        usage: ["pr create [--name WORKSPACE] [--draft] [--json]"],
        summary: "Open a pull request for a workspace's branch",
        about: [
          "Leaves the workspace alone but acts on origin and GitHub. In order: a branch that already has a pull",
          "request (any state) gets it returned and nothing else happens; a branch with no commits ahead of its",
          "base is refused; a branch with no upstream is pushed to origin with -u; then 'gh pr create --fill'",
          "opens a real pull request. A branch that already has an upstream is not pushed, so push new commits",
          "first (`workspace push`). Needs 'gh', logged in. Exits 1 with an error when it refuses; --json prints",
          "the code (nothing_to_push, gh_unavailable, a push code)."
        ],
        options: [name_opt("The workspace (default: the one the current directory is in)"),
          ["--draft", "Open the pull request as a draft (ignored when one exists)"], JSON_OPT],
        examples: [
          ["workspace pr create", "the branch is ready for review: push it if it has no upstream and open the pull request, or print the one it already has"],
          ["workspace pr create --draft", "open it as a draft while the work is unfinished"],
          ["workspace pr create --name api.worktree-PROJ-123", "open the pull request of another workspace's branch without changing directory"],
          ["workspace pr create --json", "for a script: one document with outcome created or existing, the url and the number"]
        ]
      },
      "feedback" => {
        usage: ["pr feedback [--name WORKSPACE] [--all] [--json]"],
        summary: "Read the feedback on the branch's pull request",
        about: [
          "Reads unresolved review threads, review summaries, conversation comments and failing checks. It is",
          "read-only. Comment text is written by other people. The text output lists the threads and failing",
          "checks and only counts the reviews and conversation comments (it escapes control characters); --json",
          "carries their bodies, unescaped. Needs 'gh', logged in. Exits 1 with an error when the branch has no",
          "pull request; --json prints the code (no_pull_request, gh_unavailable)."
        ],
        options: [name_opt("The workspace (default: the one the current directory is in)"),
          ["--all", "Keep resolved review threads"], JSON_OPT],
        examples: [
          ["workspace pr feedback", "see what reviewers and CI said about this branch's pull request: unresolved threads and failing checks"],
          ["workspace pr feedback --all", "a reviewer says a point was already dealt with: include the resolved threads to check what was settled"],
          ["workspace pr feedback --name api.worktree-PROJ-123", "read another workspace's pull request without changing directory"],
          ["workspace pr feedback --json", "for a script or an agent: the comment bodies too, as text other people wrote"]
        ]
      }
    }.freeze

    TICKET_NAME = name_opt("Look in this workspace's project instead of the one detected from the current directory")

    TICKET = {
      "show" => {
        usage: ["ticket show REF [--name WORKSPACE] [--json]"],
        summary: "Read a ticket and say whether a worktree for it exists",
        about: [
          "Reads the ticket the way 'workspace start' reads its argument. REF is a JIRA key or URL, a pull",
          "request URL or #n, a GitHub issue URL, or a branch name. Title and body come from gh (pull requests",
          "and issues) or jira (JIRA keys); a plain branch has none. Writes nothing, creates nothing, fetches",
          "nothing from git. A ticket that does not exist, or a gh or jira that is missing, slow or signed out,",
          "exits 1 with an error; --json prints the code (ticket_not_found, ticket_source_unavailable)."
        ],
        options: [TICKET_NAME, JSON_OPT],
        examples: [
          ["workspace ticket show PROJ-123", "read a JIRA ticket's title and body before starting work, and see whether a worktree for it exists"],
          ["workspace ticket show https://github.com/acme/api/pull/41 --json", "a pull request's title, body and branch as one JSON document, for a script"],
          ["workspace ticket show '#41'", "a pull request or issue number in this repository (quote it: zsh starts a comment at an unquoted #)"],
          ["workspace ticket show feature/login --name api", "a branch has no title or body; the answer is whether a workspace exists, looked up in the project of workspace api"]
        ]
      },
      "list" => {
        usage: ["ticket list [--assigned|--recent] [--source gh|jira] [--limit N] [--name WORKSPACE] [--json]"],
        summary: "List tickets to pick from, newest change first",
        about: [
          "Open GitHub issues and pull requests (gh) and JIRA issues (jira), assigned to you (the default) or",
          "changed lately. A tool that is missing, slow or signed out is a warning, and the other still answers.",
          "Each row says whether a workspace exists."
        ],
        options: [TICKET_NAME,
          ["--assigned", "Open tickets assigned to you (the default)"],
          ["--recent", "Open tickets changed lately, whoever they are assigned to"],
          ["--source SOURCE", "Ask only gh or jira (repeatable; default both)"],
          ["--limit N", "At most N tickets, 1 to 100 (default 20)"], JSON_OPT],
        examples: [
          ["workspace ticket list", "pick what to work on next: your open tickets and pull requests, marked when a workspace exists"],
          ["workspace ticket list --recent", "see what changed lately, whoever it is assigned to"],
          ["workspace ticket list --source gh --limit 10", "the list is long or JIRA is slow: look only at GitHub and keep the 10 with the newest change"],
          ["workspace ticket list --json", "for a script: each ticket's ref (give it to `workspace start`) and a warning for each source that failed"]
        ]
      }
    }.freeze

    GOAL = {
      "show" => {
        usage: ["goal show [REF] [--json]"],
        summary: "Show where a goal is at each level and what it waits for",
        about: [
          "The levels are the goal, its journey stage, its workflow step, the agent's turn and the tool call;",
          "it also says on whom the goal waits and the next expected event. A goal is a workspace. REF is a",
          "workspace name, a workflow run id, a task id, a ticket key or URL, or a branch; with none, the",
          "workspace of the current directory. Reads only: nothing is written and 'gh' is not run."
        ],
        options: [JSON_OPT],
        examples: [
          ["workspace goal show", "where the goal of the workspace you are in is, level by level"],
          ["workspace goal show my-app.worktree-fix-login", "the same for one workspace by name"],
          ["workspace goal show LAB-1", "the goal for a ticket key (a branch, task id or run id works too)"],
          ["workspace goal show --json", "one JSON document, for a script"]
        ]
      },
      "list" => {
        usage: ["goal list [--all] [--active] [--json]"],
        summary: "List goals, one line each",
        about: ["Each line has the workspace, state, stage, step and agent state. It reads every workspace at once, so a state of", "stuck (an idle or timed-out run, a gone pane, a stalled plan) shows which goals need you."],
        options: [["--all", "Include workspaces with no plan, run or spine (state none)"], ["--active", "Leave out stopped goals that have no run"], JSON_OPT],
        examples: [
          ["workspace goal list", "one line per goal"],
          ["workspace goal list --all", "also the workspaces with no plan, run or spine (state none)"],
          ["workspace goal list --active", "without the stopped goals that have no run"],
          ["workspace goal list --json", "one JSON document, for a script"]
        ]
      }
    }.freeze

    WQ_ID = "ITEM is an item id or a unique start of one (see `workspace work-queue list`)."
    WQ_POSITION = "Give at most one of --top, --after-current, --before and --after."
    WQ_PROJECT_OPT = ["--project [NAME]", "Every workspace of a project (NAME, or the project of the current workspace), read only"]
    WQ_PROJECT_OPT_ACTION = ["--project [NAME]", "The project's own queue (NAME, a member workspace or a path; bare: the project of the current workspace)"]
    WQ_WATCH_OPT = ["--watch", "Redraw every --interval seconds until Ctrl-C (not with --json)"]
    WQ_INTERVAL_OPT = ["--interval SECONDS", "With --watch: seconds between redraws, above 0 (default 2)"]
    WQ_DATE = "DATE is 2026-01-31 or 2026-01-31T09:00:00Z."

    WORK_QUEUE = {
      "add" => {
        usage: [
          "work-queue add workflow ID [--ref REF] [--prompt TEXT] [--input K=V]... [--needs ID[:completed|:merged]]... [OPTIONS]",
          "work-queue add go ARG [--text] [--workflow ID] [--input K=V]... [--needs ID[:completed|:merged]]... [OPTIONS]",
          "work-queue add (--from PATH | --from-run RUN) [--retry-failed] [--dry-run] [--headless] [--on-fail MODE] [--worktree [--base REF]] [--name WORKSPACE | --project [NAME] [--target WS]] [--json]"
        ],
        summary: "Add an item, or the tasks of a task list, to a workspace's or project's queue",
        about: [
          "A `workflow` item starts a workflow run in the workspace's checkout; a `go` item runs `workspace go",
          "--here` there. It prints the item's id and position. #{WQ_POSITION}",
          "The queue runs items only once it is on (`workspace work-queue enable`); add starts the workspace's agent",
          "daemon if none runs, since the daemon is what advances the queue. Adding the same --dedupe-key",
          "again changes nothing and says `unchanged`. Any other kind is a usage error.",
          "With --project the item goes to the project's own queue, which `work-queue advance --project` and a",
          "member's agent daemon deliver: a member workspace picks the item when it can take it. --target pins it",
          "to one member; no daemon is started, and a warning says when none of the member daemons answers.",
          "Without --worktree such an item runs in a member's own checkout: only in a linked worktree on a branch of its own,",
          "never the main checkout. When no member may ever run it, add refuses it (`branch_not_allowed`, or",
          "`go_here_unavailable` for `go`): make a worktree workspace with `workspace start`, or give --worktree. When none can",
          "take it just now, it is queued with a `no_queue_member` warning that says why.",
          "With --worktree the item runs in a new worktree workspace instead, made when the item starts, on a branch of its",
          "own (a --ref or go ARG that names a ticket, pull request or branch keeps that one's branch). A new branch starts",
          "from origin's default branch as it is then, or from --base. The worktree stays when the item ends, until",
          "`workspace finish`, `prune` or `kill` removes it.",
          "With --from or --from-run it queues the tasks of a task list (a JSON file). Each waits for the tasks it needs.",
          "The whole list is checked first: any problem queues nothing, prints every problem and exits 1, with",
          "--dry-run too. --from-run reads the `tasks.json` a step of the run wrote, also after its worktree is gone,",
          "and refuses one the run does not stand by. A task already queued or done is left alone, so the same add can",
          "be repeated; one that ended without succeeding is named, and queued again only with --retry-failed.",
          "--headless, --on-fail, --worktree, --base and --target apply to every task; the other item flags can't be used",
          "with a list.",
          "--needs ID[:completed|:merged] holds the item back until the queued or finished item ID has succeeded",
          "(`completed`, the default) or its commit is also on the default branch (`merged`). Give it more than once",
          "for more needs. A need that has already failed or was removed is warned about at once; the item stays queued",
          "and does not start. A task list gives each task's needs itself, so --needs can't be used with one.",
          "See \"Items that need others\" and \"Task lists\" in docs/README.work-queue.md."
        ],
        options: [NAME_OPT,
          ["--project NAME", "The project's own queue (NAME, a member workspace or a path; bare: the project of the current workspace)"],
          ["--target WS", "With --project: the member workspace to run the item in, or any (the default)"],
          ["--top", "Put the item first among the queued ones"],
          ["--after-current", "Put the item right after the one that is running"],
          ["--before ID", "Put the item before this item"],
          ["--after ID", "Put the item after this item"],
          ["--headless", "Run the item without a pane"],
          ["--on-fail MODE", "stop (pause the queue when it fails, the default) or continue (go on to the next item once the run has failed with no retry left, if the checkout is as the item found it or the item has --worktree, which is how a workflow that commits can go on)"],
          ["--worktree", "Run the item in a new worktree workspace, made when the item starts and kept afterwards"],
          ["--base REF", "With --worktree: the branch, tag or commit a new branch starts from (default: origin's default branch)"],
          ["--dedupe-key KEY", "Adding the same key again changes nothing"],
          ["--ref REF", "workflow: the ticket, pull request or branch to start from"],
          ["--prompt TEXT", "workflow: the task text"],
          ["--input K=V", "A workflow input (repeatable)"],
          ["--needs SPEC", "SPEC is ID, ID:completed or ID:merged: start the item only after that queued or finished item has succeeded (completed, the default) or is also on the default branch (merged); repeatable; not with a task list"],
          ["--text", "go: ARG is free text, not a ticket, pull request or branch"],
          ["--workflow ID", "go: the workflow to run instead of the one config picks"],
          ["--from PATH", "Queue the tasks of this task list file, all or none"],
          ["--from-run RUN", "Queue the tasks of the task list a step of this workflow run wrote"],
          ["--retry-failed", "With a task list: also queue again the tasks that ended without succeeding"],
          ["--dry-run", "With a task list: check it and print what would be queued; queue nothing"],
          JSON_OPT],
        examples: [
          ["workspace work-queue add workflow rpiv --prompt \"Add SSO login\"", "queue an rpiv run for that task"],
          ["workspace work-queue add workflow pr-feedback --ref 123", "queue a workflow for pull request 123"],
          ["workspace work-queue add go PROJ-42 --top", "queue `go` for a ticket and run it before the others"],
          ["workspace work-queue add go --text \"Fix the flaky login spec\" --on-fail continue", "queue free text; go on past a failed run that left the checkout untouched"],
          ["workspace work-queue add workflow rpiv --prompt \"Add SSO login\" --worktree --on-fail continue", "run it in its own worktree, and go on past a failure whatever it left there"],
          ["workspace work-queue add go PROJ-43 --dedupe-key PROJ-43 --json", "for a script: adding it twice answers `unchanged`"],
          ["workspace work-queue add workflow rpiv --project api --target api.wt", "queue a run on the project queue, pinned to one member"],
          ["workspace work-queue add --from tasks.json --dry-run", "check a task list and see what it would queue"],
          ["workspace work-queue add --from-run wr_261120120000abcd", "queue the tasks a workflow run planned"]
        ]
      },
      "list" => {
        usage: ["work-queue list [--name WORKSPACE | --project [NAME]] [--watch [--interval SECONDS]] [--json]"],
        summary: "Show the queue as a table",
        about: [
          "One row per item: position, id, state, kind, what it runs, headless and age. A TASK column (LIST/TASK)",
          "shows when an item came from a task list (`work-queue add --from`). A footer says whether the",
          "queue is on, off or paused (and why) and whether the workspace's agent daemon is up; an off queue says",
          "how to turn it on, and an enabled one whose daemon is down gets a warning (`daemon_not_running`). --project",
          "reads every workspace of a project and writes nothing, and warns (`no_queue_member`) about items of an enabled",
          "project queue that no member can take until you act. --watch redraws the table until Ctrl-C (exit 0); a",
          "warning shows below the table, not on the error stream; it cannot be combined with --json."
        ],
        options: [NAME_OPT, WQ_PROJECT_OPT, WQ_WATCH_OPT, WQ_INTERVAL_OPT, JSON_OPT],
        examples: [
          ["workspace work-queue list", "the queue of the workspace you are in"],
          ["workspace work-queue list --project", "every queue of the project, to see which one is stuck"],
          ["workspace work-queue list --watch --interval 5", "keep the table up to date every 5 seconds until Ctrl-C"],
          ["workspace work-queue list --name api.worktree-x --json", "one JSON document, with the revision that --if-revision takes"]
        ]
      },
      "show" => {
        usage: ["work-queue show ITEM [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Show one queued item in full",
        about: [WQ_ID, "It prints the item's spec, state, run and log path. A finished item is in `work-queue history show`."],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, JSON_OPT],
        examples: [
          ["workspace work-queue show 3fa9", "one item by the start of its id"],
          ["workspace work-queue show 3fa9 --name api.worktree-x", "the same in another workspace"],
          ["workspace work-queue show 3fa9 --project api", "one item of the project's own queue"],
          ["workspace work-queue show 3fa9 --json", "one JSON document, with next actions"]
        ]
      },
      "active" => {
        usage: ["work-queue active [--name WORKSPACE | --project [NAME]] [--watch [--interval SECONDS]] [--json]"],
        summary: "Show the item that is running and what it waits on",
        about: ["Says `Nothing is active` when no item is starting, active or held. A held item waits on a person; its next actions say how to approve or skip.", "--watch redraws it until Ctrl-C (exit 0); it cannot be combined with --json."],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, WQ_WATCH_OPT, WQ_INTERVAL_OPT, JSON_OPT],
        examples: [
          ["workspace work-queue active", "which item the queue is on, and what it waits for"],
          ["workspace work-queue active --name api.worktree-x", "the same for another workspace"],
          ["workspace work-queue active --project api", "the same for the project's own queue"],
          ["workspace work-queue active --watch", "follow the running item until Ctrl-C"],
          ["workspace work-queue active --json", "one JSON document, for a script"]
        ]
      },
      "graph" => {
        usage: ["work-queue graph [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Draw the queue's items with what each needs",
        about: [
          "One line per item, the queued ones in queue order; an item another needs that has finished or is gone from the",
          "queue comes first, once. Under an item, one line for each need. `✓` succeeded, `▶` running, `◆` waiting (a queued",
          "item waiting for a need is `need_waiting`, or `need_failed` when the need ended without succeeding), `·` queued",
          "and ready, `✗` ended without succeeding or removed. A need on `merged` says it must be on the default branch,",
          "with the short commit while it is not there. Read only, and it does not look at git, so a merged need not",
          "recorded as met reads as not there yet. --project draws the project's own queue.",
          "--json gives `nodes` (id, title, state, mark) and `edges` (from, to, until, state, met, commit): `from` is the",
          "item that waits. A history that can't be read makes the needs that depend on it `unknown`."
        ],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, JSON_OPT],
        examples: [
          ["workspace work-queue graph", "the items of this workspace's queue and their needs"],
          ["workspace work-queue graph --project", "the project's own queue"],
          ["workspace work-queue graph --json", "one JSON document of nodes and edges"]
        ]
      },
      "rm" => {
        usage: ["work-queue rm ITEM... [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Remove queued items",
        about: [WQ_ID, "All or none: a name that matches no item, or two, removes nothing. The running item refuses with item_active; use `work-queue cancel`."],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, JSON_OPT],
        examples: [
          ["workspace work-queue rm 3fa9", "drop one queued item"],
          ["workspace work-queue rm 3fa9 b71c", "drop two at once"],
          ["workspace work-queue rm 3fa9 --project api", "drop one from the project's own queue"],
          ["workspace work-queue rm 3fa9 --json", "for a script: one result row per item removed"]
        ]
      },
      "move" => {
        usage: ["work-queue move ITEM (--before ID | --after ID | --top | --bottom) [--if-revision N] [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Move a queued item",
        about: [WQ_ID, "Give exactly one of --before, --after, --top and --bottom. The running item can't move. Moving an item to where it is says `unchanged`."],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION,
          ["--before ID", "Put the item before this item"],
          ["--after ID", "Put the item after this item"],
          ["--top", "Put the item first among the queued ones"],
          ["--bottom", "Put the item last"],
          ["--if-revision N", "Refuse with stale_revision unless the queue's revision is N"],
          JSON_OPT],
        examples: [
          ["workspace work-queue move 3fa9 --top", "run this one next"],
          ["workspace work-queue move 3fa9 --after b71c", "place it behind another item"],
          ["workspace work-queue move 3fa9 --top --project api", "run this one next from the project's own queue"],
          ["workspace work-queue move 3fa9 --bottom --if-revision 12", "only if nobody changed the queue since you read revision 12"]
        ]
      },
      "edit" => {
        usage: ["work-queue edit ITEM [--prompt TEXT] [--input K=V]... [--on-fail MODE] [--if-revision N] [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Change a queued item before it starts",
        about: [WQ_ID,
          "Give at least one of --prompt, --input and --on-fail. --input sets one input and leaves the others as they are.",
          "--prompt is a `workflow` item's prompt, and the text of a `go` item added as text (with --text, or a sentence);",
          "the new text of a `go` item must be a sentence too. A `go` item whose argument is a single word",
          "(a ticket, pull request or branch) can't take --prompt (`item_not_editable`): remove it and add it again. The same for a `go` item whose start was",
          "interrupted after it chose a checkout; its --input and --on-fail still change. A `go` item added with --worktree and no --text",
          "reads its sentence when it starts, so a ticket or pull request named in the new sentence decides its branch, and one no longer named does not.",
          "An item with a `task` input runs that, not its prompt; change it with --input task=TEXT (--prompt alone warns, `task_input_kept`).",
          "An item on hold stays on hold; its id, place, needs and source stay. An item from a task list keeps its source, so",
          "`add --from --retry-failed` later queues the list's text, not the edit. A running, starting or held item can't be edited;",
          "an edit that changes nothing says `unchanged`."],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION,
          ["--prompt TEXT", "The new task text (not blank)"],
          ["--input K=V", "Set one workflow input (repeatable)"],
          ["--on-fail MODE", "stop or continue"],
          ["--if-revision N", "Refuse with stale_revision unless the queue's revision is N"],
          JSON_OPT],
        examples: [
          ["workspace work-queue edit 3fa9 --prompt \"Fix the login page\"", "change the text before the item starts"],
          ["workspace work-queue edit 3fa9 --input depth=deep --on-fail continue", "change an input and what a failure does"],
          ["workspace work-queue edit 3fa9 --prompt \"Fix it\" --project api", "edit an item of the project's own queue"],
          ["workspace work-queue edit 3fa9 --input depth=deep --if-revision 12", "only if nobody changed the queue since you read revision 12"]
        ]
      },
      "hold" => {
        usage: ["work-queue hold ITEM [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Put a queued item on hold",
        about: [WQ_ID,
          "A pass passes over an item on hold and starts the next one that can run. The item keeps its place and",
          "its state stays `queued`; `work-queue list` and `show` print its state as `on_hold`. An item that needs it waits.",
          "The running item can't be put on hold. Holding an item that is on hold says `unchanged`; `work-queue release` lifts it."],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, JSON_OPT],
        examples: [
          ["workspace work-queue hold 3fa9", "let the queue go on without this item"],
          ["workspace work-queue hold 3fa9 --project api", "the same for an item of the project's own queue"],
          ["workspace work-queue hold 3fa9 --json", "for a script: one row with the outcome `on_hold` or `unchanged`"]
        ]
      },
      "release" => {
        usage: ["work-queue release ITEM [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Take a queued item off hold",
        about: [WQ_ID,
          "The item runs in the place it kept, once its turn comes. Releasing an item that is not on hold says `unchanged`."],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, JSON_OPT],
        examples: [
          ["workspace work-queue release 3fa9", "let this item run in its old place"],
          ["workspace work-queue release 3fa9 --project api", "the same for an item of the project's own queue"],
          ["workspace work-queue release 3fa9 --json", "for a script: one row with the outcome `released` or `unchanged`"]
        ]
      },
      "cancel" => {
        usage: ["work-queue cancel [ITEM] [--and-continue] [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Cancel the running item and pause the queue",
        about: [
          "With no ITEM it is the item that is starting, active or held. Its workflow run is cancelled and the item",
          "goes to history as `cancelled`; the queue pauses until `work-queue resume`. With --and-continue it does not",
          "pause, and one pass starts the next item. A queued item is removed with `work-queue rm`."
        ],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, ["--and-continue", "Go on to the next item instead of pausing the queue"], JSON_OPT],
        examples: [
          ["workspace work-queue cancel", "stop the running item and hold the queue"],
          ["workspace work-queue cancel --and-continue", "stop it and start the next one"],
          ["workspace work-queue cancel --project api --and-continue", "the same for the project's own queue; one project pass starts the next item"],
          ["workspace work-queue cancel 3fa9 --json", "for a script: the cancelled item's row"]
        ]
      },
      "enable" => {
        usage: ["work-queue enable [--max-runs N] [--max-tokens N] [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Turn a queue on — a workspace's or a project's own",
        about: [
          "A queue is off until it is enabled; `work-queue add` alone does not run anything. Enable a workspace's and",
          "its agent daemon (started now if none runs) advances it: after each turn of an agent ends and on its scan.",
          "Enable a project's own with --project and any member's agent daemon delivers it. The setting is kept in the",
          "queue file. A daemon that can't be started, or a project whose members' daemons all answer nothing, is a",
          "warning; then run `workspace agentd --ensure`, or `workspace work-queue advance` by hand.",
          "",
          "With --max-runs or --max-tokens the queue pauses once its runs have used that much, instead of starting the",
          "next item. Giving either flag replaces both limits and starts a new count. The runs it starts from then on are",
          "counted. The check is between runs, so one run can go past --max-tokens. Agents that record no tokens are held",
          "only by --max-runs.",
          "Running enable again on a queue that is already on, without limit flags, keeps its limits and its count.",
          "Turning an off queue on without limit flags means no limits: any it had are removed.",
          "A queue paused at its limit goes on with `work-queue enable` and a limit flag. A pause with another cause stays."
        ],
        options: [
          ["--max-runs N", "Pause the queue after N runs"],
          ["--max-tokens N", "Pause the queue once its runs have used N tokens"],
          NAME_OPT, WQ_PROJECT_OPT_ACTION, JSON_OPT
        ],
        examples: [
          ["workspace work-queue enable", "turn the queue on; the agent daemon starts the first item"],
          ["workspace work-queue enable --name api.worktree-x", "turn on another workspace's queue"],
          ["workspace work-queue enable --project api", "turn on the project's own queue"],
          ["workspace work-queue enable --max-runs 5", "pause after five runs"],
          ["workspace work-queue enable --max-runs 5 --max-tokens 20000000", "pause at whichever comes first"],
          ["workspace work-queue enable --json", "one JSON document: `enabled` or `unchanged`"]
        ]
      },
      "disable" => {
        usage: ["work-queue disable [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Turn a queue off — a workspace's or a project's own",
        about: [
          "The running item keeps going and is still read by a pass; no new item starts. Limits set with",
          "`work-queue enable --max-runs` or `--max-tokens` are removed when the queue is enabled again, unless they are",
          "given again."
        ],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, JSON_OPT],
        examples: [
          ["workspace work-queue disable", "stop the queue from starting anything new"],
          ["workspace work-queue disable --name api.worktree-x", "the same for another workspace"],
          ["workspace work-queue disable --project api", "the same for the project's own queue"],
          ["workspace work-queue disable --json", "one JSON document: `disabled` or `unchanged`"]
        ]
      },
      "resume" => {
        usage: ["work-queue resume [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Clear a queue's pause — a workspace's or a project's own",
        about: [
          "A failed or cancelled item pauses the queue. Resume changes only the pause; a held item is still held (see `work-queue skip`).",
          "A queue paused at its run or token limit is refused with `queue_limit_reached`: give it new limits with",
          "`work-queue enable --max-runs N` or `--max-tokens N`."
        ],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, JSON_OPT],
        examples: [
          ["workspace work-queue resume", "let the queue go on after a pause"],
          ["workspace work-queue resume --name api.worktree-x", "the same for another workspace"],
          ["workspace work-queue resume --project api", "the same for the project's own queue"],
          ["workspace work-queue resume --json", "one JSON document: `resumed` or `unchanged`"]
        ]
      },
      "skip" => {
        usage: ["work-queue skip [ITEM] [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Skip the held item and clear the pause",
        about: [
          "The held item goes to history as `skipped` and the queue resumes; its workflow run is left alone, and a warning",
          "says so when it still goes (`workspace workflow cancel RUN` ends it). A run in the queue's own workspace blocks",
          "the next start until it ends; one in the item's own worktree (`work-queue add --worktree`) does not. On a",
          "project's own queue (--project) a run that still goes keeps its workspace busy until it ends; another",
          "member may take the next item."
        ],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, JSON_OPT],
        examples: [
          ["workspace work-queue skip", "give up on the held item and move on"],
          ["workspace work-queue skip 3fa9", "name the item"],
          ["workspace work-queue skip 3fa9 --project api", "the same for an item of the project's own queue"],
          ["workspace work-queue skip --json", "for a script: the row has the run id and a next action"]
        ]
      },
      "advance" => {
        usage: ["work-queue advance [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Run one pass of the queue by hand",
        about: [
          "The pass reads the running item and finishes or holds it, or starts the next item when the queue is on, not",
          "paused and no workflow run is going in the workspace. It works in the workspace's own checkout, except for an",
          "item added with --worktree, which gets a new worktree workspace. Turn the queue on first with",
          "`workspace work-queue enable`; an off queue starts nothing. The agent daemon runs this same pass",
          "for an enabled queue; run it by hand when the daemon is down (`work-queue status` says). Each thing the pass did",
          "is printed as a sentence; the exit code is 1 when the pass hit a failure (a start that failed, a lost claim, an",
          "interrupted, failed or cancelled run), 3 when only some rows did, and 0 when an item is just held.",
          "With --project the pass runs the project's own queue instead of a member's: a claimed item starts in the first",
          "member workspace that can take it — no going run, no lock its workflow needs, a daemon that answers. An item",
          "without --worktree starts only in a linked worktree on a branch of its own, never in the main checkout."
        ],
        options: [NAME_OPT,
          ["--project [NAME]", "The project's own queue (NAME, a member workspace or a path; bare: the project of the current workspace)"],
          JSON_OPT],
        examples: [
          ["workspace work-queue advance", "with the agent daemon down: start the next item by hand"],
          ["workspace work-queue advance --name api.worktree-x", "one pass for another workspace"],
          ["workspace work-queue advance --project api", "one pass of the project's shared queue, in its first free member"],
          ["workspace work-queue advance --json", "for a script: one row per thing the pass did"]
        ]
      },
      "status" => {
        usage: ["work-queue status [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Show one line per queue: on or off, pause, active item",
        about: [
          "The line says on, off or paused (and why), the active item, how many are queued and whether the agent",
          "daemon is up; an enabled queue whose daemon is down gets a warning (`daemon_not_running`). With --project,",
          "items of an enabled project queue that no member can take until you act get one too (`no_queue_member`), with the",
          "reason for each member.",
          "A queue with limits gets a line below it with when the count started and what its runs have used, such as",
          "`2 of 5 runs, 300000 of 900000 tokens`; `at least` and a count of attempts mean some attempts",
          "recorded no tokens, so the real figure may be higher. The figures are read from the runs each time.",
          "With --json the same is the row's `limits` (`runs`, `tokens`, `reached`, `set_at`); a queue without limits has no such key."
        ],
        options: [NAME_OPT, WQ_PROJECT_OPT, JSON_OPT],
        examples: [
          ["workspace work-queue status", "the queue of the workspace you are in"],
          ["workspace work-queue status --project", "one line per workspace of the project"],
          ["workspace work-queue status --json", "one JSON document, with next actions"]
        ]
      },
      "history list" => {
        usage: ["work-queue history list [--since DATE] [--before DATE] [--state STATE] [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "List finished items, oldest first",
        about: [WQ_DATE, "STATE is one of succeeded, failed, cancelled, skipped, interrupted, launch_failed. History is kept for 365 days. --project reads and prunes nothing."],
        options: [NAME_OPT, WQ_PROJECT_OPT,
          ["--since DATE", "Finished at or after this date"],
          ["--before DATE", "Finished before this date"],
          ["--state STATE", "Only this outcome"],
          JSON_OPT],
        examples: [
          ["workspace work-queue history list", "everything the queue finished"],
          ["workspace work-queue history list --state failed --since 2026-01-01", "the failures of this year"],
          ["workspace work-queue history list --project --json", "every workspace of the project, as one JSON document"]
        ]
      },
      "history show" => {
        usage: ["work-queue history show ITEM [--name WORKSPACE | --project [NAME]] [--json]"],
        summary: "Show one finished item with its spec, from a workspace's or a project's own history",
        about: ["ITEM is an item id or a unique start of one. The next action is the `work-queue add` that queues it again."],
        options: [NAME_OPT, WQ_PROJECT_OPT_ACTION, JSON_OPT],
        examples: [
          ["workspace work-queue history show 3fa9", "what ran, how it ended and its run id"],
          ["workspace work-queue history show 3fa9 --name api.worktree-x", "the same in another workspace"],
          ["workspace work-queue history show 3fa9 --project api", "the same in a project's own history"],
          ["workspace work-queue history show 3fa9 --json", "one JSON document, with the command that adds it again"]
        ]
      },
      "history clear" => {
        usage: ["work-queue history clear (--before DATE | --all) [--yes] [--name WORKSPACE] [--json]"],
        summary: "Delete finished items",
        about: [WQ_DATE, "Give exactly one of --before and --all. It asks first; --yes skips the question, and --json needs it."],
        options: [NAME_OPT,
          ["--before DATE", "Delete items finished before this date"],
          ["--all", "Delete every finished item"],
          ["--yes", "Skip the question"],
          JSON_OPT],
        examples: [
          ["workspace work-queue history clear --before 2026-01-01", "drop the old entries, after a question"],
          ["workspace work-queue history clear --all --yes", "empty the history with no question"],
          ["workspace work-queue history clear --all --yes --json", "for a script: one row with the count removed"]
        ]
      }
    }.freeze

    TEMPLATE_SCOPE_TEXT = "list: only this scope, global, project or builtin (default: all of them); new and use: global or project (new: default global; use: the layer `config set` picks, global outside a workspace)"
    TEMPLATE_KIND_TEXT = "show, path, variables, validate, diff and edit: only this kind, project or worktree (default: both); render: the kind to fill (default: the workspace's); use: worktree sets tmuxinator.worktree_template (default: tmuxinator.template)"
    TEMPLATE_NAME_TEXT = "Workspace whose settings choose the set (every verb), and for render and variables whose render record fills it (default: detected from the current directory, else the global settings)"
    TEMPLATE_FROM_TEXT = "new: the tmuxinator template to copy (default: default)"
    TEMPLATE_AGAINST_TEXT = "diff: the tmuxinator template to compare with (default: default)"
    TEMPLATE_FILE_TEXT = "validate and render: use this tmuxinator template file, saved or not, instead of a set"
    TEMPLATE_SAMPLE_TEXT = "render: fill with each placeholder's sample value instead of a workspace's"
    TEMPLATE_ALL_TEXT = "status, apply and adopt: every workspace that has a tmuxinator config"
    TEMPLATE_PROJECT_TEXT = "status, apply and adopt: every workspace of a project (NAME, or the project of the current workspace)"
    TEMPLATE_DIFF_TEXT = "render: print a unified diff against the workspace's current config instead of the text; apply: also show what each config would change by"
    TEMPLATE_DRY_RUN_TEXT = "apply and adopt: say what would happen to each config, writing nothing (apply: and taking no backup)"
    TEMPLATE_FORCE_TEXT = "apply: also overwrite configs edited since they were rendered (after a backup); restore: also put back over files changed since the batch wrote them (after a backup); export: replace a set's folder already in DIR; import: also replace a set a template key selects (after a backup)"
    TEMPLATE_ROLLBACK_TEXT = "apply: on the first workspace that fails, put back every config the batch wrote and stop"
    TEMPLATE_RELAUNCH_TEXT = "apply and restore: then stop each running workspace whose tmuxinator config was rewritten and launch it again, never the current one"

    # What each flag means on one verb's page, so a page lists only what its verb does with it.
    TEMPLATE_PAGE_TEXT = {
      scope_list: "Only this scope, global, project or builtin (default: all of them)",
      scope_new: "Where to make it: global (default) or project (the project's own library)",
      scope_use: "The config layer to set, global or project (default: the layer `config set` picks, global outside a workspace)",
      kind_both: "Only this kind, project or worktree (default: both)",
      kind_render: "The kind to fill, project or worktree (default: the workspace's)",
      kind_use: "worktree sets tmuxinator.worktree_template instead (default: project, tmuxinator.template)",
      name_set: "Workspace whose settings choose the set (default: detected from the current directory, else the global settings)",
      name_record: "Workspace whose settings choose the set and whose render record fills it (default: detected from the current directory, else the global settings)",
      name_new: "Workspace whose project's templates NAME is looked up in and, with --scope project, made in (default: detected from the current directory)",
      name_use: "Workspace whose layer is written with --scope project (default: detected from the current directory)",
      file_validate: "Check this tmuxinator template file, saved or not, instead of a set",
      file_render: "Fill this tmuxinator template file, saved or not, instead of a set",
      from: "The tmuxinator template to copy (default: default)",
      against: "The tmuxinator template to compare with (default: default)",
      all: "Every workspace that has a tmuxinator config",
      project: "Every workspace of a project (NAME, or the project of the current workspace)",
      sample: "Fill with each placeholder's sample value instead of a workspace's",
      diff: "Print a unified diff against the workspace's current config instead of the text",
      apply_diff: "Also print a unified diff of what each config would change by",
      dry_run: "Say what would happen to each config (would apply, unchanged, skipped), writing nothing and taking no backup",
      dry_run_adopt: "Say what would happen to each config (would adopt exact or approx, tracked, gone), writing nothing",
      force: "Also overwrite configs edited since they were rendered (a backup is taken first); a config with no render record is still skipped",
      force_restore: "Also put the backup over a config or render record changed since the batch wrote it (a backup of what it replaces is taken first)",
      force_export: "Replace a set's folder already in DIR",
      force_import: "Also replace a set that tmuxinator.template or tmuxinator.worktree_template selects (the old copy goes into a backup batch)",
      rollback: "On the first workspace that fails, put back every config and render record the batch wrote, and stop",
      relaunch: "Then stop and launch again each running workspace whose tmuxinator config was rewritten (never the current workspace)"
    }.freeze

    TEMPLATE = {
      "list" => {
        usage: ["template list [--scope SCOPE] [--name WORKSPACE] [--json]"],
        summary: "List the tmuxinator templates and which one each kind of new config uses",
        about: [
          "A tmuxinator template is a set of layout files (project.yml, worktree.yml) that new tmuxinator configs",
          "are rendered from; each is a `template` entry of the library (built-in, global or the project's own).",
          "Each row says which kinds select it, from tmuxinator.template and tmuxinator.worktree_template as that",
          "workspace sees them (project over global over the default). An edited copy `workspace init` installed",
          "in ~/.config/tmuxinator/ still wins while neither key is set, and shows as `legacy`. Reads only."
        ],
        options: [["--scope SCOPE", TEMPLATE_PAGE_TEXT[:scope_list]],
          name_opt(TEMPLATE_PAGE_TEXT[:name_set]), JSON_OPT],
        examples: [
          ["workspace template list", "see which tmuxinator template a new project config and a new worktree config would use"],
          ["workspace template list --scope global", "only the tmuxinator templates you added for every project"],
          ["workspace template list --name api.worktree-login", "which one a config for that workspace would use, with its own settings"],
          ["workspace template list --json", "for a script: each tmuxinator template with the kinds that select it"]
        ]
      },
      "status" => {
        usage: ["template status [WORKSPACE...] [--all | --project [NAME]] [--json]"],
        summary: "Show whether each tmuxinator config still matches its tmuxinator template",
        about: [
          "Compares each workspace's tmuxinator config with what the selected tmuxinator template renders today with",
          "the workspace's recorded inputs and current agent settings. current: the file equals what the selected set",
          "renders today with the recorded inputs. stale: the file is what was last rendered, but a render today would write something else or",
          "use another tmuxinator template (the reasons say which). modified: the file is not what was last rendered",
          "(edited by hand or by another tool); a modified config that a render would also change says so.",
          "untracked: no render record, so there is nothing to render it from. Name the workspaces, or give --all or",
          "--project; with none of them, the workspace of the current directory. Reads only."
        ],
        options: [["--all", TEMPLATE_PAGE_TEXT[:all]], ["--project [NAME]", TEMPLATE_PAGE_TEXT[:project]], JSON_OPT],
        examples: [
          ["workspace template status", "this workspace"],
          ["workspace template status --all", "every workspace that has a tmuxinator config"],
          ["workspace template status --project api", "every workspace of the project api"],
          ["workspace template status api api.worktree-login", "just those two"],
          ["workspace template status --all --json", "for a script: each workspace's state, its template and why it is stale"]
        ]
      },
      "apply" => {
        usage: ["template apply [WORKSPACE...] [--all | --project [NAME]] [--dry-run] [--diff] [--force] [--rollback-all-on-error] [--relaunch] [--json]"],
        summary: "Re-render tmuxinator configs from the tmuxinator template each one selects today",
        about: [
          "Renders each workspace's tmuxinator config again from its render record, with the tmuxinator template it",
          "selects now and the current agent settings, and writes it when that changes it. Every config and render",
          "record is copied into one backup batch before it is written (`Backup:` names it). A config edited since it",
          "was rendered is skipped (skipped: modified) unless --force; one with no render record is skipped",
          "(skipped: untracked; `template adopt` builds one) even with --force. A record adopted without an exact",
          "render is skipped like an edited one (skipped: approx). A running session keeps its old layout until it is",
          "relaunched; --relaunch does that once the configs are written (a relaunch that fails makes the exit 3).",
          "Each workspace waits for its startup lock; one renamed or removed meanwhile is skipped: gone. A workspace",
          "that fails does not stop the others: exit 3 when some failed, 1 when all did. Name the workspaces, or give",
          "--all or --project; with none of them, the workspace of the current directory."
        ],
        options: [["--all", TEMPLATE_PAGE_TEXT[:all]], ["--project [NAME]", TEMPLATE_PAGE_TEXT[:project]],
          ["--dry-run", TEMPLATE_PAGE_TEXT[:dry_run]], ["--diff", TEMPLATE_PAGE_TEXT[:apply_diff]],
          ["--force", TEMPLATE_PAGE_TEXT[:force]], ["--rollback-all-on-error", TEMPLATE_PAGE_TEXT[:rollback]],
          ["--relaunch", TEMPLATE_PAGE_TEXT[:relaunch]], JSON_OPT],
        examples: [
          ["workspace template apply --all --dry-run --diff", "what re-rendering every tmuxinator config would change, writing nothing"],
          ["workspace template apply --all", "re-render every tmuxinator config that is stale, keeping hand-edited ones"],
          ["workspace template apply api --force", "re-render api's config even though it was edited by hand"],
          ["workspace template apply --project api --rollback-all-on-error", "all of the project api, or none if one fails"],
          ["workspace template apply --all --relaunch", "re-render every stale tmuxinator config and relaunch the running workspaces"],
          ["workspace template apply --all --json", "for a script: one row per workspace with its outcome"]
        ]
      },
      "adopt" => {
        usage: ["template adopt [WORKSPACE...] [--all | --project [NAME]] [--dry-run] [--json]"],
        summary: "Build the render record of a tmuxinator config written before tmuxinator template records existed",
        about: [
          "A config with no render record is `untracked`: status and apply have nothing to render it from. Adopt reads",
          "the inputs back out of the file (name:, root:, the banner, a worktree's `Worktree — BRANCH (PROJECT)` line,",
          "its task id and the agent its main pane runs), renders the tmuxinator template a new config would use now,",
          "and writes only the record, never the config. When that render is byte for byte the file the record is",
          "`exact` and the config reads current. Otherwise it is `approx`: the file reads modified, and apply skips it",
          "(skipped: approx) unless --force. A config that already has a record is skipped (tracked). Each workspace",
          "waits for its startup lock. Name the workspaces, or give --all or --project; with none of them, the",
          "workspace of the current directory."
        ],
        options: [["--all", TEMPLATE_PAGE_TEXT[:all]], ["--project [NAME]", TEMPLATE_PAGE_TEXT[:project]],
          ["--dry-run", TEMPLATE_PAGE_TEXT[:dry_run_adopt]], JSON_OPT],
        examples: [
          ["workspace template adopt --all --dry-run", "which configs could be adopted and whether each would be exact"],
          ["workspace template adopt --all", "build records for every config that has none"],
          ["workspace template adopt api.worktree-login", "just that workspace"],
          ["workspace template adopt --all --json", "for a script: one row per workspace with its match"]
        ]
      },
      "backup" => {
        usage: ["template backup [WORKSPACE...] [--all | --project [NAME]] [--json]"],
        summary: "Keep a copy of tmuxinator configs before a tmuxinator template change",
        about: [
          "Copies each workspace's tmuxinator config and render record into one backup batch (`Backup:` names it),",
          "so `template restore` can put them back later. `apply` and `restore` take a batch of their own first; this",
          "is the one you ask for. Each workspace waits for its startup lock. A config that is a symbolic link is",
          "not copied (failed: backup_symlink). Old batches are pruned afterwards by `tmuxinator.backups.keep` and",
          "`tmuxinator.backups.max_age`. Name the workspaces, or give --all or --project; with none of them, the",
          "workspace of the current directory."
        ],
        options: [["--all", TEMPLATE_PAGE_TEXT[:all]], ["--project [NAME]", TEMPLATE_PAGE_TEXT[:project]], JSON_OPT],
        examples: [
          ["workspace template backup --all", "copy every tmuxinator config before trying something"],
          ["workspace template backup api", "just that workspace"],
          ["workspace template backup --all --json", "for a script: one row per workspace and the batch id"]
        ]
      },
      "backups list" => {
        usage: ["template backups list [--json]"],
        summary: "List the backup batches of tmuxinator template renders, newest first",
        about: [
          "Each batch has an id, the reason it was taken (apply, restore, import or manual), the workspaces it holds",
          "and, for an import or a restore of one, the template sets it holds.",
          "Reads only."
        ],
        options: [JSON_OPT],
        examples: [
          ["workspace template backups list", "the batches you can restore"],
          ["workspace template backups list | head -1", "the newest one"],
          ["workspace template backups list --json", "for a script: each batch's id, created_at, reason, workspaces and templates"]
        ]
      },
      "backups prune" => {
        usage: ["template backups prune [--json]"],
        summary: "Remove tmuxinator template backup batches past the retention limits",
        about: [
          "Removes the batches past `tmuxinator.backups.keep` (default 20) and `tmuxinator.backups.max_age`. A",
          "workspace's newest batch always stays, so its last backup outlives both limits. `apply`, `restore` and",
          "`backup` already prune after taking a batch; this is for after you change a limit."
        ],
        options: [JSON_OPT],
        examples: [
          ["workspace template backups prune", "apply the retention limits now"],
          ["workspace template backups prune --help", "this page"],
          ["workspace template backups prune --json", "for a script: one row per batch removed"]
        ]
      },
      "restore" => {
        usage: ["template restore BACKUP_ID [WORKSPACE|TEMPLATE...] [--force] [--relaunch] [--json]"],
        summary: "Put a tmuxinator template backup batch back",
        about: [
          "Puts the batch's configs and render records back as they were when it was taken, all of them or only",
          "the workspaces named. A config or render record the batch created is deleted. A workspace whose files",
          "changed since the batch wrote them is refused (failed: restore_conflict) unless --force (a manual",
          "backup is compared with the copy alone). Each workspace waits for its startup lock; one whose",
          "files are gone and whose checkout is gone too (renamed or removed) is skipped: gone, but an accidentally",
          "deleted config of a workspace that still has its checkout is put back. A batch of its own is taken first",
          "(`Backup:`), so a restore can be undone by restoring that. A running session keeps its old layout until",
          "it is relaunched; --relaunch does that once the files are back. A batch `template import` took holds",
          "the template sets it replaced: they go back into the library the same way (a set changed since the",
          "import is restore_conflict unless --force, and what it replaces is kept in the restore's batch); name a",
          "set to put back only it. Exit 3 when some workspaces failed or a relaunch did, 1 when all failed."
        ],
        options: [["--force", TEMPLATE_PAGE_TEXT[:force_restore]], ["--relaunch", TEMPLATE_PAGE_TEXT[:relaunch]], JSON_OPT],
        examples: [
          ["workspace template restore 20261112T101500123456Z-a1b2c3 api", "just api"],
          ["workspace template restore 20261112T101500123456Z-a1b2c3", "put the whole batch back"],
          ["workspace template restore 20261112T101500123456Z-a1b2c3 api --force", "just api, over edits made since"],
          ["workspace template restore 20261112T101500123456Z-a1b2c3 api --relaunch", "just api, then relaunch it if it is running"],
          ["workspace template restore 20261112T101500123456Z-a1b2c3 --json", "for a script: one row per workspace"]
        ]
      },
      "show" => {
        usage: ["template show [NAME] [--kind KIND] [--name WORKSPACE] [--json]"],
        summary: "Print the files of a tmuxinator template",
        about: [
          "NAME is a tmuxinator template (see `template list`); without it, the one each kind selects for the",
          "workspace. With --kind, prints that one file as it is, so it can be piped or saved; without, both files,",
          "each under a `==> path <==` line; a script should pass --kind to get the file raw. Reads only."
        ],
        options: [["--kind KIND", TEMPLATE_PAGE_TEXT[:kind_both]],
          name_opt(TEMPLATE_PAGE_TEXT[:name_set]), JSON_OPT],
        examples: [
          ["workspace template show --kind worktree", "read the layout a new worktree config is rendered from"],
          ["workspace template show team", "both files of the tmuxinator template team"],
          ["workspace template show default --kind project > project.yml", "start your own copy from the built-in project layout"],
          ["workspace template show --json", "for a script: each tmuxinator template file with its path, sha256 and text"]
        ]
      },
      "path" => {
        usage: ["template path [NAME] [--kind KIND] [--name WORKSPACE] [--json]"],
        summary: "Print where the files of a tmuxinator template are",
        about: [
          "NAME is a tmuxinator template (see `template list`); without it, the one each kind selects for the",
          "workspace. Prints one file path per line (project.yml, then worktree.yml), or one with --kind, so",
          "\"$(workspace template path --kind project)\" works. Fails when a file is missing. Reads only."
        ],
        options: [["--kind KIND", TEMPLATE_PAGE_TEXT[:kind_both]],
          name_opt(TEMPLATE_PAGE_TEXT[:name_set]), JSON_OPT],
        examples: [
          ["workspace template path --kind project", "the file a new project config is rendered from"],
          ["workspace template path team", "where the files of the tmuxinator template team are"],
          ["workspace template path --json", "for a script: each tmuxinator template file's kind, set, scope and path"]
        ]
      },
      "variables" => {
        usage: ["template variables [--kind KIND] [--name WORKSPACE] [--json]"],
        summary: "List the placeholders a tmuxinator template may hold",
        about: [
          "Each row is a {{PLACEHOLDER}}, the kinds of config it is filled for, the kinds of tmuxinator template that must",
          "hold it, and what it means. With --name, adds what that workspace's config holds, from its render record;",
          "a config with no record shows (no record). Reads only."
        ],
        options: [["--kind KIND", TEMPLATE_PAGE_TEXT[:kind_both]],
          name_opt(TEMPLATE_PAGE_TEXT[:name_record]), JSON_OPT],
        examples: [
          ["workspace template variables", "the placeholders you can use in a tmuxinator template"],
          ["workspace template variables --kind worktree", "only the ones a worktree tmuxinator template is filled with"],
          ["workspace template variables --name api.worktree-login", "what each placeholder holds in that workspace's config"],
          ["workspace template variables --json", "for a script: each placeholder with its kinds, requirement and sample"]
        ]
      },
      "render" => {
        usage: ["template render [NAME | --file FILE] [--kind KIND] [--name WORKSPACE | --sample] [--diff] [--json]"],
        summary: "Fill a tmuxinator template and print the result, writing nothing",
        about: [
          "Fills the tmuxinator template NAME (default: the one the kind selects) the way a new config is filled: from",
          "the render record of --name (default: the workspace detected from the current directory) with its current",
          "agent settings, or from sample values with --sample. --file fills a file you have not saved as a set yet.",
          "The file is checked first; problems go to stderr (the document's warnings with --json). When one is an",
          "error the text is still shown as far as it can be filled, and the exit status is 1. Writes no file.",
          "The text goes out as it is to a pipe, escaped on a terminal; --diff prints the difference from the",
          "workspace's current config instead."
        ],
        options: [["--kind KIND", TEMPLATE_PAGE_TEXT[:kind_render]], ["--file FILE", TEMPLATE_PAGE_TEXT[:file_render]],
          ["--sample", TEMPLATE_PAGE_TEXT[:sample]], ["--diff", TEMPLATE_PAGE_TEXT[:diff]],
          name_opt(TEMPLATE_PAGE_TEXT[:name_record]), JSON_OPT],
        examples: [
          ["workspace template render --sample", "see what the selected project tmuxinator template makes, with made-up values"],
          ["workspace template render --file ./worktree.yml --kind worktree --sample", "try a tmuxinator template you are still editing"],
          ["workspace template render team --name api.worktree-login --diff", "what switching that config to the team tmuxinator template would change"],
          ["workspace template render --name api --json", "for a script: the filled text, its inputs and any problems"]
        ]
      },
      "validate" => {
        usage: ["template validate [NAME | --file FILE] [--kind KIND] [--name WORKSPACE] [--json]"],
        summary: "Check a tmuxinator template before using it, writing nothing",
        about: [
          "NAME is a tmuxinator template (see `template list`); without it, the one each kind selects for the",
          "workspace. --file checks one file you have not saved as a set yet (its kind is project unless the file is",
          "named worktree.yml or --kind says). Checks the placeholders, the agent pane, and that a trial fill with",
          "sample values is a tmuxinator config. Problems are listed per file; the exit status is 1 when one is an",
          "error and 0 for warnings alone. Reads only."
        ],
        options: [["--kind KIND", TEMPLATE_PAGE_TEXT[:kind_both]], ["--file FILE", TEMPLATE_PAGE_TEXT[:file_validate]],
          name_opt(TEMPLATE_PAGE_TEXT[:name_set]), JSON_OPT],
        examples: [
          ["workspace template validate team", "check both files of the tmuxinator template team"],
          ["workspace template validate --file ./worktree.yml", "check a file you are still editing"],
          ["workspace template validate --kind project", "check the project file a new config would be rendered from"],
          ["workspace template validate team --json", "for a script: each file's problems, and ok false when one is an error"]
        ]
      },
      "diff" => {
        usage: ["template diff [NAME] [--against NAME] [--kind KIND] [--name WORKSPACE] [--json]"],
        summary: "Show how a tmuxinator template differs from another",
        about: [
          "A unified diff of each file of the tmuxinator template NAME (default: the one each kind selects for the",
          "workspace) against the same file of --against (default: the built-in default), so you can see what a copy",
          "changed. Prints nothing but a note on stderr when they are the same. Reads only."
        ],
        options: [["--against NAME", TEMPLATE_PAGE_TEXT[:against]], ["--kind KIND", TEMPLATE_PAGE_TEXT[:kind_both]],
          name_opt(TEMPLATE_PAGE_TEXT[:name_set]), JSON_OPT],
        examples: [
          ["workspace template diff team", "what the tmuxinator template team changed from the default"],
          ["workspace template diff team --against old-team --kind worktree", "only the worktree file, against another template"],
          ["workspace template diff --json", "for a script: each file's diff and whether it changed"]
        ]
      },
      "new" => {
        usage: ["template new NAME [--from NAME] [--scope SCOPE] [--name WORKSPACE] [--json]"],
        summary: "Copy a tmuxinator template into a new one you can edit",
        about: [
          "Makes the tmuxinator template NAME (lowercase letters, digits and hyphens) in your library as a copy of --from",
          "(default: the built-in default), so it can be changed with `template edit`. It goes to the global library, or",
          "with --scope project to the project's own. The source is checked first and nothing is written when it has an",
          "error; an existing NAME is refused. New configs do not render from it until `template use`."
        ],
        options: [["--from NAME", TEMPLATE_PAGE_TEXT[:from]], ["--scope SCOPE", TEMPLATE_PAGE_TEXT[:scope_new]],
          name_opt(TEMPLATE_PAGE_TEXT[:name_new]), JSON_OPT],
        examples: [
          ["workspace template new team", "start your own copy of the built-in default tmuxinator template"],
          ["workspace template new team-api --from team --scope project", "copy team for this project only"],
          ["workspace template new team --json", "for a script: the new template's scope, path and any warnings"]
        ]
      },
      "edit" => {
        usage: ["template edit [NAME] [--kind KIND] [--name WORKSPACE] [--json]"],
        summary: "Open a tmuxinator template in your editor, then check it",
        about: [
          "Opens the files of the tmuxinator template NAME (default: the one each kind selects for the workspace) in",
          "$VISUAL or $EDITOR, or only the --kind file, then checks them as `template validate` does; the exit status is",
          "1 when a file has an error. The built-in templates ship with workspace and are refused: copy one with",
          "`template new`. With no editor set, under --no-input, or without a terminal, prints the paths and opens",
          "nothing. --json opens no editor: it checks the files as they are."
        ],
        options: [["--kind KIND", TEMPLATE_PAGE_TEXT[:kind_both]],
          name_opt(TEMPLATE_PAGE_TEXT[:name_set]), JSON_OPT],
        examples: [
          ["workspace template edit team", "change both files of the tmuxinator template team"],
          ["workspace template edit team --kind worktree", "only its worktree file"],
          ["workspace template edit --json", "for a script: check the selected template's files and report any problems"]
        ]
      },
      "use" => {
        usage: ["template use NAME [--kind KIND] [--scope SCOPE] [--name WORKSPACE] [--json]"],
        summary: "Select the tmuxinator template new configs render from",
        about: [
          "Sets tmuxinator.template to NAME (with --kind worktree, tmuxinator.worktree_template), after checking that",
          "a tmuxinator template of that name exists; it is `config set` with the name checked first. --scope picks the",
          "layer (global or project); without it the layer `config set` would pick, which is global outside a",
          "workspace. Configs that already exist are not changed."
        ],
        options: [["--kind KIND", TEMPLATE_PAGE_TEXT[:kind_use]], ["--scope SCOPE", TEMPLATE_PAGE_TEXT[:scope_use]],
          name_opt(TEMPLATE_PAGE_TEXT[:name_use]), JSON_OPT],
        examples: [
          ["workspace template use team", "render new project and worktree configs from team"],
          ["workspace template use team --kind worktree --scope project", "only new worktree configs of this project"],
          ["workspace template use team --json", "for a script: the key set and the layer it was written to"]
        ]
      },
      "export" => {
        usage: ["template export DIR [--scope SCOPE] [--force] [--json]"],
        summary: "Copy your tmuxinator templates into a folder",
        about: [
          "Writes each tmuxinator template of the global library (--scope project: the project's) into DIR/NAME/ (plain",
          "files, no dotfiles), and DIR/templates.json with the workspace version and the sha256 of every file of every",
          "set folder in DIR. templates.json is for people to read; import does not check it. DIR is made if missing and",
          "can't be the library or inside it. A set's folder already in DIR is refused (template_exists) unless --force.",
          "Built-in templates and the `legacy` copy are not exported (a warning names `legacy`). Reads the library only."
        ],
        options: [["--scope SCOPE", TEMPLATE_PAGE_TEXT[:scope_new]], name_opt(TEMPLATE_PAGE_TEXT[:name_new]), ["--force", TEMPLATE_PAGE_TEXT[:force_export]], JSON_OPT],
        examples: [
          ["workspace template export ~/backup/templates", "copy every global tmuxinator template, with checksums"],
          ["workspace template export ~/backup/templates --force", "replace the folders of sets exported before"],
          ["workspace template export ./templates --scope project", "the project's own templates"],
          ["workspace template export ~/backup/templates --json", "for a script: each set with its files' checksums"]
        ]
      },
      "import" => {
        usage: ["template import [PATH] [--scope SCOPE] [--force] [--json]"],
        summary: "Put tmuxinator templates from a folder into your library",
        about: [
          "PATH is one set (a folder holding project.yml and worktree.yml, named after the folder) or a folder of",
          "them, as `template export` writes. Every set is checked first (as `template validate` does) and nothing is",
          "written when one is invalid; dotfiles are left out and a folder holding a symbolic link is refused",
          "(invalid_template). A set that already exists with other content is copied into a backup batch (reason",
          "import; put back with `template restore`, which also removes the sets the import added) and replaced; the same content is unchanged. Replacing a set that",
          "tmuxinator.template or tmuxinator.worktree_template selects, or adding one called default (which hides the",
          "built-in one every unset config renders from), is refused (template_in_use) unless --force. A set that",
          "hides one of the same name in a lower scope is warned about (shadows_template).",
          "",
          "With no PATH it reads the copies `workspace init` once put in ~/.config/tmuxinator/. If either was edited (it",
          "is not byte for byte a version workspace shipped), project.yml and worktree.yml become the global set `local`",
          "(a kind that is missing or stock comes from the built-in default), checked as above, and tmuxinator.template is",
          "set to local; the old files are left. With no edited copy it changes nothing and says so. Takes only the global scope."
        ],
        options: [["--scope SCOPE", TEMPLATE_PAGE_TEXT[:scope_new]], name_opt(TEMPLATE_PAGE_TEXT[:name_new]), ["--force", TEMPLATE_PAGE_TEXT[:force_import]], JSON_OPT],
        examples: [
          ["workspace template import", "keep a template you edited before sets existed as the set local, and use it"],
          ["workspace template import ~/backup/templates", "bring back every set an export wrote"],
          ["workspace template import ~/Downloads/team", "add one set, named team after its folder"],
          ["workspace template import ~/backup/templates --force", "also replace sets that new configs render from"],
          ["workspace template import ~/backup/templates --json", "for a script: each set added, replaced or unchanged, and the backup id"]
        ]
      }
    }.freeze

    NOTES = {
      "dir" => {
        usage: ["notes dir [--name WORKSPACE] [--create] [--json]"],
        summary: "Print where a workspace's notes are kept",
        about: [
          "Notes are the working files an agent or a person keeps for a workspace (plans, findings, handoffs),",
          "outside the source tree.",
          "",
          "Prints the absolute path alone, so \"$(workspace notes dir)\" works. The workspace is the one detected",
          "from the current directory unless --name picks another.",
          "",
          "The path is the workspace's own notes.dir (a worktree's own, or the project's for a main checkout),",
          "else the project's notes.default_dir rule, else tmp/workspace-notes in the checkout. Nothing is",
          "written to config."
        ],
        options: [name_opt("Workspace to answer for instead of the one detected from the current directory"),
          ["--create", "Make the directory; inside the checkout, also keep it out of git (info/exclude)"],
          JSON_OPT],
        examples: [
          ["workspace notes dir", "where do this workspace's notes live"],
          ["workspace notes dir --create", "first note of a new worktree: make the directory and keep it out of git"],
          ["workspace notes dir --name api.worktree-login", "ask from outside the checkout, such as a script run from another workspace"],
          ["workspace notes dir --json", "also learn where the path came from and whether the directory exists yet"]
        ]
      }
    }.freeze

    INSTRUCTIONS = {
      "compose" => {
        usage: ["instructions compose [--pack NAME]... [--pane %ID] [--name WORKSPACE] [--json]",
          "instructions compose --start [--pack NAME]... [--no-packs] [--name WORKSPACE] [--json]"],
        summary: "Print the instructions an agent is given, built from library packs",
        about: [
          "A pack is a library play. The built-in ones are binding (how to work in a bound pane), orchestrator",
          "(delegate to sub-agents), commits (how to commit), review (review a diff with reviewer sub-agents),",
          "notes (where working notes go), handoff (run 'workspace handoff check' after every task), dev (queue",
          "for the shared dev environment before testing, release it when done), implementation-plan (keep",
          "the counted task list in IMPLEMENTATION_PLAN.md), plan-review (review the plan with reviewer",
          "sub-agents and post a verdict) and report (post a finished note to the inbox);",
          "`workspace library list --builtin` lists them all.",
          "With no --pack, binding, orchestrator and commits are composed, in that order, unless the config key",
          "workflows.defaults.include lists others. Each pack is printed under a heading that names where it",
          "came from.",
          "",
          "Any other library play can be named as a pack too: the project's library is searched, then global.",
          "A play named like a built-in pack never takes its place here; give your own another name.",
          "`workspace library show NAME --builtin` prints a built-in one.",
          "",
          "Two packs get lines for the caller. binding is followed by the binding of --pane when that pane is",
          "bound, and commits by the project's commands.test and commands.lint when they are set (workspace",
          "config set commands.test ...). --pane defaults to $TMUX_PANE, the pane the command runs in, unless",
          "--name is given. Text composed for another pane, as in start --prompt \"$(...)\", would carry this",
          "pane's binding: name the packs and leave binding out, or bind that pane first. Nothing is written or",
          "sent: the text is printed."
        ],
        options: [["--pack NAME", "A pack to compose (repeatable, composed in the order given)"],
          ["--pane PANE", "Pane id (%19) whose binding follows the binding pack (default $TMUX_PANE without --name)"],
          ["--name WORKSPACE", "Compose for this workspace instead of the current directory"],
          ["--start", "Print what start and launch send with the first prompt, and send nothing: the automatic packs (notes, unless notes.instructions is false) then each --pack"],
          ["--no-packs", "With --start: leave out the automatic packs (cannot be combined with --pack)"],
          JSON_OPT],
        examples: [
          ["workspace instructions compose", "print the default packs for the project of this directory, to read or to paste"],
          ["workspace instructions compose --pack commits --pack review", "only these two packs, in this order"],
          ["workspace instructions compose --pane %5", "the default packs with the binding of pane %5 after the binding pack"],
          ["workspace instructions compose --start --name my-app", "see what start or launch would send my-app with its first prompt; nothing is sent"],
          ["workspace instructions compose --pack orchestrator --name my-app --json", "for a script: the packs and the text as one JSON document, composed for my-app"],
          ["workspace instructions compose --pack nonesuch --json", "a pack that is not in any library exits 1 with unknown_library_entry"]
        ]
      }
    }.freeze

    UI = {
      "open" => {
        usage: ["ui open [task|review|plan] [WORKSPACE] [--print] [--json]",
          "ui open notes [WORKSPACE] [--path REL] [--print] [--json]",
          "ui open pane [WORKSPACE] PANE [--print] [--json]",
          "ui open inbox [--print] [--json]"],
        summary: "Open a view of the workspace UI through its workspace-ui:// link",
        about: [
          "The views:",
          "  task WORKSPACE     workspace-ui://task/WORKSPACE (the workspace's default view)",
          "  review WORKSPACE   workspace-ui://review/WORKSPACE",
          "  notes WORKSPACE    workspace-ui://notes/WORKSPACE, or .../REL when --path REL is given (an existing .md note in the notes directory)",
          "  plan WORKSPACE     workspace-ui://plan/WORKSPACE (opens the same workspace view as task, which holds the plan;",
          "                     there is no plan page, and task and plan share one tab)",
          "  pane WORKSPACE PANE  workspace-ui://pane/WORKSPACE/PANE",
          "                     (PANE is a tmux pane id such as %19, written %2519 in the link; WORKSPACE may be left out as for the others)",
          "  inbox              workspace-ui://inbox",
          "",
          "A note path (--path REL) uses the characters A-Z a-z 0-9 . _ - in one to four segments.",
          "The app takes a workspace name of at most 128 characters of A-Z a-z 0-9 . _ -, starting with a letter or",
          "digit, with no `..`. The CLI allows up to 255 characters and encodes the rest, but the app shows",
          "\"Couldn't open the link\" for a name it does not take, and `open` still exits 0: the exit status only",
          "says the app received the link. A pane link needs an app that declares link revision 1 or later (see",
          "`ui status`; a null revision means unknown, not old), and it goes stale when the pane closes.",
          "",
          "With no view, `ui open` and `ui open WORKSPACE` open the task view; a word that is neither a view nor a",
          "workspace with a config is a usage error and nothing opens. Use `ui open task WORKSPACE` for a workspace",
          "named like a view.",
          "",
          "Without --print this opens the link for the person, so the UI app comes to the front on that view.",
          "A link only opens a view; it never starts an agent or runs a command. WORKSPACE (or --name)",
          "defaults to the project detected from the current directory. Opening needs the UI app installed,",
          "since it registers the scheme; without it `open` fails, the exit status is 1, and --print still",
          "shows the link.",
          "",
          "Run `workspace ui open VIEW --help` for the task, notes and inbox views."
        ],
        options: [name_opt("Workspace name (every view but inbox)"),
          ["--path REL", "Note to open, relative to the notes directory (notes view only)"],
          ["--print", "Print the link and open nothing"],
          ["--json", "Print one JSON action document (see docs/README.ui.md)"]],
        examples: [
          ["workspace ui open task my-app", "send the person to my-app's task view (opens the UI app)"],
          ["workspace ui open review my-app.worktree-fix-login", "point the person at the review of one worktree's change"],
          ["workspace ui open my-app", "shorthand for the task view of the workspace my-app (it must have a config)"],
          ["workspace ui open plan --print", "learn the link that shows this workspace's plan, and open nothing"],
          ["workspace ui open pane my-app %19", "show the person the pane an agent is stuck in"],
          ["workspace ui open task my-app --json", "open from a script; on failure exits 1 with reason open_failed or open_unavailable"]
        ]
      },
      "open task" => {
        usage: ["ui open task [WORKSPACE] [--print] [--json]"],
        summary: "Open a workspace's default view (task) in the workspace UI",
        about: [
          "Opens workspace-ui://task/WORKSPACE for the person: the UI app comes to the front on the workspace's",
          "default view, which also holds its plan (`ui open plan` opens the same view). Nothing else happens; the",
          "link never starts an agent or runs a command. WORKSPACE (or --name)",
          "defaults to the project detected from the current directory; from anywhere else a usage error asks for",
          "one. `ui open task WORKSPACE` does not check that the workspace exists: the UI validates the link it",
          "receives. The shorthand `ui open WORKSPACE` does check: its word must be a view or a workspace with a",
          "config. Without the UI app installed `open` fails and the exit status is 1; --print still shows the link."
        ],
        hidden: true,
        options: [name_opt("Workspace name"),
          ["--print", "Print the link and open nothing"],
          ["--json", "Print one JSON action document (see docs/README.ui.md)"]],
        examples: [
          ["workspace ui open task my-app", "send the person to my-app's task view (opens the UI app)"],
          ["workspace ui open task", "from inside a project, open the task view of the workspace you are in"],
          ["workspace ui open task my-app --print", "put the link in a message or a note, and open nothing"],
          ["workspace ui open task --name my-app.worktree-fix-login", "open a worktree's task from outside its checkout"],
          ["workspace ui open task my-app --json", "open from a script; on failure exits 1 with reason open_failed or open_unavailable"]
        ]
      },
      "open notes" => {
        usage: ["ui open notes [WORKSPACE] [--path REL] [--print] [--json]"],
        summary: "Open a workspace's notes in the workspace UI, or one note",
        about: [
          "Opens workspace-ui://notes/WORKSPACE for the person, or .../REL with --path REL: the UI app comes to",
          "the front on the Notes view or on that note. WORKSPACE (or --name) defaults to the project detected",
          "from the current directory.",
          "",
          "REL is the note's path inside the workspace's notes directory (`workspace notes dir` prints it):",
          "an existing .md or .markdown file of at most 4 path segments, with no symlink on the way. Each segment",
          "uses only the characters A-Z a-z 0-9 . _ - (no space), does not start with a dot and is not node_modules,",
          "so `My Note.md` cannot be linked until it is renamed. The file is checked first; a path that fails the",
          "check is refused as invalid_note_path, exits 1 with an error, and nothing opens. With --path the",
          "workspace must exist: an unknown one is refused as unknown_workspace before the path is looked at.",
          "Without the UI app installed `open` fails and the exit status is 1; --print still shows the link."
        ],
        hidden: true,
        options: [name_opt("Workspace name"),
          ["--path REL", "Note to open, relative to the notes directory"],
          ["--print", "Print the link and open nothing"],
          ["--json", "Print one JSON action document (see docs/README.ui.md)"]],
        examples: [
          ["workspace ui open notes my-app", "send the person to the notes of my-app (opens the UI app)"],
          ["workspace ui open notes my-app --path payment-retries.md", "show the person the one note you just wrote"],
          ["workspace ui open notes --path research/findings.md --print", "in the workspace of the current directory, print the link to a note in a folder, to quote in a reply"],
          ["workspace ui open notes my-app --path payment-retries.md --json", "open from a script; for a known workspace, a missing note is invalid_note_path in the error document"]
        ]
      },
      "open inbox" => {
        usage: ["ui open inbox [--print] [--json]"],
        summary: "Open the inbox in the workspace UI",
        about: [
          "Opens workspace-ui://inbox for the person: the UI app comes to the front on the inbox. The inbox is",
          "not tied to a workspace, so a workspace or --name is a usage error. Without the UI app installed",
          "`open` fails and the exit status is 1; --print still shows the link."
        ],
        hidden: true,
        options: [["--print", "Print the link and open nothing"],
          ["--json", "Print one JSON action document (see docs/README.ui.md)"]],
        examples: [
          ["workspace ui open inbox", "tell the person something waits for them (opens the UI app)"],
          ["workspace ui open inbox --print", "learn the inbox link and open nothing"],
          ["workspace ui open inbox --json", "open from a script; on failure exits 1 with reason open_failed or open_unavailable"]
        ]
      },
      "status" => {
        usage: ["ui status [--json]"],
        summary: "Show which app would take a workspace-ui:// link, and whether it is running",
        about: [
          "Asks macOS, and only asks: nothing is opened or launched, and no link is built. Prints three lines",
          "(running, handler, links), or with --json one read document: running, pids, handler (path, id, version),",
          "links (revision, reason), probe and warnings. When macOS cannot be asked, running, pids and handler are",
          "null and probe says why (timed_out, unavailable, bad_answer); that is still exit 0.",
          "",
          "The rule for an agent: `handler: null`, or links.reason `foreign_handler`, means no UI app would take a",
          "link, so print it (`ui open ... --print`) rather than open it. `running: false` does not mean that:",
          "macOS launches the app for a link. links.revision is a number only when the handler is the shipped app",
          "and its bundle declares the links it takes; otherwise it is null and links.reason says why."
        ],
        options: [["--json", "Print one JSON read document (see docs/README.ui.md)"]],
        examples: [
          ["workspace ui status", "see whether the UI app is installed and running"],
          ["workspace ui status --json", "read the same from a script"],
          ["workspace ui status --json | jq .links.reason", "learn why links may not reach the running app (null when they will)"]
        ]
      }
    }.freeze

    EVENT_LOG = {
      "show" => {
        usage: ["event-log show [--project NAME] [--type TYPE]... [--limit N] [--json]"],
        summary: "Print event log entries, oldest first",
        about: [
          "Reads the event log only; nothing is changed. Each line is `timestamp  project  type  key=value ...`;",
          "a value with a space or `=` is quoted, and control characters are replaced by spaces. Scripts should",
          "use --json rather than parse the lines. --project matches an event's project or, for a lock event",
          "from a worktree, that worktree's workspace name. A --type no event has is not an error: a warning on",
          "stderr lists the types the log does have. The filters apply first and --limit then keeps the last N",
          "of what matched. Hook-rate activity (tool calls, sessions) is not in this log: see `workspace events`.",
          "A usage error exits 1; with --json it is an error document on stdout."
        ],
        options: [["--project NAME", "Only events for this project"],
          ["--type TYPE", "Only events of this type (repeatable, or comma-separated)"],
          ["--limit N", "Only the last N matching events (N above 0)"],
          ["--json", "Print {schema_version, ok, events} instead of lines"]],
        examples: [
          ["workspace event-log show", "read the whole log, oldest first"],
          ["workspace event-log show --project myapp --limit 20", "what happened lately to one project"],
          ["workspace event-log show --type stage_failed,stage_timed_out", "why a pipeline stage stopped"],
          ["workspace event-log show --type lock_wait_started,lock_takeover --project myapp", "who waited for a lock, and who took one over"],
          ["workspace event-log show --json --limit 1", "the newest event as JSON, for a script"]
        ]
      },
      "compact" => {
        usage: ["event-log compact"],
        summary: "Rewrite the event log with the current state only",
        about: [
          "Rewrites the event log in place. It keeps one `compacted` event per active project and the latest",
          "state of each agent pane that still has an agent, and drops the rest of the history (dispatches, stage",
          "results, lock waits and takeovers, earlier pane states). A pane whose last change is older than 7 days,",
          "or whose project is gone, is dropped too. The idle and waiting alerts of the panes kept stay. The",
          "dropped history cannot be brought back.",
          "The log also compacts itself once it passes `event_log.compact_threshold` (default 100KB), keeping the old file as `.1` to `.3`; `off` stops that.",
          "Prints `Compacted event log: BEFORE -> AFTER bytes (N project(s))`.",
          "There is no dry run. Any extra flag or word is ignored, and the log is still compacted."
        ],
        options: [],
        examples: [
          ["workspace event-log compact", "automatic compaction is off and the history in the log is no longer needed"],
          ["workspace event-log compact && workspace event-log show --type compacted", "check what was kept: one compacted event per active project"],
          ["workspace event-log compact && workspace event-log show --type agent_state --limit 10", "check that each pane with an agent kept its latest state"]
        ]
      }
    }.freeze

    PROJECTS_JSON = ["--json", "Print schema-versioned JSON (see docs/README.projects.md)"].freeze
    PROJECTS_NAME = [
      "NAME is a project name, a member workspace name or a path (use a path when two projects share a",
      "name); it defaults to the project containing the current directory."
    ].freeze
    PROJECTS_GROUP = "A group: id is refused with group_not_supported (exit 1); name a repository's project instead.".freeze

    PROJECTS = {
      "list" => {
        usage: ["projects list [--running] [--git] [--json]"],
        summary: "List projects, one row each, with their workspaces and how many are running",
        about: ["A project is a repository's main checkout plus its linked git worktrees. `workspace projects` alone lists."],
        options: [["--running", "Only projects with at least one running workspace"],
          ["--git", "Add an UNSAVED column (runs git in every checkout, and counts worktrees with no workspace config)"],
          PROJECTS_JSON],
        examples: [
          ["workspace projects list", "see every repository you have workspaces for, how many workspaces each has and how many are running"],
          ["workspace projects list --running", "before stopping for the day: which projects still have a running session"],
          ["workspace projects list --git", "check for unsaved work before cleaning up: adds an UNSAVED column, and is slower because it runs git in every checkout"],
          ["workspace projects list --running --json", "for a script: the running projects as one schema-versioned JSON document"]
        ]
      },
      "show" => {
        usage: ["projects show [NAME|PATH] [--json] [--no-agents] [--no-git] [--timeout SECONDS]"],
        summary: "Show one project in detail",
        about: [
          "Its workspaces (running, headless, agent states, open asks, pipeline entries, branch and unsaved work),",
          "worktrees with no workspace config, the repo-wide locks and the dev environment.",
          *PROJECTS_NAME,
          "Changes no workspace (reading the lock store creates its empty directory and locks.json when they are",
          "missing). A daemon that is down or doesn't answer in time shows as unavailable, and a checkout git can't",
          "answer for shows as unknown (treated as unsaved); the command still exits 0. An unknown or ambiguous",
          "NAME, or a directory in no project, exits 1 with an error.",
          PROJECTS_GROUP
        ],
        options: [PROJECTS_JSON,
          ["--no-agents", "Don't ask the agent daemons for agent states"],
          ["--no-git", "Don't run git (no branch or unsaved work, no unconfigured worktrees)"],
          ["--timeout SECONDS", "Seconds to wait for each running workspace's agent daemon (default 1) and for all the git reads (default 5)"]],
        examples: [
          ["workspace projects show", "see the state of the project you are standing in: each workspace's session, agents, open asks and unsaved work, and the repo-wide locks"],
          ["workspace projects show app", "the same for the project named app"],
          ["workspace projects show ~/src/app --json", "pick one of two clones that share a name by its path, as one JSON document for a script"],
          ["workspace projects show --no-agents --no-git", "the fastest read, when only the sessions and locks matter: no agent sockets and no git commands"],
          ["workspace projects show --timeout 0.5", "give up on a slow agent daemon or checkout after half a second; it reads unavailable or unknown and the command still exits 0"]
        ]
      },
      "members" => {
        usage: ["projects members [NAME|PATH] [--path] [--all] [--timeout SECONDS] [--json]"],
        summary: "List a project's member workspaces, one per line, main checkout first",
        about: [
          *PROJECTS_NAME,
          "Without --all no git runs. Members whose checkout is gone are still listed. Names only: with --all",
          "the unconfigured worktrees are omitted (a note goes to stderr) unless --path or --json is given.",
          "An empty result prints a note to stderr and nothing to stdout, so loop over the output",
          "(for/while read -r) rather than pass it unquoted to a command that acts on every workspace",
          "when given no argument. An unknown or ambiguous NAME exits 1 with an error.",
          PROJECTS_GROUP
        ],
        options: [["--path", "Print each checkout's path instead of its workspace name (not with --json)"],
          ["--all", "Also list worktrees that have no workspace config, shown only with --path or --json (runs git)"],
          ["--timeout SECONDS", "Seconds to wait for the worktree listing under --all (default 5)"],
          PROJECTS_JSON],
        examples: [
          ["workspace projects members", "list the workspaces of the project you are in, one name per line, main checkout first"],
          ["workspace projects members app | while read -r ws; do workspace plan status --name \"$ws\"; done", "read the plan state of each workspace of app in turn (read-only); read -r keeps a name with spaces whole"],
          ["workspace projects members --path", "you need the directories, for example to run git in each checkout of the project you are in"],
          ["workspace projects members --all --json", "include the worktrees that have no workspace config too (runs git); they read workspace null and configured false"]
        ]
      },
      "stop" => {
        usage: ["projects stop [NAME|PATH] [--dry-run] [--json]"],
        summary: "Stop every running workspace of a project and end their tmux sessions",
        about: [
          "Stops the project's main checkout and its worktrees in one step, for real.",
          *PROJECTS_NAME,
          "There is no prompt and no unsaved-work check, like 'workspace stop'. If you run this from inside",
          "one of the project's sessions, that session is stopped last, after the result is printed.",
          "Exit status: 0 stopped or nothing running, 3 some stopped and some failed, 1 nothing stopped or",
          "a usage error.",
          PROJECTS_GROUP
        ],
        options: [["--dry-run", "List the workspaces that would be stopped and stop nothing"],
          ["--json", "Print one schema-versioned result object (see docs/README.projects.md)"]],
        examples: [
          ["workspace projects stop", "end of the day: stop every running workspace of the project you are in, with no prompt"],
          ["workspace projects stop --dry-run", "before ending the day, check what is still running in the project you are in; nothing stops"],
          ["workspace projects stop app --dry-run", "from another directory, see what stopping the project named app would do; nothing stops"],
          ["workspace projects stop ~/src/app --json", "stop by path, for a script: one result object, and exit 3 when only some workspaces stopped"]
        ]
      },
      "kill" => {
        usage: ["projects kill NAME|PATH [--dry-run] [--yes] [--force] [--discard-unsaved] [--timeout DURATION] [--json]"],
        summary: "Remove every worktree workspace of a project",
        about: [
          "Deletes for real, each the way 'workspace kill' does: tmux session, git worktree, tmuxinator config,",
          "project settings, state entry. The main checkout is never removed, and worktrees with no workspace",
          "config are not touched. NAME is required: a project name, a member workspace name or a path.",
          "",
          "Every worktree is checked before anything is removed. If any has unsaved work (uncommitted",
          "changes to tracked files or unpushed commits), can't be checked, has a checkout that is gone,",
          "or is running the dev environment, nothing is removed and each problem is listed. --force",
          "overrides only a gone checkout, a failed check or work queue items; unsaved work needs",
          "--discard-unsaved. A running dev environment is never overridden: run 'workspace dev down' first.",
          "",
          "It refuses too while a worktree's work queue holds items that would never start, while a",
          "project's queue holds one pinned to it, or while the run of a current item is going in another",
          "workspace, a worktree this command removes included (queued_work). --force ends the items:",
          "queued ones are cancelled, and a run going elsewhere goes on, its item recorded as skipped. An",
          "item being started right now is never overridden (item_starting); retry once its start has landed.",
          "",
          "It asks first. --force does not skip the prompt; --yes does. Without a terminal, or with --json, pass --yes",
          "(or --dry-run). If you run this from one of the worktrees, it is removed last.",
          "Exit status: 0 removed, nothing to remove, cancelled or a dry run that would proceed;",
          "1 refused, nothing removed, or a usage error; 3 some removed and some failed.",
          PROJECTS_GROUP
        ],
        options: [["--dry-run", "Run the checks and show what would be removed; remove nothing"],
          ["--yes", "Don't ask for confirmation (every check still runs)"],
          ["--force", "Let worktrees whose checkout is gone or that git can't check past preflight (kill still re-checks for unsaved work, so an unknown one can fail), and end the worktrees' work queue items"],
          ["--discard-unsaved", "Also remove worktrees that have unsaved work, losing it"],
          ["--timeout DURATION", "Time all the unsaved-work checks may take together, e.g. 10 or 30s (default 5s); a worktree not checked in time can't be checked"],
          ["--json", "Print one schema-versioned result object (see docs/README.projects.md); needs --yes or --dry-run"]],
        examples: [
          ["workspace projects kill app", "once the work has landed: remove every worktree workspace of app, sessions and worktrees included, after one confirmation; the main checkout stays"],
          ["workspace projects kill app --dry-run", "run every check and show what would be removed or what refuses, removing nothing"],
          ["workspace projects kill app --yes --json", "for a script or without a terminal: no prompt, one result object"],
          ["workspace projects kill ~/src/app --force --yes", "also remove worktrees whose checkout is gone or that git could not check, and end their work queue items; unsaved work still refuses"],
          ["workspace projects kill app --discard-unsaved --yes", "remove worktrees that have unsaved work too, losing their uncommitted changes and unpushed commits"]
        ]
      }
    }.freeze

    GROUP_JSON = ["--json", "Print schema-versioned JSON (see docs/README.projects.md)"].freeze

    GROUPS = {
      "create" => {
        usage: ["projects group create NAME [--json]"],
        summary: "Make an empty group of repositories",
        about: [
          "Its id is group:<slug> (the slug is NAME in lowercase with dashes). The group is a file at",
          "~/.config/workspace/groups/<slug>.yml that you may edit by hand. A name with no letter or digit,",
          "or a slug that already has a file, exits 1 with an error; --json prints the code (invalid_group_name,",
          "group_exists)."
        ],
        options: [GROUP_JSON],
        examples: [
          ["workspace projects group create Billing", "start a group for repositories that belong together; this writes groups/billing.yml with no repositories yet"],
          ["workspace projects group create \"Payments Platform\"", "a name with spaces gets the slug payments-platform, so its id is group:payments-platform"],
          ["workspace projects group create Billing --json", "for a script: one document with the group's id and the path of its file"]
        ]
      },
      "add" => {
        usage: ["projects group add GROUP PATH [--json]"],
        summary: "Add the repository containing PATH to a group",
        about: [
          "PATH is a main checkout or a worktree. GROUP is an id, a slug or a name. A repository in another",
          "group is refused; adding it again to the same group does nothing. Each repository is kept by the",
          "realpath of its git common dir, so a moved checkout stays in its group. Rewrites the group's file."
        ],
        options: [GROUP_JSON],
        examples: [
          ["workspace projects group add billing ~/src/api", "put the api repository in the billing group (a worktree of it works too)"],
          ["workspace projects group add group:billing ~/src/web", "the group by its id instead of its slug"],
          ["workspace projects group add billing ~/src/api --json", "for a script: outcome is added, or already_member when it was in the group already"]
        ]
      },
      "list" => {
        usage: ["projects group list [--json]"],
        summary: "List every group with its repositories",
        about: [
          "A repository that is gone reads exists: false. A group file that can't be read is named in",
          "\"warnings\" (--json) or on stderr. Changes nothing."
        ],
        options: [GROUP_JSON],
        examples: [
          ["workspace projects group list", "see which repositories belong to which group before adding another"],
          ["workspace projects group list --json", "for a script: every group with its repositories, and a warning for each file that could not be read"],
          ["workspace projects group list 2>/dev/null", "hide the stderr warnings about group files that could not be read, and keep the table"]
        ]
      },
      "show" => {
        usage: ["projects group show GROUP [--json] [--no-agents] [--no-git] [--timeout SECONDS]"],
        summary: "Show each repository of a group as 'projects show' shows it",
        about: [
          "GROUP is an id, a slug or a name. A repository whose directory is gone, or that has no workspace",
          "config, is listed without a project. Changes nothing."
        ],
        options: [["--no-agents", "Skip the agent daemons (no sockets are read)"],
          ["--no-git", "Skip git (no branch or unsaved work, no unconfigured worktrees)"],
          ["--timeout SECONDS", "How long to wait for each agent daemon (default 1) and for all the git reads (default 5)"],
          GROUP_JSON],
        examples: [
          ["workspace projects group show billing", "see the state of every repository in the billing group in one place"],
          ["workspace projects group show billing --no-agents --no-git", "the fastest read, when only sessions and locks matter"],
          ["workspace projects group show billing --json", "for a script: one document with a projects show document for each repository"]
        ]
      }
    }.freeze

    # The overview's verb list, one line per verb. Defined here, not with the other readers below, because
    # the bare `config` page (the `show` page) lists its own table's verbs while that table is built.
    #
    # @param table [Hash]
    # @return [Array<String>]
    def self.overview_verbs(table)
      shown = table.reject { |_, page| page[:hidden] }
      width = shown.keys.map(&:length).max
      shown.map { |key, page| "  #{key.ljust(width)}  #{page[:summary]}" }
    end

    CONFIG_PAGES = {
      "show" => {
        usage: ["config show [--scope SCOPE | --global] [--name NAME] [--json] [KEY]"],
        summary: "Show project or global workspace configuration",
        about: [
          "Read-only. `workspace config` alone is the same as `config show`. With no key, text mode prints the",
          "config file of the workspace (its path, then its YAML); --json gives every key with its effective value,",
          "source layer and files.",
          "",
          "With a key, prints that key's effective value (layering and defaults included, unlike `workspace",
          "config get`, which reads one file). A key with no value prints a note on stderr and exits 1. A sensitive",
          "key (dev.up, dev.ready, alerts.notify, ...) prints only whether it is set, never its value.",
          "",
          "With --scope, shows one layer: the file of that scope (text) or, in --json, each row's",
          "value/source_file/line/column from that file alone, with effective, source and layers covering global",
          "up to that scope (project: global < project).",
          "",
          "Config files: global is ~/.config/workspace/config.yml, project is ~/.config/workspace/projects/<name>.yml.",
          "Layers, highest wins: workspace (a worktree's own file) > project (the main checkout's file) > global >",
          "the built-in default. `workspace config keys` describes each key; docs/README.config.md has the table.",
          "Hooks and layouts are edited by hand (`config edit`).",
          "",
          "Verbs (`workspace config VERB --help` for each):",
          :verbs,
          "",
          "The verb names are reserved as the first argument, so a key or workspace named like one is reached with",
          "--name."
        ],
        options: [["--scope SCOPE", "Show one layer: global, project or workspace (worktree is the same). In a main checkout workspace is the project's file"],
          ["--global", "Same as --scope global"],
          name_opt("Workspace to show instead of the one inferred from cwd"),
          ["--json", "Print the show document as JSON: every key with its effective value, source layer and files, or with a key just that key's row (see docs/README.config.md)"]],
        examples: [
          ["workspace config show", "print the config file of the workspace you are in, to see what it sets (`workspace config` is the same)"],
          ["workspace config show dev.ready_timeout", "see how long `dev up` really waits, from whichever layer sets it or the default"],
          ["workspace config show notes.dir", "find where this workspace's notes go"],
          ["workspace config show --global", "print the machine-wide config file"],
          ["workspace config show --name myproject", "look at another workspace's file from any directory"],
          ["workspace config show --scope project --name myapp.worktree-fix", "see the project file a worktree inherits, not the worktree's own"],
          ["workspace config show --json", "read every key with its value and source layer in a script"],
          ["workspace config show handoff.auto --json", "read one key's row of the show document"],
          ["workspace config show --scope project --json dev.ready_timeout", "see what the project file has for a key and what resolves up to it"]
        ]
      },
      "set" => {
        usage: ["config set [--scope SCOPE] [--name WS] [--json] [-f] [WS] KEY [--] VALUE"],
        summary: "Set a config key in one layer's file",
        about: [
          "Writes for real. With no --scope the highest layer the key allows at or below the workspace is written:",
          "the workspace's own file for a key a worktree may override (dev.ready_timeout, notes.dir), else the",
          "project's file, and the global file for a global-only key. The workspace is inferred from cwd; WS or",
          "--name picks it from anywhere. Outside any workspace a project or workspace write fails with",
          "not_in_workspace (a global key still works). `workspace config show --json` lists the layers each key",
          "allows (overridable_in).",
          "",
          "Allowed keys are the ones `workspace config keys --settable` lists; any other key fails with",
          "unknown_config_key, and a bad value is refused before anything is written.",
          "",
          "This rewrites the whole YAML file, so comments already in it are not kept. The old file is copied to a",
          ".workspace-backup-* file first; when it had a comment, a note on stderr names the backup and the --json",
          "row has comments_preserved: false. A file that isn't valid YAML is left untouched and the command fails.",
          "",
          "Precedence: workspace > project > global > default. Global is the machine-wide file, project is the main",
          "checkout's file and workspace is the workspace's own file; in a main checkout workspace writes the",
          "project file. The --json row reports scope, layer (global, project or worktree), file and the key's",
          "effective value after the write. statusline.command, context.source, context.pattern and",
          "launch.headless are global (one per machine), not per project.",
          "",
          "A value that starts with a dash goes after --:  workspace config set dev.up -- -x",
          "",
          "A list key (such as workflows.sources) that already holds entries in the target layer asks",
          "`Overwrite KEY (N entries: a, b)? [y/N]` before `set` replaces them; anything but y or yes prints",
          "Cancelled. and writes nothing. No question is asked when the layer holds nothing, the value parses to",
          "the same entries, or the key is not a list. Without a terminal, with --json or with --no-input the",
          "command refuses with confirmation_required instead of asking: pass --force. `config add` and",
          "`config remove` change one entry."
        ],
        options: [["--name NAME, --project NAME", "Workspace to configure instead of the one inferred from cwd (--name is the same)"],
          ["--scope SCOPE", "Layer to write: global, project or workspace (worktree is the same). A key that doesn't allow it fails with code scope_not_allowed"],
          ["-f, --force", "Overwrite a list key's entries without asking"],
          ["--json", "Print one action document (see docs/README.json.md) instead of text, which goes to stderr"]],
        examples: [
          ["workspace config set dev.up \"./start-dev\"", "tell the workspace you are in how to start its dev environment"],
          ["workspace config set --scope project handoff.auto true", "turn on automatic handoff for the whole project, worktrees included"],
          ["workspace config set --scope workspace dev.ready_timeout 90s", "give this worktree its own wait for the dev readiness check"],
          ["workspace config set dev.stop_timeout 20s", "let a stopping dev environment have 20 seconds before it is force-stopped"],
          ["workspace config set locks.idle_grace 10m", "let an idle agent keep a lock for 10 minutes before a waiter takes it over"],
          ["workspace config set alerts.notify 'say \"$WORKSPACE_ALERT_TEXT\"'", "speak an alert when an agent pane starts waiting or sits idle"],
          ["workspace config set notes.dir /Users/me/notes/myapp-fix --name myapp.worktree-fix", "keep one worktree's notes outside its repository"],
          ["workspace config set myapp dev.up \"bin/dev\"", "configure a workspace from any directory by naming it first"],
          ["workspace config set --scope global launch.headless true", "run launch, start and doctor headless on this machine"],
          ["workspace config set --json handoff.auto false", "change a key from a script and read the layer, file and effective value as JSON"]
        ]
      },
      "get" => {
        usage: ["config get [--scope SCOPE] [--name WS] [WS] KEY"],
        summary: "Read a config key from one layer's file",
        about: [
          "Reads one layer's file, not the layered result (`workspace config KEY` gives that). With no --scope it",
          "reads the file `config set` would write: the workspace's own for a key a worktree may override, else the",
          "project's, else the global file. The workspace is WS or --name, else the one cwd is in; outside any",
          "workspace a project or workspace file read fails with not_in_workspace. When the key is unset there but",
          "another layer sets it, a note on stderr says what the layered result resolves to, or where a sensitive",
          "key is set.",
          "",
          "Prints the value on stdout and exits 0. If the key has no value, prints nothing on stdout, a note on",
          "stderr, and exits 1. Read-only."
        ],
        options: [["--name NAME, --project NAME", "Workspace to read instead of the one inferred from cwd (--name is the same)"],
          ["--scope SCOPE", "Layer whose file to read: global, project or workspace (worktree is the same); scope_not_allowed when the key can't live there"]],
        examples: [
          ["workspace config get dev.up", "read the command this workspace's file stores for starting its dev environment"],
          ["workspace config get --scope project handoff.auto --name myapp.worktree-fix", "read what the project file says for a worktree, ignoring the worktree's own file"],
          ["workspace config get myapp dev.up", "read from any directory by naming the workspace first"],
          ["workspace config get --scope project locks.idle_grace", "check whether the project file sets it: no output and exit 1 when it does not"]
        ]
      },
      "unset" => {
        usage: ["config unset [--scope SCOPE] [--name WS] [--json] [WS] KEY"],
        summary: "Remove a config key from one layer's file",
        about: [
          "Writes for real. Removes a key from one layer's file (the one `config set` would write, unless --scope",
          "names another). The layers below it then apply again. Like `set`, it rewrites the file, keeps a",
          ".workspace-backup-* copy and drops comments. A key that was not set there changes nothing (outcome",
          "noop in --json). The workspace is WS or --name, else the one cwd is in (not_in_workspace outside any)."
        ],
        options: [["--name NAME, --project NAME", "Workspace to configure instead of the one inferred from cwd (--name is the same)"],
          ["--scope SCOPE", "Layer to remove it from: global, project or workspace (worktree is the same); scope_not_allowed when the key can't live there"],
          ["--json", "Print one action document (see docs/README.json.md) instead of text, which goes to stderr"]],
        examples: [
          ["workspace config unset dev.ready", "drop the readiness probe from the file `config set` would write"],
          ["workspace config unset --scope workspace dev.ready_timeout --name myapp.worktree-fix --json", "give a worktree back the project's wait, and read the outcome as JSON"],
          ["workspace config unset myapp dev.ready", "unset from any directory by naming the workspace first"],
          ["workspace config unset --scope global launch.headless", "let launch, start and doctor choose headless by themselves again"]
        ]
      },
      "list" => {
        usage: ["config list [--scope SCOPE] [--name WS] [--json] [WS] KEY"],
        summary: "Print the entries of a list key, one per line",
        about: [
          "Reads one layer's file, like `config get`, and prints each entry of a list key on its own line. List keys",
          "are the ones whose value is several entries: workflows.sources, library.sources, workflows.defaults.include,",
          "commands.test_files and start.copy_files. Any other key fails with not_a_list_key.",
          "",
          "With no --scope it reads the file `config add` would write. A key not set there prints a note on stderr (and",
          "what another layer sets, as `config get` does), nothing on stdout, and exits 0. Read-only.",
          "",
          "--json prints {key, entries, layer, scope, file}; entries is [] when the key is not set in that layer."
        ],
        options: [["--name NAME, --project NAME", "Workspace to read instead of the one inferred from cwd (--name is the same)"],
          ["--scope SCOPE", "Layer whose file to read: global, project or workspace (worktree is the same); scope_not_allowed when the key can't live there"],
          ["--json", "Print one JSON document instead of lines"]],
        examples: [
          ["workspace config list workflows.sources", "see which workflow sources this machine installs from"],
          ["workspace config list --scope global library.sources", "see the library sources in the global file"],
          ["workspace config list commands.test_files --json", "read a project's test-file globs in a script"]
        ]
      },
      "add" => {
        usage: ["config add [--scope SCOPE] [--name WS] [--json] [WS] KEY [--] VALUE..."],
        summary: "Add entries to a list key, keeping the ones it has",
        about: [
          "Writes for real. Adds each VALUE to the list the key holds in one layer's file (the one `config set` would",
          "write, unless --scope names another). The list is stored as a YAML array; entries already there stay, in",
          "order, and an entry already present is not added twice. When every VALUE is already present nothing is",
          "written (outcome noop in --json).",
          "",
          "Each VALUE is checked as `config set` checks it, and a bad one refuses the whole command before anything is",
          "written. A key that is not a list key fails with not_a_list_key. Like `set`, it rewrites the file, keeps a",
          ".workspace-backup-* copy and drops comments.",
          "",
          "--json prints one action document; each row's value is the list the layer holds afterwards."
        ],
        options: [["--name NAME, --project NAME", "Workspace to configure instead of the one inferred from cwd (--name is the same)"],
          ["--scope SCOPE", "Layer to write: global, project or workspace (worktree is the same); scope_not_allowed when the key can't live there"],
          ["--json", "Print one action document (see docs/README.json.md) instead of text, which goes to stderr"]],
        examples: [
          ["workspace config add workflows.sources ~/my-workflows", "install workflow definitions from one more directory"],
          ["workspace config add commands.test_files 'spec/**/*_spec.rb' 'test/**/*_test.rb'", "name two more test-file globs at once"],
          ["workspace config add --scope global library.sources owner/repo", "add a library source for the whole machine"]
        ]
      },
      "remove" => {
        usage: ["config remove [--scope SCOPE] [--name WS] [--json] [WS] KEY [--] VALUE..."],
        summary: "Remove entries from a list key",
        about: [
          "Writes for real. Removes each VALUE from the list the key holds in one layer's file (the one `config set`",
          "would write, unless --scope names another). An entry matches by its exact text. A VALUE that is not in the",
          "list fails with config_entry_not_found and nothing is written; `config list KEY` shows what is there.",
          "Removing the last entry unsets the key in that layer, as `config unset` does.",
          "",
          "Removing a source renumbers the later `source:N` positions; run `workspace self-update` to install again.",
          "Like `set`, it rewrites the file, keeps a .workspace-backup-* copy and drops comments.",
          "",
          "--json prints one action document; each row's value is the list the layer holds afterwards."
        ],
        options: [["--name NAME, --project NAME", "Workspace to configure instead of the one inferred from cwd (--name is the same)"],
          ["--scope SCOPE", "Layer to write: global, project or workspace (worktree is the same); scope_not_allowed when the key can't live there"],
          ["--json", "Print one action document (see docs/README.json.md) instead of text, which goes to stderr"]],
        examples: [
          ["workspace config remove workflows.sources ~/my-workflows", "stop installing workflow definitions from a directory"],
          ["workspace config remove commands.test_files 'test/**/*_test.rb'", "drop one test-file glob and keep the rest"],
          ["workspace config remove --scope global library.sources owner/repo", "stop installing a library source"]
        ]
      },
      "edit" => {
        usage: ["config edit [--scope SCOPE] [--name WS] [--json] [WS]"],
        summary: "Open one layer's config file in your editor",
        about: [
          "Opens one layer's config file in $VISUAL or $EDITOR (run without a shell, so the command is split into",
          "words and the path is passed as its last argument). A file that doesn't exist yet is created first with a",
          "comment header. With no --scope the workspace's own file is opened (the project's file in a main",
          "checkout). The workspace is WS or --name, else the one cwd is in; outside any workspace only --scope",
          "global works (not_in_workspace otherwise).",
          "",
          "Unlike `config set`, editing by hand keeps comments, but nothing checks the keys or values; run",
          "`workspace config validate` afterwards.",
          "",
          "An editor path containing spaces must be quoted in $EDITOR. With no $VISUAL or $EDITOR set (or blank),",
          "under --no-input, or when stdin or stdout is not a terminal, the path is printed, nothing is opened and",
          "the exit is 0. With --json nothing is opened either: one action document gives the path. Every form,",
          "--json and the printed path included, first creates a missing file (`created: true` in the JSON)."
        ],
        options: [["--name NAME, --project NAME", "Workspace to edit instead of the one inferred from cwd (--name is the same)"],
          ["--scope SCOPE", "File to edit: global, project or workspace (worktree is the same)"],
          ["--json", "Print one action document (see docs/README.json.md); open no editor"]],
        examples: [
          ["workspace config edit", "hand-edit the workspace's own config file, keeping its comments"],
          ["workspace config edit --scope global", "hand-edit the machine-wide file, for hooks or layouts that `config set` cannot write"],
          ["workspace config edit --scope project --name myapp.worktree-fix --json", "get the path of a worktree's project file as JSON, for a script (no editor opens; a missing file is created)"],
          ["workspace config edit myapp.worktree-fix", "edit another workspace's file by naming it first"],
          ["EDITOR=cat workspace config edit --scope global", "on a terminal, show the global file with cat instead of opening an editor (VISUAL wins if set; off a terminal only the path prints)"]
        ]
      },
      "keys" => {
        usage: ["config keys [QUERY] [--settable] [--json]"],
        summary: "Describe the config keys",
        about: [
          "Describes the config keys: type, default, the layers that may hold each, whether `config set` accepts it,",
          "when a change applies, and example values. Reads no config file and prints no stored value (see",
          "`workspace config` for those).",
          "",
          "With no QUERY, lists every key on one line. A QUERY equal to a key name prints that key in full. Any",
          "other QUERY keeps the keys whose name or description text contains it as a substring, ignoring case;",
          "with no match it fails with unknown_config_key."
        ],
        options: [["--settable", "Only the keys `config set` accepts"],
          ["--json", "Print one document with a `keys` array (see docs/README.config.md)"]],
        examples: [
          ["workspace config keys", "list every key, one line each"],
          ["workspace config keys timeout", "find the keys whose name or description mentions timeout"],
          ["workspace config keys dev.up", "read one key in full, with example values"],
          ["workspace config keys --settable --json", "list the keys `config set` accepts as JSON, for a script or completion"]
        ]
      },
      "validate" => {
        usage: ["config validate [--name WS] [--json]"],
        summary: "Check the config files a workspace reads",
        about: [
          "Read-only. Checks the config files a workspace reads (its own, its parent project's when it is a",
          "worktree, and the global one): YAML syntax, key types and values, and keys nothing reads. A file that",
          "can't be parsed is reported with its line and column rather than failing the command. Exits 0 when there",
          "are no errors, 1 otherwise; warnings and notes don't change the exit status."
        ],
        options: [["--name NAME, --project NAME", "Workspace to check instead of the one inferred from cwd"],
          ["--json", "Print one document with a `valid` flag and the problems (see docs/README.config.md)"]],
        examples: [
          ["workspace config validate", "check the workspace you are in after a hand edit; exits 1 when a file has an error"],
          ["workspace config validate --name myproject", "check another workspace's files from any directory"],
          ["workspace config validate --name myproject.worktree-PROJ-123 --json", "read the problems of a worktree, with line and column, as JSON"]
        ]
      }
    }.freeze

    # CONFIG_PAGES with the :verbs marker in the bare page's about replaced by the verb list.
    CONFIG = CONFIG_PAGES.merge(
      "show" => CONFIG_PAGES.fetch("show").merge(
        about: CONFIG_PAGES.fetch("show")[:about].flat_map { |line| (line == :verbs) ? overview_verbs(CONFIG_PAGES) : [line] }.freeze
      ).freeze
    ).freeze

    LAYOUT_NAME_OPT = ["--name WS", "The project, instead of the current directory's; then give only NAME. One argument is always the layout name"].freeze
    LAYOUT_OUTSIDE = "Outside a workspace it is a usage error unless you give --name or PROJECT NAME.".freeze

    LAYOUT = {
      "save" => {
        usage: ["layout save [--name WS] [NAME]", "layout save PROJECT NAME"],
        summary: "Save the project's current tmux pane layout under NAME (default: 'default')",
        about: ["The project's tmux session must be running. A layout saved under an existing name is replaced.", LAYOUT_OUTSIDE],
        options: [LAYOUT_NAME_OPT],
        examples: [
          ["workspace layout save", "save the current directory's project as 'default'"],
          ["workspace layout save coding", "save the current directory's project as 'coding'"],
          ["workspace layout save --name myproject", "save a named project as 'default'"],
          ["workspace layout save myproject coding", "PROJECT NAME: save a named project as 'coding'"]
        ]
      },
      "restore" => {
        usage: ["layout restore [--name WS] [NAME]", "layout restore PROJECT NAME"],
        summary: "Apply a saved tmux pane layout to the project's running session (default NAME: 'default')",
        about: ["`workspace resize` saves the layout it found as '_before_resize'.", LAYOUT_OUTSIDE],
        options: [LAYOUT_NAME_OPT],
        examples: [
          ["workspace layout restore", "restore 'default' for the current directory's project"],
          ["workspace layout restore coding", "restore 'coding' for the current directory's project"],
          ["workspace layout restore --name myproject", "restore 'default' for a named project"],
          ["workspace layout restore --name myproject _before_resize", "undo the last resize"],
          ["workspace layout restore myproject coding", "PROJECT NAME: restore 'coding' for a named project"]
        ]
      },
      "list" => {
        usage: ["layout list [--name WS | PROJECT]"],
        summary: "List the names of the project's saved layouts",
        about: ["'_before_resize' is listed once a resize has run.", "Outside a workspace it is a usage error unless you give PROJECT or --name."],
        options: [["--name WS", "The project, instead of PROJECT or the current directory's"]],
        examples: [
          ["workspace layout list", "layouts saved for the current directory's project"],
          ["workspace layout list myproject", "layouts saved for a named project"],
          ["workspace layout list --name myproject", "the same, named with --name"]
        ]
      }
    }.freeze

    ASK_WS = "WS is a workspace name; without it (or --name) the workspace of the current directory is used.".freeze
    ASK_JSON = ["--json", "Print the documented JSON document instead of a message"].freeze

    ASK = {
      "list" => {
        usage: ["ask list [WS] [--all] [--json]"],
        summary: "Show the open questions of a workspace",
        about: [ASK_WS, "Without --all only open questions are shown; a workspace with none prints a line saying so."],
        options: [NAME_OPT, ["--all", "Also list answered and withdrawn questions, with their status"], ASK_JSON],
        examples: [
          ["workspace ask list", "open questions of the workspace of the current directory"],
          ["workspace ask list myapp", "another workspace's open questions"],
          ["workspace ask list --all", "answered and withdrawn questions too, with a STATUS column"],
          ["workspace ask list --json", "one JSON document, for a script"]
        ]
      },
      "answer" => {
        usage: ["ask answer [WS] ID \"ANSWER\" [--deliver] [--json]"],
        summary: "Answer an open question (alias: resolve)",
        about: [
          ASK_WS,
          "The answer is saved on the question, which then leaves the open list; a question already answered",
          "or withdrawn is refused (exit 1). End options with -- to give an answer that starts with a dash."
        ],
        options: [NAME_OPT,
          ["--deliver", "Also type the answer and Enter into the pane that asked (it must be a pane of this workspace's tmux session; the question must have been asked from tmux)"],
          ASK_JSON],
        examples: [
          ["workspace ask answer a1b2c3 \"Use postgres instead\"", "answer a question of this workspace"],
          ["workspace ask answer myapp a1b2c3 \"Use postgres instead\"", "answer a question of another workspace"],
          ["workspace ask answer --deliver a1b2c3 \"yes\"", "also type the answer into the pane that asked"],
          ["workspace ask answer a1b2c3 -- \"-1\"", "an answer that starts with a dash"],
          ["workspace ask answer a1b2c3 \"yes\" --json", "print the answered question as JSON"]
        ]
      },
      "deliver" => {
        usage: ["ask deliver [WS] ID [--pane PANE] [--json]"],
        summary: "Type an answered question's answer, then Enter, into its pane again",
        about: [
          ASK_WS,
          "The retry for when `ask answer --deliver` saved the answer but could not type it. Nothing is saved;",
          "the pane is typed into for real, so check it first: the answer goes in again even if the first try landed.",
          "A question that is still open or withdrawn has no answer to deliver (exit 1)."
        ],
        options: [NAME_OPT,
          ["--pane PANE", "Type into this pane (an id such as %19, or window.pane) of the workspace's own session instead of the pane that asked"],
          ASK_JSON],
        examples: [
          ["workspace ask deliver a1b2c3", "retype the answer into the pane that asked"],
          ["workspace ask deliver myapp a1b2c3", "the same for another workspace's question"],
          ["workspace ask deliver a1b2c3 --pane %19", "type it into another pane of the workspace's session"],
          ["workspace ask deliver a1b2c3 --json", "print the question and the pane typed into as JSON"]
        ]
      },
      "withdraw" => {
        usage: ["ask withdraw [WS] ID [--json]"],
        summary: "Close an open question nobody needs answered any more",
        about: [
          ASK_WS,
          "The question is marked withdrawn: it leaves `ask list` and the inbox and can't be answered. Only an",
          "open question can be withdrawn (exit 1 otherwise)."
        ],
        options: [NAME_OPT, ASK_JSON],
        examples: [
          ["workspace ask withdraw a1b2c3", "the asker no longer needs an answer"],
          ["workspace ask withdraw myapp a1b2c3", "withdraw a question of another workspace"],
          ["workspace ask withdraw a1b2c3 --json", "print the withdrawn question as JSON"]
        ]
      }
    }.freeze

    INBOX_SCOPE = [
      ["--name NAME", "The workspace NAME instead of the one detected from the current directory"],
      ["--project NAME", "The project NAME (or a path in it): the list its worktrees share"],
      ["--global", "The global list"]
    ].freeze
    INBOX_JSON = ["--json", "Print one JSON document (see docs/README.inbox.md) instead of text, which goes to stderr"].freeze
    INBOX_WRITES = "It changes the inbox for real.".freeze
    INBOX_LINKS = [
      ["--link-pane PANE", "A tmux pane the item is about"],
      ["--link-plan-task ID", "A plan task id"],
      ["--link-pr N", "A pull request number"],
      ["--link-run ID", "A workflow run id"]
    ].freeze

    INBOX = {
      "add" => {
        usage: ["inbox add TITLE [--type TYPE] [--body TEXT | --body-file PATH|-] [options] [--name WS | --project NAME | --global] [--json]",
          "inbox add --from-json PATH|- [--json]"],
        summary: "Add an item to the inbox",
        about: [
          "Adds a todo unless --type says otherwise, to the workspace of the current directory unless a scope",
          "flag picks another list; outside any workspace that fails with not_in_workspace. #{INBOX_WRITES}",
          "Titles and bodies are data, never run; one with a control character is refused.",
          "",
          "--from-json takes the whole item from one JSON object (64 KB at most) and nothing else but --json."
        ],
        options: INBOX_SCOPE + [
          ["--type TYPE", "todo (default), alert, note or review_request"],
          ["--body TEXT", "Longer text, up to 8192 characters"],
          ["--body-file PATH", "Read the body from PATH, or - for stdin (64 KB at most)"],
          ["--source-kind KIND", "jira, github_pr, github_check, session, agent, cli or user"],
          ["--source-ref REF", "A reference in that source (200 characters at most)"],
          ["--source-url URL", "An https:// URL"],
          ["--dedupe-key KEY", "Add once per key and scope: an open or snoozed item with it is updated, a resolved one is left alone"],
          ["--reopen", "With --dedupe-key, reopen a resolved item instead of leaving it"],
          ["--note REL", "A Markdown note that exists in the workspace's notes directory (needs a workspace scope)"],
          ["--expires WHEN", "A duration (2h) or an ISO 8601 time; after it the item counts as dismissed"],
          *INBOX_LINKS,
          ["--as-user", "Record the item as made by a person"],
          ["--from-json PATH", "Read the whole item from a JSON object in PATH, or - for stdin"],
          INBOX_JSON
        ],
        examples: [
          ["workspace inbox add \"Check the deploy\"", "a to-do on this workspace's list"],
          ["workspace inbox add \"CI failed\" --type alert --global", "an alert on the global list"],
          ["workspace inbox add \"Upgrade Rails\" --project api", "on a project's list, shared by its worktrees"],
          ["workspace inbox add \"Check the deploy\" --body \"Roll back if p95 stays above 2s\" --expires 2h", "with longer text, gone after two hours"],
          ["workspace inbox add \"CI failed\" --type alert --source-kind github_check --source-url https://github.com/org/api/actions/runs/1 --global", "record where it came from"],
          ["workspace inbox add \"Deploy notes ready\" --type note --note deploy.md", "point at a note that exists in the notes directory"],
          ["workspace inbox add \"Review the fix\" --link-pr 412 --link-pane %5", "tie it to a pull request and a pane"],
          ["workspace inbox add \"CI failed\" --dedupe-key github_check:org/api:rspec:9f3c2e1 --global", "add once; a repeat updates the open item"],
          ["workspace inbox add --from-json item.json", "take the whole item from a JSON file (- reads stdin)"],
          ["workspace inbox add \"Check the deploy\" --json", "read the new item's id in a script"]
        ]
      },
      "list" => {
        usage: ["inbox list [--state S[,S]] [--type TYPE] [--all] [--include-derived] [--name WS | --project NAME | --global] [--json]"],
        summary: "List the items of the inbox",
        about: [
          "Without a scope flag: the open items of this workspace, its project and the global list (outside a",
          "workspace, the global list). --all reads every scope that has items, or with --name that workspace, its",
          "project and the global list; --all with --project or --global is refused."
        ],
        options: INBOX_SCOPE + [
          ["--state S[,S]", "open (default), snoozed, done or dismissed; comma-separated"],
          ["--type TYPE", "Only items of this type"],
          ["--all", "Every scope that has items"],
          ["--include-derived", "Add what needs you now, worked out from workspace state and never stored: open questions, waiting agent panes, blocked or stalled plans, workflow gates, stuck locks"],
          ["--json", "Print one JSON document (see docs/README.inbox.md) instead of a table"]
        ],
        examples: [
          ["workspace inbox list", "open items of this workspace, its project and the global list"],
          ["workspace inbox list --state open,snoozed", "snoozed items too"],
          ["workspace inbox list --state done", "items already done"],
          ["workspace inbox list --type alert", "only alerts"],
          ["workspace inbox list --all", "every scope that has items"],
          ["workspace inbox list --all --name api", "workspace api, its project and the global list"],
          ["workspace inbox list --project api", "one project's list alone"],
          ["workspace inbox list --include-derived", "plus what needs you now"],
          ["workspace inbox list --all --include-derived --json", "everything, as one JSON document"]
        ]
      },
      "show" => {
        usage: ["inbox show ID [--name WS | --project NAME | --global] [--json]"],
        summary: "Show one item, in any state",
        about: ["Without a scope flag every scope is searched; an id found in more than one is refused as ambiguous, so pass a scope flag."],
        options: INBOX_SCOPE + [["--json", "Print one JSON document (see docs/README.inbox.md) instead of text"]],
        examples: [
          ["workspace inbox show a1b2c3d4e5", "search every scope for the id"],
          ["workspace inbox show a1b2c3d4e5 --global", "look only in the global list"],
          ["workspace inbox show a1b2c3d4e5 --name api", "look only in workspace api"],
          ["workspace inbox show a1b2c3d4e5 --json", "one JSON document"]
        ]
      },
      "edit" => {
        usage: ["inbox edit ID [--title TEXT] [--body TEXT | --body-file PATH|-] [--expires WHEN | --no-expires] [--link-* VALUE] [--json]"],
        summary: "Change an item's title, body, expiry or links",
        about: [
          "Works on an item in any state and leaves its state as it is. Pass at least one change; values the item",
          "already holds are reported unchanged. An empty value clears a body or a link. #{INBOX_WRITES}"
        ],
        options: INBOX_SCOPE + [
          ["--title TEXT", "A new title"],
          ["--body TEXT", "A new body; an empty one clears it"],
          ["--body-file PATH", "Read the body from PATH, or - for stdin (64 KB at most)"],
          ["--expires WHEN", "A new expiry: a duration (2h) or an ISO 8601 time"],
          ["--no-expires", "Drop the expiry"],
          ["--link-pane PANE", "A tmux pane the item is about; an empty one clears it"],
          ["--link-plan-task ID", "A plan task id; an empty one clears it"],
          ["--link-pr N", "A pull request number; an empty one clears it"],
          ["--link-run ID", "A workflow run id; an empty one clears it"],
          INBOX_JSON
        ],
        examples: [
          ["workspace inbox edit a1b2c3d4e5 --title \"Check the deploy again\"", "rename an item"],
          ["workspace inbox edit a1b2c3d4e5 --body \"Roll back if p95 stays above 2s\"", "replace its body"],
          ["workspace inbox edit a1b2c3d4e5 --body \"\"", "clear the body"],
          ["workspace inbox edit a1b2c3d4e5 --body-file notes.txt --global", "take the body from a file, in the global list"],
          ["workspace inbox edit a1b2c3d4e5 --expires 2h", "expire it in two hours"],
          ["workspace inbox edit a1b2c3d4e5 --no-expires", "keep it until someone resolves it"],
          ["workspace inbox edit a1b2c3d4e5 --link-pr 412", "tie it to a pull request"],
          ["workspace inbox edit a1b2c3d4e5 --link-pr \"\"", "clear that link"],
          ["workspace inbox edit a1b2c3d4e5 --title \"Done soon\" --json", "read the result in a script"]
        ]
      },
      "done" => {
        usage: ["inbox done ID... [--name WS | --project NAME | --global] [--json]", "inbox done --dedupe-key KEY [--name WS | --project NAME | --global] [--json]"],
        summary: "Mark items done",
        about: [
          "One already done is reported unchanged. Each id is searched in every scope unless a scope flag is given;",
          "exits 0 when every id worked, 3 when some failed, 1 when all did. #{INBOX_WRITES}"
        ],
        options: INBOX_SCOPE + [
          ["--dedupe-key KEY", "Resolve the item holding KEY in the scope (the one `add` uses) instead of ids; none is unchanged"],
          INBOX_JSON
        ],
        examples: [
          ["workspace inbox done a1b2c3d4e5", "mark one item done"],
          ["workspace inbox done a1b2c3d4e5 f6a7b8c9d0", "mark several done"],
          ["workspace inbox done a1b2c3d4e5 --name api", "look for the id only in workspace api"],
          ["workspace inbox done --dedupe-key github_check:org/api:rspec:9f3c2e1 --global", "clear the alert a poster added with that key"],
          ["workspace inbox done a1b2c3d4e5 --json", "check in a script which ids worked"]
        ]
      },
      "dismiss" => {
        usage: ["inbox dismiss ID... [--name WS | --project NAME | --global] [--json]", "inbox dismiss --dedupe-key KEY [--name WS | --project NAME | --global] [--json]"],
        summary: "Mark items dismissed (nobody will act on them)",
        about: [
          "One already dismissed is reported unchanged. Each id is searched in every scope unless a scope flag is",
          "given; exits 0 when every id worked, 3 when some failed, 1 when all did. #{INBOX_WRITES}"
        ],
        options: INBOX_SCOPE + [
          ["--dedupe-key KEY", "Resolve the item holding KEY in the scope (the one `add` uses) instead of ids; none is unchanged"],
          INBOX_JSON
        ],
        examples: [
          ["workspace inbox dismiss a1b2c3d4e5", "dismiss one item"],
          ["workspace inbox dismiss a1b2c3d4e5 f6a7b8c9d0", "dismiss several"],
          ["workspace inbox dismiss a1b2c3d4e5 --global", "look for the id only in the global list"],
          ["workspace inbox dismiss --dedupe-key github_check:org/api:rspec:9f3c2e1 --global", "dismiss the alert added with that key"],
          ["workspace inbox dismiss a1b2c3d4e5 --json", "check in a script which ids worked"]
        ]
      },
      "reopen" => {
        usage: ["inbox reopen ID... [--name WS | --project NAME | --global] [--json]"],
        summary: "Move done, dismissed or snoozed items back to open",
        about: [
          "An item already open is reported unchanged. Each id is searched in every scope unless a scope flag is",
          "given; exits 0 when every id worked, 3 when some failed, 1 when all did. #{INBOX_WRITES}"
        ],
        options: INBOX_SCOPE + [INBOX_JSON],
        examples: [
          ["workspace inbox reopen a1b2c3d4e5", "reopen one item"],
          ["workspace inbox reopen a1b2c3d4e5 f6a7b8c9d0", "reopen several"],
          ["workspace inbox reopen a1b2c3d4e5 --name api", "look for the id only in workspace api"],
          ["workspace inbox reopen a1b2c3d4e5 --json", "check in a script which ids worked"]
        ]
      },
      "snooze" => {
        usage: ["inbox snooze ID... (--until ISO | --for DURATION) [--name WS | --project NAME | --global] [--json]"],
        summary: "Hide open items until a time",
        about: [
          "They read open again after it. A done or dismissed item is refused (reopen it first). A derived id (from",
          "`inbox list --include-derived`) is hidden until then, or until it changes; without a scope flag every",
          "workspace and project is read to find it. #{INBOX_WRITES}"
        ],
        options: INBOX_SCOPE + [
          ["--until ISO", "Wake at this ISO 8601 time; it must be in the future"],
          ["--for DURATION", "Wake after this long from now (30m, 2h)"],
          INBOX_JSON
        ],
        examples: [
          ["workspace inbox snooze a1b2c3d4e5 --for 2h", "hide an item for two hours"],
          ["workspace inbox snooze a1b2c3d4e5 f6a7b8c9d0 --for 30m", "hide several"],
          ["workspace inbox snooze a1b2c3d4e5 --until 2099-01-01T09:00:00Z", "wake at a set time (it must be in the future)"],
          ["workspace inbox snooze 'pane:waiting:api.fix:%5' --for 1h", "hide a derived row until then or until it changes"],
          ["workspace inbox snooze a1b2c3d4e5 --for 2h --json", "check in a script which ids worked"]
        ]
      },
      "ack" => {
        usage: ["inbox ack DERIVED_ID... [--name WS | --project NAME | --global] [--json]"],
        summary: "Hide derived rows until they change",
        about: [
          "Derived rows are the ones `inbox list --include-derived` adds; take their ids from there. An acked row",
          "shows again when it changes (a new wait, plan state or lock holder) or after 30 days. A question is",
          "answered, not acked. Without a scope flag every workspace and project is read to find the row.",
          INBOX_WRITES
        ],
        options: INBOX_SCOPE + [INBOX_JSON],
        examples: [
          ["workspace inbox ack plan:blocked:api.fix", "hide one derived row"],
          ["workspace inbox ack plan:blocked:api.fix 'pane:waiting:api.fix:%5'", "hide several"],
          ["workspace inbox ack plan:blocked:api.fix --name api", "read only workspace api to find the row"],
          ["workspace inbox ack plan:blocked:api.fix --json", "check in a script which rows were hidden"]
        ]
      }
    }.freeze

    AGENT_RUN_NAME_OPT = NAME_OPT
    AGENT_RUN_SENDS = "Prints the message, sends it to the workspace's agent daemon and prints the reply. Without --dry-run the message is really sent; with no daemon running it exits 1 with an error.".freeze
    AGENT_RUN_PANE_NOTE = "The pane is a pane id (%19) or window.pane (0.1) of the workspace's own tmux session.".freeze

    AGENT_RUN = {
      "command" => {
        usage: ["agent-run command [--name NAME] [--work-item REF] [--body TEXT] [--dry-run]"],
        summary: "Send a \"command\" message that delivers work to the first pipeline stage",
        about: [AGENT_RUN_SENDS, "A --body that parses as JSON is compacted to one line first.",
          "A reply with ok:false (not_delivered, for one) still exits 0: a script must read the reply."],
        options: [AGENT_RUN_NAME_OPT,
          ["--work-item REF", "Work item reference, e.g. WC-42 (default: a random UUID)"],
          ["--body TEXT", "Text to type into the first pipeline pane (default: \"Begin work.\")"],
          ["--dry-run", "Print the message without sending it"]],
        examples: [
          ["workspace agent-run command --body \"Add OAuth support\"", "send a task to the current directory's workspace, under a generated work item"],
          ["workspace agent-run command --work-item WC-42 --body \"Add OAuth support\"", "send it under a work item reference you choose"],
          ["workspace agent-run command --name myapp --work-item WC-42 --body \"Add OAuth support\" --dry-run", "see the message for a named workspace and send nothing"],
          ["workspace agent-run command --name myapp", "send the default body, \"Begin work.\", from any directory"]
        ]
      },
      "inject" => {
        usage: ["agent-run inject [--name NAME] --work-item REF --body TEXT [--interrupt] [--dry-run]"],
        summary: "Send an \"inject\" message that steers a running work item",
        about: [AGENT_RUN_SENDS, "A --body that parses as JSON is compacted to one line first.",
          "Without --interrupt the text is held for the next stage (the reply is ok:true with queued_for_pane);",
          "it is not typed now. A reply with ok:false (no_active_pipeline, no_next_stage, stale_token) still",
          "exits 0: a script must read the reply."],
        options: [AGENT_RUN_NAME_OPT,
          ["--work-item REF", "Work item reference (required)"],
          ["--body TEXT", "Text to inject into the pane (required)"],
          ["--interrupt", "Interrupt the running stage first (sends Ctrl-C)"],
          ["--dry-run", "Print the message without sending it"]],
        examples: [
          ["workspace agent-run inject --work-item WC-42 --body \"Use Postgres, not SQLite\"", "queue a steer for the next stage of a work item in the current directory's workspace"],
          ["workspace agent-run inject --work-item WC-42 --body \"Stop and pivot to the auth approach\" --interrupt", "stop the running stage first, then redirect"],
          ["workspace agent-run inject --name myapp --work-item WC-42 --body \"Use Postgres, not SQLite\" --dry-run", "see the message for a named workspace and send nothing"]
        ]
      },
      "restart" => {
        usage: ["agent-run restart --pane PANE --prompt TEXT [--name NAME] [--force] [--wait] [--timeout DURATION] [--json]"],
        summary: "Clear the coding agent in one pane and give it a fresh prompt",
        about: [
          "This restarts the pane for real. The agent daemon first waits up to 120s (fixed, not bounded by",
          "--timeout) for the pane to go quiet, types /clear, then waits until the new session's first",
          "status-line render confirms the clear, then types the prompt. --timeout only bounds that confirm",
          "step. A draft in a Claude pane's input box refuses it (pane_busy, reason input_not_empty; Claude's",
          "grey suggestion is not a draft), and so does a running turn (turn_started). A screen that keeps",
          "moving after the agent went idle is accepted once the turn is proven over for 5s, with a warning",
          "that background work may be lost. A sub-agent still running (seen by hooks) when /clear is typed",
          "gets its own warning; a background shell is not detected. Both are warnings only. Without --wait a",
          "refusal shows only in the daemon's log.",
          "",
          "This is the fresh-conversation variant: the conversation is cleared and the prompt starts it. The",
          "resume variant is `workspace ai restart`, which stops the agent and types its resume line instead,",
          "so the conversation picks up where it left off; each verb's help names the other.",
          "If the clear can't be confirmed, the prompt is not typed. An agent can run this on its own",
          "pane and end its turn: the daemon types from outside the pane. Only Claude panes are accepted",
          "(other agents fail with code unsupported_agent). Needs context readings, so `workspace statusline`",
          "must be installed as Claude's statusLine."
        ],
        options: [AGENT_RUN_NAME_OPT,
          ["--pane PANE", "Pane to restart: a pane id (%12), window.pane (0.1), session:window.pane, or a pane index in window 0 (required)"],
          ["--prompt TEXT", "Text typed once /clear is confirmed (required)"],
          ["--force", "Restart even when a pipeline stage is running on the pane"],
          ["--wait", "Wait for the restart to finish and report how it went"],
          ["--timeout DURATION", "Longest wait for context usage to drop after /clear (e.g. \"45s\", or seconds); default 30s, at most 600s"],
          ["--json", "Print the result as JSON; errors as {\"schema_version\":1,\"ok\":false,\"error\":...}"]],
        examples: [
          ["workspace agent-run restart --pane %18 --prompt \"Resume from HANDOFF.md\"", "restart pane %18 of the current directory's workspace; returns once the restart has started"],
          ["workspace agent-run restart --name myapp --pane 0.1 --prompt \"Read HANDOFF.md and follow it.\" --wait", "restart a named workspace's pane and wait for the outcome"],
          ["workspace agent-run restart --pane %18 --prompt \"Resume from HANDOFF.md\" --json", "the result as a JSON document, for a script"],
          ["workspace agent-run restart --pane %18 --prompt \"Resume from HANDOFF.md\" --wait --timeout 45s", "allow 45 seconds for context usage to drop after /clear"],
          ["workspace agent-run restart --pane %18 --prompt \"Start over from HANDOFF.md\" --force", "restart even though a pipeline stage is running on the pane"]
        ]
      },
      "send" => {
        usage: ["agent-run send --pane PANE (--body TEXT | --keys KEYS) [--name NAME] [--no-enter] [--when-idle] [--clear-first] [--interrupt] [--json]"],
        summary: "Type text or tmux keys into one pane of a workspace's tmux session",
        about: [
          "Goes straight through tmux (no agent daemon) unless --when-idle, --clear-first or --interrupt is given.",
          "The pane is always named: a pane id (%19, from `workspace sessions --json`) or window.pane (0.1). It is",
          "checked against the workspace's own tmux session first, so a wrong or stale pane is an error, never a",
          "different pane.",
          "",
          "  --body TEXT  pastes TEXT literally (no key names are interpreted), then presses Enter.",
          "  --keys KEYS  sends tmux key names, never text and never an implicit Enter: add Enter",
          "               yourself (\"Escape\", \"Up Up Enter\", \"C-c\", \"y\"). Anything that isn't a key",
          "               name is refused before the first key is sent.",
          "",
          "  --when-idle  hands --body to the workspace's agent daemon instead: typed now if the agent's",
          "               turn has ended, else queued and typed (paste, then Enter) when it ends, one",
          "               prompt per turn end, in order. Claude Code panes only; a pane waiting on a",
          "               person is refused (pane_waiting), and so is a 9th queued prompt (queue_full).",
          "  --clear-first  types the agent's clear (/clear) first and waits up to 15s for its hooks to report",
          "               the new conversation (SessionStart, source clear), then the text. Claude Code panes",
          "               with hooks only (else clear_unsupported). With --when-idle it waits for the turn to",
          "               end; without, a pane mid-turn, with a draft or with prompts queued is refused",
          "               (pane_busy). Not confirmed: nothing more",
          "               is typed (clear_unconfirmed, exit 75, details.clear_typed).",
          "  --interrupt  with --body, in one call: presses the agent's interrupt key (Escape), waits up to 15s",
          "               for its prompt to come back, then types the text. The agent daemon does all three",
          "               under its delivery lock, so no other writer types in between. Claude Code panes",
          "               only (unsupported_agent, no_interrupt_key); prompt not back in time: not_ready,",
          "               nothing typed. Not with --keys, --no-enter, --when-idle or --clear-first.",
          "",
          "Exit codes: 0 delivered (or, with --when-idle, queued); 1 not delivered (safe to resend), refused or",
          "  bad input, except --when-idle's connection_failed with details.maybe_delivered (check first);",
          "  2 text landed but wasn't confirmed submitted (check the pane before resending);",
          "  75 --clear-first typed the clear but it wasn't confirmed, so the text wasn't typed (check, then retry)."
        ],
        options: [AGENT_RUN_NAME_OPT,
          ["--pane PANE", "Pane id (%19) or window.pane (0.1)  (required)"],
          ["--body TEXT", "Literal text to paste, then Enter"],
          ["--keys KEYS", "Space-separated tmux key names"],
          ["--no-enter", "With --body, paste the text without pressing Enter"],
          ["--when-idle", "With --body, type it once the agent's turn ends (queued by the agent daemon)"],
          ["--clear-first", "With --body, clear the conversation and confirm it before typing (agent daemon)"],
          ["--interrupt", "With --body, interrupt the agent, wait for its prompt, then type (agent daemon)"],
          ["--json", "Print the result as JSON; errors as {\"schema_version\":1,\"ok\":false,\"error\":...}"]],
        examples: [
          ["workspace agent-run send --pane %19 --body \"yes\"", "answer pane %19 of the current directory's workspace and press Enter"],
          ["workspace agent-run send --pane 0.1 --keys \"Up Enter\"", "press keys, not text: Up, then Enter"],
          ["workspace agent-run send --name api --pane %19 --keys Escape --json", "interrupt a named workspace's pane; the result as JSON"],
          ["workspace agent-run send --pane %19 --body \"Fix the typo in\" --no-enter", "leave a draft in the pane without submitting it"],
          ["workspace agent-run send --name api --pane %19 --body \"Now run the specs\" --when-idle --json", "queue the prompt for when the agent's turn ends"],
          ["workspace agent-run send --name api --pane %19 --body \"Start on the docs\" --when-idle --clear-first --json", "queue it, and start from a cleared conversation"],
          ["workspace agent-run send --name api --pane %19 --body \"Stop; do this instead\" --interrupt --json", "interrupt a working agent and redirect it in one call"]
        ]
      },
      "queue" => {
        usage: ["agent-run queue list [--name NAME] [--pane PANE] [--json]", "agent-run queue cancel --id ID [--name NAME] [--json]"],
        summary: "List or cancel the prompts `agent-run send --when-idle` has queued, and see why each waits",
        about: [
          "Both read the queue file directly, so they work with no agent daemon running.",
          "",
          "list    One row per queued prompt: pane_id, position (from 1, within the pane), state",
          "        (queued or delivering), queued_at, clear_first, a 200-character preview and the",
          "        full length, and waiting_reason, waiting_message and waiting_since (null unless the",
          "        pane refused the text at its last try, e.g. input_not_empty for a draft). Rows come",
          "        grouped by pane, the pane with the oldest entry first.",
          "cancel  Removes a queued prompt and answers its full text. See `queue cancel --help`."
        ],
        options: [],
        examples: [
          ["workspace agent-run queue list", "what is queued in the current directory's workspace"],
          ["workspace agent-run queue list --name api --pane %19 --json", "one pane of a named workspace, for a script"],
          ["workspace agent-run queue cancel --id 3f9a2c41d07b5e88", "take a queued prompt back"]
        ]
      },
      "queue list" => {
        usage: ["agent-run queue list [--name NAME] [--pane PANE] [--json]"],
        summary: "List the prompts `agent-run send --when-idle` has queued, per pane",
        about: [
          "Reads the queue file directly, so it works with no agent daemon running. One row per queued",
          "prompt: pane_id, position (from 1, within the pane), state (queued or delivering), queued_at,",
          "clear_first, a 200-character preview and the full length, and waiting_reason, waiting_message and",
          "waiting_since (null unless the pane refused the text at its last try, e.g. input_not_empty for a",
          "draft). Rows come grouped by pane, the pane with the oldest entry first. --pane takes a pane id (%19, matched as given, no tmux call) or window.pane",
          "(0.1, looked up in the workspace's tmux session). Writes nothing."
        ],
        hidden: true,
        options: [AGENT_RUN_NAME_OPT,
          ["--pane PANE", "Only this pane: a pane id (%19) or window.pane (0.1)"],
          ["--json", "Print {\"entries\":[...]} as JSON; errors as {\"schema_version\":1,\"ok\":false,\"error\":...}"]],
        examples: [
          ["workspace agent-run queue list", "what is queued in the current directory's workspace"],
          ["workspace agent-run queue list --name api --pane %19", "only one pane of a named workspace"],
          ["workspace agent-run queue list --name api --json", "every queued prompt of a named workspace, for a script"]
        ]
      },
      "queue cancel" => {
        usage: ["agent-run queue cancel --id ID [--name NAME] [--json]"],
        summary: "Take a queued prompt back and print its text",
        about: [
          "Removes the prompt from the queue file for real, with no agent daemon needed, and records a",
          "prompt_dequeued event. A prompt the daemon has claimed but not started to paste is stopped before",
          "anything is typed. One already being typed, already typed, or unknown is refused as unknown_id",
          "(details.state \"delivering\" when it is being typed). The id is the one `send --when-idle` answered,",
          "or `queue list` shows. Without --name every workspace's queue is searched."
        ],
        hidden: true,
        options: [["--id ID", "The id `send --when-idle` answered  (required)"],
          name_opt("Workspace name (default: look through every workspace's queue)"),
          ["--json", "Print {\"cancelled\":true,\"id\",\"pane_id\",\"text\"} as JSON; errors as {\"schema_version\":1,\"ok\":false,\"error\":...}"]],
        examples: [
          ["workspace agent-run queue cancel --id 3f9a2c41d07b5e88", "take a prompt back, whichever workspace queued it"],
          ["workspace agent-run queue cancel --id 3f9a2c41d07b5e88 --name api", "look only in one workspace's queue"],
          ["workspace agent-run queue cancel --id 3f9a2c41d07b5e88 --json", "the cancelled prompt's text as JSON, for a script"]
        ]
      },
      "examples" => {
        usage: ["agent-run examples"],
        summary: "Print all stock example messages without sending anything",
        about: ["Each example shows the command to run and the JSONL it sends, for the workspace of the current",
          "directory (or \"workspace\" outside one). Takes no options; nothing is sent."],
        options: [],
        examples: [
          ["workspace agent-run examples", "print every stock message"],
          ["workspace agent-run examples | less", "page through them"],
          ["workspace agent-run examples | grep 'Run it:'", "list only the commands to copy"]
        ]
      }
    }.freeze

    AI_NAME_OPT = name_opt("The workspace (default: the current directory's)").freeze

    AI = {
      "list" => {
        usage: ["ai list [--name NAME] [--pane PANE] [--json]"],
        summary: "Show every AI pane of a workspace, and the command that would restart each",
        about: [
          "One row per pane that runs a coding agent: its kind, state and the exact line `ai restart` would type to",
          "resume its conversation (`--resume <session-id>` when the daemon's snapshot knows one, else the continue",
          "form). The agents of raw tmux sessions no workspace's daemon owns come last, read-only and marked not",
          "restartable: with no daemon there are no claims, no hook events and no confirmation, which is exactly the",
          "fragility a managed restart exists to avoid.",
          "",
          "`ai status` shows the same rows under the other name."
        ],
        options: [AI_NAME_OPT,
          ["--pane PANE", "Only this pane: a pane id (%19) or window.pane (0.1)"],
          ["--json", "Print the rows as an action document (see docs/README.json.md); errors as {\"schema_version\":1,\"ok\":false,\"error\":...}"]],
        examples: [
          ["workspace ai list", "every pane of the current directory's workspace that runs an agent"],
          ["workspace ai list --pane %19", "one pane's row"],
          ["workspace ai list --json", "the rows as JSON, for a script"]
        ]
      },
      "status" => {
        usage: ["ai status [--name NAME] [--pane PANE] [--json]"],
        summary: "What each AI pane of a workspace is doing, and how it would restart",
        about: ["The same rows `ai list` shows, under the name that reads better in a sentence."],
        options: [AI_NAME_OPT,
          ["--pane PANE", "Only this pane: a pane id (%19) or window.pane (0.1)"],
          ["--json", "Print the rows as an action document (see docs/README.json.md)"]],
        examples: [
          ["workspace ai status", "every pane of the current directory's workspace that runs an agent"],
          ["workspace ai status myapp", "a named workspace's panes"],
          ["workspace ai status --pane %19", "one pane: its kind, state and the exact resume line"],
          ["workspace ai status --json", "the rows as JSON, for a script"]
        ]
      },
      "restart" => {
        usage: ["ai restart [--pane PANE] [--name NAME] [--force] [--resume ID] [--wait] [--timeout DURATION] [--json]"],
        summary: "Stop a pane's coding agent and relaunch it so the conversation resumes where it left off",
        about: [
          "The managed, monitored restart: the agent daemon checks the pane, stops the agent (SIGINT, only when a",
          "shell wrapper above it makes the stop safe), waits for the shell, then types the kind's resume line —",
          "claude: `--resume <session-id>` from the daemon's snapshot, else `--continue`; codex: `resume <session-id>`,",
          "else `resume --last` — and waits for the new agent to be ready and its SessionStart hook to arrive. No",
          "prompt is typed; the conversation picks up where it left off.",
          "",
          "The fresh-conversation variant is `agent-run restart`, which types /clear and a prompt instead; each verb's",
          "help names the other.",
          "",
          "Refusals, before anything is stopped: the pane waits on a person (pane_waiting, never overridden), holds an",
          "unsubmitted draft (pane_has_draft) or is mid-turn (pane_busy) — the last two yield to --force. Codex has no",
          "draft check (unsupported_agent on the row, a warning: the restart goes on). If the stop succeeded but the",
          "relaunch did not take (relaunch_failed), the message shows the line to type by hand.",
          "",
          "Without --pane the first restartable pane in the snapshot's own order is taken. Without --wait a failure",
          "shows only in the daemon's log. A claude pane's carried flags (e.g. --dangerously-skip-permissions) are read",
          "from its process; codex carries none in this version."
        ],
        options: [AI_NAME_OPT,
          ["--pane PANE", "Pane to restart: a pane id (%12) or window.pane (0.1) (default: the first restartable pane)"],
          ["--force", "Discard an unsubmitted draft or stop a mid-turn agent"],
          ["--resume ID", "Resume this session id instead of the snapshot's"],
          ["--wait", "Wait for the restart to finish and report how it went"],
          ["--timeout DURATION", "Longest wait for the relaunched agent (e.g. \"45s\", or seconds); default 60s, at most 600s"],
          ["--json", "Print the result as an action document; errors as {\"schema_version\":1,\"ok\":false,\"error\":...}"]],
        examples: [
          ["workspace ai restart", "restart the first restartable pane of the current directory's workspace, resuming its conversation"],
          ["workspace ai restart --pane %19 --wait", "restart one pane and wait for the outcome"],
          ["workspace ai restart --force", "stop the agent even though it is mid-turn or holds a draft"],
          ["workspace ai restart --resume 123e4567-… --json", "resume a named session, for a script"]
        ]
      },
      "monitor" => {
        usage: ["ai monitor [--name NAME] [--main-pane PANE] [--dry-run]"],
        summary: "Run in a second pane: start a monitor agent that keeps the main agent pane moving",
        about: [
          "Run this inside a tmux pane (it reads $TMUX_PANE). It binds that pane to the built-in `ai-monitor` pack, so",
          "a restart or /clear hands the pack back, then replaces itself with the workspace's default coding agent,",
          "started on the pack. The start prompt tells the agent to keep a schedule of five minutes or less running",
          "that re-reads the pack, so the monitor wakes, reads the main pane and nudges it when it has sat idle or",
          "finished a turn. It never types into a pane bound to a workflow run.",
          "",
          "A template opts in with `{{MONITOR_COMMAND}}` (it renders `workspace ai monitor`). The monitor pane must come",
          "after the main agent pane (`{{AGENT_COMMAND}}`) in the template, since the first agent pane is taken as the",
          "main one; it may sit in the same window or a second window.",
          "",
          "Errors: monitor_no_pane ($TMUX_PANE is not set; nothing was started) and pane_bound_to_run (a going",
          "workflow run owns this pane; nothing was bound or started). If the binding fails the",
          "monitor still starts, with a warning. There is no --json: a successful run replaces the process."
        ],
        options: [AI_NAME_OPT,
          ["--main-pane PANE", "The main agent pane (%12), named in the start prompt (default: the monitor finds it each tick)"],
          ["--dry-run", "Print the agent command line and exit; binds nothing and starts nothing"]],
        examples: [
          ["workspace ai monitor", "bind this pane and start the monitor agent here"],
          ["workspace ai monitor --dry-run", "print the command that would start, without binding or starting"],
          ["workspace ai monitor --main-pane %12", "pin the main pane instead of letting the monitor find it"]
        ]
      }
    }.freeze

    HANDOFF_NAME = name_opt("The workspace, as an option (same as the positional NAME; default: the current directory's)")
    HANDOFF_PANE = ["--pane PANE", "tmux pane id ('%19'; \"$TMUX_PANE\" inside the pane), window.pane (1.0), or a pane index in window 0; " \
      "must be a pane of NAME's own tmux session (default: the calling pane when it is a Claude Code or Codex pane of the workspace, " \
      "else the first Claude Code pane, else the first Codex pane; `workspace sessions NAME` lists panes)"].freeze
    HANDOFF_PROMPT = ["--handoff-prompt TEXT", "Prompt sent verbatim instead of a doc (not with --handoff-doc)"].freeze
    HANDOFF_DEFAULT_DOC = [
      "With neither --handoff-doc nor --handoff-prompt, the doc is the workspace's plan (IMPLEMENTATION_PLAN.md) when its notes",
      "directory has one, else HANDOFF.md there. Needs the workspace's agent daemon (`workspace agentd --ensure`)."
    ].freeze

    HANDOFF = {
      "check" => {
        usage: ["handoff check [NAME] [--name WS] [--pane PANE] [--threshold PCT] [--context-pct N] [--handoff-doc PATH | --handoff-prompt TEXT] [--json]"],
        summary: "Tell a coding agent to save its state once its context usage crosses a threshold",
        about: [
          "Reads one Claude Code or Codex pane's context usage from the agent daemon. Under the threshold it prints the usage and",
          "does nothing. At or over it, it types a save-state prompt into that pane for real: the agent writes the doc, then runs",
          "`workspace handoff new` on itself, which clears its conversation and resumes from the doc.",
          "",
          "NAME defaults to the workspace detected from the current directory.",
          *HANDOFF_DEFAULT_DOC,
          "When the notes directory can't be worked out, the agent picks a path; when it is over the threshold, check makes the",
          "notes directory first.",
          "",
          "A Claude Code pane in hook mode is then watched by its agent daemon: if the agent goes quiet without running",
          "`handoff new`, a follow-up prompt is typed (handoff.followup_interval, handoff.followup_max and",
          "handoff.followup_prompt tune or turn that off). A prompt of your own, a /clear or a paused plan ends the",
          "watch. No watch starts (the result says `watching: false` and why) when the follow-ups are turned off, for a",
          "pane bound to a run or review, when the prompt text is too long, or when the daemon is old or does not",
          "answer; the save-state prompt is sent anyway. See docs/README.handoff.md.",
          "",
          "A pane a going workflow run owns is never typed into: the result is status bound_to_run (code pane_bound_to_run) and",
          "nothing is sent, whatever the usage.",
          "",
          "Exit codes: 0 under the threshold or the pane is bound to a going run (nothing was sent), 1 at or over it (a save-state",
          "prompt was sent) or when the run was refused or failed, 2 when context usage can't be determined (nothing was sent)."
        ],
        options: [HANDOFF_NAME, HANDOFF_PANE,
          ["--threshold PCT", "Context usage percent that triggers a handoff, 1-100 (default: handoff.threshold, or 11)"],
          ["--context-pct N", "Skip detection and use this value (0-100); the pane list is still read from the daemon, and the prompt is sent for real when N is at or over the threshold"],
          ["--handoff-doc PATH", "Doc the agent updates and resumes from (default: the plan, else HANDOFF.md, in the notes directory); a relative PATH is relative to the current directory, not the notes directory"],
          HANDOFF_PROMPT,
          ["--json", "Print the result as JSON, with \"next\" (continue, handoff or unknown) and \"doc\""]],
        examples: [
          ["workspace handoff check", "this project's agent: a save-state prompt only if it is over the threshold"],
          ["workspace handoff check myapp --threshold 20", "a named workspace, handing off at 20% instead of the configured threshold"],
          ["workspace handoff check myapp --pane \"$TMUX_PANE\"", "the calling pane -- what an agent checking itself gets by default"],
          ["workspace handoff check myapp --handoff-doc \"$(workspace notes dir --name myapp)/HANDOFF.md\"", "name the doc the agent saves its state in"],
          ["workspace handoff check myapp --handoff-prompt \"Continue with the failing specs\"", "resume with this text instead of a doc"],
          ["workspace handoff check myapp --context-pct 5", "use a reading of 5%: under the default threshold, so nothing is sent and it exits 0"],
          ["workspace handoff check myapp --json", "for a script: read \"next\", or the exit code (0, 1 or 2)"]
        ]
      },
      "new" => {
        usage: ["handoff new [NAME] [--name WS] [--pane PANE] [--handoff-doc PATH | --handoff-prompt TEXT] [--wait] [--json]"],
        summary: "Clear a coding agent's conversation and resume it from a doc",
        about: [
          "Clears one Claude Code or Codex pane's conversation and types the resume prompt, the same flow as",
          "`workspace agent-run restart`. It returns once the restart has started; --wait waits for it to finish.",
          "Any conversation not saved in the doc is lost. If /clear is typed but no new conversation shows within 30s,",
          "it stops with clear_not_confirmed and types no resume prompt.",
          "",
          "Without --pane it prefers the calling pane when it is a Claude Code or Codex pane of the workspace, else the first",
          "Claude Code pane the daemon lists, else the first Codex pane, which may not be yours: to restart a different pane,",
          "pass --pane.",
          "",
          "Exit codes: 0 the restart started (with --wait, finished), 1 refused or failed (a pane a going workflow run owns is",
          "refused with pane_bound_to_run, nothing restarted). Without --wait, 0 does not mean the",
          "restart worked: a later failure shows only in the agent daemon's log (`workspace daemon log`).",
          "",
          "NAME defaults to the workspace detected from the current directory.",
          *HANDOFF_DEFAULT_DOC,
          "The pane is also bound to the implementation-plan play when the plan is the doc. When the notes directory can't be",
          "worked out, it fails with notes_dir_unresolved: pass --handoff-doc then."
        ],
        options: [HANDOFF_NAME, HANDOFF_PANE,
          ["--handoff-doc PATH", "Doc the agent reads and resumes from (default: the plan, else HANDOFF.md, in the notes directory); a relative PATH is relative to the current directory, not the notes directory, and is passed to the agent as written"],
          HANDOFF_PROMPT,
          ["--wait", "Wait for the restart to finish and report how it went (don't use this from the agent being restarted); without it a refusal (a draft in the input box: pane_busy, input_not_empty) shows only in the daemon's log"],
          ["--json", "Print the result as JSON"]],
        examples: [
          ["workspace handoff new", "restart this project's coding agent in a fresh conversation (it loses the current one, so save its state first); it picks your pane when you run it from a Claude Code or Codex pane, else the first Claude Code pane, else Codex"],
          ["workspace handoff new myapp --pane \"$TMUX_PANE\"", "an agent restarting its own pane"],
          ["workspace handoff new myapp --pane 0.1 --handoff-doc /tmp/myapp-handoff.md", "one pane as window.pane, resuming from this doc"],
          ["workspace handoff new myapp --handoff-prompt \"Continue with the failing specs\"", "resume with this text instead of a doc"],
          ["workspace handoff new myapp --wait", "from outside the pane: wait until the restart has finished"],
          ["workspace handoff new myapp --json", "for a script: the result as JSON"]
        ]
      }
    }.freeze

    LOCK_NAME_OPT = name_opt("Act on this workspace's repository instead of the one detected from the current directory")
    LOCK_JSON_ACTION = ["--json", "Print one action document (see docs/README.json.md) instead of text, which goes to stderr"].freeze
    LOCK_JSON_REPORT = ["--json", "Print the documented JSON (see docs/README.lock.md) instead of text"].freeze

    LOCK = {
      "acquire" => {
        usage: ["lock acquire NAME [--name WS] [--task TEXT] [--wait] [--poll DURATION] [--max-wait DURATION]"],
        summary: "Take a lock, or wait in line for it",
        about: [
          "Takes lock NAME for the calling coding agent, for real. NAME is any label you choose; `edit` is the one",
          "the edit-guard hook enforces, denying other agents' Edit and Write calls while it is held. The hold",
          "lasts until `lock release`, the agent's SessionEnd or the agent process dying. Run it inside an agent's session, which names the holder: from a",
          "plain shell it exits 1 with an error. Locks are shared by every worktree of a repository.",
          "",
          "Without --wait a busy lock exits 1 with an error. With --wait (or --max-wait) it queues and polls until it",
          "is promoted, which can take a long time: run it in the background and read its exit code, not its text.",
          "--max-wait is when to stop polling, not a hard deadline: a promotion at that instant still exits 0.",
          "A holder idle for locks.idle_grace (default 5m) is taken over by the first waiter.",
          "",
          "Exit codes:",
          "  0   acquired",
          "  1   held by someone else (no --wait), or the agent could not be identified",
          "  4   cleared by someone else while waiting",
          "  5   this agent already holds or waits for a different lock (release it first)",
          "  75  gave up after --max-wait; no longer queued, run it again to queue",
          "  130 interrupted by SIGINT while waiting; the wait is withdrawn",
          "  143 interrupted by SIGTERM while waiting; the wait is withdrawn"
        ],
        options: [LOCK_NAME_OPT,
          ["--task TEXT", "Free-text description shown to other waiters"],
          ["--wait", "Queue and poll instead of exiting 1 when busy"],
          ["--poll DURATION", "Time between polls while waiting, e.g. \"5s\" (a plain number is seconds; default: 5)"],
          ["--max-wait DURATION", "Stop waiting after DURATION, e.g. \"9m\" (a plain number is seconds); exits 75; implies --wait"]],
        examples: [
          ["workspace lock acquire edit", "take the edit lock, or exit 1 with an error if another agent holds it"],
          ["workspace lock acquire edit --wait --task \"PROJ-12 fix login\"", "queue behind the holder and show the task to waiters; blocks, so run it in the background"],
          ["workspace lock acquire edit --max-wait 9m", "queue, but give up after 9 minutes with exit 75 (no longer queued; run it again to queue)"],
          ["workspace lock acquire edit --wait --poll 10s", "check the queue every 10 seconds instead of every 5"],
          ["workspace lock acquire edit --name api-fix", "take the lock of the repository that workspace api-fix belongs to"]
        ]
      },
      "release" => {
        usage: ["lock release [NAME | --all] [--name WS] [--json]"],
        summary: "Release a lock this agent holds",
        about: [
          "Gives the lock back, for real, so the first waiter is promoted. Like acquire it runs inside an agent's",
          "session. A lock this agent does not hold is a message and exit 0; release exits 3 when it reports that",
          "this agent's hold was taken over while it was idle. Give NAME or --all, not both."
        ],
        options: [LOCK_NAME_OPT,
          ["--all", "Release every lock this agent holds"],
          LOCK_JSON_ACTION],
        examples: [
          ["workspace lock release edit", "give the edit lock back when the edits are done"],
          ["workspace lock release --all", "give back every lock this agent holds"],
          ["workspace lock release edit --name api-fix", "release in the repository that workspace api-fix belongs to"],
          ["workspace lock release edit --json", "one action document on stdout, for a script"]
        ]
      },
      "status" => {
        usage: ["lock status [NAME] [--name WS] [--json]"],
        summary: "Show who holds each lock and who is queued",
        about: [
          "Read-only: it changes nothing and needs no agent session. A holder whose process is gone is marked",
          "STALE, an idle one IDLE. Every lock of the repository is listed without NAME. Locks are also logged in",
          "locks.jsonl next to locks.json (see docs/README.lock.md)."
        ],
        options: [LOCK_NAME_OPT, LOCK_JSON_REPORT],
        examples: [
          ["workspace lock status", "every lock of this repository, with its holder and queue"],
          ["workspace lock status edit", "only the edit lock; \"edit lock is free\" when no one holds it"],
          ["workspace lock status --json", "holders and queues as JSON, for a script"],
          ["workspace lock status edit --name api-fix", "the edit lock of the repository that workspace api-fix belongs to"]
        ]
      },
      "clear" => {
        usage: ["lock clear [NAME | --all] [--name WS] [--json]"],
        summary: "Force-remove a lock's holder and queue",
        about: [
          "Meant for the person: it removes the holder and every waiter for real, so an agent that holds the lock",
          "loses it. Agents release their own lock instead.",
          "",
          "For devenv it also stops the dev environment's process group (SIGTERM, then SIGKILL after",
          "dev.stop_timeout) and keeps the lock until that group is stopped. Ordinary waiters are removed once the",
          "lock is cleared, but stay queued if a kept devenv holder cannot be stopped; a queued `dev up --force` is",
          "kept either way.",
          "",
          "Exits 0 even when nothing was held. Exits 1 when it keeps the devenv lock because the process group",
          "could not be stopped (owned by another user, or still running after SIGKILL) or because another",
          "`lock clear` is already stopping it; check with `workspace lock status NAME`."
        ],
        options: [LOCK_NAME_OPT,
          ["--all", "Clear every lock in this repository"],
          LOCK_JSON_REPORT],
        examples: [
          ["workspace lock clear edit", "free the edit lock after its holder was lost; its waiters are removed"],
          ["workspace lock clear devenv", "stop the dev environment's processes and free the devenv lock (`dev down` is the normal way)"],
          ["workspace lock clear --all", "reset every lock in this repository"],
          ["workspace lock clear edit --json", "the result of the clear as JSON, for a script"]
        ]
      },
      "instructions" => {
        usage: ["lock instructions [NAME]"],
        summary: "Print the prompt block that tells a coding agent how to use a lock",
        about: [
          "Prints text and nothing else, for pasting into an agent's instructions. NAME defaults to edit. The block",
          "tells the agent to acquire the lock in the background with --wait, wait for \"Acquired\", and release it",
          "when its edits are done."
        ],
        options: [],
        examples: [
          ["workspace lock instructions", "the block for the edit lock, to paste into an agent's instructions"],
          ["workspace lock instructions edit | pbcopy", "copy the edit lock's block to the clipboard"],
          ["workspace lock instructions migrations", "the same block for a lock named migrations"]
        ]
      }
    }.freeze

    DEV_NAME_OPT = name_opt("Same as the WS argument (default: the workspace of the current directory)")
    DEV_JSON_ACTION = LOCK_JSON_ACTION
    DEV_WS = "WS defaults to the current directory's workspace (not_in_workspace outside one)."

    DEV = {
      "up" => {
        usage: ["dev up [WS] [--wait | --queue] [--force] [--no-ready] [--max-wait DURATION] [--json]"],
        summary: "Start this worktree's dev environment in a devenv tmux window",
        about: [
          "Starts the project's dev.up command for real, in a `devenv` window of the workspace's tmux session, then",
          "waits until it runs and dev.ready passes. It needs dev.up set (`workspace config set dev.up \"...\"`) and",
          "a tmux session. One dev environment runs per repository, held by the devenv lock; `up` from the worktree",
          "that already holds it does nothing (exit 0). " + DEV_WS,
          "",
          "When another worktree holds it, plain `up` exits 1. --wait queues behind it and blocks until its turn:",
          "run it in the background, or use --queue and then `dev wait`. --force stops the other worktree's dev",
          "environment for real (SIGTERM, then SIGKILL after dev.stop_timeout) and starts this one.",
          "While a workflow run holds the lock, only the pane bound to that run can start it; --force never takes",
          "the lock from a run.",
          "",
          "Exit codes:",
          "  0   running (or already running for this worktree), or in line with --queue",
          "  1   running for another worktree (without --wait/--force), failed to start, or a --force whose target",
          "      is already being stopped by another `lock clear`, `dev down` or `dev up --force`",
          "  4   the devenv lock was cleared while waiting",
          "  6   the ready check failed (the environment is stopped; the lock is released, or stays with its run)",
          "  75  gave up after --max-wait; the queued wrapper was stopped, so this worktree is no longer in line"
        ],
        options: [DEV_NAME_OPT,
          ["--wait", "Queue behind another worktree's dev environment"],
          ["--queue", "Like --wait but return at once (exit 0) once running or in line; follow with `dev wait`. Not with --force or --max-wait"],
          ["--force, --takeover", "Stop another worktree's dev environment, then start this one (unrelated to `down --force`)"],
          ["--no-ready", "Do not wait for the dev.ready check"],
          ["--max-wait DURATION", "Give up after DURATION, e.g. \"9m\" (a plain number is seconds); exits 75; implies --wait. With --force it limits the wait to get ahead in line"],
          DEV_JSON_ACTION],
        examples: [
          ["workspace dev up", "start this worktree's dev environment and wait until it is ready"],
          ["workspace dev up --queue", "start it, or get in line behind another worktree's, and return at once"],
          ["workspace dev up --max-wait 10m", "wait in line for another worktree's environment, giving up after 10 minutes with exit 75 (the queued wrapper is stopped, so you are no longer in line)"],
          ["workspace dev up --force", "stop another worktree's environment and start this one"],
          ["workspace dev up --no-ready", "return once the process runs, without waiting for dev.ready"],
          ["workspace dev up api-fix --json", "start the environment of workspace api-fix and print one action document"]
        ]
      },
      "down" => {
        usage: ["dev down [WS] [--force] [--json]"],
        summary: "Stop this worktree's dev environment",
        about: [
          "Stops the running dev environment for real: SIGTERM to its process group, SIGKILL after",
          "dev.stop_timeout, and the lock is released. With nothing running it says so and exits 0. " + DEV_WS,
          "",
          "When another worktree holds the lock, `down` refuses with the error code dev_held_by (exit 1) unless",
          "--force is given. A dev environment a workflow run started is stopped too, and the lock stays with the run.",
          "Exits 1 when the process group could not be stopped or another `lock clear`, `dev down` or",
          "`dev up --force` is already stopping it."
        ],
        options: [DEV_NAME_OPT,
          ["--force", "Stop a dev environment another worktree holds, and kill a process group left behind by a dead wrapper"],
          DEV_JSON_ACTION],
        examples: [
          ["workspace dev down", "stop this worktree's dev environment"],
          ["workspace dev down api-fix", "stop the dev environment of workspace api-fix"],
          ["workspace dev down --force", "stop another worktree's environment, or the processes a dead wrapper left behind"],
          ["workspace dev down --json", "stop it and print one action document, for a script"]
        ]
      },
      "status" => {
        usage: ["dev status [WS] [--json]"],
        summary: "Show the dev environment's holder, uptime, pane, readiness and queue",
        about: [
          "Changes nothing, but while the environment runs it runs the dev.ready check to report readiness. " + DEV_WS,
          "It describes the repository's one dev environment, so any workspace of the repository shows the same",
          "holder and queue. The --json document is described in docs/README.dev.md."
        ],
        options: [DEV_NAME_OPT,
          ["--json", "Print the documented JSON (see docs/README.dev.md) instead of text"]],
        examples: [
          ["workspace dev status", "who holds the dev environment, for how long, and who is queued"],
          ["workspace dev status api-fix", "the same, asked for workspace api-fix"],
          ["workspace dev status --json", "holder, readiness and queue as JSON, for a script"]
        ]
      },
      "wait" => {
        usage: ["dev wait [WS] [--no-ready] [--max-wait DURATION] [--json]"],
        summary: "Block until this worktree holds the dev environment and it is ready",
        about: [
          "Follows up `dev up --queue`: this worktree must already hold the devenv lock or be in line for it, or",
          "it exits 4 with a message. Blocks until its turn comes, so run it in the background or give --max-wait.",
          "A --max-wait that passes leaves the worktree queued until `dev leave`. " + DEV_WS,
          "",
          "Exit codes:",
          "  0   this worktree holds the dev environment and it is ready",
          "  1   the queued wrapper exited",
          "  4   the lock was cleared while waiting, or this worktree is not queued",
          "  6   the ready check failed",
          "  75  still queued after --max-wait"
        ],
        options: [DEV_NAME_OPT,
          ["--no-ready", "Do not wait for the dev.ready check"],
          ["--max-wait DURATION", "Give up after DURATION, e.g. \"9m\" (a plain number is seconds); exits 75 and stays queued"],
          DEV_JSON_ACTION],
        examples: [
          ["workspace dev wait", "after `dev up --queue`, block until this worktree runs the environment and it is ready; it blocks, so run it in the background"],
          ["workspace dev wait --max-wait 10m", "give up after 10 minutes with exit 75; the worktree stays in line"],
          ["workspace dev wait --no-ready", "return as soon as this worktree holds the lock"],
          ["workspace dev wait api-fix --json", "wait for workspace api-fix and print one action document"]
        ]
      },
      "leave" => {
        usage: ["dev leave [WS] [--json]"],
        summary: "Take this worktree out of the line for the dev environment",
        about: [
          "Stops this worktree's queued wrapper and closes its tmux window, for real. A worktree that is not in line",
          "is left as it is (exit 0): one that already runs the environment is stopped with `dev down`, not this. " + DEV_WS
        ],
        options: [DEV_NAME_OPT, DEV_JSON_ACTION],
        examples: [
          ["workspace dev leave", "stop waiting after `dev up --queue` or `dev up --wait` and give up the place in line"],
          ["workspace dev leave api-fix", "take workspace api-fix out of the line"],
          ["workspace dev leave --json", "leave and print one action document (left or not_queued)"]
        ]
      },
      "__run" => {
        usage: ["dev __run [--wait]"],
        summary: "Run the dev command under the devenv lock (internal: what `dev up` starts)",
        about: [
          "Internal. `dev up` runs this in the devenv tmux window. Running it yourself starts dev.up for real in this",
          "terminal; without dev.up set it exits 1 with an error. It holds the devenv lock for exactly as long as",
          "the project's dev.up command runs in the foreground of this terminal, then releases it. It must lead its",
          "own process group (start it from `dev up` or an interactive shell). Without --wait, a lock held by",
          "someone else exits 1 with an error. The environment WORKSPACE_DEV_TAKEOVER=1 queues it ahead of everyone",
          "(what `dev up --force` sets). Its exit status is the dev command's."
        ],
        hidden: true,
        options: [["--wait", "Queue for the devenv lock instead of failing when it is held"]],
        examples: [
          ["workspace dev __run", "run the dev command in this terminal, failing if the lock is held"],
          ["workspace dev __run --wait", "queue for the lock, then run (what `dev up --wait` opens)"],
          ["WORKSPACE_DEV_TAKEOVER=1 workspace dev __run --wait", "queue ahead of everyone (what `dev up --force` opens)"]
        ]
      }
    }.freeze

    SKILLS_DRY_RUN = ["--dry-run", "Print what would happen; write nothing"].freeze

    SKILLS = {
      "install" => {
        usage: ["skills install [--install-all] [--dry-run] [--json] [--no-input]"],
        summary: "Link the eight workspace skills into your coding agents' skill directories",
        about: [
          "Links the eight workspace skills (workspace, workspace-agent-run, workspace-go, workspace-handoff, workspace-inbox, workspace-lifecycle,",
          "workspace-template, workspace-workflow), each as a link to its whole directory, into the skills directory of the coding",
          "agents found on this machine (Claude Code ~/.claude/skills, Codex ~/.codex/skills, Pi ~/.pi/agent/skills, OpenCode",
          "~/.config/opencode/skills) and into ~/.agents/skills when it exists.",
          "",
          "It asks once which of the harnesses found to install for; the ones left out are remembered and not",
          "asked again (end of input installs nothing and records nothing). All eight skills are linked in a directory, or none: a path",
          "already there that is not our link (a real directory with other content, a file, someone else's link)",
          "is never replaced, it is refused and the mv to clear it is printed. A real directory identical to ours",
          "is moved to the state directory's skill-backups and linked. A re-run refreshes links and says what",
          "changed.",
          "",
          "From a linked git worktree it refuses (skill_source_worktree): run it from the main checkout or a",
          "Homebrew install. Exit status: 0 done or already current; 1 something was refused or failed, no harness",
          "found, or the install has no skills; a usage error exits 1 too. Without --install-all it fails with confirmation_required",
          "under --no-input (or WORKSPACE_NO_INPUT) when it would have to ask."
        ],
        options: [["--install-all", "Every harness found, no question; clears recorded declines"],
          SKILLS_DRY_RUN,
          ["--json", "Print one JSON document (see docs/README.skills.md); questions go to stderr"]],
        examples: [
          ["workspace skills install", "first time on this machine: link the skills for the coding agents found, after asking which to include"],
          ["workspace skills install --install-all --dry-run", "see which links would be made and which paths would be refused for every coding agent found, asking nothing and writing nothing"],
          ["workspace skills install --install-all", "after an update, or to take back an agent you left out before: all of them, no question"],
          ["workspace skills install --install-all --no-input --json", "from a script that cannot answer: no question, one JSON document, exit 1 when a path was refused"]
        ]
      },
      "uninstall" => {
        usage: ["skills uninstall [--dry-run] [--json]"],
        summary: "Remove the links skills install made",
        about: [
          "Removes our links (one of the eight names, pointing at a lib/skills/<name> of this tool, dangling ones",
          "too) from every known skills directory. Real directories and other links stay and are reported. It",
          "records no decline, works from a linked worktree and never asks."
        ],
        options: [SKILLS_DRY_RUN, ["--json", "Print one JSON document (see docs/README.skills.md)"]],
        examples: [
          ["workspace skills uninstall --dry-run", "see which links would go, and which paths are not ours and stay, before removing any"],
          ["workspace skills uninstall", "stop offering the skills to your coding agents, such as before removing this tool"],
          ["workspace skills uninstall --json", "for a script: each directory's links and what was left, as one JSON document"]
        ]
      }
    }.freeze

    PROJECT_NAME_OPT = name_opt("The workspace whose repository and project to use (default: detected from the current directory)").freeze
    PROJECT_ABOUT = [
      "Needs the global config key project.defaults_dir first (workspace config set project.defaults_dir DIR); while it is",
      "unset every verb exits 1 with the code project_defaults_dir_unset. A repository's project defaults are then one file,",
      "<project.defaults_dir>/<owner>/<repo>/project.yml, found from the checkout's origin remote, holding the settings a",
      "new project of that repository starts with."
    ].freeze

    PROJECT = {
      "defaults" => {
        usage: ["project defaults [--name NAME] [--json]"],
        summary: "Show the repository's project defaults file and how it compares with the project's settings",
        about: [
          *PROJECT_ABOUT,
          "",
          "Prints the file's path, its owner/repo key, its values and whether the project's settings are absent,",
          "match the file or differ from it. A missing or invalid file, an unknown remote or an unset directory exits 1",
          "(--json prints the code: project_defaults_dir_unset, repository_unknown, project_defaults_not_found,",
          "project_defaults_invalid). Changes nothing."
        ],
        options: [PROJECT_NAME_OPT, JSON_OPT],
        examples: [
          ["workspace project defaults", "see the defaults file for this repository and whether this project's settings already match it"],
          ["workspace project defaults --name api-fix", "the same for the repository of workspace api-fix"],
          ["workspace project defaults --json", "for a script: one document with path, key, values and settings (absent, matches or differs)"]
        ]
      },
      "defaults install" => {
        usage: ["project defaults install [--name NAME] [--force] [--dry-run] [--json]"],
        summary: "Copy the repository's project defaults file into the project's settings",
        about: [
          *PROJECT_ABOUT,
          "",
          "Without --force, a project that already has a settings file is refused (project_settings_exist). With --force",
          "the settable keys are replaced by the file's after a backup of the settings; hooks, layouts and worktree_hooks",
          "stay. --dry-run writes and backs up nothing."
        ],
        options: [PROJECT_NAME_OPT, ["--force", "Replace the settable keys of settings that already exist"],
          ["--dry-run", "Report what would be installed; write nothing"], JSON_OPT],
        examples: [
          ["workspace project defaults install", "seed this project's settings from its repository's defaults file"],
          ["workspace project defaults install --force --dry-run", "see what replacing the existing settings would do, writing nothing"],
          ["workspace project defaults install --force --json", "for a script: replace the settable keys and print the row, with the backup's path"]
        ]
      },
      "defaults export" => {
        usage: ["project defaults export [--name NAME] [--force] [--stdout] [--json]"],
        summary: "Write the project's settings out as the repository's project defaults file",
        about: [
          *PROJECT_ABOUT,
          "",
          "Writes the project's default-able settings. A project with no settings file exits 1 (project_settings_not_found);",
          "a defaults file that exists is refused (project_defaults_exist) unless --force. --stdout prints the YAML and",
          "writes nothing. A warning on stderr says when notes.dir is set, since it is one checkout's own path."
        ],
        options: [PROJECT_NAME_OPT, ["--force", "Replace a defaults file that exists"],
          ["--stdout", "Print the YAML and write no file"], JSON_OPT],
        examples: [
          ["workspace project defaults export --stdout", "preview the defaults file this project's settings would make"],
          ["workspace project defaults export", "share this project's settings as its repository's defaults file"],
          ["workspace project defaults export --force --json", "for a script: replace the file and print the row with its path and values"]
        ]
      }
    }.freeze

    BUNDLE_YES_OPT = ["--yes", "Accept the new and changed commands of the bundle"].freeze
    BUNDLE_DRY_RUN_OPT = ["--dry-run", "Say what would happen; install nothing"].freeze

    BUNDLE = {
      "install" => {
        usage: ["bundle install SOURCE [--yes] [--dry-run] [--json]"],
        summary: "Install a bundle, or bring an installed one up to date",
        about: [
          "SOURCE is a local directory (it starts with /, ~/, ./ or ../), owner/repo/path, or a GitHub address with a branch,",
          "tag or commit: https://github.com/OWNER/REPO/tree/REF/PATH. Every file is read at one commit. A bundle at the root",
          "of a repository is refused: it needs a path.",
          "",
          "A bundle holds a bundle.yml and one or more of workflows/, library/ and project-defaults/project.yml. Everything is",
          "checked before anything is installed, and one fault refuses the whole bundle. A bundle with settings must be",
          "installed inside the project's checkout. A setting the project has already keeps its value, with a warning.",
          "",
          "It prints every command workspace would run that is new or changed since the last install. Without --yes it then",
          "stops, installs nothing and exits 1 (confirmation_required). It never asks. So a first install needs --yes when the",
          "bundle has any command. Skills, agents and plays are text you trust: they can tell an agent to run things, and they",
          "are not in that list.",
          "",
          "Hooks, permission rules and links are always refused (bundle_forbidden). See docs/README.bundle.md."
        ],
        options: [BUNDLE_YES_OPT, BUNDLE_DRY_RUN_OPT, JSON_OPT],
        examples: [
          ["workspace bundle install acme/bundles/team --dry-run", "read what a bundle would install and every command it holds, and install nothing"],
          ["workspace bundle install https://github.com/acme/bundles/tree/v1.2.0/team --yes", "install the version you read, and accept its commands"],
          ["workspace bundle install ./team-bundle", "install a bundle you are writing; stops when a command is new or changed"],
          ["workspace bundle install acme/bundles/team --json", "for a script: a refusal lists the new and changed commands in details.commands"]
        ]
      },
      "list" => {
        usage: ["bundle list [--json]"],
        summary: "List the installed bundles, and what is missing or changed since the install",
        about: [
          "`workspace bundle` alone is the same. It compares each bundle with what is on disk, changes nothing and needs no",
          "network, so it doesn't say whether the source has a newer version.",
          "",
          "The state is installed, incomplete (something is missing) or interrupted (the install never finished). Run the same",
          "`bundle install` again to put back what is missing or to finish. What you changed is named too; that is no fault.",
          "For removing (the removal never finished), run `bundle remove` again."
        ],
        options: [JSON_OPT],
        examples: [
          ["workspace bundle list", "see which bundles you have, at which version, and whether they are whole"],
          ["workspace bundle list --json | jq -r '.bundles[] | select(.state == \"incomplete\" or .state == \"interrupted\") | .id'", "for a script: the bundles that need another install"],
          ["workspace bundle list --json | jq -r '.bundles[] | \"\\(.id) \\(.source)\"'", "for a script: where each installed bundle came from"]
        ]
      },
      "remove" => {
        usage: ["bundle remove ID [--dry-run] [--json]"],
        summary: "Take an installed bundle back out",
        about: [
          "ID is the id `workspace bundle list` shows. Its workflows, library entries and settings go, in every project it was",
          "installed in. It doesn't ask first.",
          "",
          "What you changed since the install stays, and so does what was there before the bundle; each is named with the",
          "reason. A settings file is copied aside before it is written, and the output names the copy. When a removal stops",
          "partway, run it again to finish. A workflow run that is going keeps its steps."
        ],
        options: [["--dry-run", "Say what would happen; remove nothing"], JSON_OPT],
        examples: [
          ["workspace bundle remove team --dry-run", "see what would go and what would stay, and remove nothing"],
          ["workspace bundle remove team", "take the bundle out, also when its install was interrupted"],
          ["workspace bundle remove team --json", "for a script: each part with its outcome: removed, kept, shared or absent"]
        ]
      }
    }.freeze

    # The tables by command; the specs and the routing tests read them.
    COMMANDS = {
      "plan" => PLAN, "daemon" => DAEMON, "workflow" => WORKFLOW, "library" => LIBRARY, "spine" => SPINE,
      "binding" => BINDING, "step" => STEP, "review" => REVIEW, "pr" => PR, "ticket" => TICKET, "goal" => GOAL, "template" => TEMPLATE, "work-queue" => WORK_QUEUE,
      "notes" => NOTES, "instructions" => INSTRUCTIONS, "ui" => UI, "event-log" => EVENT_LOG, "projects" => PROJECTS,
      "projects group" => GROUPS, "project" => PROJECT, "bundle" => BUNDLE, "config" => CONFIG, "layout" => LAYOUT, "ask" => ASK, "inbox" => INBOX,
      "agent-run" => AGENT_RUN, "handoff" => HANDOFF, "ai" => AI, "lock" => LOCK, "dev" => DEV, "pipeline" => PIPELINE,
      "skills" => SKILLS
    }.freeze

    # The page for the leading verb words of +args+, longest match first; failing that, the one
    # two-word verb the first word leads (`spine goal` shows `goal set`).
    #
    # @param table [Hash] one of the tables above
    # @param args [Array<String>] the command's arguments
    # @return [Array(String, Hash), nil] the key and page, nil when no verb leads
    def self.lookup(table, args)
      words = args.first(2).take_while { |a| !a.start_with?("-") }
      words.length.downto(1) do |n|
        key = words.first(n).join(" ")
        return [key, table[key]] if table.key?(key)
      end
      # A word that leads exactly one two-word verb (`spine goal` for `goal set`) shows that verb's page.
      return nil if words.empty?
      led = table.keys.select { |key| key.start_with?("#{words.first} ") }
      (led.length == 1) ? [led.first, table[led.first]] : nil
    end

    # The flags of a page that take a value (a metavar, not an optional `[NAME]`), so a
    # literal `--help` after one is its value. Every word of a label counts: `-n, --name NAME`
    # registers both `-n` and `--name`.
    #
    # @param page [Hash]
    # @return [Array<String>]
    def self.value_flags(page)
      page[:options].flat_map do |label, _|
        words = label.split(", ")
        takes_value = words.any? { |w| w.include?(" ") && !w.include?("[") }
        takes_value ? words.map { |w| w.split.first } : []
      end
    end

    # The whole page as text: Usage, the summary, further paragraphs, Options, then Examples last.
    #
    # @param page [Hash]
    # @return [Array<String>] lines without newlines
    def self.render(page)
      lines = usage_lines(page[:usage])
      lines += ["", "#{page[:summary]}."]
      lines += ["", *page[:about]] unless page[:about].empty?
      lines += ["", "Options:"]
      (page[:options] + [["-h, --help", "Show this help"]]).each do |label, text|
        lines << ((label.length > 28) ? "    #{label} #{text}" : "    #{label.ljust(28)} #{text}")
      end
      unless page[:examples].empty?
        lines += ["", "Examples:"]
        page[:examples].each { |command, scenario| lines << "  #{command}#{EXAMPLE_SEPARATOR}#{scenario}" }
      end
      lines
    end

    # The banner of a command's overview: every verb's usage lines.
    #
    # @param table [Hash]
    # @return [String]
    def self.overview_usage(table)
      usage_lines(table.values.reject { |page| page[:hidden] }.flat_map { |page| page[:usage] }).join("\n")
    end

    # The overview's example lines: the first +per_verb+ examples of each verb, written as a verb page writes them.
    #
    # @param table [Hash]
    # @param per_verb [Integer]
    # @return [Array<String>]
    def self.overview_examples(table, per_verb: 1)
      table.reject { |_, page| page[:hidden] }.values.flat_map { |page| page[:examples].first(per_verb) }
        .map { |command, scenario| "  #{command}#{EXAMPLE_SEPARATOR}#{scenario}" }
    end

    def self.usage_lines(usage)
      usage.each_with_index.map { |u, i| "#{i.zero? ? "Usage:" : "      "} workspace #{u}" }
    end
  end
end
