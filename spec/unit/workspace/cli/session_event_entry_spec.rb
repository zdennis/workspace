require "spec_helper"
require "stringio"

RSpec.describe Workspace::CLI::SessionEventEntry do
  describe ".fast?" do
    {
      %w[session-event] => true,
      %w[session-event --agent codex] => true,
      %w[session-event --agent=codex] => true,
      %w[session-event --workspace proj] => true,
      %w[session-event --workspace=proj] => true,
      %w[session-event --workspace proj --agent codex] => true,
      %w[session-event --agent=codex --workspace=proj] => true,
      %w[session-event --agent codex --agent claude] => false,
      %w[session-event --workspace a --workspace=b] => false,
      %w[session-event --help] => false,
      %w[session-event -h] => false,
      %w[session-event --debug] => false,
      %w[session-event --json] => false,
      %w[session-event --no-input] => false,
      %w[session-event --work proj] => false,
      %w[session-event --agent] => false,
      %w[session-event --agent=] => false,
      %w[session-event --workspace=] => false,
      %w[session-event --agent -x] => false,
      %w[session-event --workspace --agent codex] => false,
      %w[session-event --agent codex extra] => false,
      %w[session-event extra] => false,
      %w[session-event --] => false,
      %w[--debug session-event] => false,
      %w[sessions] => false,
      [] => false
    }.each do |argv, fast|
      it "is #{fast} for #{argv.inspect}" do
        expect(described_class.fast?(argv)).to be(fast)
      end
    end
  end

  describe ".run" do
    it "refuses a command line .fast? does not accept, before reading stdin" do
      stdin = StringIO.new("{}")

      expect {
        described_class.run(%w[session-event --help], stdin: stdin, stdout: StringIO.new, stderr: StringIO.new, env: {})
      }.to raise_error(ArgumentError, /not a fast session-event command line/)
      expect(stdin.pos).to eq(0)
    end

    context "when standard input never closes" do
      it "returns 0 and drops the event once the deadline passes, without building anything" do
        now = 0.0
        stdin = double("stdin")
        allow(stdin).to receive(:wait_readable) { |seconds|
          now += seconds
          nil
        }
        allow(Workspace).to receive(:build_cli)
        stderr = StringIO.new

        code = described_class.run(%w[session-event --agent codex], stdin: stdin, stdout: StringIO.new, stderr: stderr, env: {}, clock: -> { now })

        expect(code).to eq(0)
        expect(now).to eq(described_class::STDIN_WAIT.to_f)
        expect(Workspace).not_to have_received(:build_cli)
      end

      it "reads a payload that arrives over several reads, one split inside a multi-byte character" do
        payload = %({"hook_event_name":"SessionStart","session_id":"café"}).b
        cut = payload.index("\xC3".b) + 1
        chunks = [payload[0, 10], :wait_readable, payload[10...cut], payload[cut..], nil]
        stdin = double("stdin", wait_readable: true)
        allow(stdin).to receive(:read_nonblock) { chunks.shift }
        raw = nil
        allow(Workspace).to receive(:build_cli) { |**kwargs|
          raw = kwargs[:input].read
          double("cli", run: nil)
        }

        code = described_class.run(%w[session-event --agent codex], stdin: stdin, stdout: StringIO.new, stderr: StringIO.new, env: {})

        expect(code).to eq(0)
        expect(chunks).to be_empty
        expect(raw).to eq(%({"hook_event_name":"SessionStart","session_id":"café"}))
        expect(raw.encoding).to eq(Encoding::UTF_8)
        expect(raw).to be_valid_encoding
      end

      it "drops the event when part of a payload arrives and then input stalls" do
        now = 0.0
        chunks = [%({"hook_event_name":"Sess)]
        stdin = double("stdin")
        allow(stdin).to receive(:wait_readable) { |seconds|
          next true unless chunks.empty?
          now += seconds
          nil
        }
        allow(stdin).to receive(:read_nonblock) { chunks.shift }
        allow(Workspace).to receive(:build_cli)

        code = described_class.run(%w[session-event --agent codex], stdin: stdin, stdout: StringIO.new, stderr: StringIO.new, env: {}, clock: -> { now })

        expect(code).to eq(0)
        expect(Workspace).not_to have_received(:build_cli)
      end
    end

    %w[SessionStart SessionEnd PermissionRequest].each do |hook|
      it "hands a #{hook} payload to Workspace.build_cli with the raw payload as input" do
        raw = %({"hook_event_name":"#{hook}","session_id":"s1"})
        cli = double("cli", run: nil)
        input = nil
        allow(Workspace).to receive(:build_cli) { |**kwargs|
          input = kwargs[:input]
          cli
        }
        argv = %w[session-event --agent codex]

        code = described_class.run(argv, stdin: StringIO.new(raw), stdout: StringIO.new, stderr: StringIO.new, env: {})

        expect(code).to eq(0)
        expect(cli).to have_received(:run).with(argv)
        expect(input.read).to eq(raw)
      end
    end

    it "does not build the whole CLI for a PreToolUse payload" do
      allow(Workspace).to receive(:build_cli)
      command = double("command", call: {exit_code: 0})
      allow(Workspace::CLI::SessionEventWiring).to receive(:build).and_return(command)
      raw = %({"hook_event_name":"PreToolUse","tool_name":"Read"})

      described_class.run(%w[session-event --agent codex], stdin: StringIO.new(raw), stdout: StringIO.new, stderr: StringIO.new, env: {})

      expect(Workspace).not_to have_received(:build_cli)
      expect(command).to have_received(:call).with(workspace: nil, agent: "codex")
    end

    context "with a deadline over the whole run" do
      let(:deadline) { instance_double(Workspace::CLI::HookDeadline, start: nil, tighten: nil, cancel: nil) }
      let(:command) { double("command", call: {exit_code: 0}) }

      before { allow(Workspace::CLI::SessionEventWiring).to receive(:build).and_return(command) }

      def run_hook(hook, deadline:, stdin: nil, **options)
        described_class.run(%w[session-event], stdin: stdin || StringIO.new(%({"hook_event_name":"#{hook}"})), stdout: StringIO.new, stderr: StringIO.new, env: {}, deadline: deadline, **options)
      end

      it "starts it before reading the payload and cancels it after a normal run" do
        stdin = StringIO.new(%({"hook_event_name":"PostToolUse"}))
        allow(deadline).to receive(:start) { expect(stdin.pos).to eq(0) }

        expect(run_hook("PostToolUse", deadline: deadline, stdin: stdin)).to eq(0)

        expect(deadline).to have_received(:start).with(20).ordered
        expect(command).to have_received(:call).ordered
        expect(deadline).to have_received(:cancel).ordered
        expect(deadline).not_to have_received(:tighten)
      end

      it "still answers 2 for a deny" do
        allow(command).to receive(:call).and_return({exit_code: 2})

        expect(run_hook("PreToolUse", deadline: deadline)).to eq(2)
        expect(deadline).to have_received(:cancel)
      end

      it "cancels it as soon as a guard denies, before the run ends" do
        on_deny = nil
        allow(Workspace::CLI::SessionEventWiring).to receive(:build) { |**kwargs|
          on_deny = kwargs[:on_deny]
          command
        }
        allow(command).to receive(:call) {
          on_deny.call
          expect(deadline).to have_received(:cancel).once
          {exit_code: 2}
        }

        expect(run_hook("PreToolUse", deadline: deadline)).to eq(2)
      end

      it "cancels it when the run raises" do
        allow(command).to receive(:call).and_raise(RuntimeError, "boom")

        expect { run_hook("PostToolUse", deadline: deadline) }.to raise_error(RuntimeError, "boom")
        expect(deadline).to have_received(:cancel)
      end

      it "tightens it for a SessionEnd before the whole CLI runs, and cancels it when the CLI exits by itself" do
        cli = double("cli")
        allow(cli).to receive(:run).and_raise(SystemExit.new(3))
        allow(Workspace).to receive(:build_cli).and_return(cli)

        expect { run_hook("SessionEnd", deadline: deadline) }.to raise_error(SystemExit)

        expect(deadline).to have_received(:tighten).with(8).ordered
        expect(cli).to have_received(:run).ordered
        expect(deadline).to have_received(:cancel).ordered
      end

      %w[SessionStart PermissionRequest].each do |hook|
        it "does not tighten it for a #{hook}" do
          allow(Workspace).to receive(:build_cli).and_return(double("cli", run: nil))

          run_hook(hook, deadline: deadline)

          expect(deadline).not_to have_received(:tighten)
        end
      end

      it "ends a SessionEnd 8 seconds after the start when its payload took almost 5 to arrive" do
        now = 100.0
        clock = -> { now }
        chunks = [%({"hook_event_name":"SessionEnd"}), nil]
        stdin = double("stdin")
        allow(stdin).to receive(:wait_readable) {
          now += 4.5 if chunks.size == 2
          true
        }
        allow(stdin).to receive(:read_nonblock) { chunks.shift }
        ended = Queue.new
        real = Workspace::CLI::HookDeadline.new(error_output: StringIO.new, clock: clock,
          sleeper: ->(seconds) { (seconds > 5) ? sleep : now += seconds }, terminator: -> { ended << now })
        ended_at = nil
        cli = double("cli")
        allow(cli).to receive(:run) { ended_at = ended.pop(timeout: 5) }
        allow(Workspace).to receive(:build_cli).and_return(cli)

        run_hook("SessionEnd", deadline: real, stdin: stdin, clock: clock)

        expect(ended_at).to eq(108.0)
      end
    end

    context "on the fast route" do
      let(:stderr) { StringIO.new }
      let(:command) { double("command") }

      before { allow(Workspace::CLI::SessionEventWiring).to receive(:build).and_return(command) }

      def run_entry
        described_class.run(%w[session-event --agent codex], stdin: StringIO.new(%({"hook_event_name":"PostToolUse"})), stdout: StringIO.new, stderr: stderr, env: {})
      end

      it "answers the exit code the command returns" do
        allow(command).to receive(:call).and_return({exit_code: 2})

        expect(run_entry).to eq(2)
        expect(stderr.string).to eq("")
      end

      it "prints a UsageError message as it is and answers 1" do
        allow(command).to receive(:call).and_raise(Workspace::UsageError, "bad")

        expect(run_entry).to eq(1)
        expect(stderr.string).to eq("bad\n")
      end

      it "prints a Workspace::Error as Error: MESSAGE with control characters escaped and answers 1" do
        allow(command).to receive(:call).and_raise(Workspace::Error, "boom\e[31m")

        expect(run_entry).to eq(1)
        expect(stderr.string).to eq("Error: boom\\e[31m\n")
      end
    end
  end
end
