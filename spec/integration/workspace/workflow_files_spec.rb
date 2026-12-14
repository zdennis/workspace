require "spec_helper"
require "tmpdir"
require "digest"

RSpec.describe Workspace::WorkflowFiles do
  let(:dir) { Dir.mktmpdir }
  let(:global_dir) { File.join(dir, "home", ".config", "workspace", "workflows") }
  let(:config) { instance_double(Workspace::Config, workflows_dir: global_dir, builtin_workflows_dir: File.join(dir, "builtin")) }
  let(:catalog) { Workspace::WorkflowCatalog.new(config: config) }
  let(:target) { File.join(global_dir, "flow.yml") }
  let(:lock_path) { File.join(global_dir, ".flow.yml.lock") }
  let(:text) { "title: Flow\nsteps:\n  plan:\n    prompt: Plan.\n" }
  subject(:files) { described_class.new(config: config, catalog: catalog) }

  after { FileUtils.remove_entry(dir) }

  # Waits, a bounded time, for +thread+ to be blocked (on the lock); fails rather than hangs.
  def wait_until_blocked(thread)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until thread.status == "sleep"
      raise "the thread finished without blocking" unless thread.alive?
      raise "the thread never blocked" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      Thread.pass
    end
  end

  def joined(thread)
    thread.join(5) || raise("the thread did not finish")
  end

  def strays
    Dir.children(global_dir) - ["flow.yml", ".flow.yml.lock"]
  end

  describe "#update" do
    let(:old_text) { "title: Old\nsteps:\n  plan:\n    prompt: Old.\n" }
    let(:old_sha) { Digest::SHA256.hexdigest(old_text) }

    before do
      FileUtils.mkdir_p(global_dir)
      File.write(target, old_text)
    end

    it "replaces the file when the sha256 matches, answering the new sha256" do
      expect(files.update("flow", text, if_sha256: old_sha)).to eq("path" => target, "sha256" => Digest::SHA256.hexdigest(text))
      expect(File.binread(target)).to eq(text)
      expect(strays).to eq([])
    end

    it "keeps the mode a written file gets" do
      previous = File.umask(0o022)
      begin
        files.update("flow", text, if_sha256: old_sha)
      ensure
        File.umask(previous)
      end

      expect(File.stat(target).mode & 0o777).to eq(0o644)
    end

    it "writes nothing under dry_run" do
      expect(files.update("flow", text, if_sha256: old_sha, dry_run: true)).to eq("path" => target, "sha256" => Digest::SHA256.hexdigest(text))
      expect(File.binread(target)).to eq(old_text)
      expect { files.update("flow", text, if_sha256: "0" * 64, dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("stale_workflow") }
    end

    it "refuses stale_workflow for another sha, naming the current one and leaving the bytes" do
      before = File.binread(target)

      expect { files.update("flow", text, if_sha256: "0" * 64) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("stale_workflow")
        expect(e.message).to include("changed").and include("Nothing was changed")
        expect(e.details).to eq("workflow" => "flow", "path" => target, "sha256" => old_sha)
      }
      expect(File.binread(target)).to eq(before)
      expect(strays).to eq([])
    end

    it "takes an uppercase sha256" do
      expect(files.update("flow", text, if_sha256: old_sha.upcase)["sha256"]).to eq(Digest::SHA256.hexdigest(text))
    end

    it "ignores whitespace around the sha256" do
      expect(files.update("flow", text, if_sha256: " #{old_sha}\n")["sha256"]).to eq(Digest::SHA256.hexdigest(text))
    end

    it "replaces a file that is not valid YAML or UTF-8, hashing its raw bytes" do
      bytes = (+"title: \xFF\xFE: [").b
      File.binwrite(target, bytes)

      files.update("flow", text, if_sha256: Digest::SHA256.hexdigest(bytes))

      expect(File.binread(target)).to eq(text)
    end

    it "refuses builtin_workflow when only a preset has the id, leaving it alone" do
      FileUtils.mkdir_p(File.join(dir, "builtin"))
      preset = File.join(dir, "builtin", "rpiv.yml")
      File.write(preset, old_text)

      expect { files.update("rpiv", text, if_sha256: old_sha) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("builtin_workflow")
        expect(e.details).to eq("workflow" => "rpiv")
      }
      expect(File.binread(preset)).to eq(old_text)
      expect(File.exist?(File.join(global_dir, "rpiv.yml"))).to be(false)
    end

    it "refuses unknown_workflow when nothing has the id" do
      expect { files.update("nope", text, if_sha256: old_sha) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workflow") }
      expect(File.exist?(File.join(global_dir, "nope.yml"))).to be(false)
    end

    it "says a directory at the path is removed by hand, not by workflow remove" do
      File.delete(target)
      Dir.mkdir(target)

      expect { files.update("flow", text, if_sha256: old_sha) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("stale_workflow")
        expect(e.message).to include("is a directory").and include("Remove it by hand")
        expect(e.message).not_to include("workflow remove")
      }
    end

    it "counts a link to a file that is gone as there but stale, and never writes through it" do
      File.delete(target)
      gone = File.join(dir, "gone.yml")
      File.symlink(gone, target)

      expect { files.update("flow", text, if_sha256: old_sha) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("stale_workflow")
        expect(e.details["sha256"]).to be_nil
        expect(e.message).to include("workflow remove flow").and include("by hand")
      }
      expect(File.exist?(gone)).to be(false)
    end

    it "refuses a bad id before any path is built" do
      expect { files.update("../evil", text, if_sha256: old_sha) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
    end

    it "leaves the file and no temp file when the write fails" do
      allow(File).to receive(:rename).and_raise(Errno::ENOSPC)

      expect { files.update("flow", text, if_sha256: old_sha) }.to raise_error(Errno::ENOSPC)
      expect(File.binread(target)).to eq(old_text)
      expect(strays).to eq([])
    end

    it "never deletes a file it did not create at the temp path" do
      FileUtils.mkdir_p(global_dir)
      File.write(target, old_text)
      leftover = File.join(global_dir, ".flow.yml.fixed.tmp")
      File.write(leftover, "not ours")
      fixed = described_class.new(config: config, catalog: catalog, random_hex: -> { "fixed" })

      expect { fixed.update("flow", text, if_sha256: old_sha) }.to raise_error(Errno::EEXIST)
      expect(File.read(leftover)).to eq("not ours")
      expect(File.binread(target)).to eq(old_text)
    end

    it "checks under the lock: an update that waited on a rewrite fails stale_workflow and the rewrite stays" do
      other = "title: Other\nsteps:\n  plan:\n    prompt: Other.\n"
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        thread = Thread.new { files.update("flow", text, if_sha256: old_sha) }
        thread.report_on_exception = false
        wait_until_blocked(thread)
        expect(File.binread(target)).to eq(old_text)

        File.write(target, other)
        lock.flock(File::LOCK_UN)

        expect { joined(thread).value }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("stale_workflow")
          expect(e.details["sha256"]).to eq(Digest::SHA256.hexdigest(other))
        }
      end
      expect(File.read(target)).to eq(other)
    end

    it "lets exactly one of two updates from one sha256 at once write" do
      texts = %w[One Two].map { |title| "title: #{title}\nsteps:\n  plan:\n    prompt: #{title}.\n" }
      gate = Queue.new
      threads = texts.map do |each|
        Thread.new do
          gate.pop
          files.update("flow", each, if_sha256: old_sha)
          [:updated, each]
        rescue Workspace::Error => e
          [e.code, each]
        end
      end
      2.times { gate << :go }

      results = threads.map { |thread| joined(thread).value }

      expect(results.map(&:first)).to contain_exactly(:updated, "stale_workflow")
      expect(File.read(target)).to eq(results.find { |outcome, _| outcome == :updated }.last)
      expect(strays).to eq([])
    end
  end

  describe "#add" do
    it "writes the text to ID.yml, making the directory, and answers its path and sha256" do
      expect(files.add("flow", text)).to eq("path" => target, "sha256" => Digest::SHA256.hexdigest(text))
      expect(File.binread(target)).to eq(text)
      expect(strays).to eq([])
    end

    it "writes nothing under dry_run, after taking the lock and checking" do
      expect(files.add("flow", text, dry_run: true)).to eq("path" => target, "sha256" => Digest::SHA256.hexdigest(text))
      expect(File.exist?(target)).to be(false)
      expect(File.exist?(lock_path)).to be(true)
      FileUtils.touch(target)
      expect { files.add("flow", text, dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_exists") }
    end

    it "refuses workflow_exists over a file there, leaving its bytes" do
      FileUtils.mkdir_p(global_dir)
      File.write(target, "mine\n")

      expect { files.add("flow", text) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("workflow_exists")
        expect(e.details).to eq("workflow" => "flow", "path" => target)
      }
      expect(File.read(target)).to eq("mine\n")
    end

    it "counts a link to a file that is gone, and never writes through it" do
      FileUtils.mkdir_p(global_dir)
      gone = File.join(dir, "gone.yml")
      File.symlink(gone, target)

      expect { files.add("flow", text) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_exists") }
      expect(File.exist?(gone)).to be(false)
    end

    it "refuses a bad id before any path is built: no directory, no lock file" do
      expect(File).not_to receive(:open)

      expect { files.add("../evil", text) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
      expect(File.exist?(global_dir)).to be(false)
      expect(Dir.glob(File.join(dir, "**", "*evil*"), File::FNM_DOTMATCH)).to eq([])
    end

    it "leaves no temp file when the write fails" do
      allow(File).to receive(:rename).and_raise(Errno::ENOSPC)

      expect { files.add("flow", text) }.to raise_error(Errno::ENOSPC)
      expect(File.exist?(target)).to be(false)
      expect(strays).to eq([])
    end

    it "checks under the lock: an add that waited on another sees its file and refuses" do
      FileUtils.mkdir_p(global_dir)
      other = "title: Other\nsteps:\n  plan:\n    prompt: Other.\n"
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        thread = Thread.new { files.add("flow", text) }
        thread.report_on_exception = false
        wait_until_blocked(thread)
        expect(File.exist?(target)).to be(false)

        File.write(target, other)
        lock.flock(File::LOCK_UN)

        expect { joined(thread).value }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_exists") }
      end
      expect(File.read(target)).to eq(other)
    end

    it "lets exactly one of two adds of one id at once write" do
      texts = %w[One Two].map { |title| "title: #{title}\nsteps:\n  plan:\n    prompt: #{title}.\n" }
      gate = Queue.new
      threads = texts.map do |each|
        Thread.new do
          gate.pop
          files.add("flow", each)
          [:added, each]
        rescue Workspace::Error => e
          [e.code, each]
        end
      end
      2.times { gate << :go }

      results = threads.map { |thread| joined(thread).value }

      expect(results.map(&:first)).to contain_exactly(:added, "workflow_exists")
      winner = results.find { |outcome, _| outcome == :added }.last
      expect(File.read(target)).to eq(winner)
      expect(strays).to eq([])
    end
  end

  describe "#remove" do
    let(:builtin_dir) { File.join(dir, "builtin") }

    before do
      FileUtils.mkdir_p([global_dir, builtin_dir])
      File.write(target, text)
    end

    it "deletes the file and leaves the lock file" do
      expect(files.remove("flow")).to eq("path" => target, "project_path" => nil, "preset" => false)
      expect(File.exist?(target)).to be(false)
      expect(File.exist?(lock_path)).to be(true)
      expect(strays).to eq([])
    end

    it "reports a preset of the same id as in effect again" do
      File.write(File.join(builtin_dir, "flow.yml"), text)
      expect(files.remove("flow")["preset"]).to be(true)
      expect(catalog.locate("flow").first).to eq("builtin")
    end

    it "deletes nothing for a dry run" do
      expect(files.remove("flow", dry_run: true)).to eq("path" => target, "project_path" => nil, "preset" => false)
      expect(File.read(target)).to eq(text)
    end

    it "removes a file that is invalid or not UTF-8" do
      File.binwrite(target, "\xFF\xFE: [".b)
      files.remove("flow")
      expect(File.exist?(target)).to be(false)
    end

    it "unlinks a link and never its target" do
      real = File.join(dir, "real.yml")
      File.write(real, text)
      File.delete(target)
      File.symlink(real, target)
      files.remove("flow")
      expect(File.symlink?(target)).to be(false)
      expect(File.read(real)).to eq(text)
    end

    it "removes a link to a file that is gone" do
      File.delete(target)
      File.symlink(File.join(dir, "gone.yml"), target)
      files.remove("flow")
      expect(File.symlink?(target)).to be(false)
    end

    it "refuses a directory at the path and removes nothing" do
      File.delete(target)
      FileUtils.mkdir_p(File.join(target, "inner"))
      expect { files.remove("flow") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
      expect(File.directory?(File.join(target, "inner"))).to be(true)
    end

    it "refuses a preset alone with builtin_workflow" do
      File.delete(target)
      File.write(File.join(builtin_dir, "flow.yml"), text)
      expect { files.remove("flow") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("builtin_workflow") }
    end

    it "refuses a bundle's definition alone with unknown_workflow, naming the bundle" do
      File.delete(target)
      bundle_dir = File.join(dir, "bundle", "workflows")
      FileUtils.mkdir_p(bundle_dir)
      File.write(File.join(bundle_dir, "flow.yml"), text)
      bundled = Workspace::WorkflowCatalog.new(config: config, bundles: -> { {"pack" => bundle_dir} })
      files = described_class.new(config: config, catalog: bundled)

      expect { files.remove("flow") }.to raise_error(Workspace::Error) { |e|
        expect([e.code, e.details["scope"], e.message]).to match(["unknown_workflow", "bundle:pack", /bundle:pack at .*flow\.yml/])
      }
      expect(File.exist?(File.join(bundle_dir, "flow.yml"))).to be(true)
    end

    it "refuses an unknown id with unknown_workflow, and a bad id with invalid_workflow" do
      expect { files.remove("nope") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workflow") }
      expect { files.remove("../evil") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
    end

    it "checks under the lock: a remove that waited on a delete fails unknown_workflow, without ENOENT" do
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        thread = Thread.new { files.remove("flow") }
        thread.report_on_exception = false
        wait_until_blocked(thread)
        expect(File.exist?(target)).to be(true)

        File.delete(target)
        lock.flock(File::LOCK_UN)

        expect { joined(thread).value }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workflow") }
      end
    end

    it "fails builtin_workflow when the file it waited on was deleted and a preset has the id" do
      File.write(File.join(builtin_dir, "flow.yml"), text)
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        thread = Thread.new { files.remove("flow") }
        thread.report_on_exception = false
        wait_until_blocked(thread)
        File.delete(target)
        lock.flock(File::LOCK_UN)

        expect { joined(thread).value }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("builtin_workflow") }
      end
    end

    it "lets exactly one of two removes at once delete" do
      gate = Queue.new
      threads = 2.times.map do
        Thread.new do
          gate.pop
          files.remove("flow")
          :removed
        rescue Workspace::Error => e
          e.code
        end
      end
      2.times { gate << :go }

      expect(threads.map { |thread| joined(thread).value }).to contain_exactly(:removed, "unknown_workflow")
      expect(File.exist?(target)).to be(false)
    end
  end

  describe "with a project that has its own definition of the id" do
    let(:project_dir) { File.join(dir, "projects", "app", "workflows") }
    let(:project_file) { File.join(project_dir, "flow.yml") }
    let(:project_text) { "title: Project\nsteps:\n  plan:\n    prompt: Project.\n" }
    let(:project_sha) { Digest::SHA256.hexdigest(project_text) }

    before do
      allow(config).to receive(:project_workflows_dir) { |name| (name == "app") ? project_dir : nil }
      FileUtils.mkdir_p([project_dir, global_dir, File.join(dir, "builtin")])
      File.write(project_file, project_text)
    end

    it "refuses update and remove of a project-only id, saying where the project's file is and what these commands edit" do
      {update: ->(id) { files.update(id, text, if_sha256: project_sha, project: "app") }, remove: ->(id) { files.remove(id, project: "app") }}.each do |verb, call|
        expect { call.call("flow") }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("unknown_workflow")
          expect(e.message).to include("definition of the project app at #{project_file}", "`workflow #{verb}` edits only #{global_dir}")
          expect(e.details).to include("scope" => "project", "project" => "app", "path" => project_file)
        }
      end
      expect(File.read(project_file)).to eq(project_text)
    end

    it "keeps the old answer for a project with no definition of the id, and for no project" do
      expect { files.update("flow", text, if_sha256: project_sha, project: "other") }.to raise_error(Workspace::Error, /No workflow named "flow"/)
      expect { files.remove("flow") }.to raise_error(Workspace::Error, /No workflow named "flow"/)
    end

    it "checks present through the same refusal" do
      expect { files.ensure_present("flow", project: "app") }.to raise_error(Workspace::Error, /definition of the project app/)
    end

    context "and the user has one too" do
      before { File.write(target, "title: User\nsteps:\n  plan:\n    prompt: User.\n") }

      it "names both files and both shas when the sha is the project file's" do
        expect { files.update("flow", text, if_sha256: project_sha, project: "app") }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("stale_workflow")
          expect(e.message).to include("The project's own file #{project_file} (sha256 #{project_sha}) hides this one in app", "this command edits only #{target}")
          expect(e.details).to include("path" => target, "project_path" => project_file, "project_sha256" => project_sha)
          expect(e.details["sha256"]).to eq(Digest::SHA256.hexdigest(File.binread(target)))
        }
      end

      it "adds nothing about a project file for a stale sha outside the project" do
        expect { files.update("flow", text, if_sha256: "0" * 64, project: "other") }.to raise_error(Workspace::Error) { |e|
          expect(e.message).not_to include("project's own file")
          expect(e.details).not_to include("project_path")
        }
      end

      it "updates the user's file on the user's sha and leaves the project's alone" do
        sha = Digest::SHA256.hexdigest(File.binread(target))

        files.update("flow", text, if_sha256: sha, project: "app")

        expect(File.read(target)).to eq(text)
        expect(File.read(project_file)).to eq(project_text)
      end

      it "reports the project file as staying in effect after remove, and no preset in effect" do
        File.write(File.join(dir, "builtin", "flow.yml"), text)

        expect(files.remove("flow", project: "app")).to eq("path" => target, "project_path" => project_file, "preset" => false)
      end

      it "reports the preset as in effect when the project has no file of the id" do
        File.write(File.join(dir, "builtin", "flow.yml"), text)

        expect(files.remove("flow", project: "other")).to eq("path" => target, "project_path" => nil, "preset" => true)
      end
    end
  end
end
