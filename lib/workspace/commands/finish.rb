require "yaml"
require "json"

module Workspace
  module Commands
    # Finishes a worktree project: verifies its branch is clean and fully
    # pushed (optionally opening a PR with `gh`), then removes it the same
    # way Commands::Kill does. The local counterpart to a merge-and-cleanup
    # workflow, for agents that shouldn't depend on `gh` being configured.
    class Finish
      JSON_SCHEMA_VERSION = 1
      MARKER_FILE = ".workspace-project"

      # What `finish --force` skips besides the queue check, for the refusal over queued work.
      FORCE_SKIPS = "the clean-and-pushed checks, so changed or unpushed work is removed with the worktree"
      private_constant :FORCE_SKIPS

      # @param git [Workspace::Git] git operations
      # @param project_config [Workspace::ProjectConfig] config management
      # @param kill_command [Commands::Kill] kill command, reused for teardown
      # @param project_detector [Workspace::ProjectDetector] cwd-based project detection
      # @param output [IO] output stream for user-facing messages
      # @param error_output [IO] error output stream for warnings
      # @param input [IO] input stream (unused; accepted for interface symmetry with Kill)
      # @param pull_request [Commands::PullRequest, nil] looks up or opens the PR for `--pr`; built over the same
      #   collaborators when nil
      def initialize(git:, project_config:, kill_command:, project_detector:, output: $stdout, error_output: $stderr, input: $stdin, pull_request: nil)
        @git = git
        @project_config = project_config
        @kill_command = kill_command
        @project_detector = project_detector
        @output = output
        @error_output = error_output
        @input = input
        @pull_request = pull_request || PullRequest.new(git: git, project_config: project_config, project_detector: project_detector, output: output)
      end

      # Finishes a worktree project: checks it is clean and pushed and that no work
      # queue item stands in the way, optionally opens a PR, then tears it down via
      # Commands::Kill.
      #
      # @param project [String, nil] project/config name, or nil for the workspace +working_dir+ is in (its
      #   worktree marker, else the active workspace whose root holds it)
      # @param pr [Boolean] open (or look up) a PR with `gh` before cleanup
      # @param force [Boolean] skip the clean-and-pushed checks and remove the worktree even
      #   with changed or unpushed work, and end its work queue items instead of refusing over
      #   them; the recorded outcome then says what happened to the branch's work (+merged+,
      #   +pushed+ when every commit is on its upstream, else +discarded+)
      # @param json [Boolean] emit the documented JSON schema instead of plain text
      # @param working_dir [String] cwd to detect the project from, when project is nil
      # @yieldparam project [String] passed through to Commands::Kill#call: runs after
      #   the worktree is removed and before the config and session go
      # @return [Hash] {exit_code:} when json is true; the finished project name otherwise
      # @raise [Workspace::Error] if the worktree isn't clean/pushed, gh fails, it isn't a
      #   worktree project, or work queue items stand in the way (`queued_work`, or `item_starting`
      #   with force too; see {Commands::Kill#refuse_queued_work!}); reported instead when json is true
      def call(project = nil, pr: false, json: false, force: false, working_dir: Dir.pwd, &after_remove)
        return call_json(project, pr: pr, force: force, working_dir: working_dir, &after_remove) if json

        finish!(project, pr: pr, force: force, working_dir: working_dir, &after_remove)
      end

      private

      def call_json(project, pr:, force:, working_dir:, &after_remove)
        finished = finish!(project, pr: pr, force: force, working_dir: working_dir, quiet: true, &after_remove)
        document = {"schema_version" => JSON_SCHEMA_VERSION, "ok" => true, "project" => finished, "outcome" => @outcome, "pr_url" => @pr_url}
        document["dev_stopped"] = true if @kill_command.dev_stopped
        told = []
        if (held = @kill_command.notes_inside_worktree)
          document["notes_inside_worktree"] = held
          told << Commands::Kill.notes_sentence(held)
        end
        document.merge!(queue_facts(@kill_command.leftovers_result&.dig(:queue), told))
        @output.puts JSON.generate(document)
        {exit_code: 0}
      rescue Workspace::Error, SystemCallError, IOError => e
        # Set only once the worktree is removed. Before the kill it would be what an earlier call left.
        queue = @kill_command.queue_result if @kill_started
        raise unless queue || e.is_a?(Workspace::Error)
        document = Workspace::JsonEnvelope.from_exception(JSON_SCHEMA_VERSION, e)
        document["details"] = {**document["details"].to_h, "worktree_removed" => true, **queue_facts(queue)} if queue
        @output.puts JSON.generate(document)
        {exit_code: 1}
      end

      # @param queue [Hash, nil] what Kill did with the work queue items
      # @param told [Array<String>] warnings that come before the queue's
      # @return [Hash] `queue_cancelled`, `next_actions` and `warnings`, each only when there are any
      def queue_facts(queue, told = [])
        row = Commands::Kill.queue_row(queue)
        # Sentences only, as this document's `warnings` always were; `next_actions` says which runs are meant.
        warnings = told + row[:warnings].to_a.map { |warning| warning["message"] } + (queue ? queue[:warnings] : [])
        {"queue_cancelled" => row[:queue_cancelled], "next_actions" => row[:next_actions], "warnings" => (warnings if warnings.any?)}.compact
      end

      def finish!(project, pr:, working_dir:, force:, quiet: false, &after_remove)
        @pr_url = nil
        @outcome = nil
        @kill_started = false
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
        unless worktree_path && @git.worktree_exists?(worktree_path)
          raise Workspace::Error, "'#{project}' does not appear to be a worktree project."
        end

        check_clean_and_pushed!(project, worktree_path) unless force
        # Before any pull request is made. Kill checks again right before the removal, and its last step names the
        # queues that can't be read, so the warnings given here are not needed.
        @kill_command.refuse_queued_work!(project, force: force, force_skips: FORCE_SKIPS)

        open_pr!(project, worktree_path, quiet: quiet) if pr
        @outcome = if force
          forced_outcome(worktree_path)
        else
          merged_into_default?(worktree_path) ? "merged" : "pushed"
        end

        @output.puts "Finishing #{project}..." unless quiet
        # confirm: false skips Kill's prompt but keeps its unsaved-work check,
        # which Git#remove_worktree repeats right before removing: anything
        # committed or edited since the check above is refused, not deleted.
        # force skips those checks too: the person asked for it.
        begin
          @kill_started = true
          @kill_command.call(project, confirm: false, force: force, quiet: quiet, working_dir: working_dir, outcome: @outcome, &after_remove)
        rescue Workspace::UnsavedWorkError => e
          raise with_pull_request(Workspace::Error.new(
            "'#{project}' has unsaved work: #{e.summary}.\n" \
            "Not removing the worktree at #{worktree_path}. Commit and push, then rerun finish."
          ))
        rescue Workspace::Error => e
          # An item added, or a start made, since the check above.
          raise with_pull_request(e) if e.code == "item_starting"
          raise unless e.code == "queued_work"
          # Kill words its own --force, so the refusal is worded again for finish.
          found = {starting: [], items: e.details["items"], unreadable: e.details["unreadable"]}
          raise with_pull_request(Commands::Kill.queued_work_error(project, found, force_skips: FORCE_SKIPS))
        end
        project
      end

      # A refusal that came after `--pr` found or opened a pull request, which is told with it as nothing else will be.
      def with_pull_request(error)
        return error unless @pr_url
        Workspace::Error.new("#{error.message}\nA pull request exists: #{@pr_url}. Rerun finish without --pr to go on from here.",
          code: error.code, details: error.details.merge("pr_url" => @pr_url), retry_with: error.retry)
      end

      # Whether the worktree's branch is already on the default branch, by
      # {Git#merged_into_base?}'s one rule (local refs only, no fetch). A
      # squash or rebase merge leaves the commits off that branch, so it reads
      # as not merged; so does a detached HEAD or an answer git cannot give.
      def merged_into_default?(worktree_path)
        branch = @git.worktree_branch(worktree_path)
        return false if branch.nil?

        @git.merged_into_base?(worktree_path, branch) == true
      end

      # The outcome a forced finish records, from git facts alone: what happens to
      # the branch's work, since the clean-and-pushed check never ran and a set PR
      # url means only that a PR exists ({Commands::PullRequest#find_or_create} is
      # called without a block, so `--pr` never pushes). "merged" when the branch
      # is on the default branch, "pushed" when every commit is on its upstream,
      # else "discarded".
      def forced_outcome(worktree_path)
        return "merged" if merged_into_default?(worktree_path)

        upstream = @git.upstream_branch(worktree_path)
        if upstream && @git.commits_ahead_of_upstream(worktree_path) == 0
          "pushed"
        else
          "discarded"
        end
      end

      def check_clean_and_pushed!(project, worktree_path)
        changed = @git.changed_files_count(worktree_path)
        if changed.nil?
          raise Workspace::Error,
            "Could not check '#{project}' — git couldn't read its status.\n" \
            "Not touching the worktree at #{worktree_path}."
        end
        if changed > 0
          raise Workspace::Error,
            "'#{project}' has #{changed} changed file(s) at #{worktree_path}.\n" \
            "Commit or stash them before finishing, or rerun with --force to finish anyway.#{@kill_command.force_ends_items(project)}"
        end

        branch = @git.worktree_branch(worktree_path)
        if branch.nil?
          raise Workspace::Error,
            "'#{project}' is on a detached HEAD at #{worktree_path}.\n" \
            "Check out a branch first (git -C #{worktree_path} switch -c <branch>), push it, then rerun finish,\n" \
            "or rerun with --force to finish anyway.#{@kill_command.force_ends_items(project)}"
        end

        upstream = @git.upstream_branch(worktree_path)
        if upstream.nil?
          raise Workspace::Error,
            "'#{project}' branch '#{branch}' has no upstream.\n" \
            "Push it first: git -C #{worktree_path} push -u origin #{branch}, or rerun with --force to finish anyway.#{@kill_command.force_ends_items(project)}"
        end

        ahead = @git.commits_ahead_of_upstream(worktree_path)
        if ahead.nil?
          raise Workspace::Error, "Could not check '#{project}' — git couldn't compare '#{branch}' with #{upstream}."
        end
        if ahead > 0
          raise Workspace::Error,
            "'#{project}' branch '#{branch}' is #{ahead} commit(s) ahead of #{upstream}.\n" \
            "Push before finishing: git -C #{worktree_path} push, or rerun with --force to finish anyway.#{@kill_command.force_ends_items(project)}"
        end
      end

      def open_pr!(project, worktree_path, quiet:)
        result = @pull_request.find_or_create(worktree_path, label: project)
        @pr_url = result["url"]
        @output.puts((result["outcome"] == "existing") ? "PR already exists: #{@pr_url}" : @pr_url) unless quiet
      rescue Workspace::Error => e
        raise unless e.code == "gh_unavailable"

        if e.details["reason"] == "missing"
          @output.puts "gh is not installed; skipping PR creation." unless quiet
        else
          raise Workspace::Error, "Could not open a PR for '#{project}': #{e.details["detail"]}"
        end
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
