require "spec_helper"
require "socket"
require "tmpdir"

RSpec.describe Workspace::AgentSnapshotClient do
  let(:tmpdir) { Dir.mktmpdir }
  let(:socket_path) { File.join(tmpdir, "a.sock") }
  let(:config) { instance_double(Workspace::Config) }
  let(:snapshot) { {"workspace" => "proj", "panes" => [{"pane_id" => "%1", "state" => "idle"}]} }

  subject(:client) { described_class.new(config: config, timeout: 0.5) }

  let(:client_done) { Queue.new }

  before { allow(config).to receive(:agent_socket_path).with("proj").and_return(socket_path) }

  after { FileUtils.remove_entry(tmpdir) }

  # Stands in for the daemon: reads the request, then lets the block answer.
  # A block that waits on client_done holds the connection until the client returns.
  def with_daemon
    server = UNIXServer.new(socket_path)
    received = nil
    done = client_done
    listener = Thread.new do
      conn = server.accept
      received = JSON.parse(conn.gets)
      yield conn
    ensure
      conn&.close
    end
    result = yield_client { received }
    done << true
    listener.join(2)
    result
  ensure
    server&.close
  end

  def yield_client
    outcome = begin
      [:ok, client_call]
    rescue => e
      [:error, e]
    end
    @request = yield
    outcome
  end

  def client_call = client.fetch("proj", timeout: @timeout)

  describe "#version" do
    def client_call = client.version("proj")

    it "sends a version request and returns the daemon's version" do
      outcome = with_daemon { |conn| conn.puts(JSON.generate("ok" => true, "version" => "1.2.3")) }

      expect(outcome).to eq([:ok, "1.2.3"])
      expect(@request).to eq("type" => "version", "workspace" => "proj")
    end

    it "returns nil from a daemon that predates the version request" do
      outcome = with_daemon { |conn| conn.puts(JSON.generate("ok" => false, "error" => "unknown_type")) }

      expect(outcome).to eq([:ok, nil])
    end

    it "returns nil when the reply's version isn't a string" do
      outcome = with_daemon { |conn| conn.puts(JSON.generate("ok" => true, "version" => 42)) }

      expect(outcome).to eq([:ok, nil])
    end

    it "raises Unavailable when nothing listens on the socket path" do
      expect { client.version("proj") }.to raise_error(described_class::Unavailable)
    end
  end

  describe "#version_info" do
    def client_call = client.version_info("proj")

    it "returns the version and busy state the daemon reports" do
      outcome = with_daemon { |conn| conn.puts(JSON.generate("ok" => true, "version" => "1.2.3", "busy" => true, "busy_reasons" => ["typing"])) }

      expect(outcome).to eq([:ok, {version: "1.2.3", busy: true, busy_reasons: ["typing"], error: nil}])
      expect(@request).to eq("type" => "version", "workspace" => "proj")
    end

    it "reads a reply without busy as not busy" do
      outcome = with_daemon { |conn| conn.puts(JSON.generate("ok" => true, "version" => "1.2.3")) }

      expect(outcome).to eq([:ok, {version: "1.2.3", busy: false, busy_reasons: [], error: nil}])
    end

    it "reads an unknown_type reply as no version and not busy" do
      outcome = with_daemon { |conn| conn.puts(JSON.generate("ok" => false, "error" => "unknown_type")) }

      expect(outcome).to eq([:ok, {version: nil, busy: false, busy_reasons: [], error: "unknown_type"}])
    end

    it "marks a reply that is not a JSON object as malformed, not as an old daemon" do
      outcome = with_daemon { |conn| conn.puts("garbage") }

      expect(outcome).to eq([:ok, {version: nil, busy: false, busy_reasons: [], error: "malformed_reply"}])
    end

    it "carries any other error reply as its error code" do
      outcome = with_daemon { |conn| conn.puts(JSON.generate("ok" => false, "error" => "wrong_workspace")) }

      expect(outcome).to eq([:ok, {version: nil, busy: false, busy_reasons: [], error: "wrong_workspace"}])
    end

    it "raises Unavailable when nothing listens on the socket path" do
      expect { client.version_info("proj") }.to raise_error(described_class::Unavailable)
    end
  end

  describe "#exchange_message" do
    def client_call = client.exchange_message("proj", {"type" => "status_post", "pane_id" => "%1"}, timeout: 0.5)

    it "sends the message with the workspace filled in and returns the parsed reply" do
      outcome = with_daemon { |conn| conn.puts(JSON.generate("ok" => true, "seq" => 3)) }

      expect(outcome).to eq([:ok, {"ok" => true, "seq" => 3}])
      expect(@request).to eq("type" => "status_post", "pane_id" => "%1", "workspace" => "proj")
    end

    it "raises Unavailable when nothing listens on the socket path" do
      expect { client_call }.to raise_error(described_class::Unavailable) { |e| expect(e.reason).to eq(:no_daemon) }
    end
  end

  describe "#fetch" do
    it "sends a sessions request for the workspace and returns the parsed reply" do
      outcome = with_daemon { |conn| conn.puts(JSON.generate(snapshot)) }

      expect(outcome).to eq([:ok, snapshot])
      expect(@request).to eq("type" => "sessions", "workspace" => "proj")
    end

    it "asks the daemon to rescan only when told to" do
      with_daemon { |conn| conn.puts(JSON.generate(snapshot)) }
      expect(@request).to eq("type" => "sessions", "workspace" => "proj")

      File.delete(socket_path)
      server = UNIXServer.new(socket_path)
      received = nil
      listener = Thread.new do
        conn = server.accept
        received = JSON.parse(conn.gets)
        conn.puts(JSON.generate(snapshot))
        conn.close
      end
      expect(client.fetch("proj", rescan: true)).to eq(snapshot)
      listener.join(2)
      server.close

      expect(received).to eq("type" => "sessions", "rescan" => true, "workspace" => "proj")
    end

    it "reassembles a reply that arrives in pieces" do
      line = JSON.generate(snapshot)
      outcome = with_daemon do |conn|
        conn.write(line[0, 10])
        conn.flush
        sleep 0.01
        conn.write(line[10..] + "\n")
      end

      expect(outcome).to eq([:ok, snapshot])
    end

    it "accepts a final reply with no trailing newline" do
      outcome = with_daemon { |conn| conn.write(JSON.generate(snapshot)) }

      expect(outcome).to eq([:ok, snapshot])
    end

    it "raises Unavailable (no_daemon) when nothing listens on the socket path" do
      expect { client.fetch("proj") }.to raise_error(described_class::Unavailable, /No agent daemon for 'proj'.*workspace agentd proj/m) { |e|
        expect(e.reason).to eq(:no_daemon)
      }
    end

    it "raises Unavailable (no_daemon) when the socket file exists but refuses connections" do
      File.write(socket_path, "")

      expect { client.fetch("proj") }.to raise_error(described_class::Unavailable) { |e| expect(e.reason).to eq(:no_daemon) }
    end

    it "raises Unavailable (timeout) when the daemon accepts but never replies, within the bound" do
      @timeout = 0.05
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      outcome = with_daemon { |_conn| client_done.pop(timeout: 2) }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(outcome[0]).to eq(:error)
      expect(outcome[1]).to be_a(described_class::Unavailable)
      expect(outcome[1].reason).to eq(:timeout)
      expect(outcome[1].message).to eq("Agent daemon for 'proj' did not answer within 0.05s.")
      expect(elapsed).to be < 0.5
    end

    it "times out on a reply that starts but never finishes" do
      @timeout = 0.05
      outcome = with_daemon do |conn|
        conn.write('{"workspace":')
        conn.flush
        client_done.pop(timeout: 2)
      end

      expect(outcome[1]).to be_a(described_class::Unavailable)
      expect(outcome[1].reason).to eq(:timeout)
    end

    it "uses the constructor's timeout when the call gives none" do
      fast = described_class.new(config: config, timeout: 0.03)
      server = UNIXServer.new(socket_path)
      release = Queue.new
      listener = Thread.new do
        conn = server.accept
        conn.gets
        release.pop(timeout: 2)
        conn.close
      end

      expect { fast.fetch("proj") }.to raise_error(described_class::Unavailable, /within 0.03s/)
      release << true
      listener.join(2)
      server.close
    end

    it "raises a plain Workspace::Error when the daemon closes without replying" do
      outcome = with_daemon { |_conn| nil }

      expect(outcome[1]).to be_a(Workspace::Error)
      expect(outcome[1]).not_to be_a(described_class::Unavailable)
      expect(outcome[1].message).to eq("Agent for 'proj' closed the connection.")
    end

    it "raises a plain Workspace::Error for a malformed reply" do
      outcome = with_daemon { |conn| conn.puts("not json") }

      expect(outcome[1].message).to eq("Malformed reply from session monitor for 'proj'.")
    end

    it "treats a reply that is not a JSON object as malformed" do
      outcome = with_daemon { |conn| conn.puts("[1,2]") }

      expect(outcome[1].message).to eq("Malformed reply from session monitor for 'proj'.")
    end

    context "with a fake socket and clock" do
      let(:now) { [0.0] }
      let(:clock) { -> { now[0] } }
      let(:fake_socket_class) do
        Class.new do
          attr_reader :written, :closed

          def initialize(clock_now, advance:)
            @now = clock_now
            @advance = advance
            @written = []
            @closed = false
          end

          def puts(line) = @written << line

          def closed? = @closed

          def close = @closed = true

          # Never readable: each wait burns the time it was given.
          def wait_readable(seconds)
            @now[0] += seconds + @advance
            nil
          end
        end
      end

      it "gives up once the deadline passes and still closes the socket" do
        socket = fake_socket_class.new(now, advance: 0)
        fake = described_class.new(config: config, timeout: 2, connector: ->(_path) { socket }, clock: clock)

        expect { fake.fetch("proj") }.to raise_error(described_class::Unavailable, /within 2s/)
        expect(socket.closed).to be(true)
        expect(socket.written.size).to eq(1)
      end

      it "never waits when the deadline has already passed" do
        calls = [0.0, 5.0]
        socket = fake_socket_class.new(now, advance: 0)
        ticking = described_class.new(config: config, timeout: 1, connector: ->(_path) { socket }, clock: -> { calls.shift || 5.0 })

        expect { ticking.fetch("proj") }.to raise_error(described_class::Unavailable) { |e| expect(e.reason).to eq(:timeout) }
      end
    end
  end
end
