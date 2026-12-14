# frozen_string_literal: true

require "shellwords"

module Workspace
  # Finds a task list for `work-queue add`: in a file a person names (`--from`), or in a workflow run whose step wrote
  # a `tasks.json` (`--from-run`). A run's list is taken only while the run still stands by it, and always from the
  # evidence copy made as the step passed, with its hash checked, so it is found after the checkout is gone.
  class WorkQueueTaskListSource
    # The file name that makes a `produces` entry a task list.
    FILE = "tasks.json"

    # The attempt outcomes that answer whether a step accepts what it was given. The others (`checks_passed`, whose review
    # has not answered, `cancelled`, `interrupted`, `not_delivered`, none yet) say nothing.
    DECIDING = %w[passed failed overridden].freeze
    private_constant :DECIDING

    # The verdicts ({Found#verdict}) that stand against a list, each as the end of a sentence about the step.
    TURNED_DOWN = {
      failed: "failed and has not passed since",
      rejected: "was rejected at its gate",
      sent_back: "was sent back after it passed and has not reached its gate again"
    }.freeze
    private_constant :TURNED_DOWN

    # What a run's list was found as: the step that wrote it, the step's last attempt, the list's place in the
    # checkout, and that attempt's evidence entry for it (nil when the attempt has none).
    Found = Data.define(:run, :step, :attempt, :file, :entry) do
      # @return [String]
      def step_id = step["id"]

      # @return [Array<String>] every step id of the run's stored definition, in order
      def ids = run.definition_steps.map { |each| each["id"] }

      # @param id [String, nil]
      # @return [Array<String>] the step and the siblings of its `fan_out` group, or the step alone
      def group(id) = WorkflowDefinition.siblings_of(run.definition, id) || [id]

      # @return [Array<String>] the steps after the list's step and after its whole group
      def later = ids.drop(group(step_id).filter_map { |id| ids.index(id) }.max + 1)

      # @return [Array<String>] the steps before the list's step; its siblings run beside it, so they are left out
      def earlier = ids.first(ids.index(step_id)) - group(step_id)

      # What a step says of this list, the one reading the refusals and the warnings share. It is read from what the
      # step last decided, not from its state alone: a resume overwrites a failed state and may never get an answer.
      #
      # @param id [String] a step beside the list's step or after it
      # @return [Symbol] `:accepted` (a skipped step too), `:unanswered`, `:at_gate` (passed, and its gate waits), or one
      #   of {TURNED_DOWN}
      def verdict(id)
        state = run.step(id)&.state
        return :accepted if state == "skipped"
        decided = last_decision(id)
        gate = gate_of(id)
        return :failed if decided == "failed"
        return :rejected if gate["state"] == "rejected" && rejected_this?(id, gate)
        return :unanswered unless decided
        return (state == "passed") ? :accepted : :unanswered if gate["state"] == "approved" || !gated?(id)
        # The second try after a rejection drops the gate's record, so a gated step sent back after it passed can't be
        # told from a rejected one.
        gate.empty? ? :sent_back : :at_gate
      end

      # @return [Array<String>] the steps that can turn the list down and that the run is at or has still to reach: those
      #   of the current step's group and after; none when the run is completed
      def ahead = completed? ? [] : later.drop_while { |id| !group(run.current).include?(id) }

      # @return [Array<String>] the steps that can turn the list down and that the run left behind: the siblings of the
      #   list's step, and the later steps that are not {#ahead}
      def passed_over = group(step_id) - [step_id] + (later - ahead)

      # @return [Boolean] whether the run has ended, completed or not
      def ended? = RunLiveness::TERMINAL_STATES.include?(run.state)

      # @return [Boolean]
      def completed? = run.state == "completed"

      private

      # @return [Hash{String=>Object}] the step's gate as stored; empty when it has none
      def gate_of(id) = run.step(id)&.gate.then { |gate| gate.is_a?(Hash) ? gate : {} }

      def gated?(id) = !gate_of(id).empty? || run.definition_steps.any? { |step| step["id"] == id && step["gate"] }

      def beside?(id) = group(step_id).include?(id)

      # The outcome of the step's last attempt that decided about this list. An attempt of a later step that began before
      # the list was written judged an older one; a sibling begins beside the list's step, so its attempts all count.
      def last_decision(id)
        Array(run.step(id)&.attempts).reverse.find do |each|
          DECIDING.include?(each.outcome) && (beside?(id) || each.started_at.to_s >= attempt.started_at.to_s)
        end&.outcome
      end

      # Whether a rejection is of this list, not of an older one. A gate's time has whole seconds and an attempt's has
      # milliseconds, so both are cut to the second. A `reject --to` the list's step starts its new attempt in the same
      # second, and no later step can be rejected within the second the list's attempt began, so equal means older.
      def rejected_this?(id, gate) = beside?(id) || gate["at"].nil? || gate["at"].to_s[0, 19] > attempt.started_at.to_s[0, 19]
    end
    private_constant :Found

    READ_PROBLEMS = {
      "not_copied" => "no copy of it was kept",
      "missing" => "the copy kept of it is gone",
      "too_large" => "the copy kept of it is over #{WorkQueueTaskList::MAX_BYTES} bytes",
      "changed" => "the copy kept of it was changed after it was made",
      "invalid_name" => "the run names its copy by something that is not a plain file name",
      "no_evidence_directory" => "the run's evidence directory is gone"
    }.freeze
    private_constant :READ_PROBLEMS

    # @param catalog [Workspace::WorkflowCatalog] finds the workflow a task names
    # @param workflow_project [Workspace::WorkflowProject] names the project whose workflows a checkout reads first
    # @param run_store [Workspace::WorkflowRunStore]
    # @param evidence [Workspace::WorkflowEvidence]
    def initialize(catalog:, workflow_project:, run_store:, evidence:)
      @catalog = catalog
      @workflow_project = workflow_project
      @run_store = run_store
      @evidence = evidence
    end

    # @param path [String] the list's absolute path; a link to a file is followed, since a person named it
    # @param checkout [String] the directory the tasks' workflows are looked up from, as the queue's start does
    # @return [Array(WorkQueueTaskList, Array<Hash>)] the list and its warnings (none for a file)
    # @raise [Workspace::UsageError] when the path is not a file that can be read
    # @raise [Workspace::Error] code `invalid_task_list`
    def from_file(path, checkout:)
      [parse(read_file(path), label: path, origin: {"type" => "file", "path" => path}, checkout: checkout), []]
    end

    # @param run_id [String] a run, going or finished
    # @param checkout [String] the directory the tasks' workflows are looked up from; never the run's own
    # @return [Array(WorkQueueTaskList, Array<Hash{String=>Object}>)] the list and its warnings, each with `code`,
    #   `run_id`, `step` and `message`: `run_not_completed` (and `state`, and `turned_down_by` when a later step did)
    #   when later steps have not all finished, `failed_step_passed_over` (and `failed_steps`), `gate_passed_over` (and
    #   `gated_steps`) and `unanswered_step_passed_over` (and `unanswered_steps`) when the run went on past a step that
    #   failed, whose gate nobody approved or that gave no final answer, `copy_not_compared` (and `reviews`)
    #   when the list may have been edited between reviews and its file is gone
    # @raise [Workspace::Error] code `unknown_run`, `invalid_task_list`, or `task_list_unavailable` with `details` of
    #   `run_id`, `reason`, `step` (or `steps`), `copy` when there is a good copy a person can read and queue with
    #   `--from`, and `file` for `checkout_differs`
    def from_run(run_id, checkout:)
      found = find(@run_store.run(run_id))
      text, unread = @evidence.read(found.run.id, found.entry, max_bytes: WorkQueueTaskList::MAX_BYTES)
      copy = text && @evidence.copy_path(found.run.id, found.entry["name"]).first
      reason, why = refusal(found)
      refuse(found, reason, why, copy: copy) if reason
      refuse(found, unread, read_problem(found, unread)) unless text
      compared = compare_checkout(found)
      refuse(found, "checkout_differs", "the file in the checkout, #{shown(found.file)}, is not what the step passed with", copy: copy, file: found.file) if compared == :differs
      origin = {"type" => "run", "run_id" => found.run.id, "step" => found.step_id, "attempt" => found.attempt.n}
      [parse(text, label: "of run #{found.run.id} (step #{found.step_id})", origin: origin, checkout: checkout), warnings(found, compared)]
    end

    private

    def parse(text, label:, origin:, checkout:)
      project = nil
      looked = false
      find_workflow = lambda do |id|
        # Asked once, and only when a task names a workflow: the lookup can print a warning.
        project = @workflow_project.for_directory(checkout)&.project unless looked
        looked = true
        @catalog.find(id, project: project)
      end
      WorkQueueTaskList.parse(text, label: label, origin: origin, find_workflow: find_workflow)
    end

    # The sentence for a copy that could not be read. A copy that is gone from a run whose evidence was pruned says so,
    # and names the key that sets how many runs keep theirs.
    def read_problem(found, unread)
      if %w[missing no_evidence_directory].include?(unread) && @run_store.evidence_pruned_at(found.run.id)
        return "the copy kept of it was pruned with the run's evidence (see `workflows.archive.keep_evidence`)"
      end
      READ_PROBLEMS.fetch(unread, unread)
    end

    # One byte past the limit is enough for the parser to refuse the list. Opened without blocking, so a named pipe
    # with no writer is refused too and not waited on.
    def read_file(path)
      File.open(path, File::RDONLY | File::NONBLOCK) do |io|
        raise UsageError, "Can't read the task list #{shown(path)}: it is not a regular file." unless io.stat.file?
        io.binmode.read(WorkQueueTaskList::MAX_BYTES + 1) || ""
      end
    rescue Errno::ENOENT, Errno::ENOTDIR
      raise UsageError, "Can't read the task list #{shown(path)}: there is no such file."
    rescue SystemCallError => e
      raise UsageError, "Can't read the task list #{shown(path)}: #{shown(e.message.sub(/ @ .*\z/m, ""))}."
    end

    # The one list of a run, from the steps that ran and declare one.
    def find(run)
      places = run.definition_steps.flat_map do |step|
        next [] unless run.step(step["id"])&.last_attempt
        Array(step["produces"]).select { |each| each.is_a?(String) && File.basename(each) == FILE }.map { |each| [step, each] }
      end
      if places.empty?
        unavailable("No step of run #{run.id} that ran produces a #{FILE}, so it has no task list.", {"run_id" => run.id, "reason" => "none"})
      elsif places.size > 1
        named = places.map { |step, each| "#{step["id"]} (#{each})" }.join(", ")
        unavailable("Run #{run.id} has more than one #{FILE}: #{named}. Queue the one you want with `workspace work-queue add --from PATH`.",
          {"run_id" => run.id, "reason" => "ambiguous", "steps" => places.map { |step, _| step["id"] }.uniq})
      end
      step, name = places.first
      attempt = run.step(step["id"]).last_attempt
      file = File.join(run.artifacts_dir.to_s, name)
      entry = Array(attempt.evidence).find { |each| each.is_a?(Hash) && each["kind"] == "output" && each["source"] == file }
      Found.new(run: run, step: step, attempt: attempt, file: file, entry: entry)
    end

    # Why the run does not stand by its list, judged from the run alone: the first reason found, and its sentence.
    # A step that turns a list down leaves the list's own step `passed`, so that state alone proves nothing.
    #
    # @return [Array(String, String), nil]
    def refusal(found)
      run = found.run
      step = found.step_id
      state = run.step(step).state
      return ["step_not_passed", "step #{step} has not passed (it is #{state})"] unless state == "passed"
      gate = run.step(step).gate
      if gate || found.step["gate"]
        gate = gate.is_a?(Hash) ? gate["state"] : nil
        return ["gate_rejected", "it was rejected at the gate of step #{step}"] if gate == "rejected"
        return ["gate_waiting", "the gate of step #{step} is not approved"] unless gate == "approved"
      end
      outcome = found.attempt.outcome
      return ["attempt_overridden", "step #{step} went on only because a person accepted its guard stop, and the list may have been corrected after the copy was made"] if outcome == "overridden"
      return ["step_not_passed", "the last attempt of step #{step} did not pass (#{outcome || "it has not ended"})"] unless outcome == "passed"
      return ["run_not_past_step", "the run is at step #{run.current}, not past step #{step}"] unless found.completed? || found.later.include?(run.current)
      # The run was sent back and then forward again past the list's step, which did not run again. The stamps share
      # one format, UTC to the millisecond, so they compare as text.
      again = found.earlier.find { |id| run.step(id)&.last_attempt&.started_at.to_s > found.attempt.started_at.to_s }
      return ["earlier_step_ran_again", "step #{again} ran again after step #{step} wrote the list"] if again
      # While the run is running, a step tried again may still accept the list, and may be the one that asks for it; only
      # a step that reads failed (a sibling of one at work) counts. A run that stopped or ended stands by the last answers,
      # also those of steps further on than the one it was sent back to.
      against = found.ahead.find do |id|
        TURNED_DOWN.key?(found.verdict(id)) && (run.state != "running" || (found.group(run.current).include?(id) && run.step(id).state == "failed"))
      end
      against && ["later_step_failed", "step #{against}, which comes after it, #{TURNED_DOWN[found.verdict(against)]}"]
    end

    # A file still in the checkout may not be the one copied, as after an edit at the step's gate. A link, or one that
    # can't be read, can't be shown to be the same.
    #
    # @return [Symbol] `:same`, `:differs`, or `:gone`, which says nothing
    def compare_checkout(found)
      File.lstat(found.file)
      (WorkflowProduced.digest(found.file, max_bytes: WorkflowEvidence::MAX_BYTES)&.sha256 == found.entry["sha256"]) ? :same : :differs
    rescue Errno::ENOENT, Errno::ENOTDIR
      :gone
    rescue SystemCallError
      :differs
    end

    def refuse(found, reason, why, copy: nil, file: nil)
      run = found.run
      message = "The task list of run #{run.id} can't be queued: #{why}."
      if reason == "gate_waiting" && approvable?(found)
        message += " Approve it first: `workspace workflow approve #{run.id} --step #{found.step_id}`."
        copy = nil
      elsif copy
        message += " To queue it all the same, read the copy kept of it, #{shown(copy)}, then run `workspace work-queue add --from #{shown(Shellwords.escape(copy))}`."
      end
      unavailable(message, {"run_id" => run.id, "step" => found.step_id, "reason" => reason, "copy" => copy, "file" => file}.compact)
    end

    # `workflow approve` takes only a gate the run is at: one that a `resume --from` left behind, or one of a run that
    # has ended, can't be approved any more.
    def approvable?(found)
      !found.ended? && found.run.step(found.step_id).gate_waiting? &&
        found.group(found.step_id).include?(found.run.current)
    end

    def unavailable(message, details)
      raise Workspace::Error.new(message, code: "task_list_unavailable", details: details)
    end

    def warnings(found, compared)
      run = found.run
      step = found.step_id
      list = []
      unless found.completed?
        # An ended run can't turn the list down any more; the steps that might have never finished.
        rest = found.ended? ? "so not every step after #{step} checked its task list" : "and a later step could still turn its task list down"
        against = found.ahead.select { |id| %i[failed rejected].include?(found.verdict(id)) }
        rest += ", as #{against.join(", ")} did and has not taken back" if against.any?
        list << {"code" => "run_not_completed", "state" => run.state, "turned_down_by" => (against if against.any?),
                 "message" => "Run #{run.id} is not completed (#{run.state} at step #{run.current}), #{rest}."}.compact
      end
      over = found.passed_over.group_by { |id| found.verdict(id) }
      failed = over[:failed]
      gated = over.values_at(:rejected, :sent_back, :at_gate).compact.flatten
      unanswered = over[:unanswered]
      list << {"code" => "failed_step_passed_over", "failed_steps" => failed, "message" => "Run #{run.id} went on past #{failed.join(", ")}, which failed."} if failed
      list << {"code" => "gate_passed_over", "gated_steps" => gated, "message" => "Run #{run.id} went on past the gate of #{gated.join(", ")}, which was not approved."} if gated.any?
      if unanswered
        list << {"code" => "unanswered_step_passed_over", "unanswered_steps" => unanswered,
                 "message" => "Run #{run.id} went on past #{unanswered.join(", ")} before it gave a final answer on the task list of step #{step}."}
      end
      # The copy is made before the first review, and an author may edit the list between one and the next.
      reviews = Array(found.attempt.rounds).size
      if compared == :gone && reviews > 1
        list << {"code" => "copy_not_compared", "reviews" => reviews,
                 "message" => "The review of step #{step} in run #{run.id} took more than one try, and the task list's file is gone, so an edit made between them can't be seen: the list queued is the one from before the first."}
      end
      list.map { |each| {"run_id" => run.id, "step" => step}.merge(each) }
    end

    def shown(text) = TerminalText.escape(text)
  end
end
