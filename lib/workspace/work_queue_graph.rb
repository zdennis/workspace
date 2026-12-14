# frozen_string_literal: true

module Workspace
  # Draws a queue's needs as text and as nodes and edges: the pending items in queue order, and before them each
  # finished or removed item that a queued item needs, once. It reads the Hashes it is given through {WorkQueueNeeds},
  # with no git: a `merged` need whose commit is not known to be on the default branch reads as `not_merged`.
  class WorkQueueGraph
    # What `finished` raises when the history can't be read. Only the needs that depend on the history become
    # `unknown`; any other error passes through.
    Unreadable = Class.new(StandardError)

    # The widest a title is drawn.
    TITLE_LENGTH = 50

    # A pending item's state to a {WorkflowGraphText} node state.
    ITEM_STATES = {"starting" => "current", "active" => "current", "held" => "waiting", "queued" => "pending", "on_hold" => "waiting"}.freeze

    # @param items [Array<Hash>] the pending items in queue order
    # @param finished [#call] gives the finished entries, oldest first; raises {Unreadable} when they can't be read
    def initialize(items:, finished:)
      @items = items
      @needs = WorkQueueNeeds.new(items: items, finished: finished)
    end

    # @return [Array<Hash>] `id`, `title`, `state` and `mark` for each node: the finished and removed items that are
    #   needed first, then the pending items. A pending item's `state` is its queue state, or for a queued item that
    #   has needs `need_waiting`, `need_failed` or, when nothing else is known of one, `unknown`, and `on_hold` when it is on hold, whatever its needs say; a finished item's is
    #   its outcome; a removed one's is `removed`
    def nodes
      model[:nodes]
    end

    # @return [Array<Hash>] one edge per need: `from` (the item that waits), `to` (the item it needs), `until`,
    #   `state` (the needed item's state, `not_merged`, `no_commit`, `removed` or `unknown`), `met` and, when `state` is
    #   `not_merged`, `commit`
    def edges
      model[:edges]
    end

    # @return [Array<String>] the lines to print, safe for a terminal, ending with a legend; one line for an empty queue
    def lines
      return ["The queue is empty."] if @items.empty?
      marks = nodes.to_h { |node| [node["id"], node["mark"]] }
      width = nodes.map { |node| title(node["title"]).length }.max
      out = nodes.flat_map do |node|
        ["#{node["mark"]} #{TerminalText.escape(node["id"])}  #{title(node["title"]).ljust(width)}  #{TerminalText.escape(node["state"])}",
          *edges.select { |edge| edge["from"] == node["id"] }.map { |edge| edge_line(edge, marks) }]
      end
      out << legend
    end

    private

    def model
      @model ||= build
    end

    def build
      pending = @items.map { |item| [item, resolved(item)] }
      known = @items.to_h { |item| [item["id"], true] }
      extra = []
      edges = pending.flat_map do |item, needs|
        needs.map do |need|
          unless known[need[:id]]
            known[need[:id]] = true
            extra << need
          end
          edge(item, need)
        end
      end
      nodes = extra.map { |need| need_node(need) } + pending.map { |item, needs| item_node(item, needs) }
      {nodes: nodes, edges: edges}
    end

    # Each need on its own, so that a history that can't be read only hides the needs that need it.
    def resolved(item)
      (item["needs"] || []).map do |need|
        found = @needs.resolve(item.merge("needs" => [need])).first
        {need: need, id: found.id, found: found.found, state: found.state, met: found.met?, verdict: found.verdict, commit: found.commit}
      rescue Unreadable
        {need: need, id: need["item"], found: nil, state: "unknown", met: false, verdict: nil, commit: nil}
      end
    end

    def item_node(item, needs)
      state = item["state"]
      if state == "queued"
        verdicts = needs.map { |need| need[:verdict] }
        state = WorkQueueNeeds::FAILED if verdicts.include?(WorkQueueNeeds::FAILED)
        state = WorkQueueNeeds::WAITING if state == "queued" && verdicts.include?(WorkQueueNeeds::WAITING)
        state = "unknown" if state == "queued" && needs.any? { |need| need[:state] == "unknown" }
        state = "on_hold" if item["on_hold"]
      end
      mark = case state
      when WorkQueueNeeds::FAILED, WorkQueueNeeds::WAITING then "waiting"
      else ITEM_STATES.fetch(state, "pending")
      end
      {"id" => item["id"], "title" => WorkQueueNeeds.title(item).scrub, "state" => state, "mark" => WorkflowGraphText.mark_for(mark)}
    end

    def need_node(need)
      state, mark = case need[:state]
      when "removed" then ["removed", "failed"]
      when "unknown" then ["unknown", "pending"]
      else outcome(need[:found])
      end
      title = need[:found] && WorkQueueNeeds.title(need[:found]).scrub
      {"id" => need[:id], "title" => title, "state" => state, "mark" => WorkflowGraphText.mark_for(mark)}
    end

    # A need that was met keeps counting as succeeded when its entry has left the history since.
    def outcome(entry)
      return ["succeeded", "passed"] if entry.nil? || entry["outcome"] == "succeeded"
      [entry["outcome"].to_s, "failed"]
    end

    def edge(item, need)
      edge = {"from" => item["id"], "to" => need[:id], "until" => need[:need]["until"], "state" => need[:state], "met" => need[:met]}
      (need[:state] == "not_merged") ? edge.merge("commit" => need[:commit]) : edge
    end

    def edge_line(edge, marks)
      text = "    needs #{marks[edge["to"]]} #{TerminalText.escape(edge["to"])}"
      text += " on the default branch" if edge["until"] == WorkQueueNeeds::MERGED
      text += " (commit #{TerminalText.escape(edge["commit"].to_s[0, 8])} is not there yet)" if edge["state"] == "not_merged"
      text
    end

    def legend
      used = nodes.map { |node| node["mark"] }.uniq
      words = {"▶" => "running", "◆" => "waiting", "·" => "queued or unknown", "✓" => "succeeded", "✗" => "failed or removed"}
      "Legend: " + (words.keys & used).map { |mark| "#{mark} #{words[mark]}" }.join(", ")
    end

    def title(text)
      text = text.to_s.scrub.gsub(/\s+/, " ").strip
      text = "#{text[0, TITLE_LENGTH - 3]}..." if text.length > TITLE_LENGTH
      TerminalText.escape(text)
    end
  end
end
