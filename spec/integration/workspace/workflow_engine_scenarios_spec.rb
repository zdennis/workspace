require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

# Engine features no preset sets (on_fail backoff and log_tail, the token budget, the run timeout, a step's
# on_timeout, stall and redeliver) walked through on throwaway definitions. Events and states are asserted, not
# goldens. The first group plays the simulator; the second runs a real sweep over fake panes.
RSpec.describe "engine scenarios on a throwaway definition" do
  describe "in the simulator" do
    let(:base) { File.realpath(Dir.mktmpdir("wf-scenarios")) }
    # Kept until the example ends, so the run's store and prompt files can be read after the simulation.
    let(:tmpdir) { ->(prefix, &block) { block.call(Dir.mktmpdir(prefix, base)) } }
    let(:answers) { [] }
    let(:elapse) { {} }
    let(:stores) { [] }
    let(:people) { [] }
    let(:simulator) do
      factory = lambda do |**parts|
        stores << parts[:store]
        PersonAtTheRun.new(Workspace.build_workflow_engine(**parts), store: parts[:store], clock: parts[:clock], answers: answers, elapse: elapse).tap { |person| people << person }
      end
      Workspace::WorkflowSimulator.new(engine_factory: factory, tmpdir: tmpdir)
    end

    after { FileUtils.rm_rf(base) }

    def definition(top: "", on_fail: "{goto: build, max: 1, log_tail: 5, backoff: 2m}")
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "file", path: nil)
        schema_version: 1
        id: flow
        title: Flow
        #{top}
        steps:
          build:
            prompt: Build it.
            produces: [build.md]
          verify:
            prompt: Verify it.
            produces: [verify.md]
            status: {run: "true"}
            on_fail: #{on_fail}
      YAML
    end

    def play(definition, steps)
      script = Workspace::WorkflowSimScript.parse(JSON.generate("steps" => steps), definition: definition.to_h, source: "s.yml")
      simulator.call(definition: definition, script: script)
    end

    def person = people.first

    def types(result) = result["transitions"].map { |each| each["type"] }

    def events(result, type) = result["transitions"].select { |each| each["type"] == type }

    def outcomes(result, id) = result["steps"].find { |each| each["id"] == id }["attempts"].map { |each| each["outcome"] }

    def prompt(step, attempt)
      Dir.glob(File.join(base, "workspace-simulate*", "checkout", ".workflow", Workspace::WorkflowSimulator::RUN_ID, "steps", "#{step}.#{attempt}.prompt.md")).first.then { |file| File.read(file) }
    end

    it "waits out an on_fail backoff, hands the retry the check's log tail, and reads a flaky check and a resume through stats" do
      # verify's check fails on attempts 1 and 2: the first sends the run back to build after a 2 minute backoff,
      # the second spends on_fail's one loop, so the run stops at failed_check for a person. The resume names no
      # step, so the engine records it against verify.
      answers.push({on: "failed_check", resume: {}})
      result = play(definition, "verify" => [{"check" => "fail", "log" => "FLAKY-LINE-ONE\nFLAKY-LINE-TWO"}, {"check" => "fail", "log" => "again"}, {}])

      expect(person.answered).to eq([["failed_check", {}]])
      expect(result["outcome"]).to eq("completed")
      expect(outcomes(result, "build")).to eq(%w[passed passed])
      expect(outcomes(result, "verify")).to eq(%w[failed failed passed])
      looped = events(result, "step_looped")
      expect(looped.size).to eq(1)
      expect(looped.first).to include("backoff" => 120)
      wait = events(result, "simulated_wait")
      expect(wait.size).to eq(1)
      expect(types(result).index("step_looped")).to be < types(result).index("simulated_wait")
      expect(types(result).index("simulated_wait")).to be < types(result).index("step_retry_started")
      expect(prompt("build", 2)).to include("FLAKY-LINE-ONE", "FLAKY-LINE-TWO")

      # No engine path records a run_resumed with no step, so one is seeded as an old run's history would hold it.
      store = stores.first
      store.record_event(Workspace::WorkflowSimulator::RUN_ID, "run_resumed", {})
      stats = Workspace::WorkflowStats.new(store: store).read(workflow: "flow")

      expect(stats["steps"].find { |each| each["step"] == "verify" }).to include("attempts" => 3, "failed" => 2, "passed" => 1, "resumes" => 1)
      expect(stats["steps"].find { |each| each["step"] == "build" }["resumes"]).to eq(0)
      expect(stats["unattributed_resumes"]).to eq(1)
    end

    describe "a step whose on_fail routes a failure by its code" do
      # verify's check reports a code on its log's last line (report_code: true); +on_fail+ holds its routes.
      def routed(on_fail)
        Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "file", path: nil)
          schema_version: 1
          id: flow
          title: Flow
          max_attempts: 10
          steps:
            build:
              prompt: Build it.
              produces: [build.md]
            verify:
              prompt: Verify it.
              produces: [verify.md]
              status: {run: "true", report_code: true}
              on_fail: #{on_fail}
        YAML
      end

      let(:lint_red) { {"check" => "fail", "log" => "lint is red\ncode: lint_red"} }

      def looped(result) = events(result, "step_looped").map { |each| each.slice("from", "to", "count", "route") }

      it "runs the step once more on retry: step, then falls back to the plain on_fail" do
        # The two failures differ, so the repeated-failure stop does not end the run first.
        result = play(routed("{goto: build, max: 1, routes: {lint_red: {retry: step, max: 1}}}"), "verify" => [lint_red, lint_red.merge("log" => "lint still red\ncode: lint_red"), {}])

        expect(result["outcome"]).to eq("completed")
        expect(outcomes(result, "verify")).to eq(%w[failed failed passed])
        expect(outcomes(result, "build")).to eq(%w[passed passed])
        expect(looped(result)).to eq([{"from" => "verify", "to" => "verify", "count" => 1, "route" => "lint_red"},
          {"from" => "verify", "to" => "build", "count" => 1}])
        expect(result["run"]["loops"]).to eq("verify->verify#lint_red" => 1, "verify->build" => 1)
        expect(prompt("verify", 2)).to include("This step's last attempt failed and it runs again (time 1 of 1)")
      end

      it "goes back to a route's goto on a step with no plain goto" do
        result = play(routed("{routes: {lint_red: {goto: build, max: 1}}}"), "verify" => [lint_red, {}])

        expect(result["outcome"]).to eq("completed")
        expect(outcomes(result, "build")).to eq(%w[passed passed])
        expect(looped(result)).to eq([{"from" => "verify", "to" => "build", "count" => 1, "route" => "lint_red"}])
        expect(result["run"]["loops"]).to eq("verify->build#lint_red" => 1)
      end

      it "stops for a person on a stop route where the plain goto would loop" do
        result = play(routed("{goto: build, max: 3, routes: {lint_red: stop}}"), "verify" => [lint_red])

        expect(result["outcome"]).to eq("stopped")
        expect(result["stopped"]).to eq("step" => "verify", "attempt" => 1, "reason" => "failed_check")
        expect(events(result, "step_looped")).to be_empty
        expect(stores.first.run(Workspace::WorkflowSimulator::RUN_ID).reason_for("verify")["details"]).to include("route" => "lint_red", "code" => "lint_red")
      end

      it "runs the check again in the same attempt on retry: check, so a flaky check that then passes spends one attempt" do
        # The simulator scripts only an attempt's first check; the run again (`verify.1.check.2.log`) passes.
        result = play(routed("{goto: build, max: 1, routes: {flaky: {retry: check, max: 2}}}"), "verify" => [{"check" => "fail", "log" => "code: flaky"}])

        expect(result["outcome"]).to eq("completed")
        expect(outcomes(result, "verify")).to eq(%w[passed])
        expect(outcomes(result, "build")).to eq(%w[passed])
        expect(events(result, "check_retried").map { |each| each.slice("step", "attempt", "code", "count", "max") })
          .to eq([{"step" => "verify", "attempt" => 1, "code" => "flaky", "count" => 1, "max" => 2}])
        expect(events(result, "step_looped")).to be_empty
        expect(result["run"]["loops"]).to eq("verify#flaky" => 1)
      end

      it "sends a code no route names, on a step with no plain goto, back one step as today" do
        result = play(routed("{routes: {lint_red: {retry: step, max: 1}}}"), "verify" => [{"check" => "fail"}, {}])

        expect(result["outcome"]).to eq("completed")
        expect(outcomes(result, "verify")).to eq(%w[failed passed])
        expect(looped(result)).to eq([{"from" => "verify", "to" => "build", "count" => 1}])
      end
    end

    it "holds the next attempt when the token budget is spent, and starts it on a resume with extra tokens" do
      answers.push({on: "budget_spent", resume: {extra_tokens: 5000}})
      result = play(definition(top: "budget: {tokens: 1000}"), "build" => [{"tokens" => 1200}])

      expect(person.answered).to eq([["budget_spent", {extra_tokens: 5000}]])
      expect(events(result, "budget_spent").size).to eq(1)
      expect(types(result).index("budget_spent")).to be < types(result).rindex("step_dispatching")
      expect(types(result)).to include("run_resumed")
      expect(result["budget"]).to include("used" => 1200, "allowance" => 6000, "spent" => false)
      expect(result["outcome"]).to eq("completed")
    end

    it "holds the next attempt when the run's time is used, and starts it on a resume with extra seconds" do
      elapse[["build", 1]] = 2 * 3600
      answers.push({on: "run_timed_out", resume: {extra_seconds: 2 * 3600}})
      result = play(definition(top: "timeout: 1h"), {})

      expect(person.answered).to eq([["run_timed_out", {extra_seconds: 2 * 3600}]])
      expect(types(result)).to include("run_timed_out", "run_resumed")
      expect(types(result).index("run_timed_out")).to be < types(result).index("run_resumed")
      expect(events(result, "step_dispatching").map { |each| each["step"] }).to eq(%w[build verify])
      expect(result["outcome"]).to eq("completed")
    end

    describe "a step whose skip_when the run's inputs match" do
      # build, then three steps that can skip, in order; +extra+ is spliced under each named step.
      def skip_definition(extra = {})
        steps = %w[build review docs ship].map do |id|
          "  #{id}:\n    prompt: Do #{id}.\n    produces: [#{id}.md]\n#{extra[id]}"
        end
        yaml = "schema_version: 1\nid: flow\ntitle: Flow\ninputs:\n  mode: {}\nsteps:\n#{steps.join}"
        Workspace::WorkflowDefinition.parse(yaml, id: "flow", source: "file", path: nil)
      end

      def skip_play(definition, steps, mode: "quick")
        script = Workspace::WorkflowSimScript.parse(JSON.generate("inputs" => {"mode" => mode}, "steps" => steps), definition: definition.to_h, source: "s.yml")
        simulator.call(definition: definition, script: script)
      end

      def stored = stores.first.run(Workspace::WorkflowSimulator::RUN_ID)

      def states(result) = result["steps"].to_h { |each| [each["id"], each["state"]] }

      def dispatched(result) = events(result, "step_dispatching").map { |each| each["step"] }

      it "records no attempt for a middle step, writes step_skipped with its reason, and goes on to the next step" do
        result = skip_play(skip_definition("review" => "    skip_when: {mode: [quick, tiny]}\n    skip_reason: Quick runs skip review.\n"), {})

        expect(result["outcome"]).to eq("completed")
        expect(states(result)).to eq("build" => "passed", "review" => "skipped", "docs" => "passed", "ship" => "passed")
        expect(outcomes(result, "review")).to eq([])
        expect(dispatched(result)).to eq(%w[build docs ship])
        skipped = events(result, "step_skipped")
        expect(skipped.size).to eq(1)
        expect(skipped.first).to include("step" => "review", "reason" => "Quick runs skip review.", "input" => "mode", "value" => "quick")
        expect(stored.skip_for("review")).to include("reason" => "Quick runs skip review.", "input" => "mode", "value" => "quick", "since" => a_kind_of(String))
        expect(Dir.glob(File.join(base, "workspace-simulate*", "checkout", ".workflow", "*", "steps", "review.*"))).to eq([])
      end

      it "runs the step when the input's value is not one it lists" do
        result = skip_play(skip_definition("review" => "    skip_when: {mode: quick}\n"), {}, mode: "full")

        expect(states(result)).to include("review" => "passed")
        expect(events(result, "step_skipped")).to eq([])
        expect(stored.skip_for("review")).to be_nil
      end

      it "skips two steps one after another and names the matched input in the default reason" do
        skip = "    skip_when: {mode: quick}\n"
        result = skip_play(skip_definition("review" => skip, "docs" => skip), {})

        expect(states(result)).to eq("build" => "passed", "review" => "skipped", "docs" => "skipped", "ship" => "passed")
        expect(dispatched(result)).to eq(%w[build ship])
        expect(events(result, "step_skipped").map { |each| [each["step"], each["reason"]] }).to eq([["review", "input mode is quick"], ["docs", "input mode is quick"]])
      end

      it "completes the run when the last step skips" do
        result = skip_play(skip_definition("ship" => "    skip_when: {mode: quick}\n"), {})

        expect(result["outcome"]).to eq("completed")
        expect(states(result)).to include("docs" => "passed", "ship" => "skipped")
        expect(types(result).last(2)).to eq(%w[step_skipped run_completed])
      end

      it "never reaches the gate of a gated step that skips" do
        result = skip_play(skip_definition("review" => "    gate: approve\n    skip_when: {mode: quick}\n"), {})

        expect(result["outcome"]).to eq("completed")
        expect(states(result)).to include("review" => "skipped")
        expect(types(result)).not_to include("gate_waiting", "gate_approved")
        expect(events(result, "simulated_person")).to eq([])
        expect(stored.step("review").gate).to be_nil
      end

      it "goes past a matching step a loop lands on" do
        extra = {"review" => "    skip_when: {mode: quick}\n",
                 "docs" => "    status: {run: \"true\"}\n    on_fail: {goto: review, max: 1}\n"}
        result = skip_play(skip_definition(extra), {"docs" => [{"check" => "fail"}, {}]})

        expect(result["outcome"]).to eq("completed")
        expect(events(result, "step_looped").map { |each| each.slice("from", "to") }).to eq([{"from" => "docs", "to" => "review"}])
        expect(events(result, "step_skipped").map { |each| each["step"] }).to eq(%w[review review])
        expect(outcomes(result, "review")).to eq([])
        expect(outcomes(result, "docs")).to eq(%w[failed passed])
        expect(dispatched(result)).to eq(%w[build docs docs ship])
        # The skip spends no loop and keeps the loop's text: one count on the edge, and docs' retry is handed the failure.
        expect(events(result, "step_looped").map { |each| each["count"] }).to eq([1])
        expect(result["run"]["loops"].values).to eq([1])
        expect(prompt("docs", 2)).to include("Fix what it found.")
      end

      it "skips a matching step while the run is paused and holds the next real step until the unpause" do
        result = skip_play(skip_definition("review" => "    skip_when: {mode: quick}\n"), {"build" => [{"pause" => "hold on", "unpause" => true}]})

        expect(result["outcome"]).to eq("completed")
        expect(states(result)).to include("review" => "skipped", "docs" => "passed")
        order = types(result)
        expect(order.index("run_paused")).to be < order.index("step_skipped")
        expect(order.index("step_skipped")).to be < order.index("run_unpaused")
        docs = result["transitions"].index { |each| each["type"] == "step_dispatching" && each["step"] == "docs" }
        expect(docs).to be > order.index("run_unpaused")
        expect(dispatched(result)).to eq(%w[build docs ship])
      end

      describe "in a fan_out group" do
        # build, a `checks` group of +siblings+ (id to the extra YAML under it), then ship; +ship+ is spliced under ship.
        def group_definition(siblings, ship: "")
          group = siblings.map { |id, extra| "      #{id}:\n        prompt: Do #{id}.\n        produces: [#{id}.md]\n#{extra}" }.join
          yaml = "schema_version: 1\nid: flow\ntitle: Flow\ninputs:\n  mode: {}\nsteps:\n  build:\n    prompt: Do build.\n    produces: [build.md]\n" \
            "  checks:\n    fan_out:\n#{group}  ship:\n    prompt: Do ship.\n    produces: [ship.md]\n#{ship}"
          Workspace::WorkflowDefinition.parse(yaml, id: "flow", source: "file", path: nil)
        end

        def skip = "        skip_when: {mode: quick}\n"

        def group_ids = %w[lint types docs]

        it "skips the matching siblings at the group's entry, fans out only the rest, and joins to the next step" do
          result = skip_play(group_definition({"lint" => skip, "types" => "", "docs" => skip}), {})

          expect(result["outcome"]).to eq("completed")
          expect(states(result)).to eq("build" => "passed", "lint" => "skipped", "types" => "passed", "docs" => "skipped", "ship" => "passed")
          expect(dispatched(result)).to eq(%w[build types ship])
          expect(outcomes(result, "lint")).to eq([])
          expect(outcomes(result, "docs")).to eq([])
          expect(events(result, "step_skipped").map { |each| each["step"] }).to eq(%w[lint docs])
          # Both skips are written at the entry, before the one sibling that runs is dispatched.
          order = result["transitions"].map { |each| [each["type"], each["step"]] }
          expect(order.index(["step_skipped", "docs"])).to be < order.index(["step_dispatching", "types"])
          expect(stored.skip_for("lint")).to include("reason" => "input mode is quick", "input" => "mode", "value" => "quick")
          expect(Workspace::WorkflowTransitions.group_at_rest?(stored.to_h, group_ids, Time.now)).to be(true)
        end

        it "goes straight past a group whose every sibling skips" do
          result = skip_play(group_definition({"lint" => skip, "types" => skip, "docs" => skip}), {})

          expect(result["outcome"]).to eq("completed")
          expect(states(result)).to include("lint" => "skipped", "types" => "skipped", "docs" => "skipped", "ship" => "passed")
          expect(dispatched(result)).to eq(%w[build ship])
          expect(events(result, "step_skipped").map { |each| each["step"] }).to eq(%w[lint types docs])
        end

        it "re-arms a group with a skipped sibling when a loop comes back into it, and skips that sibling again" do
          ship = "    status: {run: \"true\"}\n    on_fail: {goto: build, max: 1}\n"
          result = skip_play(group_definition({"lint" => skip, "types" => "", "docs" => ""}, ship: ship), {"ship" => [{"check" => "fail"}, {}]})

          expect(result["outcome"]).to eq("completed")
          rearmed = events(result, "group_rearmed")
          expect(rearmed.size).to eq(1)
          expect(rearmed.first).to include("group" => "checks", "steps" => group_ids)
          expect(events(result, "step_skipped").map { |each| each["step"] }).to eq(%w[lint lint])
          expect(outcomes(result, "lint")).to eq([])
          expect(outcomes(result, "types")).to eq(%w[passed passed])
          expect(outcomes(result, "docs")).to eq(%w[passed passed])
          expect(states(result)).to include("lint" => "skipped", "types" => "passed", "docs" => "passed")
          expect(order_of(result, "group_rearmed")).to be < order_of(result, "step_skipped", last: true)
        end

        it "skips a sibling a sibling's on_fail goto lands on and runs the failed sibling again" do
          types = "        status: {run: \"true\"}\n        on_fail: {goto: lint, max: 1}\n"
          result = skip_play(group_definition({"lint" => skip, "types" => types, "docs" => ""}), {"types" => [{"check" => "fail"}, {}]})

          expect(result["outcome"]).to eq("completed")
          expect(events(result, "step_skipped").map { |each| each["step"] }).to eq(%w[lint lint])
          expect(outcomes(result, "lint")).to eq([])
          expect(outcomes(result, "types")).to eq(%w[failed passed])
          expect(states(result)).to include("lint" => "skipped", "types" => "passed", "docs" => "passed", "ship" => "passed")
        end

        it "skips at a paused group's entry and fans out every other sibling once the pause ends" do
          result = skip_play(group_definition({"lint" => skip, "types" => "", "docs" => ""}), {"build" => [{"pause" => "hold on", "unpause" => true}]})

          expect(result["outcome"]).to eq("completed")
          expect(states(result)).to include("lint" => "skipped", "types" => "passed", "docs" => "passed")
          expect(dispatched(result)).to eq(%w[build types docs ship])
          # The replayed fan-out leaves the sibling it already skipped alone: one step_skipped, not one per dispatch.
          expect(events(result, "step_skipped").map { |each| each["step"] }).to eq(%w[lint])
          order = types(result)
          expect(order.index("step_skipped")).to be < order.index("run_unpaused")
          types_at = result["transitions"].index { |each| each["type"] == "step_dispatching" && each["step"] == "types" }
          expect(types_at).to be > order.index("run_unpaused")
        end

        it "joins a paused group whose every sibling skips and holds the step after it until the unpause" do
          result = skip_play(group_definition({"lint" => skip, "types" => skip, "docs" => skip}), {"build" => [{"pause" => "hold on", "unpause" => true}]})

          expect(result["outcome"]).to eq("completed")
          expect(states(result)).to include("lint" => "skipped", "types" => "skipped", "docs" => "skipped", "ship" => "passed")
          expect(dispatched(result)).to eq(%w[build ship])
          expect(events(result, "step_skipped").map { |each| each["step"] }).to eq(%w[lint types docs])
          order = types(result)
          expect(order.rindex("step_skipped")).to be < order.index("run_unpaused")
          ship_at = result["transitions"].index { |each| each["type"] == "step_dispatching" && each["step"] == "ship" }
          expect(ship_at).to be > order.index("run_unpaused")
        end

        def order_of(result, type, last: false)
          types = types(result)
          last ? types.rindex(type) : types.index(type)
        end
      end
    end
  end

  describe "in a sweep" do
    around do |example|
      Dir.mktmpdir("wf-scenarios-sweep") do |dir|
        @dir = File.realpath(dir)
        example.run
      end
    end

    after { EventKeysCheck.verify!(runs_dir, archive_dir) }

    let(:worktree) { File.join(@dir, "app") }
    let(:runs_dir) { File.join(@dir, "state", ".workflows", "runs") }
    let(:archive_dir) { File.join(@dir, "state", ".workflows", "archive") }
    let(:lock_dir) { File.join(@dir, "state", "locks", "ns") }
    let(:now) { [Time.utc(2026, 10, 4, 12, 0, 0)] }
    let(:ids) { %w[wr_1 wr_2] }
    let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }, id_generator: -> { ids.shift }) }
    let(:lock_namespace) { instance_double(Workspace::LockNamespace) }
    let(:resources) { Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: RunFileLiveness.new(runs_dir), wall_clock: -> { now.first.to_i }) }
    let(:panes) { FakeWorkflowPanes.new }
    let(:git) do
      Class.new do
        def worktree_branch(_path) = "feature/x"

        def common_dir_from_files(_path) = nil
      end.new
    end
    let(:notes) { instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")}) }
    let(:engine) do
      Workspace.build_workflow_engine(store: store, resources: resources, composer: FakeStepComposer.new, panes: panes,
        checker: ->(**) { {exit_code: 0, timed_out: false} },
        commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "true", lint: nil}),
        lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")), git: git,
        guard: instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40),
        excludes: Workspace::GitExclude.new(git: git), gate_note: Workspace::WorkflowGateNote.new(notes: notes), env_stopper: ->(**) {},
        workspace_known: ->(_name) { false }, event_log: instance_double(Workspace::EventLog, record: nil),
        task_store: instance_double(Workspace::TaskStore, active_for: {"id" => "t1"}), clock: -> { now.first })
    end
    let(:pressed) { [] }
    let(:sweep) do
      interrupter = ->(*args) { pressed << args }
      reviews = Workspace::WorkflowReviewSweep.new(engine: engine, panes: panes, interrupter: interrupter, clock: -> { now.first })
      Workspace::WorkflowSweep.new(store: store, engine: engine, panes: panes, interrupter: interrupter, reviews: reviews, clock: -> { now.first })
    end

    before do
      FileUtils.mkdir_p(worktree)
      allow(lock_namespace).to receive(:resolve).and_return(key: "ns", display: "app", dir: lock_dir)
    end

    def flow(top: "", step: "")
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
        #{top}
        steps:
          build:
            prompt: Build it.
            context: continue
            #{step}
          verify:
            prompt: Verify it.
            context: continue
      YAML
    end

    def begin_run(definition)
      engine.start(actor: "person", definition: definition, workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
    end

    def advance(seconds) = now[0] += seconds

    def pane_shows(state, idle_seconds: 0)
      panes.rows["%5"] = {"pane_id" => "%5", "kind" => "claude", "state" => state, "idle_seconds" => idle_seconds, "state_since" => now.first.utc.iso8601}
    end

    def events = File.readlines(store.events_path("wr_1")).map { |line| JSON.parse(line) }

    def run_file = stored_run(store, "wr_1")

    def only_row(rows)
      expect(rows.size).to eq(1)
      rows.first
    end

    def keys = Workspace::AgentProvider.find("claude").interrupt_keys

    it "presses the interrupt keys for a step past its timeout with on_timeout: interrupt" do
      begin_run(flow(step: "timeout: 1h\n    on_timeout: interrupt"))
      pane_shows("working")
      advance(3601)

      expect(only_row(sweep.call)).to include("outcome" => "interrupted", "cause" => "timed_out", "action" => "interrupt")
      expect(pressed).to eq([["app.worktree-x", "%5", keys]])
      expect(events.map { |each| each["type"] }).to include("step_stalled")
      expect(run_file["state"]).to eq("running")
    end

    it "fails a step past its timeout with on_timeout: fail, and a plain resume dispatches the next attempt" do
      begin_run(flow(step: "timeout: 1h\n    on_timeout: fail"))
      pane_shows("working")
      advance(3601)

      expect(only_row(sweep.call)).to include("outcome" => "timed_out", "cause" => "timed_out", "action" => "fail")
      expect(pressed.size).to eq(1)
      expect(events.reverse.find { |each| each["type"] == "step_failed" }).to include("step" => "build", "cause" => "timeout", "actor" => "sweep")
      expect(run_file["steps"]["build"]["attempts"].last).to include("outcome" => "failed", "code" => "step_timed_out")
      expect(run_file["state"]).to eq("waiting")

      kicks = panes.kicks.size
      resumed = engine.resume("wr_1", actor: "person")

      expect(resumed).to include("state" => "running", "current" => "build")
      expect(resumed["steps"]["build"]["attempts"].map { |each| each["n"] }).to eq([1, 2])
      expect(panes.kicks.size).to eq(kicks + 1)
    end

    it "decides an idle turn the person's stall says is over, and leaves it alone until the stall is reached" do
      stall = 2 * Workspace::WorkflowSweepRows::IDLE_GRACE
      begin_run(flow(top: "stall: #{stall}s"))
      advance(Workspace::WorkflowSweepRows::IDLE_GRACE)
      pane_shows("idle", idle_seconds: stall - 1)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "idle")

      pane_shows("idle", idle_seconds: stall)
      row = only_row(sweep.call)

      expect(row).to include("outcome" => "evaluated", "cause" => "idle_turn_over")
      expect(events.map { |each| each["type"] }).to include("step_recovered")
      expect(pressed).to be_empty
    end

    %w[pane_busy clear_not_confirmed].each do |code|
      it "types an undelivered line again at each backoff until redeliver is spent, then records the exhaustion once, after #{code}" do
        backoff = Workspace::WorkflowTransitions::REDELIVER_BACKOFF
        panes.kick_result = {ok: false, code: code, message: "the pane is busy"}
        begin_run(flow(top: "redeliver: 2"))
        expect(run_file["reason"]["details"]).to include("kind" => "dispatch", "error" => code)
        pane_shows("idle", idle_seconds: 600)

        expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "backoff", "cause" => "undelivered")
        if code == "clear_not_confirmed"
          advance(backoff[0] - 1)
          expect(only_row(sweep.call)).to include("reason" => "backoff")
          expect(panes.kicks.size).to eq(1)
          advance(1)
        else
          advance(backoff[0])
        end
        kicks = panes.kicks.size
        expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "not_delivered", "action" => "redeliver")
        expect(panes.kicks.size).to eq(kicks + 1)
        advance(backoff[1] - 1)
        expect(only_row(sweep.call)).to include("reason" => "backoff")
        expect(panes.kicks.size).to eq(kicks + 1)
        advance(1)
        expect(only_row(sweep.call)).to include("reason" => "not_delivered")
        expect(panes.kicks.size).to eq(kicks + 2)
        kicks = panes.kicks.size

        advance(backoff[2])
        expect(only_row(sweep.call)).to include("outcome" => "recorded", "cause" => "redelivery_exhausted")
        expect(panes.kicks.size).to eq(kicks)
        expect(events.select { |each| each["type"] == "step_stalled" && each["cause"] == "undelivered" }).not_to be_empty
        expect(run_file["state"]).to eq("waiting")
      end
    end

    # Every phase that starts a step (the start, a resume, a gate's reject) goes through WorkflowProgress#dispatch, so a
    # step whose skip_when the inputs match is skipped on each entry. Recovery's two starts (a lock wait's end, a
    # redelivery) and a review rejection's retry start a step that was dispatched once already, so with inputs that
    # never change they cannot meet a matching step; the boundary rule in spec/support/boundary_rules.rb keeps them on
    # the same entry.
    describe "a step whose skip_when the run's inputs match" do
      # +ids+ in order; +extra+ is spliced under each named step.
      def skip_flow(ids, extra = {})
        steps = ids.map { |id| "  #{id}:\n    prompt: Do #{id}.\n    context: continue\n#{extra[id]}" }
        Workspace::WorkflowDefinition.parse("inputs:\n  mode: {}\nsteps:\n#{steps.join}", id: "flow", source: "global", path: "/defs/flow.yml")
      end

      def begin_skip_run(definition, dispatch: true)
        engine.start(actor: "person", definition: definition, workspace: "app.worktree-x", worktree: worktree, inputs: {"mode" => "quick"}, pane: "%5", dispatch: dispatch)
      end

      def typed(type) = events.select { |each| each["type"] == type }

      def attempts(step) = run_file["steps"][step]["attempts"].map { |each| each["n"] }

      def end_turn = engine.turn_ended("wr_1", actor: "agent", pane: "%5")

      let(:skip) { "    skip_when: {mode: quick}\n" }

      it "skips a matching first step when the run starts, with no attempt, and starts the next step" do
        run = begin_skip_run(skip_flow(%w[build verify], "build" => skip))

        expect(run).to include("state" => "running", "current" => "verify")
        expect(run_file["steps"]["build"]).to include("state" => "skipped", "attempts" => [])
        expect(typed("step_skipped").map { |each| each.slice("step", "input", "value") }).to eq([{"step" => "build", "input" => "mode", "value" => "quick"}])
        expect(typed("step_dispatching").map { |each| [each["step"], each["cause"]] }).to eq([["verify", "next_step"]])
        expect(events.map { |each| each["type"] }.index("run_started")).to be < events.map { |each| each["type"] }.index("step_skipped")
      end

      it "completes the run at its start when its only step skips" do
        run = begin_skip_run(skip_flow(%w[build], "build" => skip))

        expect(run["state"]).to eq("completed")
        expect(run_file["steps"]["build"]).to include("state" => "skipped", "attempts" => [])
        expect(typed("step_dispatching")).to eq([])
        expect(events.map { |each| each["type"] }.last(2)).to eq(%w[step_skipped run_completed])
      end

      it "skips a matching first step when a plain resume starts a run that was stored not started" do
        begin_skip_run(skip_flow(%w[build verify], "build" => skip), dispatch: false)
        expect(run_file["steps"]["build"]["state"]).to eq("pending")

        resumed = engine.resume("wr_1", actor: "person")

        expect(resumed).to include("state" => "running", "current" => "verify")
        expect(run_file["steps"]["build"]).to include("state" => "skipped", "attempts" => [])
        expect(typed("step_dispatching").map { |each| [each["step"], each["cause"]] }).to eq([["verify", "next_step"]])
      end

      it "goes past a skipped step a resume --from names, and starts the step after it again, never the skipped one" do
        begin_skip_run(skip_flow(%w[build review docs], "review" => skip, "docs" => "    gate: approve\n"))
        end_turn
        expect(run_file).to include("state" => "running", "current" => "docs")
        end_turn
        expect(run_file).to include("state" => "waiting", "current" => "docs")
        expect(run_file["steps"]["docs"]["gate"]).to include("state" => "waiting")

        resumed = engine.resume("wr_1", actor: "person", from: "review")

        expect(resumed).to include("state" => "running", "current" => "docs")
        expect(run_file["steps"]["review"]).to include("state" => "skipped", "attempts" => [])
        expect(attempts("docs")).to eq([1, 2])
        expect(typed("step_skipped").map { |each| each["step"] }).to eq(%w[review review])
        expect(typed("step_dispatching").map { |each| each["step"] }).to eq(%w[build docs docs])
      end

      it "goes past a skipped step a gate's reject --to names, landing on the step after it" do
        begin_skip_run(skip_flow(%w[build review docs], "review" => skip, "docs" => "    gate: approve\n"))
        end_turn
        end_turn

        run = engine.reject("wr_1", actor: "person", note: "do it again", to: "review")

        expect(run).to include("state" => "running", "current" => "docs")
        expect(run_file["steps"]["review"]).to include("state" => "skipped", "attempts" => [])
        expect(attempts("docs")).to eq([1, 2])
        expect(typed("gate_rejected").map { |each| each.slice("step", "to") }).to eq([{"step" => "docs", "to" => "review"}])
        expect(typed("step_skipped").map { |each| each["step"] }).to eq(%w[review review])
        expect(typed("step_dispatching").map { |each| [each["step"], each["cause"]] }).to eq([%w[build first], %w[docs next_step], %w[docs next_step]])
      end
    end
  end
end
