require "spec_helper"
require "stringio"

RSpec.describe Workspace::Commands::Library, "#install_sources" do
  let(:output) { StringIO.new }
  let(:installer) { double("source_installer") }
  let(:library) { double("library") }

  def build(source_installer)
    described_class.new(library: library, output: output, source_installer: source_installer)
  end

  def row(index, source, outcome, kind: "local", path: nil)
    {"index" => index, "source" => source, "kind" => kind, "outcome" => outcome, "path" => path || source,
     "entries" => [], "removed" => [], "problems" => []}
  end

  it "raises when no source installer was wired" do
    expect { build(nil).install_sources }.to raise_error(Workspace::Error, /no source installer was wired/)
  end

  it "passes only, force and dry_run to the installer and returns its report" do
    report = {"sources" => [], "dry_run" => true, "failed" => false}
    expect(installer).to receive(:install).with(only: 2, force: true, dry_run: true).and_return(report)

    expect(build(installer).install_sources(source: 2, force: true, dry_run: true)).to eq(report)
  end

  it "says no sources are set when the report has no rows" do
    allow(installer).to receive(:install).and_return({"sources" => [], "dry_run" => false, "failed" => false})

    build(installer).install_sources

    expect(output.string).to include("No library.sources are set")
    expect(output.string).not_to include("library sources")
  end

  it "lists the cache paths of non-local sources in the delete hint, and not local ones" do
    rows = [row(1, "/local/src", "installed"), row(2, "acme/lib/root", "installed", kind: "github", path: "/cache/a"),
      row(3, "acme/lib/other", "unchanged", kind: "github", path: "/cache/b")]
    allow(installer).to receive(:install).and_return({"sources" => rows, "dry_run" => false, "failed" => false})

    build(installer).install_sources

    expect(output.string).to include("and delete /cache/a, /cache/b.")
    expect(output.string).not_to include("/local/src.")
  end

  it "omits the delete hint when every source is local" do
    allow(installer).to receive(:install).and_return({"sources" => [row(1, "/local/src", "installed")], "dry_run" => false, "failed" => false})

    build(installer).install_sources

    expect(output.string).not_to include("To stop using a source")
  end

  it "counts the non-refused sources as installed" do
    rows = [row(1, "/a", "installed"), row(2, "/b", "refused"), row(3, "/c", "unchanged")]
    allow(installer).to receive(:install).and_return({"sources" => rows, "dry_run" => false, "failed" => true})

    build(installer).install_sources

    expect(output.string).to include("2 of 3 library sources installed.")
  end

  it "says checked instead of installed under dry_run" do
    allow(installer).to receive(:install).and_return({"sources" => [row(1, "/a", "installed")], "dry_run" => true, "failed" => false})

    build(installer).install_sources(dry_run: true)

    expect(output.string).to include("1 of 1 library sources checked.")
  end
end
