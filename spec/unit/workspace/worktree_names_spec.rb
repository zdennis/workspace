require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe Workspace::WorktreeNames do
  let(:base) { File.realpath(Dir.mktmpdir("ws-names", "/tmp")) }
  let(:repo) { mkdir("src/app") }
  let(:worktrees) { {} }
  let(:git) do
    instance_double(Workspace::Git).tap do |double|
      allow(double).to receive(:sanitize_for_filesystem) { |name| name.tr(":", "-") }
      allow(double).to receive(:list_worktrees) { |repo:, strict:| worktrees.fetch(repo, [repo]) }
    end
  end
  let(:projects) { [project] }
  let(:catalog) { instance_double(Workspace::ProjectCatalog, all: projects) }
  let(:names) { described_class.new(catalog: catalog, git: git) }

  after do
    FileUtils.chmod_R(0o700, base)
    FileUtils.remove_entry(base)
  end

  def mkdir(path) = File.join(base, path).tap { |dir| FileUtils.mkdir_p(dir) }

  def project(name: "app", path: repo, id: File.join(path, ".git"), vcs: "git", members: [member(name, path)])
    Workspace::ProjectCatalog::Project.new(name: name, id: id, path: path, vcs: vcs, members: members)
  end

  def member(workspace, path, kind: "main")
    Workspace::ProjectCatalog::Member.new(workspace: workspace, path: path, kind: kind, configured: true, exists: File.directory?(path))
  end

  def stale_sibling = project(name: "app-gone", path: File.join(repo, ".worktrees/gone"), vcs: "unknown")

  def lock(path) = File.chmod(0o000, path)

  def stub_stat_error(path, error)
    allow(File).to receive(:stat).and_call_original
    allow(File).to receive(:stat).with(path).and_raise(error)
  end

  describe "the names of a directory" do
    it "finds one by the name `start` writes" do
      dir = mkdir("src/app/.worktrees/feat:a")

      expect(names.lookup("app.worktree-feat-a")).to have_attributes(present: [dir], missing: [], unread: nil)
    end

    it "finds one by the name `add` writes inside .worktrees" do
      dir = mkdir("src/app/.worktrees/feat")
      projects.replace([project(name: "renamed")])

      expect(names.lookup("app-feat").present).to eq([dir])
      expect(names.lookup("renamed-feat").present).to eq([dir])
    end

    it "finds an adopted worktree elsewhere by its bare directory name" do
      dir = mkdir("elsewhere/feat")
      worktrees[repo] = [repo, dir]

      expect(names.lookup("feat").present).to eq([dir])
      expect(names.lookup("app.worktree-feat").present).to eq([dir])
      expect(names.lookup("app-feat").present).to eq([])
    end

    it "finds one by what its marker file says" do
      dir = mkdir("elsewhere/moved")
      worktrees[repo] = [repo, dir]
      File.write(File.join(dir, ".workspace-project"), "app.worktree-before\n")

      expect(names.lookup("app.worktree-before").present).to eq([dir])
    end

    it "uses the project part of each member's name" do
      dir = mkdir("src/app/.worktrees/feat")
      projects.replace([project(members: [member("link.worktree-x", mkdir("src/app/.worktrees/x"), kind: "worktree")])])

      expect(names.lookup("link-feat").present).to eq([dir])
      expect(names.lookup("link.worktree-feat").present).to eq([dir])
    end

    it "finds the main checkout" do
      expect(names.lookup("app").present).to eq([repo])
    end

    it "ignores case" do
      dir = mkdir("src/app/.worktrees/Feat")

      expect(names.lookup("APP.worktree-feat").present).to eq([dir])
      expect(names.lookup("App-FEAT").present).to eq([dir])
    end

    it "answers nothing for a name no directory has" do
      mkdir("src/app/.worktrees/feat")

      expect(names.lookup("other")).to have_attributes(present: [], missing: [], unread: nil)
      expect(names.lookup("app.worktree-other")).to have_attributes(present: [], missing: [], unread: nil)
    end
  end

  describe "which directories are known" do
    it "gives a listed directory that is gone as missing" do
      gone = File.join(base, "elsewhere/gone")
      worktrees[repo] = [repo, gone]

      expect(names.lookup("gone")).to have_attributes(present: [], missing: [gone], unread: nil)
    end

    it "counts a directory reached by two paths once, under the names of both" do
      real = mkdir("volume/trees/feat")
      File.symlink(File.dirname(real), File.join(repo, ".worktrees"))
      worktrees[repo] = [repo, real]

      expect(names.lookup("app.worktree-feat").present).to eq([real])
      expect(names.lookup("feat").present).to eq([real])
      expect(names.lookup("app-feat").present).to eq([real])
    end

    it "leaves out a plain file inside .worktrees" do
      File.write(File.join(mkdir("src/app/.worktrees"), "notes"), "")

      expect(names.lookup("app-notes")).to have_attributes(present: [], missing: [], unread: nil)
    end

    it "keeps two projects with the same name apart and answers both" do
      first = mkdir("src/app/.worktrees/feat")
      second = mkdir("old/app/.worktrees/feat")
      projects.replace([project, project(path: File.join(base, "old/app"))])

      expect(names.lookup("app.worktree-feat").present).to contain_exactly(first, second)
    end

    it "finds the worktrees of a project that isn't in git or is broken" do
      dir = mkdir("src/app/.worktrees/feat")

      %w[none broken].each do |vcs|
        projects.replace([project(vcs: vcs)])
        expect(described_class.new(catalog: catalog, git: git).lookup("app-feat").present).to eq([dir])
      end
    end

    it "finds a sibling of a gone worktree whose main checkout has no config" do
      sibling = mkdir("src/app/.worktrees/here")
      gone = File.join(repo, ".worktrees/gone")
      projects.replace([project(name: "app-gone", path: gone, vcs: "unknown")])

      expect(names.lookup("app-here").present).to eq([sibling])
    end

    it "names a sibling after the checkout around it when only a stale config names the repository" do
      sibling = mkdir("src/app/.worktrees/here")
      projects.replace([stale_sibling])

      expect(names.lookup("app.worktree-here").present).to eq([sibling])
    end

    it "names a worktree after the linked worktree of a bare repository it was started from" do
      bare, trunk, other = mkdir("src/app/.bare"), mkdir("src/app/trunk"), mkdir("src/app/elsewhere")
      listed, lost = mkdir("src/app/trunk/.worktrees/listed"), mkdir("src/app/trunk/.worktrees/lost")
      projects.replace([project(name: ".bare", path: bare, id: bare, members: [member("other", other, kind: "worktree")])])
      worktrees[bare] = [trunk, other, listed]

      expect(names.lookup("trunk.worktree-listed").present).to eq([listed])
      expect(names.lookup("trunk.worktree-lost").present).to eq([lost])
    end

    it "ignores an empty project path" do
      projects.replace([project(name: "lost", path: "", vcs: "unknown")])

      expect(names.lookup(File.basename(Dir.pwd))).to have_attributes(present: [], missing: [], unread: nil)
      expect(names.lookup("lost").unread).to include("lost")
    end
  end

  describe "a failed read" do
    it "reaches every plain name and the project's own when a worktree list fails" do
      allow(git).to receive(:list_worktrees).and_raise(Workspace::Error, "git says no")

      expect(names.lookup("anything").unread).to include(repo, "git says no")
      expect(names.lookup("App.worktree-x").unread).to include("git says no")
      expect(names.lookup("other.worktree-x").unread).to be_nil
    end

    it "treats git that can't be run as a failed list" do
      allow(git).to receive(:list_worktrees).and_raise(Errno::ENOENT, "git")

      expect(names.lookup("anything").unread).to include(repo)
    end

    it "still finds what is in .worktrees when the list fails" do
      dir = mkdir("src/app/.worktrees/feat")
      allow(git).to receive(:list_worktrees).and_raise(Workspace::Error, "git says no")

      expect(names.lookup("app-feat").present).to eq([dir])
    end

    it "reaches the same names when a git project's .worktrees can't be listed" do
      lock(mkdir("src/app/.worktrees"))

      expect(names.lookup("anything").unread).to include(".worktrees", "Permission denied")
      expect(names.lookup("app.worktree-x").unread).to include(".worktrees")
      expect(names.lookup("other.worktree-x").unread).to be_nil
    end

    it "reaches the same names when .worktrees is a dangling link" do
      File.symlink(File.join(base, "unmounted"), File.join(repo, ".worktrees"))

      expect(names.lookup("anything").unread).to include(".worktrees")
      expect(names.lookup("app.worktree-x").unread).to include(".worktrees")
      expect(names.lookup("other.worktree-x").unread).to be_nil
    end

    it "reaches the same names when a marker file can't be read" do
      dir = mkdir("src/app/.worktrees/feat")
      marker = File.join(dir, ".workspace-project")
      File.write(marker, "secret")
      lock(marker)

      expect(names.lookup("anything").unread).to include(marker)
      expect(names.lookup("app.worktree-x").unread).to include(marker)
      expect(names.lookup("other.worktree-x").unread).to be_nil
      expect(names.lookup("app-feat").present).to eq([dir])
    end

    %w[broken unknown].each do |vcs|
      it "reaches only the names that carry the project's when the project is #{vcs}" do
        path = (vcs == "broken") ? repo : File.join(base, "src/gone")
        projects.replace([project(path: path, vcs: vcs)])

        ["app", "App-x", "app.worktree-x"].each { |name| expect(names.lookup(name).unread).to include("app") }
        %w[apple other other.worktree-x app-x.worktree-y].each { |name| expect(names.lookup(name).unread).to be_nil }
      end
    end

    it "reaches only a directory's own names when the directory can't be read" do
      dir = mkdir("src/app/.worktrees/feat")
      stub_stat_error(dir, Errno::EACCES)

      expect(names.lookup("app-feat")).to have_attributes(present: [], missing: [], unread: include(dir))
      expect(names.lookup("app.worktree-feat").unread).to include(dir)
      expect(names.lookup("app-other").unread).to be_nil
      expect(names.lookup("feat").unread).to be_nil
    end

    it "doesn't take a worktree that is a dangling link for a missing one" do
      link = File.join(mkdir("src/app/.worktrees"), "feat")
      File.symlink(File.join(base, "unmounted"), link)

      expect(names.lookup("app-feat")).to have_attributes(present: [], missing: [], unread: include(link))
      expect(names.lookup("app-other").unread).to be_nil
    end

    it "reaches what a broken project does when a root that looks outside git can't be searched" do
      projects.replace([project(vcs: "none")])
      lock(repo)

      ["app", "app-x", "app.worktree-x"].each { |name| expect(names.lookup(name).unread).to include(".worktrees") }
      expect(names.lookup("other").unread).to be_nil
    end

    it "sees a member's own .worktrees that can't be searched inside another repository" do
      inner = mkdir("src/app/inner")
      projects.replace([project(members: [member("app", repo), member("inner", inner)])])
      lock(inner)

      expect(names.lookup("inner-x").unread).to include(inner)
      expect(names.lookup("other.worktree-x").unread).to be_nil
    end

    it "reaches the names of the checkout around a stale config when its .worktrees can't be read" do
      mkdir("src/app/.worktrees/here")
      projects.replace([stale_sibling])
      lock(File.join(repo, ".worktrees"))

      %w[app.worktree-here app-here].each { |name| expect(names.lookup(name).unread).not_to be_nil }
      expect(names.lookup("other").unread).to be_nil
    end

    it "reaches the names of the checkout around a stale config when a sibling's marker can't be read" do
      marker = File.join(mkdir("src/app/.worktrees/here"), ".workspace-project")
      File.write(marker, "secret")
      lock(marker)
      projects.replace([stale_sibling])

      expect(names.lookup("app.worktree-before").unread).not_to be_nil
      expect(names.lookup("other").unread).to be_nil
    end

    it "reaches the names of a repository no other config names when a worktree of it is stale" do
      projects.replace([stale_sibling])

      expect(names.lookup("app.worktree-adopted").unread).to include("app-gone")
    end

    it "lets a stale config reach only its own names when its repository is read as a project" do
      projects.replace([project, stale_sibling])

      expect(names.lookup("app-gone").unread).to include("app-gone")
      %w[app-other app.worktree-other].each { |name| expect(names.lookup(name).unread).to be_nil }
    end

    it "reaches every name when the worktrees of a bare repository can't be listed" do
      bare = mkdir("src/app/.bare")
      projects.replace([project(name: ".bare", path: bare, id: bare, members: [])])
      allow(git).to receive(:list_worktrees).and_raise(Workspace::Error, "git says no")

      expect(names.lookup("trunk.worktree-y").unread).to include("git says no")
    end

    it "reaches nothing for a project outside git that reads well" do
      projects.replace([project(vcs: "none")])

      expect(names.lookup("app-x").unread).to be_nil
      expect(git).not_to have_received(:list_worktrees)
    end

    it "reaches every name when the projects can't be read" do
      allow(catalog).to receive(:all).and_raise(Errno::EACCES.new("/configs/workspace.x.yml", "rb_sysopen"))

      expect(names.lookup("other.worktree-x")).to have_attributes(present: [], missing: [], unread: include("Permission denied", "/configs/workspace.x.yml"))
    end
  end

  it "answers a frozen value" do
    result = names.lookup("app")

    expect([result, result.present, result.missing]).to all(be_frozen)
  end

  it "lists each project once, strictly, however many names are looked up" do
    other = mkdir("src/other")
    projects.replace([project, project(name: "other", path: other)])

    %w[a b app other].each { |name| names.lookup(name) }

    expect(catalog).to have_received(:all).once
    expect(git).to have_received(:list_worktrees).with(repo: repo, strict: true).once
    expect(git).to have_received(:list_worktrees).with(repo: other, strict: true).once
  end

  it "writes nothing" do
    mkdir("src/app/.worktrees/feat")
    before = Dir.glob("#{base}/**/*", File::FNM_DOTMATCH).sort

    names.lookup("app-feat")

    expect(Dir.glob("#{base}/**/*", File::FNM_DOTMATCH).sort).to eq(before)
  end
end
