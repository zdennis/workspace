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
      Workspace.build_cli(output: out, error_output: err, input: StringIO.new, env: {}, bundle_source_runner: gh).run(args)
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
end
