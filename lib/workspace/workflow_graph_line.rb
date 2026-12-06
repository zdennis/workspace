module Workspace
  # Draws a workflow graph model as one line of marks, one per step, gate and review node in model order
  # (`✓ ✓ ◆ ▶ ·`). A node without a state prints `·`; start, end, fork and join nodes are left out. The
  # caller adds the workflow id. Pure: reads the model hash only.
  module WorkflowGraphLine
    MARKED_KINDS = %w[step gate review].freeze

    # @param model [Hash] {WorkflowGraph#to_h}, marked by {WorkflowGraphStates.mark} or not
    # @return [String] the marks, space-separated, without a newline
    def self.render(model)
      model["nodes"]
        .select { |node| MARKED_KINDS.include?(node["kind"]) }
        .map { |node| WorkflowGraphText.mark_for(node["state"]) || "·" }
        .join(" ")
    end
  end
end
