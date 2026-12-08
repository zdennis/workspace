module Workspace
  # Draws a workflow graph model as one line of marks, one per step, gate and review node in model order
  # (`✓ ✓ ◆ ▶ ·`). A node without a state prints `·`; start, end, fork and join nodes are left out. The
  # caller adds the workflow id. Pure: reads the model hash only.
  module WorkflowGraphLine
    MARKED_KINDS = %w[step gate review].freeze

    # @param model [Hash] {WorkflowGraph#to_h}, marked by {WorkflowGraphStates.mark} or not
    # @param color [Boolean] wrap each mark in its state's {WorkflowGraphText::COLORS} code; a node with no
    #   color for its state keeps a bare mark
    # @return [String] the marks, space-separated, without a newline
    def self.render(model, color: false)
      model["nodes"]
        .select { |node| MARKED_KINDS.include?(node["kind"]) }
        .map { |node| mark(node, color) }
        .join(" ")
    end

    def self.mark(node, color)
      shown = WorkflowGraphText.mark_for(node["state"]) || "·"
      return shown unless color
      WorkflowGraphText.colorize(shown, node["state"])
    end
    private_class_method :mark
  end
end
