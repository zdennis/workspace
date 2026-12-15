require "spec_helper"
require "tmpdir"
require "timeout"

RSpec.describe Workspace::WorkflowFailureSignature do
  around do |example|
    Dir.mktmpdir("wf-signature") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  subject(:signature) { described_class.new }

  def log(text, name: "verify.1.check.log")
    File.join(@dir, name).tap { |path| File.binwrite(path, text) }
  end

  def failure(extra = {})
    {"cause" => "check", "code" => "check_failed", "exit_code" => 1}.merge(extra)
  end

  def of_log(text, extra = {})
    signature.of(failure({"log" => log(text)}.merge(extra)), summary: nil)
  end

  def digest(text, extra = {})
    of_log(text, extra)["digest"]
  end

  def detail_digest(text, extra = {})
    digest("boom\n", {"detail" => text}.merge(extra))
  end

  it "gives a SHA-256 digest and the log's path" do
    found = of_log("1 failure\n")

    expect(found).to eq("digest" => found["digest"], "log" => File.join(@dir, "verify.1.check.log"))
    expect(found["digest"]).to match(/\A\h{64}\z/)
  end

  it "is the same for the same log under another attempt's name" do
    first = signature.of(failure("log" => log("1 failure\n", name: "verify.1.check.log")), summary: "one")
    second = signature.of(failure("log" => log("1 failure\n", name: "verify.2.check.log")), summary: "two")

    expect(second["digest"]).to eq(first["digest"])
    expect(second["log"]).not_to eq(first["log"])
  end

  describe "logs that match" do
    {
      "ANSI colours" => ["\e[31mred\e[0m text", "red \e[1;32mtext\e[K"],
      "a terminal title and link" => ["\e]0;run one\aok done", "\e]8;;http://x\e\\ok done"],
      "carriage returns at a line's end" => ["same text\r\r\nmore\r\n", "same text\nmore\n"],
      "progress redrawn on one line" => ["10%\r50%\rdone", "20%\rdone"],
      "a check log's attempt number" => ["see /r/steps/verify.2.check.log now", "see /r/steps/verify.13.check.log now"],
      "a check run's number" => ["see /r/steps/verify.2.check.3.log now", "see /r/steps/verify.1.check.log now"],
      "a prompt's attempt number" => ["read steps/build.1.prompt.md", "read steps/build.2.prompt.md"],
      "a proof log's attempt number and mixed token" => ["steps/verify.1.require-lint.a1b2c3d4.log", "steps/verify.2.require-lint.0f9e8d7c.log"],
      "a proof log's token of digits or letters only" => ["steps/verify.1.require-lint.12345678.log", "steps/verify.2.require-lint.abcdefab.log"],
      "an exec proof log's token" => ["steps/verify.1.require-exec-0.12345678.log", "steps/verify.2.require-exec-0.a1b2c3d4.log"],
      "run ids" => ["run wr_261214134459jtpl failed", "run wr_261215090000abcd failed"],
      "UUIDs" => ["/tmp/x_123e4567-e89b-12d3-a456-426614174000/f", "/tmp/x_00000000-e89b-12d3-a456-42661417400f/f"],
      "object addresses" => ["#<Foo:0x000000010e8a1f28>", "#<Foo:0x00000001deadbeef>"],
      "hex ids" => ["at commit 1a2b3c4", "at commit deadbeef0123456789"],
      "ISO dates" => ["on 2026-12-14.", "on 2026-12-15."],
      "ISO times" => ["at 2026-12-14T10:11:12.345Z ok", "at 2026-12-15 01:02:03 -0500 ok"],
      "clock times" => ["[10:11:12] boom", "[23:01:02.123] boom"],
      "clock times before a colon" => ["10:11:12: boom", "23:01:02: boom"],
      "durations" => ["Finished in 0.12 seconds (files took 1.5s to load)", "Finished in 1 minute 3.2 seconds (files took 980ms to load)"],
      "joined durations" => ["took 1m23.4s", "took 1,204 ms"],
      "random seeds" => ["Randomized with seed 123", "Randomized with seed 48211"],
      "seed flags" => ["Run options: --seed=1", "Run options: --seed=99"],
      "trailing space and blank lines" => ["a  \n\n\nb\t\n", "a\nb"]
    }.each do |name, (one, other)|
      it "masks #{name}" do
        expect(digest(one)).to eq(digest(other))
      end
    end
  end

  describe "logs that differ" do
    {
      "counts" => ["3 examples, 2 failures", "3 examples, 1 failure"],
      "line numbers" => ["rspec ./spec/foo_spec.rb:12", "rspec ./spec/foo_spec.rb:31"],
      "line and column numbers" => ["foo.rb:10:11:12: boom", "foo.rb:10:11:13: boom"],
      "numbers joined by more colons than a time has" => ["at 10:11:12:5 boom", "at 10:11:12:6 boom"],
      "the digits before a fourth number" => ["at 10:11:12:5 boom", "at 10:11:13:5 boom"],
      "artifact file names" => ["research.md is missing", "plan.md is missing"],
      "the step of a step file" => ["steps/verify.1.check.log", "steps/build.1.check.log"],
      "the role of a proof log" => ["steps/verify.1.require-lint.a1b2c3d4.log", "steps/verify.1.require-test.a1b2c3d4.log"],
      "words of hex letters" => ["the defaced page", "the effaced page"],
      "numbers in scientific notation" => ["got 1.2345678e-05", "got 1.9876543e-05"],
      "numbers with an unsigned exponent" => ["got 1.2345678E7", "got 1.9876543E7"],
      "long numbers with a one-letter suffix" => ["bundle is 1048576B", "bundle is 2097152B"],
      "the line number of a file named seed" => ["db/seed:12: syntax error", "db/seed:31: syntax error"],
      "a count after the word seed" => ["seed 3 rows missing", "seed 2 rows missing"],
      "a field after a time in a comma list" => ["10:11:12,404,/a", "10:11:12,500,/a"],
      "a field before a duration in a comma list" => ["foo,2,120ms", "foo,3,120ms"],
      "long numbers" => ["expected 12345678", "expected 12345679"],
      "CRLF logs' text" => ["one failure\r\n", "other failure\r\n"],
      "a failure that a shorter redraw covers only in part" => ["FAIL test_login\r1 of 1\n", "FAIL test_signup\r1 of 1\n"],
      "a failure in a log with only carriage returns" => ["FAIL test_login\rexit 1\r", "FAIL test_signup\rexit 1\r"]
    }.each do |name, (one, other)|
      it "keeps #{name}" do
        expect(digest(one)).not_to eq(digest(other))
      end
    end

    it "keeps the first line of a log over 256 KiB" do
      rest = "ok line\n" * 40_000
      expect(rest.bytesize).to be > 256 * 1024

      expect(digest("first\n#{rest}")).not_to eq(digest("other\n#{rest}"))
    end
  end

  describe "the failure's own words" do
    it "tells codes, exit codes, proofs, programs and details apart" do
      variants = [{}, {"code" => "check_timed_out"}, {"exit_code" => 2}, {"require" => "command"}, {"program" => "bin/check"},
        {"detail" => "required the workspace's lint command"}, {"detail" => "required the workspace's test command"}]

      expect(variants.map { |extra| digest("boom\n", extra) }.uniq.size).to eq(variants.size)
    end

    it "masks the detail as it does the log" do
      expect(detail_digest("began at 2026-12-14T10:00:00Z")).to eq(detail_digest("began at 2026-12-14T11:30:00Z"))
      expect(detail_digest("found 1")).not_to eq(detail_digest("found 2"))
    end

    it "replaces its commits by value, full or shortened, of digits or letters only" do
      first = detail_digest("stay at 1234567, found abcdefa", "before" => "1234567" + "0" * 33, "after" => "abcdefa" + "b" * 33)
      second = detail_digest("stay at 7654321, found #{"b" * 40}", "before" => "7654321" + "0" * 33, "after" => "b" * 40)
      base = detail_digest("stay at 1111111, found 2222222", "base" => "1111111" + "a" * 33)

      expect(second).to eq(first)
      expect(base).not_to eq(first)
    end

    it "replaces its own log's path whatever the path holds" do
      paths = ["odd (1)[a].log", "odd (2)[b].log"].map { |name| log("boom\n", name: name) }
      digests = paths.map { |path| signature.of(failure("log" => path, "detail" => "found exit 1 (log #{path})"), summary: nil)["digest"] }

      expect(digests.uniq.size).to eq(1)
    end
  end

  describe "a blank log" do
    {
      "empty" => "", "whitespace" => " \n\t\r\n", "only a duration" => "0.53 seconds\n", "only masks and punctuation" => "[10:11:12] ... (1.2s)\n"
    }.each do |name, text|
      it "is one that is #{name}" do
        expect(of_log(text)).to include("blank" => true, "log" => a_kind_of(String))
      end
    end

    it "is one that is missing, a link, a directory or a FIFO, without waiting" do
      link = File.join(@dir, "link.log")
      fifo = File.join(@dir, "pipe.log")
      File.symlink(log("text\n"), link)
      File.mkfifo(fifo)

      [File.join(@dir, "nope.log"), link, @dir, fifo].each do |path|
        found = Timeout.timeout(5) { signature.of(failure("log" => path), summary: nil) }
        expect(found).to include("blank" => true, "log" => path)
      end
    end

    it "is one the failure does not have, and then names no log" do
      found = signature.of(failure, summary: nil)

      expect(found).to eq("digest" => found["digest"], "blank" => true)
    end

    it "is not a CRLF log with text" do
      expect(of_log("boom\r\n")).not_to have_key("blank")
    end

    it "adds the summary, the paths and the error to the digest, masked" do
      digests = [["tests fail", {}], ["lint fails", {}], [nil, {"paths" => ["a.rb"]}], [nil, {"paths" => ["b.rb"]}],
        [nil, {"error" => "Errno::ENOENT"}], [nil, {"error" => "Errno::EACCES"}]]
        .map { |summary, extra| signature.of(failure(extra), summary: summary)["digest"] }

      expect(digests.uniq.size).to eq(digests.size)
      expect(signature.of(failure, summary: "failed after 3s")).to eq(signature.of(failure, summary: "failed after 5s"))
    end

    it "leaves the summary, the paths and the error out when the log has text" do
      path = log("boom\n")
      other = signature.of(failure("log" => path, "paths" => ["a.rb"], "error" => "x"), summary: "said")

      expect(other).to eq(signature.of(failure("log" => path), summary: nil))
    end
  end

  it "reads a log path that no file can have as a blank log" do
    expect(signature.of(failure("log" => "a\0b"), summary: "s")).to include("blank" => true)
  end

  it "masks a long row of durations in time that grows with its length" do
    path = log("#{"1s " * 100_000}1s5")

    expect { Timeout.timeout(10) { signature.of(failure("log" => path), summary: nil) } }.not_to raise_error
  end

  it "takes bytes that are not UTF-8, in the log and in the failure" do
    expect(of_log("bad \xff\xfe bytes\n", "detail" => "odd \xff".b)["digest"]).to match(/\A\h{64}\z/)
  end

  it "compares a log of the most bytes whole, and gives nothing for a larger one" do
    text = "#{"x" * 1023}\n" * (described_class::MAX_BYTES / 1024)

    expect(of_log(text)).to include("digest")
    expect(of_log("#{text}x")).to be_nil
  end
end
