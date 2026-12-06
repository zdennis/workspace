module Workspace
  # Where a client finds a workspace's tmux session: the socket its tmuxinator
  # config starts it on and the session name tmux stores.
  class TmuxSocketBlock
    # @param tmux [Workspace::Tmux] reads the socket arguments and session name
    def initialize(tmux:)
      @tmux = tmux
    end

    # @param name [String] workspace name
    # @return [Hash] +"socket"+ (+kind+ is +path+ for `-S`, +name+ for `-L`; the
    #   default server is the name +default+) and +"session"+
    def for(name)
      flag, value = @tmux.socket_arguments(name)
      socket = case flag
      when "-S" then {"kind" => "path", "value" => value}
      when "-L" then {"kind" => "name", "value" => value}
      else {"kind" => "name", "value" => "default"}
      end
      {"socket" => socket, "session" => @tmux.session_name_for(name)}
    end
  end
end
