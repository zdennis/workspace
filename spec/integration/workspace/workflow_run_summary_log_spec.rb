require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe Workspace::WorkflowRunSummaryLog do
  let(:dir) { Dir.mktmpdir("wf-summary-log") }
  let(:path) { File.join(dir, ".workflows", "runs-summary.jsonl") }
  subject(:log) { described_class.new(path: path) }

  after do
    FileUtils.chmod_R(0o700, dir)
    FileUtils.rm_rf(dir)
  end

  def line(id, **rest) = {"id" => id, "outcome" => "completed"}.merge(rest.transform_keys(&:to_s))

  it "appends lines and answers the ids it added" do
    expect(log.add([line("wr_1"), line("wr_2")])).to eq(%w[wr_1 wr_2])

    expect(File.read(path)).to eq(%({"id":"wr_1","outcome":"completed"}\n{"id":"wr_2","outcome":"completed"}\n))
    expect(log.ids).to eq(%w[wr_1 wr_2])
  end

  it "makes the file with mode 0600" do
    log.add([line("wr_1")])

    expect(File.stat(path).mode & 0o777).to eq(0o600)
  end

  it "leaves the file byte for byte the same when the same lines are added twice" do
    log.add([line("wr_1"), line("wr_2")])
    before = File.binread(path)

    expect(log.add([line("wr_1"), line("wr_2")])).to eq([])

    expect(File.binread(path)).to eq(before)
  end

  it "adds only the id that is not present yet" do
    log.add([line("wr_1")])

    expect(log.add([line("wr_1", outcome: "failed"), line("wr_2")])).to eq(%w[wr_2])

    expect(log.entries(%w[wr_1]).first["outcome"]).to eq("completed")
  end

  it "adds an id given twice in one call once" do
    expect(log.add([line("wr_1"), line("wr_1")])).to eq(%w[wr_1])

    expect(File.readlines(path).size).to eq(1)
  end

  it "cuts an unfinished last line and writes that run again whole" do
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, %({"id":"wr_1","outcome":"completed"}\n{"id":"wr_2","outc))

    expect(log.ids).to eq(%w[wr_1])
    expect(log.add([line("wr_2")])).to eq(%w[wr_2])

    expect(File.read(path)).to eq(%({"id":"wr_1","outcome":"completed"}\n{"id":"wr_2","outcome":"completed"}\n))
  end

  it "ends a whole last line that lacks only its newline, and keeps it" do
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, %({"id":"wr_1","outcome":"completed"}))

    expect(log.add([line("wr_1", outcome: "failed"), line("wr_2")])).to eq(%w[wr_2])

    expect(File.read(path)).to eq(%({"id":"wr_1","outcome":"completed"}\n{"id":"wr_2","outcome":"completed"}\n))
  end

  it "syncs the newline it adds to disk, since the run can be deleted on that line" do
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, %({"id":"wr_1","outcome":"completed"}))
    synced = 0
    allow(File).to receive(:open).and_wrap_original do |original, *args, &block|
      original.call(*args) do |file|
        allow(file).to receive(:fsync) { synced += 1 } if args.first == path
        block.call(file)
      end
    end

    expect(log.add([line("wr_1")])).to eq([])

    expect(synced).to eq(1)
  end

  it "cuts a file that holds only an unfinished line" do
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, %({"id":"wr_1","ou))

    log.add([line("wr_2")])

    expect(File.read(path)).to eq(%({"id":"wr_2","outcome":"completed"}\n))
  end

  it "goes past a damaged line, broken bytes included" do
    log.add([line("wr_1")])
    File.binwrite(path, "\xFF\xFE junk\n{\"id\":\"wr_2\",\"outc\n", mode: "ab")

    expect(log.add([line("wr_3")])).to eq(%w[wr_3])

    expect(log.ids).to eq(%w[wr_1 wr_2 wr_3])
    expect(log.entries(%w[wr_1 wr_2 wr_3]).map { |entry| entry["id"] }).to eq(%w[wr_1 wr_3])
  end

  it "refuses a line whose id it could not find again, and writes nothing" do
    [{"id" => nil}, {"id" => "a\"b"}, {"outcome" => "completed", "id" => "wr_2"}].each do |bad|
      expect { log.add([line("wr_1"), bad]) }.to raise_error(ArgumentError, /plain id/)
    end

    expect(File.exist?(path)).to be(false)
  end

  it "reads a missing file as empty" do
    expect(log.ids).to eq([])
    expect(log.entries(%w[wr_1])).to eq([])
  end

  it "does not match an id that is a prefix of another" do
    log.add([line("wr_12")])

    expect(log.add([line("wr_1")])).to eq(%w[wr_1])
    expect(log.entries(%w[wr_1]).map { |entry| entry["id"] }).to eq(%w[wr_1])
  end

  it "answers the parsed lines of the wanted ids, in file order" do
    log.add([line("wr_1", n: 1), line("wr_2", n: 2), line("wr_3", n: 3)])

    expect(log.entries(%w[wr_3 wr_1]).map { |entry| entry["n"] }).to eq([1, 3])
  end

  it "raises when the directory can't be written" do
    FileUtils.mkdir_p(File.dirname(path))
    FileUtils.chmod(0o500, File.dirname(path))

    expect { log.add([line("wr_1")]) }.to raise_error(SystemCallError)
  end

  it "adds the same ids once when two threads add them at the same time" do
    lines = (1..30).map { |n| line("wr_#{n}") }

    added = 2.times.map { Thread.new { described_class.new(path: path).add(lines) } }.map(&:value)

    expect(added.flatten.sort).to eq(lines.map { |each| each["id"] }.sort)
    expect(File.readlines(path).size).to eq(30)
  end
end
