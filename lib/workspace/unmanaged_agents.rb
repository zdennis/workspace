# frozen_string_literal: true

module Workspace
  # The coding agents running in raw tmux sessions — sessions no workspace's
  # daemon owns (the map {SessionWorkspace} keeps knows which those are). The
  # blind spot of `workspace list` and `workspace sessions`: a pane like
  # `growth-engine-wt-puffins-1911` started outside workspace shows nowhere.
  #
  # The rows are read-only: no daemon there means no claims, no hook events
  # and no snapshot, so nothing can confirm a stop-then-relaunch, and no
  # restart is offered. What the row can say is the pane, the kind and the
  # would-be restart command; its state and session id are always null, since
  # only hooks report those.
  class UnmanagedAgents
    # @param sessions [#call] lists the tmux session names ({Tmux#sessions})
    # @param pane_details [#call] given a session name, answers its panes'
    #   details (+:id+, +:window+, +:index+, +:pid+, +:command+, +:cwd+)
    # @param session_workspace [#call] given a session name, the workspace whose
    #   daemon owns it, or nil ({SessionWorkspace#call})
    # @param detector [Workspace::AgentDetector] names the agent in a pane
    # @param process_tree [Workspace::ProcessTree] the snapshot the detector reads
    # @param resume_command [Workspace::AgentResumeCommand, nil] builds the would-be
    #   restart command; nil leaves it out
    def initialize(sessions:, pane_details:, session_workspace:, detector:, process_tree:, resume_command: nil)
      @sessions = sessions
      @pane_details = pane_details
      @session_workspace = session_workspace
      @detector = detector
      @process_tree = process_tree
      @resume_command = resume_command
    end

    # Every agent in a raw tmux session, ordered by session, window, index.
    #
    # @return [Array<Hash>] rows in the shape `ai list` reports
    def call
      rows = []
      seen = []
      tree = @process_tree.snapshot
      @sessions.call.each do |session|
        next if seen.include?(session)
        seen << session
        next if @session_workspace.call(session)
        @pane_details.call(session).each do |detail|
          found = @detector.call(command: detail[:command], pid: detail[:pid], tree: tree)
          next unless found
          rows << row(session, detail, found)
        end
      end
      rows.sort_by { |row| [row["session"], row["window"], row["index"]] }
    end

    private

    def row(session, detail, found)
      kind = found[:provider]
      {
        "session" => session,
        "window" => detail[:window],
        "index" => detail[:index],
        "pane" => "#{detail[:window]}.#{detail[:index]}",
        "pane_id" => detail[:id],
        "kind" => kind,
        "label" => AgentProvider.find(kind)&.label || kind,
        "state" => nil,
        "mode" => nil,
        "session_id" => nil,
        "unmanaged" => true,
        "restartable" => false,
        "restart_command" => restart_command(session, detail, kind)
      }
    end

    def restart_command(session, detail, kind)
      return nil unless @resume_command
      @resume_command.call(workspace: session, cwd: detail[:cwd], kind: kind, session_id: nil, flags: [], mode: :continue)
    end
  end
end
