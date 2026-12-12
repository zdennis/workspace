require "open3"
require "tempfile"

module Workspace
  # Manages iTerm2 window operations: finding, focusing, positioning, and closing windows.
  # Separated from session/pane lifecycle (handled by ITerm).
  class WindowManager
    # One focus step that did not run to success.
    #
    # `step` is the step's first word, `exit_status` the process's exit code
    # (nil when it could not be run), `stderr` what it wrote.
    StepFailure = Struct.new(:step, :exit_status, :stderr)

    DETACHED_STEPS = %w[dim highlight].freeze
    DETACHED_WAIT = ConfigSchema::DEFAULT_FOCUS_DETACHED_WAIT

    # @param config [Workspace::Config] configuration for window_tool path
    # @param logger [Workspace::Logger] debug logger
    # @param osascript [#call] runs an AppleScript with a time limit
    # @param detached_wait [Numeric] seconds a detached step is watched before it counts as started
    def initialize(config:, logger: Workspace::Logger.new, osascript: OsascriptRunner.new, detached_wait: DETACHED_WAIT)
      @config = config
      @logger = logger
      @osascript = osascript
      @detached_wait = detached_wait
    end

    # @param window_id [String, Integer] iTerm window ID
    # @return [Boolean] whether the window exists
    def window_exists?(window_id)
      iterm_windows.key?(window_id.to_i)
    end

    # @param title [String] window title to search for (exact project name match)
    # @return [String, nil] window ID string or nil
    def find_window_by_title(title)
      pattern = /#{Regexp.escape(title)}(?=[\s\[\]]|$)/i
      best_id = nil
      best_len = Float::INFINITY
      iterm_windows.each do |wid, wname|
        if wname.match?(pattern) && wname.length < best_len
          best_id = wid.to_s
          best_len = wname.length
        end
      end
      best_id
    end

    # @param project [String] project name
    # @return [String, nil] window ID string or nil
    def find_window_for_project(project)
      title_to_find = "workspace-#{project}"
      find_window_by_title(title_to_find)
    end

    # Returns all iTerm2 windows as a hash of window_id => title.
    # Uses window-tool for fast, reliable window enumeration.
    #
    # @return [Hash<Integer, String>] map of window_id => title
    def iterm_windows
      require "json"
      output, _, status = window_tool("list", "--app", "iTerm2", "--json")
      return {} unless status.success?

      windows = JSON.parse(output)
      result = {}
      windows.each do |w|
        result[w["window_id"].to_i] = w["title"].to_s
      end
      result
    end

    # Window ids of iTerm2's windows in the order window-tool lists them,
    # which is front to back, so the first is the one in front.
    #
    # @return [Array<Integer>]
    # @raise [Workspace::Error] when window-tool fails
    def window_ids_front_to_back
      require "json"
      output, _, status = window_tool("list", "--app", "iTerm2", "--json")
      raise Workspace::Error, "window-tool list failed. Is window-tool installed?" unless status.success?
      JSON.parse(output).map { |w| w["window_id"].to_i }
    end

    # @param window_id [String, Integer] window ID (CGWindowID)
    # @return [Boolean] whether the window was focused
    def focus_by_id(window_id)
      args = [@config.window_tool, "focus", "id=#{window_id}"]
      @logger.debug { "window_manager: focus #{args.join(" ")}" }
      _, _, status = window_tool(*args.drop(1))
      @logger.debug { "window_manager: focus result=#{status.success?}" }
      status.success?
    end

    # Runs window-tool steps on a window, in order, stopping at the first failure.
    # `dim` and `highlight` start detached and are counted as started once they
    # have run past the given wait or exited 0; every other step runs to its end.
    #
    # @param window_id [String, Integer] window ID (CGWindowID)
    # @param steps [Array<Array<String>>] token arrays, e.g. `[["center"], ["dim", "--duration", "3"]]`
    # @param wait [Numeric] seconds a detached step is watched before it counts as started;
    #   the `focus.detached_wait` config when `focus` passes one, else {DETACHED_WAIT}
    # @return [StepFailure, nil] the first failure, nil when every step ran
    def run_focus_steps(window_id, steps, wait: @detached_wait)
      steps.each do |tokens|
        args = [tokens.first, "id=#{window_id}", *tokens.drop(1)]
        @logger.debug { "window_manager: step #{args.join(" ")}" }
        failure = DETACHED_STEPS.include?(tokens.first) ? run_detached(tokens.first, args, wait: wait) : run_foreground(tokens.first, args)
        return failure if failure
      end
      nil
    end

    # Highlights a window and waits for the highlight to end.
    #
    # @param window_id [String, Integer] window ID (CGWindowID)
    # @param color [String] highlight color
    # @return [Boolean] whether window-tool succeeded
    def highlight_by_id(window_id, color)
      _, _, status = window_tool("highlight", "id=#{window_id}", "--color", color)
      status.success?
    end

    # @param window_id [String, Integer] window ID (CGWindowID)
    # @return [Boolean] whether the window was shaken
    def shake_by_id(window_id)
      _, _, status = window_tool("shake", "id=#{window_id}")
      status.success?
    end

    # @return [Set<Integer>] set of window IDs for all current iTerm windows
    # @raise [Workspace::Error] if window-tool fails
    def live_window_ids
      require "json"
      @logger.debug { "window_manager: listing live window IDs" }
      output, _, status = window_tool("list", "--app", "iTerm2", "--json")
      unless status.success?
        raise Workspace::Error, "window-tool list failed. Is window-tool installed?"
      end
      windows = JSON.parse(output)
      ids = Set.new(windows.map { |w| w["window_id"].to_i })
      @logger.debug { "window_manager: found #{ids.size} live window(s)" }
      ids
    end

    # Returns the current bounds for all requested windows in a single call.
    #
    # @param window_ids [Array<Integer, String>] window IDs to look up
    # @return [Hash<Integer, Hash>] map of window_id => {x:, y:, width:, height:}
    def all_window_bounds(window_ids)
      require "json"
      output, _, status = window_tool("list", "--app", "iTerm2", "--json")
      return {} unless status.success?

      windows = JSON.parse(output)
      id_set = Set.new(window_ids.map(&:to_i))
      result = {}
      windows.each do |w|
        wid = w["window_id"].to_i
        if id_set.include?(wid)
          result[wid] = {x: w["x"], y: w["y"], width: w["width"], height: w["height"]}
        end
      end
      result
    end

    # The connected screens, from `window-tool screens --json`.
    #
    # @return [Array<Hash>] one `{x:, y:, width:, height:, visible_x:, visible_y:, visible_width:, visible_height:}`
    #   per screen — x/y/width/height are its full frame, the visible_* keys the
    #   area not taken by the menu bar and Dock (the frame's values when the
    #   screen reports none); empty when window-tool fails or answers something unreadable
    def screens
      require "json"
      output, _, status = window_tool("screens", "--json")
      return [] unless status.success?

      JSON.parse(output).filter_map do |s|
        rect = %w[frame_x frame_y frame_width frame_height].map { |key| s[key] }
        next unless rect.all?(Numeric)
        visible = %w[visible_x visible_y visible_width visible_height].map { |key| s[key] }
        visible = rect unless visible.all?(Numeric)
        {x: rect[0], y: rect[1], width: rect[2], height: rect[3],
         visible_x: visible[0], visible_y: visible[1], visible_width: visible[2], visible_height: visible[3]}
      end
    rescue JSON::ParserError, NoMethodError, TypeError
      []
    end

    # Centers the window on the visible area of the screen it is on, keeping its size.
    #
    # @param window_id [String, Integer] window ID (CGWindowID)
    # @return [Array<Integer>, false] the new `[x, y]`, or false when the window's
    #   bounds or the screens could not be read, or the move did not complete
    def center_window(window_id)
      bounds = all_window_bounds([window_id])[window_id.to_i]
      return false unless bounds
      screen = screen_for_window(bounds)
      return false unless screen

      x, y = self.class.center_position(bounds: bounds, screen: screen)
      return false unless set_window_bounds(window_id, x, y, bounds[:width], bounds[:height])
      [x, y]
    end

    # Where centering puts a window: the top-left of the centered rect. Pure, for tests.
    #
    # @param bounds [Hash] `{x:, y:, width:, height:}` of the window
    # @param screen [Hash] the screen's hash (from {#screens}, or any hash carrying
    #   visible_* values that fall back to x/y/width/height)
    # @return [Array<Integer>] `[x, y]`
    def self.center_position(bounds:, screen:)
      vx = screen[:visible_x] || screen[:x]
      vy = screen[:visible_y] || screen[:y]
      vw = screen[:visible_width] || screen[:width]
      vh = screen[:visible_height] || screen[:height]
      [vx + ((vw - bounds[:width]) / 2), vy + ((vh - bounds[:height]) / 2)]
    end

    # @param window_id [String, Integer] window ID (CGWindowID)
    # @param x [Integer] x position
    # @param y [Integer] y position
    # @param width [Integer] window width
    # @param height [Integer] window height
    # @return [void]
    def set_window_bounds(window_id, x, y, width, height)
      @logger.debug { "window_manager: move id=#{window_id} to #{x},#{y} #{width}x#{height}" }
      system(@config.window_tool, "move", "id=#{window_id}", x.to_s, y.to_s, width.to_s, height.to_s)
    end

    # @param window_id [String, Integer] iTerm window ID
    # @return [Boolean] whether iTerm2 ran the script within the time limit
    def close_window(window_id)
      script = <<~APPLESCRIPT
        tell application "iTerm2"
          try
            close (window id #{window_id})
          end try
        end tell
      APPLESCRIPT
      @osascript.call(script).success?
    end

    private

    # The screen the window is on: the one whose full frame holds the window's
    # center, else the one sharing the most of its area.
    #
    # @param bounds [Hash] `{x:, y:, width:, height:}` of the window
    # @return [Hash, nil] a screen hash, or nil when no screens are connected
    def screen_for_window(bounds)
      all = screens
      return nil if all.empty?

      center_x = bounds[:x] + bounds[:width] / 2
      center_y = bounds[:y] + bounds[:height] / 2
      containing = all.find do |s|
        center_x >= s[:x] && center_x < s[:x] + s[:width] &&
          center_y >= s[:y] && center_y < s[:y] + s[:height]
      end
      return containing if containing

      all.max_by { |s| overlap_area(bounds, s) }
    end

    # @param bounds [Hash] the window's bounds
    # @param screen [Hash] a screen's full-frame hash
    # @return [Integer] the shared area, 0 when they do not overlap
    def overlap_area(bounds, screen)
      width = [bounds[:x] + bounds[:width], screen[:x] + screen[:width]].min - [bounds[:x], screen[:x]].max
      height = [bounds[:y] + bounds[:height], screen[:y] + screen[:height]].min - [bounds[:y], screen[:y]].max
      return 0 if width <= 0 || height <= 0
      width * height
    end

    FailedStatus = Struct.new(:success?, :exitstatus)

    def run_foreground(step, args)
      _, err, status = window_tool(*args)
      return nil if status.success?
      StepFailure.new(step, status.exitstatus, err.to_s.scrub)
    end

    def run_detached(step, args, wait: @detached_wait)
      errfile = Tempfile.new("window-tool-err")
      pid = Process.spawn(@config.window_tool, *args, pgroup: true, in: File::NULL,
        out: File::NULL, err: errfile.path, chdir: "/")
      status = wait_briefly(pid, wait)
      if status.nil?
        Process.detach(pid)
        return nil
      end
      return nil if status.success?
      StepFailure.new(step, status.exitstatus, File.read(errfile.path, 4096).to_s.dup.force_encoding("UTF-8").scrub)
    rescue SystemCallError => e
      @logger.debug { "window_manager: could not run window-tool: #{e.message}" }
      StepFailure.new(step, nil, e.message)
    ensure
      errfile&.close!
    end

    def wait_briefly(pid, wait)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
      loop do
        reaped = Process.wait2(pid, Process::WNOHANG)
        return reaped[1] if reaped
        return nil if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        sleep 0.01
      end
    rescue Errno::ECHILD
      nil
    end

    # Runs window-tool. A missing window-tool (e.g. on a headless machine)
    # reads as a failed run instead of raising, so callers report it the way
    # they report any other window-tool failure.
    def window_tool(*args)
      Open3.capture3(@config.window_tool, *args)
    rescue SystemCallError => e
      @logger.debug { "window_manager: could not run window-tool: #{e.message}" }
      ["", e.message, FailedStatus.new(false)]
    end
  end
end
