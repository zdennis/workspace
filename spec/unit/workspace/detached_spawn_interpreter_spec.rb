require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::DetachedSpawn do
  def spawn_with(ruby_exists:)
    calls = []
    spawner = ->(*args, **options) {
      calls << args
      4242
    }
    Dir.mktmpdir do |dir|
      described_class.new(ruby: "/opt/homebrew/Cellar/ruby/4.0.10/bin/ruby", ruby_exists: ruby_exists, spawner: spawner, reaper: ->(_pid) {})
        .call(["/stable/bin/workspace", "agentd", "--ensure"], log_path: File.join(dir, "agentd.log"))
    end
    calls.first
  end

  it "runs the wrapper under the given Ruby while it exists" do
    args = spawn_with(ruby_exists: ->(_path) { true })

    expect(args[1, 3]).to eq(["/opt/homebrew/Cellar/ruby/4.0.10/bin/ruby", "-rtime", "-e"])
  end

  it "never hands a Ruby that is gone from disk to the spawner, and runs the wrapper under the PATH's ruby" do
    checked = []
    args = spawn_with(ruby_exists: ->(path) {
      checked << path
      false
    })

    expect(checked).to eq(["/opt/homebrew/Cellar/ruby/4.0.10/bin/ruby"])
    expect(args).not_to include("/opt/homebrew/Cellar/ruby/4.0.10/bin/ruby")
    expect(args[1, 4]).to eq(["/usr/bin/env", "ruby", "-rtime", "-e"])
    expect(args.last(4)).to eq(["--", "/stable/bin/workspace", "agentd", "--ensure"])
  end
end
