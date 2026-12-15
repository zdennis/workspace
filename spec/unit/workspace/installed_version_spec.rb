require "tmpdir"
require "fileutils"

RSpec.describe Workspace::InstalledVersion do
  def write_version(root, version)
    dir = File.join(root, "lib", "workspace")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "version.rb"), "module Workspace\n  VERSION = \"#{version}\"\nend\n")
  end

  it "reads the version from the written file" do
    Dir.mktmpdir do |root|
      write_version(root, "1.2.3")
      expect(described_class.new(root: root).call).to eq("1.2.3")
    end
  end

  it "is nil when the file is missing" do
    Dir.mktmpdir do |root|
      expect(described_class.new(root: root).call).to be_nil
    end
  end

  it "is nil when the file holds no version" do
    Dir.mktmpdir do |root|
      dir = File.join(root, "lib", "workspace")
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, "version.rb"), "nothing here")
      expect(described_class.new(root: root).call).to be_nil
    end
  end

  it "is nil when the file is not valid UTF-8" do
    Dir.mktmpdir do |root|
      dir = File.join(root, "lib", "workspace")
      FileUtils.mkdir_p(dir)
      File.binwrite(File.join(dir, "version.rb"), "\xFF\xFE VERSION = \"1.0.0\"\n".b)
      expect(described_class.new(root: root).call).to be_nil
    end
  end

  it "sees a change on disk at the next call" do
    Dir.mktmpdir do |root|
      installed = described_class.new(root: root)
      write_version(root, "1.0.0")
      expect(installed.call).to eq("1.0.0")
      write_version(root, "1.1.0")
      expect(installed.call).to eq("1.1.0")
    end
  end

  describe "#stale?" do
    it "is true when the installed version differs" do
      Dir.mktmpdir do |root|
        write_version(root, "2.0.0")
        expect(described_class.new(root: root).stale?("1.0.0")).to be(true)
      end
    end

    it "is false when the versions match" do
      Dir.mktmpdir do |root|
        write_version(root, "2.0.0")
        expect(described_class.new(root: root).stale?("2.0.0")).to be(false)
      end
    end

    it "is true when the given version is nil and the install is known" do
      Dir.mktmpdir do |root|
        write_version(root, "2.0.0")
        expect(described_class.new(root: root).stale?(nil)).to be(true)
      end
    end

    it "is false when the installed version is unknown" do
      Dir.mktmpdir do |root|
        expect(described_class.new(root: root).stale?("1.0.0")).to be(false)
        expect(described_class.new(root: root).stale?(nil)).to be(false)
      end
    end
  end

  it "reads this checkout's own version" do
    expect(described_class.new(root: PROJECT_ROOT).call).to eq(Workspace::VERSION)
  end
end
