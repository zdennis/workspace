module Workspace
  module Commands
    # Removes worktree-backed workspace projects whose associated GitHub PR is
    # closed or merged. Scans all tmuxinator configs and state entries, checks
    # each project's PR state via the `gh` CLI, and offers bulk removal with
    # optional dry-run and force modes.
    class Prune
      # PR states that make a project eligible for pruning.
      ELIGIBLE_PR_STATES = %w[CLOSED MERGED].freeze

      # @param state [Workspace::State] state persistence
      # @param project_config [Workspace::ProjectConfig] tmuxinator config management
      # @param project_settings [Workspace::ProjectSettings] per-project settings management
      # @param git [Workspace::Git] git operations
      # @param stop_command [Workspace::Commands::Stop] pre-built stop command for session teardown
      # @param event_log [Workspace::EventLog, nil] records `worktree_finished` (outcome `pruned`) for each removed project
      # @param tmux [Workspace::Tmux, nil] reads a project's session name before its config is removed; nil uses the config name
      # @param pull_requests [#usable?, #status_for] answers whether `gh` is authenticated and the `{number:, url:, state:}` (or nil) of a branch's pull request
      # @param locks [Workspace::NameMigration, nil] the config is deleted inside the workspace's startup lock
      #   ({NameMigration#hold_if_possible}), so `template apply` never writes it back; nil deletes without it
      # @param daemon_stopper [#call, nil] `(name:)` stops the workspace's agent daemon, in state or not; nil skips
      # @param leftovers [#queued_work, #cancel_queued, #clear, nil] a {Workspace::WorkspaceLeftovers}: says which work
      #   queue items stand in the way of a removal, ends them once the worktree is removed, and closes the project's
      #   open inbox items and questions; nil leaves all three stores alone
      # @param output [IO] output stream for user-facing messages
      # @param error_output [IO] where a daemon that could not be stopped is warned about
      # @param input [IO] input stream for interactive prompts
      def initialize(state:, project_config:, project_settings:, git:, stop_command:, event_log: nil, tmux: nil, pull_requests: GhPullRequests.new(git: git), locks: nil, daemon_stopper: nil, leftovers: nil, caller_identity: CallerIdentity::Person.new, output: $stdout, error_output: $stderr, input: $stdin)
        @caller_identity = caller_identity
        @pull_requests = pull_requests
        @tmux = tmux
        @locks = locks
        @state = state
        @project_config = project_config
        @project_settings = project_settings
        @git = git
        @stop_command = stop_command
        @event_log = event_log
        @daemon_stopper = daemon_stopper
        @leftovers = leftovers
        @output = output
        @error_output = error_output
        @input = input
      end

      # Detects projects eligible for pruning, prints a summary table, prompts
      # for confirmation (unless --force), and removes them.
      #
      # @param dry_run [Boolean] print table but make no changes
      # @param force [Boolean] skip confirmation prompt, and remove a candidate's
      #   worktree even if it has unsaved work or work queue items, which are ended
      # @return [Array<String>] names of pruned (or would-be-pruned) projects
      # @raise [Workspace::Error] when a candidate was skipped, after the others were removed
      def call(dry_run: false, force: false, names: [])
        @state.load

        candidates = detect_candidates
        candidates = select_named(candidates, names) if names.any?

        if candidates.empty?
          @output.puts "No projects eligible for pruning found."
          return []
        end

        print_table(candidates)

        if dry_run
          previews = candidates.to_h { |c| [c[:project], preview(c, force: force)] }
          removed = with_outcome(previews, "would_remove")
          previews.each { |project, result| print_preview(project, result, removed) }
          @output.puts "\n(dry run — no changes made)"
          return removed
        end

        unless force
          answer = Prompt.ask(@input, @output, "\nRemove these #{candidates.size} project(s)? [y/N] ", retry_flags: ["--force"], destructive: true)&.strip
          unless answer&.match?(/\Ay(es)?\z/i)
            @output.puts "Cancelled."
            return []
          end
        end

        results = remove_all(candidates, force: force) { |project, result| print_skip(project, result) }
        removed = with_outcome(results, "removed")
        skipped = results.keys - removed
        @state.save

        summary = "Pruned #{removed.size} project(s)."
        summary += " Skipped #{skipped.size}: #{skipped.join(", ")}." if skipped.any?
        @output.puts summary

        if skipped.any?
          raise Workspace::Error,
            ["#{skipped.size} project(s) were skipped: #{skipped.join(", ")}.", *ways_out(results.slice(*skipped))].join("\n")
        end

        removed
      end

      # The structured form of {#call} for `--json`: scans, then removes the
      # selected candidates (all of them when `names` is empty) without asking
      # for confirmation. The unsaved-work and work queue checks still run unless `force`.
      #
      # @param dry_run [Boolean] report `would_remove` rows and change nothing
      # @param force [Boolean] remove a candidate even if it has unsaved work or work queue items, which are ended
      # @param names [Array<String>] workspaces to prune; empty selects every candidate
      # @return [Array<Hash>] one row per candidate, plus a failed row per name that is no
      #   candidate; keys "name", "branch", "reason", "outcome", "error", "message",
      #   "pr_number", "pr_url", and for work queue items what applies of "queue_items" (those that stand in the
      #   way), "queue_cancelled" (those ended), "warnings" and "next_actions"
      # @yieldparam warning [String] a sentence about a work queue that can't be read, or an item that could not be
      #   ended
      def call_structured(dry_run: false, force: false, names: [], &warn)
        @state.load
        candidates = detect_candidates
        names = names.uniq { |n| n.downcase }
        wanted = names.map(&:downcase)
        selected = candidates.select { |c| wanted.empty? || wanted.include?(c[:project].downcase) }

        results = if dry_run
          selected.to_h { |c| [c[:project], preview(c, force: force)] }
        else
          begin
            remove_all(selected, force: force)
          ensure
            @state.save
          end
        end
        removed = with_outcome(results, "removed")
        rows = candidates.map { |c| selected.include?(c) ? result_row(c, results[c[:project]], removed, &warn) : structured_row(c, "not_selected") }
        known = candidates.map { |c| c[:project].downcase }
        names.reject { |n| known.include?(n.downcase) }.each do |missing|
          rows << {"name" => missing, "branch" => nil, "reason" => nil, "outcome" => "failed", "error" => "not_prunable",
                   "message" => "#{missing} is not a prune candidate.", "pr_number" => nil, "pr_url" => nil}
        end
        rows
      end

      private

      # Deletes the config and render record inside the workspace's startup lock when one was given.
      def remove_config(name, **options)
        return @project_config.remove(name, **options) unless @locks
        @locks.hold_if_possible(name) { @project_config.remove(name, **options) }
      end

      # @param candidates [Array<Hash>]
      # @param names [Array<String>]
      # @return [Array<Hash>] the candidates named, ignoring case
      def select_named(candidates, names)
        wanted = names.map(&:downcase)
        missing = wanted - candidates.map { |c| c[:project].downcase }
        if missing.any?
          raise Workspace::Error.new("Not a prune candidate: #{missing.join(", ")}", code: "not_prunable", details: {names: missing})
        end
        candidates.select { |c| wanted.include?(c[:project].downcase) }
      end

      # @param results [Hash{String => Hash}] results by project
      # @return [Array<String>] the projects with that outcome
      def with_outcome(results, outcome) = results.select { |_, result| result[:outcome] == outcome }.keys

      # The row of a {#preview} or {#try_remove} result, whose queue warnings go to the block.
      #
      # @param removed [Array<String>] every project the command removed
      def result_row(candidate, result, removed, &warn)
        result[:warnings].each(&warn) if warn
        extra = result[:row].to_h.merge(Kill.queue_row(result[:ended], gone: removed))
        structured_row(candidate, result[:outcome], error: result[:error], message: result[:message]).merge(extra.transform_keys(&:to_s))
      end

      def structured_row(candidate, outcome, error: nil, message: nil)
        reason = (candidate[:pr_state] == "GONE") ? "directory_gone" : candidate[:pr_state].to_s.downcase
        {"name" => candidate[:project], "branch" => candidate[:branch], "reason" => reason, "outcome" => outcome,
         "error" => error, "message" => message, "pr_number" => candidate[:pr_number], "pr_url" => candidate[:pr_url]}
      end

      # Builds the list of projects eligible for pruning.
      #
      # @return [Array<Hash>] candidate hashes with keys :project, :worktree_path,
      #   :branch, :pr_number, :pr_url, :pr_state
      def detect_candidates
        all_projects = (@project_config.available_projects + @state.keys).uniq
        gh_checked = false
        gh_available = nil
        candidates = []

        @output.puts "Scanning #{all_projects.size} workspace(s)...\n\n"

        all_projects.each do |project|
          @output.print "  #{project}: "

          root = @project_config.project_root_for(project)

          if root.nil?
            @output.puts "skipped (no config root)"
            next
          end

          unless File.directory?(root)
            @output.puts "eligible (directory gone)"
            candidates << {project: project, worktree_path: root, branch: nil, pr_number: nil, pr_url: nil, pr_state: "GONE"}
            next
          end

          unless @git.linked_worktree?(root)
            @output.puts "skipped (not a worktree)"
            next
          end

          branch = @git.worktree_branch(root)
          if branch.nil?
            @output.puts "skipped (detached HEAD)"
            next
          end

          unless gh_checked
            gh_available = @pull_requests.usable?
            gh_checked = true
            unless gh_available
              @output.puts ""
              @output.puts "Warning: `gh` is not authenticated or not installed. Cannot check PR states. Skipping all worktree projects."
            end
          end

          unless gh_available
            @output.puts "skipped (gh unavailable)"
            next
          end

          pr = @pull_requests.status_for(branch, root)
          if pr.nil?
            @output.puts "skipped (no PR found for #{branch})"
            next
          end

          if ELIGIBLE_PR_STATES.include?(pr[:state])
            @output.puts "#{pr[:state]} — eligible"
            candidates << {
              project: project,
              worktree_path: root,
              branch: branch,
              pr_number: pr[:number],
              pr_url: pr[:url],
              pr_state: pr[:state]
            }
          else
            @output.puts "#{pr[:state]} — skipped"
          end
        end

        @output.puts ""
        candidates
      end

      # Prints a candidate list showing what will be pruned.
      #
      # @param candidates [Array<Hash>] list of candidate hashes
      # @return [void]
      def print_table(candidates)
        @output.puts "The following #{candidates.size} workspace(s) will be pruned:\n"

        candidates.each do |c|
          @output.puts "  #{c[:project]}"

          if c[:branch]
            @output.puts "    branch:  #{c[:branch]}"
          else
            @output.puts "    branch:  —"
          end

          if c[:pr_number]
            @output.puts "    PR ##{c[:pr_number]}: #{c[:pr_state]}  (#{c[:pr_url]})"
          else
            @output.puts "    PR:      —"
          end

          path_note = File.directory?(c[:worktree_path]) ? "" : "  (directory gone)"
          @output.puts "    path:    #{c[:worktree_path]}#{path_note}"

          @output.puts ""
        end
      end

      # What {#try_remove} would do, without removing anything.
      #
      # @return [Hash] a skip as {#try_remove} gives it, or :outcome "would_remove" with :items (the work queue items
      #   that would be ended), :row and :warnings
      def preview(candidate, force:)
        project = candidate[:project]
        found = queued_work(project)
        unsaved_skip(candidate, found, force: force) || queued_skip(candidate, found, force: force) ||
          {outcome: "would_remove", items: found[:items], row: found[:items].any? ? {queue_items: found[:items]} : {}, warnings: Kill.queue_warnings(project, found)}
      end

      # @param removed [Array<String>] every project the command would remove
      def print_preview(project, result, removed)
        return print_skip(project, result) unless result[:outcome] == "would_remove"
        print_for(project, Kill.queue_plan_lines(result[:items], removed: removed, ends_runs: false) + result[:warnings].map { |warning| "Warning: #{warning}" })
      end

      # Prints why a project was skipped; nothing for one that was removed, which has told its own.
      def print_skip(project, result)
        return unless result[:message]
        result[:message].each_line(chomp: true) { |line| @output.puts "  #{line}" }
        print_for(project, result[:warnings].map { |warning| "Warning: #{warning}" })
      end

      def print_for(project, lines)
        lines.each { |line| @output.puts "  #{project}: #{line}" }
      end

      # This command ends no workflow run, so an item whose run is going stands in the way wherever the run is.
      def queued_work(project)
        @leftovers ? @leftovers.queued_work(project, ends_runs: false) : {items: [], starting: [], unreadable: []}
      end

      # @param found [Hash] what {#queued_work} gave for the candidate
      # @return [Hash, nil] the skip for unsaved work, or nil when there is none or +force+ skips the check
      def unsaved_skip(candidate, found, force:)
        return if force || !@git.worktree_exists?(candidate[:worktree_path])
        unsaved = @git.unsaved_work(candidate[:worktree_path])
        unsaved_result(candidate, unsaved, found) if unsaved
      end

      def unsaved_result(candidate, unsaved, found)
        {outcome: "skipped_unsaved", error: (unsaved == :unknown) ? "unsaved_unknown" : "unsaved_work", message: skip_message(candidate, unsaved, found),
         warnings: Kill.queue_warnings(candidate[:project], found)}
      end

      # @return [Hash, nil] the skip for work queue items, or nil when none stands in the way; +force+ leaves only a
      #   start that is under way
      def queued_skip(candidate, found, force:)
        project = candidate[:project]
        # A directory that is gone has no branch here, and any other candidate has one.
        pass = !candidate[:branch].nil?
        error = Kill.queued_work_error(project, found, force: force, pass: pass)
        return unless error
        items, actions = error.details.values_at("items", "next_actions")
        # The message names the workspace's own queue when that can't be read.
        others = (error.code == "queued_work") ? found[:unreadable].reject { |each| each["queue"]["workspace"] } : found[:unreadable]
        {outcome: "skipped_queued", error: error.code, message: queued_message(project, Kill.queued_work_lines(project, found, pass: pass), found, error.code, actions),
         row: {queue_items: items, next_actions: actions}, warnings: Kill.queue_warnings(project, found.merge(unreadable: others))}
      end

      # The ways out are worded here, as `prune` ends no run and its --force without --name is for every candidate.
      def queued_message(project, said, found, code, actions)
        lines = ["Skipped #{project}: #{said.first}", *said.drop(1)]
        return [*lines, "Retry once the start has landed. --force does not skip this."].join("\n") if code == "item_starting"
        lines.push("To clear the way, run:", *Kill.command_lines(actions)) if actions.any?
        ends = found[:items].any? ? "queued items are cancelled, and a run that is going is not ended, not even one in '#{project}' itself" : "it is removed without looking at that queue"
        lines << "#{actions.any? ? "Or rerun" : "Rerun"} with --force --name #{project}: #{ends}. --force also skips the prompt and the unsaved-work check."
        lines.join("\n")
      end

      # @param results [Hash{String => Hash}] the result of each skipped project
      # @return [Array<String>] a line for each reason they were skipped, saying what to do about it
      def ways_out(results)
        by = results.keys.group_by { |project| (results[project][:outcome] == "skipped_queued") ? results[project][:error] : results[project][:outcome] }
        # By name, as --force alone is for every candidate.
        force = by.transform_values { |projects| "--force #{projects.map { |project| "--name #{project}" }.join(" ")}" }
        by = by.transform_values { |projects| projects.join(", ") }
        lines = []
        lines << "Commit/push the unsaved work of #{by["skipped_unsaved"]}, or rerun with #{force["skipped_unsaved"]}." if by["skipped_unsaved"]
        lines << "Clear the work queue of #{by["queued_work"]} as said above, or rerun with #{force["queued_work"]}, which ends its items and also skips the unsaved-work check." if by["queued_work"]
        lines << "Retry #{by["item_starting"]} once the start of its work queue item has landed; --force does not skip this." if by["item_starting"]
        lines << "The worktree of #{by["failed"]} could not be removed, for the reason given above." if by["failed"]
        lines
      end

      # Removes each candidate that nothing stands in the way of. The runs left going are named once all are done, also
      # when one raised, be it in a late step of its own: only then is it known which of their workspaces this command
      # removed.
      #
      # @yieldparam project [String]
      # @yieldparam result [Hash] what {#try_remove} gave for it
      # @return [Hash{String => Hash}] the results by project
      def remove_all(candidates, force:)
        results = {}
        # The runs left going by each candidate whose worktree is gone, also by one that has no result.
        going = {}
        candidates.each do |candidate|
          results[candidate[:project]] = try_remove(candidate, going, force: force)
          yield candidate[:project], results[candidate[:project]] if block_given?
        end
        results
      ensure
        going.each do |project, runs|
          print_for(project, Kill.queue_lines({items: [], runs_going: runs, warnings: []}, gone: going.keys))
        end
      end

      # Removes a candidate project: its worktree, tmuxinator config,
      # project settings and state entry, then stops its session last (see
      # Commands::Kill#call for why). Git#remove_worktree checks for unsaved
      # work right before removing, unless force is set; a candidate with
      # unsaved work, or whose removal git refuses, is skipped and reported,
      # and nothing else of it is touched. So is one with work queue items that
      # stand in the way; unsaved work is named first when it has both, as `kill`
      # does. The items end straight after the worktree is removed, so that the
      # agent daemon does not start one in a checkout that is gone.
      #
      # @param candidate [Hash] a candidate hash from detect_candidates
      # @param going [Hash{String => Array}] where {#end_queue_items} leaves the project's runs left going
      # @param force [Boolean] remove even if the worktree has unsaved work or the
      #   project has work queue items, unless one is being started right now
      # @return [Hash] :outcome ("removed", "skipped_unsaved", "skipped_queued" or
      #   "failed"); for a skip also :error (a code), :message and :row, what work
      #   queue items add to a structured row; for a removal :ended, what
      #   {WorkspaceLeftovers#cancel_queued} gave; and :warnings about queues
      def try_remove(candidate, going, force:)
        path = candidate[:worktree_path]
        project = candidate[:project]
        found = queued_work(project)
        queued = queued_skip(candidate, found, force: force)
        return unsaved_skip(candidate, found, force: force) || queued if queued

        if @git.worktree_exists?(path)
          begin
            @git.remove_worktree(path, force: force)
          rescue Workspace::UnsavedWorkError => e
            return unsaved_result(candidate, e.unsaved, found)
          rescue Workspace::Error => e
            return {outcome: "failed", error: "prune_remove_failed", message: "Skipped #{project}: #{e.message}", warnings: Kill.queue_warnings(project, found)}
          end
        end

        ended = end_queue_items(project, going)
        session_name = @tmux&.session_name_for(project)
        socket = @tmux&.socket_arguments(project)
        remove_config(project)
        @project_settings.remove(project)
        # EventLog#record never raises.
        @event_log&.record(type: "worktree_finished", project: project, data: {"workspace" => project, "outcome" => "pruned"})
        clear_leftovers(project)
        in_state = @state[project]
        @stop_command.call([project], session_names: {project => session_name}.compact, socket_arguments: {project => socket}.compact) if in_state
        # Stop stops the daemon of a project it ran for; one that was not in state gets it here.
        stop_agent_daemon(project) unless in_state
        # Stop already removed a live entry; deleting again would log a second state_removed.
        @state.delete(project) if @state[project]
        {outcome: "removed", ended: ended, warnings: ended ? ended[:warnings] : []}
      end

      # Also without `force`: an item whose run has ended, and one added while git removed the worktree.
      def end_queue_items(project, going)
        return unless @leftovers
        ended = @leftovers.cancel_queued(project, ends_runs: false, **acting)
        going[project] = ended[:runs_going]
        print_for(project, Kill.queue_lines(ended.merge(runs_going: [])))
        ended
      end

      # The resolved caller, as the leftovers record it on the items they end.
      def acting
        caller = @caller_identity.current
        {actor: caller.actor, via: caller.via}
      end

      # The collaborator never raises. Lines go through the output, which `--json` diverts to stderr.
      def clear_leftovers(project)
        return unless @leftovers
        result = @leftovers.clear(project, reason: "workspace_pruned", **acting)
        inbox = result[:inbox].to_i
        asks = result[:asks].to_i
        item_word = (inbox == 1) ? "item" : "items"
        question_word = (asks == 1) ? "question" : "questions"
        @output.puts "  Closed #{inbox} inbox #{item_word} and #{asks} #{question_word}." if inbox > 0 || asks > 0
        Array(result[:warnings]).each { |warning| @output.puts "  Warning: #{warning}" }
      end

      # Stops the workspace's agent daemon from its name, so it goes whether or not the workspace was in state.
      # A refusal or timeout is a warning on the error stream, never a failure.
      def stop_agent_daemon(project)
        return unless @daemon_stopper
        result = @daemon_stopper.call(name: project)
        notice = result.notice(project)
        @output.puts notice if notice
        warning = result.warning(project)
        Warn.puts(@error_output, warning) if warning
      end

      # @param candidate [Hash] the skipped candidate hash
      # @param unsaved [Hash, Symbol] the :unsaved_work result (a Hash, or :unknown)
      # @param found [Hash] what {#queued_work} gave, as `--force` ends those items too
      # @return [String] a one-line notice that a candidate was skipped due to unsaved work
      def skip_message(candidate, unsaved, found)
        also = Kill.force_ends_sentence(found[:items])
        if unsaved == :unknown
          "Skipped #{candidate[:project]}: git couldn't check #{candidate[:worktree_path]} for unsaved work. Rerun with --force --name #{candidate[:project]} to remove it anyway.#{also}"
        else
          branch = unsaved[:branch] || "HEAD"
          "Skipped #{candidate[:project]}: #{unsaved[:changed_files]} changed file(s) and " \
            "#{unsaved[:unpushed_commits]} unpushed commit(s) on #{branch}. Commit/push, or rerun with --force --name #{candidate[:project]}.#{also}"
        end
      end
    end
  end
end
