module Workspace
  # Pure reads of one work queue item Hash: what it runs in one line and the next actions it offers.
  module WorkQueueItem
    # Why an item is held whose run gave up and left work, or anything else unexpected, in its checkout.
    FAILED_WORK = "failed_work_on_branch"

    # A character, whitespace, another character: what `go` reads as a sentence and not as a ref.
    SENTENCE = /[^[:space:]][[:space:]]+[^[:space:]]/

    # @param item [Hash] a pending item
    # @return [Boolean] whether a pass may start it: it is `queued` and not on hold (`on_hold` is set)
    def self.startable?(item) = item["state"] == "queued" && !item["on_hold"]

    # @param entries [Array<Hash>] items of one queue, pending and finished
    # @return [Array<String>] the workspaces of the worktrees made for them
    def self.made_workspaces(entries) = entries.filter_map { |each| each.dig("checkout", "workspace") }

    # @param item [Hash] a `go` item
    # @return [Boolean] whether its argument is text: `--text` was given, or it is a sentence, which `go` reads as text
    def self.text?(item)
      spec = item["spec"] || {}
      spec["text"] ? true : !!spec["argument"]&.match?(SENTENCE)
    end

    # What an edit of a queued item makes of its `spec` and `on_fail`. Inputs merge by key; `prompt` is a
    # `workflow` item's prompt and a `go` item's text.
    #
    # @param item [Hash]
    # @param prompt [String, nil] the new text
    # @param inputs [Hash{String=>String}] inputs to set; the others stay
    # @param on_fail [String, nil] `stop` or `continue`
    # @return [Array(Hash, String)] the new spec and `on_fail`; the item is not changed
    # @raise [Workspace::Error] `item_not_editable` for a `go` item whose argument is a ref (`details.reason` `ref`) or
    #   that has a checkout (`checkout`), when `prompt` is given
    # @raise [Workspace::UsageError] when the new text of a `go` item is one word: `go` would read it as a ref, or with `--text` refuse it
    def self.edited(item, prompt: nil, inputs: {}, on_fail: nil)
      spec = (item["spec"] || {}).dup
      unless prompt.nil?
        if item["kind"] == "go"
          refuse_text!(item, prompt)
          spec["argument"] = prompt
        else
          spec["prompt"] = prompt
        end
      end
      spec["inputs"] = (spec["inputs"] || {}).merge(inputs) unless inputs.empty?
      [spec, on_fail || item["on_fail"]]
    end

    # @api private
    def self.refuse_text!(item, prompt)
      reason = if !text?(item) then "ref"
      elsif item["checkout"] then "checkout"
      end
      if reason
        why = (reason == "ref") ? "its argument names a ticket, pull request or branch, so another text makes a different item" : "its start already chose a checkout and workflow from the old text"
        raise Workspace::Error.new("Item #{item["id"]} can't take a new prompt: #{why}. Remove the item and add it again.",
          code: "item_not_editable", details: {id: item["id"], reason: reason})
      end
      return if prompt.match?(SENTENCE)
      raise Workspace::UsageError, "A go item's new text must be a sentence: `go` reads one word as a ticket, pull request or branch, and refuses it with --text."
    end

    # What an item runs, in one line: a workflow item's workflow, ref and prompt, a go item's argument, text and workflow,
    # with runs of whitespace and control characters made one space.
    #
    # @param item [Hash]
    # @return [String]
    def self.summary(item)
      spec = item["spec"] || {}
      text = case item["kind"]
      when "workflow" then [spec["workflow"], spec["ref"], spec["prompt"]].compact.join(" ")
      when "go" then [spec["argument"], spec["text"], spec["workflow"]].compact.join(" ")
      else spec.to_s
      end
      text.gsub(/[[:space:][:cntrl:]]+/, " ")
    end

    # The next actions one item offers, as {NextAction} entries: what a person can do with it now.
    #
    # @param item [Hash]
    # @param flags [Array<String>] the flags that address the item's queue: `["--name", WORKSPACE]` or `["--project", NAME]`
    # @return [Array<Hash>]
    def self.item_actions(item, flags)
      run_id = item.dig("result", "run_id")
      name = flags
      case item["state"]
      when "queued"
        rm = NextAction.build("work-queue rm", item["id"], *name)
        if item["on_hold"] then [NextAction.build("work-queue release", item["id"], *name), rm]
        else [rm, NextAction.build("work-queue hold", item["id"], *name)]
        end
      when "starting" then [NextAction.build("work-queue status", *name)]
      else
        skip = (item["state"] == "held") ? [NextAction.build("work-queue skip", item["id"], *name)] : []
        resume = cleared?(item) ? [NextAction.build("work-queue resume", *name)] : []
        [*resume, (run_action(item) if run_id), *skip, NextAction.build("work-queue cancel", item["id"], *name)].compact
      end
    end

    # @param item [Hash]
    # @return [Boolean] whether the item is still held for what its failed run left though nothing is in the way any
    #   more, so that resuming the queue makes it go on
    def self.cleared?(item) = item["reason"] == FAILED_WORK && item.dig("detail", "problem") == "cleared"

    # What a person does next about the run of a started item: approve the gate it is held at, naming the step when the
    # item's detail does (`workflow approve RUN` alone reads the run's current step only), else read its status.
    #
    # @param item [Hash] an item with a run
    # @return [Hash] a {NextAction} entry
    def self.run_action(item)
      run_id = item.dig("result", "run_id")
      return NextAction.build("workflow status", run_id) unless item["reason"] == "gate"
      step = item.dig("detail", "step")
      NextAction.build("workflow approve", run_id, *(step ? ["--step", step] : []))
    end

    # What a held item's detail says is in the way, as one sentence a person can act on; nil when the item
    # carries no detail this reads. Subjects, paths, branch names and step ids go through {TerminalText}, and a
    # part the detail lacks is left out of the sentence.
    #
    # @param item [Hash] an item or an item row: `reason`, `detail` and the run id (`run_id` or `result.run_id`)
    # @param flags [Array<String>] the flags that address the item's queue in a command the sentence offers:
    #   `["--name", WORKSPACE]` or `["--project", NAME]`; none for the working directory's workspace
    # @return [String, nil]
    def self.detail_text(item, flags: [])
      detail = item["detail"]
      return nil unless detail.is_a?(Hash)
      case item["reason"]
      when FAILED_WORK then branch_text(detail, flags)
      when "gate" then gate_text(detail, item["run_id"] || item.dig("result", "run_id"))
      end
    end

    # @api private
    def self.gate_text(detail, run_id)
      return nil unless detail["step"].is_a?(String) && !detail["step"].empty?
      step = TerminalText.escape(detail["step"])
      approve = run_id ? "; approve it with `workspace workflow approve #{run_id} --step #{step}`" : ""
      "Step #{step} waits at its gate#{approve}."
    end

    # @api private
    def self.branch_text(detail, flags)
      text = case detail["problem"]
      when "cleared" then return "The checkout is clear; `#{["workspace work-queue resume", *flags].join(" ")}` goes on."
      when "unreadable" then "Git could not be read in the checkout."
      when "operation" then "A #{present?(detail["operation"]) ? shown(detail["operation"].tr("_", "-")) : "git operation"} is unfinished in the checkout."
      when "unknown_start" then "The start of the run was not recorded, so the checkout can't be told from the task's work."
      when "switched" then switched_text(detail["branch"], detail["start_branch"])
      when "commits" then commits_text(detail["commits"])
      when "moved" then moved_text(detail["start"], detail["head"])
      when "dirty" then return "The checkout has uncommitted changes."
      else return nil
      end
      paths = paths_text(detail)
      paths ? "#{text} #{paths}" : text
    end

    # @api private
    def self.switched_text(branch, start)
      if present?(branch) && present?(start) then "Branch #{shown(branch)} is checked out; the item started on #{shown(start)}."
      elsif present?(branch) then "Branch #{shown(branch)} is checked out, not the one the item started on."
      elsif present?(start) then "Another branch is checked out; the item started on #{shown(start)}."
      else "Another branch is checked out."
      end
    end

    # @api private
    def self.moved_text(start, head)
      return "HEAD moved since the run began." unless present?(start) && present?(head)
      "HEAD moved from #{sha(start)} to #{sha(head)}."
    end

    # @api private
    def self.commits_text(commits)
      list = Array(commits).grep(Hash)
      return "Commits were made since the run began." if list.empty?
      count = (list.size >= WorkQueueBranchCheck::LIMIT) ? "At least #{list.size} commits" : "#{list.size} commit#{"s" unless list.size == 1}"
      named = list.first(3).map { |c| [sha(c["sha"]), shown(c["subject"])].reject(&:empty?).join(" ") }.reject(&:empty?)
      more = (list.size > 3) ? " and #{list.size - 3} more" : ""
      listing = named.empty? ? "" : ": #{named.join("; ")}#{more}"
      "#{count} since the run began#{listing}."
    end

    # @api private
    def self.paths_text(detail)
      paths = Array(detail["paths"]).grep(String).reject(&:empty?)
      return nil if paths.empty?
      total = detail["paths_total"].is_a?(Integer) ? detail["paths_total"] : paths.size
      names = paths.first(5).map { |path| TerminalText.escape(path) }
      more = total - names.size
      "Changed paths: #{names.join(", ")}#{" and #{more} more" if more > 0}."
    end

    # @api private
    def self.present?(value) = value.is_a?(String) && !value.empty?

    # @api private
    def self.shown(value) = TerminalText.escape(value.to_s)

    # @api private
    def self.sha(value) = shown(value.to_s[0, 8])
  end
end
