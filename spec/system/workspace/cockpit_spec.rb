require "spec_helper"
require "tmpdir"
require "open3"
require "rbconfig"

RSpec.describe "workspace cockpit (bin/workspace in a throwaway HOME)" do
  let(:tmpdir) { Dir.mktmpdir("ws-cockpit") }
  let(:home) { File.join(tmpdir, "home") }
  let(:bin) { File.join(PROJECT_ROOT, "bin", "workspace") }
  let(:env) do
    {"HOME" => home, "XDG_STATE_HOME" => File.join(home, ".local", "state"), "XDG_CONFIG_HOME" => File.join(home, ".config"),
     "TMPDIR" => tmpdir, "TMUX" => nil, "TMUX_PANE" => nil, "WORKSPACE_DEBUG" => nil}
  end

  before { FileUtils.mkdir_p(File.join(home, ".local", "state", "workspace", ".events")) }
  after { FileUtils.remove_entry(tmpdir) if File.directory?(tmpdir) }

  def run_cli(*args)
    Open3.capture3(env, RbConfig.ruby, bin, *args, chdir: tmpdir, stdin_data: "")
  end

  it "prints the all-clear frame with --once at the given size" do
    out, err, status = run_cli("cockpit", "--once", "--width", "100", "--height", "30")

    expect(status.exitstatus).to eq(0), err
    lines = out.lines.map(&:chomp)
    expect(lines.size).to eq(30)
    expect(lines.map(&:length).max).to be <= 100
    expect(out).to include("all clear").and include("q quit")
    expect(out).not_to include("\e[")
  end

  it "prints its help" do
    out, err, status = run_cli("cockpit", "--help")

    expect(status.exitstatus).to eq(0), err
    expect(out).to start_with("Usage: workspace cockpit [--once]")
  end

  it "refuses to run interactively without a terminal" do
    out, err, status = run_cli("cockpit")

    expect(status.exitstatus).to eq(1)
    expect(out).to eq("")
    expect(err).to include("cockpit needs a terminal on stdin and stdout; use --once to print one frame")
  end

  it "refuses an unknown class" do
    _out, err, status = run_cli("cockpit", "--once", "--class", "urgent")

    expect(status.exitstatus).to eq(1)
    expect(err).to include("Unknown class: urgent.")
  end
end
