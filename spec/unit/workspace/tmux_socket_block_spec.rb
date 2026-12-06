require "spec_helper"

RSpec.describe Workspace::TmuxSocketBlock do
  def block_for(args, session: "sess")
    tmux = instance_double(Workspace::Tmux, socket_arguments: args, session_name_for: session)
    described_class.new(tmux: tmux).for("ws")
  end

  it "reports a -S socket as a path" do
    expect(block_for(["-S", "/tmp/s.sock"])).to eq("socket" => {"kind" => "path", "value" => "/tmp/s.sock"}, "session" => "sess")
  end

  it "reports a -L socket as a name" do
    expect(block_for(["-L", "mine"])["socket"]).to eq("kind" => "name", "value" => "mine")
  end

  it "reports no flag as the default server" do
    expect(block_for([])["socket"]).to eq("kind" => "name", "value" => "default")
  end

  it "carries the session name tmux stores" do
    expect(block_for([], session: "other")["session"]).to eq("other")
  end
end
