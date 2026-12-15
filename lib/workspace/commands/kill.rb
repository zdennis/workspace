require "yaml"
require "stringio"

module Workspace
  module Commands
    # Kills a worktree-based workspace project by stopping its session,
    # removing its git worktree, and cleaning up its tmuxinator config.
    # The inverse of Commands::Start.
    class Kill
      # @param git [Workspace::Git] git operations
      # @param project_config [Workspace::ProjectConfig] config management
      # @param stop_command [Commands::Stop] stop command for session teardown
      # @param output [IO] output stream for user-facing messages
      # @param task_store [Workspace::TaskStore, nil] archives the project's task
      #   once its worktree is removed; nil leaves tasks alone
      # @param event_log [Workspace::EventLog, nil] records `worktree_finished` once the
      #   worktree is removed; nil records nothing
      # @param workflow_runs [#workspace_killed, nil] ends the project's workflow runs once its
      #   worktree is removed, so none goes on holding a lock; nil leaves runs alone
      # @param window_positions [Workspace::WindowPositions, nil] deletes the project's saved window position
      #   once its worktree is removed; nil leaves it alone
      # @param notes [Workspace::Commands::Notes, nil] says whether the project's notes directory sits inside its
      #   worktree with files in it, so removing the worktree can warn first; nil never warns
      # @param dev [Workspace::Commands::Dev, nil] stops the worktree's dev environment before the worktree
      #   is removed, when the worktree holds the `devenv` lock; nil leaves it alone
      # @param pr_status [#call, nil] reads a checkout's pull request (`PullRequestStatus`); `delete_remote` asks it
      #   before anything is removed. nil reads as no answer, which refuses without force.
      # @param tmux [Workspace::Tmux, nil] reads the project's tmux session name from its config before the config
      #   is removed, so stop can still kill a session whose name differs from the config name; nil uses the config name
      # @param locks [Workspace::NameMigration, nil] the config is deleted inside the workspace's startup lock
      #   ({NameMigration#hold_if_possible}), so `template apply` never writes it back; nil deletes without it
      # @param leftovers [#queued_work, #cancel_queued, #clear, nil] a {Workspace::WorkspaceLeftovers}: says which work
      #   queue items stand in the way, ends them once the worktree is removed, and closes the project's open inbox
      #   items and questions once its runs are ended; nil leaves all three stores alone
      # @param input [IO] input stream for interactive prompts
      def initialize(git:, project_config:, project_settings:, stop_command:, project_detector:, pr_status: nil, window_positions: nil, task_store: nil, event_log: nil, workflow_runs: nil, notes: nil, dev: nil, tmux: nil, locks: nil, leftovers: nil, caller_identity: CallerIdentity::Person.new, output: $stdout, input: $stdin)
        @caller_identity = caller_identity
        @tmux = tmux
        @locks = locks
        @leftovers = leftovers
        @leftovers_result = nil
        @queue_result = nil
        @dev = dev
        @pr_status = pr_status
        @dev_stopped = false
        @git = git
        @project_config = project_config
        @project_settings = project_settings
        @stop_command = stop_command
        @project_detector = project_detector
        @window_positions = window_positions
        @task_store = task_store
        @event_log = event_log
        @workflow_runs = workflow_runs
        @notes = notes
        @notes_inside_worktree = nil
        @branch_result = nil
        @remote_branch_result = nil
        @output = output
        @input = input
      end

      MARKER_FILE = ".workspace-project"

      # What the last {#call} found: the notes directory of the project, when it was
      # inside the worktree and held files, so removing the worktree deleted them.
      # Reset at the start of every call.
      #
      # @return [Hash, nil] `{"dir" => absolute path, "files" => count}`, or nil
      attr_reader :notes_inside_worktree

      # Whether the last {#call} stopped the worktree's dev environment first. Reset at the start of every call.
      #
      # @return [Boolean]
      attr_reader :dev_stopped

      # What the last {#call} did with the workspace's branch when asked to delete it. Reset at the start
      # of every call.
      #
      # @return [Hash, nil] `{"name" => branch, "deleted" => Boolean, "kept_reason" => String or nil}` where
      #   `kept_reason` is `existed_before_start`, `not_merged`, `detached_head`, `checkout_missing` or
      #   `error`; nil when no deletion was asked for
      attr_reader :branch_result

      # What the last {#call} closed for the project in the inbox, question and work queue stores. Reset at the start
      # of every call.
      #
      # @return [Hash, nil] `{inbox:, asks:, warnings:, queue:}` from the leftovers collaborator, `queue` being what
      #   {Workspace::WorkspaceLeftovers#cancel_queued} gave (see {.queue_row}); nil when none was given or the call did
      #   not get that far. When a run could not be ended, `queue` also has `runs_failed`, a `{"run_id", "id"}` for each
      #   whose item `"id"` was recorded as cancelled, and its `warnings` name the others.
      attr_reader :leftovers_result

      # The `queue` of {#leftovers_result}, also when {#call} raised after it had ended the items; by then the worktree
      # is removed. Nil when the call did not get that far. Reset at the start of every call.
      #
      # @return [Hash, nil]
      attr_reader :queue_result

      # What the last {#call} did with the branch's remote copy when asked to delete it. Reset at the start
      # of every call.
      #
      # @return [Hash, nil] `{"name" => branch name on the remote, "remote" => remote name, "deleted" => Boolean,
      #   "kept_reason" => String or nil}` where `kept_reason` is `no_remote`, `no_upstream`, `upstream_mismatch`,
      #   `default_branch`, `existed_before_start`, `not_merged`, `not_found`, `detached_head`, `checkout_missing`, `timeout` or
      #   `error`; nil when no remote deletion was asked for
      attr_reader :remote_branch_result

      # A pass is the only thing that settles an item whose claimant died, but it goes on to the queue's next one.
      ADVANCE_WHY = "It settles the item whose start died, and may start the next item of the queue."
      private_constant :ADVANCE_WHY

      # What `kill --force` skips besides the queue check; another command gives its own words.
      FORCE_SKIPS = "the unsaved-work check"

      # @param held [Hash] a {#notes_inside_worktree} answer
      # @return [String] the sentence for `warnings` and the text warning
      def self.notes_sentence(held)
        count = held["files"]
        "The notes directory #{held["dir"]} holds #{count} #{(count == 1) ? "file" : "files"} and is inside the worktree; removing the worktree deletes them."
      end

      # The refusal over a workspace's work queue items. A start that is under way comes first, as nothing overrides
      # it. The first line of the message stands alone and names every item; the lines after it say what each one is
      # and how to clear the way.
      #
      # @param project [String] the workspace to be removed
      # @param found [Hash] a {Workspace::WorkspaceLeftovers#queued_work} answer
      # @param force [Boolean] refuse only over a start under way
      # @param force_skips [String] what else the command's `--force` skips, ending "--force also skips ..."
      # @param pass [Boolean] whether a pass of the workspace's own queue can run, which needs its checkout on a branch;
      #   when none can, `work-queue advance` is not offered for it
      # @return [Workspace::Error, nil] `item_starting` (`details.id`, `items`, `next_actions`) or `queued_work`
      #   (`details.items`, `unreadable`, `next_actions`), to be raised; nil when nothing stands in the way. A project's
      #   queue that can't be read does not refuse, see {.queue_warnings}.
      def self.queued_work_error(project, found, force: false, force_skips: FORCE_SKIPS, pass: true)
        return starting_error(project, found) if found[:starting].any?
        own = unreadable_own(found)
        items = found[:items]
        return if force || (items.empty? && own.nil?)
        actions = queued_work_actions(items, pass)
        lines = queued_work_lines(project, found, pass: pass)
        lines << "Nothing was removed. To clear the way, run:" if actions.any?
        lines.concat(command_lines(actions))
        lines << "#{actions.any? ? "Or rerun" : "Rerun"} with --force: queued items are cancelled, and a run that is going in another workspace goes on. " \
          "--force also skips #{force_skips}."
        Workspace::Error.new(lines.join("\n"), code: "queued_work", retry_with: {"flags" => ["--force"], "destructive" => true},
          details: {"workspace" => project, "items" => items, "unreadable" => [own].compact, "next_actions" => actions})
      end

      # What stands in the way, without the ways out: the first lines of {.queued_work_error}'s message.
      #
      # @param project [String] the workspace to be removed
      # @param found [Hash] a {Workspace::WorkspaceLeftovers#queued_work} answer that refuses
      # @param pass [Boolean] see {.queued_work_error}
      # @return [Array<String>] a line that stands alone, then one for each item, safe to print
      def self.queued_work_lines(project, found, pass: true)
        if (starting = found[:starting]).any?
          ids = starting.map { |item| item["id"] }
          first = "Work queue #{(ids.size == 1) ? "item" : "items"} #{ids.join(", ")} of '#{project}' #{(ids.size == 1) ? "is" : "are"} being started by another process, so the workspace can't be removed now."
          return [first, *starting.map { |item| "  #{item_sentence(item)}" }]
        end
        items = found[:items]
        lines = []
        if items.any?
          lines << "'#{project}' still has #{items.size} work queue #{(items.size == 1) ? "item" : "items"}: #{items.map { |item| item["id"] }.join(", ")}."
          lines.concat(items.map { |item| "  #{item_sentence(item, dead_start: true, pass: pass)}" })
        end
        own = unreadable_own(found)
        lines << "The work queue of '#{project}' can't be read, so what it holds is unknown: #{unreadable_text(own)}" if own
        lines
      end

      # @param actions [Array<Hash>] {NextAction} entries
      # @return [Array<String>] an indented command line for each
      def self.command_lines(actions)
        actions.map { |action| "  workspace #{[action["action"], *action["args"]].join(" ")}" }
      end

      # What a removal that goes ahead would do with the items that stand in its way.
      #
      # @param items [Array<Hash>] the `:items` of a {Workspace::WorkspaceLeftovers#queued_work} answer
      # @param removed [Array<String>] the workspaces the same command removes
      # @param ends_runs [Boolean] whether the runs going in those end with them
      # @return [Array<String>] a sentence for each item, safe to print
      def self.queue_plan_lines(items, removed: [], ends_runs: true)
        items.map do |item|
          name = "work queue item #{item["id"]} (#{TerminalText.escape(item["what"])})"
          run, workspace = item.values_at("run_id", "run_workspace")
          if run.nil? then (item["state"] == "queued") ? "cancels #{name}" : "ends #{name}, whose start died"
          elsif workspace.nil? then "skips #{name}; its run #{run} can't be read, so it may still be going"
          elsif removed.include?(workspace) && !ends_runs then "skips #{name}; its run #{run} is not ended, though '#{workspace}' is removed"
          elsif removed.include?(workspace) then "ends #{name}; its run #{run} ends with '#{workspace}', which is removed too"
          else "skips #{name}; its run #{run} goes on in '#{workspace}'"
          end
        end
      end

      # @param project [String] the workspace to be removed
      # @param found [Hash] a {Workspace::WorkspaceLeftovers#queued_work} answer
      # @return [Array<String>] a sentence for each queue that can't be read, safe to print
      def self.queue_warnings(project, found)
        found[:unreadable].map do |each|
          owner = each["queue"]["project"] ? "project #{each["queue"]["project"]}" : "'#{each["queue"]["workspace"]}'"
          "The work queue of #{owner} can't be read, so any item it holds for '#{project}' is not looked at: #{unreadable_text(each)}"
        end
      end

      # @param result [Hash] a {Workspace::WorkspaceLeftovers#cancel_queued} answer, or the `:queue` of
      #   {#leftovers_result}
      # @param also_removed [Array<String>] the workspaces the caller goes on to remove, whose runs end then
      # @param gone [Array<String>] the workspaces the same command removed, when it does not end their runs
      # @return [Array<String>] the lines of text output that say what became of each item, safe to print
      def self.queue_lines(result, also_removed: [], gone: [])
        ending, going = result[:runs_going].partition { |run| also_removed.include?(run["workspace"]) }
        result[:items].map { |item| "Ended work queue item #{item["id"]} (#{TerminalText.escape(item["what"])}) as #{item["outcome"]}." } +
          ending.map { |run| "Run #{run["run_id"]} of work queue item #{run["id"]} ends with '#{run["workspace"]}', which is removed next." } +
          going.map { |run| "Warning: #{run_going_sentence(run, gone)} End it with: workspace workflow cancel #{run["run_id"]}" } +
          result.fetch(:runs_failed, []).map { |run| "Warning: #{run_failed_sentence(run)} End it with: workspace workflow cancel #{run["run_id"]}" } +
          result[:warnings].map { |warning| "Warning: #{TerminalText.escape(warning)}" }
      end

      # @param result [Hash, nil] a {Workspace::WorkspaceLeftovers#cancel_queued} answer, with the `:runs_failed` that
      #   {#leftovers_result} may add
      # @param gone [Array<String>] see {.queue_lines}
      # @return [Hash{Symbol => Array}] what a `--json` row adds: `queue_cancelled`, the items ended (`id`, `outcome`,
      #   `reason`, `run_id`, `queue`), and for a run left going, or one that could not be ended, the `warnings`
      #   (`run_still_going`) and the `next_actions` that end it; empty when no item was ended
      def self.queue_row(result, gone: [])
        return {} unless result && result[:items].any?
        row = {queue_cancelled: result[:items].map { |item| item.slice("id", "outcome", "reason", "run_id", "queue") }}
        told = result[:runs_going].map { |run| [run, run_going_sentence(run, gone)] } + result.fetch(:runs_failed, []).map { |run| [run, run_failed_sentence(run)] }
        return row if told.empty?
        row.merge(warnings: told.map { |_run, message| {"code" => "run_still_going", "message" => message} },
          next_actions: told.map { |run, _message| NextAction.build("workflow cancel", run["run_id"]) })
      end

      # @param items [Array<Hash>] the `:items` of a {Workspace::WorkspaceLeftovers#queued_work} answer
      # @return [String] what a refusal over anything else has to add where it offers `--force`: a sentence with a space
      #   before it that names the items `--force` ends too; empty when there are none
      def self.force_ends_sentence(items)
        ids = items.map { |item| item["id"] }
        return "" if ids.empty?
        " That also ends its work queue #{(ids.size == 1) ? "item" : "items"}: #{ids.join(", ")}."
      end

      def self.starting_error(project, found)
        starting = found[:starting]
        lines = [*queued_work_lines(project, found), "Retry once the start has landed. --force does not skip this."]
        actions = starting.map { |item| NextAction.build("work-queue status", *WorkspaceLeftovers.queue_flags(item["queue"])) }
        Workspace::Error.new(lines.join("\n"), code: "item_starting", retry_with: {"flags" => [], "destructive" => false},
          details: {"workspace" => project, "id" => starting.first["id"], "items" => starting, "next_actions" => actions})
      end

      def self.unreadable_own(found) = found[:unreadable].find { |each| each["queue"]["workspace"] }

      # One `rm` for the queued items of each queue, then what moves each other item on. `rm` and `cancel` both refuse
      # an item marked as starting; a pass settles one whose claimant died, where one can run.
      def self.queued_work_actions(items, pass)
        queued, others = items.partition { |item| item["state"] == "queued" }
        removals = queued.group_by { |item| item["queue"] }.map do |queue, group|
          NextAction.build("work-queue rm", *group.map { |item| item["id"] }, *WorkspaceLeftovers.queue_flags(queue))
        end
        moves = others.filter_map do |item|
          flags = WorkspaceLeftovers.queue_flags(item["queue"])
          next NextAction.build("work-queue cancel", item["id"], *flags) unless item["state"] == "starting"
          NextAction.build("work-queue advance", *flags, why: ADVANCE_WHY) if passable?(item, pass)
        end
        removals + moves.uniq
      end

      # A project's queue is passed in its other workspaces.
      def self.passable?(item, pass) = pass || !item["queue"]["project"].nil?

      # @param dead_start [Boolean] whether the process of an item marked as starting is known to be gone
      # @param pass [Boolean] see {.queued_work_error}
      def self.item_sentence(item, dead_start: false, pass: true)
        where = " in the queue of project #{item["queue"]["project"]}" if item["queue"]["project"]
        state = item["state"]
        if state == "starting" && dead_start
          state = "marked as starting, but the process that was starting it is gone"
          advance = passable?(item, pass) ? " (advance settles it, and may start the next item of the queue)" : " (only --force takes it out of the queue, as no pass can run in this checkout)"
        end
        sentence = "#{item["id"]} (#{TerminalText.escape(item["what"])}) is #{state}#{where}"
        return "#{sentence}#{advance}" unless item["run_id"]
        return "#{sentence}; its run #{item["run_id"]} can't be read, so it may still be going (cancel would only record the item as cancelled, not end the run)" unless item["run_workspace"]
        "#{sentence}; its run #{item["run_id"]} is going in '#{item["run_workspace"]}' and would go on#{advance || " (cancel ends it)"}"
      end

      def self.run_going_sentence(run, gone)
        return "Run #{run["run_id"]} of work queue item #{run["id"]} was going in '#{run["workspace"]}', which is now removed; the run was not ended." if gone.include?(run["workspace"])
        "Run #{run["run_id"]} of work queue item #{run["id"]} is still going in '#{run["workspace"]}'; it was left alone."
      end

      def self.run_failed_sentence(run)
        "Run #{run["run_id"]} could not be ended and may still be going, though its work queue item #{run["id"]} is recorded as cancelled."
      end

      def self.unreadable_text(each)
        message = TerminalText.escape(each["message"])
        message.include?(each["path"]) ? message : "#{each["path"]}: #{message}"
      end
      private_class_method :starting_error, :unreadable_own, :queued_work_actions, :passable?, :item_sentence, :run_going_sentence, :run_failed_sentence, :unreadable_text

      # Refuses to remove a workspace whose work queue items would never start, or whose current item's run the kill
      # would leave going ({Workspace::WorkspaceLeftovers#queued_work}). It changes nothing.
      #
      # @param project [String] the workspace to be removed
      # @param force [Boolean] go on over all but a start that is under way
      # @param force_skips [String] see {.queued_work_error}
      # @return [Array<String>] warnings, safe to print: the queues that can't be read, and so were not looked at
      # @raise [Workspace::Error] `queued_work`, or `item_starting` with +force+ too; see {.queued_work_error}
      def refuse_queued_work!(project, force: false, force_skips: FORCE_SKIPS)
        found = queued_work(project)
        error = self.class.queued_work_error(project, found, force: force, force_skips: force_skips, pass: pass_possible?(project, found))
        raise error if error
        self.class.queue_warnings(project, found)
      end

      # The work queue items {#refuse_queued_work!} judges, for a caller that reports them with checks of its own.
      #
      # @param project [String] the workspace to be removed
      # @return [Hash] a {Workspace::WorkspaceLeftovers#queued_work} answer, empty with no leftovers collaborator
      def queued_work(project)
        @leftovers ? @leftovers.queued_work(project, ends_runs: true) : {items: [], starting: [], unreadable: []}
      end

      # @param project [String] the workspace to be removed
      # @return [String] {.force_ends_sentence} for its items
      def force_ends_items(project) = self.class.force_ends_sentence(queued_work(project)[:items])

      # Kills a worktree project. The order is chosen so nothing is lost and
      # nothing is left half-removed:
      #
      # 1. check for unsaved work (unless force) and for work queue items that stand in the way, before prompting
      # 2. confirm (unless force or confirm: false)
      # 3. stop the worktree's dev environment when it holds the `devenv` lock, so no server is left
      #    running in a directory that is about to go
      # 4. remove the worktree; Git#remove_worktree re-checks for unsaved work
      #    right before removing (unless force), so an edit made while the
      #    prompt waited is refused rather than deleted. The queue is checked again before it too
      # 5. end the project's work queue items, then at once its workflow runs. The items come first, as the agent
      #    daemon could otherwise see a run end and start the next item in a checkout that is gone
      # 6. delete the branches asked for, which can fail or wait on a remote
      # 7. archive the project's task, close its inbox items and questions, yield to the caller's block (the
      #    post_kill hook), and remove the config and settings
      # 8. stop the session last: this may run inside the very session it
      #    kills, which ends this process before any later statement runs
      #
      # @param project [String, nil] project/config name, or nil for the workspace +working_dir+ is in (its
      #   worktree marker, else the active workspace whose root holds it)
      # @param force [Boolean] skip confirmation, and skip the unsaved-work refusal
      # @param confirm [Boolean] ask before removing; false skips the prompt but
      #   (unlike force) still refuses unsaved work
      # @param quiet [Boolean] print nothing to the output stream, including the
      #   config removal and session stop messages
      # @param working_dir [String] cwd to detect the project from, when project is nil
      # @param missing_ok [Boolean] when the checkout directory is already gone,
      #   skip the worktree removal (git's own metadata for it is left for
      #   `git worktree prune`) and still remove the config, settings, state
      #   entry and session; false treats a gone checkout as not a worktree
      #   project and raises
      # @param warn_inactive [Boolean] warn on the error stream when the project
      #   is not active, so there is no session to stop
      # @param outcome [String, nil] the outcome the project's task is archived with
      #   (`merged`, `discarded`, `abandoned`); nil is `discarded` with force, else `abandoned`
      # @param delete_branch [Boolean] after the worktree is removed, delete its branch when `start` made it
      #   (never one that existed before); a branch git refuses to delete is kept with a warning, and never
      #   fails the kill. Force makes it `-D`. A checkout already gone (+missing_ok+), a detached HEAD or
      #   an unreadable repository keeps the branch and says why in {#branch_result}.
      # @param delete_remote [Boolean] with +delete_branch+, also delete the branch's upstream branch on its remote
      #   after the local step, only when the upstream has the same name, is not the default branch, and (unless
      #   force) `start` made the branch. Without force, an open pull request for the branch refuses
      #   (`open_pull_request`), and so does a pull request state that cannot be read or a checkout already gone
      #   (`pull_request_status_unknown`), before anything is removed; it is asked only when a delete would
      #   run. A remote that cannot delete it is a warning, never a failed kill.
      # @param cancel_queued [Boolean] end the project's work queue items instead of refusing over them; a start that is
      #   under way refuses all the same. Apart from +force+ for a caller that discards one and not the other.
      # @param also_removed [Array<String>] the workspaces the caller removes after this one, so that the output does
      #   not call a run in one of them left going
      # @yieldparam project [String] the project, after its worktree is removed and
      #   before its config, settings and session go
      # @return [String, nil] the project name, or nil if the user cancelled
      # @raise [Workspace::UnsavedWorkError] if it has unsaved work and force is false
      # @raise [Workspace::Error] `not_in_workspace` when no project is given and none holds +working_dir+,
      #   `queued_work` or `item_starting` ({#refuse_queued_work!}), or when the project config is not a worktree project
      def call(project = nil, force: false, confirm: true, quiet: false, working_dir: Dir.pwd, missing_ok: false, warn_inactive: true, outcome: nil, delete_branch: false, delete_remote: false, cancel_queued: force, also_removed: [])
        out = quiet ? StringIO.new : @output
        @notes_inside_worktree = nil
        @dev_stopped = false
        @branch_result = nil
        @remote_branch_result = nil
        @leftovers_result = nil
        @queue_result = nil
        project ||= @project_detector.detect(working_dir)
        unless project
          raise Workspace::Error.new("No workspace found for #{working_dir}. Run from inside a worktree workspace or name one (--name WS).",
            code: "not_in_workspace", details: {"path" => working_dir})
        end
        config_path = @project_config.config_path_for(project)
        unless File.exist?(config_path)
          raise Workspace::Error, "No config found for '#{project}'.\nRun 'workspace list' to see active projects."
        end

        worktree_path = read_worktree_path(config_path)
        missing = missing_ok && worktree_path && !File.directory?(worktree_path)
        if !missing && !(worktree_path && @git.worktree_exists?(worktree_path))
          raise Workspace::Error, "'#{project}' does not appear to be a worktree project.\nUse 'workspace stop #{project}' to stop non-worktree projects."
        end

        unless force || missing
          unsaved = @git.unsaved_work(worktree_path)
          raise_unsaved_work!(project, worktree_path, unsaved) if unsaved
        end
        queue_warnings = refuse_queued_work!(project, force: cancel_queued)

        delete_remote &&= delete_branch
        branch_plan = plan_branch_deletion(worktree_path) if delete_branch && !missing
        remote_plan = plan_remote_deletion(worktree_path, branch_plan, force) if delete_remote && branch_plan
        check_pull_request!(worktree_path) if remote_plan && !remote_plan[:kept_reason] && !force

        out.puts "Stopping #{project}..."
        out.puts "  Worktree: #{worktree_path}"
        warn_about_notes(project, missing, out)

        if confirm && !force
          # Before the person answers; without a prompt, the step that could not end the items says it once.
          queue_warnings.each { |warning| out.puts "Warning: #{warning}" }
          answer = Prompt.ask(@input, out, confirmation_question(branch_plan, remote_plan), retry_flags: ["--force"], destructive: true)&.strip
          unless answer&.match?(/\Ay(es)?\z/i)
            out.puts "Cancelled."
            return
          end
        end

        stop_dev(worktree_path, out) unless missing
        # An item added, or a start made, while the prompt waited.
        refuse_queued_work!(project, force: cancel_queued)
        if missing
          out.puts "Checkout already gone; skipping worktree removal."
        else
          out.puts "Removing worktree..."
          begin
            @git.remove_worktree(worktree_path, force: force)
          rescue Workspace::UnsavedWorkError => e
            raise_unsaved_work!(project, worktree_path, e.unsaved)
          end
        end

        # Nothing that can fail or take long comes between these two: the items are recorded as cancelled for runs that
        # the second one ends.
        end_queue_items(project, also_removed, out)
        end_workflow_runs(project, out)
        finish_branch(branch_plan, force, out) if branch_plan
        finish_remote_branch(remote_plan, out) if remote_plan
        keep_missing_branch(project, out) if delete_branch && missing
        keep_remote_branch({}, "checkout_missing", "Kept remote branch: the checkout was already gone, so its upstream could not be read", out) if delete_remote && missing

        outcome ||= force ? "discarded" : "abandoned"
        # The session name lives in the config's `name:`, so read it before the config is removed.
        session_name = @tmux&.session_name_for(project)
        socket = @tmux&.socket_arguments(project)
        archive_task(project, outcome, out)
        clear_leftovers(project, out)
        yield project if block_given?
        remove_config(project, quiet: quiet)
        @project_settings.remove(project)
        @window_positions&.delete(project)
        # EventLog#record never raises.
        @event_log&.record(type: "worktree_finished", project: project, data: {"workspace" => project, "outcome" => outcome})

        out.puts "Killing session..."
        @stop_command.call([project], quiet: quiet, warn_inactive: warn_inactive, save_position: false, session_names: {project => session_name}.compact, socket_arguments: {project => socket}.compact)
        project
      end

      private

      # Git is asked only when the refusal could offer a pass, for an item whose start died.
      def pass_possible?(project, found)
        return true if found[:items].none? { |item| item["state"] == "starting" && item["queue"]["workspace"] }
        path = read_worktree_path(@project_config.config_path_for(project))
        !path.nil? && !@git.worktree_branch(path).nil?
      end

      # Deletes the config and render record inside the workspace's startup lock when one was given.
      def remove_config(name, **options)
        return @project_config.remove(name, **options) unless @locks
        @locks.hold_if_possible(name) { @project_config.remove(name, **options) }
      end

      # Names the branches the kill is set to delete, so the person sees them before saying yes.
      def confirmation_question(branch_plan, remote_plan)
        branches = []
        branches << "branch #{branch_plan[:branch]}" if branch_plan && branch_plan[:created] && !branch_plan[:kept_reason]
        branches << "remote branch #{remote_plan[:remote]}/#{remote_plan[:name]}" if remote_plan && !remote_plan[:kept_reason]
        return "Remove worktree and kill session? [y/N] " if branches.empty?
        "Remove worktree, delete #{branches.join(" and ")}, and kill session? [y/N] "
      end

      # Read before the worktree goes: its branch, the shared git directory to run git in (it works as the
      # repository for any layout, bare included), and whether `start` made the branch.
      def plan_branch_deletion(worktree_path)
        branch = @git.worktree_branch(worktree_path)
        return {kept_reason: "detached_head"} unless branch
        common_dir = @git.common_dir_from_files(worktree_path)
        return {branch: branch, kept_reason: "error"} unless common_dir
        {branch: branch, root: common_dir, created: @git.workspace_created_branch?(common_dir, branch)}
      end

      # Refuses before anything is removed: a branch with an open pull request, or one whose pull request
      # state cannot be read, keeps its remote copy unless the person forces. A checkout already gone is
      # not asked, as there is no upstream to read.
      def check_pull_request!(worktree_path)
        retry_with = {"flags" => ["--force"], "destructive" => true}
        branch = @git.worktree_branch(worktree_path)
        status = @pr_status&.call(worktree_path) || {"available" => false, "reason" => "unavailable"}
        if status["state"] == "OPEN"
          raise Workspace::Error.new("Branch #{branch} has an open pull request (#{status["url"] || "##{status["number"]}"}); not deleting its remote branch.\nClose or merge it, or rerun with --force (this also skips the unsaved-work check).",
            code: "open_pull_request", details: {"branch" => branch, "number" => status["number"], "url" => status["url"]}, retry_with: retry_with)
        elsif status["available"] == false
          details = {"branch" => branch, "reason" => status["reason"]}
          details["detail"] = status["detail"] if status["detail"]
          timeout = status["reason"] == "timeout"
          retry_with = {"flags" => [], "destructive" => false} if timeout
          message = if timeout
            "gh did not answer in time, so kill could not tell whether branch #{branch} has an open pull request; not deleting its remote branch.\nRun the same command again to retry, or rerun with --force (this also skips the unsaved-work check) to delete it anyway."
          else
            "Could not tell whether branch #{branch} has an open pull request (#{status["reason"]}); not deleting its remote branch.\nRerun with --force (this also skips the unsaved-work check) to delete it anyway."
          end
          raise Workspace::Error.new(message,
            code: "pull_request_status_unknown", details: details, retry_with: retry_with)
        end
      end

      # Read before the worktree goes and before the local delete drops the branch's config. Only an
      # upstream of the same name is deleted (a branch made from `--base origin/main` tracks main), never
      # the default branch, and only a branch start made unless the person forces.
      def plan_remote_deletion(worktree_path, branch_plan, force)
        branch = branch_plan[:branch]
        return {kept_reason: "detached_head"} unless branch
        return {name: branch, kept_reason: "error"} unless branch_plan[:root]
        return {name: branch, kept_reason: "no_remote"} if @git.remotes?(worktree_path) == false
        remote, merge = @git.upstream_config(worktree_path, branch)
        return {name: branch, kept_reason: "no_upstream"} if remote.nil? || remote == "." || merge.nil?
        name = merge.sub(%r{\Arefs/heads/}, "")
        return {name: name, remote: remote, kept_reason: "upstream_mismatch", branch: branch} unless name == branch
        return {name: name, remote: remote, kept_reason: "default_branch"} if name == @git.default_branch_name(worktree_path)
        return {name: name, remote: remote, kept_reason: "existed_before_start"} unless branch_plan[:created] || force
        # `git branch -d` checks a branch with an upstream against that upstream, so it can delete a pushed,
        # unmerged branch locally; deleting the remote copy too would lose the commits. The remote copy must
        # also hold nothing the local branch lacks, as commits pushed from elsewhere would go with it.
        return {name: name, remote: remote, kept_reason: "not_merged"} unless force || remote_merged?(worktree_path, branch, remote)
        {name: name, remote: remote, root: branch_plan[:root]}
      end

      def remote_merged?(worktree_path, branch, remote)
        @git.merged_into_base?(worktree_path, branch) == true &&
          @git.ancestor?(worktree_path, "refs/remotes/#{remote}/#{branch}", "refs/heads/#{branch}")
      end

      def keep_remote_branch(plan, reason, line, out)
        @remote_branch_result = {"name" => plan[:name], "remote" => plan[:remote], "deleted" => false, "kept_reason" => reason}
        out.puts line
      end

      # A remote that will not delete is a warning, never a failed kill.
      def finish_remote_branch(plan, out)
        name = plan[:name]
        case plan[:kept_reason]
        when "detached_head"
          return keep_remote_branch(plan, "detached_head", "Kept remote branch: the worktree's HEAD is detached", out)
        when "no_remote"
          return keep_remote_branch(plan, "no_remote", "Warning: kept remote branch #{name}: the repository has no remote", out)
        when "error"
          return keep_remote_branch(plan, "error", "Warning: could not find the repository of branch #{name}, so its remote branch was kept", out)
        when "no_upstream"
          return keep_remote_branch(plan, "no_upstream", "Warning: kept remote branch #{name}: it has no upstream", out)
        when "upstream_mismatch"
          return keep_remote_branch(plan, "upstream_mismatch", "Warning: kept remote branch #{plan[:remote]}/#{name}: it is the upstream of #{plan[:branch]}, not a branch of the same name", out)
        when "default_branch"
          return keep_remote_branch(plan, "default_branch", "Warning: kept remote branch #{plan[:remote]}/#{name}: it is the default branch", out)
        when "existed_before_start"
          return keep_remote_branch(plan, "existed_before_start", "Kept remote branch #{plan[:remote]}/#{name} (the branch existed before start; rerun with --force to delete it)", out)
        when "not_merged"
          return keep_remote_branch(plan, "not_merged", "Warning: kept remote branch #{plan[:remote]}/#{name}: it is not merged into the default branch, or has commits the local branch lacks (rerun with --force to delete it)", out)
        end
        remote = plan[:remote]
        status, message = @git.delete_remote_branch(plan[:root], remote, name)
        case status
        when :deleted
          @remote_branch_result = {"name" => name, "remote" => remote, "deleted" => true, "kept_reason" => nil}
          out.puts "Deleted remote branch #{remote}/#{name}"
        when :not_found
          keep_remote_branch(plan, "not_found", "Remote branch #{remote}/#{name} was already gone (nothing to delete)", out)
        else
          detail = (status == :timeout) ? "the remote did not answer in time" : message.to_s.strip
          keep_remote_branch(plan, (status == :timeout) ? "timeout" : "error", "Warning: could not delete remote branch #{remote}/#{name}: #{detail}", out)
        end
      end

      def keep_branch(name, reason, line, out, warning: false)
        @branch_result = {"name" => name, "deleted" => false, "kept_reason" => reason}
        out.puts "#{"Warning: " if warning}#{line}"
      end

      def keep_missing_branch(project, out)
        name = @task_store&.active_for(project)&.dig("branch")
        line = name ? "Kept branch #{name}: the checkout was already gone" : "Kept branch: the checkout was already gone"
        keep_branch(name, "checkout_missing", line, out)
      end

      # Runs against the shared git directory, as the worktree is gone. A refusal is a warning, never a failed kill.
      def finish_branch(plan, force, out)
        branch = plan[:branch]
        case plan[:kept_reason]
        when "detached_head"
          return keep_branch(nil, "detached_head", "Kept branch: the worktree's HEAD is detached", out)
        when "error"
          return keep_branch(branch, "error", "could not find the repository of branch #{branch}, so it was kept", out, warning: true)
        end
        return keep_branch(branch, "existed_before_start", "Kept branch #{branch} (it existed before start)", out) unless plan[:created]
        deleted, stderr = @git.delete_branch(plan[:root], branch, force: force)
        if deleted
          @branch_result = {"name" => branch, "deleted" => true, "kept_reason" => nil}
          out.puts "Deleted branch #{branch}"
        elsif stderr.to_s.match?(/not fully merged/i)
          @branch_result = {"name" => branch, "deleted" => false, "kept_reason" => "not_merged"}
          out.puts "Warning: kept branch #{branch}: not fully merged. Delete it with: git branch -D #{branch} (or rerun kill with --force)"
        else
          @branch_result = {"name" => branch, "deleted" => false, "kept_reason" => "error"}
          out.puts "Warning: kept branch #{branch}: git could not delete it: #{stderr.to_s.strip}"
        end
      end

      # Stops the dev environment this worktree holds, before its directory goes. One that cannot
      # be stopped is reported and the removal goes on, as the person asked for it.
      def stop_dev(worktree_path, out)
        return unless @dev
        result = @dev.down_when_held(working_dir: worktree_path)
        if result[:stopped]
          @dev_stopped = true
        elsif !result[:exit_code].zero?
          out.puts "Warning: the dev environment could not be stopped; it is still running. See: workspace dev status"
        end
      end

      # Before the worktree goes: afterwards its notes can no longer be counted.
      def warn_about_notes(project, missing, out)
        return if missing || !@notes
        @notes_inside_worktree = @notes.files_inside_worktree(name: project)
        out.puts "Warning: #{self.class.notes_sentence(@notes_inside_worktree)}" if @notes_inside_worktree
      end

      # Also without `cancel_queued`: the item of a run that ends here, and one added while git removed the worktree.
      def end_queue_items(project, also_removed, out)
        return unless @leftovers
        @queue_result = @leftovers.cancel_queued(project, ends_runs: true, **acting)
        self.class.queue_lines(@queue_result, also_removed: also_removed).each { |line| out.puts line }
      end

      # The worktree is already gone, so a task store that can't be written
      # must not stop the config, settings and session from being cleaned up.
      # WorkflowEngine#workspace_killed never raises.
      def end_workflow_runs(project, out)
        ended = @workflow_runs&.workspace_killed(project, **acting)
        return unless ended
        ended["cancelled"].each { |run| out.puts "Cancelled workflow run #{run}." }
        tell_failed_runs(ended["failed"], out) if ended["failed"].any?
      end

      # The resolved caller, as the engine records it on the runs it ends.
      def acting
        caller = @caller_identity.current
        {actor: caller.actor, via: caller.via}
      end

      # The item of such a run was recorded as cancelled just before, since the run was about to be.
      def tell_failed_runs(runs, out)
        queue = @queue_result || {items: [], runs_going: [], warnings: []}
        with_item = []
        others = []
        runs.each do |run|
          warning = "workflow run #{run} could not be ended (its run file may be malformed). If it holds a lock, free it with `workspace lock clear NAME`."
          item = queue[:items].find { |each| each["run_id"] == run && each["outcome"] == "cancelled" }
          if item
            with_item << {"run_id" => run, "id" => item["id"]}
            out.puts "Warning: #{warning} Its work queue item #{item["id"]} is recorded as cancelled, though the run may still be going."
          else
            others << warning
            out.puts "Warning: #{warning}"
          end
        end
        @queue_result = queue.merge(runs_failed: with_item, warnings: queue[:warnings] + others)
      end

      def archive_task(project, outcome, out)
        @task_store&.archive(project, outcome: outcome)
      rescue Workspace::Error => e
        out.puts "Warning: could not archive the task for #{project}: #{e.message}"
      end

      # After the runs end, so a cancelled run's items keep their `run_ended` reason. The collaborator never raises.
      def clear_leftovers(project, out)
        return unless @leftovers
        result = @leftovers.clear(project, reason: "workspace_killed", **acting)
        @leftovers_result = result.merge(queue: @queue_result)
        inbox = result[:inbox].to_i
        asks = result[:asks].to_i
        item_word = (inbox == 1) ? "item" : "items"
        question_word = (asks == 1) ? "question" : "questions"
        out.puts "Closed #{inbox} inbox #{item_word} and #{asks} #{question_word}." if inbox > 0 || asks > 0
        Array(result[:warnings]).each { |warning| out.puts "Warning: #{warning}" }
      end

      def raise_unsaved_work!(project, worktree_path, unsaved)
        message = if unsaved == :unknown
          "Could not check '#{project}' for unsaved work (git couldn't answer).\n" \
            "Not removing the worktree at #{worktree_path}.\n"
        else
          "'#{project}' has unsaved work at #{worktree_path}: #{Workspace::UnsavedWorkError.describe(unsaved)}.\n"
        end
        raise Workspace::UnsavedWorkError.new("#{message}Commit/push, or rerun with --force.#{force_ends_items(project)}", unsaved: unsaved)
      end

      def read_worktree_path(config_path)
        config = YAML.safe_load_file(config_path)
        config&.dig("root")
      rescue Psych::Exception
        raise Workspace::Error, "Corrupt config file: #{config_path}"
      end
    end
  end
end
