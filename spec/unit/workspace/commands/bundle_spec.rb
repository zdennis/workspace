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
  let(:command) { described_class.new(installer: installer, output: out, error_output: err) }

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
end
