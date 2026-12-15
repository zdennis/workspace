require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkflowDefinition do
  def parse(yaml, id: "demo", path: "/defs/demo.yml")
    described_class.parse(yaml, id: id, source: "global", path: path)
  end

  def problems(yaml, **rest)
    parse(yaml, **rest)
    []
  rescue Workspace::Error => e
    expect(e.code).to eq("invalid_workflow")
    e.details.fetch("problems")
  end

  let(:minimal) { "steps:\n  build:\n    prompt: Build it.\n" }

  describe "version" do
    it "accepts a positive whole number and keeps it in to_h and through the class reader" do
      [1, 7].each do |n|
        definition = parse("version: #{n}\n#{minimal}")
        expect(definition.to_h["version"]).to eq(n)
        expect(described_class.version(definition.to_h)).to eq(n)
      end
    end

    it "leaves version out of to_h when unset" do
      expect(parse(minimal).to_h).not_to have_key("version")
      expect(described_class.version(parse(minimal).to_h)).to be_nil
      expect(described_class.version(nil)).to be_nil
    end

    it "reads no version from a string, zero or a float" do
      ["7", 0, 1.5].each { |value| expect(described_class.version({"version" => value})).to be_nil }
    end

    it "refuses zero, negatives, floats, strings and booleans" do
      ["0", "-1", "1.5", "\"1\"", "true", "false"].each do |value|
        expect(problems("version: #{value}\n#{minimal}")).to include(a_string_matching(/version must be a whole number of 1 or more/))
      end
    end
  end

  describe "redeliver" do
    it "defaults to 10 in a new definition, reads a number from 0 to 10, and reads 0 from a definition without the key" do
      expect(parse(minimal).to_h["redeliver"]).to eq(10)
      expect(parse("redeliver: 0\n#{minimal}").to_h["redeliver"]).to eq(0)
      expect(described_class.redeliver({"steps" => []})).to eq(0)
      expect(described_class.redeliver({"redeliver" => 99})).to eq(0)
      expect(described_class.redeliver(nil)).to eq(0)
    end

    it "refuses anything else" do
      expect(problems("redeliver: 11\n#{minimal}")).to include(a_string_matching(/redeliver must be a whole number from 0 to 10/))
      expect(problems("redeliver: soon\n#{minimal}")).to include(a_string_matching(/redeliver/))
    end
  end

  describe "budget" do
    it "is absent unless declared, and read as nil from a definition without it" do
      expect(parse(minimal).to_h).not_to have_key("budget")
      expect(described_class.budget(parse(minimal).to_h)).to be_nil
      expect(described_class.budget(nil)).to be_nil
      expect(described_class.budget({"budget" => "lots"})).to be_nil
      expect(described_class.budget({"budget" => {"tokens" => -3}})).to be_nil
    end

    it "keeps tokens, with the stop action by default" do
      expect(parse("budget: {tokens: 4000000, action: stop}\n#{minimal}").to_h["budget"]).to eq("tokens" => 4_000_000, "action" => "stop")
      expect(parse("budget: {tokens: 5}\n#{minimal}").to_h["budget"]).to eq("tokens" => 5, "action" => "stop")
      expect(described_class.budget({"budget" => {"tokens" => 7, "action" => "other"}})).to eq("tokens" => 7, "action" => "stop")
      expect(described_class.budget({"budget" => {"tokens" => 7}})).to eq("tokens" => 7, "action" => "stop")
    end

    it "accepts the interrupt action and reads it back from a stored definition" do
      expect(parse("budget: {tokens: 5, action: interrupt}\n#{minimal}").to_h["budget"]).to eq("tokens" => 5, "action" => "interrupt")
      expect(described_class.budget({"budget" => {"tokens" => 7, "action" => "interrupt"}})).to eq("tokens" => 7, "action" => "interrupt")
    end

    it "refuses a non-mapping, a missing or bad tokens, an unknown key and another action" do
      expect(problems("budget: 5\n#{minimal}")).to include(a_string_matching(/budget must be a mapping/))
      expect(problems("budget: {action: stop}\n#{minimal}")).to include(a_string_matching(/budget tokens must be a whole number from 1/))
      expect(problems("budget: {tokens: 0}\n#{minimal}")).to include(a_string_matching(/budget tokens must be a whole number from 1/))
      expect(problems("budget: {tokens: 1.5}\n#{minimal}")).to include(a_string_matching(/budget tokens/))
      expect(problems("budget: {tokens: 5, dollars: 2}\n#{minimal}")).to include(a_string_matching(/budget has unknown key dollars \(known: tokens, action\)/))
      expect(problems("budget: {tokens: 5, action: pause}\n#{minimal}")).to include(a_string_matching(/budget action must be stop or interrupt, got "pause"/))
    end
  end

  describe "deny" do
    it "is an empty list by default and keeps a list of patterns" do
      expect(parse(minimal).to_h["deny"]).to eq([])
      expect(parse("deny:\n  - 'git push*'\n  - 'gh pr comment*'\n#{minimal}").to_h["deny"]).to eq(["git push*", "gh pr comment*"])
    end

    it "reads nothing from a missing or bad stored value" do
      expect(described_class.deny(nil)).to eq([])
      expect(described_class.deny({"steps" => []})).to eq([])
      expect(described_class.deny({"deny" => "git push"})).to eq([])
      expect(described_class.deny({"deny" => ["git push*", 3]})).to eq([])
      expect(described_class.deny({"deny" => ["git push*"]})).to eq(["git push*"])
    end

    it "collects every problem" do
      expect(problems("deny: git push\n#{minimal}")).to include(a_string_matching(/deny must be a list/))
      expect(problems("deny: ['', 5]\n#{minimal}")).to include(a_string_matching(/deny entry 1 must be a non-empty/), a_string_matching(/deny entry 2/))
      expect(problems("deny: ['#{"a" * 201}']\n#{minimal}")).to include(a_string_matching(/longer than 200/))
      expect(problems("deny: ['#{"*" * 9}']\n#{minimal}")).to include(a_string_matching(/more than 8 wildcards/))
      many = (1..51).map { |n| "'c#{n}'" }.join(", ")
      expect(problems("deny: [#{many}]\n#{minimal}")).to include(a_string_matching(/at most 50/))
    end
  end

  describe "hang_guard" do
    it "is absent from to_h when not set" do
      expect(parse(minimal).to_h).not_to have_key("hang_guard")
    end

    it "accepts each mode, and reads an unquoted off (YAML false) as off" do
      expect(parse("hang_guard: deny_with_hint\n#{minimal}").to_h["hang_guard"]).to eq("deny_with_hint")
      expect(parse("hang_guard: \"off\"\n#{minimal}").to_h["hang_guard"]).to eq("off")
      expect(parse("hang_guard: off\n#{minimal}").to_h["hang_guard"]).to eq("off")
    end

    it "rejects another value, naming the allowed ones" do
      expect(problems("hang_guard: bogus\n#{minimal}")).to include(a_string_matching(/hang_guard must be one of off, deny_with_hint, got "bogus"/))
      expect(problems("hang_guard: true\n#{minimal}")).to include(a_string_matching(/hang_guard must be one of/))
    end
  end

  describe "needs" do
    def needs_of(yaml)
      parse("needs:\n#{yaml.lines.map { |l| "  #{l}" }.join}#{minimal}").to_h["needs"]
    end

    it "is absent from to_h when not set, nil or empty" do
      expect(parse(minimal).to_h).not_to have_key("needs")
      expect(parse("needs:\n#{minimal}").to_h).not_to have_key("needs")
      expect(parse("needs: {}\n#{minimal}").to_h).not_to have_key("needs")
      expect(parse("needs: {files: []}\n#{minimal}").to_h).not_to have_key("needs")
      expect(parse("needs: {programs: null, workspace: null}\n#{minimal}").to_h).not_to have_key("needs")
    end

    it "keeps each kind and drops duplicates" do
      needs = needs_of("files: [a/b.txt, a/b.txt]\nprograms: [gh]\nremotes: [origin]\npacks: [my-pack]\nworkspace:\n  workflow: 70\n")
      expect(needs).to eq("files" => ["a/b.txt"], "programs" => ["gh"], "remotes" => ["origin"], "packs" => ["my-pack"], "workspace" => {"workflow" => 70})
    end

    it "refuses a wrong shape or a bad entry, one problem each" do
      expect(problems("needs: x\n#{minimal}")).to include(a_string_matching(/needs must be a mapping/))
      expect(problems("needs: {bogus: [a]}\n#{minimal}")).to include(a_string_matching(/needs has unknown key bogus/))
      expect(problems("needs: {programs: gh}\n#{minimal}")).to include(a_string_matching(/needs programs must be a list/))
      expect(problems("needs: {files: ['/abs', '{{x}}/y', '../z']}\n#{minimal}").grep(/needs files entry/).size).to eq(3)
      expect(problems("needs: {programs: ['bin/x', 'a b', '~x', '-x', 5]}\n#{minimal}").grep(/needs programs entry/).size).to eq(5)
      expect(problems("needs: {remotes: ['-o', 'a b']}\n#{minimal}").grep(/needs remotes entry/).size).to eq(2)
      expect(problems("needs: {packs: ['Bad_Name']}\n#{minimal}")).to include(a_string_matching(/needs packs entry "Bad_Name"/))
      expect(problems("needs: {workspace: {a: 0, b: x, c: 1.5}}\n#{minimal}").grep(/needs workspace/).size).to eq(3)
      expect(problems("needs: {workspace: [a]}\n#{minimal}")).to include(a_string_matching(/needs workspace must be a mapping/))
      expect(problems("needs: {files: [5], programs: [\"g\\u0007h\"], remotes: [\"o\\u0007\"]}\n#{minimal}").grep(/needs (files|programs|remotes) entry/).size).to eq(3)
      expect(problems("needs: {workspace: {7: 5}}\n#{minimal}")).to include(a_string_matching(/needs workspace feature name 7 must be text/))
    end

    it "reads a stored definition through .needs, giving {} when absent or bad" do
      expect(described_class.needs("needs" => {"programs" => ["gh"], "workspace" => {"workflow" => 2}})).to eq("programs" => ["gh"], "workspace" => {"workflow" => 2})
      expect(described_class.needs({})).to eq({})
      expect(described_class.needs("needs" => "x")).to eq({})
      expect(described_class.needs("needs" => {"programs" => "gh"})).to eq({})
      expect(described_class.needs("needs" => {"programs" => [5]})).to eq({})
      expect(described_class.needs("needs" => {"workspace" => {"a" => 0}})).to eq({})
      expect(described_class.needs("needs" => {"bogus" => []})).to eq({})
      expect(described_class.needs(nil)).to eq({})
    end
  end

  describe "top-level require" do
    let(:steps) do
      "steps:\n  one:\n    prompt: P\n    require:\n      - tracked_clean: true\n  two:\n    prompt: P\n    produces: [o.md]\n    require:\n      - commits: 2\n" \
        "  ok:\n    prompt: P\n    gate: approve\n"
    end

    it "appends to each step after its own, skips a name the step holds, and leaves a gate alone" do
      steps_by_id = parse("require:\n  - commits: 1\n  - tracked_clean: true\n#{steps}").to_h["steps"].to_h { |step| [step["id"], step] }

      expect(steps_by_id["one"]["require"]).to eq([{"tracked_clean" => true}, {"commits" => 1}])
      expect(steps_by_id["two"]["require"]).to eq([{"commits" => 2}, {"tracked_clean" => true}])
      expect(steps_by_id["ok"]["require"]).to eq([])
    end

    it "keeps exec entries unless the step holds the same one" do
      yaml = "require:\n  - exec: 'true'\n  - exec: 'false'\nsteps:\n  one:\n    prompt: P\n    require:\n      - exec: 'true'\n"
      expect(parse(yaml).to_h["steps"].first["require"].map { |entry| entry["exec"] }).to eq([["true"], ["false"]])
    end

    it "is in to_h only when given, and leaves steps unchanged without it" do
      expect(parse(steps).to_h).not_to have_key("require")
      expect(parse("require:\n  - commits: 1\n#{steps}").to_h["require"]).to eq([{"commits" => 1}])
      expect(parse(steps).to_h["steps"].first["require"]).to eq([{"tracked_clean" => true}])
    end

    it "skips a command proof when the step holds any command proof (the name rule), and reaches a fan_out sibling" do
      yaml = "require:\n  - command: test\nsteps:\n  one:\n    prompt: P\n    require:\n      - command: lint\n  grp:\n    fan_out:\n      a: {prompt: P, produces: [a.md]}\n"
      steps_by_id = parse(yaml).to_h["steps"].to_h { |step| [step["id"], step] }
      expect(steps_by_id["one"]["require"]).to eq([{"command" => "lint"}])
      expect(steps_by_id["a"]["require"]).to eq([{"command" => "test"}])
    end

    it "refuses a require that is not a list" do
      expect(problems("require: true\n#{minimal}")).to include(a_string_matching(/the workflow: require must be a list/))
    end

    it "refuses a bad entry, naming the workflow" do
      expect(problems("require:\n  - bogus: 1\n#{minimal}")).to include(a_string_matching(/the workflow: require "bogus" is not a proof/))
    end

    it "lets protect: committed see a top-level commits proof, but not on a step without one" do
      yaml = "require:\n  - commits: 1\nsteps:\n  one:\n    prompt: P\n    produces: [o.md]\n    protect: {committed: [tests]}\n"
      expect(parse(yaml).to_h["steps"].first["protect"]).to eq("files" => [], "committed" => ["tests"])
      expect(problems("steps:\n  one:\n    prompt: P\n    produces: [o.md]\n    protect: {committed: [tests]}\n")).to include(a_string_matching(/protect committed needs a require: commits:/))
    end
  end

  describe "permissions" do
    let(:rule) { {"tool" => "Bash", "pattern" => "git push*", "action" => "ask"} }

    it "is empty when absent and keeps valid rules in to_h" do
      expect(parse(minimal).to_h["permissions"]).to eq([])
      expect(parse("permissions:\n  - {tool: Bash, pattern: 'git push*', action: ask}\n  - {tool: Write, action: deny}\n#{minimal}").to_h["permissions"])
        .to eq([rule, {"tool" => "Write", "action" => "deny"}])
    end

    it "reads from a stored definition, empty for a bad value" do
      expect(described_class.permissions(nil)).to eq([])
      expect(described_class.permissions({"permissions" => [rule]})).to eq([rule])
      expect(described_class.permissions({"permissions" => [rule.merge("action" => "allow")]})).to eq([])
      expect(described_class.permissions({"permissions" => "x"})).to eq([])
    end

    it "rejects allow, naming the index" do
      expect(problems("permissions:\n  - {tool: Bash, action: deny}\n  - {tool: Bash, action: allow}\n#{minimal}"))
        .to include(a_string_starting_with("permissions[1].action must be one of deny, ask"))
    end

    it "reports a bad shape" do
      expect(problems("permissions: Bash\n#{minimal}")).to include(a_string_matching(/permissions must be a list of rules/))
      expect(problems("permissions: [Bash]\n#{minimal}")).to include(a_string_matching(/permissions\[0\] must be a mapping/))
    end
  end

  describe "stall and on_timeout" do
    it "reads stall as seconds and on_timeout as a word, with warn and unset as defaults" do
      definition = parse("stall: 20m\nsteps:\n  a:\n    prompt: P\n    timeout: 2h\n    on_timeout: interrupt\n  b:\n    prompt: P\n")
      expect(definition.to_h["stall"]).to eq(1200.0)
      expect(definition.steps.map { |step| described_class.on_timeout(step) }).to eq(%w[interrupt warn])
      expect(described_class.stall(parse(minimal).to_h)).to be_nil
    end

    it "reads an old stored definition without the keys as warn and unset" do
      expect(described_class.on_timeout({"id" => "a"})).to eq("warn")
      expect(described_class.stall({"steps" => []})).to be_nil
    end

    it "reads nil, an old hash or an invalid stored value as the default" do
      expect(described_class.on_timeout(nil)).to eq("warn")
      expect(described_class.on_timeout({"on_timeout" => "stop"})).to eq("warn")
      expect(described_class.on_timeout({"on_timeout" => 5})).to eq("warn")
      expect(described_class.stall(nil)).to be_nil
      expect(described_class.stall({"stall" => 0})).to be_nil
      expect(described_class.stall({"stall" => -3})).to be_nil
      expect(described_class.stall({"stall" => "20m"})).to be_nil
      expect(described_class.stall({"stall" => 30.0})).to eq(30.0)
    end

    {"stall: 0" => /\Astall: /, "stall: -1" => /\Astall: /, "stall: 20" => nil, "stall: ~" => nil}.each do |line, bad|
      it "treats #{line} as #{bad ? "a problem" : "valid"}" do
        found = problems("#{line}\nsteps:\n  a:\n    prompt: P\n")
        if bad
          expect(found.grep(bad).size).to eq(1)
        else
          expect(found).to eq([])
        end
      end
    end

    {"on_timeout: ~" => "nil", "on_timeout: 5" => "5"}.each do |line, shown|
      it "refuses #{line}" do
        expect(problems("steps:\n  a:\n    prompt: P\n    timeout: 1h\n    #{line}\n"))
          .to eq(["step a: on_timeout must be warn, interrupt, fail, got #{shown}"])
      end
    end

    it "warns for interrupt with no timeout and not for fail with one" do
      expect(parse("steps:\n  a:\n    prompt: P\n    gate: approve\n    on_timeout: interrupt\n").warnings.map { |w| w["code"] }).to eq(["on_timeout_without_timeout"])
      expect(parse("steps:\n  a:\n    prompt: P\n    gate: approve\n    timeout: 1h\n    on_timeout: fail\n").warnings).to eq([])
    end

    it "lists bad values as problems" do
      found = problems("stall: soon\nsteps:\n  a:\n    prompt: P\n    timeout: 1h\n    on_timeout: stop\n")
      expect(found).to include("step a: on_timeout must be warn, interrupt, fail, got \"stop\"")
      expect(found.grep(/\Astall: expected a duration/).size).to eq(1)
    end

    it "warns when on_timeout is interrupt or fail and the step has no timeout" do
      yaml = "steps:\n  a:\n    prompt: P\n    produces: [a.md]\n    on_timeout: fail\n  b:\n    prompt: P\n    produces: [b.md]\n    on_timeout: warn\n"
      expect(parse(yaml).warnings).to match([include("code" => "on_timeout_without_timeout", "step" => "a")])
    end
  end

  describe "the run timeout" do
    it "reads timeout and timeout_action, and stores them only when written" do
      data = parse("timeout: 8h\ntimeout_action: interrupt\n#{minimal}").to_h
      expect(data).to include("timeout" => 28_800.0, "timeout_action" => "interrupt")
      expect(parse("timeout: 90m\n#{minimal}").to_h).to include("timeout" => 5400.0, "timeout_action" => "hold")
      expect(parse(minimal).to_h.keys).not_to include("timeout", "timeout_action")
    end

    it "reads an absent or bad stored timeout as none" do
      expect(described_class.run_timeout({"timeout" => 60.0, "timeout_action" => "interrupt"})).to eq("seconds" => 60.0, "action" => "interrupt")
      expect(described_class.run_timeout({"timeout" => 60.0})).to eq("seconds" => 60.0, "action" => "hold")
      expect(described_class.run_timeout({"steps" => []})).to be_nil
      expect(described_class.run_timeout({"timeout" => "soon"})).to be_nil
      expect(described_class.run_timeout(nil)).to be_nil
    end

    it "refuses a bad duration or action" do
      expect(problems("timeout: soon\n#{minimal}")).to include(a_string_matching(/timeout: expected a duration/))
      expect(problems("timeout: 0\n#{minimal}")).to include(a_string_matching(/timeout: must be greater than 0/))
      expect(problems("timeout: 1#{"0" * 400}\n#{minimal}")).to include(a_string_matching(/timeout: must be greater than 0 and at most 31536000s/))
      expect(problems("timeout: 8761h\n#{minimal}")).to include(a_string_matching(/at most 31536000s/))
      expect(parse("timeout: 8760h\n#{minimal}").to_h["timeout"]).to eq(31_536_000.0)
      expect(described_class.run_timeout({"timeout" => Float::INFINITY})).to be_nil
      expect(problems("timeout: 1h\ntimeout_action: stop\n#{minimal}")).to include(a_string_matching(/timeout_action must be hold or interrupt/))
    end

    it "warns on timeout_action without a timeout, and not otherwise" do
      expect(parse("timeout_action: interrupt\n#{minimal}").warnings).to include(a_hash_including("code" => "timeout_action_without_timeout"))
      expect(parse("timeout: 1h\ntimeout_action: interrupt\n#{minimal}").warnings.map { |w| w["code"] }).not_to include("timeout_action_without_timeout")
    end
  end

  describe "a step's max_attempts" do
    def step_problems(value)
      problems("steps:\n  a:\n    prompt: P\n    produces: [a.md]\n    max_attempts: #{value}\n")
    end

    it "reads a whole number of 1 or more and defaults to none" do
      definition = parse("steps:\n  a:\n    prompt: P\n    produces: [a.md]\n    max_attempts: 3\n  b:\n    prompt: P\n    produces: [b.md]\n")
      expect(definition.steps.map { |step| step["max_attempts"] }).to eq([3, nil])
      expect(described_class.step_max_attempts(definition.steps[0])).to eq(3)
      expect(described_class.step_max_attempts(definition.steps[1])).to be_nil
      expect(described_class.step_max_attempts({"id" => "x"})).to be_nil
    end

    it "accepts an explicit nil as none" do
      expect(step_problems("~")).to eq([])
    end

    it "refuses 0, a string and a fraction" do
      ["0", "\"3\"", "1.5", "-1"].each do |value|
        expect(step_problems(value)).to include(a_string_matching(/step a: max_attempts must be a whole number of 1 or more, got/))
      end
    end
  end

  describe "a step's protect" do
    def protect_yaml(protect, require: "    require:\n      - commits: 1\n")
      "steps:\n  a:\n    prompt: P\n    produces: [plan.md, spec.md]\n#{require}#{protect}"
    end

    it "reads a bare list as files" do
      expect(parse(protect_yaml("    protect: [plan.md]\n")).steps[0]["protect"]).to eq({"files" => ["plan.md"], "committed" => []})
    end

    it "reads files and committed entries" do
      step = parse(protect_yaml("    protect:\n      files: [plan.md, spec.md]\n      committed: [tests, \"docs/**/*.md\"]\n")).steps[0]
      expect(step["protect"]).to eq({"files" => %w[plan.md spec.md], "committed" => ["tests", "docs/**/*.md"]})
    end

    it "accepts committed alone" do
      expect(parse(protect_yaml("    protect: {committed: [tests]}\n")).steps[0]["protect"]).to eq({"files" => [], "committed" => ["tests"]})
    end

    it "leaves no protect on a step that sets none or null" do
      expect(parse(protect_yaml("")).steps[0]).not_to include("protect")
      expect(parse(protect_yaml("    protect: ~\n")).steps[0]).not_to include("protect")
    end

    it "refuses a file the step does not produce" do
      expect(problems(protect_yaml("    protect: [other.md]\n"))).to include('step a: protect files "other.md" must be one of the step\'s produces')
    end

    it "refuses an unknown sub-key" do
      expect(problems(protect_yaml("    protect: {files: [plan.md], paths: [x]}\n"))).to include(a_string_matching(/step a: protect.*paths/))
    end

    it "refuses an empty protect" do
      ["[]", "{}", "{files: []}"].each do |value|
        expect(problems(protect_yaml("    protect: #{value}\n"))).to include("step a: protect needs at least one entry under files: or committed:")
      end
    end

    it "refuses a protect that is not a list or mapping" do
      expect(problems(protect_yaml("    protect: plan.md\n"))).to include(a_string_matching(/step a: protect must be a list of files or a mapping of files: and committed:, got/))
    end

    it "refuses a committed glob that is absolute, home or climbing" do
      ["/etc/x", "~/x", "../x", "a/../x"].each do |glob|
        expect(problems(protect_yaml("    protect: {committed: [\"#{glob}\"]}\n"))).to include(a_string_matching(/step a: protect committed "#{Regexp.escape(glob)}" must be tests or a relative glob/))
      end
    end

    it "refuses committed on a step with no commits proof" do
      expect(problems(protect_yaml("    protect: {committed: [tests]}\n", require: ""))).to include("step a: protect committed needs a require: commits: proof on the step")
    end

    it "refuses a non-list files entry" do
      expect(problems(protect_yaml("    protect: {files: plan.md}\n"))).to include(a_string_matching(/step a: protect files must be a list of names/))
    end
  end

  describe "a step's skip_when and skip_reason" do
    def skip_yaml(skip)
      "inputs:\n  verify: {}\n  mode: {}\nsteps:\n  a:\n    prompt: P\n#{skip}"
    end

    it "reads a map of input to a value or list of values, with an optional reason" do
      definition = parse(skip_yaml("    skip_when:\n      verify: \"off\"\n      mode: [a, b]\n    skip_reason: Skipped it\n"))
      expect(definition.steps[0]["skip_when"]).to eq({"verify" => ["off"], "mode" => %w[a b]})
      expect(definition.steps[0]["skip_reason"]).to eq("Skipped it")
    end

    it "leaves both keys out of a step that doesn't write them" do
      step = parse(skip_yaml("")).steps[0]
      expect(step).not_to include("skip_when", "skip_reason")
    end

    it "refuses an input the workflow doesn't declare" do
      expect(problems(skip_yaml("    skip_when:\n      nope: x\n"))).to include(a_string_matching(/step a: skip_when names input "nope"/))
    end

    it "refuses a skip_when that is not a non-empty map" do
      ["[verify]", "off", "{}"].each do |value|
        expect(problems(skip_yaml("    skip_when: #{value}\n"))).to include(a_string_matching(/step a: skip_when must be a mapping/))
      end
    end

    it "refuses a value that is not a string or a list of strings" do
      ["1", "true", "[a, 2]", "[]", "{x: y}"].each do |value|
        expect(problems(skip_yaml("    skip_when:\n      verify: #{value}\n"))).to include(a_string_matching(/step a: skip_when verify must be a string or a non-empty list of strings/))
      end
    end

    it "stores every value as a frozen list" do
      skip = parse(skip_yaml("    skip_when:\n      verify: \"off\"\n")).steps[0]["skip_when"]
      expect(skip["verify"]).to be_frozen.and eq(["off"])
    end

    it "accepts an empty-string value, alone or in a list" do
      ["\"\"", "[a, \"\"]"].each do |value|
        expect(problems(skip_yaml("    skip_when:\n      verify: #{value}\n"))).to eq([])
      end
      expect(parse(skip_yaml("    skip_when:\n      verify: \"\"\n")).steps[0]["skip_when"]["verify"]).to be_frozen.and eq([""])
    end

    it "refuses an unquoted YAML boolean off and accepts the quoted word" do
      expect(problems(skip_yaml("    skip_when:\n      verify: off\n"))).to include(a_string_matching(/skip_when verify must be/))
      expect(problems(skip_yaml("    skip_when:\n      verify: \"off\"\n"))).to eq([])
    end

    it "refuses skip_reason without skip_when" do
      expect(problems(skip_yaml("    skip_reason: Because\n"))).to include("step a: skip_reason needs skip_when")
    end

    it "refuses a skip_when name when the workflow has no inputs" do
      yaml = "steps:\n  a:\n    prompt: P\n    skip_when:\n      verify: x\n"
      expect(problems(yaml)).to include(a_string_matching(/skip_when names input "verify"/))
    end

    it "stringifies a non-string key as inputs: does, so it names no declared input" do
      expect(problems(skip_yaml("    skip_when:\n      1: x\n"))).to include(a_string_matching(/skip_when names input "1"/))
    end

    it "parses on a fan_out sibling" do
      yaml = "inputs:\n  verify: {}\nsteps:\n  checks:\n    fan_out:\n      lint:\n        prompt: P\n        produces: [lint.md]\n        skip_when: {verify: x}\n"
      expect(parse(yaml).steps.first["skip_when"]).to eq({"verify" => ["x"]})
    end

    it "refuses a skip_reason that is not a non-empty string" do
      ["1", "[a]", "\"\""].each do |value|
        expect(problems(skip_yaml("    skip_when: {verify: x}\n    skip_reason: #{value}\n"))).to include(a_string_matching(/step a: skip_reason must be a non-empty string/))
      end
    end
  end

  describe "a step's on_repeat" do
    def repeat_yaml(line)
      "steps:\n  a:\n    prompt: P\n#{line}"
    end

    it "reads stop and continue" do
      expect(parse(repeat_yaml("    on_repeat: stop\n")).steps[0]["on_repeat"]).to eq("stop")
      expect(parse(repeat_yaml("    on_repeat: continue\n")).steps[0]["on_repeat"]).to eq("continue")
    end

    it "leaves the key out of a step that doesn't write it" do
      expect(parse(repeat_yaml("")).steps[0]).not_to include("on_repeat")
    end

    it "refuses any other value" do
      expect(problems(repeat_yaml("    on_repeat: maybe\n"))).to include(a_string_matching(/step a: on_repeat must be stop or continue, got "maybe"/))
      expect(problems(repeat_yaml("    on_repeat: true\n"))).to include(a_string_matching(/step a: on_repeat must be stop or continue/))
    end

    it "parses on a fan_out sibling" do
      yaml = "steps:\n  checks:\n    fan_out:\n      lint:\n        prompt: P\n        produces: [lint.md]\n        on_repeat: continue\n"
      expect(parse(yaml).steps.first["on_repeat"]).to eq("continue")
    end

    it "reads as stop for a missing key, a stored step with none and a non-step" do
      expect(described_class.stops_on_repeat?({"id" => "a"})).to be(true)
      expect(described_class.stops_on_repeat?({"on_repeat" => "stop"})).to be(true)
      expect(described_class.stops_on_repeat?({"on_repeat" => "continue"})).to be(false)
      expect(described_class.stops_on_repeat?(nil)).to be(true)
    end
  end

  describe "step attempt warnings" do
    def found(yaml, code)
      parse(yaml).warnings.select { |w| w["code"] == code }
    end

    let(:looping) { "max_attempts: 10\nsteps:\n  a:\n    prompt: P\n    produces: [a.md]\n    max_attempts: 2\n  b:\n    prompt: P\n    produces: [b.md]\n    on_fail: {goto: a, max: 2}\n" }

    it "warns when on_fail.max + 1 is above the target's cap" do
      expect(found(looping, "on_fail_exceeds_step_attempts")).to match([include("step" => "b", "message" => /up to 3 times.*max_attempts: 2/)])
    end

    it "is quiet when the cap holds every run of the target or the target has none" do
      expect(found(looping.sub("max_attempts: 2", "max_attempts: 3"), "on_fail_exceeds_step_attempts")).to eq([])
      expect(found(looping.sub("    max_attempts: 2\n", ""), "on_fail_exceeds_step_attempts")).to eq([])
    end

    it "warns when a step's cap is above the run's" do
      yaml = looping.sub("max_attempts: 10", "max_attempts: 2").sub("max_attempts: 2\n  b", "max_attempts: 5\n  b")
      expect(found(yaml, "step_attempts_exceed_run")).to match([include("step" => "a", "message" => /max_attempts: 5.*max_attempts: 2/)])
      expect(found(looping, "step_attempts_exceed_run")).to eq([])
    end
  end

  describe "on_fail_exceeds_max_attempts" do
    def retry_warnings(attempts, *steps)
      body = steps.map { |id, extra| "  #{id}:\n    prompt: P\n    produces: [#{id}.md]\n#{extra}" }.join
      parse("max_attempts: #{attempts}\nsteps:\n#{body}").warnings.select { |w| w["code"] == "on_fail_exceeds_max_attempts" }
    end

    let(:loop_back) { "    on_fail: {goto: a, max: 3}\n" }

    it "counts the attempts a retry runs again, as the engine does" do
      # a=1, b=2 fails first on attempt 2; each retry reruns a and b (2 attempts): retry 3 needs 2 + 2 * 2 = 6 made
      expect(retry_warnings(6, ["a"], ["b", loop_back]).first["message"]).to match(/lets only 2 of those retries start.*attempt 2.*2 steps.*Raise max_attempts to 7/)
      expect(retry_warnings(7, ["a"], ["b", loop_back])).to eq([])
    end

    it "is quiet when every retry fits and the default max is 1" do
      expect(retry_warnings(6, ["a"], ["b", "    on_fail: {goto: a}\n"])).to eq([])
    end

    it "reports no retry at all when the step itself is past the limit" do
      found = retry_warnings(2, ["a"], ["b", "    on_fail: {goto: a, max: 1}\n"])
      expect(found.first["message"]).to match(/lets only 0 of those retries start/)
    end

    it "warns for a step that loops to an earlier step only" do
      found = retry_warnings(4, ["a"], ["b"], ["c", "    on_fail: {goto: b, max: 2}\n"])
      expect(found).to match([include("step" => "c", "message" => /2 steps/)])
    end

    it "is never an error, so the definition still parses" do
      expect { retry_warnings(1, ["a"], ["b", loop_back]) }.not_to raise_error
    end
  end

  describe "#warnings" do
    def warnings(yaml) = parse(yaml).warnings

    it "names a step with no produces, status, require or gate" do
      expect(warnings(minimal)).to match([include("code" => "step_without_proof", "step" => "build", "message" => /step build has no produces, status, require or gate.*Add produces/)])
    end

    it "is quiet for a step with produces, a status command or a gate" do
      yaml = "steps:\n  a:\n    prompt: A.\n    produces: [a.md]\n  b:\n    prompt: B.\n    status: {run: \"true\"}\n  c:\n    prompt: C.\n    gate: approve\n"
      expect(warnings(yaml)).to eq([])
    end

    it "names only the steps without proof, in order" do
      yaml = "steps:\n  a:\n    prompt: A.\n  b:\n    prompt: B.\n    produces: [b.md]\n  c:\n    prompt: C.\n"
      expect(warnings(yaml).map { |w| w["step"] }).to eq(%w[a c])
    end

    it "warns for no shipped preset" do
      Dir[File.join(PresetSimulation::WORKFLOWS, "*.yml")].each do |file|
        id = File.basename(file, ".yml")
        found = PresetSimulation.definition(id).warnings
        expect(found.map { |w| [w["code"], w["step"]] }).to eq([]), id
      end
    end
  end

  describe "input pattern" do
    def with_pattern(pattern)
      "inputs:\n  pr: {pattern: #{pattern}}\nsteps:\n  build:\n    prompt: Build it.\n"
    end

    it "keeps a good pattern on the input" do
      expect(parse(with_pattern("'[0-9]+'")).to_h["inputs"]["pr"]).to include("pattern" => "[0-9]+")
    end

    it "leaves the key out when there is none" do
      expect(parse(minimal.sub("steps:", "inputs:\n  pr:\nsteps:")).to_h["inputs"]["pr"]).not_to have_key("pattern")
    end

    it "lists a pattern that does not compile" do
      expect(problems(with_pattern("'(['"))).to contain_exactly(/input pr: pattern does not compile/)
    end

    it "lists a pattern over 300 characters" do
      expect(problems(with_pattern("'#{"a" * 301}'"))).to eq(["input pr: pattern is longer than 300 characters"])
    end

    it "lists a pattern that is not a string" do
      expect(problems(with_pattern("12"))).to eq(["input pr: pattern must be a non-empty regexp string"])
    end
  end

  describe "text with no file" do
    it "loads a relative prompt_file from base_dir when path is nil" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "p.md"), "From file.")
        yaml = "steps:\n  a:\n    prompt_file: p.md\n"

        definition = described_class.parse(yaml, id: "demo", source: "global", path: nil, base_dir: dir)

        expect(definition.steps.first["prompt"]).to eq("From file.")
      end
    end

    it "reports a relative prompt_file as one problem, not an exception, with neither path nor base_dir" do
      expect(problems("steps:\n  a:\n    prompt_file: p.md\n", path: nil)).to match([/prompt_file p\.md is relative/])
    end

    it "says the text came from stdin, not an empty path, when it has no path" do
      expect { described_class.parse("bogus: 1\n", id: "demo", source: "stdin", path: nil) }
        .to raise_error(Workspace::Error) { |e| expect(e.message).to start_with("Workflow 'demo' (from stdin) is not valid:") }
    end

    it "keeps the text it was given and the digest of it" do
      definition = parse(minimal)

      expect(definition.text).to eq(minimal)
      expect(definition.sha256).to eq(Digest::SHA256.hexdigest(minimal))
    end
  end

  it "fills in the defaults of a step that names only a prompt" do
    definition = parse(minimal)

    expect(definition.id).to eq("demo")
    expect(definition.source).to eq("global")
    expect(definition.sha256).to eq(Digest::SHA256.hexdigest(minimal))
    expect(definition.to_h).to eq(
      "id" => "demo", "title" => "demo", "description" => nil, "use_when" => nil, "applies_to" => [], "inputs" => {}, "include" => [], "instructions" => nil,
      "max_attempts" => 6, "stall" => nil, "redeliver" => 10, "deny" => [], "permissions" => [],
      "steps" => [{"id" => "build", "title" => "build", "prompt" => "Build it.", "include" => [], "produces" => [], "status" => nil,
                   "gate" => nil, "guard" => nil, "require" => [], "uses" => [], "on_fail" => nil, "context" => "fresh", "timeout" => nil, "on_timeout" => "warn", "max_attempts" => nil}]
    )
  end

  it "keeps the steps in file order and reads every step key" do
    definition = parse(<<~YAML)
      schema_version: 1
      id: demo
      title: Demo
      description: Two steps.
      inputs:
        task: {description: What to build, required: true}
        spec:
      include: [review]
      instructions: Work on {{inputs.task}} in {{workspace}} ({{branch}}); files go in {{artifacts}} for {{run}}. {{ inputs.spec }}
      max_attempts: 4
      steps:
        plan:
          title: Plan
          prompt: Plan {{inputs.task}}.
          produces: [plan.md, notes/risks.md]
          gate: approve
          timeout: 45m
        verify:
          prompt: Verify.
          include: [commits]
          uses: [test-db, dev-env]
          status: {command: test, timeout: 10m}
          context: continue
          on_fail: {goto: plan, max: 3, context: continue}
    YAML

    data = definition.to_h
    expect(data["inputs"]).to eq("task" => {"description" => "What to build", "required" => true},
      "spec" => {"description" => nil, "required" => false})
    expect(data.values_at("title", "description", "include", "max_attempts")).to eq(["Demo", "Two steps.", ["review"], 4])
    expect(definition.steps.map { |step| step["id"] }).to eq(%w[plan verify])
    expect(definition.steps.first).to include("title" => "Plan", "produces" => ["plan.md", "notes/risks.md"], "gate" => "approve", "timeout" => 2700.0)
    expect(definition.steps.last).to include("include" => ["commits"], "uses" => %w[devenv test-db], "context" => "continue",
      "status" => {"command" => "test", "timeout" => 600.0}, "on_fail" => {"goto" => "plan", "max" => 3, "context" => "continue"})
  end

  describe "guard" do
    %w[unchanged config].each do |value|
      it "reads guard: #{value}" do
        step = parse("steps:\n  build:\n    prompt: Build it.\n    guard: #{value}\n").steps.first

        expect(step["guard"]).to eq(value)
      end
    end

    it "refuses any other value, naming the step" do
      ["strict", "true", "[unchanged]", "''"].each do |value|
        expect(problems("steps:\n  build:\n    prompt: Build it.\n    guard: #{value}\n"))
          .to include(a_string_starting_with("step build: guard must be unchanged or config, got "))
      end
    end
  end

  it "takes a status given as a command line, or as run:, with the default time limit" do
    one = parse("steps:\n  a:\n    prompt: P\n    status: bin/check\n").steps.first["status"]
    two = parse("steps:\n  a:\n    prompt: P\n    status: {run: bin/check}\n").steps.first["status"]

    expect(one).to eq("run" => "bin/check", "timeout" => 1200)
    expect(two).to eq(one)
  end

  it "reads status report_code as opt-in, and leaves it out when unset or false" do
    set = parse("steps:\n  a:\n    prompt: P\n    status:\n      report_code: true\n      run: bin/check\n").steps.first["status"]
    unset = parse("steps:\n  a:\n    prompt: P\n    status: bin/check\n").steps.first["status"]
    false_ = parse("steps:\n  a:\n    prompt: P\n    status:\n      report_code: false\n      run: bin/check\n").steps.first

    expect(set).to eq("run" => "bin/check", "timeout" => 1200, "report_code" => true)
    expect(unset).not_to have_key("report_code")
    expect(false_["status"]).not_to have_key("report_code")
    expect(problems("steps:\n  a:\n    prompt: P\n    status:\n      report_code: sure\n      run: bin/check\n"))
      .to eq(["step a: status report_code must be true or false, got \"sure\""])
  end

  it "defaults on_fail to one loop and the step's own context" do
    step = parse("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: {goto: a}\n").steps.last

    expect(step["on_fail"]).to eq("goto" => "a", "max" => 1, "context" => nil)
  end

  it "parses on_fail: stop as an explicit stand for a person" do
    step = parse("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: stop\n").steps.last

    expect(step["on_fail"]).to eq("stop")
  end

  it "collects a problem for any other on_fail word" do
    expect(problems("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: retry\n"))
      .to eq(["step b: on_fail must be stop, or a mapping with goto and max"])
  end

  it "skips the on_fail validators for on_fail: stop" do
    definition = parse("max_attempts: 6\nsteps:\n  a:\n    prompt: P\n    produces: [a.md]\n  b:\n    prompt: P\n    produces: [b.md]\n    on_fail: stop\n")

    expect(definition.warnings).to eq([])
  end

  describe "on_fail log_tail and backoff" do
    def on_fail(text) = parse("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: #{text}\n").steps.last["on_fail"]

    it "stores a line count and a backoff in seconds, and leaves both out when unset" do
      expect(on_fail("{goto: a, log_tail: 40, backoff: 2m}")).to eq("goto" => "a", "max" => 1, "context" => nil, "log_tail" => 40, "backoff" => 120.0)
      expect(on_fail("{goto: a, backoff: 90}")).to include("backoff" => 90.0)
      expect(on_fail("{goto: a}")).not_to include("log_tail", "backoff")
    end

    it "collects a problem for each bad value" do
      expect(problems("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: {goto: a, log_tail: 0, backoff: soon}\n")).to eq([
        "step b: on_fail log_tail must be a whole number from 1 to 200, got 0",
        "step b: on_fail backoff: expected a duration like \"20\", \"20s\", \"5m\" or \"1h\", got \"soon\""
      ])
      expect(problems("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: {goto: a, log_tail: 201, backoff: 2d}\n").size).to eq(2)
      expect(problems("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: {goto: a, log_tail: 2.5, backoff: 0}\n").size).to eq(2)
      expect(problems("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: {goto: a, backoff: 25h}\n").first).to include("at most 86400")
    end

    it "reads both through class readers that take nil, a missing key and a bad stored value" do
      expect(described_class.backoff(nil)).to be_nil
      expect(described_class.backoff("goto" => "a")).to be_nil
      expect(described_class.backoff("backoff" => "2m")).to be_nil
      expect(described_class.backoff("backoff" => -1)).to be_nil
      expect(described_class.backoff("backoff" => 10**9)).to be_nil
      expect(described_class.backoff("backoff" => 120.0)).to eq(120.0)
      expect(described_class.log_tail(nil)).to be_nil
      expect(described_class.log_tail("log_tail" => "40")).to be_nil
      expect(described_class.log_tail("log_tail" => 0)).to be_nil
      expect(described_class.log_tail("log_tail" => 9999)).to be_nil
      expect(described_class.log_tail("log_tail" => 40)).to eq(40)
    end
  end

  describe "on_fail except" do
    def on_fail(text) = parse("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: #{text}\n").steps.last["on_fail"]

    it "stores a list of codes or causes, and leaves it out when unset" do
      expect(on_fail("{goto: a, except: [stale_plan_revision, guard]}")).to eq("goto" => "a", "max" => 1, "context" => nil, "except" => %w[stale_plan_revision guard])
      expect(on_fail("{goto: a}")).not_to have_key("except")
    end

    it "collects a problem for a name over its cap, too many entries, or a non-list" do
      long = "x" * 61
      expect(problems("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: {goto: a, except: [#{long}]}\n").first)
        .to include("on_fail except \"#{long}\" is longer than 60 characters")
      expect(problems("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: {goto: a, except: [#{Array.new(9, "c").join(", ")}]}\n").first)
        .to include("on_fail except takes at most 8 codes or causes, got 9")
      expect(problems("steps:\n  a:\n    prompt: P\n  b:\n    prompt: P\n    on_fail: {goto: a, except: guard}\n").first)
        .to include("on_fail except must be a list of names, got \"guard\"")
    end
  end

  describe "before" do
    def before_yaml(*entries, extra: "")
      "inputs:\n  task: {}\nsteps:\n  build:\n    prompt: B.\n#{extra}    before:\n#{entries.map { |e| "      - #{e}\n" }.join}"
    end

    it "stores each entry's argv and a timeout of 60 seconds unless given" do
      step = parse(before_yaml("exec: script/ready --task '{{inputs.task}}'", "exec: other\n        timeout: 10m")).to_h["steps"].first
      expect(step["before"]).to eq([{"exec" => ["script/ready", "--task", "{{inputs.task}}"], "timeout" => 60}, {"exec" => ["other"], "timeout" => 600}])
    end

    it "leaves no before key on a step that writes none" do
      expect(parse(minimal).to_h["steps"].first).not_to have_key("before")
    end

    it "refuses a timeout over 10 minutes" do
      expect(problems(before_yaml("exec: ready\n        timeout: 11m"))).to eq(["step build: before entry 1 timeout must be at most 10m, got \"11m\""])
    end

    it "refuses a non-list, an empty list and a non-exec entry" do
      expect(problems("steps:\n  build:\n    prompt: B.\n    before: ready\n").first).to start_with("step build: before must be a list of checks")
      expect(problems("steps:\n  build:\n    prompt: B.\n    before: []\n").first).to start_with("step build: before must be a list of checks")
      expect(problems(before_yaml("commits: 1"))).to eq(["step build: before entry 1 must be an exec: check, got {\"commits\" => 1}"])
    end

    it "refuses attempt and changed placeholders, and names the entry" do
      found = problems(before_yaml("exec: ok", "exec: \"ready {{attempt.head_before}}\"", "exec: \"ready -- {{changed.files}}\"", "exec: \"ready -- {{run.changed.files}}\""))
      expect(found).to eq([
        "step build: before entry 2 uses {{attempt.head_before}}, which a before check can't fill in (it runs before the step's attempt exists)",
        "step build: before entry 3 uses {{changed.files}}, which a before check can't fill in (it runs before the step's attempt exists)",
        "step build: before entry 4 uses {{run.changed.files}}, which a before check can't fill in (it runs before the step's attempt exists)"
      ])
    end

    it "accepts the attempt-free placeholders" do
      expect { parse(before_yaml("exec: \"ready {{checkout}} {{artifacts}} {{workspace}} {{branch}} {{run}} {{run.base_sha}}\"")) }.not_to raise_error
    end

    it "refuses an unknown placeholder like require exec does" do
      expect(problems(before_yaml("exec: \"ready {{nope}}\"")).first).to match(/before entry 1 uses \{\{nope\}\}/)
    end

    it "refuses before on a fan_out sibling" do
      yaml = "steps:\n  checks:\n    fan_out:\n      lint:\n        prompt: P\n        produces: [lint.md]\n        before:\n          - exec: ready\n"
      expect(problems(yaml)).to eq(["step lint (in fan_out group checks): a fan_out sibling can't take before: yet (a failed check there would leave the group's other siblings and any author pane it spawned unaccounted for)"])
    end

    it "refuses the changed.tests list and any attempt.* name" do
      found = problems(before_yaml("exec: \"ready -- {{changed.tests}}\"", "exec: \"ready {{attempt.head_before}}\""))
      expect(found.size).to eq(2)
      expect(found.first).to include("{{changed.tests}}")
    end
  end

  describe "on_fail routes" do
    def two_steps(on_fail, status: "    status: {run: \"true\", report_code: true}\n")
      "steps:\n  a:\n    prompt: P\n    produces: [a.md]\n  b:\n    prompt: P\n#{status}    on_fail: #{on_fail}\n"
    end

    it "keeps routes apart from the goto mapping, with max 1 when unset" do
      step = parse(two_steps("{goto: a, routes: {flaky: {retry: check, max: 3}, no_commit: {goto: a}, again: {retry: step}, tampered: stop}}")).to_h["steps"].last
      expect(step["on_fail"]).to eq("goto" => "a", "max" => 1, "context" => nil)
      expect(step["on_fail_routes"]).to eq(
        "flaky" => {"retry" => "check", "max" => 3}, "no_commit" => {"goto" => "a", "max" => 1},
        "again" => {"retry" => "step", "max" => 1}, "tampered" => "stop"
      )
    end

    it "reads an on_fail of routes alone as no on_fail plus the routes" do
      step = parse(two_steps("{routes: {flaky: {goto: b, max: 2}}}")).to_h["steps"].last
      expect(step["on_fail"]).to be_nil
      expect(step["on_fail_routes"]).to eq("flaky" => {"goto" => "b", "max" => 2})
    end

    it "writes no on_fail_routes key for a step without routes" do
      expect(parse(two_steps("{goto: a}")).steps.last).not_to have_key("on_fail_routes")
      expect(parse(minimal).steps.first).not_to have_key("on_fail_routes")
    end

    it "refuses a route goto to an unknown step or a later one" do
      expect(problems(two_steps("{routes: {flaky: {goto: nowhere}}}")))
        .to eq(["step b: on_fail routes flaky: goto must name this step or an earlier one (a, b), got \"nowhere\""])
      later = "steps:\n  a:\n    prompt: P\n    produces: [a.md]\n    on_fail: {routes: {flaky: {goto: b}}}\n  b:\n    prompt: P\n    produces: [b.md]\n"
      expect(problems(later)).to eq(["step a: on_fail routes flaky: goto must name this step or an earlier one (a), got \"b\""])
    end

    it "refuses a route value with a bad shape, retry or max" do
      expect(problems(two_steps("{routes: {flaky: {goto: a, retry: step}}}"))).to eq(["step b: on_fail routes flaky needs exactly one of goto and retry"])
      expect(problems(two_steps("{routes: {flaky: {retry: later}}}"))).to eq(["step b: on_fail routes flaky: retry must be step or check, got \"later\""])
      expect(problems(two_steps("{routes: {flaky: {retry: step, max: 0}}}"))).to eq(["step b: on_fail routes flaky: max must be a whole number of 1 or more, got 0"])
      expect(problems(two_steps("{routes: {flaky: go}}")).first).to start_with("step b: on_fail routes flaky must be stop, {goto: STEP} or {retry: step|check}")
      expect(problems(two_steps("{routes: {flaky: {retry: step, backoff: 2m}}}")).first).to start_with("step b: on_fail routes flaky has unknown key backoff")
      expect(problems(two_steps("{routes: {Flaky: stop}}"))).to eq(["step b: on_fail routes code \"Flaky\" must be lowercase letters, digits and _, starting with a letter, at most 40 characters"])
      expect(problems(two_steps("{routes: [flaky]}")).first).to start_with("step b: on_fail routes must be a mapping of failure code")
    end

    it "refuses retry: check on the before_failed code" do
      expect(problems(two_steps("{routes: {before_failed: {retry: check}}}")))
        .to eq(["step b: on_fail routes before_failed: retry: check can't catch before_failed (a before check has no status: to run again); use retry: step or goto"])
      expect { parse(two_steps("{routes: {before_failed: {retry: step}, other: {goto: a}}}")) }.not_to raise_error
    end

    it "refuses retry: check on a step with no status:" do
      expect(problems(two_steps("{routes: {flaky: {retry: check}}}", status: "    produces: [b.md]\n")))
        .to eq(["step b: on_fail routes flaky: retry: check runs the step's status: again, and the step has no status:; use retry: step or add status:"])
    end

    it "refuses a route on a code that always stops the run" do
      expect(problems(two_steps("{routes: {protected_changed: {goto: a}}}")).first)
        .to start_with("step b: on_fail routes protected_changed: protected_changed always stops the run for a person")
      expect(problems(two_steps("{routes: {permission_wait_timeout: stop}}")).size).to eq(1)
    end

    it "refuses a code named in both routes and except" do
      expect(problems(two_steps("{goto: a, except: [flaky], routes: {flaky: {retry: step}}}")))
        .to eq(["step b: on_fail routes flaky: flaky is also in on_fail except; name it in one of them"])
    end

    it "refuses the goto keys in an on_fail of routes alone" do
      expect(problems(two_steps("{max: 2, routes: {flaky: {retry: step}}}")))
        .to eq(["step b: on_fail max belongs to an on_fail goto, and this on_fail has only routes:; add goto: STEP or remove max"])
      expect(problems(two_steps("{backoff: 2m, except: [guard], routes: {flaky: {retry: step}}}")).first)
        .to start_with("step b: on_fail backoff, except belong to an on_fail goto")
    end

    it "refuses routes on a fan_out sibling and in a group's on_fail" do
      sibling = "steps:\n  plan:\n    prompt: P\n    produces: [plan.md]\n  checks:\n    fan_out:\n      lint:\n        prompt: P\n        produces: [lint.md]\n" \
        "      test:\n        prompt: P\n        produces: [test.md]\n        on_fail: {goto: lint, routes: {flaky: {retry: step}}}\n"
      expect(problems(sibling)).to eq(["step test (in fan_out group checks): a fan_out sibling can't take on_fail routes: yet (a sibling's failure waits for the rest of its group, which a route can't yet act on)"])
      group = "steps:\n  plan:\n    prompt: P\n    produces: [plan.md]\n  checks:\n    on_fail: {goto: plan, routes: {flaky: {goto: plan}}}\n    fan_out:\n      lint:\n        prompt: P\n        produces: [lint.md]\n"
      expect(problems(group)).to eq(["step checks: a fan_out group's on_fail can't take routes: yet (a group's failures wait for every sibling, which a route can't yet act on); give the group a plain goto or stop"])
    end

    it "refuses a route goto from a step outside every group into a fan_out sibling" do
      text = "steps:\n  plan:\n    prompt: P\n    produces: [plan.md]\n  checks:\n    fan_out:\n      lint:\n        prompt: P\n        produces: [lint.md]\n" \
        "  report:\n    prompt: P\n    produces: [report.md]\n    on_fail: {routes: {flaky: {goto: lint}}}\n"
      expect(problems(text))
        .to eq(["step report: on_fail routes flaky goto lint goes into fan_out group checks, which a step outside the group can't do yet; name a step outside every group"])
    end

    it "warns on a route code nothing but the agent can report, unless the status reports codes" do
      warned = parse(two_steps("{routes: {flaky: {retry: step}, check_failed: {retry: step}}}", status: "    status: \"true\"\n")).warnings
      expect(warned.map { |each| each.values_at("code", "step") }).to eq([%w[route_code_unreportable b]])
      expect(warned.first["message"]).to include("routes failure code flaky", "step done --code flaky", "report_code: true")
      expect(parse(two_steps("{routes: {flaky: {retry: step}}}")).warnings).to eq([])
    end

    it "does not warn on a before_failed route, a code the engine sets itself" do
      warned = parse(two_steps("{routes: {before_failed: {retry: step}}}", status: "    status: \"true\"\n")).warnings
      expect(warned).to eq([])
    end

    it "warns as for no on_fail at all when an on_fail holds routes alone" do
      body = ->(on_fail) { "max_attempts: 2\nsteps:\n  a:\n    prompt: P\n    produces: [a.md]\n    guard: unchanged\n  b:\n    prompt: P\n    require:\n      - commits: 1\n    max_attempts: 5\n#{on_fail}  c:\n    prompt: P\n    produces: [c.md]\n    max_attempts: 1\n" }
      routed = parse(body.call("    on_fail: {routes: {check_failed: {retry: step, max: 3}}}\n")).warnings
      plain = parse(body.call("")).warnings
      expect(routed).to eq(plain)
      expect(plain.map { |each| each["code"] }).to include("guard_unchanged_loop_back", "step_attempts_exceed_run")
    end

    it "counts a later step's route goto in the guard loop-back warning" do
      text = "steps:\n  a:\n    prompt: P\n    produces: [a.md]\n    guard: unchanged\n  b:\n    prompt: P\n    require:\n      - commits: 1\n    on_fail: stop\n" \
        "  c:\n    prompt: P\n    produces: [c.md]\n    on_fail: {goto: b, routes: {check_failed: {goto: a}}}\n"
      expect(parse(text).warnings.select { |each| each["code"] == "guard_unchanged_loop_back" }.map { |each| [each["step"], each["message"][/but (\S+)/, 1]] })
        .to eq([%w[a c]])
      expect(parse(text.sub(", routes: {check_failed: {goto: a}}", "")).warnings.map { |each| each["code"] }).not_to include("guard_unchanged_loop_back")
    end
  end

  it "reads a prompt from prompt_file, beside the definition" do
    Dir.mktmpdir("wf-def") do |dir|
      File.write(File.join(dir, "build.md"), "Build from a file.\n")
      definition = parse("steps:\n  build:\n    prompt_file: build.md\n", path: File.join(dir, "demo.yml"))

      expect(definition.steps.first["prompt"]).to eq("Build from a file.\n")
    end
  end

  describe "use_when and applies_to" do
    it "reads both" do
      data = parse("use_when: Review feedback to act on.\napplies_to: [github_pr, branch, github_pr]\n#{minimal}").to_h

      expect(data).to include("use_when" => "Review feedback to act on.", "applies_to" => %w[github_pr branch])
    end

    it "collects every problem under one error" do
      found = problems("use_when: \"two\\nlines\"\napplies_to: [jira, ticket, pr]\n#{minimal}")

      expect(found).to include("use_when must be one line of at most 200 characters",
        a_string_starting_with('applies_to has unknown kinds "ticket", "pr"'))
    end

    it "refuses an applies_to that is not a non-empty list, and a use_when over the limit" do
      expect(problems("applies_to: jira\n#{minimal}")).to include(a_string_starting_with("applies_to must be a list of ref kinds"))
      expect(problems("applies_to: []\n#{minimal}")).to include(a_string_starting_with("applies_to must be a list of ref kinds"))
      expect(problems("use_when: #{"x" * 201}\n#{minimal}")).to include("use_when must be one line of at most 200 characters")
    end

    it "reads a stored definition that has none, or a bad value, as unset" do
      expect(described_class.use_when({})).to be_nil
      expect(described_class.use_when(nil)).to be_nil
      expect(described_class.use_when("use_when" => 5)).to be_nil
      expect(described_class.use_when("use_when" => "two\nlines")).to be_nil
      expect(described_class.use_when("use_when" => "x" * 300)).to be_nil
      expect(described_class.use_when("use_when" => "x" * 200)).to eq("x" * 200)
      expect(described_class.applies_to({})).to eq([])
      expect(described_class.applies_to(nil)).to eq([])
      expect(described_class.applies_to("applies_to" => %w[jira bogus])).to eq([])
      expect(described_class.applies_to("applies_to" => %w[jira])).to eq(%w[jira])
    end
  end

  describe "schema_version" do
    def versioned(line)
      <<~YAML
        #{line}
        title: Demo
        inputs:
          task: {description: What to build, required: true}
        steps:
          plan:
            prompt: Plan {{inputs.task}}.
            produces: [plan.md]
            gate: approve
          build:
            prompt: Build it.
      YAML
    end

    it "reads 0.1 as the same definition as no key and as the legacy 1" do
      current = parse(versioned("schema_version: 0.1"))

      expect(current.to_h).to eq(parse(versioned("")).to_h)
      expect(current.to_h).to eq(parse(versioned("schema_version: 1")).to_h)
      expect(current.to_h).not_to have_key("schema_version")
    end

    it "reads a quoted \"0.1\"" do
      expect(parse(versioned('schema_version: "0.1"')).to_h).to eq(parse(versioned("")).to_h)
    end

    it "takes the last of duplicate keys, as written" do
      expect(problems(versioned("schema_version: 0.1\nschema_version: 0.10"))).to eq(["schema_version must be one of 0.1, got 0.10"])
      expect(problems(versioned("schema_version: 0.10\nschema_version: 0.1"))).to eq([])
    end

    it "refuses a version it can't read as written, such as one from a merge key" do
      expect(problems(versioned("<<: {schema_version: 0.10}"))).to eq(["schema_version must be one of 0.1, got 0.1"])
    end

    {"2" => "2", "0.2" => "0.2", '"1.0"' => '"1.0"', "1.0" => "1.0", '"1"' => '"1"', "true" => "true", "" => "nil",
     "0.10" => "0.10", '"0.10"' => '"0.10"', ".1" => ".1", "01" => "01", "0x1" => "0x1"}.each do |written, shown|
      it "refuses schema_version #{written}" do
        expect(problems(versioned("schema_version: #{written}"))).to eq(["schema_version must be one of 0.1, got #{shown}"])
      end
    end
  end

  it "reports every problem in a file at once" do
    found = problems(<<~YAML)
      schema_version: 2
      id: other
      colour: red
      max_attempts: 0
      inputs:
        Task: {required: maybe, extra: 1}
      steps:
        Build:
          prompt: P
          prompt_file: p.md
        test:
          prompt: Uses {{inputs.nope}} and {{secret}}.
          produces: [../escape.md, /abs.md]
          status: {command: deploy}
          gate: human
          uses: [edit]
          on_fail: {goto: later, max: 0}
          context: new
          timeout: soon
          retries: 2
        later:
          prompt: ""
    YAML

    expect(found).to include(
      "the workflow has unknown key colour (known: schema_version, id, title, description, version, use_when, applies_to, extends, replace, inputs, include, instructions, max_attempts, stall, redeliver, budget, timeout, timeout_action, deny, permissions, require, hang_guard, needs, reviewers, steps)",
      "schema_version must be one of 0.1, got 2",
      "id must be \"demo\", the name of its file, got \"other\"",
      "max_attempts must be a whole number of 1 or more, got 0",
      "input name \"Task\" must be lowercase letters, digits and '_', starting with a letter",
      "input Task has unknown key extra (known: description, required, pattern)",
      "input Task: required must be true or false",
      "step id \"Build\" must be lowercase letters, digits, '-' and '_'",
      "step Build needs exactly one of prompt and prompt_file",
      "step test has unknown key retries (known: title, prompt, prompt_file, include, produces, status, gate, guard, require, uses, on_fail, context, timeout, on_timeout, max_attempts, review, after, execution_mode, skip_when, skip_reason, on_repeat, protect, before)",
      "step test: prompt uses {{inputs.nope}}, which nothing supplies (known: {{workspace}}, {{branch}}, {{artifacts}}, {{run}}, {{inputs.Task}})",
      "step test: prompt uses {{secret}}, which nothing supplies (known: {{workspace}}, {{branch}}, {{artifacts}}, {{run}}, {{inputs.Task}})",
      "step test: produces \"../escape.md\" must be a path under the run's artifacts directory",
      "step test: produces \"/abs.md\" must be a path under the run's artifacts directory",
      "step test: status command must be one of test, lint, got \"deploy\"",
      "step test: gate must be approve, got \"human\"",
      "step test: on_fail goto must name an earlier step (Build), got \"later\"",
      "step test: on_fail max must be a whole number of 1 or more, got 0",
      "step test: context must be one of fresh, continue, got \"new\"",
      "step later: prompt must be text, got \"\""
    )
    expect(found.grep(/uses: edit is not a resource a run can hold/).size).to eq(1)
    expect(found.grep(/step test: timeout: expected a duration/).size).to eq(1)
  end

  it "names the file and the problems in the error's message" do
    expect { parse("steps: []\n") }.to raise_error(Workspace::Error,
      "Workflow 'demo' (/defs/demo.yml) is not valid:\n  - steps must be a mapping of step id to step, with at least one step")
  end

  it "refuses a file that is not a YAML mapping, or not YAML" do
    expect(problems("- a\n- b\n")).to include("the file must be a YAML mapping")
    expect(problems("steps: [unclosed\n").first).to start_with("the file is not valid YAML")
  end

  it "refuses a status with both run and command, or neither" do
    expect(problems("steps:\n  a:\n    prompt: P\n    status: {run: x, command: test}\n")).to eq(["step a: status needs exactly one of run and command"])
    expect(problems("steps:\n  a:\n    prompt: P\n    status: {timeout: 5m}\n")).to eq(["step a: status needs exactly one of run and command"])
  end

  it "refuses a status timeout with no value, which would leave the check with no time limit" do
    expect(problems("steps:\n  a:\n    prompt: P\n    status: {run: x, timeout: }\n"))
      .to eq(["step a: status timeout must be a duration such as 90 or 20m, got nothing"])
  end

  it "refuses a prompt_file that is missing or empty" do
    Dir.mktmpdir("wf-def") do |dir|
      File.write(File.join(dir, "empty.md"), "  \n")
      path = File.join(dir, "demo.yml")

      expect(problems("steps:\n  a:\n    prompt_file: gone.md\n", path: path)).to eq(["step a: prompt_file #{File.join(dir, "gone.md")} can't be read (Errno::ENOENT)"])
      expect(problems("steps:\n  a:\n    prompt_file: empty.md\n", path: path)).to eq(["step a: prompt_file #{File.join(dir, "empty.md")} is empty"])
    end
  end

  describe "read by a process with no UTF-8 locale" do
    it "takes a definition and its prompt_file as UTF-8, however the text was tagged" do
      Dir.mktmpdir("wf-def") do |dir|
        File.write(File.join(dir, "plan.md"), "Écris le plan.\n", encoding: "UTF-8")
        yaml = "title: Café\ninstructions: Travaille sur {{inputs.task}}.\ninputs:\n  task: {}\nsteps:\n  a:\n    prompt_file: plan.md\n"

        definition = without_utf8_locale { parse(yaml.b, path: File.join(dir, "demo.yml")) }

        expect(definition.to_h).to include("title" => "Café", "instructions" => "Travaille sur {{inputs.task}}.")
        expect(definition.steps.first["prompt"]).to eq("Écris le plan.\n")
        expect(definition.steps.first["prompt"].encoding).to eq(Encoding::UTF_8)
        expect(definition.sha256).to eq(Digest::SHA256.hexdigest(yaml))
      end
    end

    it "reports a definition or a prompt_file whose bytes are not UTF-8 as a problem, in any locale" do
      Dir.mktmpdir("wf-def") do |dir|
        File.binwrite(File.join(dir, "cut.md"), "caf\xC3".b)
        path = File.join(dir, "demo.yml")

        [->(&block) { without_utf8_locale(&block) }, ->(&block) { block.call }].each do |locale|
          locale.call do
            expect(problems("title: caf\xC3\nsteps:\n  a:\n    prompt: P\n".b)).to include("the file is not valid UTF-8 text")
            expect(problems("steps:\n  a:\n    prompt_file: cut.md\n", path: path))
              .to eq(["step a: prompt_file #{File.join(dir, "cut.md")} is not valid UTF-8 text"])
          end
        end
      end
    end
  end

  it "refuses an on_fail in the first step, which has nowhere to go back to" do
    expect(problems("steps:\n  a:\n    prompt: P\n    on_fail: {goto: a}\n"))
      .to eq(["step a: on_fail goto must name an earlier step (there is none), got \"a\""])
  end

  describe ".render" do
    it "reads a value tagged with another encoding as UTF-8, so it joins the text, and replaces bytes that are not" do
      values = {"branch" => "fonctionnalité".b, "inputs.task" => (+"caf\xC3").force_encoding("US-ASCII")}

      text = described_class.render("Café: {{branch}} / {{inputs.task}}", values)

      expect(text).to eq("Café: fonctionnalité / caf\uFFFD")
      expect(values["branch"].encoding).to eq(Encoding::BINARY)
    end

    it "fills the placeholders it has a value for and leaves the rest as written" do
      text = described_class.render("Do {{inputs.task}} in {{ workspace }}; {{unknown}} stays.", "inputs.task" => "X-1", "workspace" => "app")

      expect(text).to eq("Do X-1 in app; {{unknown}} stays.")
    end
  end
  describe ".reads_plan?" do
    let(:catalog) do
      Workspace::WorkflowCatalog.new(config: Workspace::Config.new)
    end

    def preset(id)
      catalog.find(id).to_h
    end

    %w[rpiv rpiv-auto-approve rpiv-auto-approve-v2].each do |id|
      it "is true for #{id} at research, plan and implement, and false at verify" do
        definition = preset(id)

        %w[research plan implement].each do |step|
          expect(described_class.reads_plan?(definition, from: step)).to be(true), "#{id} at #{step}"
        end
        expect(described_class.reads_plan?(definition, from: "verify")).to be(false)
      end
    end

    %w[investigate explore pr-feedback bugfix].each do |id|
      it "is false for #{id}" do
        definition = preset(id)

        definition["steps"].each do |step|
          expect(described_class.reads_plan?(definition, from: step["id"])).to be(false)
        end
        expect(described_class.reads_plan?(definition, from: nil)).to be(false)
      end
    end

    it "counts every step for an unknown or nil from" do
      definition = preset("rpiv")

      expect(described_class.reads_plan?(definition, from: nil)).to be(true)
      expect(described_class.reads_plan?(definition, from: "nope")).to be(true)
    end

    it "is true at every step when the top-level include lists implementation-plan" do
      definition = parse("include: [implementation-plan]\nsteps:\n  a:\n    prompt: A.\n  b:\n    prompt: B.\n").to_h

      expect(described_class.reads_plan?(definition, from: "b")).to be(true)
    end

    it "is true for a plan_status require, and false for a definition that names neither" do
      with_proof = parse("steps:\n  a:\n    prompt: A.\n    require:\n      - plan_status: done\n").to_h
      neither = parse(minimal).to_h

      expect(described_class.reads_plan?(with_proof, from: "a")).to be(true)
      expect(described_class.reads_plan?(neither, from: "build")).to be(false)
    end
  end

  describe "require" do
    def step_require(text)
      parse("steps:\n  build:\n    prompt: Build it.\n    require:\n#{text.lines.map { |l| "      #{l}" }.join}").steps.first["require"]
    end

    it "reads the four proofs as one-key entries, kept in order" do
      list = step_require("- commits: 1\n- nonempty: implement.md\n- plan_status: done\n- tracked_clean: true\n")
      expect(list).to eq([{"commits" => 1}, {"nonempty" => "implement.md"}, {"plan_status" => "done"}, {"tracked_clean" => true}])
    end

    it "reads command, inbox_item and remote_unchanged" do
      list = step_require("- command: lint\n- inbox_item: \"verify:{{run}}\"\n- remote_unchanged: true\n")
      expect(list).to eq([{"command" => "lint"}, {"inbox_item" => "verify:{{run}}"}, {"remote_unchanged" => true}])
    end

    it "reads optional: beside command, in either order, storing command first" do
      expect(step_require("- command: lint\n  optional: true\n")).to eq([{"command" => "lint", "optional" => true}])
      reversed = step_require("- optional: true\n  command: lint\n")
      expect(reversed).to eq([{"command" => "lint", "optional" => true}])
      expect(reversed.first.keys).to eq(%w[command optional])
    end

    it "refuses optional: on its own, beside another proof, or with a value that is not true or false" do
      yaml = ->(entry) { "steps:\n  build:\n    prompt: B.\n    require:\n#{entry}" }
      expect(problems(yaml.call("      - optional: true\n"))).to include(a_string_matching(/optional/))
      expect(problems(yaml.call("      - commits: 1\n        optional: true\n"))).to include(a_string_matching(/may take optional: true beside it/))
      expect(problems(yaml.call("      - command: lint\n        optional: yes please\n"))).to include(a_string_matching(/optional must be true or false/))
      expect(problems(yaml.call("      - command: lint\n        optional: true\n        extra: 1\n"))).to include(a_string_matching(/each require entry/))
    end

    it "lists every bad value of the new proofs" do
      yaml = "inputs:\n  task: {}\nsteps:\n  build:\n    prompt: B.\n    require:\n      - command: deploy\n      - inbox_item: \"a b\"\n      - remote_unchanged: false\n"
      expect(problems(yaml)).to include(
        "step build: require command must be test or lint, got \"deploy\"",
        /step build: require inbox_item must be a dedupe key of 1 to 200 letters.*got "a b"/,
        "step build: require remote_unchanged must be true, got false"
      )
      yaml = "steps:\n  build:\n    prompt: B.\n    require:\n      - inbox_item: \"x:{{branch}}:{{inputs.nope}}\"\n"
      expect(problems(yaml)).to include(/require inbox_item uses \{\{branch\}\}, which it can't fill in/, /require inbox_item uses \{\{inputs.nope\}\}/)
    end

    it "accepts inputs in an inbox_item key" do
      yaml = "inputs:\n  task: {}\nsteps:\n  build:\n    prompt: B.\n    require:\n      - inbox_item: \"k:{{inputs.task}}\"\n"
      expect(parse(yaml).steps.first["require"]).to eq([{"inbox_item" => "k:{{inputs.task}}"}])
    end

    describe "exec" do
      def exec_yaml(*entries)
        "inputs:\n  task: {}\nsteps:\n  build:\n    prompt: B.\n    require:\n#{entries.map { |e| "      - #{e}\n" }.join}"
      end

      it "stores the argv and the timeout in seconds" do
        list = parse(exec_yaml("exec: \"script/check --task '{{inputs.task}}' -- {{changed.files}}\"\n        timeout: 10m")).steps.first["require"]
        expect(list).to eq([{"exec" => ["script/check", "--task", "{{inputs.task}}", "--", "{{changed.files}}"], "timeout" => 600}])
        expect(list.first.keys.first).to eq("exec")
      end

      it "defaults the timeout to 5 minutes" do
        expect(parse(exec_yaml("exec: script/check")).steps.first["require"]).to eq([{"exec" => ["script/check"], "timeout" => 300}])
      end

      it "accepts two exec entries" do
        list = parse(exec_yaml("exec: a one", "exec: b two")).steps.first["require"]
        expect(list.map { |e| e["exec"] }).to eq([%w[a one], %w[b two]])
      end

      it "refuses what the argv check refuses, each as a problem" do
        expect(problems(exec_yaml("exec: \"check 'oops\""))).to include(/step build: require exec has an unbalanced quote/)
        expect(problems(exec_yaml("exec: \"check {{nope}}\""))).to include(/require exec uses \{\{nope\}\}/)
        expect(problems(exec_yaml("exec: \"check x{{changed.files}}\""))).to include(/require exec uses \{\{changed.files\}\} inside the word/)
        expect(problems(exec_yaml("exec: \"{{checkout}}/check\""))).to include(/require exec has \{\{checkout\}\} in the program/)
        expect(problems(exec_yaml("exec: 5"))).to include(/require exec must be a program and its arguments as one string/)
      end

      it "refuses optional: beside exec" do
        expect(problems(exec_yaml("exec: check\n        optional: true"))).to include(/require exec does not take optional:/)
      end

      it "refuses a bad timeout and one over 2 hours, and takes 2h" do
        expect(problems(exec_yaml("exec: check\n        timeout: soon"))).to include(/require exec timeout/)
        expect(problems(exec_yaml("exec: check\n        timeout: 3h"))).to include(/require exec timeout must be at most 2h/)
        expect(parse(exec_yaml("exec: check\n        timeout: 2h")).steps.first["require"]).to eq([{"exec" => ["check"], "timeout" => 7200}])
      end

      it "refuses a timeout with nothing after it" do
        expect(problems(exec_yaml("exec: check\n        timeout:"))).to include(/require exec timeout must be a duration such as 10m/)
        expect(problems(exec_yaml("exec: check\n        timeout: ~"))).to include(/require exec timeout must be a duration such as 10m/)
      end

      it "refuses a timeout of 0 or below" do
        expect(problems(exec_yaml("exec: check\n        timeout: 0"))).to include(/require exec timeout: must be greater than 0/)
        expect(problems(exec_yaml("exec: check\n        timeout: -5"))).to include(/require exec timeout/)
      end

      it "rounds a fractional timeout up to whole seconds" do
        expect(parse(exec_yaml("exec: check\n        timeout: 1.5")).steps.first["require"]).to eq([{"exec" => ["check"], "timeout" => 2}])
      end

      it "reports a bad exec and a bad timeout in one entry" do
        found = problems(exec_yaml("exec: \"check 'oops\"\n        timeout: soon"))
        expect(found).to include(/require exec has an unbalanced quote/, /require exec timeout/)
      end

      it "parses beside another proof and keeps the order" do
        list = parse(exec_yaml("commits: 1", "exec: check\n        timeout: 1m", "nonempty: x")).steps.first["require"]
        expect(list.map { |e| e.keys.first }).to eq(%w[commits exec nonempty])
        expect(list[1]).to eq({"exec" => ["check"], "timeout" => 60})
      end

      it "refuses a key beside exec other than timeout" do
        expect(problems(exec_yaml("exec: check\n        extra: 1"))).to include(/require exec takes only timeout:/)
      end

      it "counts as proof, so the step is not warned about" do
        expect(parse(exec_yaml("exec: check")).warnings).to eq([])
      end
    end

    it "defaults to an empty list" do
      expect(parse(minimal).steps.first["require"]).to eq([])
    end

    it "counts as proof, so the step is not warned about" do
      expect(parse("steps:\n  build:\n    prompt: B.\n    require: [{tracked_clean: true}]\n").warnings).to eq([])
      expect(parse("steps:\n  build:\n    prompt: B.\n    require: []\n").warnings.size).to eq(1)
    end

    it "lists every bad entry at once" do
      yaml = "steps:\n  build:\n    prompt: B.\n    require:\n      - commits: 0\n      - commits: 2\n      - nonempty: ../x\n      - nonempty: /abs\n" \
             "      - plan_status: finished\n      - tracked_clean: false\n      - bogus: 1\n      - {commits: 1, nonempty: a}\n      - just\n"
      expect(problems(yaml)).to include(
        "step build: require commits must be a whole number from 1 to 1000, got 0",
        "step build: require commits is listed twice",
        "step build: require nonempty must be a path under the run's artifacts directory, got \"../x\"",
        "step build: require nonempty must be a path under the run's artifacts directory, got \"/abs\"",
        "step build: require plan_status must be active, paused, done, got \"finished\"",
        "step build: require tracked_clean must be true, got false",
        "step build: require \"bogus\" is not a proof (known: commits, nonempty, plan_status, tracked_clean, command, inbox_item, remote_unchanged, exec)",
        /each require entry must be one proof/
      )
    end

    it "refuses a nonempty path with a control character or a non-normal form" do
      ["a//b", "./x", "a/./x", "x/", " x", "x ", "a/ b", "a\u0000b", "a\nb", "~x", "a/..", " "].each do |path|
        yaml = "steps:\n  build:\n    prompt: B.\n    require:\n      - nonempty: #{path.to_json}\n"
        expect(problems(yaml)).to include(/require nonempty must be a path under the run's artifacts directory/), "expected #{path.inspect} refused"
      end
      ["x.md", "sub/x.md", "a b/c.md"].each do |path|
        expect(problems("steps:\n  build:\n    prompt: B.\n    require:\n      - nonempty: #{path.to_json}\n")).to eq([])
      end
    end

    it "refuses a require that is not a list" do
      expect(problems("steps:\n  build:\n    prompt: B.\n    require: {commits: 1}\n")).to eq(["step build: require must be a list of proofs such as - commits: 1, got {\"commits\" => 1}"])
    end
  end

  describe "reviewers and a step's review" do
    let(:reviewers) { "reviewers:\n  skeptic:\n    prompt: Doubt {{review.subject}} at {{review.revision}}.\n  fan:\n    title: Fan\n    prompt: Like it.\n    include: [plan-review]\n    parallel: false\n" }

    def with_review(review, extra = "")
      "#{reviewers}#{extra}steps:\n  plan:\n    prompt: P\n#{review}"
    end

    it "parses reviewers with their defaults and a bare list as from" do
      definition = parse(with_review("    review: [skeptic, fan]\n"))
      expect(definition.to_h["reviewers"]).to eq(
        "skeptic" => {"title" => "skeptic", "prompt" => "Doubt {{review.subject}} at {{review.revision}}.", "include" => [], "parallel" => true, "scope" => "step"},
        "fan" => {"title" => "Fan", "prompt" => "Like it.", "include" => ["plan-review"], "parallel" => false, "scope" => "step"}
      )
      expect(definition.steps[0]["review"]).to eq(
        "from" => %w[skeptic fan], "need" => 2, "must" => [], "subject" => nil, "revision" => nil, "max_rounds" => 6,
        "timeout" => 1800, "uses" => [], "context" => "fresh", "notify" => true
      )
      expect(described_class.reviewers(definition.to_h).keys).to eq(%w[skeptic fan])
      expect(described_class.review(definition.steps[0])).to eq(definition.steps[0]["review"])
    end

    it "parses a full mapping" do
      review = "    review:\n      from: [skeptic, fan]\n      need: 1\n      must: [skeptic]\n      subject: the plan, see {{artifacts}}/research.md and round {{review.round}}\n      revision: echo hi\n      max_rounds: 3\n      timeout: 10m\n      uses: [test-db]\n      context: continue\n      notify: false\n"
      expect(parse(with_review(review)).steps[0]["review"]).to include(
        "need" => 1, "must" => ["skeptic"], "revision" => "echo hi", "max_rounds" => 3, "timeout" => 600, "uses" => ["test-db"], "context" => "continue", "notify" => false
      )
    end

    it "reads absence as none, so a definition stored before the keys loads" do
      definition = parse(minimal)
      expect(definition.to_h).not_to have_key("reviewers")
      expect(definition.steps[0]).not_to have_key("review")
      expect(described_class.reviewers({"steps" => []})).to eq({})
      expect(described_class.reviewers(nil)).to eq({})
      expect(described_class.review({"id" => "x"})).to be_nil
      expect(described_class.review({"review" => {"from" => []}})).to be_nil
      stored = JSON.parse(File.read(File.join(PROJECT_ROOT, "spec/fixtures/workflow_runs/legacy_minimal.json")))
      expect(described_class.reviewers(stored["definition"])).to eq({})
    end

    it "calls a step's review direct only for exactly one reviewer that names a model" do
      step = ->(from) { {"id" => "plan", "review" => {"from" => from}} }
      definition = {"reviewers" => {"skeptic" => {"model" => "sonnet"}, "fan" => {"model" => "sonnet"}, "plain" => {}, "blank" => {"model" => ""}}}

      expect(described_class.direct_review?(definition, step.call(%w[skeptic]))).to be(true)
      expect(described_class.direct_review?(definition, step.call(%w[skeptic fan]))).to be(false)
      expect(described_class.direct_review?(definition, step.call(%w[plain]))).to be(false)
      expect(described_class.direct_review?(definition, step.call(%w[blank]))).to be(false)
      expect(described_class.direct_review?(definition, step.call(%w[missing]))).to be(false)
      expect(described_class.direct_review?(definition, {"id" => "plan"})).to be(false)
      expect(described_class.direct_review?(nil, step.call(%w[skeptic]))).to be(false)
    end

    it "counts review as a proof" do
      expect(parse(with_review("    review: [skeptic]\n")).warnings.map { |w| w["code"] }).not_to include("step_without_proof")
      expect(parse(with_review("    review: {from: [skeptic]}\n")).warnings.map { |w| w["code"] }).not_to include("step_without_proof")
    end

    it "refuses an unknown reviewer, a repeat, and need or must that don't fit" do
      expect(problems(with_review("    review: [skeptic, ghost]\n"))).to include(a_string_matching(/step plan: review names unknown reviewer ghost \(known: skeptic, fan\)/))
      expect(problems("steps:\n  plan:\n    prompt: P\n    review: [a]\n")).to include(a_string_matching(/unknown reviewer a \(known: none/))
      expect(problems(with_review("    review: [skeptic, skeptic]\n"))).to include(a_string_matching(/lists skeptic more than once/))
      expect(problems(with_review("    review: {from: [skeptic], need: 2}\n"))).to include(a_string_matching(/need is 2, more than the 1 reviewer in from/))
      expect(problems(with_review("    review: {from: [skeptic, fan], need: 0}\n"))).to include(a_string_matching(/need must be a whole number of 1 or more/))
      expect(problems(with_review("    review: {from: [skeptic], must: [fan]}\n"))).to include(a_string_matching(/must lists fan, which is not in from/))
      expect(problems(with_review("    review: {from: [skeptic, fan], need: 1, must: [skeptic, fan]}\n"))).to include(a_string_matching(/need is 1, fewer than the 2 reviewers in must/))
    end

    it "refuses a bad shape, key, value or an empty review" do
      expect(problems(with_review("    review: {}\n"))).to include(a_string_matching(/review must be a list of reviewer names or a mapping with from/))
      expect(problems(with_review("    review: []\n"))).to include(a_string_matching(/review must be a list/))
      expect(problems(with_review("    review: skeptic\n"))).to include(a_string_matching(/review must be a list/))
      expect(problems(with_review("    review: {from: [skeptic], bogus: 1}\n"))).to include(a_string_matching(/unknown key bogus/))
      expect(problems(with_review("    review: {need: 1}\n"))).to include(a_string_matching(/review from must be a list/))
      expect(problems(with_review("    review: {from: [skeptic], max_rounds: 0}\n"))).to include(a_string_matching(/max_rounds must be a whole number from 1 to 50/))
      expect(problems(with_review("    review: {from: [skeptic], timeout: soon}\n"))).to include(a_string_matching(/review timeout/))
      expect(problems(with_review("    review: {from: [skeptic], context: never}\n"))).to include(a_string_matching(/review context must be one of/))
      expect(problems(with_review("    review: {from: [skeptic], notify: maybe}\n"))).to include(a_string_matching(/notify must be true or false/))
      expect(problems(with_review("    review: {from: [skeptic], uses: [edit]}\n"))).to include(a_string_matching(/step plan: review: uses: edit is not a resource a run can hold; it is taken by the agent that edits/))
    end

    it "reports an invalid from once, without a bogus need problem" do
      ["foo", "[]", "[Bad]"].each do |from|
        found = problems(with_review("    review: {from: #{from}}\n"))
        expect(found).to eq(["step plan: review from must be a list of reviewer names, got #{YAML.safe_load(from).inspect}"])
      end
      expect(problems(with_review("    review: {from: foo, need: 2}\n")).grep(/need/)).to eq([])
    end

    it "reports a repeat in must as a repeat" do
      found = problems(with_review("    review: {from: [skeptic, fan], need: 2, must: [skeptic, skeptic]}\n"))
      expect(found).to eq(["step plan: review must lists skeptic more than once"])
    end

    it "refuses a null on every key that has a default, and reads a null subject or revision as none" do
      %w[need must max_rounds timeout notify context uses].each do |key|
        found = problems(with_review("    review: {from: [skeptic], #{key}: ~}\n"))
        expect(found).to include(a_string_matching(/review #{key} .*got nothing/)), "#{key}: #{found.inspect}"
      end
      review = parse(with_review("    review: {from: [skeptic], subject: ~, revision: ~}\n")).steps[0]["review"]
      expect(review).to include("subject" => nil, "revision" => nil)
      expect(problems("reviewers:\n  a: {prompt: x, parallel: ~}\n#{minimal}")).to include(a_string_matching(/parallel must be true or false, got nothing/))
    end

    it "reads a reviewer's optional model, left out of the stored entry when absent, and refuses a value that is no model id" do
      model = ->(value) { parse("reviewers:\n  a: {prompt: x, model: #{value}}\n#{minimal}").to_h["reviewers"]["a"] }
      expect(model.call("claude-opus-5-5")["model"]).to eq("claude-opus-5-5")
      expect(model.call("\"claude-opus-5-5[1m]\"")["model"]).to eq("claude-opus-5-5[1m]")
      expect(parse("reviewers:\n  a: {prompt: x}\n#{minimal}").to_h["reviewers"]["a"]).not_to have_key("model")
      ["~", "1", "\"\"", "\"--model\"", "\"opus; rm -rf x\"", "\"op us\"", "\"$(id)\"", "\"-x\"", "\"#{"a" * 101}\""].each do |bad|
        expect(problems("reviewers:\n  a: {prompt: x, model: #{bad}}\n#{minimal}")).to include(a_string_matching(/reviewer a: model must be a model id/))
      end
    end

    it "reads a reviewer's scope: step, any, or the rule as text, its placeholders checked as the prompt's" do
      scoped = ->(value) { parse("reviewers:\n  a: {prompt: x, scope: #{value}}\n#{minimal}").to_h["reviewers"]["a"]["scope"] }
      expect(scoped.call("step")).to eq("step")
      expect(scoped.call("any")).to eq("any")
      expect(scoped.call("\"  Block only on injection at {{review.revision}}.  \"")).to eq("Block only on injection at {{review.revision}}.")
      expect(problems("reviewers:\n  a: {prompt: x, scope: \"{{inputs.nope}}\"}\n#{minimal}")).to include(a_string_matching(/reviewer a: scope.*inputs\.nope/))
      expect(problems("reviewers:\n  a: {prompt: x, scope: ~}\n#{minimal}")).to include("reviewer a: scope must be step or any, or the rule as text, got nothing")
      expect(problems("reviewers:\n  a: {prompt: x, scope: 1}\n#{minimal}")).to include(a_string_matching(/reviewer a: scope must be step or any.*got 1/))
      expect(problems("reviewers:\n  a: {prompt: x, scope: \" \"}\n#{minimal}")).to include(a_string_matching(/reviewer a: scope must be/))
    end

    it "refuses the reviewer name summary, which would be the engine's summary.md" do
      expect(problems("reviewers:\n  summary: {prompt: x}\n#{minimal}")).to include("reviewer name summary is reserved: its verdict file would be the engine's summary.md")
      expect { parse("reviewers:\n  summary: {prompt: x}\n#{minimal}") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
    end

    it "refuses a reviewer whose prompt is null" do
      expect(problems("reviewers:\n  a: {prompt: ~}\n#{minimal}")).to include("reviewer a: prompt must be text, got nothing")
      expect(problems("reviewers:\n  a: {prompt: ~, prompt_file: ~}\n#{minimal}")).not_to be_empty
    end

    it "refuses a bad reviewers mapping" do
      expect(problems("reviewers: [a]\n#{minimal}")).to include(a_string_matching(/reviewers must be a mapping/))
      expect(problems("reviewers:\n  Bad-Name:\n    prompt: x\n#{minimal}")).to include(a_string_matching(/reviewer name "Bad-Name" must be lowercase/))
      expect(problems("reviewers:\n  a: nope\n#{minimal}")).to include(a_string_matching(/reviewer a must be a mapping/))
      expect(problems("reviewers:\n  a: {title: T}\n#{minimal}")).to include(a_string_matching(/reviewer a needs exactly one of prompt and prompt_file/))
      expect(problems("reviewers:\n  a: {prompt: x, prompt_file: y}\n#{minimal}")).to include(a_string_matching(/exactly one of prompt and prompt_file/))
      expect(problems("reviewers:\n  a: {prompt: x, agent: claude}\n#{minimal}")).to include(a_string_matching(/reviewer a has unknown key agent/))
      expect(problems("reviewers:\n  a: {prompt: x, parallel: 1}\n#{minimal}")).to include(a_string_matching(/parallel must be true or false/))
    end

    it "reads a reviewer's prompt_file beside the definition" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "skeptic.md"), "Doubt {{review.previous}}.\n")
        definition = described_class.parse("reviewers:\n  s: {prompt_file: skeptic.md}\n#{minimal}", id: "demo", source: "global", path: File.join(dir, "demo.yml"))
        expect(definition.to_h["reviewers"]["s"]["prompt"]).to eq("Doubt {{review.previous}}.\n")
      end
    end

    it "allows the review placeholders only in a reviewer's prompt and a review subject" do
      expect(problems("reviewers:\n  a: {prompt: 'x {{review.nope}}'}\n#{minimal}")).to include(a_string_matching(/reviewer a: prompt uses \{\{review.nope\}\}.*review.verdict_path/))
      expect(problems("steps:\n  build:\n    prompt: 'see {{review.round}}'\n")).to include(a_string_matching(/step build: prompt uses \{\{review.round\}\}/))
      expect(problems("instructions: '{{review.subject}}'\n#{minimal}")).to include(a_string_matching(/instructions uses \{\{review.subject\}\}/))
      expect(problems(with_review("    review: {from: [skeptic], subject: 'x {{review.subject}}'}\n"))).to include(a_string_matching(/review subject uses \{\{review.subject\}\}/))
      expect(problems(with_review("    review: {from: [skeptic], subject: 'x {{inputs.nope}}'}\n"))).to include(a_string_matching(/review subject uses \{\{inputs.nope\}\}/))
    end

    it "keeps reviewers in the stored copy" do
      stored = JSON.parse(JSON.generate(parse(with_review("    review: [skeptic]\n")).to_h))
      expect(stored["reviewers"].keys).to eq(%w[skeptic fan])
      expect(stored["steps"][0]["review"]["from"]).to eq(["skeptic"])
    end
  end
  describe "review round warnings" do
    def warned(yaml, code)
      parse(yaml).warnings.select { |w| w["code"] == code }
    end

    def reviewed(run_cap: 10, cap: nil, rounds: 3, extra: "")
      "max_attempts: #{run_cap}\nreviewers:\n  skeptic:\n    prompt: Doubt\nsteps:\n  a:\n    prompt: P\n    produces: [a.md]\n#{"    max_attempts: #{cap}\n" if cap}    review: {from: [skeptic], max_rounds: #{rounds}}\n  b:\n    prompt: Q\n    produces: [b.md]\n#{extra}"
    end

    it "warns when max_rounds reaches the step's own cap" do
      expect(warned(reviewed(cap: 3), "review_rounds_reach_step_attempts")).to match([include("step" => "a", "message" => /max_rounds: 3.*max_attempts: 3.*Set the step.s max_attempts: 4 or review.max_rounds: 2/)])
      expect(warned(reviewed(cap: 4), "review_rounds_reach_step_attempts")).to eq([])
      expect(warned(reviewed, "review_rounds_reach_step_attempts")).to eq([])
    end

    it "warns when the run's cap leaves fewer attempts than max_rounds" do
      expect(warned(reviewed(run_cap: 3), "review_rounds_exceed_run_attempts")).to match([include("step" => "a", "message" => /max_rounds: 3.*max_attempts: 3 leaves 2 attempts.*max_attempts: 4 or review.max_rounds: 2/)])
      expect(warned(reviewed(run_cap: 4), "review_rounds_exceed_run_attempts")).to eq([])
    end

    it "counts the review rounds of a step inside an on_fail loop" do
      loop_text = reviewed(run_cap: 7, extra: "    on_fail: {goto: a, max: 2}\n")
      expect(warned(loop_text, "on_fail_exceeds_max_attempts")).to match([include("step" => "b", "message" => /if every review round is used.*each retry runs 4 attempts again.*Raise max_attempts to 9/)])
      expect(warned(loop_text.sub("max_rounds: 3", "max_rounds: 1"), "on_fail_exceeds_max_attempts")).to eq([])
    end
    it "words an on_fail count with a reviewed step as the worst case, and counts research, a reviewed plan and implement by hand" do
      yaml = "max_attempts: 8\nreviewers:\n  skeptic:\n    prompt: D\nsteps:\n  research:\n    prompt: R\n    produces: [r.md]\n  plan:\n    prompt: P\n    produces: [p.md]\n    review: {from: [skeptic], max_rounds: 3}\n  implement:\n    prompt: I\n    produces: [i.md]\n    on_fail: {goto: plan, max: 2}\n"
      found = parse(yaml).warnings.select { |w| w["code"] == "on_fail_exceeds_max_attempts" }
      expect(found).to match([include("message" => /lets only 1 of those retries start if every review round is used \(the step then fails first on attempt 5, and each retry runs 4 attempts again\).*Raise max_attempts to 10/)])
    end

    it "names the values to set for the default max_rounds and max_attempts" do
      yaml = "reviewers:\n  skeptic:\n    prompt: D\nsteps:\n  a:\n    prompt: P\n    produces: [a.md]\n    review: [skeptic]\n  b:\n    prompt: Q\n    produces: [b.md]\n"
      expect(parse(yaml).warnings.select { |w| w["code"] == "review_rounds_exceed_run_attempts" }).to match([include("message" => /set max_attempts: 7 or review.max_rounds: 5/i)])
    end

    it "has no extends notes, and no warning from them, for a definition that extends nothing" do
      expect(parse("steps:\n  a:\n    prompt: P\n    produces: [a.md]\n").warnings).to eq([])
    end
  end

  describe "fan_out groups" do
    def grouped(siblings, group_extra: "", after: "", before: "  plan:\n    prompt: P\n    produces: [plan.md]\n", top: "")
      body = siblings.map { |id, extra| "      #{id}:\n        prompt: P\n        produces: [#{id}.md]\n#{extra}" }.join
      "#{top}steps:\n#{before}  checks:\n    title: Checks\n#{group_extra}    fan_out:\n#{body}#{after}"
    end

    let(:report) { "  report:\n    prompt: P\n    produces: [report.md]\n" }

    it "flattens the siblings at the group's place, each tagged with the group's id" do
      definition = parse(grouped([["lint"], ["test"]], after: report))
      expect(definition.steps.map { |step| [step["id"], step["group"]] }).to eq([["plan", nil], ["lint", "checks"], ["test", "checks"], ["report", nil]])
      expect(definition.to_h["groups"]).to eq("checks" => {"title" => "Checks", "checkout" => "shared", "on_fail" => "stop", "steps" => %w[lint test]})
    end

    it "gives each sibling an ordinary step's defaults, plus its resolved execution mode" do
      sibling = parse(grouped([["lint"]])).steps[1]
      plain = parse("steps:\n  lint:\n    prompt: P\n    produces: [lint.md]\n").steps.first
      expect(sibling).to eq(plain.merge("group" => "checks", "execution_mode" => "subagents"))
    end

    it "tags the siblings the way a run's placement rule reads them" do
      hash = {"definition" => parse(grouped([["lint"], ["test"]])).to_h}
      expect(Workspace::WorkflowRun.step_scoped?(hash, "lint")).to be(true)
      expect(Workspace::WorkflowRun.step_scoped?(hash, "plan")).to be(false)
    end

    it "leaves groups out of to_h, and the steps as they were, for a definition with none" do
      expect(parse(minimal).to_h).not_to have_key("groups")
      expect(parse(minimal).steps.first).not_to have_key("group")
    end

    it "parses the fan_out fixture" do
      text = File.read(File.join(PROJECT_ROOT, "spec", "fixtures", "workflows", "fan_out.yml"))
      definition = parse(text, id: "fan_out", path: nil)
      expect(definition.steps.map { |step| step["id"] }).to eq(%w[plan lint test docs report])
      expect(described_class.group_steps(definition.to_h)).to eq("checks" => %w[lint test docs])
      expect(definition.steps.map { |step| step["on_fail"] }.uniq).to eq([nil])
    end

    it "answers a step's siblings, and nil for a step in no group or one it does not have" do
      definition = parse(File.read(File.join(PROJECT_ROOT, "spec", "fixtures", "workflows", "fan_out.yml")), id: "fan_out", path: nil).to_h
      expect(described_class.siblings_of(definition, "test")).to eq(%w[lint test docs])
      expect(described_class.siblings_of(definition, "plan")).to be_nil
      expect(described_class.siblings_of(definition, "ghost")).to be_nil
      expect(described_class.siblings_of(definition, nil)).to be_nil
    end

    it "refuses a sibling id another step already has, in or out of the group" do
      expect(problems(grouped([["plan"]]))).to include("step checks: fan_out step plan has the id of another step; step ids must be unique")
      expect(problems(grouped([["checks"]]))).to include(a_string_matching(/fan_out step checks has the id of another step/))
      expect(problems(grouped([["report"]], after: report))).to include(a_string_matching(/fan_out step report has the id of another step/))
    end

    it "refuses a sibling id that is not a step id" do
      expect(problems(grouped([["Bad.id"]]))).to include(a_string_matching(/step id "Bad.id" must be/))
    end

    it "refuses a group id that is not a step id" do
      expect(problems("steps:\n  Bad.group:\n    fan_out:\n      lint:\n        prompt: P\n        produces: [lint.md]\n"))
        .to include(a_string_matching(/\Astep id "Bad.group" must be/))
    end

    describe "with two groups" do
      def two_groups(second)
        "steps:\n  first:\n    fan_out:\n      lint:\n        prompt: P\n        produces: [lint.md]\n" \
          "  second:\n    fan_out:\n#{second}"
      end

      it "refuses a sibling id a sibling of the other group already has" do
        expect(problems(two_groups("      lint:\n        prompt: P\n        produces: [lint.md]\n")))
          .to include("step second: fan_out step lint has the id of another step; step ids must be unique")
      end

      it "refuses a sibling's goto to a sibling of the other group" do
        second = "      test:\n        prompt: P\n        produces: [test.md]\n        on_fail: {goto: lint}\n"
        expect(problems(two_groups(second)))
          .to eq(["step test: on_fail goto must name an earlier step of its fan_out group second (there is none); a sibling's goto can't leave the group (to go back further, put on_fail: goto on group second), got \"lint\""])
      end
    end

    it "refuses a fan_out that is not a mapping of steps" do
      expect(problems("steps:\n  checks:\n    fan_out: [lint, test]\n")).to include("step checks: fan_out must be a mapping of sibling step id to step, with at least one step")
      expect(problems("steps:\n  checks:\n    fan_out: {}\n")).to include(a_string_matching(/fan_out must be a mapping/))
    end

    describe "execution_mode" do
      it "stores the group's mode when set, and leaves the key out when not" do
        expect(parse(grouped([["lint"]], group_extra: "    execution_mode: subagents\n")).to_h["groups"]["checks"])
          .to include("execution_mode" => "subagents")
        expect(parse(grouped([["lint"]], group_extra: "    execution_mode: process_separation\n")).to_h["groups"]["checks"])
          .to include("execution_mode" => "process_separation")
        expect(parse(grouped([["lint"]])).to_h["groups"]["checks"]).not_to have_key("execution_mode")
      end

      it "refuses a mode that is not one of the two" do
        expect(problems(grouped([["lint"]], group_extra: "    execution_mode: threads\n")))
          .to include('step checks: execution_mode must be subagents or process_separation, got "threads"')
        expect(problems(grouped([["lint"]], group_extra: "    execution_mode: 1\n")))
          .to include(a_string_matching(/execution_mode must be subagents or process_separation, got 1/))
      end

      it "refuses a sibling's timeout: naming the sibling that has it, and skips the check for a bad mode" do
        siblings = [["lint"], ["test", "        timeout: 5m\n"]]
        expect(problems(grouped(siblings, group_extra: "    execution_mode: subagents\n")))
          .to include(a_string_matching(/\Astep test \(in fan_out group checks\): a sibling that runs as a sub-agent of the run's pane can't take timeout:/))
        # A mode nothing validates still resolves to the default, which refuses the sibling's timeout: too.
        expect(problems(grouped(siblings, group_extra: "    execution_mode: threads\n")))
          .to include(a_string_matching(/execution_mode must be subagents or process_separation, got "threads"/))
          .and include(a_string_matching(/step test \(in fan_out group checks\): a sibling that runs as a sub-agent of the run's pane can't take timeout:/))
      end

      it "reads a sibling with no resolved mode as today's per-pane sibling, and a resolved one by its mode" do
        # A run stored before the key existed has siblings without a resolved mode: they keep today's per-pane
        # behavior.
        expect(described_class.subagent_sibling?("id" => "lint", "group" => "checks")).to be(false)
        expect(described_class.subagent_sibling?("id" => "lint", "group" => "checks", "execution_mode" => "subagents")).to be(true)
        expect(described_class.subagent_sibling?("id" => "lint", "group" => "checks", "execution_mode" => "process_separation")).to be(false)
        expect(described_class.subagent_sibling?("id" => "lint", "execution_mode" => "subagents")).to be(false)
        expect(described_class.subagent_sibling?(nil)).to be(false)
      end

      it "refuses a sibling's timeout: under a subagents group, and accepts it under process_separation" do
        sibling = [["lint", "        timeout: 5m\n"]]
        expect(problems(grouped(sibling, group_extra: "    execution_mode: subagents\n")))
          .to include(a_string_matching(/\Astep lint \(in fan_out group checks\): a sibling that runs as a sub-agent of the run's pane can't take timeout:/))
        expect(problems(grouped(sibling, group_extra: "    execution_mode: process_separation\n"))).to be_empty
      end

      describe "per-sibling override" do
        it "records the sibling's own mode when it sets one, and the group's resolved mode when it does not" do
          overridden = parse(grouped([["lint", "        execution_mode: process_separation\n"]], group_extra: "    execution_mode: subagents\n")).steps[1]
          expect(overridden["execution_mode"]).to eq("process_separation")
          inheriting = parse(grouped([["lint"]], group_extra: "    execution_mode: subagents\n")).steps[1]
          expect(inheriting["execution_mode"]).to eq("subagents")
        end

        it "refuses a sibling mode that is not one of the two" do
          found = problems(grouped([["lint", "        execution_mode: threads\n"]], group_extra: "    execution_mode: subagents\n"))
          expect(found).to include('step lint: execution_mode must be subagents or process_separation, got "threads"')
        end

        it "refuses context: on a subagent sibling, and accepts it on a process_separation sibling" do
          expect(problems(grouped([["lint", "        context: continue\n"]], group_extra: "    execution_mode: subagents\n")))
            .to include(a_string_matching(/\Astep lint: a sibling that runs as a sub-agent of the run's pane can't set context:/))
          expect(problems(grouped([["lint", "        context: continue\n"]], group_extra: "    execution_mode: process_separation\n"))).to be_empty
          expect(problems(grouped([["lint", "        context: continue\n        execution_mode: process_separation\n"]], group_extra: "    execution_mode: subagents\n")))
            .to be_empty
        end

        it "lets a process_separation sibling inside a subagents group keep its timeout:" do
          sibling = [["lint", "        timeout: 5m\n        execution_mode: process_separation\n"]]
          expect(problems(grouped(sibling, group_extra: "    execution_mode: subagents\n"))).to be_empty
        end

        it "refuses execution_mode: on a step outside every group" do
          expect(problems("steps:\n  lint:\n    prompt: P\n    produces: [lint.md]\n    execution_mode: subagents\n"))
            .to include(a_string_matching(/\Astep lint: execution_mode only applies to a fan_out sibling/))
        end
      end
    end

    describe "goto scoping" do
      it "lets a sibling go back to an earlier sibling" do
        definition = parse(grouped([["lint"], ["test", "        on_fail: {goto: lint, max: 2}\n"]]))
        expect(definition.steps[2]["on_fail"]).to include("goto" => "lint", "max" => 2)
      end

      it "refuses a sibling's goto to the group's preceding step" do
        expect(problems(grouped([["lint"], ["test", "        on_fail: {goto: plan}\n"]])))
          .to include("step test: on_fail goto must name an earlier step of its fan_out group checks (lint); a sibling's goto can't leave the group (to go back further, put on_fail: goto on group checks), got \"plan\"")
      end

      it "refuses a first sibling's goto, which has no earlier sibling" do
        expect(problems(grouped([["lint", "        on_fail: {goto: plan}\n"]]))).to include(a_string_matching(/earlier step of its fan_out group checks \(there is none\)/))
      end

      it "refuses a sibling's goto to a later sibling" do
        expect(problems(grouped([["lint", "        on_fail: {goto: test}\n"], ["test"]]))).to include(a_string_matching(/step lint: on_fail goto must name an earlier step of its fan_out group/))
      end

      it "refuses a goto from a step after the group into a sibling" do
        after = "  report:\n    prompt: P\n    produces: [report.md]\n    on_fail: {goto: lint}\n"
        expect(problems(grouped([["lint"], ["test"]], after: after)))
          .to eq(["step report: on_fail goto lint goes into fan_out group checks, which a step outside the group can't do yet; name a step outside every group"])
      end

      it "still lets a step after the group go back to a step before it" do
        after = "  report:\n    prompt: P\n    produces: [report.md]\n    on_fail: {goto: plan}\n"
        expect(parse(grouped([["lint"]], after: after)).steps.last["on_fail"]).to include("goto" => "plan")
      end

      it "refuses a goto that names the group itself, which is no step" do
        after = "  report:\n    prompt: P\n    produces: [report.md]\n    on_fail: {goto: checks}\n"
        expect(problems(grouped([["lint"]], after: after))).to include(a_string_matching(/step report: on_fail goto must name an earlier step \(plan, lint\), got "checks"/))
      end
    end

    it "refuses review: on a sibling, naming the review-window reason" do
      found = problems(grouped([["lint", "        review: {from: [skeptic]}\n"]], top: "reviewers:\n  skeptic: {prompt: Look.}\n"))
      expect(found).to include(a_string_matching(/\Astep lint \(in fan_out group checks\): a fan_out sibling can't take review: yet \(closing a review round's window closes every other review window of the run\)/))
    end

    it "refuses uses: on a sibling, naming the run-wide locks" do
      expect(problems(grouped([["lint", "        uses: [devenv]\n"]])))
        .to include(a_string_matching(/\Astep lint \(in fan_out group checks\): a fan_out sibling can't take uses: yet \(a run holds one step's locks at a time/))
    end

    it "refuses a fan_out nested in a sibling, naming the step, rather than running it as a plain step" do
      found = problems(grouped([["lint", "        fan_out:\n          inner:\n            prompt: P\n"]]))
      expect(found).to eq(["step lint (in fan_out group checks): a fan_out sibling can't hold a fan_out of its own (groups don't nest)"])
    end

    it "refuses a group with a body of its own" do
      found = problems(grouped([["lint"]], group_extra: "    prompt: P\n    produces: [x.md]\n"))
      expect(found).to include("step checks is a fan_out group, which has no body of its own: it takes only title, fan_out, checkout, on_fail, execution_mode, got prompt, produces")
    end

    describe "a group's on_fail" do
      let(:refusal) { /\Astep checks: a fan_out group's on_fail goto must name a step before the group that is in no group/ }

      it "defaults to stop and parses an explicit stop" do
        expect(parse(grouped([["lint"]])).to_h.dig("groups", "checks", "on_fail")).to eq("stop")
        expect(parse(grouped([["lint"]], group_extra: "    on_fail: stop\n")).to_h.dig("groups", "checks", "on_fail")).to eq("stop")
      end

      it "accepts a goto to a step before the group and keeps the mapping in to_h" do
        definition = parse(grouped([["lint"]], group_extra: "    on_fail: {goto: plan, max: 2}\n"))
        expect(definition.to_h.dig("groups", "checks", "on_fail")).to eq("context" => nil, "goto" => "plan", "max" => 2)
      end

      it "keeps max, context, except, backoff and log_tail" do
        extra = "    on_fail: {goto: plan, max: 3, context: fresh, except: [timeout], backoff: 30s, log_tail: 20}\n"
        on_fail = parse(grouped([["lint"]], group_extra: extra)).to_h.dig("groups", "checks", "on_fail")
        expect(on_fail).to eq("goto" => "plan", "max" => 3, "context" => "fresh", "except" => ["timeout"], "backoff" => 30, "log_tail" => 20)
      end

      it "refuses a bad max" do
        expect(problems(grouped([["lint"]], group_extra: "    on_fail: {goto: plan, max: 0}\n")))
          .to include("step checks: on_fail max must be a whole number of 1 or more, got 0")
      end

      it "refuses a bad context" do
        expect(problems(grouped([["lint"]], group_extra: "    on_fail: {goto: plan, context: nope}\n")))
          .to include(a_string_matching(/\Astep checks: on_fail context must be one of/))
      end

      it "refuses a bad except" do
        expect(problems(grouped([["lint"]], group_extra: "    on_fail: {goto: plan, except: nope}\n")))
          .to include(a_string_matching(/\Astep checks: on_fail except/))
      end

      it "refuses a bad backoff" do
        expect(problems(grouped([["lint"]], group_extra: "    on_fail: {goto: plan, backoff: soon}\n")))
          .to include(a_string_matching(/\Astep checks: on_fail backoff:/))
      end

      it "refuses a bad log_tail" do
        expect(problems(grouped([["lint"]], group_extra: "    on_fail: {goto: plan, log_tail: 0}\n")))
          .to include(a_string_matching(/\Astep checks: on_fail log_tail must be a whole number from 1 to/))
      end

      it "refuses a goto to one of its own siblings" do
        expect(problems(grouped([["lint"]], group_extra: "    on_fail: {goto: lint}\n")))
          .to include(a_string_matching(/#{refusal.source}.*\(plan\), got "lint"/))
      end

      it "refuses a goto to a step in another group" do
        yaml = "steps:\n  plan:\n    prompt: P\n    produces: [plan.md]\n  first:\n    fan_out:\n      a:\n        prompt: P\n        produces: [a.md]\n" \
          "  checks:\n    on_fail: {goto: a}\n    fan_out:\n      lint:\n        prompt: P\n        produces: [lint.md]\n"
        expect(problems(yaml)).to include(a_string_matching(/#{refusal.source}.*\(plan\), got "a"/))
      end

      it "refuses a goto to a later step" do
        after = "  report:\n    prompt: P\n    produces: [report.md]\n"
        expect(problems(grouped([["lint"]], group_extra: "    on_fail: {goto: report}\n", after: after)))
          .to include(a_string_matching(/#{refusal.source}.*\(plan\), got "report"/))
      end

      it "refuses a goto to the group's own id" do
        expect(problems(grouped([["lint"]], group_extra: "    on_fail: {goto: checks}\n")))
          .to include(a_string_matching(/#{refusal.source}.*\(plan\), got "checks"/))
      end

      it "refuses an unknown goto" do
        expect(problems(grouped([["lint"]], group_extra: "    on_fail: {goto: nowhere}\n")))
          .to include(a_string_matching(/#{refusal.source}.*\(plan\), got "nowhere"/))
      end

      it "says there is none for a group with no ungrouped step before it" do
        yaml = "steps:\n  checks:\n    on_fail: {goto: x}\n    fan_out:\n      lint:\n        prompt: P\n        produces: [lint.md]\n"
        expect(problems(yaml)).to include(a_string_matching(/#{refusal.source}.*\(there is none\), got "x"/))
      end

      it "leaves a sibling's goto out of its group refused" do
        expect(problems(grouped([["lint"], ["test", "        on_fail: {goto: plan}\n"]])))
          .to include(a_string_matching(/step test: on_fail goto must name an earlier step of its fan_out group checks/))
      end
    end

    describe ".group_on_fail" do
      it "reads the stored mapping" do
        definition = parse(grouped([["lint"]], group_extra: "    on_fail: {goto: plan, max: 2}\n")).to_h
        expect(described_class.group_on_fail(definition, "checks")).to eq("context" => nil, "goto" => "plan", "max" => 2)
      end

      it "answers stop for a definition without groups, an unknown group or a group without the key" do
        expect(described_class.group_on_fail({}, "checks")).to eq("stop")
        expect(described_class.group_on_fail(nil, "checks")).to eq("stop")
        expect(described_class.group_on_fail({"groups" => {}}, "checks")).to eq("stop")
        expect(described_class.group_on_fail({"groups" => {"checks" => {"steps" => []}}}, "checks")).to eq("stop")
      end
    end

    it "takes checkout: shared or shared-edit and refuses anything else" do
      expect(parse(grouped([["lint"]], group_extra: "    checkout: shared-edit\n")).to_h.dig("groups", "checks", "checkout")).to eq("shared-edit")
      expect(problems(grouped([["lint"]], group_extra: "    checkout: own\n"))).to include("step checks: checkout must be shared or shared-edit, got \"own\"")
    end

    it "still warns, without refusing, when a grouped goto's span counts siblings a retry does not run" do
      # The owned false positive of PR 1: retry_warnings sums every step from goto to the failing step, so for
      # test going back to lint it counts docs too. Here plan, lint, docs make test fail first on attempt 4 and
      # the span counts 3, so 4 + 3 = 7 reads as not fitting max_attempts: 7, though a retry re-running lint and
      # test (span 2) would fit.
      yaml = grouped([["lint"], ["docs"], ["test", "        on_fail: {goto: lint, max: 2}\n"]], top: "max_attempts: 7\n")
      found = parse(yaml).warnings.select { |each| each["code"] == "on_fail_exceeds_max_attempts" }
      expect(found).to match([include("step" => "test", "message" => /3 steps again/)])
    end

    describe "a group goto's attempt warnings" do
      let(:goto) { "    on_fail: {goto: plan, max: 2}\n" }
      let(:tally) { "  tally:\n    prompt: P\n    produces: [tally.md]\n" }

      def found(yaml, code) = parse(yaml).warnings.select { |each| each["code"] == code }

      def worked(attempts, siblings: [["r1"], ["r2"], ["r3"]])
        grouped(siblings, group_extra: goto, after: tally, top: "max_attempts: #{attempts}\n")
      end

      it "counts the group as one failing position after every sibling, and suggests the attempts it needs" do
        # plan=1, r1-r3=2-4; retry 1: plan=5, r=6-8; retry 2: plan=9
        expect(found(worked(8), "on_fail_exceeds_max_attempts"))
          .to match([include("step" => "checks", "message" => /group checks sets on_fail max: 2.*fails first on attempt 4.*4 steps again.*Raise max_attempts to 9 or more/)])
      end

      it "is quiet once max_attempts reaches the suggested number" do
        expect(found(worked(9), "on_fail_exceeds_max_attempts")).to eq([])
      end

      it "warns when the goto step's max_attempts is below max + 1" do
        yaml = worked(9).sub("  plan:\n    prompt: P\n", "  plan:\n    max_attempts: 2\n    prompt: P\n")
        expect(found(yaml, "on_fail_exceeds_step_attempts"))
          .to match([include("step" => "checks", "message" => /group checks sets on_fail max: 2.*step plan up to 3 times.*max_attempts: 2/)])
      end

      it "warns for a sibling that takes the group goto with max_attempts below max + 1" do
        yaml = worked(9, siblings: [["r1", "        max_attempts: 1\n"], ["r2"], ["r3"]])
        expect(found(yaml, "on_fail_exceeds_step_attempts"))
          .to match([include("step" => "r1", "message" => /step r1 takes group checks's on_fail max: 2.*max_attempts: 1/)])
      end

      it "is quiet for a sibling with its own on_fail" do
        yaml = worked(9, siblings: [["r1", "        max_attempts: 1\n        on_fail: stop\n"], ["r2"], ["r3"]])
        expect(found(yaml, "on_fail_exceeds_step_attempts")).to eq([])
      end
    end
  end
  describe "guard: unchanged after a commit" do
    def guard_codes(yaml)
      parse(yaml).warnings.select { |w| w["code"].start_with?("guard_unchanged") }.map { |w| [w["code"], w["step"]] }
    end

    def steps(*blocks) = "steps:\n#{blocks.join}"

    let(:plan) { "  plan:\n    prompt: P\n    produces: [plan.md]\n    guard: unchanged\n" }
    let(:implement) { "  implement:\n    prompt: P\n    require:\n      - commits: 1\n" }
    let(:verify) { "  verify:\n    prompt: P\n    status: {run: \"true\"}\n    on_fail:\n      goto: implement\n" }

    it "warns when the committing step has no on_fail and so loops back into the guarded step" do
      yaml = steps(plan, implement)
      expect(guard_codes(yaml)).to eq([["guard_unchanged_loop_back", "plan"]])
      message = parse(yaml).warnings.first["message"]
      expect(message).to include("head_moved", "guard: config on plan", "on_fail: stop")
    end

    it "warns when a later step goes back to the guarded step through on_fail goto" do
      verify_to_plan = "  verify:\n    prompt: P\n    status: {run: \"true\"}\n    on_fail:\n      goto: plan\n"
      expect(guard_codes(steps(plan, implement, verify_to_plan))).to include(["guard_unchanged_loop_back", "plan"])
    end

    it "does not warn when every step after the commit stops or goes back to an unguarded step" do
      implement_stop = "  implement:\n    prompt: P\n    on_fail: stop\n    require:\n      - commits: 1\n"
      expect(guard_codes(steps(plan, implement_stop, verify))).to eq([])
    end

    it "does not warn when no step commits or when the guard is config" do
      expect(guard_codes(steps(plan, "  build:\n    prompt: P\n    produces: [b.md]\n"))).to eq([])
      expect(guard_codes(steps(plan.sub("unchanged", "config"), implement))).to eq([])
    end

    it "warns that a guarded step after a committing step can never pass" do
      verify_guarded = "  verify:\n    prompt: P\n    guard: unchanged\n    status: {run: \"true\"}\n"
      yaml = steps(implement, verify_guarded)
      expect(guard_codes(yaml)).to eq([["guard_unchanged_after_commit", "verify"]])
      expect(parse(yaml).warnings.first["message"]).to include("always fails with head_moved", "guard: config")
    end

    it "counts a fan_out sibling's inherited group on_fail goto" do
      yaml = "steps:\n#{plan}  checks:\n    title: Checks\n    on_fail: {goto: plan, max: 2}\n    fan_out:\n      lint:\n        prompt: P\n        produces: [l.md]\n        require:\n          - commits: 1\n"
      expect(guard_codes(yaml)).to eq([["guard_unchanged_loop_back", "plan"]])
    end

    it "never reads an unknown goto target as the first step, since parsing refuses it" do
      yaml = steps(plan, implement.sub("    require:", "    on_fail: {goto: missing, max: 1}\n    require:"))
      expect(problems(yaml)).to eq(["step implement: on_fail goto must name an earlier step (plan), got \"missing\""])
    end

    it "warns for a step that is both guarded and committing" do
      both = "  implement:\n    prompt: P\n    guard: unchanged\n    require:\n      - commits: 1\n"
      expect(guard_codes(steps(both))).to eq([["guard_unchanged_after_commit", "implement"]])
    end
  end
end
