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
    ACTION_KEYS = %w[f p r u a d i].freeze

    CURSOR_PATTERN = /\Ad1\.(\d+)\z/
    private_constant :CURSOR_PATTERN

    # @return [String, nil] the latest digest cursor, `d1.<revision>`
    attr_reader :cursor

    # @return [String, nil] the id of the selected situation
    attr_reader :selected_id

    # @param document [Hash, nil] a digest document to start from
    def initialize(document = nil)
      @situations = {}
      @cursor = nil
      @selected_id = nil
      @reload_needed = false
      apply_document(document) if document
    end

    # Replaces everything with the document's situations and cursor; the counts follow from them. A selected
    # situation that is still listed stays selected, else the selection moves to the row now at its place.
    #
    # @param document [Hash] `cursor`, `situations` and `counts`, string or symbol keys
    # @return [self]
    def apply_document(document)
      doc = stringify(document)
      before = rows
      index = before.index { |s| s["id"] == @selected_id }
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

    # @return [Boolean] true when no open situation is held
    def empty?
      @situations.empty?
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

    # @return [Hash, nil] the selected situation
    def selected
      @situations[@selected_id]
    end

    # @param id [String] a situation id
    # @return [Hash, nil] the held open situation with that id
    def situation(id)
      @situations[id]
    end

    # Moves the selection along the rows and stops at either end.
    #
    # @param delta [Integer] +1 for the next row, -1 for the previous
    # @return [Hash, nil] the situation now selected
    def move(delta)
      list = rows
      return nil if list.empty?
      index = list.index { |s| s["id"] == @selected_id } || -1
      target = (index + delta).clamp(0, list.size - 1)
      @selected_id = list[target]["id"]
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
    #
    # @param situation [Hash, nil]
    # @return [Array<String>] keys from {ACTION_KEYS}, in that order
    def actions_for(situation)
      return [] unless situation
      situation = stringify(situation)
      refs = situation["refs"] || {}
      key = situation["key"].to_s
      keys = []
      keys.push("f", "p") if present?(refs["pane"]) && present?(situation["workspace"])
      keys << "r" if present?(refs["run"]) && key.start_with?("run-stuck:")
      keys << "u" if present?(refs["run"]) && key.start_with?("run-paused:")
      keys << "a" if present?(refs["run"]) && key.start_with?("gate:") && present?(key.split(":", 3)[2])
      keys << "d" if Array(refs["inbox"]).any?
      keys << "i" if present?(refs["ask"])
      keys
    end

    private

    def upsert(situation)
      return unless situation.is_a?(Hash)
      situation = stringify(situation)
      return remove(situation) unless open?(situation)
      held = @situations[situation["id"]]
      # An older revision of a situation we hold is a late or repeated line; keep what we have. A damaged
      # store that restarts its revision shows up as a lower cursor instead, see {#reload_needed?}.
      return if held && situation["rev"].to_i < held["rev"].to_i
      store(situation)
      settle_selection(nil)
    end

    def remove(situation)
      return unless situation.is_a?(Hash)
      id = stringify(situation)["id"]
      return unless @situations.key?(id)
      index = rows.index { |s| s["id"] == id }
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
      return if @selected_id && @situations.key?(@selected_id)
      list = rows
      @selected_id = if list.empty?
        nil
      else
        list[(index || 0).clamp(0, list.size - 1)]["id"]
      end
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
