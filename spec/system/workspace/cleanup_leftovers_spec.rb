require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

# `bin/workspace cleanup --leftovers` in a throwaway home over a real repository. `sandbox` is laid over
# the environment of every process started here, so none of them sees the person's home, tmux server, config
# or, when the suite runs in a git hook, repository.
RSpec.describe "workspace cleanup --leftovers (bin/workspace in a throwaway HOME)" do
  let(:base) { File.realpath(Dir.mktmpdir("ws-left", "/tmp")) }
  let(:home) { File.join(base, "home") }
  let(:repo) { File.join(base, "src/app") }
  let(:state_dir) { File.join(home, "state/workspace") }
  let(:sandbox) do
    {"HOME" => home, "XDG_STATE_HOME" => File.join(home, "state"), "XDG_CONFIG_HOME" => File.join(home, ".config"),
     "XDG_DATA_HOME" => File.join(home, "data"), "XDG_CACHE_HOME" => File.join(home, "cache"),
     "CLAUDE_CONFIG_DIR" => File.join(home, ".claude"), "CODEX_HOME" => File.join(home, ".codex"),
     "TMUX_TMPDIR" => File.join(base, "tmux"), "TMPDIR" => File.join(base, "tmp"), "TMUX" => nil, "TMUX_PANE" => nil,
     "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil, "GIT_COMMON_DIR" => nil,
     "WORKSPACE_DEBUG" => nil, "CI" => "true"}
  end

  before do
    FileUtils.mkdir_p([home, repo, sandbox["TMUX_TMPDIR"], sandbox["TMPDIR"]])
    settings = QuietGit::SETTINGS.merge("user.name" => "Spec", "user.email" => "spec@example.com")
    settings.each { |key, value| run("git", "config", "--file", File.join(home, ".gitconfig"), key, value) }
    git("init", "-q")
    git("commit", "-q", "--allow-empty", "-m", "first")
    add(repo)
  end

  after { FileUtils.remove_entry(base) }

  def run(*command)
    out, err, status = Open3.capture3(sandbox, *command, chdir: base)
    raise "#{command.join(" ")}: #{err}#{out}" unless status.success?
    out
  end

  def git(*args) = run("git", "-C", repo, *args)

  def workspace(*args)
    out, err, status = Open3.capture3(sandbox, RbConfig.ruby, File.join(PROJECT_ROOT, "bin/workspace"), *args, chdir: base)
    [out, err, status.exitstatus]
  end

  def json(*args)
    out, err, code = workspace(*args, "--json")
    [JSON.parse(out), code]
  rescue JSON::ParserError
    raise "workspace #{args.join(" ")} printed no JSON: #{err}#{out}"
  end

  # @return [Array<String>] the names the real `workspace add` gave the directories
  def add(*dirs)
    document, code = json("add", *dirs)
    expect(code).to eq(0)
    document["results"].map { |row| row["workspace"] }
  end

  def worktree(path)
    File.join(base, path).tap { |dir| git("worktree", "add", "-q", "-b", File.basename(dir), dir) }
  end

  def config_path(name) = File.join(home, ".config/tmuxinator/workspace.#{name}.yml")

  def inbox(name) = Workspace::InboxStore.new(path: File.join(state_dir, ".inbox/workspace/#{name}.json"), scope: "workspace:#{name}")

  def asks(name) = Workspace::AskStore.new(path: File.join(state_dir, name, "asks.json"))

  def queue(name)
    Workspace::WorkQueueStore.new(path: File.join(state_dir, name, "work-queue.json"), workspace: name,
      history: Workspace::WorkQueueHistory.new(path: File.join(state_dir, name, "work-queue-history.jsonl")))
  end

  def open_inbox(name) = inbox(name).add({"type" => "todo", "title" => "look", "scope" => {"kind" => "workspace", "key" => name, "name" => name}})

  def open_queue(name) = queue(name).add(kind: "workflow", spec: {"workflow" => "rpiv"})

  # The question names no worktree, so it doesn't tell where the workspace was.
  def open_all(name)
    open_inbox(name)
    open_queue(name)
    asks(name).add(question: "which?", default: "a")
  end

  def open_counts(name)
    [asks(name).peek.count { |ask| ask["status"] == "open" }, inbox(name).peek.count { |item| item["state"] == "open" }, queue(name).peek["items"].size]
  end

  # Every directory and file under +paths+, with its time and content.
  def tree(*paths)
    paths.flat_map { |path| [path, *Dir.glob("#{path}/**/*", File::FNM_DOTMATCH)] }.sort.uniq
      .to_h { |path| [path, [File.lstat(path).mtime, (File.binread(path) if File.file?(path))]] }
  end

  def outcomes(document) = document["results"].to_h { |row| [row["workspace"], row["outcome"]] }

  it "leaves a stopped workspace and those with only a worktree directory as they were, and closes them once those are gone" do
    stopped_dir = File.join(base, "src/stopped")
    run("git", "init", "-q", stopped_dir)
    expect(add(stopped_dir)).to eq(["stopped"])
    inside = worktree("src/app/.worktrees/fix")
    adopted = worktree("elsewhere/adopted")
    existing = ["stopped", "app.worktree-fix", "adopted"]
    [*existing, "app.worktree-old"].each { |name| open_all(name) }
    files = existing.flat_map { |name| [File.join(state_dir, name), File.join(state_dir, ".inbox/workspace/#{name}.json")] }
    files.push(File.join(home, ".config"), inside, adopted, stopped_dir)
    before = tree(*files)

    document, code = json("cleanup", "--leftovers", "--force")

    expect(code).to eq(0)
    expect(outcomes(document)).to eq("app.worktree-old" => "closed")
    expect(document["kept"]).to eq(3)
    expect(open_counts("app.worktree-old")).to eq([0, 0, 0])
    expect(tree(*files)).to eq(before)

    File.delete(config_path("stopped"))
    FileUtils.rm_r(stopped_dir)
    [inside, adopted].each { |dir| git("worktree", "remove", dir) }
    document, = json("cleanup", "--leftovers", "--force")

    expect(outcomes(document)).to eq(existing.to_h { |name| [name, "closed"] })
    expect(existing.map { |name| open_counts(name) }).to all(eq([0, 0, 0]))
  end

  it "finds the directory of names `workspace add` gave that don't say which project they are of" do
    dirs = ["src/app/.worktrees/noted", "elsewhere/noted2", "src/app/.worktrees/queued", "elsewhere/queued2"].map { |path| worktree(path) }
    names = add(*dirs)
    expect(names).to eq(%w[app-noted noted2 app-queued queued2])
    names.each { |name| FileUtils.rm([config_path(name), File.join(home, ".config/workspace/projects/#{name}.yml")]) }
    records = Dir.glob(File.join(home, ".workspace-{state.json,events.jsonl}")).map { |path| File.read(path) }.join
    expect(names.select { |name| records.include?(name) }).to be_empty
    names.first(2).each { |name| open_inbox(name) }
    names.last(2).each { |name| open_queue(name) }
    before = tree(home, repo, *dirs)

    document, code = json("cleanup", "--leftovers", "--force")

    expect([code, document["results"], document["kept"]]).to eq([0, [], 4])
    expect(tree(home, repo, *dirs)).to eq(before)

    # Forced, as `add` may have written an agent's settings file into them.
    dirs.each { |dir| git("worktree", "remove", "--force", dir) }
    document, code = json("cleanup", "--leftovers", "--force")

    expect(code).to eq(0)
    expect(document["results"].to_h { |row| [row["workspace"], row.values_at("outcome", "inbox_resolved", "queue_cancelled")] })
      .to eq("app-noted" => ["closed", 1, 0], "noted2" => ["closed", 1, 0], "app-queued" => ["closed", 0, 1], "queued2" => ["closed", 0, 1])
    expect(names.map { |name| open_counts(name) }).to all(eq([0, 0, 0]))
  end

  it "changes nothing with --dry-run, nor with --no-input and no --force" do
    open_all("app.worktree-old")
    Dir.glob("#{home}/**/*.lock", File::FNM_DOTMATCH).each { |path| File.delete(path) }
    before = tree(home)

    document, code = json("cleanup", "--leftovers", "--dry-run")

    expect([code, document["status"], outcomes(document)]).to eq([0, "dry_run", {"app.worktree-old" => "would_close"}])
    expect(tree(home)).to eq(before)

    document, code = json("cleanup", "--leftovers", "--dry-run", "--no-input")

    expect([code, document["status"]]).to eq([0, "dry_run"])
    expect(tree(home)).to eq(before)

    document, code = json("cleanup", "--leftovers", "--no-input")

    expect(code).to eq(1)
    expect(document).to include("ok" => false, "code" => "confirmation_required")
    expect(tree(home)).to eq(before)

    document, = json("cleanup", "--leftovers", "--force")
    expect(outcomes(document)).to eq("app.worktree-old" => "closed")
    expect(open_counts("app.worktree-old")).to eq([0, 0, 0])
  end

  it "keeps a workspace whose directory exists when run from a git alias or hook of another repository's worktree" do
    name, = add(worktree("elsewhere/kept"))
    FileUtils.rm([config_path(name), File.join(home, ".config/workspace/projects/#{name}.yml")])
    open_inbox(name)
    other = File.join(base, "other")
    run("git", "init", "-q", other)
    run("git", "-C", other, "commit", "-q", "--allow-empty", "-m", "first")
    run("git", "-C", other, "worktree", "add", "-q", File.join(base, "other-linked"))
    sandbox["GIT_DIR"] = File.join(other, ".git/worktrees/other-linked")

    document, code = json("cleanup", "--leftovers", "--force")

    expect([code, document["kept"], document["results"]]).to eq([0, 1, []])
    expect(inbox(name).peek.map { |item| item["state"] }).to eq(["open"])
  end
end
