require "spec_helper"

RSpec.describe Workspace::Commands::CleanupLeftovers do
  let(:found) { [gone("app.worktree-old", asks: 3, inbox: 1), gone("demo", queue: 5, path_unknown: true)] }
  let(:second_look) { {} }
  let(:judge) do
    instance_double(Workspace::GoneWorkspaces).tap do |double|
      allow(double).to receive(:call) do |names: nil|
        log << [:judge, names]
        names ? second_look.fetch(names.first) { found.select { |verdict| names.include?(verdict.name) } } : found
      end
    end
  end
  let(:leftovers) do
    instance_double(Workspace::WorkspaceLeftovers).tap do |double|
      allow(double).to receive(:clear) do |name, **options|
        log << [:clear, name, options]
        verdict = found.find { |one| one.name == name }
        {inbox: verdict.inbox, asks: verdict.asks, queue: verdict.queue, warnings: []}
      end
    end
  end
  let(:locks) do
    instance_double(Workspace::NameMigration).tap do |double|
      allow(double).to receive(:with_locks) do |name, &block|
        log << [:lock, name]
        block.call.tap { log << [:unlock, name] }
      end
    end
  end
  let(:log) { [] }
  let(:output) { StringIO.new }
  let(:input) { StringIO.new }

  subject(:command) { described_class.new(judge: judge, leftovers: leftovers, locks: locks, output: output, input: input) }

  def verdict(name, status, reason, message, inbox: 0, asks: 0, queue: 0, path_unknown: false)
    Workspace::GoneWorkspaces::Verdict.new(name: name, status: status, reason: reason, message: message, path_unknown: path_unknown,
      paths: [], inbox: inbox, asks: asks, queue: queue)
  end

  def gone(name, **counts) = verdict(name, "gone", "no_trace", "nothing of it is left but these records", **counts)

  def kept(name) = verdict(name, "kept", "configured", "it has a tmuxinator config", asks: 1)

  def unjudged(name) = verdict(name, "unjudged", "rename_in_progress", "a rename that involves it isn't finished", asks: 1)

  def row(name, outcome, **values)
    have_attributes({name: name, outcome: outcome, reason: nil, message: nil, inbox: 0, asks: 0, queue: 0, path_unknown: false}.merge(values))
  end

  def closed_names = log.filter_map { |entry| entry[1] if entry.first == :clear }

  it "hands the resolved agent caller to the leftovers it clears" do
    found.push(gone("demo"))
    by_agent = described_class.new(judge: judge, leftovers: leftovers, locks: locks, caller_identity: FixedCaller.agent(pane: "%7"), output: output, input: input)

    by_agent.call(force: true)

    expect(log).to include([:clear, "demo", {actor: "agent", queue: true, reason: "workspace_gone", via: {"kind" => "claude", "pane" => "%7", "session" => nil}}])
  end

  describe "what it prints" do
    it "lists the gone names with their counts, then the skipped and the kept ones with the reason" do
      found.push(unjudged("busy"), kept("app"), kept("lib"))

      command.call(dry_run: true)

      expect(output.string).to eq(<<~TEXT)
        Found 2 gone workspaces with open records:

          app.worktree-old: 3 questions, 1 inbox item
          demo: 5 queue items (path unknown)

        Skipped 1 workspace that can't be judged:

          busy: a rename that involves it isn't finished

        Kept 2 workspaces of which something is left:

          app: it has a tmuxinator config
          lib: it has a tmuxinator config

        Dry run: nothing was changed.
      TEXT
    end

    it "escapes what came from file names" do
      found.replace([gone("a\e[2Jb", asks: 1), verdict("c\nd", "unjudged", "check_failed", "bad \e[1m path", asks: 1)])

      command.call(dry_run: true)

      expect(output.string).to include('a\e[2Jb: 1 question', 'c\nd: bad \e[1m path')
    end
  end

  describe "a dry run" do
    it "reports what would close, with no prompt, lock or second look" do
      result = command.call(dry_run: true, force: true)

      expect(result).to have_attributes(kept: 0, declined: false)
      expect(result.rows).to match([
        row("app.worktree-old", "would_close", asks: 3, inbox: 1),
        row("demo", "would_close", queue: 5, path_unknown: true)
      ])
      expect(log).to eq([[:judge, nil]])
    end
  end

  describe "when nothing is gone" do
    it "says so and stops, with no prompt, and still reports the skipped names" do
      found.replace([unjudged("busy"), kept("app")])

      result = command.call

      expect(output.string).to end_with("No gone workspace has anything open.\n")
      expect(result).to have_attributes(kept: 1, declined: false)
      expect(result.rows).to match([row("busy", "skipped", reason: "rename_in_progress", message: "a rename that involves it isn't finished")])
      expect(log).to eq([[:judge, nil]])
    end
  end

  describe "the prompt" do
    it "closes after a yes" do
      input.string = "y\n"

      result = command.call

      expect(output.string).to include("Close these 9 records? No command undoes this. [y/N] ")
      expect(result.rows.map(&:outcome)).to eq(%w[closed closed])
    end

    it "takes YES too, and asks about a single record in the singular" do
      found.replace([gone("demo", queue: 1)])
      input.string = "YES\n"

      result = command.call

      expect(output.string).to include("Close this record? No command undoes this. [y/N] ")
      expect(result.rows.map(&:outcome)).to eq(%w[closed])
    end

    it "closes nothing after anything else" do
      found.push(unjudged("busy"))
      input.string = "\n"

      result = command.call

      expect(result).to have_attributes(declined: true)
      expect(result.rows).to match([
        row("app.worktree-old", "cancelled", reason: "declined", message: "Not confirmed; nothing was closed."),
        row("demo", "cancelled", reason: "declined", message: "Not confirmed; nothing was closed.", path_unknown: true),
        row("busy", "skipped", reason: "rename_in_progress", message: "a rename that involves it isn't finished")
      ])
      expect(output.string).to end_with("Cancelled.\n")
      expect(log).to eq([[:judge, nil]])
    end

    it "closes nothing at the end of input" do
      expect(command.call).to have_attributes(declined: true)
      expect(closed_names).to be_empty
    end

    context "when input is off" do
      let(:input) { Workspace::PromptInput.new(StringIO.new, no_input: true) }

      it "refuses with confirmation_required, offers --force and closes nothing" do
        expect { command.call }.to raise_error(Workspace::Error) { |error|
          expect(error.code).to eq("confirmation_required")
          expect(error.retry).to eq({"flags" => ["--force"], "destructive" => true})
        }
        expect(log).to eq([[:judge, nil]])
      end
    end
  end

  describe "closing" do
    it "judges each name again and closes it while its lock is held" do
      result = command.call(force: true)

      options = {reason: "workspace_gone", queue: true, actor: "person", via: nil}
      expect(log).to eq([[:judge, nil],
        [:lock, "app.worktree-old"], [:judge, ["app.worktree-old"]], [:clear, "app.worktree-old", options], [:unlock, "app.worktree-old"],
        [:lock, "demo"], [:judge, ["demo"]], [:clear, "demo", options], [:unlock, "demo"]])
      expect(result.rows).to match([
        row("app.worktree-old", "closed", asks: 3, inbox: 1),
        row("demo", "closed", queue: 5, path_unknown: true)
      ])
      expect(output.string).to end_with("Closed 3 questions, 1 inbox item, 5 queue items.\n")
    end

    it "skips a name that came back since the first look, and goes on" do
      second_look["app.worktree-old"] = [kept("app.worktree-old")]

      result = command.call(force: true)

      expect(closed_names).to eq(["demo"])
      expect(result.rows).to match([
        row("app.worktree-old", "skipped", reason: "configured", message: "it has a tmuxinator config"),
        row("demo", "closed", queue: 5, path_unknown: true)
      ])
      expect(output.string).to include("Skipped app.worktree-old: it has a tmuxinator config\n")
    end

    it "skips a name that can't be judged any more" do
      second_look["demo"] = [unjudged("demo")]

      expect(command.call(force: true).rows.last).to match(row("demo", "skipped", reason: "rename_in_progress", message: "a rename that involves it isn't finished"))
      expect(closed_names).to eq(["app.worktree-old"])
    end

    it "has nothing left to close for a name with no second verdict" do
      second_look["demo"] = []

      expect(command.call(force: true).rows.last)
        .to match(row("demo", "closed", reason: "nothing_open", message: "Nothing of it was open any more.", path_unknown: true))
      expect(closed_names).to eq(["app.worktree-old"])
    end

    it "fails a name whose store could not be closed, with the counts that were, and goes on" do
      allow(leftovers).to receive(:clear).with("app.worktree-old", any_args)
        .and_return({inbox: 0, asks: 3, queue: 0, warnings: ["Could not resolve the inbox items of app.worktree-old: no \e space"]})

      result = command.call(force: true)

      expect(result.rows).to match([
        row("app.worktree-old", "failed", reason: "store_failed", asks: 3,
          message: "Could not resolve the inbox items of app.worktree-old: no \e space"),
        row("demo", "closed", queue: 5, path_unknown: true)
      ])
      expect(output.string).to include('Warning: Could not resolve the inbox items of app.worktree-old: no \e space')
      expect(output.string).to end_with("Closed 3 questions, 5 queue items.\n")
    end

    {
      "its lock can't be taken" => [Workspace::NameMigration::LockUnavailable.new("Permission denied"), "lock_unavailable"],
      "its name fits no lock file" => [Workspace::Error.new("name too long"), "check_failed"],
      "a read fails" => [Errno::EACCES.new("state"), "check_failed"],
      "something unexpected happens" => [TypeError.new("odd data"), "check_failed"]
    }.each do |what, (error, reason)|
      it "skips a name when #{what}, and goes on" do
        allow(locks).to receive(:with_locks).with("app.worktree-old").and_raise(error)

        result = command.call(force: true)

        expect(result.rows).to match([
          row("app.worktree-old", "skipped", reason: reason, message: error.message),
          row("demo", "closed", queue: 5, path_unknown: true)
        ])
      end
    end

    it "says when nothing was closed" do
      second_look.update("app.worktree-old" => [kept("app.worktree-old")], "demo" => [kept("demo")])

      command.call(force: true)

      expect(output.string).to end_with("Closed nothing.\n")
    end
  end
end
