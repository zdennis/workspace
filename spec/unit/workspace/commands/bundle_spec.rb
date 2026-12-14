require "spec_helper"
require "stringio"

RSpec.describe Workspace::Commands::Bundle do
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:row) do
    {"id" => "team", "version" => "1.0", "source" => "/src/team", "ref" => nil, "commit" => nil, "outcome" => "installed", "dry_run" => false,
     "workflows" => [], "steps" => [], "library" => [], "projects" => [], "skipped_projects" => [], "commands" => [], "warnings" => [], "backups" => []}
  end
  let(:installer) { instance_double(Workspace::BundleInstaller) }
  let(:status) { instance_double(Workspace::BundleStatus) }
  let(:remover) { instance_double(Workspace::BundleRemover) }
  let(:store) { instance_double(Workspace::BundleStore) }
  let(:command) { described_class.new(installer: installer, status: status, remover: remover, store: store, output: out, error_output: err) }

  def install(changes = {}, **options)
    allow(installer).to receive(:install).and_return(row.merge(changes))
    command.install("./team", working_dir: "/src/app", **options)
  end

  def refuse(code, details, **options)
    allow(installer).to receive(:install).and_raise(Workspace::Error.new("refused", code: code, details: details))
    expect { command.install("./team", working_dir: "/src/app", **options) }.to raise_error(Workspace::Error, "refused")
  end

  def change(place, old, new, change: "changed") = {"place" => place, "change" => change, "old" => old, "new" => new}

  it "hands the flags on and answers the installer's row" do
    expect(install(yes: true, dry_run: true)).to eq(row)
    expect(installer).to have_received(:install).with("./team", working_dir: "/src/app", yes: true, dry_run: true)
  end

  it "names the bundle, where it was read and each part that changed" do
    install({"source" => "acme/bundles/team", "ref" => "main", "commit" => "abc123", "outcome" => "updated",
             "workflows" => [{"name" => "ship", "outcome" => "updated"}, {"name" => "same", "outcome" => "unchanged"}],
             "steps" => [{"name" => "lint", "outcome" => "removed"}],
             "library" => [{"ref" => "play/kickoff", "outcome" => "installed"}, {"ref" => "play/mine", "outcome" => "kept"}, {"ref" => "play/gone", "outcome" => "absent"}]})

    expect(out.string).to eq(<<~TEXT)
      Updated bundle team 1.0 from acme/bundles/team at main (commit abc123).
        workflow ship: updated
        step library lint: removed
        play/kickoff: installed
        play/mine: stays, though the bundle no longer has it
    TEXT
    expect(err.string).to eq("")
  end

  it "prints each setting that changed, a kept one as a warning only, then skipped projects and backups" do
    settings = [
      {"key" => "commands.lint", "outcome" => "set", "old" => nil, "new" => "bin/lint", "wanted" => "bin/lint"},
      {"key" => "commands.test", "outcome" => "kept", "old" => "rake", "new" => "rake", "wanted" => "bin/test"},
      {"key" => "dev.up", "outcome" => "kept", "old" => "mine", "new" => "mine", "wanted" => nil},
      {"key" => "locks.idle_grace", "outcome" => "unset", "old" => "5m", "new" => nil, "wanted" => nil},
      {"key" => "notes.dir", "outcome" => "shared", "old" => "n", "new" => "n", "wanted" => "n"},
      {"key" => "plan.stall_seconds", "outcome" => "unchanged", "old" => 60, "new" => 60, "wanted" => 60}
    ]
    install({"projects" => [{"project" => "shop", "path" => "/p/shop.yml", "settings" => settings}, {"project" => "quiet", "path" => "/p/quiet.yml", "settings" => settings.last(1)}],
             "skipped_projects" => ["old"], "backups" => ["/p/shop.yml.bak"],
             "warnings" => [{"code" => "bundle_setting_kept", "message" => "commands.test stays \e[2Jrake"}]})

    expect(out.string).to eq(<<~TEXT)
      Installed bundle team 1.0 from /src/team.
        settings of the project shop (/p/shop.yml):
          commands.lint: set to "bin/lint" (not set before)
          dev.up: stays "mine", though the bundle no longer has it
          locks.idle_grace: taken out (was "5m")
          notes.dir: had the same value already
        project old: left alone, since its settings file is gone
      Backed up the old settings to /p/shop.yml.bak
    TEXT
    expect(err.string).to eq("Warning: commands.test stays \\e[2Jrake\n")
  end

  it "prints every command with its place, and the old text of a changed one" do
    install({"commands" => [change("workflows/ship.yml steps.a.status", nil, "bin/a", change: "new"), change("workflows/ship.yml steps.b.status", "bin/b", "bin/b --all"),
      change("workflows/ship.yml steps.c.status", "bin/c", nil, change: "removed"), change("library/template/wide", nil, "d1", change: "new")]})

    expect(out.string.lines.drop(1).join).to eq(<<~TEXT)
      Commands:
        new: workflows/ship.yml steps.a.status
          | bin/a
        changed: workflows/ship.yml steps.b.status
          before:
          | bin/b
          now:
          | bin/b --all
        removed: workflows/ship.yml steps.c.status
          | bin/c
        new: library/template/wide (a template, shown as the digest of its files)
          | d1
    TEXT
  end

  it "puts a bar in front of each line of a command, so none passes for another place, and escapes the rest" do
    install({"commands" => [change("workflows/ship.yml steps.a.status", "", "bin/a\n  new: workflows/x.yml steps.y.status\r\e[1A", change: "changed")]})

    expect(out.string.lines(chomp: true).drop(2)).to eq([
      "  changed: workflows/ship.yml steps.a.status",
      "    before:",
      "    | ",
      "    now:",
      "    | bin/a",
      "    |   new: workflows/x.yml steps.y.status\\r\\e[1A"
    ])
  end

  it "says that a dry run installed nothing, and how many commands an install needs a yes for" do
    install({"dry_run" => true, "workflows" => [{"name" => "ship", "outcome" => "installed"}],
             "projects" => [{"project" => "shop", "path" => "/p", "settings" => [{"key" => "k", "outcome" => "set", "old" => 1, "new" => 2, "wanted" => 2}]}],
             "commands" => [change("a", nil, "x", change: "new"), change("b", "x", nil, change: "removed")]})

    expect(out.string).to include("Would install bundle team 1.0", "workflow ship: would be installed", "k: would be set to 2 (was 1)")
    expect(out.string.lines.last).to eq("This was a dry run. Nothing was installed. An install needs --yes to accept the 1 new or changed command.\n")
  end

  it "says when there is nothing to do" do
    install({"outcome" => "unchanged"})
    install({"outcome" => "unchanged", "dry_run" => true})

    expect(out.string).to eq(<<~TEXT)
      Bundle team 1.0 from /src/team is installed already. Nothing changed.
      Bundle team 1.0 from /src/team is installed already. Nothing would change.
      This was a dry run. Nothing was installed.
    TEXT
  end

  it "prints the commands of a refusal, with the commit they were read at" do
    refuse("confirmation_required", {"bundle" => "team", "source" => "acme/bundles/team", "ref" => nil, "commit" => "abc123", "commands" => [change("a", "x", "y")]})

    expect(out.string).to eq("")
    expect(err.string).to eq(<<~TEXT)
      Bundle team from acme/bundles/team (commit abc123) has these new or changed commands:
        changed: a
          before:
          | x
          now:
          | y
    TEXT
  end

  it "prints the backups made before an error, and nothing for an error without details" do
    refuse("bundle_install_failed", {"source" => "/src/team", "backups" => ["/p/shop.yml.bak"]})
    refuse("bundle_source_failed", nil)

    expect(err.string).to eq("Backed up the old settings to /p/shop.yml.bak\n")
  end

  it "prints nothing for --json, neither a result nor a refusal" do
    install({"commands" => [change("a", "x", "y")], "warnings" => [{"message" => "w"}], "backups" => ["/b"]}, json: true)
    refuse("confirmation_required", {"commands" => [change("a", "x", "y")], "backups" => ["/b"]}, json: true)

    expect([out.string, err.string]).to eq(["", ""])
  end

  describe "#list" do
    def listed(id = "team", **changes)
      Workspace::BundleStatus::Row.new(id: id, version: "1.0", source: "/src/#{id}", ref: nil, commit: nil, state: "installed",
        missing: [], changed: [], unreadable: [], projects: [], **changes)
    end

    it "prints a line for each bundle, and one for each part that is missing, changed or can't be read" do
      allow(status).to receive(:call).and_return([listed("ops", source: "acme/bundles/ops", ref: "main", commit: "0123456789abcdef"),
        listed(version: "2\e[2J", state: "incomplete", missing: ["library play/a", "workflow ship"], changed: ["setting shop commands.test"], unreadable: ["settings blog"])])

      command.list

      expect(out.string).to eq(<<~TEXT)
        ops 1.0 from acme/bundles/ops at main (commit 0123456789ab): installed
        team 2\\e[2J from /src/team: incomplete
          missing: library play/a
          missing: workflow ship
          changed: setting shop commands.test
          can't be read: settings blog
      TEXT
    end

    it "says how to finish a removal that stopped" do
      allow(status).to receive(:call).and_return([listed(state: "removing", missing: ["snapshot"])])
      command.list
      expect(out.string).to eq("team 1.0 from /src/team: removing\n  its removal never finished: run `workspace bundle remove team` to finish it\n  missing: snapshot\n")
    end

    it "says when there is none, and how to install one" do
      allow(status).to receive(:call).and_return([])

      expect(command.list).to eq([])
      expect(out.string).to eq("No bundles are installed. Install one with: workspace bundle install SOURCE\n")
    end

    it "answers every field of a row, and prints nothing for --json" do
      allow(status).to receive(:call).and_return([listed(commit: "0123456789abcdef", projects: ["shop"])])

      expect(command.list(json: true)).to eq([{"id" => "team", "version" => "1.0", "source" => "/src/team", "ref" => nil, "commit" => "0123456789abcdef", "state" => "installed",
                                               "missing" => [], "changed" => [], "unreadable" => [], "projects" => ["shop"]}])
      expect(out.string).to eq("")
    end
  end

  describe "#remove" do
    let(:settings) do
      [{"key" => "commands.lint", "outcome" => "removed", "old" => "bin/lint", "new" => nil}, {"key" => "commands.test", "outcome" => "kept", "old" => "rake", "new" => "rake"},
        {"key" => "dev.up", "outcome" => "absent", "old" => nil, "new" => nil}, {"key" => "notes.dir", "outcome" => "shared", "old" => "n", "new" => "n"}]
    end
    let(:removal) do
      {"id" => "team", "version" => "1.0", "dry_run" => false, "workflows" => [{"name" => "ship", "outcome" => "removed"}], "steps" => [{"name" => "lint", "outcome" => "removed"}],
       "library" => [{"ref" => "play/a", "outcome" => "kept"}, {"ref" => "play/b", "outcome" => "shared"}, {"ref" => "play/c", "outcome" => "absent"}],
       "projects" => [{"project" => "gone", "path" => "/p/gone.yml", "file" => "absent", "settings" => settings.first(1)},
         {"project" => "quiet", "path" => "/p/quiet.yml", "file" => "unchanged", "settings" => []},
         {"project" => "shop", "path" => "/p/shop.yml", "file" => "written", "settings" => settings}],
       "warnings" => [], "backups" => ["/p/shop.yml.bak"]}
    end

    it "prints the warnings" do
      allow(remover).to receive(:remove).and_return(removal.merge("warnings" => [{"code" => "c", "message" => "mine\e extends ship"}]))
      command.remove("team")
      expect(err.string).to eq("Warning: mine\\e extends ship\n")
    end

    it "names each part with what came of it, the reason it stays, and the backups" do
      allow(remover).to receive(:remove).and_return(removal)

      expect(command.remove("team")).to eq(removal)
      expect(remover).to have_received(:remove).with("team", dry_run: false)
      expect(out.string).to eq(<<~TEXT)
        Removed bundle team 1.0.
          workflow ship: removed
          step library lint: removed
          play/a: stays, since you changed it
          play/b: stays, since it was there before the bundle
          play/c: gone already
          project gone: its settings file is gone already
          settings of the project shop (/p/shop.yml):
            commands.lint: taken out (was "bin/lint")
            commands.test: stays "rake", since you changed it
            dev.up: gone already
            notes.dir: stays "n", since it was there before the bundle
        Backed up the old settings to /p/shop.yml.bak
      TEXT
    end

    it "says that a dry run removed nothing" do
      project = {"project" => "shop", "path" => "/p/shop.yml", "file" => "deleted", "settings" => settings.first(1)}
      allow(remover).to receive(:remove).and_return(removal.merge("dry_run" => true, "library" => [], "projects" => [project], "backups" => []))

      command.remove("team", dry_run: true)

      expect(out.string).to eq(<<~TEXT)
        Would remove bundle team 1.0.
          workflow ship: would be removed
          step library lint: would be removed
          settings of the project shop (/p/shop.yml):
            commands.lint: would be taken out (was "bin/lint")
            the file would be deleted, since the bundle made it and nothing else is in it
        This was a dry run. Nothing was removed.
      TEXT
    end

    it "prints the backups made before an error, and nothing for an error without details or for --json" do
      allow(remover).to receive(:remove).and_raise(Workspace::Error.new("stopped", code: "bundle_remove_failed", details: {"backups" => ["/p/shop.yml.bak"]}))
      expect { command.remove("team", json: true) }.to raise_error(Workspace::Error, "stopped")
      expect(err.string).to eq("")
      expect { command.remove("team") }.to raise_error(Workspace::Error, "stopped")
      allow(remover).to receive(:remove).and_raise(Workspace::Error.new("damaged", code: "bundle_record_unreadable"))
      expect { command.remove("team") }.to raise_error(Workspace::Error, "damaged")

      expect([out.string, err.string]).to eq(["", "Backed up the old settings to /p/shop.yml.bak\n"])
    end
  end

  describe "#refresh" do
    let(:record) do
      {"id" => "team", "version" => "1.0", "source" => "acme/my bundles/team", "ref" => nil, "commit" => "old", "checkout" => nil, "projects" => {}}
    end
    let(:records) { [record] }

    before { allow(store).to receive(:all).and_return(records) }

    def fail_with(code, details)
      allow(installer).to receive(:install).and_raise(Workspace::Error.new("refused:\n  why\e[2J", code: code, details: details))
      command.refresh.first
    end

    it "installs each bundle again from its record, and prints and answers what came of it" do
      record["checkout"] = "/src/shop"
      allow(installer).to receive(:install).and_return(row.merge("version" => "2.0", "commit" => "new", "outcome" => "updated", "backups" => ["/b"],
        "commands" => [change("a", "x", "y"), change("b", "x", nil, change: "removed")], "projects" => [{"project" => "shop", "path" => "/p", "settings" => []}], "skipped_projects" => ["old"]))

      expect(command.refresh(yes: true)).to eq([{"id" => "team", "version" => "2.0", "source" => "/src/team", "ref" => nil, "commit" => "new", "outcome" => "updated",
                                                 "code" => nil, "message" => nil, "commands" => [], "new_commit" => nil, "accepted_commands" => [change("a", "x", "y")],
                                                 "projects" => [{"project" => "shop", "path" => "/p", "settings" => []}], "skipped_projects" => ["old"], "warnings" => [], "backups" => ["/b"]}])
      expect(installer).to have_received(:install).with("acme/my bundles/team", working_dir: "/src/shop", yes: true, expected_id: "team", refresh: true)
      expect(out.string).to start_with("Updated bundle team 2.0 from /src/team (commit new).\n")
    end

    it "goes on to the next bundle after one that failed" do
      records << record.merge("id" => "tools", "source" => "/src/tools")
      allow(installer).to receive(:install).with("acme/my bundles/team", any_args).and_raise(Workspace::Error.new("gone", code: "bundle_source_failed"))
      allow(installer).to receive(:install).with("/src/tools", any_args).and_return(row.merge("id" => "tools", "outcome" => "updated"))

      expect(command.refresh.map { |each| each.values_at("id", "outcome", "code") }).to eq([["team", "failed", "bundle_source_failed"], ["tools", "updated", nil]])
    end

    it "says when no bundle is installed" do
      records.clear
      expect(command.refresh).to eq([])
      expect(out.string).to eq("No bundles are installed.\n")
    end

    it "prints the commands that need a yes and names the install, with the recorded version in the row" do
      commands = [change("a", "x", "y")]
      failed = fail_with("confirmation_required", {"bundle" => "team", "source" => "acme/my bundles/team", "commit" => "new", "commands" => commands})

      message = "1 new or changed command needs your yes, so the bundle was left as it is. Read it, then run `workspace bundle install acme/my\\ bundles/team --yes`."
      expect(failed).to include("version" => "1.0", "commit" => "old", "outcome" => "failed", "code" => "confirmation_required", "message" => message,
        "commands" => commands, "new_commit" => "new")
      expect(err.string).to eq("Bundle team from acme/my bundles/team (commit new) has these new or changed commands:\n  changed: a\n    before:\n    | x\n    now:\n    | y\nBundle team: #{message}\n")
      expect(out.string).to eq("")
    end

    it "says where to run that install: in the project of a bundle with settings, else in its checkout while that is there" do
      details = {"commands" => [change("a", "x", "y"), change("b", "x", "y")]}
      record["checkout"] = PROJECT_ROOT
      expect(fail_with("confirmation_required", details)["message"]).to start_with("2 new or changed commands need").and end_with("--yes` inside #{PROJECT_ROOT}.")
      record["checkout"] = "/gone"
      expect(fail_with("confirmation_required", details)["message"]).to end_with("--yes`.")
      record["projects"] = {"shop" => {}}
      expect(fail_with("confirmation_required", details)["message"]).to end_with("--yes` inside the project shop, since the bundle has settings.")
      record["projects"] = {"shop" => {}, "blog" => {}}
      expect(fail_with("confirmation_required", details)["message"]).to end_with("--yes` inside one of the projects blog, shop, since the bundle has settings.")
    end

    it "names the install to run in the project when it was installed outside any" do
      expect(fail_with("bundle_project_unknown", {})["message"]).to start_with("it has project settings now, and it was installed outside any project. Run `workspace bundle install acme/my\\ bundles/team` inside")
    end

    it "names the commands that count as accepted when an install stopped partway" do
      commands = [change("a", nil, "y", change: "new")]
      expect(fail_with("bundle_install_failed", {"accepted_commands" => commands})).to include("accepted_commands" => commands, "commands" => [], "projects" => [], "skipped_projects" => [])
      expect(err.string).to start_with("These new or changed commands were accepted:\n  new: a\n    | y\nBundle team: refused:\n")
    end

    it "keeps any other message, prints it safely, and lists the backups made before it" do
      failed = fail_with("bundle_install_failed", {"backups" => ["/b"]})

      expect(failed).to include("code" => "bundle_install_failed", "message" => "refused:\n  why\e[2J", "backups" => ["/b"], "new_commit" => nil)
      expect(err.string).to eq("Backed up the old settings to /b\nBundle team: refused:\n  why\\e[2J\n")
    end
  end
end
