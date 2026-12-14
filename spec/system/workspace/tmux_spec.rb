require "tmpdir"

RSpec.describe Workspace::Tmux do
  let(:tmpdir) { Dir.mktmpdir }
  let(:config) { Workspace::Config.new(workspace_dir: tmpdir) }

  before { allow(config).to receive(:tmuxinator_dir).and_return(File.join(tmpdir, "tmuxinator")) }

  after { FileUtils.remove_entry(tmpdir) }

  describe "#sessions and #start_server" do
    let(:bin) { File.join(tmpdir, "bin") }
    let(:tmux) { described_class.new(config: config, command_timeout: 0.5) }

    def fake_tmux(body)
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "tmux"), "#!/bin/sh\n[ \"$1\" = warm ] && exit 0\n#{body}\n")
      File.chmod(0o755, File.join(bin, "tmux"))
      system(File.join(bin, "tmux"), "warm")
    end

    around do |example|
      original_path = ENV["PATH"]
      ENV["PATH"] = "#{bin}:#{original_path}"
      example.run
    ensure
      ENV["PATH"] = original_path
    end

    it "lists the session names tmux prints" do
      fake_tmux(%(printf 'alpha\\nbeta\\n'))
      expect(tmux.sessions).to eq(%w[alpha beta])
    end

    it "asks the server $TMUX names for the current client's session" do
      args_file = File.join(tmpdir, "args")
      fake_tmux(%(echo "$TMUX $*" > '#{args_file}'; echo foo_js))

      expect(tmux.client_session_name("/tmp/tmux-501/default,123,4")).to eq("foo_js")
      expect(File.read(args_file).strip).to eq("/tmp/tmux-501/default,123,4 -S /tmp/tmux-501/default display-message -p -t $4 \#{session_name}")
    end

    it "answers no client session when tmux fails" do
      fake_tmux("exit 1")

      expect(tmux.client_session_name("/tmp/tmux-501/default,123,4")).to be_nil
    end

    it "answers nil for the client's session and a pane's session when tmux doesn't answer, stopping it" do
      pid_file = File.join(tmpdir, "tmux.pid")
      fake_tmux("echo $$ > '#{pid_file}'\nexec sleep 30")

      expect(tmux.client_session_name("/tmp/tmux-501/default,123,4")).to be_nil
      expect { Process.kill(0, File.read(pid_file).to_i) }.to raise_error(Errno::ESRCH)
      expect(tmux.session_name_for_pane("%3")).to be_nil
    end

    it "raises, with strict, when tmux doesn't answer about a pane's session, so a wedged server is not a gone pane" do
      fake_tmux("exec sleep 30")

      expect { tmux.session_name_for_pane("%3", strict: true) }.to raise_error(Workspace::Error, /did not respond/)
    end

    it "answers nil, strict or not, when tmux says it has no such pane" do
      fake_tmux("echo \"can't find pane: %3\" >&2; exit 1")

      expect(tmux.session_name_for_pane("%3", strict: true)).to be_nil
    end

    it "names a pane's session through the bounded call" do
      fake_tmux(%(echo "$*" > '#{File.join(tmpdir, "args")}'; echo ws-app))

      expect(tmux.session_name_for_pane("%3")).to eq("ws-app")
      expect(File.read(File.join(tmpdir, "args")).strip).to eq("display-message -p -t %3 \#{session_name}")
    end

    it "answers no client session for a malformed $TMUX, asking tmux nothing" do
      args_file = File.join(tmpdir, "args")
      fake_tmux(%(echo "$*" > '#{args_file}'; echo foo_js))

      ["", "/tmp/tmux-501/default", "/tmp/tmux-501/default,123", "/tmp/tmux-501/default,123,", "/tmp/tmux-501/default,123,x4", ",123,4"].each do |value|
        expect(tmux.client_session_name(value)).to be_nil
      end
      expect(File.exist?(args_file)).to be false
    end

    it "treats a tmux that exits nonzero (no server) as no sessions" do
      fake_tmux("echo 'no server running' >&2; exit 1")
      expect(tmux.sessions).to eq([])
    end

    it "treats no server as no sessions even when strict" do
      fake_tmux("echo 'no server running' >&2; exit 1")
      expect(tmux.sessions(strict: true)).to eq([])
    end

    it "raises on any other tmux error when strict, but not otherwise" do
      fake_tmux("echo 'protocol version mismatch' >&2; exit 1")
      expect(tmux.sessions).to eq([])
      expect { tmux.sessions(strict: true) }.to raise_error(Workspace::Error, /protocol version mismatch/)
    end

    describe "#session_workspaces" do
      it "splits each session at the first colon and gives nil for one that records no workspace" do
        fake_tmux("printf 'app:app.worktree-x\\nplain:\\nodd:a:b\\n'")
        expect(tmux.session_workspaces).to eq([["app", "app.worktree-x"], ["plain", nil], ["odd", "a:b"]])
      end

      it "asks one list-sessions call for the session name and the @workspace option" do
        args_file = File.join(tmpdir, "args")
        fake_tmux("echo \"$@\" > '#{args_file}'")
        tmux.session_workspaces
        expect(File.read(args_file).strip).to eq("list-sessions -F \#{session_name}:\#{@workspace}")
      end

      [
        "no server running on /tmp/tmux-501/default",
        "no sessions",
        "error connecting to /tmp/tmux-501/default (No such file or directory)",
        "error connecting to /tmp/tmux-501/default (Connection refused)"
      ].each do |message|
        it "answers [] for '#{message}'" do
          fake_tmux("echo '#{message}' >&2; exit 1")
          expect(tmux.session_workspaces).to eq([])
        end
      end

      it "raises for any other failure" do
        fake_tmux("echo 'protocol version mismatch' >&2; exit 1")
        expect { tmux.session_workspaces }.to raise_error(Workspace::Error, /protocol version mismatch/)
      end

      it "raises for a failure with an empty message" do
        fake_tmux("exit 1")
        expect { tmux.session_workspaces }.to raise_error(Workspace::Error, /list-sessions failed/)
      end

      it "raises for an error connecting that is neither a missing socket nor a refusal" do
        fake_tmux("echo 'error connecting to /s (Permission denied)' >&2; exit 1")
        expect { tmux.session_workspaces }.to raise_error(Workspace::Error, /Permission denied/)
      end
    end

    it "stops a tmux that doesn't answer and raises naming the command" do
      pid_file = File.join(tmpdir, "tmux.pid")
      fake_tmux("echo $$ > '#{pid_file}'\nexec sleep 30")

      expect { tmux.sessions }.to raise_error(Workspace::Error, /tmux list-sessions did not respond within 0.5s/)
      pid = File.read(pid_file).to_i
      expect { Process.kill(0, pid) }.to raise_error(Errno::ESRCH)
    end

    it "raises when start-server doesn't answer" do
      fake_tmux("exec sleep 30")
      expect { tmux.start_server }.to raise_error(Workspace::Error, /tmux start-server did not respond/)
    end

    it "reports whether start-server succeeded" do
      fake_tmux("exit 0")
      expect(tmux.start_server).to be(true)
    end

    it "returns nil from start_server when tmux can't be run" do
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "tmux"), "not executable")
      File.chmod(0o644, File.join(bin, "tmux"))
      ENV["PATH"] = bin
      expect(tmux.start_server).to be_nil
    end

    describe "#session_gone?" do
      {
        "a missing session" => "can't find session: Notes",
        "a server that isn't running" => "no server running on /tmp/tmux-501/default",
        "a server with no socket" => "error connecting to /tmp/tmux-501/default (No such file or directory)"
      }.each do |name, text|
        it "is true on #{name}" do
          fake_tmux(%(echo "#{text}" >&2\nexit 1))
          expect(tmux.session_gone?("Notes")).to be(true)
        end
      end

      it "is false on a session that is there" do
        fake_tmux("exit 0")
        expect(tmux.session_gone?("Notes")).to be(false)
      end

      it "is false on a missing file that isn't the socket" do
        fake_tmux(%(echo "/etc/tmux.conf: No such file or directory" >&2\nexit 1))
        expect(tmux.session_gone?("Notes")).to be(false)
      end

      it "is false on any other failure" do
        fake_tmux(%(echo "error connecting to /tmp/tmux-501/default (Permission denied)" >&2\nexit 1))
        expect(tmux.session_gone?("Notes")).to be(false)
      end

      it "is false when tmux can't be run" do
        FileUtils.mkdir_p(bin)
        ENV["PATH"] = bin
        expect(tmux.session_gone?("Notes")).to be(false)
      end
    end

    describe "#session_exists? and #rename_session" do
      let(:args_file) { File.join(tmpdir, "args") }

      before { fake_tmux(%(echo "$@" >> '#{args_file}'\n[ "$1" = has-session ] && [ "$3" = "=Notes:" ] && exit 0\n[ "$1" = rename-session ] && exit 0\nexit 1)) }

      it "matches the session name exactly" do
        expect(tmux.session_exists?("Notes")).to be(true)
        expect(tmux.session_exists?("notes")).to be(false)
        expect(File.read(args_file)).to eq("has-session -t =Notes:\nhas-session -t =notes:\n")
      end

      it "renames the exactly named session" do
        expect(tmux.rename_session("Notes", "notes")).to be(true)
        expect(File.read(args_file)).to eq("rename-session -t =Notes: notes\n")
      end

      it "talks to the project's custom socket" do
        FileUtils.mkdir_p(File.join(tmpdir, "tmuxinator"))
        File.write(File.join(tmpdir, "tmuxinator", "workspace.Notes.yml"), "name: Notes\ntmux_options: -CC -L mysocket\n")

        tmux.session_exists?("Notes", project: "Notes")
        tmux.rename_session("Notes", "notes", project: "Notes")

        expect(File.read(args_file)).to eq("-L mysocket has-session -t =Notes:\n-L mysocket rename-session -t =Notes: notes\n")
      end
    end
  end

  describe "#command_for" do
    it "returns tmuxinator command using the namespaced config name" do
      tmux = described_class.new(config: config)
      expect(tmux.command_for("myproject")).to eq("tmuxinator start workspace.myproject --attach")
    end

    it "returns tmuxinator command when reattaching but session does not exist" do
      tmux = described_class.new(config: config)
      allow(tmux).to receive(:sessions).and_return([])
      expect(tmux.command_for("myproject", reattach: true)).to eq("tmuxinator start workspace.myproject --attach")
    end

    it "returns tmux attach command when reattaching and session exists, falling back to start only if the session is really gone" do
      config_path = config.config_path_for("myproject")
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, "name: myproject\nroot: /tmp\n")

      tmux = described_class.new(config: config)
      allow(tmux).to receive(:sessions).and_return(["myproject"])
      expect(tmux.command_for("myproject", reattach: true)).to eq(
        "tmux -CC attach -t \\=myproject: || tmux has-session -t \\=myproject: 2>/dev/null || tmuxinator start workspace.myproject --attach"
      )
    end

    it "shell-quotes a session name and tmuxinator config name containing shell metacharacters" do
      dangerous = %(pro"j$(touch pwned)`x` a\\b)
      config_path = config.config_path_for(dangerous)
      FileUtils.mkdir_p(File.dirname(config_path))
      File.write(config_path, "name: #{dangerous}\nroot: /tmp\n")

      tmux = described_class.new(config: config)
      allow(tmux).to receive(:sessions).and_return([dangerous])
      command = tmux.command_for(dangerous, reattach: true)

      expect(command).to eq(
        "tmux -CC attach -t #{Shellwords.escape("=#{dangerous}:")} || tmux has-session -t #{Shellwords.escape("=#{dangerous}:")} 2>/dev/null || " \
        "tmuxinator start #{Shellwords.escape("workspace.#{dangerous}")} --attach"
      )
    end
  end

  describe "#reattach_or_start" do
    it "builds a plain || chain with no braces" do
      tmux = described_class.new(config: config)
      expect(tmux.reattach_or_start("myproject", "tmuxinator start workspace.myproject --attach")).to eq(
        "tmux -CC attach -t \\=myproject: || tmux has-session -t \\=myproject: 2>/dev/null || tmuxinator start workspace.myproject --attach"
      )
    end
  end

  describe "#session_name_for" do
    it "returns the name field from the config file" do
      config = Workspace::Config.new
      config_path = File.join(tmpdir, "test-project.yml")
      File.write(config_path, "name: custom-session-name\nroot: /tmp\n")
      allow(config).to receive(:config_path_for).with("test-project").and_return(config_path)

      tmux = described_class.new(config: config)
      expect(tmux.session_name_for("test-project")).to eq("custom-session-name")
    end

    it "falls back to config_name when file has no name field" do
      config = Workspace::Config.new
      config_path = File.join(tmpdir, "test-project.yml")
      File.write(config_path, "root: /tmp\nwindows:\n  - main:\n")
      allow(config).to receive(:config_path_for).with("test-project").and_return(config_path)

      tmux = described_class.new(config: config)
      expect(tmux.session_name_for("test-project")).to eq("test-project")
    end

    it "falls back to config_name when file does not exist" do
      config = Workspace::Config.new
      allow(config).to receive(:config_path_for).with("missing").and_return(File.join(tmpdir, "missing.yml"))

      tmux = described_class.new(config: config)
      expect(tmux.session_name_for("missing")).to eq("missing")
    end
  end

  describe "#send_keys and #deliver" do
    # A pane whose screen is read back from a script: each capture returns the
    # next screen, and the last one repeats. Time moves only when the sender
    # sleeps, so the timeouts run without waiting.
    let(:now) { [0.0] }
    let(:sleeps) { [] }
    let(:tmux) do
      described_class.new(config: config, clock: -> { now[0] },
        sleeper: ->(seconds) {
          sleeps << seconds
          now[0] += seconds
        })
    end
    let(:enters) { [] }

    def screens(*list)
      queue = list.dup
      allow(tmux).to receive(:capture_screen) { (queue.size > 1) ? queue.shift : queue.first }
    end

    # Screens that change whenever Enter is pressed, the way a live prompt does.
    def live_pane(initial: "$ ")
      screen = [initial]
      allow(tmux).to receive(:capture_screen) { screen[0] }
      allow(tmux).to receive(:tmux_load_buffer) { |_buf, text|
        screen[0] = "$ #{text}"
        true
      }
      allow(tmux).to receive(:system) do |*args|
        if args[1] == "send-keys"
          enters << args.last
          screen[0] = "#{screen[0]}\n$ "
        end
        true
      end
    end

    let(:real_paste) { false }

    before do
      allow(tmux).to receive(:system).and_return(true)
      allow(tmux).to receive(:tmux_load_buffer).and_return(true)
      allow(tmux).to receive(:tmux_paste_buffer).and_return([true, nil]) unless real_paste
    end

    it "pastes the full text as one bracketed paste and presses Enter once" do
      live_pane

      result = tmux.deliver("my-session", "0.1", "hello world")

      expect(result.status).to eq(:submitted)
      expect(result).to be_ok
      expect(tmux).to have_received(:tmux_load_buffer).with(anything, "hello world")
      expect(tmux).to have_received(:tmux_paste_buffer).with(anything, "=my-session:0.1")
      expect(enters).to eq(["Enter"])
    end

    it "returns true from send_keys when the text was submitted" do
      live_pane

      expect(tmux.send_keys("my-session", "0.1", "hello")).to be true
    end

    it "presses Enter once for a paste over 1,000 bytes, so it is not submitted twice" do
      live_pane

      result = tmux.deliver("my-session", "0.1", "x" * 5_000)

      expect(result.status).to eq(:submitted)
      expect(enters).to eq(["Enter"])
    end

    it "sends multiline text as one paste so newlines are line-breaks not separate submissions" do
      live_pane
      text = "count to 10\n\nStatus reporting:\nsome command"

      tmux.deliver("my-session", "0.1", text)

      expect(tmux).to have_received(:tmux_load_buffer).with(anything, text).once
      expect(tmux).to have_received(:tmux_paste_buffer).with(anything, "=my-session:0.1").once
      expect(enters).to eq(["Enter"])
    end

    it "waits for the pane to stop changing before pressing Enter" do
      screens("$ ", "$ he", "$ hell", "$ hello", "$ hello", "$ hello", "$ hello\n$ ")
      allow(tmux).to receive(:system) do |*args|
        enters << now[0] if args[1] == "send-keys"
        true
      end

      tmux.deliver("my-session", "0.1", "hello")

      # Pasted text first shows at the second read; two more changes and a
      # repeat come before Enter.
      expect(enters.size).to eq(1)
      expect(enters.first).to be >= 3 * described_class::DELIVERY_POLL
    end

    it "presses Enter a second time only when the first left the screen unchanged" do
      screen = ["$ "]
      allow(tmux).to receive(:capture_screen) { screen[0] }
      allow(tmux).to receive(:tmux_load_buffer) {
        screen[0] = "$ hello"
        true
      }
      allow(tmux).to receive(:system) do |*args|
        if args[1] == "send-keys"
          enters << args.last
          screen[0] = "$ hello\n$ " if enters.size == 2
        end
        true
      end

      result = tmux.deliver("my-session", "0.1", "hello")

      expect(result.status).to eq(:submitted)
      expect(enters.size).to eq(2)
    end

    it "reports :unsubmitted when neither Enter changes the screen" do
      screens("$ ", "$ hello")
      allow(tmux).to receive(:system) do |*args|
        enters << args.last if args[1] == "send-keys"
        true
      end

      result = tmux.deliver("my-session", "0.1", "hello")

      expect(result.status).to eq(:unsubmitted)
      expect(result).not_to be_ok
      expect(result).to be_landed
      expect(result.message).to include("may not have been submitted")
      expect(enters.size).to eq(2)
    end

    it "reports :not_landed, and presses no Enter, when the paste never shows up" do
      screens("$ ")
      allow(tmux).to receive(:system) do |*args|
        enters << args.last if args[1] == "send-keys"
        true
      end

      result = tmux.deliver("my-session", "0.1", "hello")

      expect(result.status).to eq(:not_landed)
      expect(result).not_to be_landed
      expect(enters).to be_empty
      expect(now[0]).to be >= described_class::LAND_TIMEOUT
      expect(tmux.send_keys("my-session", "0.1", "hello")).to be false
    end

    it "reports :not_landed for whitespace-only text instead of a false match" do
      screens("$ ")
      allow(tmux).to receive(:system) do |*args|
        enters << args.last if args[1] == "send-keys"
        true
      end

      result = tmux.deliver("my-session", "0.1", "   \n  ")

      expect(result.status).to eq(:not_landed)
      expect(result).not_to be_landed
      expect(enters).to be_empty
    end

    it "skips Enter when enter: false and reports :pasted" do
      screens("$ ", "$ hello")

      result = tmux.deliver("my-session", "0.1", "hello", enter: false)

      expect(result.status).to eq(:pasted)
      expect(result).to be_ok
      expect(tmux).not_to have_received(:system).with("tmux", "send-keys", "-t", "=my-session:0.1", "Enter")
    end

    it "reports :unverified, still pressing Enter, when the pane can't be read back" do
      screens(nil)

      result = tmux.deliver("my-session", "0.1", "hello")

      expect(result.status).to eq(:unverified)
      expect(result).not_to be_ok
      expect(result).to be_landed
      expect(tmux).to have_received(:system).with("tmux", "send-keys", "-t", "=my-session:0.1", "Enter").once
    end

    it "counts a paste placeholder on screen as the text having arrived" do
      screens("$ ", "> [Pasted text #1 +40 lines]")

      result = tmux.deliver("my-session", "0.1", "line\n" * 40, enter: false)

      expect(result.status).to eq(:pasted)
    end

    it "counts the text as arrived when it wraps across lines" do
      screens("> ", "> please fix the fail\n  ing spec in foo_spec.rb")

      result = tmux.deliver("my-session", "0.1", "please fix the failing spec in foo_spec.rb", enter: false)

      expect(result.status).to eq(:pasted)
    end

    it "does not count text that was already on screen before the paste" do
      screens("> hello", "> hello\nthinking...")

      result = tmux.deliver("my-session", "0.1", "hello", enter: false)

      expect(result.status).to eq(:unverified)
      expect(result.message).to include("never showed the text")
    end

    it "reports :failed when load-buffer fails" do
      screens("$ ")
      allow(tmux).to receive(:tmux_load_buffer).and_return(false)

      result = tmux.deliver("bad-session", "0.1", "text")

      expect(result.status).to eq(:failed)
      expect(tmux.send_keys("bad-session", "0.1", "text")).to be false
    end

    it "reports :failed when paste-buffer fails, and still deletes the buffer" do
      screens("$ ")
      allow(tmux).to receive(:tmux_paste_buffer).and_return([false, nil])

      result = tmux.deliver("bad-session", "0.1", "text")

      expect(result.status).to eq(:failed)
      expect(result.message).to eq("tmux could not paste into =bad-session:0.1")
      expect(tmux).to have_received(:system).with("tmux", "delete-buffer", "-b", anything)
    end

    # A config name ("app.worktree-x") passed where the tmux session name
    # ("app-wt-x") belongs failed every paste with only "could not paste",
    # which read as a busy pane. tmux's own reason says what went wrong.
    it "names tmux's reason when paste-buffer fails" do
      screens("$ ")
      allow(tmux).to receive(:tmux_paste_buffer).and_return([false, "can't find session: app.worktree-x"])

      result = tmux.deliver("app.worktree-x", "0.1", "text")

      expect(result.status).to eq(:failed)
      expect(result.message).to eq("tmux could not paste into =app.worktree-x:0.1: can't find session: app.worktree-x")
    end

    context "with tmux's own paste-buffer" do
      let(:real_paste) { true }

      it "keeps tmux's own paste-buffer error as the reason a paste failed" do
        status = instance_double(Process::Status, success?: false)
        allow(Open3).to receive(:capture3)
          .with("tmux", "paste-buffer", "-p", "-b", anything, "-t", "=s:0.1")
          .and_return(["", "can't find pane: 0.1\n", status])

        screens("$ ")

        result = tmux.deliver("s", "0.1", "text")

        expect(result.status).to eq(:failed)
        expect(result.message).to end_with(": can't find pane: 0.1")
      end
    end

    it "reports :failed when Enter can't be pressed" do
      screens("$ ", "$ text")
      allow(tmux).to receive(:system) { |*args| args[1] != "send-keys" }

      expect(tmux.deliver("my-session", "0.1", "text").status).to eq(:failed)
    end

    it "handles text starting with '-' without flag parsing errors" do
      live_pane

      result = tmux.send_keys("my-session", "0.1", "--ref WC-1")

      expect(result).to be true
      expect(tmux).to have_received(:tmux_load_buffer).with(anything, "--ref WC-1")
    end

    it "only presses Enter for empty text" do
      live_pane

      result = tmux.deliver("my-session", "0.1", "")

      expect(result.status).to eq(:submitted)
      expect(tmux).not_to have_received(:tmux_load_buffer)
    end

    it "never really sleeps" do
      screens("$ ")
      tmux.deliver("my-session", "0.1", "hello")

      expect(sleeps).to all(eq(described_class::DELIVERY_POLL))
    end
  end

  describe "#shows_text?" do
    let(:tmux) { described_class.new(config: config) }

    it "is true when the screen shows the end of the text" do
      allow(tmux).to receive(:capture_screen).with("=proj:0.1").and_return("> ...and then please do the thing\n")

      expect(tmux.shows_text?("proj", "0.1", "read the notes first, and then please do the thing")).to be true
    end

    it "is false when the screen does not show it, or can not be read" do
      allow(tmux).to receive(:capture_screen).and_return("> \n", nil)

      expect(tmux.shows_text?("proj", "0.1", "do the thing")).to be false
      expect(tmux.shows_text?("proj", "0.1", "do the thing")).to be false
    end
  end

  describe "#pane_details" do
    let(:tmux) { described_class.new(config: config) }
    let(:ok) { instance_double(Process::Status, success?: true) }

    it "lists every window in the session when window is nil" do
      allow(Open3).to receive(:capture3).and_return(["%7\t2\t1\t700\tclaude\t/src\tmain\t\tClaude Code\n", "", ok])

      details = tmux.pane_details("proj", window: nil)

      expect(Open3).to have_received(:capture3).with("tmux", "list-panes", "-s", "-t", "=proj:", "-F",
        "\#{pane_id}\t\#{window_index}\t\#{pane_index}\t\#{pane_pid}\t\#{pane_current_command}\t\#{pane_current_path}\t\#{window_name}\t\#{#{described_class::REVIEW_OPTION}}\t\#{pane_title}")
      expect(details).to eq([{id: "%7", window: 2, index: 1, pid: 700, command: "claude", cwd: "/src", window_name: "main",
                              review: nil, title: "Claude Code"}])
    end

    it "reads the review mark, and a tab in the title stays in the title" do
      allow(Open3).to receive(:capture3).and_return(["%8\t1\t0\t800\tclaude\t/src\treview\trun:step:1\ta\tb\n", "", ok])

      detail = tmux.pane_details("proj", window: nil).first

      expect(detail).to include(window_name: "review", review: "run:step:1", title: "a\tb")
    end

    it "lists one window by default" do
      allow(Open3).to receive(:capture3).and_return(["", "", ok])

      tmux.pane_details("proj")

      expect(Open3).to have_received(:capture3).with("tmux", "list-panes", "-t", "=proj:0", "-F", anything)
    end
  end

  describe "#pane_start_commands" do
    let(:tmux) { described_class.new(config: config) }
    let(:ok) { instance_double(Process::Status, success?: true) }

    # Real `tmux list-panes -s -F` output: tab-separated, and the start
    # command is empty for a pane that started its default shell.
    it "lists every pane in the session, nil for a pane that started the default shell" do
      stdout = "0\t0\t%24\t\n0\t1\t%25\tclaude --continue || claude\n1\t0\t%30\t\n"
      allow(Open3).to receive(:capture3).and_return([stdout, "", ok])

      panes = tmux.pane_start_commands("proj")

      expect(Open3).to have_received(:capture3).with("tmux", "list-panes", "-s", "-t", "=proj:", "-F", anything)
      expect(panes).to eq([
        {window: 0, index: 0, id: "%24", start_command: nil},
        {window: 0, index: 1, id: "%25", start_command: "claude --continue || claude"},
        {window: 1, index: 0, id: "%30", start_command: nil}
      ])
    end

    it "is empty when tmux fails, as for a session that isn't there" do
      allow(Open3).to receive(:capture3).and_return(["", "can't find session: proj", instance_double(Process::Status, success?: false)])

      expect(tmux.pane_start_commands("proj")).to eq([])
    end
  end

  describe "#capture_screen" do
    let(:tmux) { described_class.new(config: config) }

    it "reads the visible screen of any target" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-p", "-t", "%23")
        .and_return(["screen\n", "", double(success?: true)])

      expect(tmux.capture_screen("%23")).to eq("screen\n")
    end

    it "returns nil on failure" do
      allow(Open3).to receive(:capture3).and_return(["", "no pane", double(success?: false)])

      expect(tmux.capture_screen("%99")).to be_nil
    end
  end

  describe "#capture_screen_styled" do
    let(:tmux) { described_class.new(config: config) }

    it "reads the visible screen with its styling" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-e", "-p", "-t", "%23")
        .and_return(["\e[2mscreen\e[0m\n", "", double(success?: true)])

      expect(tmux.capture_screen_styled("%23")).to eq("\e[2mscreen\e[0m\n")
    end

    it "returns nil on failure" do
      allow(Open3).to receive(:capture3).and_return(["", "no pane", double(success?: false)])

      expect(tmux.capture_screen_styled("%99")).to be_nil
    end

    it "leaves #capture_screen on the plain capture" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-p", "-t", "%23")
        .and_return(["screen\n", "", double(success?: true)])

      expect(tmux.capture_screen("%23")).to eq("screen\n")
    end
  end

  describe "#capture_screen_scrollback" do
    let(:tmux) { described_class.new(config: config) }
    let(:argv) do
      ["tmux", "display-message", "-p", "-t", "%23", "\#{history_size}",
        ";", "capture-pane", "-e", "-p", "-S", "-5", "-t", "%23"]
    end

    def stub_output(output, success: true)
      allow(Open3).to receive(:capture3).with(*argv).and_return([output, "", double(success?: success)])
    end

    [[0, 0], [3, 3], [200, 5]].each do |size, rows|
      it "counts #{rows} history rows for a history size of #{size}" do
        stub_output("#{size}\n\e[2mone\e[0m\ntwo\n")

        capture = tmux.capture_screen_scrollback("%23")

        expect(capture.raw).to eq("\e[2mone\e[0m\ntwo\n")
        expect(capture.history_rows).to eq(rows)
        expect(capture).to be_frozen
      end
    end

    it "returns nil when tmux fails" do
      stub_output("3\nscreen\n", success: false)

      expect(tmux.capture_screen_scrollback("%23")).to be_nil
    end

    it "returns nil when the first line is not an integer" do
      stub_output("garbled\nscreen\n")

      expect(tmux.capture_screen_scrollback("%23")).to be_nil
    end
  end

  describe "#send_key" do
    let(:tmux) { described_class.new(config: config) }

    it "sends a key name in non-literal mode" do
      allow(tmux).to receive(:system).and_return(true)

      result = tmux.send_key("my-session", "0.1", "C-c")

      expect(result).to be true
      expect(tmux).to have_received(:system).with("tmux", "send-keys", "-t", "=my-session:0.1", "C-c")
    end

    it "returns false when send fails" do
      allow(tmux).to receive(:system).and_return(false)

      result = tmux.send_key("bad-session", "0.1", "C-c")

      expect(result).to be false
    end
  end

  describe "#capture_layout" do
    let(:tmux) { described_class.new(config: config) }

    it "returns the layout string on success" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "list-windows", "-t", "=my-session:0", "-F", "\#{window_layout}")
        .and_return(["abc1,119x51,0,0[119x5,0,0]\n", "", double(success?: true)])

      expect(tmux.capture_layout("my-session")).to eq("abc1,119x51,0,0[119x5,0,0]")
    end

    it "returns nil on failure" do
      allow(Open3).to receive(:capture3).and_return(["", "error", double(success?: false)])

      expect(tmux.capture_layout("bad-session")).to be_nil
    end
  end

  describe "#capture_pane" do
    let(:tmux) { described_class.new(config: config) }

    it "bounds the capture server-side to the requested window via -S -N" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-t", "=my-session:0.2", "-p", "-S", "-100")
        .and_return(["line1\nline2\nlog output\n", "", double(success?: true)])

      expect(tmux.capture_pane("my-session", 2)).to eq("line1\nline2\nlog output\n")
    end

    it "always captures full history via -S -" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-t", "=my-session:0.0", "-p", "-S", "-")
        .and_return(["full history\n", "", double(success?: true)])

      expect(tmux.capture_pane("my-session", 0, all: true)).to eq("full history\n")
    end

    it "still trims to a custom lines count from the tail in Ruby" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-t", "=my-session:0.1", "-p", "-S", "-2")
        .and_return(["old\nrecent1\nrecent2\n", "", double(success?: true)])

      expect(tmux.capture_pane("my-session", 1, lines: 2)).to eq("recent1\nrecent2\n")
    end

    it "keeps the last line when output has no trailing newline" do
      allow(Open3).to receive(:capture3).and_return(["old\nrecent1\nrecent2", "", double(success?: true)])

      expect(tmux.capture_pane("my-session", 1, lines: 2)).to eq("recent1\nrecent2")
    end

    it "returns everything when lines exceeds the history" do
      allow(Open3).to receive(:capture3).and_return(["a\nb\n", "", double(success?: true)])

      expect(tmux.capture_pane("my-session", 1, lines: 100)).to eq("a\nb\n")
    end

    it "returns an empty string for lines: 0" do
      allow(Open3).to receive(:capture3).and_return(["a\nb\n", "", double(success?: true)])

      expect(tmux.capture_pane("my-session", 1, lines: 0)).to eq("")
    end

    it "returns nil on failure" do
      allow(Open3).to receive(:capture3).and_return(["", "error", double(success?: false)])

      expect(tmux.capture_pane("bad-session", 0)).to be_nil
    end

    it "returns empty string when buffer is empty (valid)" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-t", "=my-session:0.0", "-p", "-S", "-100")
        .and_return(["", "", double(success?: true)])

      expect(tmux.capture_pane("my-session", 0)).to eq("")
    end
  end

  describe "#capture_pane_by_id" do
    let(:tmux) { described_class.new(config: config) }

    it "captures by pane id, bounding the window via -S -N" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-t", "%19", "-p", "-S", "-100")
        .and_return(["line1\nline2\nlog output\n", "", double(success?: true)])

      expect(tmux.capture_pane_by_id("%19")).to eq("line1\nline2\nlog output\n")
    end

    it "captures full history via -S -" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-t", "%19", "-p", "-S", "-")
        .and_return(["full history\n", "", double(success?: true)])

      expect(tmux.capture_pane_by_id("%19", all: true)).to eq("full history\n")
    end

    it "trims to a custom lines count from the tail in Ruby" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-t", "%19", "-p", "-S", "-2")
        .and_return(["old\nrecent1\nrecent2\n", "", double(success?: true)])

      expect(tmux.capture_pane_by_id("%19", lines: 2)).to eq("recent1\nrecent2\n")
    end

    it "adds -J when join is true" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "capture-pane", "-t", "%19", "-p", "-S", "-", "-J")
        .and_return(["joined\n", "", double(success?: true)])

      expect(tmux.capture_pane_by_id("%19", all: true, join: true)).to eq("joined\n")
    end

    it "omits -J by default" do
      allow(Open3).to receive(:capture3).and_return(["x\n", "", double(success?: true)])

      tmux.capture_pane_by_id("%19")

      expect(Open3).to have_received(:capture3).with("tmux", "capture-pane", "-t", "%19", "-p", "-S", "-100")
    end

    it "returns nil on failure" do
      allow(Open3).to receive(:capture3).and_return(["", "error", double(success?: false)])

      expect(tmux.capture_pane_by_id("%99")).to be_nil
    end
  end

  describe "#pane_history" do
    let(:tmux) { described_class.new(config: config) }

    it "parses history_size and history_limit" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "display-message", "-p", "-t", "%19", "\#{history_size} \#{history_limit}")
        .and_return(["120 2000\n", "", double(success?: true)])

      expect(tmux.pane_history("%19")).to eq([120, 2000])
    end

    it "returns nil on failure" do
      allow(Open3).to receive(:capture3).and_return(["", "error", double(success?: false)])

      expect(tmux.pane_history("%99")).to be_nil
    end

    it "returns nil on unparseable output" do
      allow(Open3).to receive(:capture3).and_return(["oops\n", "", double(success?: true)])

      expect(tmux.pane_history("%19")).to be_nil
    end
  end

  describe "#apply_layout" do
    let(:tmux) { described_class.new(config: config) }

    it "calls select-layout with the layout string" do
      allow(tmux).to receive(:system).and_return(true)

      result = tmux.apply_layout("my-session", "abc1,119x51,0,0[119x5,0,0]")

      expect(result).to be true
      expect(tmux).to have_received(:system).with("tmux", "select-layout", "-t", "=my-session:0", "abc1,119x51,0,0[119x5,0,0]")
    end

    it "returns false on failure" do
      allow(tmux).to receive(:system).and_return(false)

      expect(tmux.apply_layout("bad", "layout")).to be false
    end
  end

  describe "#resize_pane" do
    let(:tmux) { described_class.new(config: config) }

    it "calls tmux resize-pane with the target and size" do
      allow(tmux).to receive(:system).and_return(true)

      result = tmux.resize_pane("my-session", "0.1", "50%")

      expect(result).to be true
      expect(tmux).to have_received(:system).with("tmux", "resize-pane", "-t", "=my-session:0.1", "-y", "50%")
    end

    it "returns false when resize fails" do
      allow(tmux).to receive(:system).and_return(false)

      result = tmux.resize_pane("bad-session", "0.0", "10")

      expect(result).to be false
    end
  end

  describe "#panes" do
    let(:tmux) { described_class.new(config: config) }

    it "returns sorted pane indices on success" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "list-panes", "-t", "=my-session:0", "-F", "\#{pane_index}")
        .and_return(["2\n0\n1\n", "", double(success?: true)])

      expect(tmux.panes("my-session")).to eq([0, 1, 2])
    end

    it "returns empty array on failure" do
      allow(Open3).to receive(:capture3).and_return(["", "error", double(success?: false)])

      expect(tmux.panes("bad-session")).to eq([])
    end

    it "accepts a window keyword argument" do
      allow(Open3).to receive(:capture3)
        .with("tmux", "list-panes", "-t", "=my-session:1", "-F", "\#{pane_index}")
        .and_return(["0\n1\n", "", double(success?: true)])

      expect(tmux.panes("my-session", window: "1")).to eq([0, 1])
    end
  end

  describe "#split_window" do
    let(:tmux) { described_class.new(config: config) }

    def stub_split(target, stdout: "3 %23\n", success: true)
      allow(Open3).to receive(:capture3)
        .with("tmux", "split-window", anything, "-t", target, "-c", anything, "-P", "-F", "\#{pane_index} \#{pane_id}")
        .and_return([stdout, "", double(success?: success)])
    end

    it "splits vertically (top/bottom) by default and returns the new pane index" do
      stub_split("=my-session:0")

      expect(tmux.split_window("my-session")).to eq(3)
      expect(Open3).to have_received(:capture3)
        .with("tmux", "split-window", "-v", "-t", "=my-session:0", "-c", "\#{session_path}", "-P", "-F", "\#{pane_index} \#{pane_id}")
    end

    it "splits horizontally (side-by-side) when vertical: true" do
      stub_split("=my-session:0")

      expect(tmux.split_window("my-session", vertical: true)).to eq(3)
      expect(Open3).to have_received(:capture3)
        .with("tmux", "split-window", "-h", "-t", "=my-session:0", "-c", "\#{session_path}", "-P", "-F", "\#{pane_index} \#{pane_id}")
    end

    it "targets a specific pane when pane: is given" do
      stub_split("=my-session:0.2")

      tmux.split_window("my-session", pane: 2)

      expect(Open3).to have_received(:capture3)
        .with("tmux", "split-window", "-v", "-t", "=my-session:0.2", "-c", "\#{session_path}", "-P", "-F", "\#{pane_index} \#{pane_id}")
    end

    it "returns nil when split fails" do
      stub_split("=my-session:0", stdout: "", success: false)

      expect(tmux.split_window("my-session")).to be_nil
    end

    it "split_pane returns the new pane index and id" do
      stub_split("=my-session:0")

      expect(tmux.split_pane("my-session")).to eq({index: 3, id: "%23"})
    end

    it "split_pane gives a nil id when tmux prints only the index" do
      stub_split("=my-session:0", stdout: "3\n")

      expect(tmux.split_pane("my-session")).to eq({index: 3, id: nil})
    end

    it "split_pane starts the new pane in cwd with -c" do
      allow(Open3).to receive(:capture3).and_return(["3 %23\n", "", double(success?: true)])

      tmux.split_pane("my-session", pane: 2, cwd: "/w/api")

      expect(Open3).to have_received(:capture3)
        .with("tmux", "split-window", "-v", "-t", "=my-session:0.2", "-c", "/w/api", "-P", "-F", "\#{pane_index} \#{pane_id}")
    end

    it "split_pane falls back to the session path for an empty cwd" do
      stub_split("=my-session:0")

      tmux.split_pane("my-session", cwd: "")

      expect(Open3).to have_received(:capture3)
        .with("tmux", "split-window", "-v", "-t", "=my-session:0", "-c", "\#{session_path}", "-P", "-F", "\#{pane_index} \#{pane_id}")
    end

    it "split_pane returns nil when the split fails" do
      stub_split("=my-session:0", stdout: "", success: false)

      expect(tmux.split_pane("my-session")).to be_nil
    end

    it "returns nil when tmux reports no pane index" do
      stub_split("=my-session:0", stdout: "\n")

      expect(tmux.split_window("my-session")).to be_nil
    end
  end

  describe "#find_pane_by_title" do
    let(:tmux) { described_class.new(config: config) }

    def stub_list_panes(target, stdout:, success: true)
      status = instance_double(Process::Status, success?: success)
      allow(Open3).to receive(:capture3)
        .with("tmux", "list-panes", "-t", target, "-F", "\#{pane_index} \#{pane_title}")
        .and_return([stdout, "", status])
    end

    it "returns the index of the first pane whose title contains the pattern (case-insensitive)" do
      stub_list_panes("=my-session:0", stdout: "0 banner\n1 ✳ Claude Code 2.1.0\n2 zsh\n")

      expect(tmux.find_pane_by_title("my-session", "claude code")).to eq(1)
    end

    it "matches case-insensitively" do
      stub_list_panes("=my-session:0", stdout: "0 banner\n1 CLAUDE CODE 2.1.0\n")

      expect(tmux.find_pane_by_title("my-session", "Claude Code")).to eq(1)
    end

    it "returns nil when no pane title matches" do
      stub_list_panes("=my-session:0", stdout: "0 banner\n1 zsh\n")

      expect(tmux.find_pane_by_title("my-session", "Claude Code")).to be_nil
    end

    it "returns nil when list-panes fails" do
      stub_list_panes("=my-session:0", stdout: "", success: false)

      expect(tmux.find_pane_by_title("my-session", "Claude Code")).to be_nil
    end
  end

  describe "#find_claude_pane" do
    let(:tmux) { described_class.new(config: config) }

    it "delegates to find_pane_by_title with 'Claude Code'" do
      allow(tmux).to receive(:find_pane_by_title).with("my-session", "Claude Code", window: "0").and_return(2)

      expect(tmux.find_claude_pane("my-session")).to eq(2)
    end
  end

  describe "#new_window" do
    let(:tmux) { described_class.new(config: config) }

    it "opens a detached window running the argv directly and returns the pane pid" do
      allow(Open3).to receive(:capture3).and_return(["4321 %12\n", "", double(success?: true)])

      pid = tmux.new_window("app", name: "devenv", cwd: "/w/app", command: ["ruby", "ws", "dev", "__run"], env: {"XDG_STATE_HOME" => "/s"})

      expect(pid).to eq(4321)
      expect(Open3).to have_received(:capture3).with("tmux", "new-window", "-d", "-P", "-F", "\#{pane_pid} \#{pane_id}", "-t", "=app:",
        "-n", "devenv", "-c", "/w/app", "-e", "XDG_STATE_HOME=/s", "--", "ruby", "ws", "dev", "__run")
      expect(Open3).to have_received(:capture3).once
    end

    it "sets remain-on-exit on the new window only when asked" do
      allow(Open3).to receive(:capture3).and_return(["4321 %12\n", "", double(success?: true)])

      tmux.new_window("app", name: "devenv", cwd: "/w", command: ["true"], remain_on_exit: true)

      expect(Open3).to have_received(:capture3).with("tmux", "set-option", "-w", "-t", "%12", "remain-on-exit", "on")
    end

    # iTerm2 treats a control-mode client's switch-client as a re-attach and
    # closes and reopens the session's windows.
    it "leaves every attached client where it is" do
      allow(Open3).to receive(:capture3).and_return(["4321 %12\n", "", double(success?: true)])
      allow(Kernel).to receive(:system)

      tmux.new_window("app", name: "devenv", cwd: "/w", command: ["true"], remain_on_exit: true)

      expect(Kernel).not_to have_received(:system)
      expect(Open3).not_to have_received(:capture3).with("tmux", "display-message", any_args)
    end

    it "returns nil when tmux fails" do
      allow(Open3).to receive(:capture3).and_return(["", "no session", double(success?: false)])

      expect(tmux.new_window("gone", name: "devenv", cwd: "/w", command: ["true"])).to be_nil
    end
  end

  describe "#close_dead_pane" do
    let(:tmux) { described_class.new(config: config) }

    def stub_display(stdout, success: true)
      allow(Open3).to receive(:capture3).with("tmux", "display-message", "-p", "-t", "%12", "\#{pane_dead} \#{pane_pid}")
        .and_return([stdout, "", double(success?: success)])
      allow(Open3).to receive(:capture3).with("tmux", "kill-pane", "-t", "%12").and_return(["", "", double(success?: true)])
    end

    it "kills a dead pane whose process was the given pid" do
      stub_display("1 4321\n")

      expect(tmux.close_dead_pane("%12", pid: 4321)).to be(true)
      expect(Open3).to have_received(:capture3).with("tmux", "kill-pane", "-t", "%12")
    end

    it "returns false while the pid is still running in the pane" do
      stub_display("0 4321\n")

      expect(tmux.close_dead_pane("%12", pid: 4321)).to be(false)
      expect(Open3).not_to have_received(:capture3).with("tmux", "kill-pane", "-t", "%12")
    end

    it "leaves alone a pane that ran some other process" do
      stub_display("1 999\n")

      expect(tmux.close_dead_pane("%12", pid: 4321)).to be_nil
      expect(Open3).not_to have_received(:capture3).with("tmux", "kill-pane", "-t", "%12")
    end

    it "returns nil when the pane no longer exists" do
      stub_display("", success: false)

      expect(tmux.close_dead_pane("%12", pid: 4321)).to be_nil
    end
  end

  describe "#close_pane" do
    let(:tmux) { described_class.new(config: config) }

    it "kills the pane and says whether tmux did" do
      allow(Open3).to receive(:capture3).with("tmux", "kill-pane", "-t", "%12").and_return(["", "", double(success?: true)])
      expect(tmux.close_pane("%12")).to be(true)

      allow(Open3).to receive(:capture3).with("tmux", "kill-pane", "-t", "%12").and_return(["", "", double(success?: false)])
      expect(tmux.close_pane("%12")).to be(false)
    end

    it "is false when tmux cannot be run" do
      allow(Open3).to receive(:capture3).and_raise(Errno::ENOENT)

      expect(tmux.close_pane("%12")).to be(false)
    end
  end

  describe "#windows_in_session" do
    let(:tmux) { described_class.new(config: config) }
    let(:ok) { instance_double(Process::Status, success?: true) }

    it "lists the named windows with their pane ids, pids and dead flags" do
      stdout = "@1\tmain\t%3\t300\t0\n@2\tdevenv\t%12\t4321\t1\n@3\tdevenv\t%13\t5100\t0\n"
      allow(Open3).to receive(:capture3).and_return([stdout, "", ok])

      windows = tmux.windows_in_session("app", name: "devenv")

      # No @ prefixes: tmux 3.x renders an @-prefixed window_id as empty — an
      # id-less sweep would close nothing.
      expect(Open3).to have_received(:capture3).with("tmux", "list-windows", "-t", "=app:", "-F",
        "\#{window_id}\t\#{window_name}\t\#{pane_id}\t\#{pane_pid}\t\#{pane_dead}")
      expect(windows).to eq([
        {window: "@2", pane: "%12", pid: 4321, dead: true},
        {window: "@3", pane: "%13", pid: 5100, dead: false}
      ])
    end

    it "is empty when tmux fails, as for a session that isn't there" do
      allow(Open3).to receive(:capture3).and_return(["", "can't find session: app", instance_double(Process::Status, success?: false)])

      expect(tmux.windows_in_session("gone", name: "devenv")).to eq([])
    end
  end

  describe "#open_window" do
    let(:tmux) { described_class.new(config: config) }
    let(:ok) { instance_double(Process::Status, success?: true) }
    let(:failed) { instance_double(Process::Status, success?: false) }

    it "opens the window and sets the mark in one tmux invocation, returning pid, pane and window" do
      allow(Open3).to receive(:capture3).and_return(["321 %9 @4\n", "", ok], ["wr_1:review:1\n", "", ok])

      opened = tmux.open_window("app", name: "review", cwd: "/w/app", command: ["claude", "--x"],
        env: {"WORKSPACE_REVIEW_RUN" => "wr_1"}, option: "wr_1:review:1")

      expect(Open3).to have_received(:capture3).with(
        "tmux", "new-window", "-d", "-a", "-P", "-F", "\#{pane_pid} \#{pane_id} \#{window_id}", "-t", "=app:{end}",
        "-n", "review", "-c", "/w/app", "-e", "WORKSPACE_REVIEW_RUN=wr_1", "--", "claude", "--x",
        ";", "set-option", "-w", "-t", "=app:{end}", "@workspace-review", "wr_1:review:1"
      )
      expect(Open3).to have_received(:capture3).with("tmux", "show-options", "-wqv", "-t", "@4", "@workspace-review")
      expect(opened).to eq(pid: 321, pane: "%9", window: "@4")
    end

    it "stamps the window with its run store in the same invocation when a store is given" do
      allow(Open3).to receive(:capture3).and_return(["321 %9 @4\n", "", ok], ["wr_1:review:1\n", "", ok])

      tmux.open_window("app", name: "review", cwd: "/w/app", command: ["claude"], option: "wr_1:review:1", store: "ab12")

      expect(Open3).to have_received(:capture3).with(
        "tmux", "new-window", "-d", "-a", "-P", "-F", "\#{pane_pid} \#{pane_id} \#{window_id}", "-t", "=app:{end}",
        "-n", "review", "-c", "/w/app", "--", "claude",
        ";", "set-option", "-w", "-t", "=app:{end}", "@workspace-review", "wr_1:review:1",
        ";", "set-option", "-w", "-t", "=app:{end}", "@workspace-review-store", "ab12"
      )
    end

    it "sets no mark, and reads none back, when no option is given" do
      allow(Open3).to receive(:capture3).and_return(["321 %9 @4\n", "", ok])

      tmux.open_window("app", name: "review", cwd: "/w", command: ["true"])

      expect(Open3).to have_received(:capture3).once.with("tmux", "new-window", "-d", "-a", "-P", "-F", anything, "-t", "=app:{end}",
        "-n", "review", "-c", "/w", "--", "true")
    end

    it "sends an argument that ends in a semicolon as an escaped one, so it does not end the command" do
      allow(Open3).to receive(:capture3).and_return(["321 %9 @4\n", "", ok], ["o;\n", "", ok])

      tmux.open_window("app", name: "n;", cwd: "/w;", command: ["echo", "a;", ";"], env: {"K" => "v;"}, option: "o;")

      expect(Open3).to have_received(:capture3).with(
        "tmux", "new-window", "-d", "-a", "-P", "-F", anything, "-t", "=app:{end}",
        "-n", "n\\;", "-c", "/w\\;", "-e", "K=v\\;", "--", "echo", "a\\;", "\\;",
        ";", "set-option", "-w", "-t", "=app:{end}", "@workspace-review", "o\\;"
      )
    end

    it "doubles # in the name and directory, which tmux reads as formats" do
      allow(Open3).to receive(:capture3).and_return(["321 %9 @4\n", "", ok])

      tmux.open_window("app", name: "\#{session_name}#(id)", cwd: "/w/\#{x}", command: ["true"])

      expect(Open3).to have_received(:capture3).with(
        "tmux", "new-window", "-d", "-a", "-P", "-F", anything, "-t", "=app:{end}",
        "-n", "#\#{session_name}##(id)", "-c", "/w/#\#{x}", "--", "true"
      )
    end

    it "closes the window and answers nil when the mark read back is not the one set" do
      allow(Open3).to receive(:capture3).and_return(["321 %9 @4\n", "", ok], ["other\n", "", ok], ["", "", ok])

      expect(tmux.open_window("app", name: "review", cwd: "/w", command: ["true"], option: "mine")).to be_nil
      expect(Open3).to have_received(:capture3).with("tmux", "kill-window", "-t", "@4")
    end

    it "is nil when tmux fails" do
      allow(Open3).to receive(:capture3).and_return(["", "can't find session: gone", failed])

      expect(tmux.open_window("gone", name: "review", cwd: "/w", command: ["true"], option: "x")).to be_nil
    end
  end

  describe "#review_windows" do
    let(:tmux) { described_class.new(config: config) }
    let(:ok) { instance_double(Process::Status, success?: true) }

    it "lists only the marked windows, from one list-windows" do
      allow(Open3).to receive(:capture3).and_return(["@1\tmain\t%3\t300\t\t\n@2\treview\t%12\t4321\t\trun:step:1\n@3\treview\t%13\t43\tab12\trun:step:2\n", "", ok])

      windows = tmux.review_windows("app")

      expect(Open3).to have_received(:capture3).once.with("tmux", "list-windows", "-t", "=app:", "-F",
        "\#{window_id}\t\#{window_name}\t\#{pane_id}\t\#{pane_pid}\t\#{#{described_class::REVIEW_STORE_OPTION}}\t\#{#{described_class::REVIEW_OPTION}}")
      expect(windows).to eq([{window: "@2", name: "review", review: "run:step:1", pane: "%12", pid: 4321, store: nil},
        {window: "@3", name: "review", review: "run:step:2", pane: "%13", pid: 43, store: "ab12"}])
    end

    it "is empty when tmux fails" do
      allow(Open3).to receive(:capture3).and_return(["", "no server", instance_double(Process::Status, success?: false)])

      expect(tmux.review_windows("gone")).to eq([])
    end
  end

  describe "#server_pid_for_session" do
    let(:tmux) { described_class.new(config: config) }

    it "asks the server that has the session for its pid, and answers nil when none has it" do
      allow(Open3).to receive(:capture3).and_return(["4242\n", "", instance_double(Process::Status, success?: true)],
        ["", "can't find session", instance_double(Process::Status, success?: false)])

      expect(tmux.server_pid_for_session("app")).to eq("4242")
      expect(Open3).to have_received(:capture3).with("tmux", "display-message", "-p", "-t", "=app:", "\#{pid}")
      expect(tmux.server_pid_for_session("gone")).to be_nil
    end
  end

  describe "reads with a timeout" do
    let(:tmux) { described_class.new(config: config) }

    it "goes through TimedProcess for the session's server pid and renumber-windows, and says nil past the limit" do
      allow(Workspace::TimedProcess).to receive(:run).and_return(["4242\n", "", true])

      expect(tmux.server_pid_for_session("app", timeout: 3)).to eq("4242")
      expect(Workspace::TimedProcess).to have_received(:run).with(["tmux", "display-message", "-p", "-t", "=app:", "\#{pid}"], chdir: Dir.pwd, timeout: 3)

      allow(Workspace::TimedProcess).to receive(:run).and_raise(Timeout::Error)
      expect(tmux.renumber_windows?(timeout: 3)).to be_nil
      expect { tmux.server_pid_for_session("app", timeout: 3) }.to raise_error(Timeout::Error)
    end

    it "lists panes and review windows through TimedProcess with a timeout, raising past it, and answers a window not closed" do
      allow(Workspace::TimedProcess).to receive(:run).and_return(["%3\t0\t1\t42\tzsh\t/w\tmain\t\tt\n", "", true],
        ["@2\treview\t%12\t4321\t\trun:step:1\n", "", true], ["", "", true])

      expect(tmux.pane_details("app", window: nil, timeout: 3).map { |each| each[:id] }).to eq(["%3"])
      expect(Workspace::TimedProcess).to have_received(:run).with(["tmux", "list-panes", "-s", "-t", "=app:", "-F", anything], chdir: Dir.pwd, timeout: 3)
      expect(tmux.review_windows("app", timeout: 3).map { |each| each[:window] }).to eq(["@2"])
      expect(tmux.kill_window("@2", timeout: 3)).to be true
      expect(Workspace::TimedProcess).to have_received(:run).with(["tmux", "kill-window", "-t", "@2"], chdir: Dir.pwd, timeout: 3)

      allow(Workspace::TimedProcess).to receive(:run).and_raise(Timeout::Error)
      expect { tmux.pane_details("app", window: nil, timeout: 3) }.to raise_error(Timeout::Error)
      expect { tmux.review_windows("app", timeout: 3) }.to raise_error(Timeout::Error)
      expect(tmux.kill_window("@2", timeout: 3)).to be false
    end
  end

  describe "#renumber_windows?" do
    let(:tmux) { described_class.new(config: config) }

    it "reads the global renumber-windows option, nil when tmux can't say" do
      allow(Open3).to receive(:capture3).and_return(["on\n", "", instance_double(Process::Status, success?: true)],
        ["off\n", "", instance_double(Process::Status, success?: true)], ["", "no server running", instance_double(Process::Status, success?: false)])

      expect(tmux.renumber_windows?).to be(true)
      expect(Open3).to have_received(:capture3).with("tmux", "show-options", "-g", "-v", "renumber-windows")
      expect(tmux.renumber_windows?).to be(false)
      expect(tmux.renumber_windows?).to be_nil
    end

    it "reads one session's own setting, nil when it sets none" do
      allow(Open3).to receive(:capture3).and_return(["on\n", "", instance_double(Process::Status, success?: true)],
        ["\n", "", instance_double(Process::Status, success?: true)])

      expect(tmux.renumber_windows?("app")).to be(true)
      expect(Open3).to have_received(:capture3).with("tmux", "show-options", "-t", "=app:", "-v", "renumber-windows")
      expect(tmux.renumber_windows?("app")).to be_nil
    end
  end

  describe "#kill_window" do
    let(:tmux) { described_class.new(config: config) }

    it "kills the window by id and says whether tmux did" do
      allow(Open3).to receive(:capture3).and_return(["", "", instance_double(Process::Status, success?: true)],
        ["", "can't find window", instance_double(Process::Status, success?: false)])

      expect(tmux.kill_window("@4")).to be true
      expect(Open3).to have_received(:capture3).with("tmux", "kill-window", "-t", "@4")
      expect(tmux.kill_window("@5")).to be false
    end

    it "refuses anything that is not a window id, running nothing" do
      allow(Open3).to receive(:capture3)

      ["app:0", "%3", "@", "@4 x", "-a", "", nil].each { |target| expect(tmux.kill_window(target)).to be false }
      expect(Open3).not_to have_received(:capture3)
    end
  end

  describe "#mark_review_window" do
    let(:tmux) { described_class.new(config: config) }
    let(:ok) { instance_double(Process::Status, success?: true) }

    it "sets the window's mark and says whether it reads back" do
      allow(Open3).to receive(:capture3).and_return(["", "", ok], ["wr_1:plan:2\n", "", ok], ["", "", ok], ["wr_1:plan:1\n", "", ok])

      expect(tmux.mark_review_window("@4", "wr_1:plan:2")).to be true
      expect(Open3).to have_received(:capture3).with("tmux", "set-option", "-w", "-t", "@4", "@workspace-review", "wr_1:plan:2")
      expect(Open3).to have_received(:capture3).with("tmux", "show-options", "-wqv", "-t", "@4", "@workspace-review")
      expect(tmux.mark_review_window("@4", "wr_1:plan:2")).to be false
    end

    it "refuses anything that is not a window id, running nothing" do
      allow(Open3).to receive(:capture3)

      ["app:0", "%3", "", nil].each { |target| expect(tmux.mark_review_window(target, "m")).to be false }
      expect(Open3).not_to have_received(:capture3)
    end
  end

  describe "#close_dead_windows" do
    let(:tmux) { described_class.new(config: config) }

    it "closes each dead window of the name through close_dead_pane, leaving live ones alone" do
      allow(tmux).to receive(:windows_in_session).and_return([
        {window: "@2", pane: "%12", pid: 4321, dead: true},
        {window: "@3", pane: "%13", pid: 5100, dead: false}
      ])
      allow(tmux).to receive(:close_dead_pane).and_return(true)

      closed = tmux.close_dead_windows("app", name: "devenv")

      expect(closed).to eq(["%12"])
      expect(tmux).to have_received(:close_dead_pane).with("%12", pid: 4321)
      expect(tmux).not_to have_received(:close_dead_pane).with("%13", pid: 5100)
    end

    it "reports only the panes it closed, dropping one whose pane vanished meanwhile" do
      allow(tmux).to receive(:windows_in_session).and_return([
        {window: "@2", pane: "%12", pid: 4321, dead: true},
        {window: "@3", pane: "%13", pid: 5100, dead: true}
      ])
      allow(tmux).to receive(:close_dead_pane).with("%12", pid: 4321).and_return(true)
      allow(tmux).to receive(:close_dead_pane).with("%13", pid: 5100).and_return(nil)

      expect(tmux.close_dead_windows("app", name: "devenv")).to eq(["%12"])
    end
  end

  describe "#server_running?" do
    let(:tmux) { described_class.new(config: config) }

    it "is true when tmux can list sessions" do
      allow(Open3).to receive(:capture3).with("tmux", "list-sessions").and_return(["app: 1 windows\n", "", double(success?: true)])

      expect(tmux.server_running?).to be(true)
    end

    it "is false when no server answers" do
      allow(Open3).to receive(:capture3).with("tmux", "list-sessions").and_return(["", "no server running", double(success?: false)])

      expect(tmux.server_running?).to be(false)
    end
  end

  describe "#start_headless" do
    let(:spawn_script) { ["exit 0"] }
    let(:start_timeout) { described_class::DEFAULT_START_TIMEOUT }
    let(:seen) { {} }
    let(:tmux) do
      script = spawn_script
      record = seen
      spawner = lambda do |*args, **opts|
        record[:args] = args
        record[:opts] = opts
        record[:content] = File.read(args[3])
        Process.spawn("sh", "-c", script.first, **opts)
      end
      described_class.new(config: config, spawner: spawner, start_timeout: start_timeout)
    end
    let(:source) { File.join(tmpdir, "workspace.proj.yml") }

    before do
      allow(config).to receive(:config_path_for).with("proj").and_return(source)
      File.write(source, "name: proj\nroot: /tmp\ntmux_options: -CC -2\nattach: false\nwindows:\n  - main: echo hi\n")
    end

    # Runs +script+ with sh in place of tmuxinator, keeping the spawn options,
    # and records tmuxinator's arguments and the config it was given.
    def fake_tmuxinator(script = "exit 0")
      spawn_script[0] = script
      seen
    end

    it "runs tmuxinator detached, in its own process group, on a copy of the config without control mode" do
      seen = fake_tmuxinator

      expect(tmux.start_headless("proj")).to be_nil
      expect(seen[:args].values_at(0, 1, 2, 4)).to eq(["tmuxinator", "start", "-p", "--no-attach"])
      expect(seen[:opts]).to include(pgroup: true)
      expect(seen[:content]).to include("tmux_options: -2\n")
      expect(seen[:content]).not_to include("-CC")
      expect(seen[:content]).to include("windows:")
      expect(File.exist?(seen[:args][3])).to be false
      expect(File.read(source)).to include("tmux_options: -CC -2")
    end

    it "drops the tmux_options line when control mode was its only option" do
      File.write(source, "name: proj\ntmux_options: -CC\nwindows: []\n")
      seen = fake_tmuxinator

      tmux.start_headless("proj")

      expect(seen[:content]).not_to include("tmux_options")
    end

    it "strips control mode from a quoted tmux_options value, keeping the quotes" do
      File.write(source, "name: proj\ntmux_options: \"-CC -2\"\nwindows: []\n")
      seen = fake_tmuxinator

      tmux.start_headless("proj")

      expect(seen[:content]).to include("tmux_options: \"-2\"\n")
    end

    it "drops a quoted tmux_options line holding only control mode" do
      File.write(source, "name: proj\ntmux_options: '-CC'\nwindows: []\n")
      seen = fake_tmuxinator

      tmux.start_headless("proj")

      expect(seen[:content]).not_to include("tmux_options")
    end

    it "reports why tmuxinator failed" do
      fake_tmuxinator("printf 'warning\\nsession exists\\n' >&2; exit 1")

      expect(tmux.start_headless("proj")).to eq("tmuxinator exited 1: session exists")
    end

    it "reports a missing tmuxinator instead of raising" do
      allow(Process).to receive(:spawn).and_raise(Errno::ENOENT, "tmuxinator")

      expect(tmux.start_headless("proj")).to match(/could not run tmuxinator/)
    end

    context "with a short start_timeout" do
      let(:start_timeout) { 0.2 }

      it "stops a tmuxinator that outlives start_timeout and reports the timeout" do
        pid_file = File.join(tmpdir, "tmuxinator.pid")
        fake_tmuxinator("echo $$ > '#{pid_file}'; exec sleep 30")

        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect(tmux.start_headless("proj")).to eq("tmuxinator timed out after 0.2s")
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 3
        pid = File.read(pid_file).to_i
        expect { Process.kill(0, pid) }.to raise_error(Errno::ESRCH)
      end
    end
  end

  describe "#custom_socket_option" do
    let(:tmux) { described_class.new(config: config) }
    let(:source) { File.join(tmpdir, "workspace.proj.yml") }

    before { allow(config).to receive(:config_path_for).with("proj").and_return(source) }

    it "returns nil when tmux_options has no -L/-S" do
      File.write(source, "name: proj\ntmux_options: -CC -2\nwindows: []\n")

      expect(tmux.custom_socket_option("proj")).to be_nil
    end

    it "detects an unquoted -L socket name" do
      File.write(source, "name: proj\ntmux_options: -CC -L mysocket\nwindows: []\n")

      expect(tmux.custom_socket_option("proj")).to eq("-L")
    end

    it "detects a -S socket path inside a quoted tmux_options value" do
      File.write(source, "name: proj\ntmux_options: \"-CC -S /tmp/my.sock\"\nwindows: []\n")

      expect(tmux.custom_socket_option("proj")).to eq("-S")
    end

    it "returns nil when the config has no tmux_options line" do
      File.write(source, "name: proj\nwindows: []\n")

      expect(tmux.custom_socket_option("proj")).to be_nil
    end

    it "returns nil when the config doesn't exist" do
      allow(config).to receive(:config_path_for).with("missing-project").and_return(File.join(tmpdir, "nope.yml"))

      expect(tmux.custom_socket_option("missing-project")).to be_nil
    end

    it "detects a -L socket name containing a quoted space" do
      File.write(source, %(name: proj\ntmux_options: -CC -L "my socket"\nwindows: []\n))

      expect(tmux.custom_socket_option("proj")).to eq("-L")
    end

    it "treats unbalanced quotes in tmux_options as not detectable, same as no custom socket" do
      File.write(source, %(name: proj\ntmux_options: -CC -L "my socket\nwindows: []\n))

      expect(tmux.custom_socket_option("proj")).to be_nil
    end
  end

  describe "#socket_arguments" do
    let(:tmux) { described_class.new(config: config) }
    let(:source) { File.join(tmpdir, "workspace.proj.yml") }

    before { allow(config).to receive(:config_path_for).with("proj").and_return(source) }

    it "returns the flag and its value" do
      File.write(source, "name: proj\ntmux_options: -CC -L mysocket\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-L", "mysocket"])
    end

    it "reads a value written right after the flag" do
      File.write(source, "name: proj\ntmux_options: \"-S/tmp/my.sock\"\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-S", "/tmp/my.sock"])
    end

    it "returns nil without a custom socket" do
      File.write(source, "name: proj\ntmux_options: -CC\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to be_nil
    end

    it "reads tmuxinator's socket_name key" do
      File.write(source, "name: proj\nsocket_name: mysocket\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-L", "mysocket"])
    end

    it "reads tmuxinator's socket_path key" do
      File.write(source, "name: proj\nsocket_path: /tmp/my.sock\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-S", "/tmp/my.sock"])
    end

    it "prefers socket_path over socket_name, as tmux prefers -S over -L" do
      File.write(source, "name: proj\nsocket_name: mysocket\nsocket_path: /tmp/my.sock\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-S", "/tmp/my.sock"])
    end

    it "drops quotes and a trailing comment from a socket key's value" do
      File.write(source, "name: proj\nsocket_name: \"my socket\" # shared\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-L", "my socket"])
    end

    it "prefers -S in tmux_options over the socket_name key" do
      File.write(source, "name: proj\nsocket_name: mysocket\ntmux_options: -CC -S /tmp/opt.sock\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-S", "/tmp/opt.sock"])
    end

    it "prefers the socket_path key over -L in tmux_options" do
      File.write(source, "name: proj\nsocket_path: /tmp/my.sock\ntmux_options: -CC -L opt\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-S", "/tmp/my.sock"])
    end

    it "prefers the socket_name key over -L in tmux_options, as tmuxinator appends its -L last" do
      File.write(source, "name: proj\nsocket_name: mysocket\ntmux_options: -CC -L opt\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-L", "mysocket"])
    end

    it "prefers -S over an earlier -L in tmux_options" do
      File.write(source, "name: proj\ntmux_options: -L opt -S /tmp/opt.sock\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-S", "/tmp/opt.sock"])
    end

    it "treats an empty socket_name key as unset" do
      File.write(source, "name: proj\nsocket_name:\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to be_nil
    end

    it "reads a numeric socket_name as its text" do
      File.write(source, "name: proj\nsocket_name: 42\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-L", "42"])
    end

    it "reports an ERB socket_path as written, unexpanded" do
      File.write(source, "name: proj\nsocket_path: <%= ENV['SOCK'] %>\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to eq(["-S", "<%= ENV['SOCK'] %>"])
    end

    it "treats a socket_path value that does not parse as YAML as unset" do
      File.write(source, "name: proj\nsocket_path: \"/tmp/my.sock\nwindows: []\n")

      expect(tmux.socket_arguments("proj")).to be_nil
    end

    it "ignores an indented socket_name line" do
      File.write(source, "name: proj\nwindows:\n  - main:\n      socket_name: mysocket\n")

      expect(tmux.socket_arguments("proj")).to be_nil
    end
  end

  describe "#kill_session" do
    let(:tmux) { described_class.new(config: config) }
    let(:source) { File.join(tmpdir, "workspace.proj.yml") }

    before { allow(config).to receive(:config_path_for).with("proj").and_return(source) }

    it "kills on the default socket when no project is given" do
      allow(tmux).to receive(:system)

      tmux.kill_session("proj")

      expect(tmux).to have_received(:system).with("tmux", "kill-session", "-t", "=proj:")
    end

    it "kills on the project's custom socket" do
      File.write(source, "name: proj\ntmux_options: -CC -L mysocket\nwindows: []\n")
      allow(tmux).to receive(:system)

      tmux.kill_session("proj", project: "proj")

      expect(tmux).to have_received(:system).with("tmux", "-L", "mysocket", "kill-session", "-t", "=proj:")
    end

    it "kills on a socket given by the caller without reading the config" do
      allow(tmux).to receive(:system)

      tmux.kill_session("proj", project: "proj", socket: ["-L", "early"])

      expect(tmux).to have_received(:system).with("tmux", "-L", "early", "kill-session", "-t", "=proj:")
    end

    it "kills on the default socket for a project without a custom socket" do
      File.write(source, "name: proj\nwindows: []\n")
      allow(tmux).to receive(:system)

      tmux.kill_session("proj", project: "proj")

      expect(tmux).to have_received(:system).with("tmux", "kill-session", "-t", "=proj:")
    end
  end
  describe "#pane_slot" do
    let(:bin) { File.join(tmpdir, "bin") }
    let(:tmux) { described_class.new(config: config) }

    def fake_tmux(body)
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "tmux"), "#!/bin/sh\n#{body}\n")
      File.chmod(0o755, File.join(bin, "tmux"))
    end

    around do |example|
      original_path = ENV["PATH"]
      ENV["PATH"] = "#{bin}:#{original_path}"
      example.run
    ensure
      ENV["PATH"] = original_path
    end

    it "asks tmux for session:window.pane of the pane id" do
      fake_tmux(%(echo "$@" > "#{tmpdir}/args"; echo 'proj:0.2'))

      expect(tmux.pane_slot("%7")).to eq("proj:0.2")
      expect(File.read(File.join(tmpdir, "args"))).to eq("display-message -p -t %7 \#{session_name}:\#{window_index}.\#{pane_index}\n")
    end

    it "returns nil when tmux fails, as for a pane that is gone" do
      fake_tmux(%(echo "can't find pane: %7" >&2; exit 1))

      expect(tmux.pane_slot("%7")).to be_nil
    end
  end

  describe "#pane_layout" do
    let(:bin) { File.join(tmpdir, "bin") }
    let(:tmux) { described_class.new(config: config) }

    def fake_tmux(body)
      FileUtils.mkdir_p(bin)
      File.write(File.join(bin, "tmux"), "#!/bin/sh\n#{body}\n")
      File.chmod(0o755, File.join(bin, "tmux"))
    end

    around do |example|
      original_path = ENV["PATH"]
      ENV["PATH"] = "#{bin}:#{original_path}"
      example.run
    ensure
      ENV["PATH"] = original_path
    end

    it "asks tmux for the layout of the pane's window" do
      fake_tmux(%(echo "$@" > "#{tmpdir}/args"; echo 'b25f,80x24,0,0[80x12,0,0,1,80x11,0,13,2]'))

      expect(tmux.pane_layout("%7")).to eq("b25f,80x24,0,0[80x12,0,0,1,80x11,0,13,2]")
      expect(File.read(File.join(tmpdir, "args"))).to eq("display-message -p -t %7 \#{window_layout}\n")
    end

    it "returns nil when tmux fails, as for a pane that is gone" do
      fake_tmux(%(echo "can't find pane: %7" >&2; exit 1))

      expect(tmux.pane_layout("%7")).to be_nil
    end

    it "returns nil when tmux prints nothing" do
      fake_tmux("echo ''")

      expect(tmux.pane_layout("%7")).to be_nil
    end
  end

  describe "#select_pane" do
    let(:tmux) { described_class.new(config: config) }
    let(:detail) { {id: "%19", window: 1, index: 2} }

    it "selects the window of the session, then the pane by id" do
      allow(tmux).to receive(:system).and_return(true)

      expect(tmux.select_pane("my-session", detail)).to be true

      expect(tmux).to have_received(:system).with("tmux", "select-window", "-t", "=my-session:1").ordered
      expect(tmux).to have_received(:system).with("tmux", "select-pane", "-t", "%19").ordered
    end

    it "returns false, without selecting the pane, when the window can't be selected" do
      allow(tmux).to receive(:system).and_return(false)

      expect(tmux.select_pane("my-session", detail)).to be false

      expect(tmux).not_to have_received(:system).with("tmux", "select-pane", "-t", "%19")
    end

    it "returns false when tmux is missing" do
      allow(tmux).to receive(:system).and_return(nil)

      expect(tmux.select_pane("my-session", detail)).to be false
    end
  end

  describe "pane id targets" do
    let(:tmux) { described_class.new(config: config) }

    it "sends a key to a pane id on its own, not qualified by the session" do
      allow(tmux).to receive(:system).and_return(true)

      tmux.send_key("my-session", "%19", "Escape")

      expect(tmux).to have_received(:system).with("tmux", "send-keys", "-t", "%19", "Escape")
    end

    it "still qualifies window.pane targets with the session" do
      allow(tmux).to receive(:system).and_return(true)

      tmux.send_key("my-session", "1.2", "Escape")

      expect(tmux).to have_received(:system).with("tmux", "send-keys", "-t", "=my-session:1.2", "Escape")
    end

    it "pastes into a pane id on its own" do
      allow(tmux).to receive(:system).and_return(true)
      allow(tmux).to receive(:capture_screen).and_return(nil)
      allow(tmux).to receive(:tmux_load_buffer).and_return(true)
      allow(tmux).to receive(:tmux_paste_buffer).and_return([true, nil])

      tmux.deliver("my-session", "%19", "hello", enter: false)

      expect(tmux).to have_received(:tmux_paste_buffer).with(anything, "%19")
    end
  end

  describe "#pane_pid" do
    let(:tmux) { described_class.new(config: config) }
    let(:ok) { instance_double(Process::Status, success?: true) }
    let(:failed) { instance_double(Process::Status, success?: false) }

    it "asks tmux for the pane's process id and answers it as an integer" do
      allow(Open3).to receive(:capture3).and_return(["4200\n", "", ok])

      expect(tmux.pane_pid("%12")).to eq(4200)
      expect(Open3).to have_received(:capture3).with("tmux", "display-message", "-p", "-t", "%12", "\#{pane_pid}")
    end

    it "is nil when tmux fails or prints nothing" do
      allow(Open3).to receive(:capture3).and_return(["", "can't find pane: %12", failed])
      expect(tmux.pane_pid("%12")).to be_nil

      allow(Open3).to receive(:capture3).and_return(["\n", "", ok])
      expect(tmux.pane_pid("%12")).to be_nil
    end
  end

  describe "#server_pid_for_pane" do
    let(:tmux) { described_class.new(config: config) }
    let(:ok) { instance_double(Process::Status, success?: true) }
    let(:failed) { instance_double(Process::Status, success?: false) }

    it "asks tmux for the server pid of the pane" do
      allow(Open3).to receive(:capture3).and_return(["4242\n", "", ok])

      expect(tmux.server_pid_for_pane("%19")).to eq("4242")
      expect(Open3).to have_received(:capture3).with("tmux", "display-message", "-p", "-t", "%19", "\#{pid}")
    end

    it "waits at most the timeout when given one, and is nil when tmux does not answer in time" do
      allow(Workspace::TimedProcess).to receive(:run).and_return(["4242\n", "", true])
      expect(tmux.server_pid_for_pane("%19", timeout: 2)).to eq("4242")
      expect(Workspace::TimedProcess).to have_received(:run).with(["tmux", "display-message", "-p", "-t", "%19", "\#{pid}"], chdir: Dir.pwd, timeout: 2)

      allow(Workspace::TimedProcess).to receive(:run).and_raise(Timeout::Error)
      expect { tmux.server_pid_for_pane("%19", timeout: 2) }.to raise_error(Timeout::Error)
    end

    it "is nil when the pane is gone" do
      allow(Open3).to receive(:capture3).and_return(["", "can't find pane: %19", failed])

      expect(tmux.server_pid_for_pane("%19")).to be_nil
    end
  end

  # tmux reads a target loosely unless told otherwise. "workspace" as the
  # target of `list-panes -s` is tried first as a window of whichever session
  # was used last, by name prefix, and "workspace:0" falls back to a session
  # whose name starts with "workspace". Either way a workspace whose name
  # starts another session's name gets that session's panes. These run real
  # tmux on a server of their own, reached through TMUX_TMPDIR, so the
  # prefix rules under test are tmux's own.
  describe "session targets against a real tmux server", skip: (system("command -v tmux >/dev/null 2>&1") ? false : "tmux is not installed") do
    let(:tmux) { described_class.new(config: config) }
    # Unix socket paths are short; stay under /tmp directly.
    let(:socket_dir) { Dir.mktmpdir("ws-tmux", "/tmp") }
    # Names no live session has, so nothing here could act on one.
    let(:name) { "wsspec#{Process.pid}" }
    let(:other) { "#{name}-ui" }
    let(:private_env) { {"TMUX" => nil, "TMUX_PANE" => nil, "TMUX_TMPDIR" => socket_dir} }

    def private_tmux(*args)
      stdout, stderr, status = Open3.capture3(private_env, "tmux", "-f", File::NULL, *args)
      raise "tmux #{args.first} failed: #{stderr}" unless status.success?
      stdout
    end

    def pane_ids(session)
      private_tmux("list-panes", "-s", "-t", "=#{session}:", "-F", "\#{pane_id}").split
    end

    around do |example|
      raise "no private tmux socket directory" unless File.directory?(private_env["TMUX_TMPDIR"].to_s)
      saved = private_env.keys.to_h { |key| [key, ENV[key]] }
      begin
        private_tmux("new-session", "-d", "-s", name, "-n", "#{name}-window", "-x", "80", "-y", "24")
        private_tmux("new-session", "-d", "-s", other, "-n", "#{other}-window", "-x", "80", "-y", "24")
        private_tmux("split-window", "-d", "-t", "=#{other}:0")
        private_env.each { |key, value| ENV[key] = value }
        raise "not on the private tmux server" unless tmux.sessions.sort == [name, other]
        example.run
      ensure
        saved.each { |key, value| ENV[key] = value }
        Open3.capture3(private_env, "tmux", "kill-server")
        FileUtils.remove_entry(socket_dir)
      end
    end

    it "lists panes of every window with their window index and review mark, so a monitor can keep window 0 and marked windows" do
      opened = tmux.open_window(name, name: "review", cwd: "/tmp", command: ["sh", "-c", "sleep 30"], env: {}, option: "wr_1:review:1")
      private_tmux("new-window", "-d", "-t", "=#{name}:", "-n", "plain")

      details = tmux.pane_details(name, window: nil)
      kept = details.select { |d| d[:window].zero? || d[:review] }

      expect(details.map { |d| d[:window] }.uniq.size).to eq(3)
      expect(kept.map { |d| d[:window] }.uniq.size).to eq(2)
      expect(kept.find { |d| d[:review] }).to include(id: opened[:pane], review: "wr_1:review:1")
      expect(details.count { |d| d[:review].nil? && !d[:window].zero? }).to eq(1)
    end

    it "opens a marked review window, finds it, captures it by id and kills it" do
      opened = tmux.open_window(name, name: "review", cwd: "/tmp", command: ["sh", "-c", "echo review-ready; sleep 30"],
        env: {"WORKSPACE_REVIEW_RUN" => "wr_1"}, option: "wr_1:review:1", store: "st0re")

      expect(opened).to include(pid: a_kind_of(Integer), pane: /\A%\d+\z/, window: /\A@\d+\z/)
      expect(tmux.review_windows(name)).to eq([{window: opened[:window], name: "review", review: "wr_1:review:1", pane: opened[:pane], pid: opened[:pid], store: "st0re"}])
      found = tmux.pane_details(name, window: nil).find { |d| d[:id] == opened[:pane] }
      expect(found).to include(window_name: "review", review: "wr_1:review:1")
      expect(tmux.pane_details(name, window: nil).reject { |d| d[:id] == opened[:pane] }.map { |d| d[:review] }).to all(be_nil)
      Timeout.timeout(5) { sleep 0.05 until tmux.capture_pane_by_id(opened[:pane]).to_s.include?("review-ready") }

      expect(tmux.kill_window(opened[:window])).to be true
      expect(tmux.review_windows(name)).to eq([])
      expect(pane_ids(name)).not_to include(opened[:pane])
    end

    it "moves a review window's mark to a later round, which review_windows then lists" do
      opened = tmux.open_window(name, name: "review", cwd: "/tmp", command: ["sleep", "30"], option: "wr_1:review:1")

      expect(tmux.mark_review_window(opened[:window], "wr_1:review:2")).to be true
      expect(tmux.review_windows(name).map { |w| w[:review] }).to eq(["wr_1:review:2"])
    end

    it "carries awkward arguments through to the window and its command" do
      out = File.join(socket_dir, "argv")
      opened = tmux.open_window(name, name: "a#\{session_name};", cwd: socket_dir, env: {"K" => "v;"}, option: "o;",
        command: ["sh", "-c", "printf '%s|%s' \"$K\" \"$0\" > #{out}; sleep 30", "x;"])

      Timeout.timeout(5) { sleep 0.05 until File.exist?(out) && !File.zero?(out) }
      expect(File.read(out)).to eq("v;|x;")
      expect(tmux.review_windows(name)).to eq([{window: opened[:window], name: "a\#{session_name};", review: "o;", pane: opened[:pane], pid: opened[:pid], store: nil}])
    end

    it "marks the window even when the session has a gap in its window numbers" do
      private_tmux("new-window", "-d", "-t", "=#{name}:7")
      opened = tmux.open_window(name, name: "review", cwd: "/tmp", command: ["sleep", "30"], option: "m")

      expect(tmux.review_windows(name).map { |w| w[:window] }).to eq([opened[:window]])
    end

    it "lists only the named session's panes when its name starts another session's" do
      expect(tmux.pane_details(name, window: nil).map { |d| d[:id] }).to eq(pane_ids(name))
      expect(tmux.pane_details(other, window: nil).map { |d| d[:id] }).to eq(pane_ids(other))
      expect(tmux.pane_start_commands(name).map { |d| d[:id] }).to eq(pane_ids(name))
      expect(tmux.pane_details(name).map { |d| d[:id] }).to eq(pane_ids(name))
      expect(tmux.panes(name)).to eq([0])
    end

    it "finds no panes for a name that is only the start of a session's name" do
      private_tmux("kill-session", "-t", "=#{name}")

      expect(tmux.pane_details(name, window: nil)).to eq([])
      expect(tmux.pane_details(name)).to eq([])
      expect(tmux.pane_start_commands(name)).to eq([])
      expect(tmux.panes(name)).to eq([])
      expect(tmux.capture_layout(name)).to be_nil
      expect(tmux.capture_pane(name, 0)).to be_nil
    end

    it "reads, types into and renames only the named session's panes" do
      private_tmux("send-keys", "-t", "=#{other}:0.0", "-l", "typed-in-other")
      20.times do
        break if private_tmux("capture-pane", "-p", "-t", "=#{other}:0.0").include?("typed-in-other")
        sleep 0.05
      end

      expect(tmux.capture_pane(name, 0)).not_to include("typed-in-other")
      expect(tmux.shows_text?(name, "0.0", "typed-in-other")).to be false
      expect(tmux.shows_text?(other, "0.0", "typed-in-other")).to be true

      tmux.rename_window(name, 0, "renamed")
      tmux.send_key(name, "0.0", "x")

      expect(private_tmux("list-windows", "-a", "-F", "\#{session_name} \#{window_name}").lines.map(&:chomp))
        .to contain_exactly("#{name} renamed", "#{other} #{other}-window")
      expect(private_tmux("capture-pane", "-p", "-t", "=#{other}:0.0")).not_to include("typed-in-otherx")
    end

    it "types and renames nothing when only a longer-named session exists" do
      private_tmux("kill-session", "-t", "=#{name}")

      tmux.rename_window(name, 0, "renamed")
      delivery = tmux.deliver(name, "0.0", "hello", enter: false)

      expect(delivery.status).to eq(:failed)
      expect(private_tmux("list-windows", "-a", "-F", "\#{window_name}").strip).to eq("#{other}-window")
      expect(private_tmux("capture-pane", "-p", "-t", "=#{other}:0.0")).not_to include("hello")
    end

    it "kills only the session with exactly that name" do
      private_tmux("kill-session", "-t", "=#{name}")

      tmux.kill_session(name)

      expect(tmux.sessions).to eq([other])
    end
  end
end
