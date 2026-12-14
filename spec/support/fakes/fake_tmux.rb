# frozen_string_literal: true

# The shared fake of Workspace::Tmux. It records the calls specs read back and answers from data the
# example gives it; nothing starts a process. `fake_contract_spec` checks that it accepts every call
# the real class accepts.
#
#   FakeTmux.new                                    # a quiet server: no sessions, no panes
#   FakeTmux.new(screens: ["❯ "], details: [{id: "%18", window: 0, index: 1}], session_name: "app")
#   FakeTmux.new(sessions: ["ws-alpha"], session_names: {"alpha" => "ws-alpha"})
class FakeTmux
  # Methods that only read or script the fake, so the real class has nothing to compare them with.
  CONTROL_METHODS = %i[
    sent_keys sent_key_names captured_output captured_output= pane_indexes pane_indexes= delivery_status delivery_status=
    delivered texts details details= screens screens= screen_script screen_script= on_deliver on_deliver= on_details
    on_details= statuses statuses= capture_calls sessions_calls sessions_strict_args styled_screens styled_screens=
    server_pid server_pid= start_commands start_commands= session_gone session_gone=
    opened_windows killed_windows marked_windows refuse_marks refuse_marks= review_window_list review_window_list= session_server_pid session_server_pid= renumber_windows renumber_windows= review_windows_by_session review_windows_by_session=
  ].freeze

  attr_reader :sent_keys, :sent_key_names, :capture_calls, :sessions_calls, :sessions_strict_args, :opened_windows, :killed_windows
  # @return [Array<Array(String, String)>] each window `mark_review_window` marked, with its new mark
  attr_reader :marked_windows
  # @return [Boolean] `mark_review_window` refuses every window, as tmux failing would
  attr_accessor :refuse_marks
  # @return [Array<Hash>] what `review_windows` lists
  attr_accessor :review_window_list
  # @return [String, nil] what `server_pid_for_session` answers (nil: `server_pid`)
  attr_accessor :session_server_pid
  # @return [Boolean, nil, Hash] what `renumber_windows?` answers: one value, or a Hash of session (nil: global) to value
  attr_accessor :renumber_windows
  # @return [Hash{String=>Array<Hash>}, nil] what `review_windows` lists per session; nil lists `review_window_list` for every one
  attr_accessor :review_windows_by_session
  attr_accessor :styled_screens, :server_pid, :start_commands, :session_gone, :captured_output, :pane_indexes, :delivery_status, :details, :screens, :screen_script, :on_deliver,
    :on_details, :statuses

  # @param sessions [Array<String>] what `sessions` lists
  # @param session_workspaces [Array<Array(String, String)>, nil] what `session_workspaces` lists (default: `sessions`, each with no workspace)
  # @param sessions_error [Exception, nil] raised by `sessions` and `session_workspaces`
  # @param session_name [String, nil] the one name `session_name_for` gives every config (default: the config)
  # @param session_names [Hash{String=>String}] a name per config, before `session_name`
  # @param sockets [Hash{String=>String}] `custom_socket_option` per config, before `socket_args`
  # @param socket_args [Hash{String=>Array<String>}] `socket_arguments` per config (`["-L", "name"]`)
  # @param details [Array<Hash>, nil] what `pane_details` lists (`window: nil` lists all, else one window); nil lists none
  # @param strict_windows [Boolean] `pane_details` refuses a call that does not ask for every window
  # @param screens [Array<String>] the screens `capture_screen` shows in turn, the last one repeating
  # @param styled_screens [Array<String>, nil] the answers of `capture_screen_styled` in turn, the last repeating (default: `screens`); an entry may be `[screen, history_rows]` for `capture_screen_scrollback` (plain `capture_screen_styled` gives the screen)
  # @param server_pid [String, nil] what `server_pid_for_pane` answers
  # @param start_commands [Array<Hash>] what `pane_start_commands` lists
  # @param session_gone [Boolean] what `session_gone?` answers
  # @param typing [Boolean] the pane shows what is typed: a delivery with Enter puts the first screen back (the input
  #   line empties), one without Enter fills the empty input line of the screen shown with the text, and the
  #   outcome is `:submitted` or `:pasted` (unless `statuses` says otherwise)
  # @param captures [Array<String>, nil] the answers of `capture_pane` in turn, the last repeating (default: `captured_output`)
  # @param pane_sessions [Hash{String=>String}] the session `session_name_for_pane` names for a pane id (nil for one not listed)
  # @param client_sessions [Hash{String=>String}] the session `client_session_name` names for a `$TMUX` value (nil for one not listed)
  def initialize(sessions: [], session_workspaces: nil, sessions_error: nil, session_name: nil, session_names: {}, sockets: {}, socket_args: {}, details: nil,
    strict_windows: false, screens: [""], captures: nil, styled_screens: nil, server_pid: "4242", start_commands: [], session_gone: false, typing: false,
    pane_sessions: {}, client_sessions: {})
    @pane_sessions = pane_sessions
    @client_sessions = client_sessions
    @typing = typing
    @blank = screens.first
    @sessions = sessions
    @session_workspaces = session_workspaces
    @sessions_error = sessions_error
    @session_name = session_name
    @session_names = session_names
    @sockets = sockets
    @socket_args = socket_args
    @details = details
    @strict_windows = strict_windows
    @screens = screens.dup
    @captures = captures&.dup
    @styled_screens = styled_screens&.dup
    @server_pid = server_pid
    @start_commands = start_commands
    @session_gone = session_gone
    @sent_keys = []
    @opened_windows = []
    @killed_windows = []
    @marked_windows = []
    @review_window_list = []
    @sent_key_names = []
    @captured_output = ""
    @pane_indexes = [0, 1, 2]
    @delivery_status = :submitted
    @statuses = []
    @capture_calls = 0
    @sessions_calls = 0
    @sessions_strict_args = []
    @mutex = Mutex.new
  end

  def sessions(strict: false)
    @sessions_strict_args << strict
    @sessions_calls += 1
    raise @sessions_error if @sessions_error
    @sessions
  end

  def session_workspaces
    raise @sessions_error if @sessions_error
    @session_workspaces || @sessions.map { |session| [session, nil] }
  end

  def start_server = nil

  def kill_session(_name, project: nil, socket: nil) = nil

  def custom_socket_option(config_name) = @sockets.fetch(config_name) { socket_arguments(config_name)&.first }

  def socket_arguments(config_name) = @socket_args[config_name]

  def rename_window(_session, _index, _name) = nil

  def resize_pane(_session, _pane, _size) = true

  def capture_layout(_session, **_opts) = "layout-string"

  def apply_layout(_session, _layout, **_opts) = true

  def send_key(session, pane, key_name)
    sent_key_names << {session: session, pane: pane, key: key_name}
    true
  end

  def capture_pane(_session, _pane, **_opts)
    @mutex.synchronize do
      @capture_calls += 1
      next @captured_output unless @captures
      (@captures.size > 1) ? @captures.shift : @captures.first
    end
  end

  def capture_pane_by_id(pane_id, lines: 100, all: false, join: false)
    capture_pane(nil, pane_id, lines: lines, all: all, join: join)
  end

  # Records the window and answers with the next ids (`%100`, `@100`, ...), pid 4242.
  def open_window(session, name:, cwd:, command:, env: {}, option: nil, store: nil)
    number = 100 + @opened_windows.size
    opened = {pid: 4242, pane: "%#{number}", window: "@#{number}"}
    @opened_windows << opened.merge(session: session, name: name, cwd: cwd, command: command, env: env, option: option, store: store)
    if option
      @review_window_list << {window: opened[:window], name: name, review: option, pane: opened[:pane], pid: opened[:pid], store: store}
    end
    opened
  end

  # A copy, as each real listing is a new one: a window killed while a caller walks it stays in the walk.
  def review_windows(session, timeout: nil) = (@review_windows_by_session ? @review_windows_by_session.fetch(session, []) : @review_window_list).map(&:dup)

  # Moves a listed window's mark; false for a window it does not list.
  def mark_review_window(window, mark)
    listed = @review_window_list.find { |each| each[:window] == window }
    return false if listed.nil? || @refuse_marks
    listed[:review] = mark
    @marked_windows << [window, mark]
    true
  end

  # False for a window it never opened or listed.
  def kill_window(target, timeout: nil)
    known = @opened_windows.any? { |opened| opened[:window] == target } || @review_window_list.any? { |w| w[:window] == target }
    return false unless known
    @killed_windows << target
    @review_window_list.reject! { |w| w[:window] == target }
    true
  end

  def capture_screen(_target)
    return @screen_script.call if @screen_script

    (@screens.size > 1) ? @screens.shift : @screens.first
  end

  def capture_screen_styled(target)
    shown = next_styled_screen(target)
    shown.is_a?(Array) ? shown.first : shown
  end

  def capture_screen_scrollback(target)
    shown = next_styled_screen(target)
    return nil if shown.nil?

    raw, history_rows = shown
    Workspace::Tmux::StyledCapture.new(raw, history_rows || 0).freeze
  end

  def server_pid_for_pane(_pane_id, timeout: nil) = @server_pid

  def server_pid_for_session(_session_name, timeout: nil) = @session_server_pid || @server_pid

  def renumber_windows?(session_name = nil, timeout: nil) = @renumber_windows.is_a?(Hash) ? @renumber_windows[session_name] : @renumber_windows

  def pane_start_commands(_session) = @start_commands

  def session_gone?(_name) = @session_gone

  def send_keys(session, pane, text, enter: true)
    deliver(session, pane, text, enter: enter).ok?
  end

  # Records the send; the outcome is the next of `statuses`, else `delivery_status`.
  def deliver(session, pane, text, enter: true)
    type_into_screen(text, enter) if @typing
    sent_keys << {session: session, pane: pane, text: text, enter: enter}
    @on_deliver&.call(text)
    status = @statuses.shift || ((@typing && !enter) ? :pasted : delivery_status)
    Workspace::Tmux::Delivery.new(status: status, message: "fake #{status}")
  end

  # The sends in the shape the restart specs read.
  def delivered = sent_keys.map { |sent| {session: sent[:session], target: sent[:pane], text: sent[:text]} }

  def texts = sent_keys.map { |sent| sent[:text] }

  def panes(_session, **_opts) = @pane_indexes

  def find_pane_by_title(_session, _pattern, **_opts) = nil

  def pane_details(_session, window: "0", timeout: nil)
    raise ArgumentError, "expected every window" if @strict_windows && !window.nil?
    @on_details&.call
    return [] unless @details

    window.nil? ? @details : @details.select { |detail| detail[:window] == window.to_i }
  end

  def find_claude_pane(_session, **_opts) = 1

  def split_window(_session, **_opts) = 3

  def command_for(_project, **_opts) = "tmuxinator start test --attach"

  def session_name_for(config_name) = Workspace::Tmux.stored_session_name(config_session_name(config_name))

  def config_session_name(config_name) = @session_names.fetch(config_name) { @session_name || config_name }

  def session_exists?(name, project: nil) = @sessions.include?(name)

  def session_name_for_pane(pane_id, project: nil, strict: false) = @pane_sessions[pane_id]

  def client_session_name(tmux_env) = @client_sessions[tmux_env]

  def reattach_or_start(session, start)
    "tmux -CC attach -t #{session} || tmux has-session -t #{session} 2>/dev/null || #{start}"
  end

  private

  def next_styled_screen(target)
    return capture_screen(target) unless @styled_screens

    (@styled_screens.size > 1) ? @styled_screens.shift : @styled_screens.first
  end

  def type_into_screen(text, enter)
    @screens = [enter ? @blank : @screens.first.sub(/❯ \n\z/, "❯ #{text}\n────────\n")]
  end
end
