require "spec_helper"
require "tmpdir"

# Failures worded by the real WorkflowRequire, so a change of its wording that breaks the comparison is caught here.
RSpec.describe Workspace::WorkflowFailureSignature do
  around do |example|
    Dir.mktmpdir("wf-signature-proofs") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  subject(:signature) { described_class.new }

  let(:output) { "lib/a.rb:3: boom\n" }
  let(:checker) do
    lambda do |log:, **|
      FileUtils.mkdir_p(File.dirname(log))
      File.write(log, output)
      {exit_code: 1, timed_out: false}
    end
  end
  let(:items) { [] }
  let(:requirer) do
    Workspace::WorkflowRequire.new(
      guard: instance_double(Workspace::WorkflowGuard, changed_paths: []),
      notes_dir_of: ->(_workspace) { @dir },
      commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "bin/test", lint: "bin/lint"}, test_files: []),
      checker: checker,
      inbox_for: ->(_workspace) { instance_double(Workspace::InboxStore, list: items) }
    )
  end
  let(:run) { {"id" => "wr_1", "worktree" => @dir, "artifacts_dir" => @dir, "workspace" => "app", "current" => "verify", "base_sha" => "b" * 40} }

  def unmet(entry, attempt)
    found = requirer.check(run: run, step: {"require" => [entry]}, attempt: attempt)
    found = requirer.run_outside(found["outside"], cwd: @dir)["unmet"] if found.key?("outside")
    Workspace::WorkflowTransitions.require_failure(found)
  end

  def digests_of(failures)
    failures.map { |failure| signature.of(failure, summary: nil)["digest"] }
  end

  # One failure per token, each from the next attempt.
  def failures_with_tokens(entry, tokens)
    allow(SecureRandom).to receive(:hex).and_return(*tokens)
    tokens.each_index.map { |index| unmet(entry, {"n" => index + 1, "head" => {"before" => "a" * 40}}) }
  end

  let(:tokens) { %w[a1b2c3d4 12345678 abcdefab] }

  {"command" => {"command" => "lint"}, "exec" => {"exec" => ["bin/check"], "timeout" => 30}}.each do |proof, entry|
    it "matches two failed #{proof} proofs whose log paths differ in attempt and token" do
      failures = failures_with_tokens(entry, tokens)

      expect(failures).to all(include("require" => proof, "exit_code" => 1, "log" => a_kind_of(String)))
      expect(failures.map { |failure| signature.of(failure, summary: nil) }).to all(satisfy { |found| !found.key?("blank") })
      expect(failures.map { |failure| failure["detail"] }).to match([/a1b2c3d4\.log/, /12345678\.log/, /abcdefab\.log/])
      expect(digests_of(failures).uniq.size).to eq(1)
    end
  end

  it "tells the lint proof from the test proof" do
    attempt = {"n" => 1}

    expect(digests_of([unmet({"command" => "lint"}, attempt), unmet({"command" => "test"}, attempt)]).uniq.size).to eq(2)
  end

  it "matches two stale inbox items that differ only in their times" do
    failures = [%w[2026-12-14T09:00:00Z 2026-12-14T10:00:00.500Z], %w[2026-12-14T09:30:00Z 2026-12-14T11:22:33.123Z]].map do |updated, started|
      items.replace([{"dedupe_key" => "verify:wr_1", "updated_at" => updated}])
      unmet({"inbox_item" => "verify:{{run}}"}, {"n" => 1, "started_at" => started})
    end

    expect(failures.map { |failure| failure["detail"] }.uniq.size).to eq(2)
    expect(digests_of(failures).uniq.size).to eq(1)
  end
end
