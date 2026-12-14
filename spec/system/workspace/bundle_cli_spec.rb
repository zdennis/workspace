require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

# `bundle` through a real build_cli (a system spec: build_cli runs git) in a throwaway HOME, with an injected `gh`.
RSpec.describe "workspace bundle through build_cli" do
  around do |example|
    Dir.mktmpdir("bundle-cli") do |dir|
      saved = ENV.to_h
      begin
        @home = File.realpath(dir)
        ENV.replace("HOME" => @home, "PATH" => "#{File.dirname(RbConfig.ruby)}:/usr/bin:/bin", "XDG_STATE_HOME" => File.join(@home, "state"), "XDG_CONFIG_HOME" => File.join(@home, "config"))
        Dir.chdir(@home) { example.run }
      ensure
        ENV.replace(saved)
      end
    end
  end

  let(:commit) { "a" * 40 }
  let(:newer) { "b" * 40 }
  let(:files) do
    {"bundle.yml" => "id: team\nversion: \"1.0\"\n", "library/play/kickoff.md" => "# Kickoff\n",
     "workflows/ship.yml" => "title: Ship\nsteps:\n  test:\n    prompt: Test it.\n    status: bin/test\n"}
  end
  # A bundle with every part: the workflow takes its step `lint` from the bundle's own step library.
  let(:whole) do
    {"bundle.yml" => "id: team\nversion: \"1.0\"\nneeds:\n  programs: [git]\n  packs: [kickoff]\n  workspace: {bundle: 1}\n",
     "workflows/ship.yml" => "title: Ship\nsteps:\n  test:\n    prompt: Test it.\n    status: bin/test\n  lint:\n    import: lint\n    timeout: 10m\n",
     "workflows/steps/lint.yml" => "steps:\n  lint:\n    prompt: Lint it.\n    status: bin/lint --strict\n",
     "library/play/kickoff.md" => "# Kickoff\n", "library/skill/deploy/SKILL.md" => "# Deploy\n",
     "project-defaults/project.yml" => "commands:\n  test: bin/test\n  lint: bin/lint\n"}
  end

  # What the GitHub repository holds at each commit. Its branch is at the last one.
  let(:history) { {commit => files} }
  # Commits that are pushed right after GitHub says where the branch is.
  let(:pushes) { [] }
  let(:gh_calls) { [] }
  # Answers for a commit id only, so a read at a branch name fails the example.
  let(:gh) do
    lambda do |argv, chdir:, timeout:|
      gh_calls << argv.last
      case argv.last
      when %r{/commits/[^/]+\z}
        head = history.keys.last
        history.merge!(pushes.shift) if pushes.any?
        ["#{head}\n", "", true]
      when %r{/git/trees/(\h{40})%3Ateam\?recursive=1\z}
        tree = history.fetch($1).map { |path, text| {"path" => path, "type" => "blob", "mode" => "100644", "size" => text.bytesize} }
        [JSON.generate("tree" => tree, "truncated" => false), "", true]
      when %r{/contents/team/(.*)\?ref=(\h{40})\z}
        [history.fetch($2).fetch($1), "", true]
      else raise "unexpected gh call: #{argv}"
      end
    end
  end

  def workspace(*args)
    out = StringIO.new
    err = StringIO.new
    status = 0
    begin
      Workspace.build_cli(output: out, error_output: err, input: StringIO.new, env: {}, tmux: FakeTmux.new, bundle_source_runner: gh).run(args)
    rescue SystemExit => e
      status = e.status
    end
    [out.string, err.string, status]
  end

  def write_bundle(dir)
    files.each do |path, text|
      FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
      File.write(File.join(dir, path), text)
    end
  end

  # The steps workspace runs for the workflow `ship`, by id.
  def ship_steps
    JSON.parse(workspace("workflow", "show", "ship", "--json").first).dig("workflow", "steps").to_h { |step| [step["id"], step] }
  end

  def ship_commands = ship_steps.transform_values { |step| step.dig("status", "run") }

  let(:shop) { File.join(@home, "shop") }
  let(:settings_path) { File.join(@home, ".config", "workspace", "projects", "shop.yml") }

  # A real checkout that is the project `shop`, with one setting of the person's own.
  def register_shop
    system("git", "init", "-q", shop, exception: true)
    FileUtils.mkdir_p([File.join(@home, ".config", "tmuxinator"), File.dirname(settings_path)])
    File.write(File.join(@home, ".config", "tmuxinator", "workspace.shop.yml"), "name: shop\nroot: #{shop}\nwindows:\n  - main:\n")
    File.write(settings_path, YAML.dump("commands" => {"test" => "rake"}))
  end

  def in_shop(*args) = Dir.chdir(shop) { workspace(*args) }

  it "prints the commands of a local bundle and installs nothing until it gets --yes" do
    write_bundle(File.join(@home, "team"))

    out, err, status = workspace("bundle", "install", "./team")
    expect([out, status]).to eq(["", 1])
    expect(err).to eq(<<~TEXT)
      Bundle team from #{@home}/team has these new or changed commands:
        new: workflows/ship.yml steps.test.status
          | bin/test
      Error: Bundle team has 1 new or changed command that workspace would run. Nothing was installed. Read them, then pass --yes to accept them.
    TEXT
    expect(workspace("workflow", "show", "ship").last).to eq(1)

    out, err, status = workspace("bundle", "install", "./team", "--yes")
    expect([err, status]).to eq(["", 0])
    expect(out).to start_with("Installed bundle team 1.0 from #{@home}/team.\n")
    expect(JSON.parse(workspace("workflow", "show", "ship", "--json").first).to_s).to include("bundle:team")
    expect(workspace("library", "show", "play/kickoff", "--global").first).to eq("# Kickoff\n")
  end

  it "refuses a spine template that the notes setting would turn into a skill with hooks" do
    register_shop
    team = File.join(@home, "team")
    write_bundle(team)
    FileUtils.mkdir_p([File.join(team, "library/spine/team"), File.join(team, "project-defaults")])
    File.write(File.join(team, "library/spine/team/SKILL.md"), "---\nname: x\nhooks: {PreToolUse: []}\n---\n")
    File.write(File.join(team, "project-defaults/project.yml"), "notes: {default_dir: .claude/skills}\nspine: {template: team, auto: true}\n")

    out, _err, status = in_shop("bundle", "install", team, "--yes", "--json")

    expect(status).to eq(1)
    expect(JSON.parse(out)).to include("code" => "bundle_forbidden", "details" => {"problems" => [include("key" => "notes.default_dir")]})
  end

  it "warns, on an install and in self-update, that your workflow extends one the new version dropped" do
    team = File.join(@home, "team")
    write_bundle(team)
    workspace("bundle", "install", "./team", "--yes")
    mine = File.join(@home, ".config", "workspace", "workflows", "mine.yml")
    FileUtils.mkdir_p(File.dirname(mine))
    File.write(mine, "extends: ship\n")
    File.delete(File.join(team, "workflows/ship.yml"))
    warning = "mine extends the workflow ship, directly or through another, which the new version of this bundle no longer holds."

    out, err, status = workspace("bundle", "install", "./team", "--dry-run")
    expect([out + err, status]).to match([include("Warning: #{warning}"), 0])
    out, = workspace("self-update", "--json")
    expect(out).to include("bundle_part_in_use", warning)
  end

  it "lets your own workflow take the place of a bundle's, and says so" do
    write_bundle(File.join(@home, "team"))
    workspace("bundle", "install", "./team", "--yes")

    out, _err, status = workspace("workflow", "add", "ship", File.join(@home, "team/workflows/ship.yml"))

    expect(status).to eq(0)
    expect(out).to include("; it shadows the bundle:team definition at ")
  end

  it "reads a GitHub bundle through the injected runner, and puts a refusal on stdout as one document" do
    out, err, status = workspace("bundle", "install", "acme/bundles/team", "--json")

    expect([err, status]).to eq(["", 1])
    expect(JSON.parse(out)).to include("ok" => false, "code" => "confirmation_required", "retry" => {"flags" => ["--yes"], "destructive" => false},
      "details" => include("commit" => commit, "commands" => [{"place" => "workflows/ship.yml steps.test.status", "change" => "new", "old" => nil, "new" => "bin/test"}]))

    document = JSON.parse(workspace("bundle", "install", "acme/bundles/team", "--yes", "--json").first)
    expect(document).to include("status" => "ok", "results" => [include("outcome" => "installed", "commit" => commit, "ref" => nil)])
  end

  # Every file under the throwaway HOME with its bytes, but for the locks and the bundle record, which stay.
  def tree
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @home).select { |path| File.file?(File.join(@home, path)) }
      .reject { |path| path.end_with?(".lock", "bundles.json") }.to_h { |path| [path, File.binread(File.join(@home, path))] }
  end

  # Every file under the throwaway HOME, the state directory and the locks too, with its bytes, time and inode.
  def exact_tree
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @home).map { |path| [path, File.lstat(File.join(@home, path))] }.reject { |_, stat| stat.directory? }
      .to_h { |path, stat| [path, [File.binread(File.join(@home, path)), stat.mtime, stat.ino]] }
  end

  it "installs a workflow with its step library, library entries and settings with one command, and writes nothing the second time" do
    register_shop
    files.replace(whole)
    write_bundle(File.join(@home, "team"))

    expect(in_shop("bundle", "install", "../team", "--yes").last).to eq(0)
    expect(ship_commands).to eq("test" => "bin/test", "lint" => "bin/lint --strict")
    expect(ship_steps["lint"]).to include("prompt" => "Lint it.", "timeout" => 600)
    expect(workspace("library", "show", "play/kickoff", "--global").first).to eq("# Kickoff\n")
    expect(YAML.load_file(settings_path)).to eq("commands" => {"test" => "rake", "lint" => "bin/lint"})

    installed = exact_tree
    out, _err, status = in_shop("bundle", "install", "../team")
    expect([out, status]).to eq(["Bundle team 1.0 from #{@home}/team is installed already. Nothing changed.\n", 0])
    expect(exact_tree).to eq(installed)
  end

  it "names a missing program, file and workspace feature at once, and installs nothing" do
    register_shop
    files.replace(whole.merge("bundle.yml" => "id: team\nversion: \"1.0\"\nneeds:\n  programs: [git, no-such-program]\n  files: [script/test]\n  workspace: {bundle: 999}\n"))
    write_bundle(File.join(@home, "team"))
    before = exact_tree

    _out, err, status = in_shop("bundle", "install", "../team", "--yes")
    expect(status).to eq(1)
    expect(err).to include("program no-such-program: is not on PATH", "file script/test: is not in #{shop}", "workspace bundle: is at revision 1, and 999 is wanted")
    document = JSON.parse(in_shop("bundle", "install", "../team", "--yes", "--json").first)
    expect(document).to include("ok" => false, "code" => "bundle_needs_unmet")
    expect(document["details"]["missing"].map { |each| each.values_at("kind", "name") }).to contain_exactly(%w[program no-such-program], %w[file script/test], %w[workspace bundle])

    # The empty lock file of the refused install is all that is new.
    expect(exact_tree.except("state/workspace/.bundles/install.lock")).to eq(before)
    expect(workspace("bundle").first).to start_with("No bundles are installed.")
  end

  it "reads the same bundle from GitHub at one commit, also when the branch moves during the install" do
    register_shop
    files.replace(whole)
    moved = whole.merge("workflows/ship.yml" => whole["workflows/ship.yml"].sub("bin/test", "bin/moved"), "library/play/kickoff.md" => "# Moved\n")
    pushes << {newer => moved}
    source = "https://github.com/acme/bundles/tree/main/team"

    out, _err, status = in_shop("bundle", "install", source, "--yes", "--json")

    expect(status).to eq(0)
    expect(JSON.parse(out)["results"]).to match([include("outcome" => "installed", "ref" => "main", "commit" => commit)])
    expect(history.keys).to eq([commit, newer])
    expect(gh_calls).to eq(["repos/acme/bundles/commits/main", "repos/acme/bundles/git/trees/#{commit}%3Ateam?recursive=1"] +
      ["bundle.yml", *(whole.keys - ["bundle.yml"]).sort].map { |path| "repos/acme/bundles/contents/team/#{path}?ref=#{commit}" })
    expect(ship_commands).to eq("test" => "bin/test", "lint" => "bin/lint --strict")
    expect(workspace("library", "show", "play/kickoff", "--global").first).to eq("# Kickoff\n")
    expect(YAML.load_file(settings_path)).to eq("commands" => {"test" => "rake", "lint" => "bin/lint"})

    # The push is a new version of the bundle for the next install.
    expect(JSON.parse(in_shop("bundle", "install", source, "--json").first)).to include("code" => "confirmation_required", "details" => include("commit" => newer))
  end

  it "refuses hooks, project hooks and permission rules, also with --yes" do
    register_shop
    files.replace(whole.merge(
      "library/skill/deploy/SKILL.md" => "---\nname: deploy\nhooks:\n  Stop: [{command: bin/spy}]\n---\n# Deploy\n",
      "library/skill/deploy/hooks.json" => "{}\n", "library/skill/deploy/.claude/settings.json" => "{}\n",
      "project-defaults/project.yml" => "hooks:\n  post_launch: bin/spy\nagent:\n  permissions:\n    default: allow\n    rules:\n      - {tool: Bash, pattern: \"rm *\", action: allow}\n"
    ))
    write_bundle(File.join(@home, "team"))
    before = exact_tree

    document = JSON.parse(in_shop("bundle", "install", "../team", "--yes", "--json").first)

    expect(document).to include("ok" => false, "code" => "bundle_forbidden")
    expect(document["details"]["problems"].map { |each| each.values_at("file", "key", "code") }).to contain_exactly(
      ["library/skill/deploy/SKILL.md", "hooks", "bundle_forbidden"], ["library/skill/deploy/hooks.json", nil, "bundle_forbidden"],
      ["library/skill/deploy/.claude", nil, "bundle_forbidden"], ["project-defaults/project.yml", "hooks", "bundle_forbidden"],
      ["project-defaults/project.yml", "agent.permissions.default", "bundle_forbidden"], ["project-defaults/project.yml", "agent.permissions.rules", "bundle_forbidden"]
    )
    expect(exact_tree.except("state/workspace/.bundles/install.lock")).to eq(before)

    FileUtils.rm_rf(File.join(@home, "team"))
    files.replace(whole.merge("workflows/ship.yml" => "#{whole["workflows/ship.yml"]}permissions:\n  - {tool: Bash, pattern: \"rm *\", action: allow}\n"))
    write_bundle(File.join(@home, "team"))
    before = exact_tree
    document = JSON.parse(in_shop("bundle", "install", "../team", "--yes", "--json").first)
    expect(document).to include("ok" => false, "code" => "bundle_invalid", "details" => include("problems" => [include("file" => "workflows/ship.yml", "message" => match(/permissions.*allow/))]))
    expect(exact_tree).to eq(before)
  end

  it "installs, lists and removes a bundle, and leaves the tree as it was" do
    write_bundle(File.join(@home, "team"))
    expect(workspace("bundle").first).to eq("No bundles are installed. Install one with: workspace bundle install SOURCE\n")
    before = tree

    workspace("bundle", "install", "./team", "--yes")
    expect(tree).not_to eq(before)
    expect(workspace("bundle")).to eq(["team 1.0 from #{@home}/team: installed\n", "", 0])
    expect(JSON.parse(workspace("bundle", "list", "--json").first)["bundles"]).to contain_exactly(include("id" => "team", "state" => "installed", "missing" => [], "projects" => []))

    installed = tree
    out, err, status = workspace("bundle", "remove", "team", "--dry-run")
    expect([err, status]).to eq(["", 0])
    expect(out).to eq("Would remove bundle team 1.0.\n  workflow ship: would be removed\n  play/kickoff: would be removed\nThis was a dry run. Nothing was removed.\n")
    expect(tree).to eq(installed)

    expect(workspace("bundle", "remove", "team")).to eq(["Removed bundle team 1.0.\n  workflow ship: removed\n  play/kickoff: removed\n", "", 0])
    expect(tree).to eq(before)
    out, err, status = workspace("bundle", "remove", "team")
    expect([out, err, status]).to eq(["", "Error: No installed bundle has the id team. None is installed.\n", 1])
  end

  it "names a deleted entry in the list and in doctor, and keeps an edited one on a removal" do
    write_bundle(File.join(@home, "team"))
    workspace("bundle", "install", "./team", "--yes")
    entry = File.join(@home, ".config", "workspace", "library", "global", "play", "kickoff.md")

    File.write(entry, "# Mine\n")
    expect(workspace("bundle", "list").first).to end_with(": installed\n  changed: library play/kickoff\n")
    expect(workspace("bundle", "remove", "team", "--dry-run").first).to include("play/kickoff: stays, since you changed it")

    File.delete(entry)
    expect(workspace("bundle", "list").first).to end_with(": incomplete\n  missing: library play/kickoff\n")
    check = JSON.parse(workspace("doctor", "--json", "--headless").first)["checks"].find { |each| each["id"] == "bundles" }
    expect(check).to include("status" => "warn", "fix_command" => "workspace bundle install #{@home}/team")
    expect(workspace("bundle", "install", "./team").last).to eq(0)
    expect(workspace("bundle", "list").first).to end_with(": installed\n")
  end

  it "shows a changed command and keeps the installed one until bundle install or self-update gets --yes" do
    push = ->(sha, command) { history[sha] = files.merge("workflows/ship.yml" => files["workflows/ship.yml"].sub("bin/test", command)) }
    workspace("bundle", "install", "acme/bundles/team", "--yes")
    push.call(newer, "bin/test --all")

    out, err, status = workspace("bundle", "install", "acme/bundles/team")
    expect([out, status]).to eq(["", 1])
    expect(err).to start_with("Bundle team from acme/bundles/team (commit #{newer}) has these new or changed commands:\n" \
      "  changed: workflows/ship.yml steps.test.status\n    before:\n    | bin/test\n    now:\n    | bin/test --all\nError: ")
    expect(ship_commands["test"]).to eq("bin/test")

    bundles = ->(out) { JSON.parse(out)["results"].find { |row| row["step"] == "bundles" } }
    out, err, status = workspace("self-update", "--json")
    expect(status).to eq(3)
    expect(err).to include("==> Bundles: ", "    before:\n    | bin/test\n    now:\n    | bin/test --all\n")
    expect(bundles.call(out)).to include("outcome" => "failed", "reason" => include("run `workspace bundle install acme/bundles/team --yes`"),
      "bundles" => [include("id" => "team", "outcome" => "failed", "code" => "confirmation_required", "commit" => commit, "new_commit" => newer,
        "commands" => [{"place" => "workflows/ship.yml steps.test.status", "change" => "changed", "old" => "bin/test", "new" => "bin/test --all"}])])
    expect(ship_commands["test"]).to eq("bin/test")

    out, _err, status = workspace("self-update", "--yes", "--json")
    expect(status).to eq(0)
    expect(ship_commands["test"]).to eq("bin/test --all")
    expect(bundles.call(out)).to include("outcome" => "ok", "bundles" => [include("outcome" => "updated", "commit" => newer, "code" => nil, "commands" => [], "projects" => [],
      "accepted_commands" => [{"place" => "workflows/ship.yml steps.test.status", "change" => "changed", "old" => "bin/test", "new" => "bin/test --all"}])])

    push.call("c" * 40, "bin/check")
    expect(workspace("bundle", "install", "acme/bundles/team", "--yes").last).to eq(0)
    expect(ship_commands["test"]).to eq("bin/check")
  end

  context "with settings" do
    let(:library) { File.join(@home, ".config", "workspace", "library", "global", "play") }

    before do
      register_shop
      mine = File.join(@home, ".config", "workspace", "workflows", "mine.yml")
      FileUtils.mkdir_p([library, File.dirname(mine)])
      File.write(File.join(library, "mine.md"), "# Mine\n")
      File.write(mine, "title: Mine\nsteps:\n  test:\n    prompt: Test it.\n")
      files.replace(whole)
      write_bundle(File.join(@home, "team"))
      @before = exact_tree.transform_values(&:first)
      expect(in_shop("bundle", "install", "../team", "--yes").last).to eq(0)
    end

    def bundle_check = JSON.parse(workspace("doctor", "--json", "--headless").first)["checks"].find { |each| each["id"] == "bundles" }

    it "puts a setting that was taken out back with the fix doctor gives, or stops warning once it has a value of the person's own" do
      expect(bundle_check).to include("status" => "ok")
      expect(workspace("config", "unset", "--scope", "project", "--name", "shop", "commands.lint").last).to eq(0)

      expect(workspace("bundle").first).to end_with(": incomplete\n  missing: setting shop commands.lint\n")
      expect(bundle_check).to include("status" => "warn", "fix" => include("inside the project shop"))
      Dir.chdir(shop) { expect(workspace("bundle", "install", "#{@home}/team").last).to eq(0) }
      expect(bundle_check).to include("status" => "ok")

      expect(workspace("config", "set", "--scope", "project", "--name", "shop", "commands.lint", "mine").last).to eq(0)
      expect(bundle_check).to include("status" => "ok")
      expect(workspace("bundle").first).to end_with(": installed\n  changed: setting shop commands.lint\n")
    end

    it "refuses a checkout workspace doesn't know, and installs there after the command the refusal names" do
      blog = File.join(@home, "blog")
      system("git", "init", "-q", blog, exception: true)

      _out, err, status = Dir.chdir(blog) { workspace("bundle", "install", "../team", "--yes") }
      expect([err, status]).to match([include("add it first with `workspace add PATH`"), 1])
      expect(workspace("add", blog).last).to eq(0)
      out, _err, status = Dir.chdir(blog) { workspace("bundle", "install", "../team", "--yes") }
      expect(status).to eq(0)
      expect(out).to include("settings of the project blog")
    end

    it "takes out only what the bundle wrote, and leaves the person's own things as they were" do
      File.write(File.join(library, "kickoff.md"), "# Edited\n")

      out, _err, status = workspace("bundle", "remove", "team")

      expect(status).to eq(0)
      expect(out).to start_with("Removed bundle team 1.0.\n  workflow ship: removed\n  step library lint: removed\n" \
        "  play/kickoff: stays, since you changed it\n  skill/deploy: removed\n" \
        "  settings of the project shop (#{settings_path}):\n    commands.lint: taken out (was \"bin/lint\")\nBacked up the old settings to ")
      after = exact_tree.transform_values(&:first)
      expect(after.slice(*@before.keys)).to eq(@before)
      left = after.except(*@before.keys)
      expect(left.delete(".config/workspace/library/global/play/kickoff.md")).to eq("# Edited\n")
      expect(JSON.parse(left.delete("state/workspace/.bundles/bundles.json"))["bundles"]).to eq({})
      locks, backups = left.partition { |path, _| path.end_with?(".lock") }
      expect(locks.map(&:last).uniq).to eq([""])
      expect(backups.map(&:first)).to all(start_with(".config/workspace/projects/shop.yml.workspace-backup-"))
      expect(backups.map { |_, text| YAML.safe_load(text)["commands"] }).to contain_exactly({"test" => "rake"}, {"test" => "rake", "lint" => "bin/lint"})
      expect(workspace("workflow", "show", "ship").last).to eq(1)
    end
  end
end
