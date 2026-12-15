module Workspace
  # What the cockpit holds and shows: the open digest situations, their grouping by class, the counts and the
  # selected row. It is a reducer over a digest document ({DigestDocument#to_h}) and the change lines of
  # `digest --follow --json`. It does no I/O and reads no clock.
  #
  # Only `state: "open"` situations are listed. The selection follows a situation id, so a row keeps its
  # selection while others arrive.
  class CockpitModel
    # The follow line types that put a situation in the model.
    UPSERT_TYPES = %w[situation_opened situation_updated].freeze

    # The actions a situation can offer, in the order the cockpit lists them.
    ACTION_KEYS = %w[f p P r u a d i h s t].freeze

    CURSOR_PATTERN = /\Ad1\.(\d+)\z/
    private_constant :CURSOR_PATTERN

    # @return [String, nil] the latest digest cursor, `d1.<revision>`
    attr_reader :cursor

    # @return [String, nil] the id of the selected situation
    attr_reader :selected_id

    # The classes listed before the Work section; the others come after it.
    BEFORE_WORK = %w[stuck need].freeze

    # The work item states the Work section lists, and the one kind of `needs_you` item it adds.
    WORK_STATES = %w[running queued].freeze

    # The queue item a `queue-held:<workspace>:<id>` situation stands for, in the shape a work row has; nil for
    # any other key, a paused queue's `queue-held:<workspace>:paused` included.
    #
    # @param situation [Hash] a situation, string or symbol keys
    # @return [Hash, nil]
    def self.held_item(situation)
      match = /\Aqueue-held:([^:]+):(.+)\z/m.match((situation["key"] || situation[:key]).to_s)
      return nil if match.nil? || match[2] == "paused"
      {"kind" => "queue", "state" => "needs_you", "id" => "queue:#{match[1]}:#{match[2]}", "queue" => {"workspace" => match[1]}}
    end

    # @param document [Hash, nil] a digest document to start from
    # @param work [Array<Hash>] work items ({WorkItems} shape) for the Work section
    def initialize(document = nil, work: [])
      @situations = {}
      @work = []
      @cursor = nil
      @selected_id = nil
      @reload_needed = false
      apply_document(document) if document
      replace_work(work)
    end

    # Replaces the work items. The Work section keeps `running` and `queued` items, and `needs_you` queue items
    # that no `queue-held:` situation shows (a project queue's held item). A selected work row that is still
    # listed stays selected, else the selection moves to the row now at its place.
    #
    # @param items [Array<Hash>] work items, string or symbol keys
    # @return [self]
    def replace_work(items)
      before = selection_ids
      index = before.index(@selected_id)
      @work = Array(items).map { |item| stringify(item) }
      settle_selection(index)
      self
    end

    # The Work section's rows: each item with `row_id` (`work:<item id>`, the selection id) added. Running items
    # come first, then by queue (workspace or project name, items with no queue last) and position.
    #
    # @return [Array<Hash>]
    def work_rows
      shown = @work.select { |item| work_shown?(item) }
      shown.sort_by { |item| [(item["state"] == "running") ? 0 : 1, queue_name(item).empty? ? 1 : 0, queue_name(item), item["position"].to_i, item["id"].to_s] }
        .map { |item| item.merge("row_id" => "work:#{item["id"]}") }
    end

    # @return [Hash, nil] the selected work row, nil when a situation or nothing is selected
    def selected_work
      work_rows.find { |row| row["row_id"] == @selected_id }
    end

    # The selection ids in the order the cockpit draws them: stuck, need, work, then the other classes.
    #
    # @return [Array<String>]
    def selection_ids
      grouped = groups.to_h { |group| [group[:class], group[:situations].map { |s| s["id"] }] }
      before = BEFORE_WORK.flat_map { |name| grouped.fetch(name, []) }
      after = (DigestDocument::CLASSES - BEFORE_WORK).flat_map { |name| grouped.fetch(name, []) }
      before + work_rows.map { |row| row["row_id"] } + after
    end

    # Replaces everything with the document's situations and cursor; the counts follow from them. A selected
    # situation that is still listed stays selected, else the selection moves to the row now at its place.
    #
    # @param document [Hash] `cursor`, `situations` and `counts`, string or symbol keys
    # @return [self]
    def apply_document(document)
      doc = stringify(document)
      index = selection_ids.index(@selected_id)
      @situations = {}
      Array(doc["situations"]).each { |s| store(s) if open?(s) }
      @cursor = doc["cursor"] if doc["cursor"]
      @reload_needed = false
      settle_selection(index)
      self
    end

    # Applies one line of the follow stream. `situation_opened` and `situation_updated` upsert by id (a
    # situation that is no longer open leaves), `situation_resolved` removes, `follow_started` takes its cursor
    # only (its counts and the catch-up lines after it describe the same situations, so counting both would
    # count twice). Any other line is ignored. A line whose cursor revision is below the model's sets
    # {#reload_needed?}, since a damaged store starts its revision again at 0. A line carrying an older
    # situation revision than the one held is dropped as out of order.
    #
    # @param line [Hash] one parsed JSON line
    # @return [self]
    def apply_line(line)
      line = stringify(line)
      note_cursor(line["cursor"])
      case line["type"]
      when *UPSERT_TYPES
        upsert(line["situation"])
      when "situation_resolved"
        remove(line["situation"])
      end
      self
    end

    # The command must read the document again and call {#apply_document} when this is set; the model does not
    # fix it on its own.
    #
    # @return [Boolean] true when a line showed the digest's revision going backwards
    def reload_needed?
      @reload_needed
    end

    # @return [Hash{String=>Integer}] the held open situations per class, every class present, so the counts
    #   always match the rows
    def counts
      tally = zero_counts
      @situations.each_value { |s| tally[s["class"]] += 1 if tally.key?(s["class"]) }
      tally
    end

    # @return [Boolean] true when no open situation and no work row is held
    def empty?
      @situations.empty? && work_rows.empty?
    end

    # The open situations by class, in {DigestDocument::CLASSES} order, newest `last_seen` first. Classes
    # with no situation are left out.
    #
    # @return [Array<Hash>] each `{class:, count:, situations:}`
    def groups
      DigestDocument::CLASSES.filter_map do |name|
        members = sorted(@situations.values.select { |s| s["class"] == name })
        {class: name, count: members.size, situations: members} unless members.empty?
      end
    end

    # @return [Array<Hash>] every listed situation, group after group, as the cockpit draws the rows
    def rows
      groups.flat_map { |group| group[:situations] }
    end

    # @return [Hash, nil] the selected situation; nil when a work row or nothing is selected
    def selected
      @situations[@selected_id]
    end

    # @param id [String] a situation id
    # @return [Hash, nil] the held open situation with that id
    def situation(id)
      @situations[id]
    end

    # Moves the selection along {#selection_ids} (situations and work rows) and stops at either end.
    #
    # @param delta [Integer] +1 for the next row, -1 for the previous
    # @return [Hash, nil] the situation now selected, or nil when a work row is
    def move(delta)
      list = selection_ids
      return nil if list.empty?
      index = list.index(@selected_id) || -1
      @selected_id = list[(index + delta).clamp(0, list.size - 1)]
      selected
    end

    # The action keys that apply to a situation.
    #
    # - `f` and `p` (focus, peek) need `refs.pane` and a workspace.
    # - `r` (resume) needs `refs.run` and a `run-stuck:` key; a `lock-wait` run gains nothing from it.
    # - `u` (unpause) needs `refs.run` and a `run-paused:` key.
    # - `a` (approve) needs `refs.run` and a `gate:<run>:<step>` key with a step.
    # - `d` (inbox done) needs `refs.inbox`.
    # - `i` (answer) needs `refs.ask`.
    # - `s` (skip) needs a `queue-held:<workspace>:<item>` key: a workspace queue item held for a person.
    #
    # A work row (one with `row_id`, from {#work_rows}) answers {#work_actions_for}.
    #
    # @param situation [Hash, nil]
    # @return [Array<String>] keys from {ACTION_KEYS}, in that order
    def actions_for(situation)
      return [] unless situation
      situation = stringify(situation)
      return work_actions_for(situation) if situation.key?("row_id")
      refs = situation["refs"] || {}
      key = situation["key"].to_s
      keys = []
      keys.push("f", "p") if present?(refs["pane"]) && present?(situation["workspace"])
      keys << "r" if present?(refs["run"]) && key.start_with?("run-stuck:")
      keys << "u" if present?(refs["run"]) && key.start_with?("run-paused:")
      keys << "a" if present?(refs["run"]) && key.start_with?("gate:") && present?(key.split(":", 3)[2])
      keys << "d" if Array(refs["inbox"]).any?
      keys << "i" if present?(refs["ask"])
      keys << "s" if self.class.held_item(situation)
      keys
    end

    # The action keys that apply to a work row.
    #
    # - `f` and `p` (focus, peek) need a tmux pane and a workspace.
    # - `P` (pause) needs a running item with a run that is not paused.
    # - `u` (unpause) needs a run the item shows as paused; on a queued item on hold it releases the hold.
    # - `h` (hold) needs a queued item that is not on hold.
    # - `s` (skip) needs a queue item held for a person.
    # - `t` (move to top) needs a queued item with a queued item ahead of it, in a workspace or project queue.
    #
    # @param item [Hash, nil] a work item or {#work_rows} row
    # @return [Array<String>] keys from {ACTION_KEYS}, in that order
    def work_actions_for(item)
      return [] unless item
      item = stringify(item)
      keys = []
      keys.push("f", "p") if present?(item.dig("tmux", "pane")) && present?(item["workspace"])
      run = item["run"].is_a?(Hash) ? item["run"]["id"] : nil
      paused = item.dig("reason", "code") == "paused"
      keys << "P" if present?(run) && item["state"] == "running" && !paused
      keys << "u" if (present?(run) && paused) || (queued?(item) && on_hold?(item))
      if item["kind"] == "queue" && queue_owner?(item)
        keys << "h" if queued?(item) && !on_hold?(item)
        keys << "s" if item["state"] == "needs_you"
        keys << "t" if queued?(item) && item["queued_ahead"].to_i > 0
      end
      ACTION_KEYS.select { |key| keys.include?(key) }
    end

    # @param id [String] a work row's `row_id`
    # @return [Hash, nil] the held work row with that id
    def work_row(id)
      work_rows.find { |row| row["row_id"] == id }
    end

    private

    def queued?(item)
      item["kind"] == "queue" && item["state"] == "queued"
    end

    def on_hold?(item)
      item["on_hold"] ? true : item.dig("reason", "code") == "on_hold"
    end

    def queue_owner?(item)
      queue = item["queue"] || {}
      present?(queue["workspace"]) || present?(queue["project"])
    end

    def work_shown?(item)
      return true if WORK_STATES.include?(item["state"])
      return false unless item["state"] == "needs_you" && item["kind"] == "queue"
      workspace = item["workspace"]
      id = item["id"].to_s.split(":", 3)[2]
      @situations.values.none? { |s| s["key"] == "queue-held:#{workspace}:#{id}" }
    end

    def queue_name(item)
      queue = item["queue"] || {}
      (queue["workspace"] || queue["project"]).to_s
    end

    def upsert(situation)
      return unless situation.is_a?(Hash)
      situation = stringify(situation)
      return remove(situation) unless open?(situation)
      held = @situations[situation["id"]]
      # An older revision of a situation we hold is a late or repeated line; keep what we have. A damaged
      # store that restarts its revision shows up as a lower cursor instead, see {#reload_needed?}.
      return if held && situation["rev"].to_i < held["rev"].to_i
      index = selection_ids.index(@selected_id)
      store(situation)
      settle_selection(index)
    end

    def remove(situation)
      return unless situation.is_a?(Hash)
      id = stringify(situation)["id"]
      return unless @situations.key?(id)
      index = selection_ids.index(id)
      @situations.delete(id)
      settle_selection(index) if id == @selected_id
    end

    def store(situation)
      situation = stringify(situation)
      @situations[situation["id"]] = situation
    end

    def open?(situation)
      situation.is_a?(Hash) && stringify(situation)["state"] == "open"
    end

    # Keeps the selection on a listed situation: the first row when none is selected, else the row now at the
    # place the old selection held.
    def settle_selection(index)
      list = selection_ids
      return if @selected_id && list.include?(@selected_id)
      @selected_id = list.empty? ? nil : list[(index || 0).clamp(0, list.size - 1)]
    end

    def note_cursor(text)
      match = CURSOR_PATTERN.match(text.to_s)
      return unless match
      held = CURSOR_PATTERN.match(@cursor.to_s)
      if held && match[1].to_i < held[1].to_i
        # The digest's revision went backwards: the command must re-read the document (see {#reload_needed?}).
        @reload_needed = true
      else
        @cursor = text
      end
    end

    # Newest `last_seen` first; the key breaks a tie so the order is the same on every draw.
    def sorted(list)
      list.sort { |a, b| [b["last_seen"].to_s, a["key"].to_s] <=> [a["last_seen"].to_s, b["key"].to_s] }
    end

    def zero_counts
      DigestDocument::CLASSES.to_h { |name| [name, 0] }
    end

    def present?(value)
      !value.nil? && value.to_s != ""
    end

    def stringify(value)
      case value
      when Hash then value.to_h { |k, v| [k.to_s, stringify(v)] }
      when Array then value.map { |v| stringify(v) }
      else value
      end
    end
  end
end
