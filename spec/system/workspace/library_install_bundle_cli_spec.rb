require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

# `library install` (REF-less) through a real build_cli beside an installed bundle: the record in the state directory is what it goes by.
RSpec.describe "workspace library install beside a bundle" do
  around do |example|
    Dir.mktmpdir("library-install-bundle") do |dir|
      saved = ENV.to_h
      begin
        @home = File.realpath(dir)
        ENV.replace("HOME" => @home, "PATH" => File.dirname(RbConfig.ruby), "XDG_STATE_HOME" => File.join(@home, "state"), "XDG_CONFIG_HOME" => File.join(@home, "config"))
        example.run
      ensure
        ENV.replace(saved)
      end
    end
  end

  let(:bundles) { Workspace::BundleStore.new(state_dir: Workspace::Config.new.state_dir) }

  def run_cli(*args)
    out = StringIO.new
    status = 0
    begin
      Workspace.build_cli(output: out, error_output: StringIO.new, input: StringIO.new, env: {}).run(args)
    rescue SystemExit => e
      status = e.status
    end
    [out.string, status]
  end

  before do
    play = File.join(@home, "src/play/kickoff.md")
    FileUtils.mkdir_p(File.dirname(play))
    File.write(play, "# one\n")
    run_cli("config", "set", "library.sources", File.join(@home, "src"), "--scope", "global")
    run_cli("library", "install")
    File.write(play, "# two\n")
    bundles.save("id" => "team", "version" => "1.0", "source" => "/src/team", "ref" => nil, "commit" => nil, "state" => "installed",
      "digest" => "d", "workflows" => {}, "library" => {"play/kickoff" => {"digests" => ["d"], "ownership" => "owned"}},
      "projects" => {}, "commands" => {}, "checkout" => nil, "installed_at" => nil)
  end

  it "refuses a source that would replace the bundle's entry, even with --force" do
    out, status = run_cli("library", "install", "--force", "--json")

    expect(status).to eq(1)
    expect(JSON.parse(out)["results"][0]["problems"]).to match([include("code" => "library_entry_exists", "message" => include("bundle team"))])
    expect(run_cli("library", "show", "play/kickoff", "--global").first).to eq("# one\n")
  end

  it "installs nothing when the bundle record can't be read" do
    File.write(File.join(Workspace::Config.new.state_dir, ".bundles/bundles.json"), "{broken")

    out, status = run_cli("library", "install", "--force", "--json")

    expect(status).to eq(1)
    expect(JSON.parse(out)).to include("ok" => false, "code" => "bundle_record_unreadable")
    expect(run_cli("library", "show", "play/kickoff", "--global").first).to eq("# one\n")
  end
end
