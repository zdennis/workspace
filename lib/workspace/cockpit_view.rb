require "time"

module Workspace
  # Draws the cockpit as one frame of text: a header with the strip counts, the groups with one row per open
  # situation, a detail block for the selected one, a status line and a key-help footer. It is pure: it reads
  # the model it is given and the clock it is built with, and prints nothing.
  #
  # Every string an agent wrote goes through {TerminalText.escape} and is cut to the width, so a reason can't
  # move the cursor or break a line. A character counts as one column.
  class CockpitView
    # Narrowest frame the view draws; below it the frame says the terminal is too narrow.
    MIN_WIDTH = 60

    # Classes drawn before the Work section, so the fold fills them first.
    PINNED = %w[stuck need].freeze

    # What each action key does, as the detail block and footer name it.
    ACTION_LABELS = {
      "f" => "focus", "p" => "peek", "P" => "pause", "r" => "resume", "u" => "unpause", "a" => "approve", "d" => "done", "i" => "answer",
      "h" => "hold", "s" => "skip", "t" => "to top"
    }.freeze

    # The header's text in place of the counts while the digest has no saved situations and the first fold runs.
    READING = "reading the digest…".freeze

    # The header's mark after the counts while they come from saved state and the first fold runs.
    UPDATING = "updating…".freeze

    # The header's text, and the body's after "Nothing to show:", when the first fold failed and nothing was saved.
    UNREAD = "could not read the digest".freeze

    # The header's mark, right after `Cockpit` so a width cut can't drop it, when the work read was not complete.
    PARTIAL = " · work partial".freeze

    FOOTER = "q quit j/k move f focus p peek P pause r resume u unpause a approve d done i ask h hold s skip t top".freeze
    private_constant :FOOTER

    WORKSPACE_COLUMN = 18
    AGE_COLUMN = 4
    QUEUE_TAG_COLUMN = 10
    DETAIL_LINES = 4
    BOLD = "\e[1m".freeze
    INVERSE = "\e[7m".freeze
    RESET = "\e[0m".freeze
    private_constant :WORKSPACE_COLUMN, :AGE_COLUMN, :QUEUE_TAG_COLUMN, :DETAIL_LINES, :BOLD, :INVERSE, :RESET

    # @param clock [#now] where the age column reads the time when `render` gets no `now:`
    def initialize(clock: Time)
      @clock = clock
    end

    # @param model [CockpitModel]
    # @param width [Integer] columns of the frame
    # @param height [Integer] lines of the frame
    # @param color [Boolean] bold headings and an inverse selected row; no escape bytes when false
    # @param overlay [Hash, nil] `{type: :confirm, text:}` (a y/N line in place of the status line),
    #   `{type: :prompt, text:, input:}` (the same, with the typed text and a cursor) or
    #   `{type: :peek, title:, text:}` (a box of captured text over the rows and the detail)
    # @param status [String, nil] the status line text
    # @param now [Time, nil] the time ages are counted to; defaults to the clock's now
    # @param detail [Boolean] draw the selected situation's detail block; when false its lines go to the rows
    # @param reading [Boolean] the situations are not folded yet: the header says they were saved +saved_at+ and
    #   are updating, or, with no +saved_at+, header and body say the digest is being read instead of all clear
    # @param saved_at [String, nil] ISO 8601 time the shown situations were saved; read only with +reading+
    # @param failed [Boolean] with +reading+: the first fold failed, so the header drops "updating" and, with no
    #   +saved_at+, header and body say the digest could not be read instead of all clear
    # @param partial [Boolean] the work read was not complete, so the header says work rows may be missing
    # @return [String] exactly `height` lines joined by newlines, each at most `width` columns
    def render(model, width:, height:, color: false, overlay: nil, status: nil, now: nil, detail: true, reading: false, saved_at: nil, failed: false, partial: false)
      now ||= @clock.now
      return frame([fit("Terminal too narrow: the cockpit needs #{MIN_WIDTH} columns.", width)], height) if width < MIN_WIDTH

      overlay = normalize(overlay)
      style = Style.new(color)
      bottom = [status_line(overlay, status, width, style), fit(FOOTER, width)]
      empty_reading = reading && saved_at.nil?
      top = [style.bold(fit(partial_mark(header(model, reading, saved_at, now, failed), partial), width))]
      middle_height = height - top.size - bottom.size
      middle = if overlay && overlay[:type] == :peek
        peek_box(overlay, width, middle_height)
      else
        block = detail ? detail_block(model, width, style) : []
        rows = body_lines(model, middle_height - block.size, width, now, style, empty_reading, failed)
        rows + block
      end
      frame(top + middle + bottom, height)
    end

    # Colors by escape bytes, or not at all.
    class Style
      def initialize(color)
        @color = color
      end

      def bold(text)
        @color ? "#{BOLD}#{text}#{RESET}" : text
      end

      def inverse(text)
        @color ? "#{INVERSE}#{text}#{RESET}" : text
      end
    end
    private_constant :Style

    private

    def normalize(overlay)
      return nil unless overlay.is_a?(Hash)
      overlay.to_h { |k, v| [k.to_sym, v] }.tap { |o| o[:type] = o[:type].to_s.to_sym }
    end

    def frame(lines, height)
      lines = lines.first([height, 0].max)
      lines += [""] * (height - lines.size) if lines.size < height
      lines.join("\n")
    end

    # The header with the partial-work mark right after "Cockpit", so a width cut never drops it.
    def partial_mark(line, partial)
      partial ? line.sub("Cockpit", "Cockpit" + PARTIAL) : line
    end

    # The strip counts; unfolded, a mark that they are saved and updating, or the reading text in their place.
    def header(model, reading, saved_at, now, failed)
      return "Cockpit  #{failed ? UNREAD : READING}" if reading && saved_at.nil?
      counts = model.counts
      parts = DigestDocument::CLASSES.select { |name| counts[name] > 0 }
        .map { |name| "#{counts[name]} #{DigestDocument::STRIP_LABELS.fetch(name)}" }
      strip = "Cockpit  " + (parts.empty? ? DigestDocument::ALL_CLEAR : parts.join(" · "))
      return strip unless reading
      saved = age(saved_at, now)
      when_saved = {"now" => " just now", "-" => ""}.fetch(saved, " #{saved} ago")
      "#{strip} · saved#{when_saved}#{", #{UPDATING}" unless failed}"
    end

    def status_line(overlay, status, width, style)
      case overlay && overlay[:type]
      when :confirm
        style.bold(fit(overlay[:text], width))
      when :prompt
        style.bold(fit("#{overlay[:text]} #{overlay[:input]}_", width))
      else
        fit(status, width)
      end
    end

    # The group headings and rows, folded to `budget` lines. The pinned classes come first in the model's
    # order, so they are filled first; a group that can't show its heading and one row folds whole.
    def body_lines(model, budget, width, now, style, empty_reading, failed)
      return [] if budget < 1
      if model.empty? && empty_reading
        return [fit(failed ? "  Nothing to show: #{UNREAD}." : "  Nothing to show yet: #{READING}", width)] + [""] * (budget - 1)
      elsif model.empty?
        return [fit("  Nothing is waiting on you: #{DigestDocument::ALL_CLEAR}.", width)] + [""] * (budget - 1)
      end

      groups = model.groups.group_by { |group| PINNED.include?(group[:class]) }
      entries = (groups.fetch(true, []).flat_map { |group| group_entries(group, model, width, now, style) } +
        work_entries(model, width, now, style) +
        groups.fetch(false, []).flat_map { |group| group_entries(group, model, width, now, style) })
      return pad(entries.map(&:first), budget) if entries.size <= budget

      pad(fold(entries, budget - 1, width), budget)
    end

    def group_entries(group, model, width, now, style)
      heading = style.bold(fit("#{DigestDocument::STRIP_LABELS.fetch(group[:class]).upcase} (#{group[:count]})", width))
      rows = group[:situations].map { |s| [row(s, model, width, now, style), true, false, s["id"] == model.selected_id] }
      [[heading, false, true, false]] + rows
    end

    def work_entries(model, width, now, style)
      items = model.work_rows
      return [] if items.empty?
      heading = style.bold(fit("WORK (#{items.size})", width))
      [[heading, false, true, false]] +
        items.map { |item| [work_row(item, model, width, now, style), true, false, item["row_id"] == model.selected_id] }
    end

    # One work item: workspace or `@project`, its state and title, `queue#position` and its age.
    def work_row(item, model, width, now, style)
      selected = item["row_id"] == model.selected_id
      reason_width = width - 2 - WORKSPACE_COLUMN - 1 - 1 - AGE_COLUMN
      tag = queue_tag(item)
      text_width = reason_width - QUEUE_TAG_COLUMN - 1
      body = "#{fit("#{item["state"]}: #{item["title"]}", text_width).ljust(text_width)} #{tag.rjust(QUEUE_TAG_COLUMN)}"
      owner = item["workspace"] || (item["project"] ? "@#{item["project"]}" : "")
      text = "#{selected ? "> " : "  "}#{fit(owner, WORKSPACE_COLUMN).ljust(WORKSPACE_COLUMN)} #{body} " \
        "#{age((item["reason"] || {})["since"], now).rjust(AGE_COLUMN)}"
      selected ? style.inverse(text) : text
    end

    def queue_tag(item)
      queue = item["queue"]
      return "" unless queue.is_a?(Hash) && item["position"]
      name = queue["workspace"] || (queue["project"] && "@#{queue["project"]}")
      return "" unless name
      position = "##{item["position"]}"
      room = QUEUE_TAG_COLUMN - position.length
      return fit(position, QUEUE_TAG_COLUMN) if room < 2
      shown = TerminalText.escape(name)
      shown = "#{shown[0, room - 1]}…" if shown.length > room
      "#{shown}#{position}"
    end

    # Keeps the selected row and its heading first, so the selection is never folded away; the rest fill the
    # room in the model's order, which puts the pinned classes first. Pinned rows after the selection fold
    # when the room is spent.
    def fold(entries, room, width)
      selected = entries.index { |e| e[3] }
      forced = selected ? [selected, entries[0..selected].rindex { |e| e[2] }] : []
      room = [room, forced.size].max
      pending = forced.size
      kept = []
      hidden = 0
      skip_group = false
      entries.each_with_index do |(text, row, heading), index|
        if forced.include?(index)
          pending -= 1
          skip_group = false if heading
          kept << text
          next
        end
        if heading
          next_is_row = entries[index + 1] && entries[index + 1][1]
          skip_group = kept.size + pending + 2 > room || !next_is_row
          kept << text unless skip_group
        elsif row
          if !skip_group && kept.size + pending < room
            kept << text
          else
            hidden += 1
          end
        end
      end
      kept << fit("… #{hidden} more", width) if hidden > 0
      kept
    end

    def pad(lines, budget)
      lines.first(budget) + [""] * [budget - lines.size, 0].max
    end

    def row(situation, model, width, now, style)
      selected = situation["id"] == model.selected_id
      reason_width = width - 2 - WORKSPACE_COLUMN - 1 - 1 - AGE_COLUMN
      text = "#{selected ? "> " : "  "}#{fit(situation["workspace"], WORKSPACE_COLUMN).ljust(WORKSPACE_COLUMN)} " \
        "#{fit(situation["reason"], reason_width).ljust(reason_width)} #{age(situation["key"].to_s.start_with?("ask:") ? situation["first_seen"] : situation["last_seen"], now).rjust(AGE_COLUMN)}"
      selected ? style.inverse(text) : text
    end

    def age(last_seen, now)
      seconds = (now - Time.iso8601(last_seen.to_s)).to_i
      return "now" if seconds < 60
      return "#{seconds / 60}m" if seconds < 3600
      return "#{seconds / 3600}h" if seconds < 86_400
      "#{seconds / 86_400}d"
    rescue ArgumentError
      "-"
    end

    def detail_block(model, width, style)
      work = model.selected_work
      return work_detail(work, model, width, style) if work
      situation = model.selected
      return [""] * DETAIL_LINES unless situation
      keys = model.actions_for(situation)
      actions = keys.empty? ? "none" : keys.map { |k| "#{k} #{ACTION_LABELS.fetch(k)}" }.join("  ")
      [
        style.bold(fit("── #{situation["key"]} ", width).ljust(width, "─")),
        fit("Reason: #{situation["reason"]}", width),
        fit("Refs: #{refs_text(situation["refs"])}", width),
        fit("Actions: #{actions}", width)
      ]
    end

    def work_detail(item, model, width, style)
      keys = model.actions_for(item)
      labels = (item["kind"] == "queue") ? ACTION_LABELS.merge("u" => "release") : ACTION_LABELS
      actions = keys.empty? ? "none" : keys.map { |k| "#{k} #{labels.fetch(k)}" }.join("  ")
      run = item["run"]
      run = run["id"] if run.is_a?(Hash)
      [
        style.bold(fit("── #{item["title"].to_s.empty? ? item["id"] : item["title"]} ", width).ljust(width, "─")),
        fit("Reason: #{(item["reason"] || {})["text"]}", width),
        fit("Run: #{run.to_s.empty? ? "none" : run}", width),
        fit("Actions: #{actions}", width)
      ]
    end

    def refs_text(refs)
      pairs = (refs || {}).filter_map do |name, value|
        list = Array(value).map(&:to_s).reject(&:empty?)
        "#{name}=#{list.join(",")}" unless list.empty?
      end
      pairs.empty? ? "none" : pairs.join(" ")
    end

    # A box of captured text, its last lines when there are more than fit.
    def peek_box(overlay, width, height)
      return [] if height < 1
      inner = width - 4
      title = fit(" #{overlay[:title]} · Esc to close ", width - 2)
      top = "┌#{title.ljust(width - 2, "─")}┐"
      return [top] if height < 2
      captured = overlay[:text].to_s.scrub.split("\n", -1)
      shown = captured.last(height - 2).map { |line| "│ #{fit(line, inner).ljust(inner)} │" }
      shown += ["│ #{" " * inner} │"] * (height - 2 - shown.size)
      [top, *shown, "└#{"─" * (width - 2)}┘"]
    end

    # Escapes agent-written text and cuts it to `width` columns, with an ellipsis when it was cut.
    def fit(text, width)
      return "" if width < 1
      safe = TerminalText.escape(text)
      (safe.length > width) ? "#{safe[0, width - 1]}…" : safe
    end
  end
end
