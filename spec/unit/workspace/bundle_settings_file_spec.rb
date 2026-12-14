require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::BundleSettingsFile do
  around do |example|
    Dir.mktmpdir("bundle-settings-file") do |dir|
      @root = dir
      example.run
    end
  end

  let(:settings) { Workspace::ProjectSettings.new(config: instance_double(Workspace::Config, workspace_config_dir: @root)) }
  let(:path) { File.join(@root, "projects/shop.yml") }
  let(:backup) { "#{path}.workspace-backup-20261214180000" }
  let(:file_backup) { Workspace::FileBackup.new(output: StringIO.new, clock: class_double(Time, now: Time.new(2026, 12, 14, 18, 0, 0))) }
  let(:file) { described_class.new(project_settings: settings, file_backup: file_backup) }
  let(:current) { {"commands" => {"lint" => "bin/lint"}} }

  # Whether another holder has the settings lock.
  def locked?
    File.open("#{path}.lock", File::RDWR | File::CREAT) { |lock| !lock.flock(File::LOCK_EX | File::LOCK_NB) }
  end

  def refusal
    yield
    nil
  rescue Workspace::Error => e
    e
  end

  describe "#write" do
    it "makes a file that isn't there, with no backup" do
      expect(file.write("shop", expected: {}, settings: current)).to be_nil
      expect(settings.load("shop")).to eq(current)
      expect(Dir.children(File.dirname(path))).to contain_exactly("shop.yml", "shop.yml.lock")
    end

    it "backs up the file as it was, comments included, and replaces it" do
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "# mine\ncommands:\n  lint: bin/lint\n")

      expect(file.write("shop", expected: current, settings: {"a" => 1})).to eq(backup)
      expect(File.read(backup)).to eq("# mine\ncommands:\n  lint: bin/lint\n")
      expect(settings.load("shop")).to eq("a" => 1)
    end

    it "leaves a file that changed alone, without a backup" do
      settings.save("shop", "commands" => {"lint" => "other"})
      before = File.read(path)

      error = refusal { file.write("shop", expected: current, settings: {"a" => 1}) }

      expect(error).to have_attributes(code: "bundle_settings_changed", details: {"project" => "shop", "path" => path})
      expect(File.read(path)).to eq(before)
      expect(File.exist?(backup)).to be false
    end

    it "refuses a file that was made or deleted meanwhile" do
      expect(refusal { file.write("shop", expected: current, settings: {}) }.code).to eq("bundle_settings_changed")
      expect(File.exist?(path)).to be false
      settings.save("shop", current)
      expect(refusal { file.write("shop", expected: {}, settings: {}) }.code).to eq("bundle_settings_changed")
      expect(settings.load("shop")).to eq(current)
    end

    it "leaves a file that can't be read alone" do
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "a: [")
      expect(refusal { file.write("shop", expected: {}, settings: current) }).to be_a(Workspace::ConfigParseError)
      expect(File.read(path)).to eq("a: [")
    end

    it "holds the settings lock from the comparison to the write" do
      seen = []
      look = -> { seen << locked? }
      watched = Class.new(SimpleDelegator) {
        define_method(:load) { |*args| super(*args).tap { look.call } }
        define_method(:save) { |*args| super(*args).tap { look.call } }
      }.new(settings)
      described_class.new(project_settings: watched, file_backup: file_backup).write("shop", expected: {}, settings: current)
      expect(seen).to eq([true, true])
      expect(locked?).to be false
    end
  end

  # ProjectSettings whose write or delete fails.
  def failing(method)
    Class.new(SimpleDelegator) { define_method(method) { |*| raise Errno::EACCES } }.new(settings)
  end

  it "puts a real file in the place of a link, as config set does" do
    target = File.join(@root, "dotfiles.yml")
    File.write(target, "commands:\n  lint: bin/lint\n")
    FileUtils.mkdir_p(File.dirname(path))
    File.symlink(target, path)

    expect(file.write("shop", expected: current, settings: {"a" => 1})).to eq(backup)

    expect(File.symlink?(path)).to be false
    expect(settings.load("shop")).to eq("a" => 1)
    expect([target, backup].map { |each| File.read(each) }).to eq(["commands:\n  lint: bin/lint\n"] * 2)
    expect(File.symlink?(backup)).to be false
  end

  it "leaves the file and no backup when the write or the delete fails" do
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "# mine\ncommands:\n  lint: bin/lint\n")
    broken = ->(method) { described_class.new(project_settings: failing(method), file_backup: file_backup) }

    expect { broken.call(:save).write("shop", expected: current, settings: {}) }.to raise_error(Errno::EACCES)
    expect { broken.call(:remove).delete("shop", expected: current) }.to raise_error(Errno::EACCES)

    expect(File.read(path)).to start_with("# mine")
    expect(File.exist?(backup)).to be false
  end

  describe "#delete" do
    {
      "a comment" => "# mine\n---\ncommands:\n  lint: bin/lint\n",
      "a second document" => "---\ncommands:\n  lint: bin/lint\n---\nmine: 1\n"
    }.each do |what, text|
      it "backs up a file with #{what}, which the settings don't show" do
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, text)
        expect(file.delete("shop", expected: current)).to eq(backup)
        expect(File.read(backup)).to eq(text)
        expect(File.exist?(path)).to be false
      end
    end

    it "never deletes a link" do
      target = File.join(@root, "dotfiles.yml")
      File.write(target, YAML.dump(current))
      FileUtils.mkdir_p(File.dirname(path))
      File.symlink(target, path)
      expect(refusal { file.delete("shop", expected: current) }.code).to eq("bundle_settings_changed")
      expect(File.readlink(path)).to eq(target)
    end

    it "takes a file that is gone for deleted" do
      expect(file.delete("shop", expected: {})).to be_nil
    end

    it "deletes a file workspace wrote without a backup" do
      settings.save("shop", current)
      expect(file.delete("shop", expected: current)).to be_nil
      expect(File.exist?(path)).to be false
      expect(File.exist?(backup)).to be false
    end

    it "leaves a file that changed alone" do
      settings.save("shop", current)
      expect(refusal { file.delete("shop", expected: {}) }.code).to eq("bundle_settings_changed")
      expect(settings.load("shop")).to eq(current)
    end
  end
end
