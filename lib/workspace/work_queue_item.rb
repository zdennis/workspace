module Workspace
  # Pure reads of one work queue item Hash: what it runs in one line and the next actions it offers.
  module WorkQueueItem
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
    # @param workspace [String] the queue's workspace
    # @return [Array<Hash>]
    def self.item_actions(item, workspace)
      run_id = item.dig("result", "run_id")
      name = ["--name", workspace]
      case item["state"]
      when "queued" then [NextAction.build("work-queue rm", item["id"], *name)]
      when "starting" then [NextAction.build("work-queue status", *name)]
      else
        first = if run_id && item["reason"] == "gate"
          NextAction.build("workflow approve", run_id)
        elsif run_id
          NextAction.build("workflow status", run_id)
        end
        skip = (item["state"] == "held") ? [NextAction.build("work-queue skip", item["id"], *name)] : []
        [first, *skip, NextAction.build("work-queue cancel", item["id"], *name)].compact
      end
    end
  end
end
