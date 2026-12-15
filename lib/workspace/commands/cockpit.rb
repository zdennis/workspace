require "json"
require "stringio"

module Workspace
  module Commands
    # `workspace cockpit`: a full-pane view over `workspace digest`. Live, it draws its first frame at once from
    # the digest's saved state and a work read that asks no daemon, then follows the digest's change lines on a
    # thread (which does the fold) and rereads the work on another, redrawing as they come, while the key loop
    # moves the selection and quits. With `once:` it folds, prints one frame and reads no keys.
    #
    # The first frame is read only: the header says the situations are saved (or still being read), and a key that
    # changes something says {STILL_READING} until the follow thread's first line or error has come, and on a work
    # row until the first full work read has. That first work read has no pane facts, so a going run may show
    # another state (such as no pane) until the full read lands.
    #
    # The follow thread runs {DigestCommand} in-process. It is stopped through the sleeper it waits on between
    # batches: the sleeper waits on a stop queue and raises `Interrupt` once quit is asked, which the follow
    # loop ends on, so quit works even when the digest prints nothing.
    class Cockpit
      DEFAULT_WIDTH = 100
      DEFAULT_HEIGHT = 40

      # Seconds a key read waits before the loop drains the follow queue and redraws.
      KEY_TIMEOUT = 0.25

      # Seconds between two rereads of the work items while live; a digest change rereads at once.
      WORK_INTERVAL = 3

      # Seconds quit waits for the follow and work threads to end, together, before it kills them.
      JOIN_TIMEOUT = 1

      # The status line text while the first fold runs and the digest has no saved state to show.
      READING = "Reading the digest for the first time…"

      # The status line text for a key that would change something before the data it acts on is read in full.
      STILL_READING = "Still reading; nothing was done."

      # Situation keys that only look, and so work on the saved frame before the first fold lands.
      LOOK_KEYS = %w[f p].freeze

      # The status line text when the follow thread ends on its own.
      FEED_ENDED = "Live feed stopped: the digest follow ended"

      # The cursor the follow thread starts from when the saved document gives none: every situation is caught up.
      FIRST_CURSOR = "#{DigestDocument::CURSOR_PREFIX}0".freeze

      # The status line text for a key the selected situation does not offer.
      NOT_AVAILABLE = "not available here"

      # Lines a peek captures from the bottom of the pane.
      PEEK_LINES = 40

      # Keys that quit outside an overlay.
      QUIT_KEYS = ["q", :interrupt].freeze

      # Keys that move the selection, and by how much.
      MOVES = {"j" => 1, :down => 1, "k" => -1, :up => -1}.freeze

      # Collects the JSON lines {DigestCommand} prints while following into a queue the key loop drains.
      class LineSink
        # @param queue [Queue] receives `[:line, Hash]` per parsed line
        def initialize(queue)
          @queue = queue
          @partial = +""
        end

        # @param texts [Array<String>]
        # @return [nil]
        def puts(*texts)
          texts.each { |text| write("#{text.to_s.chomp}\n") }
          nil
        end

        # @param text [String]
        # @return [Integer] bytes taken
        def write(text)
          @partial << text.to_s
          while (index = @partial.index("\n"))
            take(@partial.slice!(0..index))
          end
          text.to_s.bytesize
        end

        # @return [self]
        def flush
          self
        end

        private

        def take(line)
          return if line.strip.empty?
          parsed = JSON.parse(line)
          @queue << [:line, parsed] if parsed.is_a?(Hash)
        rescue JSON::ParserError
          nil
        end
      end

      # @param digest_factory [#call] `call(output:, sleeper:)` builds a {DigestCommand} that prints into
      #   +output+ and waits between follow batches through +sleeper+
      # @param work_items [#call, nil] `call` gives the work items ({WorkItems} shape); nil shows no Work section.
      #   `once:` reads it on the calling thread; live, a background thread reads it at once and on every reread.
      # @param first_work_items [#call, nil] `call` gives the work items without asking any daemon (no pane
      #   details), for the first live frame, read on the key loop's thread; nil starts the Work section empty
      # @param work_interval [Numeric] seconds between rereads while live
      # @param join_timeout [Numeric] seconds quit waits for both background threads, together, before killing them
      # @param view [Workspace::CockpitView] draws a frame
      # @param terminal_factory [#call] builds a {Workspace::CockpitTerminal}
      # @param output [IO] where `once:` prints its frame
      # @param clock [#now] the time ages are counted to
      # @param focus [Workspace::Commands::Focus, nil] the cockpit's own instance, built with +focus_output+ as
      #   its `output:`, so what it prints never reaches the terminal
      # @param focus_output [StringIO, nil] the buffer +focus+ prints into; its last line goes to the status line
      # @param tmux [Workspace::Tmux, nil] reads a pane's text for peek
      # @param workflow [Workspace::Commands::Workflow, nil] the cockpit's own instance for resume and approve,
      #   built with +workflow_output+ and +workflow_error_output+
      # @param workflow_output [StringIO, nil] what +workflow+ prints
      # @param workflow_error_output [StringIO, nil] what +workflow+ warns, such as a resume's hint
      # @param inbox [Workspace::Commands::Inbox, nil] the cockpit's own instance for done, built with
      #   +inbox_output+ and +inbox_error_output+
      # @param inbox_output [StringIO, nil] what +inbox+ prints
      # @param inbox_error_output [StringIO, nil] what +inbox+ warns
      # @param ask [Workspace::Commands::Ask, nil] the cockpit's own instance for answering, built with
      #   +ask_output+ and +ask_error_output+
      # @param ask_output [StringIO, nil] what +ask+ prints
      # @param ask_error_output [StringIO, nil] what +ask+ warns
      # @param work_queue [Workspace::Commands::WorkQueue, nil] the cockpit's own instance for hold, release, skip and
      #   move to top, built with +work_queue_output+ and +work_queue_error_output+; each call names the item's own
      #   queue (`name:` or `project:`), never the working directory
      # @param work_queue_output [StringIO, nil] what +work_queue+ prints
      # @param work_queue_error_output [StringIO, nil] what +work_queue+ warns
      # @param workspace_root [#call, nil] `call(name)` gives a workspace's checkout path, or nil when it is gone
      # @param project_detector [Workspace::ProjectDetector, nil] names the workspace a checkout path belongs to
      # @param env [Hash{String=>String}] the environment the cockpit reads (`TMUX_PANE`), never `ENV`
      def initialize(digest_factory:, view:, terminal_factory:, work_items: nil, first_work_items: nil, work_interval: WORK_INTERVAL, join_timeout: JOIN_TIMEOUT, output: $stdout, clock: Time, focus: nil, focus_output: nil, tmux: nil,
        workflow: nil, workflow_output: nil, workflow_error_output: nil, inbox: nil, inbox_output: nil, inbox_error_output: nil,
        ask: nil, ask_output: nil, ask_error_output: nil, work_queue: nil, work_queue_output: nil, work_queue_error_output: nil, workspace_root: nil, project_detector: nil, env: {})
        @digest_factory = digest_factory
        @work_items = work_items
        @first_work_items = first_work_items
        @work_interval = work_interval
        @join_timeout = join_timeout
        @view = view
        @terminal_factory = terminal_factory
        @output = output
        @clock = clock
        @focus = focus
        @focus_output = focus_output
        @tmux = tmux
        @workflow = workflow
        @workflow_output = workflow_output
        @workflow_error_output = workflow_error_output
        @inbox = inbox
        @inbox_output = inbox_output
        @inbox_error_output = inbox_error_output
        @ask = ask
        @ask_output = ask_output
        @ask_error_output = ask_error_output
        @work_queue = work_queue
        @work_queue_output = work_queue_output
        @work_queue_error_output = work_queue_error_output
        @workspace_root = workspace_root
        @project_detector = project_detector
        @env = env
      end

      # @param once [Boolean] print one frame to the output and return, without a terminal
      # @param width [Integer, nil] frame columns; the terminal's (or 100 with +once+) when nil
      # @param height [Integer, nil] frame lines; the terminal's (or 40 with +once+) when nil
      # @param only [String, Array<String>, nil] digest classes to list
      # @param color [Boolean, nil] bold and inverse; off with +once+ and on in the terminal when nil
      # @param tty [Boolean] whether stdin and stdout are both terminals, as the CLI found
      # @return [void]
      # @raise [Workspace::UsageError] interactive without a terminal
      def call(once: false, width: nil, height: nil, only: nil, color: nil, tty: false)
        if once
          print_once(width, height, only, color)
        else
          raise UsageError, "cockpit needs a terminal on stdin and stdout; use --once to print one frame" unless tty
          @terminal_factory.call.open { |terminal| run(terminal, width, height, only, color.nil? || color) }
        end
      end

      private

      def print_once(width, height, only, color)
        @work_error = nil
        @work_partial = false
        model = CockpitModel.new(read_document(only), work: first_work)
        @output.puts @view.render(model, width: width || DEFAULT_WIDTH, height: height || DEFAULT_HEIGHT,
          color: color == true, now: @clock.now, status: @work_error, partial: @work_partial)
      end

      # The key loop. The status line, the overlay and the detail switch live for one call; the actions keys
      # name read and set them through {#act}. The first frame comes from the saved digest and the daemon-free
      # work read, so nothing it waits on can be a daemon; the fold and the full work read fill it in through
      # the feed queue.
      def run(terminal, width, height, only, color)
        @status = nil
        @feed_error = nil
        @work_error = nil
        @work_partial = false
        @folded = false
        @work_ready = @work_items.nil?
        @overlay = nil
        @redraw = false
        @detail = true
        @size = [height, width]
        model = CockpitModel.new(saved_document(only), work: quick_work)
        feed = Queue.new
        stop = Queue.new
        work_wake = Queue.new
        thread = start_follow(model.cursor || FIRST_CURSOR, only, feed, stop)
        work_thread = start_work(feed, work_wake)
        @work_thread = work_thread
        @work_wake = work_wake
        @feed = feed
        @only = only
        drawn = nil
        loop do
          drain(feed, model, only, work_thread&.alive? ? work_wake : nil)
          frame = render(model, terminal, width, height, color)
          terminal.draw(frame) unless frame == drawn && !@redraw
          @redraw = false
          drawn = frame
          break if key(terminal.read_key(timeout: KEY_TIMEOUT), model, terminal) == :quit
        end
      ensure
        stop_threads(thread, stop, work_thread, work_wake)
      end

      def render(model, terminal, width, height, color)
        rows, cols = terminal.size
        @view.render(model, width: width || cols, height: height || rows, color: color, overlay: @overlay,
          status: @status || @feed_error || @work_error || (READING if !@folded && @saved_at.nil?), now: @clock.now,
          detail: @detail, reading: !@folded, saved_at: @saved_at, failed: !@folded && !@feed_error.nil?, partial: @work_partial)
      end

      # Whether a key on this situation or work row must wait: it would change something, and what the row shows
      # is not yet read in full.
      def still_reading?(key, target)
        if target&.key?("row_id")
          !@work_ready && !LOOK_KEYS.include?(key)
        else
          !@folded && !LOOK_KEYS.include?(key)
        end
      end

      # What a gated key says: why the row is not read yet when the feed or the work read failed, else that it
      # still is being read.
      def gated_status(target)
        if target&.key?("row_id")
          @work_error ? "#{@work_error}; nothing was done." : STILL_READING
        elsif @feed_error
          "#{@feed_error}; nothing was done."
        else
          STILL_READING
        end
      end

      # What one key does. An overlay takes the keys first: Esc closes it and Ctrl-C quits.
      #
      # @return [Symbol, nil] :quit to end the loop
      def key(key, model, terminal)
        return nil if key.nil?
        @status = nil
        return overlay_key(key, model) if @overlay
        return :quit if QUIT_KEYS.include?(key)
        if MOVES.key?(key)
          model.move(MOVES.fetch(key))
        elsif key == :enter
          @detail = !@detail
        elsif CockpitModel::ACTION_KEYS.include?(key)
          target = model.selected || model.selected_work
          if !model.actions_for(target).include?(key)
            @status = NOT_AVAILABLE
          elsif still_reading?(key, target)
            @status = gated_status(target)
          else
            act(key, target, terminal)
          end
        end
        nil
      end

      def overlay_key(key, model)
        return :quit if key == :interrupt
        if @overlay[:type] == :confirm
          confirmed = @overlay
          @overlay = nil
          if key == "y"
            confirm_still_holds(model, confirmed)
            @redraw = true
          else
            @status = "Cancelled: #{confirmed.fetch(:label)}"
          end
        elsif key == :escape
          @overlay = nil
        end
        nil
      end

      # Runs a confirmed action only when the live situation still offers the key and its key and refs are the
      # ones the overlay named, and what it shows is read in full; else nothing is done.
      def confirm_still_holds(model, confirmed)
        drain(@feed, model, @only, @work_thread&.alive? ? @work_wake : nil)
        key = confirmed.fetch(:key)
        was = confirmed.fetch(:situation)
        return @status = gated_status(was) if still_reading?(key, was)
        return confirm_work_still_holds(model, confirmed) if was.key?("row_id")
        current = model.situation(was["id"])
        if current && model.actions_for(current).include?(key) && current["key"] == was["key"] && current["refs"] == was["refs"]
          perform(key, current)
        else
          @status = "#{confirmed.fetch(:label)}: the situation changed or resolved; nothing done"
        end
      end

      # The same check for a work row: the item must still offer the key in the same state, and for a move to top
      # at the same place in its queue.
      def confirm_work_still_holds(model, confirmed)
        key = confirmed.fetch(:key)
        was = confirmed.fetch(:situation)
        current = model.work_row(was["row_id"])
        if current && model.actions_for(current).include?(key) && current["state"] == was["state"] && (key != "t" || current["queued_ahead"] == was["queued_ahead"])
          perform(key, (key == "t") ? current.merge("queue_revision" => was["queue_revision"]) : current)
        else
          @status = "#{confirmed.fetch(:label)}: the item changed or is gone; nothing done"
        end
      end

      # Runs the action a key names on the selected situation, which offers it. An action whose collaborator was
      # not injected says "not available here" and does nothing.
      #
      # @param key [String] one of {CockpitModel::ACTION_KEYS}
      # @param situation [Hash, nil]
      # @param terminal [Workspace::CockpitTerminal] for actions that read a line
      # @return [void]
      def act(key, situation, terminal)
        return @status = NOT_AVAILABLE unless available?(key, situation)
        case key
        when "f" then focus(situation)
        when "p" then peek(situation)
        when "r", "u", "a", "d", "P", "h", "s", "t" then confirm(key, situation)
        when "i" then answer(situation, terminal)
        else raise ArgumentError, "cockpit key #{key.inspect} has no act branch"
        end
      rescue => e
        @status = e.message.to_s.lines.first.to_s.strip
      end

      # Opens the y/N overlay for an act that changes something; only `y` runs it, in {#perform}.
      def confirm(key, situation)
        run = run_of(situation)
        label = case key
        when "r" then "Resume run #{run}"
        when "P" then "Pause run #{run}"
        when "u" then release?(situation) ? "Release #{item_name(situation)} from hold" : "Unpause run #{run}"
        when "h" then "Hold #{item_name(situation)}"
        when "s" then "Skip #{item_name(model_held(situation) || situation)}"
        when "t" then "Move #{item_name(situation)} to the top of its queue"
        when "a" then "Approve step #{gate_step(situation)} of run #{run}"
        when "d"
          count = inbox_ids(situation).size
          "Mark #{count} inbox #{(count == 1) ? "item" : "items"} done"
        else raise ArgumentError, "cockpit key #{key.inspect} has no confirm label"
        end
        @overlay = {type: :confirm, text: "#{label}? (y/N)", label: label, key: key, situation: situation}
      end

      def perform(key, situation)
        case key
        when "r" then resume(situation)
        when "u" then release?(situation) ? queue_act(situation, :release) : unpause(situation)
        when "P" then pause(situation)
        when "h" then queue_act(situation, :hold)
        when "s" then queue_act(model_held(situation) || situation, :skip)
        when "t" then queue_act(situation, :move)
        when "a" then approve(situation)
        when "d" then inbox_done(situation)
        else raise ArgumentError, "cockpit key #{key.inspect} has no perform branch"
        end
      rescue => e
        @status = e.message.to_s.lines.first.to_s.strip
      end

      def resume(situation)
        run = situation.dig("refs", "run")
        clear(@workflow_output, @workflow_error_output)
        result = @workflow.resume(run: run, caller_pane: @env["TMUX_PANE"])
        row = result.is_a?(Hash) ? result : {}
        captured = last_line(@workflow_output.string) || last_line(@workflow_error_output.string)
        @status = if row["outcome"] == "resumed"
          row["hint"] || captured || "Resumed #{run}"
        else
          "Resume #{row["outcome"] || "gave no result"}: #{row["message"] || captured || run}"
        end
      rescue Workspace::Error => e
        @status = cause_and_hint(e.message) || "Could not resume #{run}"
      end

      def pause(situation)
        run = run_of(situation)
        clear(@workflow_output, @workflow_error_output)
        result = @workflow.pause(run: run, interrupt: false, reason: nil, caller_pane: @env["TMUX_PANE"])
        row = result.is_a?(Hash) ? result : {}
        @status = first_line(row["message"].to_s) || last_line(@workflow_output.string) || "Paused #{run}"
        wake_work
      rescue Workspace::Error => e
        @status = cause_and_hint(e.message) || "Could not pause #{run}"
      end

      # Runs one queue verb on a work row's own queue, named by `name:` or `project:` from the item, with the item's
      # own id; a move to top carries the revision the item was read at.
      def queue_act(item, verb)
        owner = queue_owner(item)
        id = item_id(item)
        return @status = "#{item_name(item)} has no queue to act on" if owner.nil? || id.to_s.empty?
        clear(@work_queue_output, @work_queue_error_output)
        args = {id: id}.merge(owner)
        if verb == :move
          args[:top] = true
          args[:if_revision] = item["queue_revision"]
        end
        @work_queue.public_send(verb, **args)
        @status = first_line(@work_queue_output.string) || "Done: #{verb} #{item_name(item)}"
      rescue Workspace::Error => e
        @status = cause_and_hint(e.message) || "Could not #{verb} #{item_name(item)}"
      ensure
        wake_work
      end

      def model_held(situation)
        (situation["key"].to_s.start_with?("queue-held:") && !situation.key?("row_id")) ? CockpitModel.held_item(situation) : nil
      end

      def queue_owner(item)
        queue = item["queue"] || {}
        if !queue["workspace"].to_s.empty? then {name: queue["workspace"]}
        elsif !queue["project"].to_s.empty? then {project: queue["project"]}
        end
      end

      def run_of(situation)
        run = situation["run"]
        run = run["id"] if run.is_a?(Hash)
        run || situation.dig("refs", "run")
      end

      # A `u` on a queued item on hold releases it; on a paused run it unpauses.
      def release?(situation)
        situation["kind"] == "queue" && situation["state"] == "queued"
      end

      def item_name(item)
        "queue item #{item_id(item) || item["id"]}"
      end

      # The item's own id: the work row's id without its `queue:<owner>:` prefix, whatever colons the id holds.
      def item_id(item)
        queue = item["queue"] || {}
        owner = queue["workspace"].to_s.empty? ? "@#{queue["project"]}" : queue["workspace"]
        prefix = "queue:#{owner}:"
        id = item["id"].to_s
        (id.start_with?(prefix) && id.size > prefix.size) ? id.delete_prefix(prefix) : nil
      end

      # Asks the work thread for a reread at once; nothing when it has stopped.
      def wake_work
        @work_wake << :wake if @work_thread&.alive?
      rescue ClosedQueueError
        nil
      end

      def unpause(situation)
        run = run_of(situation)
        clear(@workflow_output, @workflow_error_output)
        result = @workflow.unpause(run: run, caller_pane: @env["TMUX_PANE"])
        row = result.is_a?(Hash) ? result : {}
        @status = last_line(row["message"].to_s) || last_line(@workflow_output.string) || "Unpaused #{run}"
        wake_work
      rescue Workspace::Error => e
        @status = cause_and_hint(e.message) || "Could not unpause #{run}"
      end

      def approve(situation)
        run = situation.dig("refs", "run")
        clear(@workflow_output, @workflow_error_output)
        @workflow.approve(run: run, step: gate_step(situation), caller_pane: @env["TMUX_PANE"])
        @status = last_line(@workflow_output.string) || "Approved #{gate_step(situation)} of #{run}"
      rescue Workspace::Error => e
        @status = cause_and_hint(e.message) || "Could not approve #{run}"
      end

      def inbox_done(situation)
        ids = inbox_ids(situation)
        clear(@inbox_output, @inbox_error_output)
        rows = @inbox.done(ids, target: {}).fetch(:results)
        failed = rows.select { |row| row["outcome"] == "failed" }
        done = rows.size - failed.size
        @status = if failed.empty?
          "Marked #{done} inbox #{(done == 1) ? "item" : "items"} done"
        elsif done.zero?
          "Could not mark done: #{failed.first["error"] || last_line(@inbox_error_output.string)}"
        else
          "Marked #{done} of #{rows.size} inbox items done; #{failed.size} failed: #{failed.first["error"]}"
        end
      rescue Workspace::Error => e
        @status = cause_and_hint(e.message) || "Could not mark inbox items done"
      end

      def clear(*buffers)
        buffers.each do |buffer|
          buffer.truncate(0)
          buffer.rewind
        end
      end

      def inbox_ids(situation)
        Array(situation.dig("refs", "inbox"))
      end

      # The step of a `gate:<run>:<step>` key.
      def gate_step(situation)
        situation["key"].to_s.split(":", 3)[2]
      end

      def available?(key, situation = nil)
        case key
        when "f" then !(@focus.nil? || @focus_output.nil?)
        when "p" then !@tmux.nil?
        when "h", "s", "t" then !(@work_queue.nil? || @work_queue_output.nil? || @work_queue_error_output.nil?)
        when "u" then (situation && release?(situation)) ? available?("h", nil) : available?("r", nil)
        when "P", "r", "a" then !(@workflow.nil? || @workflow_output.nil? || @workflow_error_output.nil?)
        when "d" then !(@inbox.nil? || @inbox_output.nil? || @inbox_error_output.nil?)
        when "i" then ![@ask, @ask_output, @ask_error_output, @workspace_root, @project_detector].any?(&:nil?)
        else false
        end
      end

      # Answers an ask in the asking workspace's own store. The question is the situation's `reason`, which the
      # digest took from the ask (cleaned and cut at 200 characters). The question is the prompt text of the line read on the
      # status row, and the answer goes to {Commands::Ask#answer} with the asking workspace's
      # checkout as `working_dir:`, never the cockpit's own directory.
      def answer(situation, terminal)
        workspace = situation["workspace"]
        id = situation.dig("refs", "ask")
        root = @workspace_root.call(workspace)
        unless root && @project_detector.detect(root) == workspace
          return @status = "can't reach #{workspace}'s questions"
        end
        text = ask_line(situation, terminal)
        return @status = "Cancelled: answer to #{id}" if text.nil? || text.strip.empty?
        clear(@ask_output, @ask_error_output)
        @status = deliver_answer(id, text, root)
      rescue Workspace::Error => e
        @status = cause_and_hint(e.message) || "Could not answer #{id}"
      ensure
        @redraw = true
      end

      # Answers with delivery. An ask with no pane fails before its answer is stored, so it is answered again
      # without delivery.
      def deliver_answer(id, text, root)
        @ask.answer(id, text, working_dir: root, deliver: true)
        last_line(@ask_output.string) || "Answered #{id}"
      rescue Workspace::Error => e
        raise unless e.code == "no_pane"
        clear(@ask_output, @ask_error_output)
        @ask.answer(id, text, working_dir: root, deliver: false)
        "Answered #{id} (not typed: no pane)"
      end

      def ask_line(situation, terminal)
        question = "#{situation["workspace"]} asks: #{situation["reason"]}"
        rows, cols = terminal.size
        rows = @size[0] || rows
        cols = @size[1] || cols
        prompt = "#{TerminalText.escape(question)[0, [cols - 12, 10].max]} > "
        terminal.read_line(prompt, row: [rows - 1, 1].max)
      end

      def focus(situation)
        @focus_output.truncate(0)
        @focus_output.rewind
        @focus.call(situation["workspace"], pane: pane_of(situation))
        @status = last_line(@focus_output.string) || "Focused #{situation["workspace"]}"
      rescue Workspace::Error => e
        @status = cause_and_hint(e.message) || "Could not focus #{situation["workspace"]}"
      end

      def peek(situation)
        pane = pane_of(situation)
        text = @tmux.capture_pane_by_id(pane, lines: PEEK_LINES)
        if text.nil?
          @status = "pane #{pane} is gone"
        else
          @overlay = {type: :peek, title: "#{situation["workspace"]} #{pane}", text: text}
        end
      rescue Workspace::Error => e
        @status = cause_and_hint(e.message) || "Could not read pane #{pane}"
      end

      # The first and last line of a message, so the cause and the hint both show. When both don't fit
      # {DEFAULT_WIDTH} columns, the cause is cut and the hint stays whole.
      def cause_and_hint(text)
        lines = text.to_s.lines.map(&:strip).reject(&:empty?)
        return lines.first if lines.size < 2
        cause, hint = lines.first, lines.last
        room = DEFAULT_WIDTH - hint.length - 3
        cause = "#{cause[0, room - 1]}…" if cause.length > room && room > 10
        "#{cause} — #{hint}"
      end

      def pane_of(situation)
        situation.dig("refs", "pane") || situation.dig("tmux", "pane")
      end

      def first_line(text)
        text.to_s.lines.map(&:strip).reject(&:empty?).first
      end

      def last_line(text)
        text.to_s.lines.map(&:strip).reject(&:empty?).last
      end

      def start_follow(cursor, only, feed, stop)
        stopping = false
        sleeper = lambda do |seconds|
          next unless stop.pop(timeout: seconds)
          stopping = true
          raise Interrupt
        end
        digest = @digest_factory.call(output: LineSink.new(feed), sleeper: sleeper)
        thread = Thread.new do
          digest.call(follow: true, json: true, only: only, since: cursor)
          feed << [:error, FEED_ENDED] unless stopping
        rescue Interrupt
          feed << [:error, FEED_ENDED] unless stopping
        rescue Exception => e # rubocop:disable Lint/RescueException
          feed << [:error, "Live feed stopped: #{e.message}"]
        end
        thread.report_on_exception = false
        thread
      end

      # Signals both background threads first, then waits for them against one shared deadline and kills what
      # is still going, so a hung batch or read can't hold quit much past +join_timeout+.
      def stop_threads(follow, stop, work, wake)
        stop&.push(:stop)
        wake&.close
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @join_timeout
        [follow, work].compact.each do |thread|
          next if thread.join([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max)
          thread.kill
          thread.join(@join_timeout)
        end
      end

      # Applies what the threads queued. Of several work results only the last is applied.
      def drain(feed, model, only, work_wake)
        changed = false
        work = nil
        until feed.empty?
          kind, value = feed.pop
          case kind
          when :error
            @feed_error = value
          when :work
            @work_error = nil
            @work_ready = true
            work = value
          when :work_error
            @work_error = value
          else
            @folded = true
            @feed_error = nil
            changed = true
            model.apply_line(value)
          end
        end
        model.replace_work(split_work(work)) if work
        work_wake << :wake if changed && work_wake
        reload(model, only) if model.reload_needed?
      end

      def reload(model, only)
        model.apply_document(read_document(only))
        @feed_error = nil
      rescue Workspace::Error, JSON::ParserError => e
        @status = "Could not read the digest again: #{e.message}"
      end

      # The work items, or none when no source was given.
      def read_work
        @work_items ? split_work(@work_items.call) : []
      end

      # A work source gives items, or a work document: its items, and `complete: false` when some are missing.
      # Notes whether the last read was partial.
      def split_work(result)
        if result.is_a?(Hash)
          @work_partial = result["complete"] == false
          Array(result["items"])
        else
          @work_partial = false
          Array(result)
        end
      end

      # The `once:` read, on the calling thread: a failure shows on the status line and leaves the section empty.
      def first_work
        read_work
      rescue => e
        @work_error = "Could not read work: #{e.message}"
        []
      end

      # The first live read, on the key loop's thread and over no daemon; a failure shows like {#first_work}'s.
      def quick_work
        @first_work_items ? split_work(@first_work_items.call) : []
      rescue => e
        @work_error = "Could not read work: #{e.message}"
        []
      end

      # Reads the work items at once, then every +work_interval+ seconds and whenever the key loop wakes it, and
      # hands each result to the key loop through +feed+. Hold and release write no event, so only a reread sees them.
      # Wakes queued before a read starts are dropped, so a burst of changes makes one read. Closing +wake+ stops
      # the thread, and a read that ends after that is dropped. A failed read sends its message and keeps the
      # last items; anything worse than a StandardError ends the thread with a message.
      def start_work(feed, wake)
        return nil unless @work_items
        interval = @work_interval
        wake << :wake
        thread = Thread.new do
          loop do
            wake.pop(timeout: interval)
            break if wake.closed?
            wake.clear
            begin
              items = @work_items.call
              break if wake.closed?
              feed << [:work, items]
            rescue => e
              feed << [:work_error, "Could not read work: #{e.message}"]
            end
          end
        rescue Exception => e # rubocop:disable Lint/RescueException
          feed << [:work_error, "Work feed stopped: #{e.message}"]
        end
        thread.report_on_exception = false
        thread
      end

      # The last saved digest state, never folded: nothing here waits on the lock or a daemon. Until the follow
      # thread sends its first line, the header says when it was saved, or that it is reading when nothing was.
      def saved_document(only)
        buffer = StringIO.new
        @digest_factory.call(output: buffer, sleeper: ->(_seconds) {}).call(saved: true, json: true, only: only)
        document = JSON.parse(buffer.string)
        @saved_at = document["saved_at"]
        document
      end

      def read_document(only)
        buffer = StringIO.new
        @digest_factory.call(output: buffer, sleeper: ->(_seconds) {}).call(json: true, only: only)
        JSON.parse(buffer.string)
      end
    end
  end
end
