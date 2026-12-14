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
  let(:files) do
    {"bundle.yml" => "id: team\nversion: \"1.0\"\n", "library/play/kickoff.md" => "# Kickoff\n",
     "workflows/ship.yml" => "title: Ship\nsteps:\n  test:\n    prompt: Test it.\n    status: bin/test\n"}
  end
  let(:gh) do
    lambda do |argv, chdir:, timeout:|
      next ["#{commit}\n", "", true] if argv.last.include?("/commits/")
      if argv.last.include?("/git/trees/")
        tree = files.map { |path, text| {"path" => path, "type" => "blob", "mode" => "100644", "size" => text.bytesize} }
        next [JSON.generate("tree" => tree, "truncated" => false), "", true]
      end
      [files.fetch(argv.last[%r{/contents/team/(.*)\?ref=#{commit}\z}, 1]), "", true]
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

  it "reads a GitHub bundle through the injected runner, and puts a refusal on stdout as one document" do
    out, err, status = workspace("bundle", "install", "acme/bundles/team", "--json")

    expect([err, status]).to eq(["", 1])
    expect(JSON.parse(out)).to include("ok" => false, "code" => "confirmation_required", "retry" => {"flags" => ["--yes"], "destructive" => false},
      "details" => include("commit" => commit, "commands" => [{"place" => "workflows/ship.yml steps.test.status", "change" => "new", "old" => nil, "new" => "bin/test"}]))

    document = JSON.parse(workspace("bundle", "install", "acme/bundles/team", "--yes", "--json").first)
    expect(document).to include("status" => "ok", "results" => [include("outcome" => "installed", "commit" => commit, "ref" => nil)])
  end

  # Every file under the throwaway HOME with its bytes, but for the locks, the event log and the bundle record, which stay.
  def tree
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @home).select { |path| File.file?(File.join(@home, path)) }
      .reject { |path| path.end_with?(".lock", "bundles.json") }.to_h { |path| [path, File.binread(File.join(@home, path))] }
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

  it "brings a bundle up to date with self-update, which needs --yes for a changed command" do
    workspace("bundle", "install", "acme/bundles/team", "--yes")
    files["workflows/ship.yml"] = files["workflows/ship.yml"].sub("bin/test", "bin/test --all")
    bundles = ->(out) { JSON.parse(out)["results"].find { |row| row["step"] == "bundles" } }

    out, err, status = workspace("self-update", "--json")
    expect(status).to eq(3)
    expect(err).to include("==> Bundles: ", "    | bin/test --all\n")
    expect(bundles.call(out)).to include("outcome" => "failed", "reason" => include("run `workspace bundle install acme/bundles/team --yes`"),
      "bundles" => [include("id" => "team", "outcome" => "failed", "code" => "confirmation_required", "commit" => commit, "new_commit" => commit,
        "commands" => [{"place" => "workflows/ship.yml steps.test.status", "change" => "changed", "old" => "bin/test", "new" => "bin/test --all"}])])

    out, _err, status = workspace("self-update", "--yes", "--json")
    expect(status).to eq(0)
    expect(bundles.call(out)).to include("outcome" => "ok", "bundles" => [include("outcome" => "updated", "code" => nil, "commands" => [], "projects" => [],
      "accepted_commands" => [{"place" => "workflows/ship.yml steps.test.status", "change" => "changed", "old" => "bin/test", "new" => "bin/test --all"}])])
  end

  context "with settings" do
    let(:shop) { File.join(@home, "shop") }
    let(:settings_path) { File.join(@home, ".config", "workspace", "projects", "shop.yml") }

    before do
      system("git", "init", "-q", shop, exception: true)
      FileUtils.mkdir_p([File.join(@home, ".config", "tmuxinator"), File.dirname(settings_path)])
      File.write(File.join(@home, ".config", "tmuxinator", "workspace.shop.yml"), "name: shop\nroot: #{shop}\nwindows:\n  - main:\n")
      File.write(settings_path, "commands:\n  test: rake\n")
      files.replace("bundle.yml" => "id: team\nversion: \"1.0\"\n", "project-defaults/project.yml" => "commands:\n  test: bin/test\n  lint: bin/lint\n")
      write_bundle(File.join(@home, "team"))
      Dir.chdir(shop) { expect(workspace("bundle", "install", "../team", "--yes").last).to eq(0) }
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

    it "takes out only the settings the bundle wrote" do
      out, _err, status = workspace("bundle", "remove", "team")

      expect(status).to eq(0)
      expect(out).to start_with("Removed bundle team 1.0.\n  settings of the project shop (#{settings_path}):\n    commands.lint: taken out (was \"bin/lint\")\nBacked up the old settings to ")
      expect(YAML.load_file(settings_path)).to eq("commands" => {"test" => "rake"})
    end
  end
end
