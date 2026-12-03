module Workspace
  # Draws a {WorkflowGraph} model as Graphviz DOT. Every node id, in node and edge statements alike, is written
  # double-quoted through the same escaper as the labels. A node a run marked ({WorkflowGraphStates}) is
  # filled with its state's colour. The siblings of a `fan_out` group sit in a dashed `cluster_<group>` subgraph
  # between a fork and a join point. Pure: reads the model hash only.
  module WorkflowGraphDot
    # The fill colour of each node state {WorkflowGraphStates} marks.
    STATE_FILLS = {"passed" => "#d4edda", "current" => "#cce5ff", "waiting" => "#fff3cd", "failed" => "#f8d7da", "pending" => "#f6f8fa", "skipped" => "#eceff1"}.freeze

    # @param model [Hash] {WorkflowGraph#to_h}
    # @return [String] the digraph, ending in a newline
    def self.render(model)
      lines = ["digraph workflow {", "  rankdir=LR;"]
      legend = WorkflowGraphText.legend_line(model["legend"])
      lines << "  labelloc=b;" << "  label=#{quote(legend)};" if legend
      clustered = model["nodes"].select { |node| node["group"] }.group_by { |node| node["group"] }
      model["nodes"].each do |node|
        next if node["group"]
        gid = node["group_id"]
        if node["kind"] == "fork" && clustered[gid]
          lines << "  subgraph #{quote("cluster_#{gid}")} {" << "    style=dashed;" << "    label=#{quote(node["title"])};"
          clustered[gid].each { |member| lines << "    #{quote(member["id"])} [#{attributes(member)}#{fill(member)}];" }
          lines << "  }"
        end
        lines << "  #{quote(node["id"])} [#{attributes(node)}#{fill(node)}];"
      end
      model["edges"].each do |edge|
        attrs = []
        label = WorkflowGraphText.edge_label(edge)
        attrs << "style=dashed" << "label=#{quote(label)}" if label
        lines << "  #{quote(edge["from"])} -> #{quote(edge["to"])}#{" [#{attrs.join(", ")}]" unless attrs.empty?};"
      end
      lines << "}"
      lines.join("\n") + "\n"
    end

    def self.attributes(node)
      case node["kind"]
      when "start" then "shape=point"
      when "end" then "shape=doublecircle, label=\"\""
      when "fork", "join" then "shape=point"
      when "gate" then "shape=diamond, label=#{quote(WorkflowGraphText.node_title(node))}"
      when "review" then "shape=box, peripheries=2, label=#{quote(WorkflowGraphText.node_title(node))}"
      else "shape=box, label=#{quote(WorkflowGraphText.node_title(node))}"
      end
    end

    def self.fill(node)
      colour = STATE_FILLS[node["state"]]
      return "" unless colour
      style = (node["state"] == "skipped") ? "\"filled,dashed\"" : "filled"
      ", style=#{style}, fillcolor=#{quote(colour)}"
    end

    def self.quote(value)
      lines = value.to_s.split(/\r?\n|\r/, -1).map do |line|
        TerminalText.escape(line).gsub("\\", "\\\\\\\\").gsub("\"", "\\\"")
      end
      "\"#{lines.join("\\n")}\""
    end
    private_class_method :attributes, :fill, :quote
  end
end
