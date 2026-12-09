require "spec_helper"
require "tmpdir"
require "open3"
require "json"
require "time"
require "timeout"
require "rbconfig"

RSpec.describe "workspace digest (bin/workspace in a throwaway HOME)" do
  let(:tmpdir) { Dir.mktmpdir("ws-digest") }
  let(:home) { File.join(tmpdir, "home") }
  let(:state_dir) { File.join(home, ".local", "state", "workspace") }
  let(:bin) { File.join(PROJECT_ROOT, "bin", "workspace") }
  let(:env) do
    {"HOME" => home, "XDG_STATE_HOME" => File.join(home, ".local", "state"), "XDG_CONFIG_HOME" => File.join(home, ".config"),
     "TMPDIR" => tmpdir, "TMUX" => nil, "WORKSPACE_DEBUG" => nil}
  end

  before do
    FileUtils.mkdir_p(File.join(state_dir, ".events"))
    FileUtils.mkdir_p(File.join(state_dir, ".inbox"))
  end

  after { FileUtils.remove_entry(tmpdir) if File.directory?(tmpdir) }

  def stamp(offset = 0)
    (Time.now.utc - 600 + offset).iso8601(3)
  end

  def seed_lifecycle(extra_lines: 0)
    lines = [
      {"timestamp" => stamp(1), "type" => "work_queue_item_started", "project" => "alpha", "data" => {"id" => "q1", "kind" => "go", "what" => "x"}},
      {"timestamp" => stamp(2), "type" => "worktree_finished", "project" => "beta", "data" => {"outcome" => "merged"}}
    ]
    extra_lines.times do |i|
      lines << {"timestamp" => stamp(3), "type" => "dispatched", "project" => "bulk#{i % 7}", "data" => {"n" => i, "pad" => "x" * 40}}
    end
    File.write(File.join(home, ".workspace-events.jsonl"), lines.map { |l| JSON.generate(l) + "\n" }.join)
  end

  def seed_hooks
    hook = ->(type, seq, extra = {}) {
      {"type" => type, "at" => stamp(seq), "workspace" => "alpha", "pane_id" => extra.delete("pane_id") || "%1", "boot_id" => "boot-1", "seq" => seq}.merge(extra)
    }
    lines = [
      hook.call("permission_requested", 1, "tool" => "Bash", "agent_id" => ""),
      hook.call("permission_requested", 2, "pane_id" => "%2", "tool" => "Edit", "agent_id" => ""),
      hook.call("permission_resolved", 3, "pane_id" => "%2", "tool" => "Edit", "agent_id" => "", "outcome" => "approved", "by" => "tool_use", "wait_ms" => 900)
    ]
    File.write(File.join(state_dir, ".events", "alpha.jsonl"), lines.map { |l| JSON.generate(l) + "\n" }.join)
  end

  def seed_inbox
    item = ->(id, type, title, extra = {}) {
      {"id" => id, "type" => type, "scope" => "global", "title" => title, "state" => "open", "snooze_until" => nil,
       "created_at" => stamp, "updated_at" => stamp, "resolved_at" => nil, "resolved_by" => nil, "links" => {}}.merge(extra)
    }
    items = [
      item.call("a1", "alert", "Disk almost full"),
      item.call("t1", "todo", "Tidy notes", "dedupe_key" => "tidy"),
      item.call("t2", "todo", "Tidy notes again", "dedupe_key" => "tidy"),
      item.call("r1", "review_request", "Review gone run", "links" => {"run_id" => "wr_gone"})
    ]
    File.write(File.join(state_dir, ".inbox", "global.json"), JSON.generate(items))
  end

  def seed_all
    seed_lifecycle
    seed_hooks
    seed_inbox
  end

  def digest(*args, timeout: 60)
    Timeout.timeout(timeout) { Open3.capture3(env, RbConfig.ruby, bin, "digest", *args, chdir: tmpdir) }
  end

  def digest_json(*args)
    out, err, status = digest("--json", *args)
    expect(status).to be_success, "digest failed: #{err} #{out}"
    JSON.parse(out)
  end

  def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  describe "--json" do
    before { seed_all }

    it "prints the schema, every situation field and a count for each class" do
      doc = digest_json

      expect(doc).to include("schema_version" => 1, "ok" => true)
      expect(doc["cursor"]).to match(/\Ad1\.\d+\z/)
      expect(doc["counts"]).to eq("stuck" => 0, "need" => 1, "default" => 0, "fyi" => 1, "progress" => 1, "done" => 1)

      doc["situations"].each do |s|
        expect(s.keys).to include("id", "class", "key", "workspace", "refs", "reason", "count", "first_seen", "last_seen", "state", "notified_at")
        expect(s["id"]).to match(/\As_\h{12}\z/)
        expect(s["state"]).to eq("open")
        expect(s["notified_at"]).to be_nil
        expect(s["refs"].keys).to include("run", "pane", "ask", "inbox", "request_seq", "boot_id", "agent_id")
      end

      by_key = doc["situations"].to_h { |s| [s["key"], s] }
      # No agent daemon runs in the throwaway HOME, so the first full re-read finds no waiting pane
      # and resolves the permissions the hook log opened; the alert is the one thing that needs a person.
      expect(by_key.keys.grep(/\Aperm:/)).to eq([])
      expect(by_key.values.find { |s| s["class"] == "need" }).to include("workspace" => nil, "reason" => "Disk almost full", "count" => 1)

      tidy = doc["situations"].find { |s| s["key"].start_with?("inbox-group:") && s["class"] == "fyi" }
      expect(tidy["count"]).to eq(2)
      expect(tidy["refs"]["inbox"]).to contain_exactly("t1", "t2")
      expect(doc["situations"].map { |s| s["key"] }).to include("progress:queue:alpha", "done:beta")
      expect(doc["situations"].map { |s| s["reason"] }).not_to include("Review gone run")
    end

    it "neither drops nor replays situations on a second run" do
      first = digest_json
      second = digest_json

      expect(second["counts"]).to eq(first["counts"])
      expect(second["situations"].map { |s| [s["id"], s["key"], s["count"]] })
        .to eq(first["situations"].map { |s| [s["id"], s["key"], s["count"]] })
      expect(second["cursor"]).to eq(first["cursor"])
      expect(digest_json("--since", first["cursor"])["situations"]).to eq([])
    end

    it "narrows the listed situations with --class but not the counts" do
      doc = digest_json("--class", "done")

      expect(doc["situations"].map { |s| s["class"] }.uniq).to eq(["done"])
      expect(doc["counts"]["need"]).to eq(1)
    end

    it "reports invalid_cursor as a JSON error on stdout" do
      out, _err, status = digest("--json", "--since", "nope")

      expect(status).not_to be_success
      expect(JSON.parse(out)).to include("ok" => false)
      expect(out).to include("invalid_cursor")
    end
  end

  describe "--strip" do
    before { seed_all }

    it "prints one line of counts in class order and is stable across runs" do
      digest_json # the first fold belongs to a one-shot run; --strip only reads and folds from a saved cursor
      out, err, status = digest("--strip")

      expect(status).to be_success, err
      expect(out.lines.size).to eq(1)
      expect(out.chomp).to eq("1 need you · 1 fyi · 1 running · 1 done")
      expect(digest("--strip").first).to eq(out)
    end

    it "prints all clear when nothing is seeded" do
      FileUtils.rm_rf(File.join(state_dir, ".events"))
      FileUtils.rm_f(File.join(home, ".workspace-events.jsonl"))
      FileUtils.rm_rf(File.join(state_dir, ".inbox"))

      out, _err, status = digest("--strip")

      expect(status).to be_success
      expect(out.chomp).to eq("all clear")
    end

    it "stays fast on a log of thousands of lines, folded first and read from the saved state after" do
      seed_lifecycle(extra_lines: 5_000)
      seed_hooks
      seed_inbox
      digest("--strip") # loads the ruby code and gives the disk cache a first touch of the log

      # A whole-suite run shares the machine with the other parallel rspec
      # processes, so one wall-clock sample is mostly scheduler noise. Noise
      # only ever adds time, so the minimum of a few runs tracks the real cost.
      # The cold and warm samples interleave, so machine-load drift over the
      # example (which once made every warm sample slower than every cold one)
      # lands on both sets alike. The caps stay generous (the neighbors use
      # 3-5s) while still failing a warm read that regressed into re-folding
      # the log every time.
      cold_out = nil
      warm_out = nil
      cold_samples = []
      warm_samples = []
      5.times do
        FileUtils.rm_rf(File.join(state_dir, ".digest"))
        started = monotonic
        cold_out, err, status = digest("--strip")
        expect(status).to be_success, err
        cold_samples << monotonic - started

        started = monotonic
        out, = digest("--strip")
        warm_out = out
        warm_samples << monotonic - started
      end

      cold = cold_samples.min
      warm = warm_samples.min

      puts "digest --strip over #{File.foreach(File.join(home, ".workspace-events.jsonl")).count} lines: first fold #{(cold * 1000).round} ms, later run #{(warm * 1000).round} ms"
      expect(warm_out).to eq(cold_out)
      expect(cold).to be < 5.0
      expect(warm).to be < 3.0
      # A warm read that regressed into re-folding would cost what a fold costs — about
      # twice the cold read — so it fails this ratio and the absolute cap above. The ratio
      # stays clear of whole-suite load drift: under an 8-process parallel run the warm
      # minimum once landed at 1.23x the cold minimum (2.37s vs 1.92s) with both absolute
      # caps met and the fold itself unchanged.
      expect(warm).to be <= cold * 1.5
    end
  end

  describe "--follow --json" do
    before { seed_all }

    it "prints follow_started first, with the cursor and counts, and exits 0 on SIGINT" do
      line = status = err = nil
      Open3.popen3(env, RbConfig.ruby, bin, "digest", "--follow", "--json", chdir: tmpdir) do |stdin, stdout, stderr, wait|
        stdin.close
        begin
          line = JSON.parse(Timeout.timeout(30) { stdout.gets })
        ensure
          Process.kill("INT", wait.pid)
          status = wait.value
          err = stderr.read
        end
      end

      expect(err).to eq("")
      expect(line).to include("type" => "follow_started")
      expect(line["cursor"]).to match(/\Ad1\.\d+\z/)
      expect(line["counts"]).to eq("stuck" => 0, "need" => 1, "default" => 0, "fyi" => 1, "progress" => 1, "done" => 1)
      expect(status.exitstatus).to eq(0)
    end

    it "opens a situation for an event appended while following" do
      lines = []
      Open3.popen3(env, RbConfig.ruby, bin, "digest", "--follow", "--json", chdir: tmpdir) do |stdin, stdout, _stderr, wait|
        stdin.close
        begin
          Timeout.timeout(30) do
            lines << JSON.parse(stdout.gets)
            File.open(File.join(state_dir, ".events", "alpha.jsonl"), "a") do |f|
              f.puts JSON.generate("type" => "permission_requested", "at" => stamp(50), "workspace" => "alpha", "pane_id" => "%3",
                "boot_id" => "boot-1", "seq" => 9, "tool" => "Write", "agent_id" => "")
            end
            lines << JSON.parse(stdout.gets)
            File.open(File.join(state_dir, ".events", "alpha.jsonl"), "a") do |f|
              f.puts JSON.generate("type" => "permission_resolved", "at" => stamp(51), "workspace" => "alpha", "pane_id" => "%3",
                "boot_id" => "boot-1", "seq" => 10, "tool" => "Write", "agent_id" => "", "outcome" => "approved", "by" => "tool_use", "wait_ms" => 5)
            end
            lines << JSON.parse(stdout.gets)
          end
        ensure
          Process.kill("INT", wait.pid)
          wait.value
        end
      end

      expect(lines.map { |l| l["type"] }).to eq(%w[follow_started situation_opened situation_resolved])
      opened, resolved = lines[1], lines[2]
      expect(opened["situation"]).to include("key" => "perm:%3:9", "class" => "need", "state" => "open")
      expect(resolved["situation"]).to include("key" => "perm:%3:9", "state" => "handled")
      expect(Integer(resolved["cursor"].delete_prefix("d1."))).to be > Integer(opened["cursor"].delete_prefix("d1."))
    end

    it "catches up from --since with situation_updated lines for what changed after the cursor" do
      cursor = digest_json["cursor"]
      File.open(File.join(state_dir, ".events", "alpha.jsonl"), "a") do |f|
        f.puts JSON.generate("type" => "permission_requested", "at" => stamp(60), "workspace" => "alpha", "pane_id" => "%4",
          "boot_id" => "boot-1", "seq" => 11, "tool" => "Read", "agent_id" => "")
      end
      digest_json # folds the new line
      lines = []
      Open3.popen3(env, RbConfig.ruby, bin, "digest", "--follow", "--json", "--since", cursor, chdir: tmpdir) do |stdin, stdout, _stderr, wait|
        stdin.close
        begin
          Timeout.timeout(30) { 2.times { lines << JSON.parse(stdout.gets) } }
        ensure
          Process.kill("INT", wait.pid)
          wait.value
        end
      end

      expect(lines.map { |l| l["type"] }).to eq(%w[follow_started situation_updated])
      expect(lines[1]["situation"]["key"]).to eq("perm:%4:11")
    end
  end
end
