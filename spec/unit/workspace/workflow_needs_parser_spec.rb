require "spec_helper"

RSpec.describe Workspace::WorkflowNeedsParser do
  let(:problems) { [] }
  let(:parser) { described_class.new(report: ->(message) { problems << message }) }

  def parse(value)
    parser.parse(value)
  end

  it "answers an empty mapping for nil, with no problem" do
    expect(parse(nil)).to eq({})
    expect(problems).to eq([])
  end

  it "keeps a full valid mapping" do
    value = {
      "files" => ["a/b.txt"],
      "programs" => ["git"],
      "remotes" => ["origin"],
      "packs" => ["my-pack"],
      "workspace" => {"feature" => 2}
    }
    expect(parse(value)).to eq(value)
    expect(problems).to eq([])
  end

  it "refuses a value that is not a mapping" do
    expect(parse(["files"])).to eq({})
    expect(problems).to eq(['needs must be a mapping, got ["files"]'])
  end

  it "names one unknown key in the singular" do
    expect(parse({"tools" => ["x"]})).to eq({})
    expect(problems).to eq(["needs has unknown key tools (known: files, programs, remotes, packs, workspace)"])
  end

  it "names several unknown keys in the plural" do
    parse({"tools" => [], "extras" => []})
    expect(problems).to eq(["needs has unknown keys tools, extras (known: files, programs, remotes, packs, workspace)"])
  end

  it "refuses a non-list value for a list key" do
    expect(parse({"files" => "a.txt"})).to eq({})
    expect(problems).to eq(['needs files must be a list, got "a.txt"'])
  end

  it "reads a nil list as empty with no problem" do
    expect(parse({"files" => nil})).to eq({})
    expect(problems).to eq([])
  end

  it "leaves out a kind whose list is empty" do
    expect(parse({"programs" => []})).to eq({})
  end

  describe "item rules" do
    it "refuses a non-text or empty item of any list" do
      parse({"files" => [3, ""], "programs" => [nil]})
      expect(problems).to eq([
        "needs files entry 3 must be text",
        'needs files entry "" must be text',
        "needs programs entry nil must be text"
      ])
    end

    it "refuses a file with a placeholder" do
      parse({"files" => ["{{inputs.x}}"]})
      expect(problems).to eq(['needs files entry "{{inputs.x}}" must not hold {{ (placeholders are not filled here)'])
    end

    it "refuses a file that is not a plain relative path" do
      expect(parse({"files" => ["/abs", "a/../b", "ok.txt"]})).to eq({"files" => ["ok.txt"]})
      expect(problems).to eq([
        'needs files entry "/abs" must be a plain relative path',
        'needs files entry "a/../b" must be a plain relative path'
      ])
    end

    it "refuses a program with a slash, space, or leading ~ or -" do
      expect(parse({"programs" => ["bin/ruby", "a b", "~x", "-x", "ruby"]})).to eq({"programs" => ["ruby"]})
      message = "must be a bare program name (no slash, space, or leading ~ or -)"
      expect(problems).to eq([
        %(needs programs entry "bin/ruby" #{message}),
        %(needs programs entry "a b" #{message}),
        %(needs programs entry "~x" #{message}),
        %(needs programs entry "-x" #{message})
      ])
    end

    it "refuses a program with a control character" do
      parse({"programs" => ["a\u0001"]})
      expect(problems).to eq([%(needs programs entry "a\\u0001" must be a bare program name (no slash, space, or leading ~ or -))])
    end

    it "refuses a remote with a leading dash, a space or a control character" do
      expect(parse({"remotes" => ["-o", "a b", "a\tb", "origin"]})).to eq({"remotes" => ["origin"]})
      message = "must be a remote name (no leading -, space or control character)"
      expect(problems).to eq([
        %(needs remotes entry "-o" #{message}),
        %(needs remotes entry "a b" #{message}),
        %(needs remotes entry "a\\tb" #{message})
      ])
    end

    it "refuses a pack that is not a library name" do
      expect(parse({"packs" => ["Bad_Name", "good-name"]})).to eq({"packs" => ["good-name"]})
      expect(problems).to eq(['needs packs entry "Bad_Name" must be a library name (lowercase letters, digits and single hyphens)'])
    end
  end

  it "drops duplicate entries" do
    expect(parse({"programs" => ["git", "git", "ruby"]})).to eq({"programs" => ["git", "ruby"]})
    expect(problems).to eq([])
  end

  describe "workspace features" do
    it "refuses a value that is not a mapping" do
      expect(parse({"workspace" => ["a"]})).to eq({})
      expect(problems).to eq(['needs workspace must be a mapping of feature name to revision, got ["a"]'])
    end

    it "refuses a feature name that is not text" do
      expect(parse({"workspace" => {1 => 2, " " => 1}})).to eq({})
      expect(problems).to eq([
        "needs workspace feature name 1 must be text",
        'needs workspace feature name " " must be text'
      ])
    end

    it "refuses a revision that is not a whole number of 1 or more" do
      expect(parse({"workspace" => {"a" => 0, "b" => "2", "c" => 1.5, "d" => 3}})).to eq({"workspace" => {"d" => 3}})
      expect(problems).to eq([
        "needs workspace a must be a whole number of 1 or more, got 0",
        'needs workspace b must be a whole number of 1 or more, got "2"',
        "needs workspace c must be a whole number of 1 or more, got 1.5"
      ])
    end
  end

  it "reports several faults in order in one parse and keeps the good entries" do
    value = {
      "bogus" => 1,
      "files" => ["ok.txt", "/abs"],
      "programs" => "git",
      "remotes" => ["origin", "-x"],
      "packs" => ["good"],
      "workspace" => {"f" => 0, "g" => 1}
    }
    expect(parse(value)).to eq({
      "files" => ["ok.txt"],
      "remotes" => ["origin"],
      "packs" => ["good"],
      "workspace" => {"g" => 1}
    })
    expect(problems).to eq([
      "needs has unknown key bogus (known: files, programs, remotes, packs, workspace)",
      'needs files entry "/abs" must be a plain relative path',
      'needs programs must be a list, got "git"',
      'needs remotes entry "-x" must be a remote name (no leading -, space or control character)',
      "needs workspace f must be a whole number of 1 or more, got 0"
    ])
  end

  describe ".plain_relative_path?" do
    it "accepts a normal relative path" do
      expect(described_class.plain_relative_path?("a/b c/d.txt")).to be(true)
    end

    [
      ["a non-string", 3],
      ["an empty string", ""],
      ["invalid encoding", (+"a\xFF").force_encoding("UTF-8")],
      ["a control character", "a\u0000b"],
      ["a leading ~", "~/x"],
      ["a leading slash", "/x"],
      ["a trailing slash", "x/"],
      ["an empty part", "a//b"],
      ["a . part", "./x"],
      ["a .. part", "a/../b"],
      ["a part with a leading space", "a/ b"],
      ["a part with a trailing space", "a /b"]
    ].each do |name, path|
      it "refuses #{name}" do
        expect(described_class.plain_relative_path?(path)).to be(false)
      end
    end
  end
end
