require "tmpdir"
require "stringio"

RSpec.describe Workspace::Commands::WorkQueue do
  let(:dir) { Dir.mktmpdir }
  let(:now) { Time.utc(2026, 11, 20, 12, 0, 0) }
  let(:clock) { double("clock", now: now) }
  let(:ids) { %w[aaaa1111 bbbb2222 cccc3333 dddd4444].each }
  let(:histories) { Hash.new { |hash, name| hash[name] = Workspace::WorkQueueHistory.new(path: File.join(dir, "#{name}-history.jsonl"), clock: clock) } }
  let(:stores) do
    Hash.new do |hash, name|
      hash[name] = Workspace::WorkQueueStore.new(path: File.join(dir, "#{name}.json"), history: histories[name], clock: clock, id_generator: -> { ids.next })
    end
  end
  let(:store) { stores["api-w"] }
  let(:history) { histories["api-w"] }
  let(:project_stores) do
    Hash.new do |hash, name|
      hash[name] = Workspace::WorkQueueStore.new(path: File.join(dir, "#{name}.json"), history: histories[name], clock: clock,
        id_generator: -> { ids.next }, project: name)
    end
  end
  let(:advance) { double("advance", call: [{"outcome" => "started", "id" => "aaaa1111", "kind" => "workflow", "reason" => nil, "run_id" => "r9", "next_actions" => []}]) }
  let(:decisions) { double("decisions", cancel: nil) }
  let(:run_state) { "running" }
  let(:run_store) { double("run_store") }
  let(:roots) { {"api-w" => "/repo/api-w", "other" => "/repo/other"} }
  let(:checkout) do
    double("checkout").tap do |c|
      allow(c).to receive(:resolve) do |name, **|
        name ||= "api-w"
        {"workspace" => name, "path" => roots.fetch(name), "branch" => "feature"}
      end
    end
  end
  let(:go) { double("go", in_place_checkout: Workspace::Commands::WorkflowStart::Here.new(workspace: "api-w", path: "/repo/api-w", caller_pane: nil)) }
  let(:project) do
    Workspace::ProjectCatalog::Project.new(name: "api", path: "/repo/main", vcs: "git", members: [member("api-w", "/repo/api-w"), member("other", "/repo/other")])
  end
  # What is checked out in each member; a path that is left out has no branch.
  let(:branches) { {"/repo/main" => "main", "/repo/api-w" => "topic", "/repo/other" => "topic-2"} }
  let(:member_git) { instance_double(Workspace::Git).tap { |git| allow(git).to receive(:worktree_branch) { |path| branches[path] } } }
  let(:member_rule) do
    protected_branch = instance_double(Workspace::ProtectedBranch)
    allow(protected_branch).to receive(:call) { |branch, _project| {reason: "default_branch", path: nil} if branch == "main" }
    Workspace::WorkQueueMemberRule.new(git: member_git, protected_branch: protected_branch)
  end
  let(:status_scope) { double("status_scope", resolve: Workspace::StatusScope::Scope.new(kind: :project, project: project)) }
  let(:input) { Workspace::PromptInput.new(StringIO.new("y\n")) }
  let(:ensured) { [] }
  let(:ensure_result) { Workspace::Commands::EnsureAgent::Result.new(:running) }
  let(:agent_ensurer) { ->(name:) { (ensured << name) && ensure_result } }
  let(:daemons_up) { {} }
  let(:agent_running) { ->(workspace) { daemons_up.fetch(workspace, false) } }
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  # A definition that declares no inputs, so a plain add has nothing to check.
  let(:workflow_definition) { {"id" => "rpiv", "inputs" => {}} }
  let(:workflow_catalog) do
    double("workflow_catalog", to_h: nil).tap do |catalog|
      allow(catalog).to receive(:find).and_return(double("definition", to_h: workflow_definition))
    end
  end
  let(:workflow_project) { double("workflow_project", for_directory: nil) }
  let(:command) do
    described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
      advance: advance, decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
      agent_ensurer: agent_ensurer, agent_running: agent_running, clock: clock, working_dir: "/repo/api-w", output: output, error_output: error_output, input: input,
      project_store_factory: ->(name) { project_stores[name] }, member_rule: member_rule, task_lists: task_lists, caller_identity: caller_identity,
      workflow_catalog: workflow_catalog, workflow_project: workflow_project)
  end
  let(:task_lists) { nil }
  let(:caller_identity) { FixedCaller.person }

  before do
    allow(run_store).to receive(:run) { |id| Workspace::WorkflowRun.from_h("id" => id, "state" => run_state, "workspace" => "api-w", "current" => "s1", "steps" => {"s1" => {"state" => "running"}}) }
  end

  after { FileUtils.remove_entry(dir) }

  def member(workspace, path, kind = "worktree", exists: true)
    Workspace::ProjectCatalog::Member.new(workspace: workspace, path: path, kind: kind, configured: true, exists: exists)
  end

  def main_member = member("api", "/repo/main", "main")

  # Records +workspace+ as the worktree of an item of the project's queue that has finished.
  def leave_worktree(workspace)
    queue = project_stores["api"]
    made = queue.add(kind: "workflow", spec: {}, worktree: true)[1]["id"]
    queue.transaction do |open|
      claim = open.claim_next(claimed_by: {"pid" => 1, "started" => nil})["claim"]
      open.record_checkout(made, claim: claim, checkout: {"workspace" => workspace, "path" => "/repo/#{workspace}", "branch" => "fix-it"})
      open.finish(made, outcome: "succeeded", claim: claim)
    end
  end

  def queue_item(**options)
    store.add(kind: "workflow", spec: {"workflow" => "rpiv"}, **options)[1]["id"]
  end

  def make_current(state, run_id: "r1", reason: nil, detail: nil)
    store.set_enabled(true)
    queue_item
    store.transaction do |queue|
      item = queue.claim_next(claimed_by: {"pid" => 1, "started" => nil})
      queue.record_run(item["id"], claim: item["claim"], run_id: run_id)
      queue.hold(item["id"], reason: reason, detail: detail) if state == "held"
      item["id"]
    end
  end

  def claim_only
    queue_item
    store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil})["id"] }
  end

  describe "#add" do
    it "tells the person how to start an off queue, and not an enabled one" do
      command.add(kind: "workflow", spec: {})
      expect(output.string).to include(described_class::OFF_HINT)
      output.truncate(0)
      store.set_enabled(true)
      command.add(kind: "workflow", spec: {})
      expect(output.string).not_to include("enable")
    end

    it "queues an item and returns its row" do
      rows = command.add(kind: "workflow", spec: {"workflow" => "rpiv"})
      expect(rows).to eq([{"outcome" => "added", "id" => "aaaa1111", "position" => 1, "kind" => "workflow"}])
      expect(store.snapshot["items"].first["added_by"]).to eq("person")
    end

    it "gives unchanged for a repeated dedupe key" do
      command.add(kind: "workflow", spec: {}, dedupe_key: "k")
      expect(command.add(kind: "workflow", spec: {}, dedupe_key: "k").first).to include("outcome" => "unchanged", "id" => "aaaa1111")
    end

    it "puts an item after the current one" do
      make_current("active")
      command.add(kind: "workflow", spec: {}, position: :bottom)
      rows = command.add(kind: "workflow", spec: {}, position: :after_current)
      expect(rows.first["position"]).to eq(2)
    end

    it "checks a go item against the named workspace's root" do
      command.add(kind: "go", spec: {"text" => "x"}, name: "other")
      expect(go).to have_received(:in_place_checkout).with("/repo/other", workspace: "other")
    end

    it "refuses a go item where go can't run in place" do
      allow(go).to receive(:in_place_checkout).with("/repo/api-w", workspace: "api-w").and_return(nil)
      expect { command.add(kind: "go", spec: {"argument" => "fix it"}) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("go_here_unavailable")
        expect(e.details).to eq("path" => "/repo/api-w")
      }
      expect(store.snapshot["items"]).to be_empty
    end

    it "queues a go item when it can run in place" do
      expect(command.add(kind: "go", spec: {"text" => "fix it"}).first).to include("outcome" => "added", "kind" => "go")
    end

    it "refuses a workflow item whose required input is missing, and queues nothing" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {"task" => {}, "pr" => {"required" => true}}})
      allow(workflow_catalog).to receive(:find).and_return(definition)

      expect { command.add(kind: "workflow", spec: {"workflow" => "rpiv", "prompt" => "do it"}) }
        .to raise_error(Workspace::UsageError) { |e|
          expect(e.message).to include("needs input pr").and include("Pass --input pr=VALUE.")
        }
      expect(store.snapshot["items"]).to be_empty
    end

    it "refuses an input the workflow does not declare" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {}})
      allow(workflow_catalog).to receive(:find).and_return(definition)

      expect { command.add(kind: "workflow", spec: {"workflow" => "rpiv", "inputs" => {"prx" => "1"}}) }
        .to raise_error(Workspace::UsageError, /has no input "prx"/)
      expect(store.snapshot["items"]).to be_empty
    end

    it "refuses an input value that misses its pattern" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {"pr" => {"pattern" => "\\d+"}}})
      allow(workflow_catalog).to receive(:find).and_return(definition)

      expect { command.add(kind: "workflow", spec: {"workflow" => "rpiv", "inputs" => {"pr" => "no"}}) }
        .to raise_error(Workspace::UsageError, /Input pr of workflow rpiv does not match its pattern/)
      expect(store.snapshot["items"]).to be_empty
    end

    it "queues a workflow item whose inputs check out, as today" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {"task" => {}, "pr" => {"pattern" => "\\d+"}}})
      allow(workflow_catalog).to receive(:find).and_return(definition)

      rows = command.add(kind: "workflow", spec: {"workflow" => "rpiv", "inputs" => {"pr" => "12"}, "prompt" => "do it"})

      expect(rows.first).to eq({"outcome" => "added", "id" => "aaaa1111", "position" => 1, "kind" => "workflow"})
      expect(store.snapshot["items"].first["spec"]).to eq({"workflow" => "rpiv", "inputs" => {"pr" => "12"}, "prompt" => "do it"})
    end

    it "warns and queues anyway when the workflow's definition cannot be resolved" do
      allow(workflow_catalog).to receive(:find).and_raise(Workspace::Error.new("No workflow definition has that id.", code: "unknown_workflow"))

      rows = command.add(kind: "workflow", spec: {"workflow" => "rpiv"})

      expect(rows.first).to include("outcome" => "added", "id" => "aaaa1111")
      expect(error_output.string).to include("Warning: could not check the inputs of workflow 'rpiv': No workflow definition has that id.")
    end

    it "skips the missing-required check for a ref item, which seeds the inputs at start" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {"pr" => {"required" => true}}})
      allow(workflow_catalog).to receive(:find).and_return(definition)

      rows = command.add(kind: "workflow", spec: {"workflow" => "rpiv", "ref" => "PROJ-1", "inputs" => {}})

      expect(rows.first).to include("outcome" => "added", "id" => "aaaa1111")
    end

    it "still refuses a ref item whose input name is not declared" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {"pr" => {"required" => true}}})
      allow(workflow_catalog).to receive(:find).and_return(definition)

      expect { command.add(kind: "workflow", spec: {"workflow" => "rpiv", "ref" => "PROJ-1", "inputs" => {"prx" => "1"}}) }
        .to raise_error(Workspace::UsageError, /has no input "prx"/)
      expect(store.snapshot["items"]).to be_empty
    end

    it "refuses a prompt-only add whose workflow has no task input to take the text" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {}})
      allow(workflow_catalog).to receive(:find).and_return(definition)

      expect { command.add(kind: "workflow", spec: {"workflow" => "rpiv", "prompt" => "do it"}) }
        .to raise_error(Workspace::UsageError, 'workflow rpiv has no input "task", so the task\'s text would be lost')
      expect(store.snapshot["items"]).to be_empty
    end

    it "does not ask the catalog for a go item" do
      command.add(kind: "go", spec: {"text" => "fix it"})

      expect(workflow_catalog).not_to have_received(:find)
    end

    it "does not ask the catalog for an item without a workflow id, nor for a project add" do
      command.add(kind: "workflow", spec: {})
      command.add(kind: "workflow", spec: {"workflow" => "rpiv"}, project: "api")

      expect(workflow_catalog).not_to have_received(:find)
    end

    it "checks against the project's definitions when the checkout belongs to one" do
      resolved = Workspace::WorkflowProject::Resolved.new(project: "api", registered: true)
      allow(workflow_project).to receive(:for_directory).with("/repo/api-w").and_return(resolved)

      command.add(kind: "workflow", spec: {"workflow" => "rpiv"})

      expect(workflow_catalog).to have_received(:find).with("rpiv", project: "api")
    end

    it "checks against the global definitions when the checkout is in no project" do
      command.add(kind: "workflow", spec: {"workflow" => "rpiv"})

      expect(workflow_catalog).to have_received(:find).with("rpiv", project: nil)
    end
  end

  describe "an item with a worktree of its own" do
    let(:worktree) { File.join(dir, "fix-it").tap { |path| Dir.mkdir(path) } }
    let(:chosen) { {"branch" => "fix-it-aaaa1111", "workspace" => "api.worktree-fix-it", "path" => worktree, "base" => "origin/main", "workflow" => "rpiv", "ref" => nil} }
    let(:kept_line) { "  Its worktree is kept at #{worktree}; `workspace finish api.worktree-fix-it` or `workspace kill api.worktree-fix-it` removes it.\n" }

    # An item whose start chose a checkout, then left it `queued` again, or made the run r1 and left it `active` or `held`.
    def worktree_item(state, base: nil)
      store.add(kind: "workflow", spec: {"workflow" => "rpiv"}, worktree: true, base: base)
      store.transaction do |queue|
        item = queue.claim_next(claimed_by: {"pid" => 1, "started" => nil})
        queue.record_checkout(item["id"], claim: item["claim"], checkout: chosen)
        next queue.requeue(item["id"]) if state == "queued"
        queue.record_run(item["id"], claim: item["claim"], run_id: "r1")
        queue.hold(item["id"], reason: "question") if state == "held"
      end
    end

    def run_in(workspace)
      allow(run_store).to receive(:run).and_return(Workspace::WorkflowRun.from_h("id" => "r1", "state" => "running", "workspace" => workspace))
    end

    it "is stored with its base, and an ordinary item without either key" do
      command.add(kind: "workflow", spec: {"workflow" => "rpiv"}, worktree: true, base: "origin/next")
      command.add(kind: "workflow", spec: {"workflow" => "rpiv"})

      expect(store.snapshot["items"].first).to include("worktree" => true, "base" => "origin/next")
      expect(store.snapshot["items"].last.keys).not_to include("worktree", "base")
    end

    it "may be a go item where go can't run in place, on a workspace's queue and a project's" do
      allow(go).to receive(:in_place_checkout).and_return(nil)

      expect(command.add(kind: "go", spec: {"argument" => "PROJ-1"}, worktree: true).first).to include("outcome" => "added")
      expect(command.add(kind: "go", spec: {"argument" => "PROJ-1"}, worktree: true, base: "main", project: "api").first).to include("outcome" => "added")
      expect(project_stores["api"].snapshot["items"].first).to include("worktree" => true, "base" => "main")
    end

    it "carries its worktree, base and checkout in list, active and show" do
      worktree_item("active", base: "origin/main")
      keys = {"worktree" => true, "base" => "origin/main", "checkout" => chosen}

      expect(command.list["queues"].first["items"].first).to include(keys)
      expect(command.active["item"]).to include(keys)
      expect(command.show(id: "aaaa1111")["item"]).to include(keys)
      expect(output.string).to include("  worktree 'api.worktree-fix-it' on branch fix-it-aaaa1111 at #{worktree}\n")
    end

    it "leaves the keys off the rows of an ordinary item" do
      queue_item
      expect(command.list["queues"].first["items"].first.keys).not_to include("worktree", "base", "checkout")
      command.show(id: "aaaa1111")
      expect(output.string).not_to include("worktree")
    end

    it "says in show that the worktree is made at the start, and from which base, before one is chosen" do
      queue_item(worktree: true)
      queue_item(worktree: true, base: "origin/next")
      command.show(id: "aaaa1111")
      command.show(id: "bbbb2222")
      expect(output.string).to include("  its own worktree, made when the item starts\n").and include("  its own worktree from origin/next, made when the item starts\n")
    end

    {
      "rm" => ["queued", "Removed aaaa1111 from 'api-w'.\n", ->(command) { command.rm(ids: ["aaaa1111"]) }],
      "cancel" => ["active", "Cancelled aaaa1111 in 'api-w'; the queue is paused.\n", ->(command) { command.cancel }],
      "skip" => ["held", "Skipped aaaa1111 in 'api-w'; the queue is resumed.\n", ->(command) { command.skip }]
    }.each do |verb, (state, sentence, call)|
      it "is said to keep its worktree by #{verb}" do
        worktree_item(state)
        rows = call.call(command)

        expect(rows.first).to include("checkout" => chosen, "worktree_kept" => true)
        expect(output.string).to eq(sentence + kept_line)
      end

      it "is not said to keep a worktree that is not there by #{verb}" do
        worktree_item(state)
        Dir.rmdir(worktree)
        rows = call.call(command)

        expect(rows.first).to include("checkout" => chosen)
        expect(rows.first).not_to have_key("worktree_kept")
        expect(output.string).to eq(sentence)
      end
    end

    def pass_row(outcome) = {"outcome" => outcome, "id" => "aaaa1111", "kind" => "workflow", "reason" => "x", "run_id" => nil, "next_actions" => [], "checkout" => chosen}

    %w[succeeded failed cancelled interrupted launch_failed].each do |outcome|
      it "is said to keep its worktree by the row of a pass that ends it #{outcome}" do
        allow(advance).to receive(:call).and_return([pass_row(outcome), pass_row("started").except("checkout")])

        rows = command.advance

        expect(rows.map { |each| each["worktree_kept"] }).to eq([true, nil])
        expect(output.string).to include(".\n#{kept_line}Started aaaa1111.\n")
      end
    end

    %w[started active held requeued claim_lost].each do |outcome|
      it "is not said to keep its worktree by a #{outcome} row, which leaves it in the queue" do
        allow(advance).to receive(:call).and_return([pass_row(outcome)])

        expect(command.advance.first).not_to have_key("worktree_kept")
        expect(output.string).not_to include("kept")
      end
    end

    it "is said to keep its worktree by a project's pass" do
      project_advance = double("project_advance", call: [pass_row("failed").merge("workspace" => nil)])
      project_command = described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
        advance: advance, project_advance: project_advance, project_store_factory: ->(name) { project_stores[name] }, member_rule: member_rule, decisions: decisions,
        run_store: run_store, checkout: checkout, go: go, status_scope: status_scope, agent_ensurer: agent_ensurer, agent_running: agent_running,
        clock: clock, working_dir: "/repo/api-w", output: output, error_output: error_output, input: input,
        workflow_catalog: workflow_catalog, workflow_project: workflow_project)

      expect(project_command.advance(project: "api").first).to include("worktree_kept" => true, "position" => nil)
      expect(output.string).to eq("aaaa1111 ended failed.\n#{kept_line}")
    end

    it "warns on skip that its run goes on in its own workspace, where it blocks nothing" do
      worktree_item("held")
      run_in("api.worktree-fix-it")

      row = command.skip.first

      message = "Run r1 is still going in 'api.worktree-fix-it'; it does not block the next start."
      expect(row["warnings"]).to eq([{"code" => "run_still_going", "message" => message}])
      expect(row["next_actions"]).to eq([Workspace::NextAction.build("workflow cancel", "r1")])
      expect(error_output.string).to eq("warning: #{message}\n")
    end

    it "is added again with its worktree and base" do
      worktree_item("active", base: "origin/next")
      command.cancel

      expect(command.history_show(id: "aaaa1111")["next_actions"])
        .to eq([Workspace::NextAction.build("work-queue add", "workflow", "rpiv", "--on-fail", "stop", "--worktree", "--base", "origin/next", "--name", "api-w")])
    end
  end

  describe "#add --project" do
    let(:project_command) do
      described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
        advance: advance, decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
        agent_ensurer: agent_ensurer, agent_running: agent_running, clock: clock, working_dir: "/repo/api-w",
        output: output, error_output: error_output, input: input, project_store_factory: ->(name) { project_stores[name] }, member_rule: member_rule,
        workflow_catalog: workflow_catalog, workflow_project: workflow_project)
    end

    it "lands the item in the project's own file with target any, and not in the workspace's" do
      rows = project_command.add(kind: "workflow", spec: {"workflow" => "rpiv"}, project: "api")

      expect(rows.first).to include("outcome" => "added", "kind" => "workflow")
      expect(project_stores["api"].snapshot["items"].first).to include("kind" => "workflow", "target" => "any", "added_by" => "person")
      expect(store.snapshot["items"]).to be_empty
      expect(output.string).to include("Queued aaaa1111 (workflow) at position 1 in project 'api'.")
    end

    it "resolves the project through the status scope, as advance --project does" do
      project_command.add(kind: "workflow", spec: {}, project: true)

      expect(status_scope).to have_received(:resolve).with(name: nil, project: true, all: nil, working_dir: "/repo/api-w")
    end

    it "pins the item with a member target" do
      project_command.add(kind: "workflow", spec: {}, project: "api", target: "other")

      expect(project_stores["api"].snapshot["items"].first).to include("target" => "other")
    end

    it "refuses a target that names no member" do
      expect { project_command.add(kind: "workflow", spec: {}, project: "api", target: "elsewhere") }
        .to raise_error(Workspace::UsageError, /--target names a member workspace of 'api'/)
      expect(project_stores["api"].snapshot["items"]).to be_empty
    end

    it "refuses a go item when the project has only its main checkout, names both ways out and queues nothing" do
      project.members.replace([main_member])

      expect { project_command.add(kind: "go", spec: {"argument" => "fix it"}, project: "api") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("go_here_unavailable")
        expect(e.message).to include("api (the main checkout)").and include("`workspace start BRANCH`").and include("--worktree").and include("Nothing was queued.")
        expect(e.details).to eq("project" => "api", "path" => "/repo/main", "members" => [{"workspace" => "api", "path" => "/repo/main", "reason" => "main_checkout"}])
      }
      expect(project_stores["api"].snapshot["items"]).to be_empty
    end

    describe "an item no member may ever run" do
      let(:refused) { {"workspace" => "other", "path" => "/repo/other"} }

      def refusal(kind: "workflow", **options)
        project_command.add(kind: kind, spec: {"workflow" => "rpiv"}, project: "api", **options)
        nil
      rescue Workspace::Error => e
        e
      end

      it "is refused when it is pinned to the main checkout though a linked member is there" do
        project.members.unshift(main_member)

        error = refusal(target: "api")
        expect(error).to have_attributes(code: "branch_not_allowed", details: {"project" => "api", "members" => [{"workspace" => "api", "path" => "/repo/main", "reason" => "main_checkout"}]})
        expect(error.message).to include("The target of project 'api' can't run").and include("name it with --target").and include("--worktree")
        expect(project_stores["api"].snapshot["items"]).to be_empty
      end

      it "is refused when it is pinned to a member on the default branch" do
        branches["/repo/other"] = "main"
        expect(refusal(target: "other").details["members"]).to eq([refused.merge("reason" => "default_branch")])
        expect(refusal(kind: "go", target: "other").code).to eq("go_here_unavailable")
      end

      it "is told to take another target or none, not only a worktree, when its target's directory is gone" do
        project.members.last.exists = false

        expect(refusal(target: "other").message).to end_with("Make a worktree workspace with `workspace start BRANCH` and name it with --target, " \
          "or add the item with --worktree and another --target or none. Nothing was queued.")
        branches["/repo/api-w"] = "main"
        expect(refusal(target: "api-w").message).to end_with("or add the item with --worktree. Nothing was queued.")
      end

      it "is refused when every member is the main checkout, gone or on the default branch, with each one's reason" do
        branches["/repo/other"] = "main"
        project.members.replace([main_member, member("api-w", "/repo/api-w", exists: false), member("other", "/repo/other")])
        expect(refusal.details["members"].map { |row| row["reason"] }).to eq(%w[main_checkout gone default_branch])
      end

      it "is refused when the only linked worktree was made for another item, unless it is pinned there" do
        project.members.replace([main_member, member("other", "/repo/other")])
        leave_worktree("other")

        expect(refusal.details["members"].last).to eq(refused.merge("reason" => "item_worktree"))
        expect(refusal(target: "other")).to be_nil
      end

      it "is refused as a go item in a project that is not a git repository, with no way out that needs one" do
        project.vcs = "none"

        error = refusal(kind: "go")
        expect(error.code).to eq("go_here_unavailable")
        expect(error.details["members"].map { |row| row["reason"] }).to eq(%w[no_repository no_repository])
        expect(error.message).not_to include("--worktree")
        expect(refusal).to be_nil
      end

      it "is taken when it gets a worktree of its own" do
        project.members.replace([main_member])
        expect([refusal(worktree: true), refusal(kind: "go", worktree: true)]).to eq([nil, nil])
        expect(member_git).not_to have_received(:worktree_branch)
      end

      it "still answers unchanged for a dedupe key that is queued, and is refused for another" do
        first = project_command.add(kind: "workflow", spec: {}, project: "api", target: "other", dedupe_key: "k").first["id"]
        branches["/repo/other"] = "main"

        expect(project_command.add(kind: "workflow", spec: {}, project: "api", target: "other", dedupe_key: "k").first).to include("outcome" => "unchanged", "id" => first)
        expect(refusal(target: "other", dedupe_key: "l").code).to eq("branch_not_allowed")
      end

      it "is judged without the history when no member needs it, and taken when the history it needs can't be read" do
        allow(histories["api"]).to receive(:entries).and_raise(Errno::EACCES)
        project.members.replace([main_member])
        expect(refusal.code).to eq("branch_not_allowed")
        project.members.push(member("other", "/repo/other"))
        expect(refusal).to be_nil
      end
    end

    describe "an item no member can take now" do
      def warning(**options)
        rows = project_command.add(kind: "workflow", spec: {}, project: "api", **options)
        expect(rows.first["outcome"]).to eq("added")
        rows.first.fetch("warnings", []).find { |each| each["code"] == "no_queue_member" }
      end

      before { daemons_up["api-w"] = true }

      it "is queued with a warning when the one member left has no branch, which it may have later" do
        branches.delete("/repo/other")
        found = warning(target: "other")

        expect(found).to include("project" => "api",
          "items" => [{"id" => "aaaa1111", "target" => "other", "members" => [{"workspace" => "other", "path" => "/repo/other", "reason" => "no_branch"}]}])
        expect(found["message"]).to include("other (on no branch").and include("`workspace work-queue rm aaaa1111 --project api`")
        expect(error_output.string).to eq("Warning: #{found["message"]}\n")
      end

      it "is queued with a warning when no member that may run it has a daemon that answers" do
        found = warning(target: "other")

        expect(found["items"].first["members"].map { |row| row["reason"] }).to eq(["no_daemon"])
        expect(found["message"]).to eq("No member of 'api' can take aaaa1111 now: other (its agent daemon does not answer). `workspace agentd --ensure --name other` starts a daemon that can take it.")
      end

      it "gets no warning when one member that may run it has a daemon" do
        expect(warning).to be_nil
        expect(error_output.string).to be_empty
      end

      it "is warned about with a worktree of its own too, when its target's directory is gone" do
        project.members.last.exists = false
        expect(warning(target: "other", worktree: true)["items"].first["members"].map { |row| row["reason"] }).to eq(["gone"])
      end
    end

    it "tells the person how to start an off project queue" do
      project_command.add(kind: "workflow", spec: {}, project: "api")

      expect(output.string).to include("The project queue is off; run `workspace work-queue enable --project api`")
      expect(project_stores["api"].snapshot["enabled"]).to be_falsey
    end

    it "refuses the project queue when none was wired" do
      bare = described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
        advance: advance, decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
        agent_ensurer: agent_ensurer, agent_running: agent_running, clock: clock, working_dir: "/repo/api-w",
        output: output, error_output: error_output, input: input, workflow_catalog: workflow_catalog, workflow_project: workflow_project)
      expect { bare.add(kind: "workflow", spec: {}, project: "api") }
        .to raise_error(Workspace::Error, /no project queue was wired/)
      expect(stores).not_to have_key("api")
    end

    it "takes a go item with no target when the project has a linked worktree beside its main checkout" do
      project.members.unshift(main_member)

      expect(project_command.add(kind: "go", spec: {"text" => "x"}, project: "api").first).to include("outcome" => "added", "target" => "any")
    end

    it "starts no daemon and warns on the row and error stream when no member daemon answers" do
      rows = project_command.add(kind: "workflow", spec: {}, project: "api")

      expect(ensured).to be_empty
      expect(rows.first["warnings"]).to match([
        hash_including("code" => "no_queue_member"),
        {"code" => "daemon_not_running", "project" => "api",
         "message" => a_string_including("No agent daemon of the members of 'api' is answering", "work-queue advance --project api")}
      ])
      expect(error_output.string).to include("Warning: No agent daemon of the members of 'api' is answering")
    end

    it "adds no warning when a member daemon answers" do
      daemons_up["other"] = true

      expect(project_command.add(kind: "workflow", spec: {}, project: "api").first).not_to have_key("warnings")
    end

    it "sends its finished items to a history stamped with the project, not a workspace" do
      id = project_command.add(kind: "workflow", spec: {}, project: "api").first["id"]

      project_stores["api"].transaction { |q| q.finish(id, outcome: "skipped") }

      expect(project_stores["api"].history.entries.first).to include("id" => id, "project" => "api")
      expect(histories["api-w"].entries).to be_empty
    end

    it "leaves the workspace queue and the status scope alone without --project" do
      project_command.add(kind: "workflow", spec: {})

      expect(status_scope).not_to have_received(:resolve)
      expect(stores).not_to have_key("api")
      expect(store.snapshot["items"].first).to include("kind" => "workflow", "target" => nil)
    end
  end

  describe "#add_list" do
    let(:list) { list_of(task("T1", title: "Add the writer", size: "S"), task("T2", needs: ["T1"])) }
    let(:list_warnings) { [] }
    let(:task_lists) { double("task_lists", from_file: [list, list_warnings], from_run: [list, list_warnings]) }

    def list_of(*tasks) = Workspace::WorkQueueTaskList.new(id: "export-csv", tasks: tasks)

    def source_of(id, **extra) = {"type" => "file", "path" => "/repo/api-w/tasks.json", "list" => "export-csv", "task" => id}.merge(extra.transform_keys(&:to_s))

    def task(id, needs: [], worktree: false, **extra)
      Workspace::WorkQueueTaskList::Task.new(id: id, needs: needs, needs_until: needs.to_h { |need| [need, "completed"] }, spec: {"workflow" => "rpiv", "prompt" => "Do #{id}"},
        dedupe_key: "task-list:export-csv/#{id}", source: source_of(id, **extra), worktree: worktree)
    end

    def finish(id, outcome, run_id: nil, queue: store)
      queue.transaction do |open|
        item = open.claim_next(claimed_by: {"pid" => 1, "started" => nil}, where: ->(each) { each["id"] == id }) if run_id
        open.record_run(id, claim: item["claim"], run_id: run_id) if run_id
        open.finish(id, outcome: outcome)
      end
    end

    def clear_output = output.truncate(0) && output.rewind

    it "queues every task and gives a row for each" do
      rows = command.add_list(from: "tasks.json", headless: true, on_fail: "continue")

      expect(rows).to eq([
        {"outcome" => "added", "id" => "aaaa1111", "position" => 1, "kind" => "workflow", "source" => source_of("T1", title: "Add the writer", size: "S")},
        {"outcome" => "added", "id" => "bbbb2222", "position" => 2, "kind" => "workflow", "source" => source_of("T2")}
      ])
      expect(store.snapshot["items"]).to all(include("headless" => true, "on_fail" => "continue", "added_by" => "person", "target" => nil))
      expect(output.string).to eq(<<~TEXT)
        Queued T1 (Add the writer) as aaaa1111 at position 1 in 'api-w'.
        Queued T2 as bbbb2222 at position 2 in 'api-w'.
        #{described_class::OFF_HINT}
      TEXT
    end

    it "reads a relative path from the working directory and looks workflows up from the named workspace's checkout" do
      command.add_list(from: "plans/tasks.json", name: "other")

      expect(task_lists).to have_received(:from_file).with("/repo/api-w/plans/tasks.json", checkout: "/repo/other")
      expect(stores["other"].snapshot["items"].size).to eq(2)
      expect(store.snapshot["items"]).to be_empty
    end

    it "takes the list of a run" do
      command.add_list(from_run: "wr_1")

      expect(task_lists).to have_received(:from_run).with("wr_1", checkout: "/repo/api-w")
      expect(store.snapshot["items"].size).to eq(2)
    end

    it "leaves queued tasks alone, whatever their state" do
      command.add_list(from: "tasks.json")
      store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      clear_output

      rows = command.add_list(from: "tasks.json", retry_failed: true)

      expect(rows.map { |r| r.slice("outcome", "id", "position") }).to eq([
        {"outcome" => "unchanged", "id" => "aaaa1111", "position" => 1}, {"outcome" => "unchanged", "id" => "bbbb2222", "position" => 2}
      ])
      expect(rows.flat_map(&:keys)).not_to include("last_outcome", "next_actions")
      expect(output.string).to start_with("T1 (Add the writer) is already starting as aaaa1111 at position 1.\nT2 is already queued as bbbb2222 at position 2.\n")
    end

    it "leaves a task that succeeded alone and says where the answer comes from" do
      command.add_list(from: "tasks.json")
      finish("aaaa1111", "succeeded", run_id: "wr_9")
      clear_output

      row = command.add_list(from: "tasks.json").first

      expect(row).to eq("outcome" => "unchanged", "id" => "aaaa1111", "position" => nil, "kind" => "workflow",
        "source" => source_of("T1", title: "Add the writer", size: "S"), "last_outcome" => "succeeded", "run_id" => "wr_9", "finished_at" => "2026-11-20T12:00:00.000Z")
      expect(output.string).to start_with("T1 (Add the writer) already succeeded (run wr_9).\n")
    end

    it "names a task that ended badly, the tasks that need it, and how to queue it again" do
      command.add_list(from: "tasks.json")
      finish("aaaa1111", "failed", run_id: "wr_9")
      clear_output

      rows = command.add_list(from: "tasks.json", headless: true, on_fail: "continue")

      expect(rows.first).to eq("outcome" => "not_queued", "id" => "aaaa1111", "position" => nil, "kind" => "workflow",
        "source" => source_of("T1", title: "Add the writer", size: "S"), "last_outcome" => "failed", "run_id" => "wr_9", "finished_at" => "2026-11-20T12:00:00.000Z",
        "next_actions" => [Workspace::NextAction.build("work-queue add", "--from", "/repo/api-w/tasks.json", "--retry-failed", "--name", "api-w", "--headless", "--on-fail", "continue")])
      expect(rows.last).to include("outcome" => "unchanged", "position" => 1, "needs_unmet" => ["T1"])
      expect(output.string).to start_with(<<~TEXT)
        T1 (Add the writer) was not queued: it ended failed (run wr_9).
        T2 is already queued as bbbb2222 at position 1.
          T2 needs T1, which is not queued.
        To queue T1 again, run `workspace work-queue add --from /repo/api-w/tasks.json --retry-failed --name api-w --headless --on-fail continue`.
      TEXT
    end

    it "names no unmet need of a queued task that was stored without it" do
      allow(task_lists).to receive(:from_file).and_return([list_of(task("T1"), task("T2")), []])
      command.add_list(from: "tasks.json")
      finish("aaaa1111", "failed")
      allow(task_lists).to receive(:from_file).and_return([list, []])
      clear_output

      expect(command.add_list(from: "tasks.json").last).not_to have_key("needs_unmet")
      expect(output.string).not_to include("T2 needs")
    end

    it "names no unmet need of a task that has started or ended" do
      command.add_list(from: "tasks.json")
      finish("aaaa1111", "skipped")
      store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      clear_output

      expect(command.add_list(from: "tasks.json").last).not_to have_key("needs_unmet")
      finish("bbbb2222", "cancelled")
      expect(command.add_list(from: "tasks.json").last).not_to have_key("needs_unmet")
      expect(output.string).not_to include("needs")
    end

    it "queues a task that ended badly again with retry_failed" do
      command.add_list(from: "tasks.json")
      finish("aaaa1111", "failed")

      rows = command.add_list(from: "tasks.json", retry_failed: true)

      expect(rows.first).to include("outcome" => "added", "id" => "cccc3333", "position" => 1)
      expect(rows.first.keys).not_to include("last_outcome", "next_actions")
      expect(rows.last).to include("outcome" => "unchanged", "position" => 2)
    end

    it "offers the retry of a run's list with the run" do
      command.add_list(from_run: "wr_1")
      finish("aaaa1111", "cancelled")

      expect(command.add_list(from_run: "wr_1").first["next_actions"])
        .to eq([Workspace::NextAction.build("work-queue add", "--from-run", "wr_1", "--retry-failed", "--name", "api-w")])
    end

    it "gives every task a worktree of its own, and offers the retry with the same flags" do
      command.add_list(from: "tasks.json", worktree: true, base: "origin/next")
      expect(store.snapshot["items"]).to all(include("worktree" => true, "base" => "origin/next"))
      finish("aaaa1111", "failed", run_id: "wr_9")

      row = command.add_list(from: "tasks.json", worktree: true, base: "origin/next").first

      expect(row["next_actions"].first["args"]).to eq(["--from", "/repo/api-w/tasks.json", "--retry-failed", "--name", "api-w", "--worktree", "--base", "origin/next"])
    end

    it "quotes a path for the shell in the command it prints, and not in the action" do
      command.add_list(from: "my tasks.json")
      finish("aaaa1111", "failed")

      rows = command.add_list(from: "my tasks.json")

      expect(output.string).to include("--from /repo/api-w/my\\ tasks.json --retry-failed")
      expect(rows.first["next_actions"].first["args"]).to include("/repo/api-w/my tasks.json")
    end

    it "shows an escape code in a title as text" do
      allow(task_lists).to receive(:from_file).and_return([list_of(task("T1", title: "red \e[31m")), []])
      command.add_list(from: "tasks.json")
      expect(output.string).to include("Queued T1 (red \\e[31m) as")
    end

    it "starts the daemon once for the whole list" do
      command.add_list(from: "tasks.json")
      expect(ensured).to eq(["api-w"])
    end

    it "says nothing of how to start an enabled queue" do
      store.set_enabled(true)
      command.add_list(from: "tasks.json")
      expect(output.string).not_to include("enable")
    end

    context "with a warning about the run and a daemon that can't be started" do
      let(:list_warnings) { [{"code" => "run_not_completed", "run_id" => "wr_1", "message" => "Run wr_1 is not completed."}, {"code" => "failed_step_passed_over", "message" => "Run wr_1 went on."}] }
      let(:ensure_result) { Workspace::Commands::EnsureAgent::Result.new(:failed, "no answer in 5s") }

      it "puts all of them on the first row and the error stream" do
        rows = command.add_list(from_run: "wr_1")

        expect(rows.first["warnings"].map { |w| w["code"] }).to eq(%w[run_not_completed failed_step_passed_over daemon_not_started])
        expect(rows.last).not_to have_key("warnings")
        expect(error_output.string.lines).to match([
          "Warning: Run wr_1 is not completed.\n", "Warning: Run wr_1 went on.\n", a_string_starting_with("Warning: Could not start the agent daemon of 'api-w'")
        ])
      end

      it "keeps the run's warnings on a dry run" do
        expect(command.add_list(from_run: "wr_1", dry_run: true).first["warnings"]).to eq(list_warnings)
      end
    end

    it "only says what it would do on a dry run" do
      rows = command.add_list(from: "tasks.json", dry_run: true)

      expect(rows.first).to eq("outcome" => "would_add", "id" => nil, "position" => nil, "kind" => "workflow", "source" => source_of("T1", title: "Add the writer", size: "S"))
      expect(output.string).to eq("Would queue T1 (Add the writer) in 'api-w'.\nWould queue T2 in 'api-w'.\nThis was a dry run: nothing was queued.\n")
      expect(Dir.children(dir)).to be_empty
      expect(ensured).to be_empty
    end

    it "names an unmet need of a task a dry run would add" do
      allow(task_lists).to receive(:from_file).and_return([list_of(task("T1")), []])
      command.add_list(from: "tasks.json")
      finish("aaaa1111", "failed")
      allow(task_lists).to receive(:from_file).and_return([list, []])

      expect(command.add_list(from: "tasks.json", dry_run: true).last).to include("outcome" => "would_add", "needs_unmet" => ["T1"])
    end

    it "queues nothing and starts no daemon when the list is refused" do
      allow(task_lists).to receive(:from_file).and_raise(Workspace::Error.new("bad", code: "invalid_task_list"))

      expect { command.add_list(from: "tasks.json") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_task_list") }
      expect(Dir.children(dir)).to be_empty
      expect(ensured).to be_empty
    end

    it "refuses both sources and none" do
      expect { command.add_list }.to raise_error(Workspace::UsageError, /exactly one of --from/)
      expect { command.add_list(from: "a", from_run: "b") }.to raise_error(Workspace::UsageError, /exactly one of --from/)
    end

    context "when no task list source was wired" do
      let(:task_lists) { nil }

      it "refuses" do
        expect { command.add_list(from: "tasks.json") }.to raise_error(Workspace::Error, /no task list source was wired/)
      end
    end

    describe "--project" do
      let(:project_store) { project_stores["api"] }

      it "queues in the project's own queue, looks workflows up from its first member and warns once" do
        rows = command.add_list(from: "tasks.json", project: "api")

        expect(task_lists).to have_received(:from_file).with("/repo/api-w/tasks.json", checkout: "/repo/api-w")
        expect(project_store.snapshot["items"].map { |i| i["target"] }).to eq(%w[any any])
        expect(rows.map { |r| r["target"] }).to eq(%w[any any])
        expect(rows.first["warnings"].map { |w| w["code"] }).to eq(%w[no_queue_member daemon_not_running])
        expect(rows.first["warnings"].first["items"].map { |i| i["id"] }).to eq(%w[aaaa1111 bbbb2222])
        expect(rows.last).not_to have_key("warnings")
        expect(ensured).to be_empty
        expect(output.string).to include("Queued T1 (Add the writer) as aaaa1111 at position 1 in project 'api'.")
        expect(output.string).to include(format(described_class::PROJECT_OFF_HINT, "api"))
      end

      it "pins every task to a member and looks workflows up from its checkout" do
        command.add_list(from: "tasks.json", project: true, target: "other")

        expect(task_lists).to have_received(:from_file).with("/repo/api-w/tasks.json", checkout: "/repo/other")
        expect(project_store.snapshot["items"].map { |i| i["target"] }).to eq(%w[other other])
      end

      it "keeps the target on every kind of row and in the retry" do
        command.add_list(from: "tasks.json", project: "api", target: "other")
        finish("aaaa1111", "failed", queue: project_store)

        rows = command.add_list(from: "tasks.json", project: "api", target: "other")

        expect(rows.map { |r| r.slice("outcome", "target") }).to eq([{"outcome" => "not_queued", "target" => "other"}, {"outcome" => "unchanged", "target" => "other"}])
        expect(rows.first["next_actions"].first["args"]).to eq(["--from", "/repo/api-w/tasks.json", "--retry-failed", "--project", "api", "--target", "other"])
        expect(command.add_list(from: "tasks.json", project: "api", target: "other", retry_failed: true, dry_run: true).first).to include("outcome" => "would_add", "target" => "other")
      end

      describe "when no member may ever run its tasks" do
        before { project.members.replace([main_member]) }

        def code(**options)
          command.add_list(from: "tasks.json", project: "api", **options) && nil
        rescue Workspace::Error => e
          e.code
        end

        it "is refused, on a dry run too, and queues nothing" do
          expect([code, code(dry_run: true)]).to eq(%w[branch_not_allowed branch_not_allowed])
          expect(project_store.snapshot["items"]).to be_empty
        end

        it "is taken with worktrees, for all tasks by the flag or for each by the list" do
          expect(code(worktree: true, dry_run: true)).to be_nil
          allow(task_lists).to receive(:from_file).and_return([list_of(task("T1", worktree: true), task("T2", worktree: true)), []])
          expect(code).to be_nil
          allow(task_lists).to receive(:from_file).and_return([list_of(task("T3", worktree: true), task("T4")), []])
          expect(code).to eq("branch_not_allowed")
        end

        it "can be added again once its tasks are queued" do
          project.members.push(member("other", "/repo/other"))
          command.add_list(from: "tasks.json", project: "api")
          project.members.pop
          expect(command.add_list(from: "tasks.json", project: "api").map { |row| row["outcome"] }).to eq(%w[unchanged unchanged])
        end
      end

      it "refuses a target that names no member before it reads the list, on a dry run too" do
        [false, true].each do |dry_run|
          expect { command.add_list(from: "tasks.json", project: "api", target: "elsewhere", dry_run: dry_run) }
            .to raise_error(Workspace::UsageError, /--target names a member workspace of 'api' \(api-w, other\)/)
        end
        expect(task_lists).not_to have_received(:from_file)
        expect(project_store.snapshot["items"]).to be_empty
      end
    end
  end

  describe "#add with needs" do
    def finish_item(id, outcome, **options)
      store.transaction { |queue| queue.finish(id, outcome: outcome, **options) }
    end

    it "says what a queued need is, stores it and warns of nothing" do
      first = queue_item
      rows = command.add(kind: "workflow", spec: {}, needs: [{"item" => first[0, 4], "until" => "completed"}])

      expect(rows.first).to include("outcome" => "added", "needs" => [{"item" => first, "until" => "completed"}])
      expect(rows.first).not_to have_key("warnings")
      expect(output.string).to include("Item bbbb2222 needs #{first} (rpiv) to succeed; it is queued.")
      expect(error_output.string).to eq("")
    end

    it "says a need on a succeeded item is already met" do
      first = queue_item
      finish_item(first, "succeeded")
      rows = command.add(kind: "workflow", spec: {}, needs: [{"item" => first, "until" => "completed"}])

      expect(output.string).to include("Item bbbb2222 needs #{first}; that is already met.")
      expect(rows.first).not_to have_key("warnings")
    end

    it "warns at once, in text and in the row, of a need on a finished item that failed" do
      first = queue_item
      finish_item(first, "failed")
      rows = command.add(kind: "workflow", spec: {}, needs: [{"item" => first, "until" => "completed"}])

      warning = rows.first["warnings"].first
      expect(warning).to include("code" => "need_failed", "id" => "bbbb2222", "need" => first)
      expect(warning["message"]).to include("ended as failed")
      expect(error_output.string).to include("Warning: #{warning["message"]}")
      expect(store.snapshot["items"].map { |item| item["id"] }).to eq(["bbbb2222"])
    end

    it "keeps the warning of a failed need beside the daemon's" do
      first = queue_item
      finish_item(first, "failed")
      store.set_enabled(true)
      failing = ->(name:) { raise Workspace::Error, "no tmux" }
      cmd = described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
        advance: advance, decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
        agent_ensurer: failing, agent_running: agent_running, clock: clock, working_dir: "/repo/api-w", output: output, error_output: error_output, input: input,
        workflow_catalog: workflow_catalog, workflow_project: workflow_project)
      rows = cmd.add(kind: "workflow", spec: {}, needs: [{"item" => first, "until" => "completed"}])

      expect(rows.first["warnings"].map { |w| w["code"] }).to eq(%w[need_failed daemon_not_started])
    end

    it "is added again with its needs when it ended before it ever started, and without them once it had started" do
      first = queue_item
      unstarted = queue_item(needs: [{"item" => first, "until" => "merged"}])
      finish_item(unstarted, "cancelled", reason: "gone")

      expect(command.history_show(id: unstarted)["next_actions"].first["args"]).to eq(["workflow", "rpiv", "--on-fail", "stop", "--needs", "#{first}:merged", "--name", "api-w"])

      finish_item(first, "succeeded")
      started = queue_item(needs: [{"item" => first, "until" => "completed"}])
      store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      finish_item(started, "failed")

      expect(command.history_show(id: started)["next_actions"].first["args"]).not_to include("--needs")
    end

    it "refuses an unknown need and queues nothing" do
      expect { command.add(kind: "workflow", spec: {}, needs: [{"item" => "zzzz", "until" => "completed"}]) }
        .to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_queue_item") }
      expect(store.snapshot["items"]).to be_empty
    end

    it "puts the needs on a project queue's item, and warns of a failed one" do
      first = project_stores["api"].add(kind: "workflow", spec: {})[1]["id"]
      project_stores["api"].transaction { |queue| queue.finish(first, outcome: "failed") }
      rows = command.add(kind: "workflow", spec: {}, project: "api", needs: [{"item" => first, "until" => "merged"}])

      expect(rows.first["needs"]).to eq([{"item" => first, "until" => "merged"}])
      expect(rows.first["warnings"].first).to include("code" => "need_failed", "need" => first)
    end
  end

  describe "#rm of a needed item" do
    it "warns, in the row and on the error stream, of a queued item that stays and needs a removed one, and still removes" do
      first = queue_item
      follower = queue_item(needs: [{"item" => first, "until" => "completed"}])
      rows = command.rm(ids: [first])

      expect(rows.map { |r| r["id"] }).to eq([first])
      expect(rows.first["warnings"]).to match([include("code" => "needed_item_removed", "items" => [follower], "removed" => [first])])
      expect(error_output.string).to include("Warning: #{follower} stays queued but needs #{first}")
      expect(error_output.string).to include("`work-queue rm #{follower} --name api-w`")
      expect(store.snapshot["items"].map { |item| item["id"] }).to eq([follower])
    end

    it "gives no warning when the need is removed together with its follower" do
      first = queue_item
      follower = queue_item(needs: [{"item" => first, "until" => "completed"}])
      rows = command.rm(ids: [first, follower])

      expect(rows.map { |r| r["warnings"] }).to all(be_nil)
      expect(error_output.string).to eq("")
    end

    it "gives no warning for an item that merely waits for one that stays" do
      first = queue_item
      queue_item(needs: [{"item" => first, "until" => "completed"}])
      other = queue_item

      expect(command.rm(ids: [other]).first).not_to have_key("warnings")
    end

    it "follows a task's need to its list and task, so a retry that stays means no warning" do
      source = {"type" => "file", "list" => "export", "task" => "T1"}
      first = queue_item(source: source)
      retry_task = queue_item(source: source)
      follower = queue_item(needs: [{"item" => first, "until" => "completed", "list" => "export", "task" => "T1"}])

      expect(command.rm(ids: [first]).first).not_to have_key("warnings")
      rows = command.rm(ids: [retry_task])
      expect(rows.first["warnings"].first).to include("code" => "needed_item_removed", "items" => [follower])
    end
  end

  describe "#rm with a project" do
    let(:project_store) { project_stores["api"] }

    def project_item(**options)
      project_store.add(kind: "workflow", spec: {"workflow" => "rpiv"}, **options)[1]["id"]
    end

    it "removes a waiting item whose need has failed from the project's own queue, and nothing from the workspace's" do
      own = queue_item
      first = project_item
      project_store.transaction { |queue| queue.finish(first, outcome: "failed") }
      follower = project_item(needs: [{"item" => first, "until" => "completed"}])

      expect(command.rm(ids: [follower], project: "api")).to eq([{"outcome" => "removed", "id" => follower, "position" => nil, "kind" => "workflow", "project" => "api"}])
      expect(output.string).to include("Removed #{follower} from project 'api'.")
      expect(project_store.snapshot["items"]).to eq([])
      expect(store.snapshot["items"].map { |item| item["id"] }).to eq([own])
    end

    it "names the project's queue in the command its warning offers" do
      first = project_item
      follower = project_item(needs: [{"item" => first, "until" => "completed"}])
      warning = command.rm(ids: [first], project: "api").first["warnings"].first

      expect(warning).to include("code" => "needed_item_removed", "items" => [follower], "removed" => [first])
      expect(warning["message"]).to include("`work-queue rm #{follower} --project api`")
    end
  end

  describe "#rm and #move" do
    it "removes queued items" do
      first = queue_item
      expect(command.rm(ids: [first])).to eq([{"outcome" => "removed", "id" => first, "position" => nil, "kind" => "workflow"}])
    end

    it "moves an item and reports unchanged when nothing moves" do
      queue_item
      second = queue_item
      expect(command.move(id: second, top: true).first).to include("outcome" => "moved", "position" => 1)
      expect(command.move(id: second, top: true).first).to include("outcome" => "unchanged", "position" => 1)
    end

    it "refuses a starting item" do
      id = claim_only
      expect { command.rm(ids: [id]) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_starting") }
      expect { command.move(id: id, bottom: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_starting") }
    end

    it "refuses an active item" do
      id = make_current("active")
      expect { command.rm(ids: [id]) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_active") }
    end
  end

  describe "#hold and #release" do
    it "puts a queued item on hold and takes it off, keeping its place, and says unchanged the second time" do
      first = queue_item
      second = queue_item
      expect(command.hold(id: second)).to eq([{"outcome" => "on_hold", "id" => second, "position" => 2, "kind" => "workflow"}])
      expect(output.string).to include("Put #{second} on hold in 'api-w'").and include("`workspace work-queue release #{second} --name api-w`")
      expect(command.hold(id: second[0, 4]).first).to include("outcome" => "unchanged")
      expect(command.release(id: second).first).to include("outcome" => "released", "position" => 2)
      expect(command.release(id: second).first).to include("outcome" => "unchanged")
      expect(store.snapshot["items"].map { |i| [i["id"], i["on_hold"]] }).to eq([[first, nil], [second, nil]])
    end

    it "works on a project's own queue and names the queue's flags" do
      project_stores["api"].add(kind: "workflow", spec: {"workflow" => "rpiv"})
      id = project_stores["api"].snapshot["items"].first["id"]
      expect(command.hold(id: id, project: "api").first).to include("outcome" => "on_hold", "project" => "api")
      expect(output.string).to include("project 'api'").and include("work-queue release #{id} --project api")
    end

    it "refuses a starting item" do
      id = claim_only
      expect { command.hold(id: id) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_starting") }
    end

    it "shows an item on hold as on_hold in its row, the table, show and status, and offers release" do
      queue_item
      held = queue_item
      queue_item
      command.hold(id: held)
      output.truncate(0)
      queue = command.list["queues"].first
      row = queue["items"].find { |i| i["id"] == held }
      expect(row).to include("state" => "queued", "reason" => "on_hold", "on_hold" => include("at"))
      expect(queue["items"].first).not_to have_key("on_hold")
      expect(output.string).to match(/2   #{held} on_hold/)
      shown = command.show(id: held)
      expect(shown["item"]).to include("reason" => "on_hold")
      expect(shown["next_actions"].first).to include("action" => "work-queue release")
      expect(output.string).to include("#{held} in 'api-w': on_hold workflow").and include("reason on_hold")
      output.truncate(0)
      status = command.status["queues"].first
      expect(status).to include("queued" => 3, "on_hold" => 1)
      expect(output.string).to include("3 queued (1 on hold)")
    end

    it "leaves the on hold count out of the status line when nothing is on hold" do
      queue_item
      command.status
      expect(output.string).to include("1 queued, daemon").and satisfy { |text| !text.include?("on hold") }
    end

    it "words a pass that found every item on hold and names the release command with the queue's flags" do
      id = queue_item
      command.hold(id: id)
      allow(advance).to receive(:call).and_return([{"outcome" => "unchanged", "id" => id, "kind" => "workflow", "reason" => "on_hold", "run_id" => nil, "next_actions" => []}])
      output.truncate(0)
      command.advance
      expect(output.string).to include("every queued item is on hold").and include("`workspace work-queue release #{id} --name api-w`")
    end
  end

  describe "#edit" do
    # An edit is checked the way an add is, so the definition here declares the inputs the
    # items below are given or seeded, and no example but the checked ones overrides `find`.
    let(:workflow_definition) { {"id" => "rpiv", "inputs" => {"task" => {}, "a" => {}, "b" => {}}} }

    it "changes a queued workflow item's prompt, inputs and on_fail, keeping its place" do
      first = queue_item
      second = store.add(kind: "workflow", spec: {"workflow" => "rpiv", "inputs" => {"a" => "1"}}, on_fail: "stop")[1]["id"]
      rows = command.edit(id: second[0, 4], prompt: "New text", inputs: {"b" => "2"}, on_fail: "continue")
      expect(rows).to eq([{"outcome" => "edited", "id" => second, "position" => 2, "kind" => "workflow"}])
      item = store.snapshot["items"].last
      expect(item).to include("on_fail" => "continue", "spec" => {"workflow" => "rpiv", "prompt" => "New text", "inputs" => {"a" => "1", "b" => "2"}})
      expect(store.snapshot["items"].map { |i| i["id"] }).to eq([first, second])
      expect(output.string).to include("Edited #{second} in 'api-w'")
    end

    it "says unchanged when the values are the same" do
      id = queue_item
      command.edit(id: id, prompt: "Same")
      expect(command.edit(id: id, prompt: "Same").first).to include("outcome" => "unchanged")
      expect(output.string).to include("already has these values")
    end

    it "warns that a new prompt is not the task of an item with a task input" do
      id = store.add(kind: "workflow", spec: {"workflow" => "rpiv", "inputs" => {"task" => "Old"}}, on_fail: "stop")[1]["id"]
      row = command.edit(id: id, prompt: "New text").first
      expect(row).to include("outcome" => "edited", "warnings" => [hash_including("code" => "task_input_kept", "id" => id)])
      expect(output.string).not_to include("runs with its new values")
      expect(error_output.string).to include("Warning: #{id} has a `task` input").and include("`workspace work-queue edit #{id} --input task=TEXT --name api-w`")
    end

    it "does not warn when the same edit sets the task input, or gives no prompt" do
      id = store.add(kind: "workflow", spec: {"workflow" => "rpiv", "inputs" => {"task" => "Old"}}, on_fail: "stop")[1]["id"]
      expect(command.edit(id: id, prompt: "New", inputs: {"task" => "New"}).first).not_to have_key("warnings")
      expect(command.edit(id: id, on_fail: "continue").first).not_to have_key("warnings")
      expect(error_output.string).to eq("")
    end

    it "edits an item of a project's own queue" do
      project_stores["api"].add(kind: "workflow", spec: {"workflow" => "rpiv"}, target: "any")
      id = project_stores["api"].snapshot["items"].first["id"]
      expect(command.edit(id: id, project: "api", prompt: "Text").first).to include("outcome" => "edited", "project" => "api")
      expect(project_stores["api"].snapshot["items"].first["spec"]["prompt"]).to eq("Text")
      expect(output.string).to include("project 'api'")
    end

    it "leaves an item on hold on hold" do
      id = queue_item
      command.hold(id: id)
      command.edit(id: id, prompt: "While waiting")
      item = store.snapshot["items"].first
      expect(item["on_hold"]).to include("at")
      expect(item["spec"]["prompt"]).to eq("While waiting")
    end

    it "refuses a stale revision and changes nothing" do
      id = queue_item
      expect { command.edit(id: id, prompt: "x", if_revision: 99) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("stale_revision") }
      expect(store.snapshot["items"].first["spec"]).to eq("workflow" => "rpiv")
    end

    {
      "edit" => ->(c, id) { c.edit(id: id, prompt: "x") },
      "hold" => ->(c, id) { c.hold(id: id) },
      "release" => ->(c, id) { c.release(id: id) }
    }.each do |verb, call|
      it "refuses an active item with item_active on #{verb}" do
        id = make_current("active")
        expect { call.call(command, id) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_active") }
      end

      it "refuses a held item with item_active on #{verb} and says its run waits for a person" do
        id = make_current("held", reason: "gate")
        expect { call.call(command, id) }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("item_active")
          expect(e.message).to include("waits for a person")
        }
      end
    end

    it "refuses a starting item with item_starting" do
      id = claim_only
      expect { command.edit(id: id, prompt: "x") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_starting") }
    end

    it "refuses an edit that leaves a required input missing, and changes nothing" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {"pr" => {"required" => true}, "task" => {}}})
      allow(workflow_catalog).to receive(:find).and_return(definition)
      id = queue_item

      expect { command.edit(id: id, prompt: "New text") }
        .to raise_error(Workspace::UsageError) { |e|
          expect(e.message).to include("needs input pr").and include("Pass --input pr=VALUE.")
        }
      expect(store.snapshot["items"].first["spec"]).to eq("workflow" => "rpiv")
    end

    it "lands an edit that satisfies the inputs" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {"pr" => {"required" => true}}})
      allow(workflow_catalog).to receive(:find).and_return(definition)
      id = queue_item

      rows = command.edit(id: id, inputs: {"pr" => "12"})

      expect(rows.first).to include("outcome" => "edited", "id" => id)
      expect(store.snapshot["items"].first["spec"]["inputs"]).to eq("pr" => "12")
    end

    it "checks the merged inputs, the stored ones beside the new" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {"pr" => {"pattern" => "\\d+"}, "mode" => {"pattern" => "[a-z]+"}}})
      allow(workflow_catalog).to receive(:find).and_return(definition)
      id = store.add(kind: "workflow", spec: {"workflow" => "rpiv", "inputs" => {"pr" => "12"}}, on_fail: "stop")[1]["id"]

      expect { command.edit(id: id, inputs: {"mode" => "12"}) }
        .to raise_error(Workspace::UsageError, /Input mode of workflow rpiv does not match its pattern/)
      expect(store.snapshot["items"].first["spec"]["inputs"]).to eq("pr" => "12")
    end

    it "lands an edit whose new prompt seeds the declared task input" do
      id = queue_item

      rows = command.edit(id: id, prompt: "New text")

      expect(rows.first).to include("outcome" => "edited", "id" => id)
      expect(store.snapshot["items"].first["spec"]["prompt"]).to eq("New text")
    end

    it "skips the missing-required check for a ref item but still refuses an unknown input name" do
      definition = double("definition", to_h: {"id" => "rpiv", "inputs" => {"pr" => {"required" => true}}})
      allow(workflow_catalog).to receive(:find).and_return(definition)
      id = store.add(kind: "workflow", spec: {"workflow" => "rpiv", "ref" => "PROJ-1", "inputs" => {}}, on_fail: "stop")[1]["id"]

      expect(command.edit(id: id, on_fail: "continue").first).to include("outcome" => "edited", "id" => id)
      expect { command.edit(id: id, inputs: {"prx" => "1"}) }
        .to raise_error(Workspace::UsageError, /has no input "prx"/)
    end

    it "warns and lands anyway when the workflow's definition cannot be resolved" do
      allow(workflow_catalog).to receive(:find).and_raise(Workspace::Error.new("No workflow definition has that id.", code: "unknown_workflow"))
      id = queue_item

      rows = command.edit(id: id, prompt: "New text")

      expect(rows.first).to include("outcome" => "edited", "id" => id)
      expect(error_output.string).to include("Warning: could not check the inputs of workflow 'rpiv': No workflow definition has that id.")
    end

    it "does not check an edit of a project's own queue" do
      project_stores["api"].add(kind: "workflow", spec: {"workflow" => "rpiv"}, target: "any")
      id = project_stores["api"].snapshot["items"].first["id"]

      expect(command.edit(id: id, project: "api", prompt: "Text").first).to include("outcome" => "edited", "project" => "api")

      expect(workflow_catalog).not_to have_received(:find)
    end
  end

  describe "#enable, #disable and #resume" do
    it "toggles the queue and reports no change the second time" do
      expect(command.enable.first["outcome"]).to eq("enabled")
      expect(command.enable.first["outcome"]).to eq("unchanged")
      expect(command.disable.first["outcome"]).to eq("disabled")
      expect(store.snapshot["enabled"]).to eq(false)
    end

    it "records no event when it refuses to resume a queue at its limit" do
      events = []
      event_log = double("event_log")
      allow(event_log).to receive(:record) { |type:, **| events << type }
      stores["api-w"] = Workspace::WorkQueueStore.new(path: File.join(dir, "events.json"), history: history, clock: clock, workspace: "api-w", event_log: event_log)
      store.pause("queue_limit_reached")

      expect { command.resume }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("queue_limit_reached") }
      expect(events).to eq(["work_queue_paused"])
    end

    it "makes sure the workspace's agent daemon runs on enable and add, and not on disable" do
      command.enable(name: "other")
      command.disable(name: "other")
      command.add(kind: "workflow", spec: {})

      expect(ensured).to eq(%w[other api-w])
    end

    context "when the agent daemon can't be started" do
      let(:ensure_result) { Workspace::Commands::EnsureAgent::Result.new(:failed, "no answer in 5s") }

      it "keeps the change and warns on the row and the error stream" do
        rows = command.enable
        expect(rows.first["outcome"]).to eq("enabled")
        expect(rows.first["warnings"]).to eq([{"code" => "daemon_not_started", "workspace" => "api-w",
                                               "message" => "Could not start the agent daemon of 'api-w' (no answer in 5s); the queue moves only on `workspace work-queue advance` until `workspace agentd --ensure --name api-w` starts it."}])
        expect(error_output.string).to include("Warning: Could not start the agent daemon of 'api-w' (no answer in 5s)")
        expect(store.snapshot["enabled"]).to eq(true)
      end

      it "names an unusable pipeline config, and takes a raising ensurer as a warning too" do
        invalid = described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
          advance: advance, decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
          agent_ensurer: ->(name:) { Workspace::Commands::EnsureAgent::Result.new(:invalid_config) }, agent_running: agent_running,
          clock: clock, working_dir: "/repo/api-w", output: output, error_output: error_output, input: input,
          workflow_catalog: workflow_catalog, workflow_project: workflow_project)
        raising = described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
          advance: advance, decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
          agent_ensurer: ->(name:) { raise Workspace::Error, "unknown workspace\nmore" }, agent_running: agent_running,
          clock: clock, working_dir: "/repo/api-w", output: output, error_output: error_output, input: input,
          workflow_catalog: workflow_catalog, workflow_project: workflow_project)

        expect(invalid.add(kind: "workflow", spec: {}).first["warnings"].first["message"]).to include("(its pipeline config can't be used)")
        expect(raising.enable.first["warnings"].first["message"]).to include("(unknown workspace)")
      end
    end

    it "clears the pause and nothing else" do
      store.set_enabled(true)
      id = queue_item
      store.pause("failed_check")
      expect(command.resume.first["outcome"]).to eq("resumed")
      expect(command.resume.first["outcome"]).to eq("unchanged")
      expect(store.snapshot).to include("paused" => nil, "enabled" => true)
      expect(store.snapshot["items"].map { |i| i["id"] }).to eq([id])
    end

    describe "--project" do
      it "toggles and resumes the project's own queue, not a workspace's, and starts no daemon" do
        daemons_up["api-w"] = true
        rows = command.enable(project: "api")
        expect(rows).to eq([{"outcome" => "enabled", "id" => nil, "position" => nil, "kind" => nil, "project" => "api"}])
        expect(project_stores["api"].snapshot["enabled"]).to eq(true)
        expect(ensured).to eq([])

        command.disable(project: "api")
        expect(project_stores["api"].snapshot["enabled"]).to eq(false)

        project_stores["api"].set_enabled(true)
        project_stores["api"].pause("failed_check")
        expect(command.resume(project: "api").first).to include("outcome" => "resumed", "project" => "api")
        expect(project_stores["api"].snapshot).to include("paused" => nil, "enabled" => true)
        expect(command.resume(project: "api").first).to include("outcome" => "unchanged")
      end

      it "names the project in the sentence, and the second enable as unchanged" do
        command.enable(project: "api")
        expect(output.string).to include("The queue of project 'api' is enabled.")
        output.truncate(0)
        command.enable(project: "api")
        expect(output.string).to include("The queue of project 'api' is already enabled.")
      end

      it "warns on enable when no member daemon answers, and not on disable" do
        rows = command.enable(project: "api")
        expect(rows.first["warnings"]).to eq([{"code" => "daemon_not_running", "project" => "api",
                                               "message" => format(described_class::PROJECT_DAEMON_HINT, "api", "api")}])
        expect(error_output.string).to include("Warning: No agent daemon of the members of 'api' is answering")
        error_output.truncate(0)
        expect(command.disable(project: "api").first["warnings"]).to be_nil
        expect(error_output.string).to be_empty
      end

      it "warns nothing when a member daemon answers" do
        daemons_up["api-w"] = true
        expect(command.enable(project: "api").first["warnings"]).to be_nil
      end

      it "leaves the workspace queues alone" do
        command.enable(project: "api")
        command.disable(project: "api")
        expect(store.snapshot).not_to have_key("enabled")
        expect(stores["other"].snapshot).not_to have_key("enabled")
      end
    end
  end

  {"a workspace's queue" => [{}, "'api-w'", ["--name", "api-w"]],
   "a project's queue" => [{project: "api"}, "project 'api'", ["--project", "api"]]}.each do |title, (target, label, flags)|
    describe "#enable and the limits of #{title}" do
      let(:queue) { target.empty? ? store : project_stores["api"] }
      let(:address) { flags.join(" ") }
      let(:limits) { queue.snapshot["limits"] }

      before do
        daemons_up["api-w"] = true
        allow(run_store).to receive(:run) do |id|
          Workspace::WorkflowRun.from_h("id" => id, "state" => "completed", "definition" => {}, "current" => "a",
            "steps" => {"a" => {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed", "usage" => {"input_tokens" => 600}}]}})
        end
      end

      define_method(:enable) do |**options|
        output.truncate(0)
        output.rewind
        command.enable(**target, **options).first
      end

      def limited(max_runs: nil, max_tokens: nil, runs: 0, on: true)
        queue.transaction do |q|
          q.set_enabled(true)
          q.set_limits(max_runs: max_runs, max_tokens: max_tokens)
          runs.times { |i| q.count_run("wr_#{i}", started_at: nil) }
          q.set_enabled(on)
        end
      end

      define_method(:pause_at_limit) do
        queue.transaction { |q| Workspace::WorkQueueLimits.new(run_store: run_store).refuse(q, flags) }
      end

      def reading(max_runs, max_tokens, runs, reached:)
        {"set_at" => "2026-11-20T12:00:00.000Z", "runs" => {"used" => runs, "allowed" => max_runs},
         "tokens" => {"used" => runs * 600, "allowed" => max_tokens, "uncounted" => 0}, "reached" => reached}
      end

      it "sets limits on an off queue that had others" do
        limited(max_runs: 9, runs: 1, on: false)

        result = enable(max_runs: 2, max_tokens: 900_000)

        expect(queue.snapshot["enabled"]).to eq(true)
        expect(limits).to eq("max_runs" => 2, "max_tokens" => 900_000, "set_at" => "2026-11-20T12:00:00.000Z", "runs" => [])
        expect(result).to include("outcome" => "enabled", "limits" => reading(2, 900_000, 0, reached: false))
        expect(result).not_to include("limits_removed", "next_actions")
        expect(output.string).to eq("The queue of #{label} is enabled.\nIt is limited to 2 runs and 900000 tokens, and a new count has started.\n")
      end

      it "replaces both limits and the count on a queue that is on, and says enabled" do
        limited(max_runs: 9, max_tokens: 5000, runs: 2)

        expect(enable(max_runs: 1)).to include("outcome" => "enabled", "limits" => reading(1, nil, 0, reached: false))
        expect(limits).to include("max_runs" => 1, "max_tokens" => nil, "runs" => [])
        expect(output.string).to end_with("It is limited to 1 run, and a new count has started.\n")
      end

      it "lifts a pause at the limit when given a limit" do
        limited(max_runs: 1, runs: 1)
        pause_at_limit

        expect(enable(max_runs: 1)).to include("outcome" => "enabled")
        expect(queue.snapshot["paused"]).to be_nil
        expect(limits["runs"]).to eq([])
      end

      it "keeps a pause with another cause when given a limit, and says how to go on" do
        queue.set_enabled(true)
        queue.pause("failed")

        result = enable(max_tokens: 700)

        expect(queue.snapshot["paused"]).to include("reason" => "failed")
        expect(result).to include("outcome" => "enabled", "next_actions" => [Workspace::NextAction.build("work-queue resume", *flags)])
        expect(output.string).to eq("The queue of #{label} is enabled.\nIt is limited to 700 tokens, and a new count has started.\n" \
          "It is still paused (failed); run `workspace work-queue resume #{address}` to go on.\n")
      end

      it "keeps the limits and the count of a queue that is on, writing nothing" do
        limited(max_runs: 3, runs: 1)
        before = queue.snapshot

        result = enable

        expect(queue.snapshot).to eq(before)
        expect(result).to include("outcome" => "unchanged", "limits" => reading(3, nil, 1, reached: false))
        expect(result).not_to have_key("next_actions")
        expect(output.string).to eq("The queue of #{label} is already enabled.\nIt keeps its limits and its count: 1 of 3 runs, 600 tokens.\n")
      end

      it "says a limit is reached when nothing has paused the queue for it yet" do
        limited(max_tokens: 600, runs: 1)

        result = enable

        expect(result).to include("outcome" => "unchanged", "limits" => reading(nil, 600, 1, reached: true))
        expect(queue.snapshot["paused"]).to be_nil
        expect(output.string).to eq("The queue of #{label} is already enabled.\nIt keeps its limits and its count: 1 run, 600 of 600 tokens. " \
          "It has reached a limit, so it will pause instead of starting the next item.\n")
      end

      it "keeps the limits of a queue that is on and paused with another cause, and offers resume" do
        limited(max_runs: 3, runs: 1)
        queue.pause("failed")

        result = enable

        expect(result).to include("outcome" => "unchanged", "limits" => reading(3, nil, 1, reached: false),
          "next_actions" => [Workspace::NextAction.build("work-queue resume", *flags)])
        expect(queue.snapshot["paused"]).to include("reason" => "failed")
        expect(output.string).to end_with("It is still paused (failed); run `workspace work-queue resume #{address}` to go on.\n")
      end

      it "leaves a queue paused at its limit paused, and says how to go on" do
        limited(max_runs: 1, runs: 1)
        pause_at_limit
        before = queue.snapshot

        result = enable

        expect(queue.snapshot).to eq(before)
        expect(result).to include("outcome" => "unchanged", "limits" => reading(1, nil, 1, reached: true),
          "next_actions" => [Workspace::WorkQueueLimits.enable_action(before["limits"], flags, why: "queue_limit_reached")])
        expect(result).not_to have_key("reason")
        expect(output.string).to eq("The queue of #{label} is already enabled.\nIt is still paused at its limit: 1 of 1 runs, 600 tokens. " \
          "To go on, run `workspace work-queue enable --max-runs N #{address}`.\n")
      end

      it "offers the enable action for a pause at a limit the file no longer holds" do
        queue.set_enabled(true)
        queue.pause("queue_limit_reached")

        result = enable

        expect(result["outcome"]).to eq("unchanged")
        expect(result).not_to have_key("limits")
        expect(result["next_actions"].first).to include("action" => "work-queue enable", "args" => flags, "needs" => [include("flag" => "--max-runs")])
        expect(output.string).to end_with("It is still paused at its limit. To go on, run `workspace work-queue enable --max-runs N #{address}`.\n")
      end

      it "removes the limits of an off queue, lifts a pause they caused and names them" do
        limited(max_runs: 1, max_tokens: 5000, runs: 1)
        pause_at_limit
        queue.set_enabled(false)

        result = enable

        expect(queue.snapshot).to include("enabled" => true, "paused" => nil)
        expect(queue.snapshot).not_to have_key("limits")
        expect(result).to include("outcome" => "enabled", "limits_removed" => {"max_runs" => 1, "max_tokens" => 5000})
        expect(result).not_to include("limits", "next_actions")
        expect(output.string).to eq("The queue of #{label} is enabled.\nIts earlier limits were removed: 1 run and 5000 tokens.\n")
      end

      it "adds nothing to the row or the text of a queue without limits" do
        expect(enable.keys - ["project"]).to eq(%w[outcome id position kind])
        expect(output.string).to eq("The queue of #{label} is enabled.\n")
        expect(enable.keys - ["project"]).to eq(%w[outcome id position kind])
        expect(output.string).to eq("The queue of #{label} is already enabled.\n")
      end

      define_method(:resume) { command.resume(**target).first }
      define_method(:doc) { |verb| ((verb == :list) ? command.list(**target) : command.status(**target))["queues"].last }
      define_method(:limit_action) { |limits, why| Workspace::WorkQueueLimits.enable_action(limits, flags, why: why) }

      it "refuses to resume at the limit, writing nothing" do
        limited(max_runs: 1, runs: 1)
        pause_at_limit
        before = queue.snapshot

        expect { resume }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("queue_limit_reached")
          expect(e.message).to eq("The queue of #{label} is paused at its limit: 1 of 1 runs, 600 tokens. Resume does not lift a limit. " \
            "To go on, run `workspace work-queue enable --max-runs N #{address}`.")
          expect(e.details).to eq("limits" => reading(1, nil, 1, reached: true),
            "next_actions" => [limit_action(before["limits"], "queue_limit_reached")])
        }
        expect(queue.snapshot).to eq(before)
        expect(output.string).to eq("")
      end

      it "says an off queue loses its limits when it refuses to resume one" do
        limited(max_runs: 1, runs: 1)
        pause_at_limit
        queue.set_enabled(false)

        expect { resume }.to raise_error(Workspace::Error) { |e|
          expect(e.message).to end_with("To go on, run `workspace work-queue enable --max-runs N #{address}`. Without the limit flags its limits are removed.")
          expect(e.details["next_actions"]).to eq([limit_action(limits, "queue_off_with_limits")])
        }
      end

      it "shows fresh limits in status, with an uncounted attempt, and not in list" do
        limited(max_runs: 5, max_tokens: 900_000, runs: 1)
        allow(run_store).to receive(:run) do |id|
          Workspace::WorkflowRun.from_h("id" => id, "state" => "completed", "definition" => {}, "current" => "a",
            "steps" => {"a" => {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed", "usage" => {"input_tokens" => 600}}, {"n" => 2, "outcome" => "passed"}]}})
        end
        output.truncate(0)
        output.rewind
        row = doc(:status)

        expect(row["limits"]).to eq("set_at" => "2026-11-20T12:00:00.000Z", "runs" => {"used" => 1, "allowed" => 5},
          "tokens" => {"used" => 600, "allowed" => 900_000, "uncounted" => 1}, "reached" => false)
        expect(output.string).to include("  limits since 2026-11-20T12:00:00.000Z: 1 of 5 runs, at least 600 of 900000 tokens (1 attempt with no recorded tokens)\n")
        expect(doc(:list)).not_to have_key("limits")
      end

      it "shows status for a queue whose run file is gone" do
        limited(max_runs: 5, runs: 1)
        allow(run_store).to receive(:run).and_raise(Errno::ENOENT)
        expect(doc(:status)["limits"]["tokens"]).to include("used" => 0, "uncounted" => 1)
      end

      it "gives a queue without limits no limits key or line" do
        queue.transaction { |q| q.set_enabled(true) }
        expect(doc(:status)).not_to have_key("limits")
        expect(output.string.lines.grep(/queued/).size).to eq(output.string.lines.size)
      end

      it "shows a token limit on its own in status" do
        limited(max_tokens: 900_000, runs: 1)
        output.truncate(0)
        output.rewind

        expect(doc(:status)["limits"]).to eq(reading(nil, 900_000, 1, reached: false))
        expect(output.string).to include("  limits since 2026-11-20T12:00:00.000Z: 1 run, 600 of 900000 tokens\n")
      end

      it "marks a reached limit in status, and reads without writing the queue" do
        limited(max_runs: 1, runs: 1)
        revision = queue.snapshot["revision"]
        output.truncate(0)
        output.rewind

        expect(doc(:status)["limits"]).to include("reached" => true)
        expect(output.string).to match(/limits since \S+: 1 of 1 runs, .*\(reached\)$/)
        expect(queue.snapshot["revision"]).to eq(revision)
      end

      it "refuses to resume a limit pause whose file holds no limits, from the figures of the pause" do
        queue.set_enabled(true)
        queue.pause("queue_limit_reached", detail: reading(nil, 600, 1, reached: true))

        expect { resume }.to raise_error(Workspace::Error) { |e|
          expect(e.message).to include("at its limit: 1 run, 600 of 600 tokens.")
          expect(e.details["limits"]).to eq(reading(nil, 600, 1, reached: true))
          expect(e.details["next_actions"].first["needs"]).to eq([{"name" => "max_tokens", "flag" => "--max-tokens", "min" => 1, "suggested" => 600}])
        }
      end

      it "refuses to resume a limit pause with no figures at all, asking for max_runs" do
        queue.set_enabled(true)
        queue.pause("queue_limit_reached")

        expect { resume }.to raise_error(Workspace::Error) { |e|
          expect(e.message).to include("is paused at its limit. Resume")
          expect(e.details).to eq("next_actions" => [limit_action(nil, "queue_limit_reached")])
        }
      end

      it "resumes a queue with limits that is paused with another cause" do
        limited(max_runs: 3, runs: 1)
        queue.pause("failed")

        expect(resume).to include("outcome" => "resumed")
        expect(queue.snapshot["paused"]).to be_nil
        expect(limits).to include("max_runs" => 3)
        expect(output.string).to eq("Resumed the queue of #{label}.\n")
        expect(resume).to include("outcome" => "unchanged")
      end

      %i[list status].each do |verb|
        it "offers the enable action instead of resume in #{verb} for a queue paused at its limit" do
          limited(max_runs: 1, runs: 1)
          pause_at_limit

          expect(doc(verb)).to include("state" => "paused", "next_actions" => [limit_action(limits, "queue_limit_reached")])
        end

        it "offers one enable action with needs in #{verb} for an off queue with limits, paused at them or not" do
          limited(max_runs: 1, max_tokens: 5000, runs: 1, on: false)
          expect(doc(verb)).to include("state" => "off", "next_actions" => [limit_action(limits, "queue_off_with_limits")])

          pause_at_limit
          expect(doc(verb)).to include("state" => "paused", "next_actions" => [limit_action(limits, "queue_off_with_limits")])
        end

        it "offers resume and the enable action with needs in #{verb} for an off queue with limits and another pause" do
          limited(max_runs: 1, on: false)
          queue.pause("failed")

          expect(doc(verb)["next_actions"]).to eq([Workspace::NextAction.build("work-queue resume", *flags), limit_action(limits, "queue_off_with_limits")])
        end

        it "offers an enable action with needs in #{verb} for a limit pause whose file holds no limits, on or off" do
          queue.set_enabled(true)
          queue.pause("queue_limit_reached")
          expect(doc(verb)["next_actions"]).to eq([limit_action(nil, "queue_limit_reached")])

          queue.set_enabled(false)
          expect(doc(verb)["next_actions"]).to eq([limit_action(nil, "queue_off_with_limits")])
        end

        it "offers the plain enable action in #{verb} for an off queue without limits" do
          expect(doc(verb)["next_actions"]).to eq([Workspace::NextAction.build("work-queue enable", *flags)])
        end
      end

      it "says in add and list that an off queue's limits go without the flags" do
        limited(max_runs: 3, max_tokens: 5000, on: false)
        advancer = target.empty? ? "the agent daemon" : "a member's agent daemon"
        line = "queue is off; run `workspace work-queue enable --max-runs N --max-tokens N #{address}` and #{advancer} advances it. " \
          "Without the limit flags its limits are removed.\n"

        command.add(kind: "workflow", spec: {"workflow" => "rpiv"}, **target)
        expect(output.string).to end_with(line)

        output.truncate(0)
        output.rewind
        command.list(**target)
        expect(output.string).to end_with(line)
      end
    end
  end

  describe "#skip" do
    it "prints its warning to stderr once under the CLI's --json" do
      make_current("held", reason: "failed_check")
      err = StringIO.new
      out = StringIO.new
      invocation = Workspace::CLI::Invocation.new(output: Workspace::OutputGate.new(out), error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: true, env: {})
      gated = described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] }, advance: advance, decisions: decisions,
        run_store: run_store, checkout: checkout, go: go, status_scope: status_scope, agent_ensurer: agent_ensurer, agent_running: agent_running,
        clock: clock, working_dir: "/repo/api-w", output: invocation.output, error_output: err, input: input,
        workflow_catalog: workflow_catalog, workflow_project: workflow_project)

      Workspace::CLI::WorkQueue.new(work_queue_command: gated, common: Workspace::CLI::Common.new).call("work-queue", ["skip", "--json"], invocation)

      expect(err.string.scan("Run r1 is still going").size).to eq(1)
      expect(JSON.parse(out.string)["warnings"].size).to eq(1)
    end

    it "skips the held item, clears the pause and warns about a run still going" do
      id = make_current("held", reason: "failed_check")
      store.pause("failed_check")
      row = command.skip.first
      expect(row).to include("outcome" => "skipped", "id" => id, "run_id" => "r1")
      expect(row["next_actions"]).to eq([Workspace::NextAction.build("workflow cancel", "r1")])
      expect(row["warnings"]).to eq([{"code" => "run_still_going", "message" => "Run r1 is still going and blocks the next start until it ends."}])
      expect(store.snapshot).to include("paused" => nil, "items" => [])
      expect(history.entries.first).to include("id" => id, "outcome" => "skipped")
      expect(decisions).not_to have_received(:cancel)
    end

    it "adds no warning when the run has ended" do
      allow(run_store).to receive(:run).and_return(Workspace::WorkflowRun.from_h("id" => "r1", "state" => "completed", "workspace" => "api-w"))
      make_current("held", reason: "gate")
      expect(command.skip.first).not_to have_key("warnings")
    end

    it "refuses with item_not_held and a resume next action when nothing is held" do
      expect { command.skip }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("item_not_held")
        expect(e.details["next_actions"]).to eq([Workspace::NextAction.build("work-queue resume", "--name", "api-w")])
      }
    end

    it "names enable, not resume, when nothing is held and the queue is paused at its limit" do
      queued = queue_item
      store.set_enabled(true)
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
      store.pause("queue_limit_reached", detail: {"runs" => {"used" => 1, "allowed" => 1}, "tokens" => {"used" => 600, "allowed" => nil, "uncounted" => 0}})
      action = Workspace::WorkQueueLimits.enable_action(store.snapshot["limits"], ["--name", "api-w"], why: "queue_limit_reached")

      expect { command.skip }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("item_not_held")
        expect(e.message).to eq("No item is held in 'api-w'; its queue is paused at its limit: 1 of 1 runs, 600 tokens. " \
          "To go on, run `workspace work-queue enable --max-runs N --name api-w`.")
        expect(e.details["next_actions"]).to eq([action])
      }
      expect { command.skip(id: queued) }.to raise_error(Workspace::Error) { |e| expect(e.details["next_actions"]).to eq([action]) }
    end

    it "refuses a queued item" do
      queued = queue_item
      expect { command.skip(id: queued) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_not_held") }
    end

    it "refuses an active item" do
      active = make_current("active")
      expect { command.skip(id: active) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_not_held") }
      expect(store.snapshot["items"].first["state"]).to eq("active")
    end

    it "refuses a starting item" do
      claim_only
      expect { command.skip }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_starting") }
    end
  end

  describe "as an agent" do
    let(:caller_identity) { FixedCaller.agent(pane: "%7") }
    let(:via) { {"kind" => "claude", "pane" => "%7", "session" => nil} }

    it "stores the agent and its via on an added item" do
      command.add(kind: "workflow", spec: {})
      expect(store.snapshot["items"].first).to include("added_by" => "agent", "added_via" => via)
    end

    it "stores who held, released and edited an item" do
      command.add(kind: "go", spec: {"task" => "one two"})
      id = store.snapshot["items"].first["id"]
      command.hold(id: id)
      expect(store.snapshot["items"].first["held_by"]).to include("actor" => "agent", "via" => via)
      command.release(id: id)
      expect(store.snapshot["items"].first["released_by"]).to include("actor" => "agent", "via" => via)
      command.edit(id: id, on_fail: "continue")
      expect(store.snapshot["items"].first["edited_by"]).to include("actor" => "agent", "via" => via)
    end

    it "passes the agent to the run cancel and records it on the history entry" do
      id = make_current("active")
      command.cancel
      expect(decisions).to have_received(:cancel).with("r1", actor: "agent", via: via)
      expect(history.entries.first).to include("id" => id, "actor" => "agent", "via" => via)
    end
  end

  describe "#cancel" do
    it "cancels the current item without an id, then pauses" do
      id = make_current("active")
      rows = command.cancel
      expect(decisions).to have_received(:cancel).with("r1", actor: "person", via: nil)
      expect(rows).to eq([{"outcome" => "cancelled", "id" => id, "position" => nil, "kind" => "workflow", "run_id" => "r1"}])
      expect(store.snapshot["paused"]).to include("reason" => "cancelled")
      expect(history.entries.first).to include("id" => id, "outcome" => "cancelled")
    end

    it "cancels a given held item" do
      id = make_current("held", reason: "gate")
      command.cancel(id: id[0, 4])
      expect(decisions).to have_received(:cancel).with("r1", actor: "person", via: nil)
    end

    it "needs a branch only for the pass of and_continue" do
      make_current("active")
      command.cancel
      expect(checkout).to have_received(:resolve).with(nil, working_dir: anything, allow_detached: true)

      make_current("active")
      command.cancel(and_continue: true)
      expect(checkout).to have_received(:resolve).with(nil, working_dir: anything, allow_detached: false)
    end

    it "goes on with and_continue: no pause and a pass" do
      make_current("active")
      rows = command.cancel(and_continue: true)
      expect(rows.map { |r| r["outcome"] }).to eq(%w[cancelled started])
      expect(rows.last["position"]).to be_nil
      expect(store.snapshot["paused"]).to be_nil
      expect(advance).to have_received(:call).with(workspace: "api-w", checkout: Workspace::Commands::WorkflowStart::Here.new(workspace: "api-w", path: "/repo/api-w", caller_pane: nil))
    end

    it "clears an existing pause with and_continue, so the pass can start the next item" do
      make_current("held", reason: "failed_check")
      store.pause("failed_check")
      command.cancel(and_continue: true)
      expect(store.snapshot["paused"]).to be_nil
    end

    context "when the item's run has already ended" do
      let(:run_state) { "completed" }

      it "records the item cancelled without cancelling the run" do
        id = make_current("active")
        command.cancel
        expect(decisions).not_to have_received(:cancel)
        expect(history.entries.first).to include("id" => id, "outcome" => "cancelled")
      end
    end

    it "leaves the item and the queue unchanged when cancelling the run raises" do
      id = make_current("active")
      allow(decisions).to receive(:cancel).and_raise(Workspace::Error.new("boom", code: "unknown_run"))
      expect { command.cancel }.to raise_error(Workspace::Error, "boom")
      expect(store.snapshot["items"].map { |i| [i["id"], i["state"]] }).to eq([[id, "active"]])
      expect(store.snapshot["paused"]).to be_nil
      expect(history.entries).to be_empty
    end

    it "refuses a queued id with item_not_active" do
      queued = queue_item
      expect { command.cancel(id: queued) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_not_active") }
    end

    it "refuses with nothing current" do
      expect { command.cancel }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_not_active") }
    end

    it "refuses a starting item and cancels nothing" do
      claim_only
      expect { command.cancel }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_starting") }
      expect(decisions).not_to have_received(:cancel)
    end
  end

  describe "#advance" do
    it "runs a pass in the named workspace's own root" do
      rows = command.advance(name: "other")
      expect(advance).to have_received(:call).with(workspace: "other", checkout: Workspace::Commands::WorkflowStart::Here.new(workspace: "other", path: "/repo/other", caller_pane: nil))
      expect(rows.first).to include("outcome" => "started", "position" => nil)
      expect(output.string).to eq("Started aaaa1111 (run r9).\n")
    end

    row_of = lambda do |outcome, reason: nil, id: "aaaa1111", run_id: "r9"|
      {"outcome" => outcome, "id" => id, "kind" => "workflow", "reason" => reason, "run_id" => run_id, "next_actions" => []}
    end

    {
      [row_of.call("unchanged", reason: "disabled", id: nil, run_id: nil)] => "Queue is off; nothing started. Run `workspace work-queue enable --name api-w`.",
      [row_of.call("unchanged", reason: "empty", id: nil, run_id: nil)] => "Queue is empty.",
      [row_of.call("unchanged", reason: "run_going", id: nil)] => "A run is going in this workspace (run r9); nothing started.",
      [row_of.call("unchanged", reason: "starting", run_id: nil)] => "aaaa1111 is being started by another pass",
      [row_of.call("active")] => "aaaa1111 is running (run r9).",
      [row_of.call("succeeded")] => "aaaa1111 finished (run r9).",
      [row_of.call("held", reason: "gate")] => "Approve it with `workspace workflow approve r9`.",
      [row_of.call("failed", reason: "failed")] => "aaaa1111 ended failed (run r9).",
      [row_of.call("launch_failed", reason: "agent_missing", run_id: nil)] => "aaaa1111 could not start (agent_missing); see `workspace work-queue history show aaaa1111 --name api-w`.",
      [row_of.call("claim_lost", reason: "claim_lost", run_id: nil)] => "aaaa1111 was taken by another pass; check `workspace work-queue status --name api-w`.",
      [row_of.call("interrupted", reason: "unknown_run", run_id: nil)] => "aaaa1111 was interrupted (unknown_run); see `workspace work-queue history show aaaa1111 --name api-w`.",
      [row_of.call("requeued", reason: "interrupted", run_id: nil)] => "aaaa1111 is back in the queue: its start was interrupted before it made a run."
    }.each do |rows, sentence|
      it "says #{rows.first["outcome"]}/#{rows.first["reason"]} as a sentence" do
        allow(advance).to receive(:call).and_return(rows)
        command.advance
        expect(output.string).to include(sentence)
      end
    end

    it "says a pause with its reason and the way out" do
      store.pause("failed_check")
      allow(advance).to receive(:call).and_return([row_of.call("unchanged", reason: "paused", id: nil, run_id: nil)])
      command.advance
      expect(output.string).to include("Queue is paused (failed_check); run `workspace work-queue resume --name api-w`.")
    end

    it "says the figures and the enable command for a queue at its limit" do
      limits = {"runs" => {"used" => 2, "allowed" => 2}, "tokens" => {"used" => 900, "allowed" => nil, "uncounted" => 0}}
      action = Workspace::WorkQueueLimits.enable_action(limits, ["--name", "api-w"], why: "queue_limit_reached")
      allow(advance).to receive(:call).and_return([row_of.call("unchanged", reason: "queue_limit_reached", id: nil, run_id: nil).merge("limits" => limits, "next_actions" => [action])])
      command.advance
      expect(output.string).to eq("Queue is paused at its limit: 2 of 2 runs, 900 tokens; nothing started. " \
        "To go on, run `workspace work-queue enable --max-runs N --name api-w`.\n")
    end

    it "names the limit flags for an off queue with limits" do
      action = Workspace::WorkQueueLimits.enable_action({"max_runs" => 2}, ["--name", "api-w"], why: "queue_off_with_limits")
      allow(advance).to receive(:call).and_return([row_of.call("unchanged", reason: "disabled", id: nil, run_id: nil).merge("next_actions" => [action])])
      command.advance
      expect(output.string).to eq("Queue is off; nothing started. Run `workspace work-queue enable --max-runs N --name api-w`. " \
        "Without the limit flags its limits are removed.\n")
    end

    it "prints the pass rows of cancel --and-continue" do
      make_current("active")
      command.cancel(and_continue: true)
      expect(output.string).to include("Cancelled").and include("Started aaaa1111 (run r9).")
    end
  end

  describe "#advance --project" do
    let(:project_advance) { double("project_advance") }
    let(:project_command) do
      described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
        advance: advance, project_advance: project_advance, project_store_factory: ->(name) { stores[name] },
        decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
        agent_ensurer: agent_ensurer, agent_running: agent_running, clock: clock, working_dir: "/repo/api-w",
        output: output, error_output: error_output, input: input, workflow_catalog: workflow_catalog, workflow_project: workflow_project)
    end

    def project_row(outcome, reason: nil, id: "aaaa1111")
      {"outcome" => outcome, "id" => id, "kind" => "workflow", "workspace" => (outcome == "started") ? "other" : nil,
       "reason" => reason, "run_id" => (outcome == "started") ? "r9" : nil, "next_actions" => []}
    end

    it "resolves the project and runs the project pass over its members" do
      allow(project_advance).to receive(:call).and_return([project_row("started")])

      rows = project_command.advance(project: "api")

      expect(status_scope).to have_received(:resolve).with(name: nil, project: "api", all: nil, working_dir: "/repo/api-w")
      expect(project_advance).to have_received(:call).with(project: project, members: project.members)
      expect(rows.first).to include("outcome" => "started", "workspace" => "other", "position" => nil)
      expect(output.string).to include("Started aaaa1111 (run r9).")
    end

    it "resolves a bare --project through the working directory, as the reads do" do
      allow(project_advance).to receive(:call).and_return([project_row("started")])

      project_command.advance(project: true)

      expect(status_scope).to have_received(:resolve).with(name: nil, project: true, all: nil, working_dir: "/repo/api-w")
    end

    {
      "disabled" => "The project queue is off; nothing started. Run `workspace work-queue enable --project api`.",
      "paused" => "The project queue is paused; run `workspace work-queue resume --project api`.",
      "empty" => "The project queue is empty.",
      "no_destination" => "aaaa1111 is queued, but no member of 'api' can take it yet. " \
        "`workspace work-queue status --project api` warns when that needs a person, with the reason for each member; " \
        "without a warning, a member is busy with a run or a lock, and the item waits for that to end."
    }.each do |reason, sentence|
      it "says #{reason} as a sentence" do
        allow(project_advance).to receive(:call).and_return([project_row("unchanged", reason: reason)])

        project_command.advance(project: "api")

        expect(output.string).to include(sentence)
      end
    end

    it "says the limit and the limit flags of a project queue as sentences" do
      limits = {"runs" => {"used" => 2, "allowed" => 2}, "tokens" => {"used" => 900, "allowed" => nil, "uncounted" => 0}}
      at_limit = Workspace::WorkQueueLimits.enable_action(limits, ["--project", "api"], why: "queue_limit_reached")
      off = Workspace::WorkQueueLimits.enable_action(limits, ["--project", "api"], why: "queue_off_with_limits")
      allow(project_advance).to receive(:call).and_return([
        project_row("unchanged", reason: "queue_limit_reached", id: nil).merge("limits" => limits, "next_actions" => [at_limit]),
        project_row("unchanged", reason: "disabled", id: nil).merge("next_actions" => [off])
      ])

      project_command.advance(project: "api")

      expect(output.string).to eq("The project queue is paused at its limit: 2 of 2 runs, 900 tokens; nothing started. " \
        "To go on, run `workspace work-queue enable --max-runs N --project api`.\n" \
        "The project queue is off; nothing started. Run `workspace work-queue enable --max-runs N --project api`. " \
        "Without the limit flags its limits are removed.\n")
    end

    it "reads the project queue and its revision for the extra of an action document" do
      expect(project_command.action_extra(project: "api")).to eq("queue" => "api", "revision" => stores["api"].snapshot["revision"])
    end

    it "resolves no project and builds no project store without --project" do
      command.advance(name: "other")

      expect(status_scope).not_to have_received(:resolve)
      expect(stores).not_to have_key("api")
    end

    it "refuses the project pass when none was wired" do
      bare = described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
        advance: advance, decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
        agent_ensurer: agent_ensurer, agent_running: agent_running, clock: clock, working_dir: "/repo/api-w",
        output: output, error_output: error_output, input: input, workflow_catalog: workflow_catalog, workflow_project: workflow_project)

      expect { bare.advance(project: "api") }.to raise_error(Workspace::Error, /no project pass was wired/)
    end
  end

  describe "#action_extra" do
    it "names the queue and its revision" do
      queue_item
      expect(command.action_extra(name: "api-w")).to eq("queue" => "api-w", "revision" => 1)
    end
  end

  describe "reads" do
    before do
      queue_item
      queue_item
    end

    it "lists a queue with its footer facts and next actions" do
      doc = command.list
      queue = doc["queues"].first
      expect(queue).to include("workspace" => "api-w", "state" => "off", "revision" => 2)
      expect(queue["items"].map { |i| i["position"] }).to eq([1, 2])
      expect(queue["next_actions"]).to include(Workspace::NextAction.build("work-queue enable", "--name", "api-w"))
      expect(output.string).to include("aaaa1111").and include("api-w: off").and include(described_class::OFF_HINT)
    end

    it "prints the same table as ever for items from no task list" do
      command.list
      blank = " " * 56
      expect(output.string.lines.first(2)).to eq([
        "#   ID       STATE     KIND      WHAT#{blank} HEADLESS AGE\n",
        "1   aaaa1111 queued    workflow  rpiv#{blank} no       0s\n"
      ])
    end

    it "shows which task an item from a task list is, in the table and the item row" do
      source = {"type" => "file", "path" => "/w/tasks.json", "list" => "export-csv", "task" => "T1"}
      queue_item(source: source)
      items = command.list["queues"].first["items"]

      blank = " " * 56
      expect(output.string.lines.first(4)).to eq([
        "#   ID       STATE     KIND      TASK          WHAT#{blank} HEADLESS AGE\n",
        "1   aaaa1111 queued    workflow  -             rpiv#{blank} no       0s\n",
        "2   bbbb2222 queued    workflow  -             rpiv#{blank} no       0s\n",
        "3   cccc3333 queued    workflow  export-csv/T1 rpiv#{blank} no       0s\n"
      ])
      expect(items.last["source"]).to eq(source)
      expect(items.first).not_to have_key("source")
    end

    it "shows the task beside the target in a project's table" do
      project_stores["api"].add(kind: "workflow", spec: {"workflow" => "rpiv"}, target: "any", source: {"list" => "l", "task" => "T1"})
      command.list(project: "api")
      expect(output.string).to match(/^#   ID       STATE     KIND      TARGET   TASK WHAT/)
      expect(output.string).to match(/^1   cccc3333 queued    workflow  any      l\/T1 rpiv/)
    end

    it "shows an item's task, title, size and where its list came from" do
      base = {"list" => "export-csv", "task" => "T1", "title" => "Add it", "size" => "S"}
      command.show(id: queue_item(source: base.merge("type" => "file", "path" => "/w/tasks.json")))
      command.show(id: queue_item(source: base.except("title", "size").merge("type" => "run", "run_id" => "wr_1", "step" => "split", "attempt" => 2)))

      expect(output.string).to include("  task export-csv/T1 (Add it), size S, from /w/tasks.json\n")
      expect(output.string).to include("  task export-csv/T1, from run wr_1, step split, attempt 2\n")
    end

    it "reports paused with its reason" do
      store.set_enabled(true)
      store.pause("failed_check")
      expect(command.status["queues"].first).to include("state" => "paused", "paused_reason" => "failed_check", "queued" => 2)
      expect(output.string).to include("paused (failed_check)")
    end

    it "warns of nothing for an off queue, and says the daemon is down in the footer" do
      doc = command.list
      expect(doc["warnings"]).to eq([])
      expect(doc["queues"].first).to include("daemon_running" => false)
      expect(output.string).to include("api-w: off, daemon down")
      expect(error_output.string).to eq("")
    end

    it "warns when an enabled queue's daemon isn't answering, and offers to start it or advance by hand" do
      store.set_enabled(true)
      doc = command.list
      expect(doc["warnings"]).to eq([{"code" => "daemon_not_running", "workspace" => "api-w",
                                      "message" => "The agent daemon of 'api-w' is not answering, so its queue moves only on `workspace work-queue advance`; `workspace agentd --ensure --name api-w` starts it."}])
      expect(doc["queues"].first["next_actions"].map { |a| a["action"] }).to eq(["agentd --ensure", "work-queue advance"])
      expect(error_output.string).to include("Warning: The agent daemon of 'api-w' is not answering")
    end

    it "offers no advance with the daemon down while every item is on hold, and does once one may start or is current" do
      project_stores["api"].add(kind: "workflow", spec: {})
      offered = lambda do |doc|
        doc["queues"].to_h { |queue| [queue["scope"] || queue["workspace"], queue["next_actions"].map { |a| a["action"] }.include?("work-queue advance")] }.slice("api-w", "project")
      end
      [store, project_stores["api"]].each do |queue|
        queue.set_enabled(true)
        queue.snapshot["items"].each { |item| queue.put_on_hold(item["id"]) }
      end

      [command.list(project: true), command.status(project: true)].each { |doc| expect(offered.call(doc)).to eq("api-w" => false, "project" => false) }
      [store, project_stores["api"]].each { |queue| queue.release(queue.snapshot["items"].first["id"]) }
      expect(offered.call(command.list(project: true))).to eq("api-w" => true, "project" => true)
      [store, project_stores["api"]].each { |queue| queue.transaction { |open| open.claim_next(claimed_by: {"pid" => 1, "started" => nil}) } }
      expect(offered.call(command.status(project: true))).to eq("api-w" => true, "project" => true)
    end

    it "warns of nothing and offers no advance when an enabled queue's daemon answers" do
      store.set_enabled(true)
      daemons_up["api-w"] = true
      doc = command.status
      expect(doc["warnings"]).to eq([])
      expect(doc["queues"].first).to include("daemon_running" => true, "next_actions" => [])
      expect(output.string).to include("daemon up")
    end

    it "takes a daemon whose socket can't be looked for as down" do
      down = described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
        advance: advance, decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
        agent_ensurer: agent_ensurer, agent_running: ->(_workspace) { raise Workspace::Error, "socket dir is too deep" },
        clock: clock, working_dir: "/repo/api-w", output: output, error_output: error_output, input: input,
        workflow_catalog: workflow_catalog, workflow_project: workflow_project)

      expect(down.list["queues"].first["daemon_running"]).to be(false)
    end

    it "warns once per enabled workspace of a project whose daemon is down" do
      stores["other"].set_enabled(true)
      store.set_enabled(true)
      daemons_up["api-w"] = true
      doc = command.status(project: true)
      expect(doc["warnings"].map { |w| w["workspace"] }).to eq(["other"])
    end

    it "lists a project's workspaces and its own queue without writing anything" do
      before_files = Dir.children(dir).sort
      doc = command.list(project: true)
      expect(doc["queues"].filter_map { |q| q["workspace"] }).to eq(%w[api-w other])
      expect(doc["queues"].last).to include("project" => "api", "scope" => "project", "state" => "off")
      expect(Dir.children(dir).sort).to eq(before_files)
      expect(store.snapshot["revision"]).to eq(2)
      expect(command.status(project: true)["queues"].size).to eq(3)
      expect(Dir.children(dir).sort).to eq(before_files)
      expect(status_scope).to have_received(:resolve).with(name: nil, project: true, all: nil, working_dir: "/repo/api-w").at_least(:once)
    end

    it "keeps a workspace row a workspace row, without a scope of its own" do
      expect(command.list["queues"].first).not_to have_key("scope")
      expect(command.list(project: true)["queues"].first).not_to have_key("scope")
    end

    it "names the project queue's way out with --project and carries its items' target" do
      project_stores["api"].add(kind: "workflow", spec: {"workflow" => "rpiv"}, target: "other")
      doc = command.list(project: true)

      row = doc["queues"].last
      expect(row).to include("project" => "api", "scope" => "project", "daemon_running" => false)
      expect(row["items"].first).to include("target" => "other", "position" => 1)
      expect(row["next_actions"]).to eq([Workspace::NextAction.build("work-queue enable", "--project", "api")])
      expect(output.string).to include("project 'api': off")
      expect(output.string).to include("TARGET")
      expect(output.string).to match(/^1\s+#{row["items"].first["id"]}\s+queued\s+workflow\s+other\s+.*0s$/)
      expect(output.string).to include(format(described_class::PROJECT_OFF_HINT, "api"))
    end

    it "offers no project advance while an enabled project queue's member daemon answers" do
      project_stores["api"].add(kind: "workflow", spec: {})
      project_stores["api"].set_enabled(true)
      daemons_up["other"] = true

      row = command.list(project: true)["queues"].last
      expect(row).to include("daemon_running" => true, "next_actions" => [])
    end

    describe "the items of an enabled project queue that no member can take" do
      let(:queue) { project_stores["api"] }
      let(:ids) { %w[eeee5555 ffff6666 aaaa1111 bbbb2222 cccc3333].each }

      before do
        daemons_up["api-w"] = true
        queue.set_enabled(true)
      end

      def stuck(doc = command.list(project: true)) = doc["warnings"].select { |w| w["code"] == "no_queue_member" }

      it "are named, with each member's reason, once the only ordinary member was removed after the add" do
        project.members.replace([main_member, member("api-w", "/repo/api-w"), member("other", "/repo/other")])
        leave_worktree("other")
        daemons_up["other"] = true
        item = command.add(kind: "workflow", spec: {}, project: "api").first["id"]
        expect(stuck).to be_empty

        project.members.delete_at(1)
        [command.list(project: true), command.status(project: true)].each do |doc|
          expect(stuck(doc)).to match([include("project" => "api", "items" => [{"id" => item, "target" => "any", "members" => [
            {"workspace" => "api", "path" => "/repo/main", "reason" => "main_checkout"}, {"workspace" => "other", "path" => "/repo/other", "reason" => "item_worktree"}
          ]}])])
        end
        expect(error_output.string.scan("Warning: No member of 'api' can take #{item} now: api (the main checkout), other (a worktree made for another item). Make a worktree workspace").size).to eq(2)
      end

      it "are named together, each group with its own reasons" do
        branches["/repo/other"] = "main"
        3.times { |n| queue.add(kind: "workflow", spec: {}, target: (n < 2) ? "other" : "killed") }

        warning = stuck.first
        expect(warning["items"].map { |i| [i["id"], i["members"].map { |m| m["reason"] }] }).to eq([["aaaa1111", ["default_branch"]], ["bbbb2222", ["default_branch"]], ["cccc3333", []]])
        expect(warning["message"]).to include("can take aaaa1111, bbbb2222 now: other (on the default branch").and include("can take cccc3333 now: 'killed' is not a member any more")
      end

      it "are to be added again for another target or none when theirs has no directory or is no member, as a worktree needs one too" do
        project.members.last.exists = false
        branches["/repo/api-w"] = "main"
        %w[other killed api-w].each { |target| queue.add(kind: "workflow", spec: {}, target: target) }

        message = stuck.first["message"]
        %w[aaaa1111 bbbb2222].each do |id|
          expect(message).to include("(`workspace work-queue rm #{id} --project api`) and add it again with --worktree and another --target or none.")
        end
        expect(message).to include("(`workspace work-queue rm cccc3333 --project api`) and add it again with --worktree.")
      end

      it "include one whose member has no daemon, and not one whose member has one, whatever runs there" do
        queue.add(kind: "workflow", spec: {}, target: "other")
        queue.add(kind: "workflow", spec: {}, target: "api-w")

        expect(stuck.first["items"]).to match([include("id" => "aaaa1111", "members" => [include("workspace" => "other", "reason" => "no_daemon")])])
      end

      it "leave out an item on hold, and one the history can't judge, without failing the read" do
        queue.put_on_hold(queue.add(kind: "workflow", spec: {}, target: "other")[1]["id"])
        expect(stuck).to be_empty
        queue.add(kind: "workflow", spec: {})
        daemons_up.clear
        allow(histories["api"]).to receive(:entries).and_raise(Errno::EACCES)
        expect(stuck).to be_empty
      end

      it "are not looked for while the queue is off" do
        queue.add(kind: "workflow", spec: {}, target: "other")
        queue.set_enabled(false)
        expect(stuck).to be_empty
        expect(member_git).not_to have_received(:worktree_branch)
      end
    end

    it "warns once for an enabled project queue no member daemon answers, and offers the project pass" do
      project_stores["api"].add(kind: "workflow", spec: {})
      project_stores["api"].set_enabled(true)
      doc = command.list(project: true)

      expect(doc["warnings"].last).to include("code" => "no_queue_member")
      expect(doc["warnings"][0..-2]).to eq(
        [{"code" => "daemon_not_running", "project" => "api",
          "message" => "No agent daemon of the members of 'api' is answering, so its queue moves only on " \
            "`workspace work-queue advance --project api`; `workspace agentd --ensure` in a member starts one."}]
      )
      row = doc["queues"].last
      expect(row["next_actions"].map { |a| a["action"] }).to eq(["work-queue advance"])
      expect(row["next_actions"].first["args"]).to eq(["--project", "api"])
    end

    it "adds no project warning while a member daemon answers, and offers resume for a paused project queue" do
      daemons_up["other"] = true
      project_stores["api"].set_enabled(true)
      project_stores["api"].pause("cancelled")
      doc = command.status(project: true)

      expect(doc["warnings"]).to eq([])
      row = doc["queues"].last
      expect(row).to include("project" => "api", "scope" => "project", "state" => "paused", "paused_reason" => "cancelled", "daemon_running" => true)
      expect(row["next_actions"]).to eq([Workspace::NextAction.build("work-queue resume", "--project", "api")])
      expect(output.string).to include("project 'api': paused (cancelled)")
    end

    it "shows one item in full with a nil log path" do
      doc = command.show(id: "bbbb")
      expect(doc["item"]).to include("id" => "bbbb2222", "position" => 2, "what" => "rpiv", "run_id" => nil)
      expect(doc["item"]["result"]["log_path"]).to be_nil
    end

    it "points at history for an id that only a finished item has" do
      history.append("id" => "fin00001", "kind" => "workflow", "spec" => {}, "outcome" => "succeeded", "finished_at" => "2026-01-01T00:00:00.000Z")
      expect { command.show(id: "fin0") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_queue_item")
        expect(e.message).to include("`workspace work-queue history show fin00001 --name api-w`")
      }
      expect { command.show(id: "zzzz") }.to raise_error(Workspace::Error) { |e| expect(e.message).not_to include("history show") }
    end

    describe "on a project's queue" do
      let(:flags) { ["--project", "api"] }

      before { project_stores["api"].add(kind: "workflow", spec: {"workflow" => "rpiv"}, target: "other") }

      it "shows an item by id prefix, with the project, its target and actions that name --project" do
        id = project_stores["api"].snapshot["items"].first["id"]
        doc = command.show(id: id[0, 4], project: "api")

        expect(doc).to include("project" => "api")
        expect(doc).not_to have_key("workspace")
        expect(doc["item"]).to include("id" => id, "target" => "other", "position" => 1)
        expect(doc["next_actions"]).to eq([Workspace::NextAction.build("work-queue rm", id, *flags), Workspace::NextAction.build("work-queue hold", id, *flags)])
        expect(output.string).to include("#{id} in project 'api': queued")
      end

      it "points a finished id at the project's history" do
        project_stores["api"].history.append("id" => "fin00001", "kind" => "workflow", "spec" => {}, "outcome" => "succeeded", "finished_at" => "2026-01-01T00:00:00.000Z")

        expect { command.show(id: "fin0", project: "api") }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("unknown_queue_item")
          expect(e.message).to include("`workspace work-queue history show fin00001 --project api`")
          expect(e.details["next_actions"]).to eq([Workspace::NextAction.build("work-queue history show", "fin00001", *flags)])
        }
      end

      it "does not look in the workspace's own queue" do
        own = stores["api-w"].snapshot["items"].first["id"]

        expect { command.show(id: own, project: "api") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_queue_item") }
      end

      it "says nothing is active when no item runs" do
        doc = command.active(project: "api")

        expect(doc).to include("project" => "api", "item" => nil, "next_actions" => [])
        expect(output.string).to include("Nothing is active in project 'api'.")
      end

      it "shows the current item with actions that name --project" do
        id = project_stores["api"].snapshot["items"].first["id"]
        project_stores["api"].set_enabled(true)
        project_stores["api"].transaction do |queue|
          item = queue.claim_next(claimed_by: {"pid" => 1, "started" => nil})
          queue.record_run(item["id"], claim: item["claim"], run_id: "r1")
          queue.hold(item["id"], reason: "gate", detail: nil)
        end
        doc = command.active(project: "api")

        expect(doc).to include("project" => "api")
        expect(doc["item"]).to include("id" => id, "target" => "other")
        expect(doc["next_actions"].flat_map { |a| a["args"] }).to include("--project", "api")
        expect(doc["next_actions"].flat_map { |a| a["args"] }).not_to include("--name")
      end
    end

    it "leaves the log line out when an item has no log" do
      command.show(id: "bbbb")
      expect(output.string).not_to include("log ")
    end

    it "shows nothing active when idle" do
      expect(command.active["item"]).to be_nil
    end
  end

  describe "#active" do
    it "reports the item's real position" do
      store.set_enabled(true)
      queue_item
      id = store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1, "started" => nil})["id"] }
      store.transaction { |q| q.record_run(id, claim: q.current["claim"], run_id: "r1") }
      expect(command.active["item"]).to include("id" => id, "position" => 1)
    end

    it "offers no approve for a gate with no run id" do
      store.set_enabled(true)
      queue_item
      store.transaction do |q|
        item = q.claim_next(claimed_by: {"pid" => 1, "started" => nil})
        q.record_run(item["id"], claim: item["claim"], run_id: nil)
        q.hold(item["id"], reason: "gate")
      end
      actions = command.active["next_actions"]
      expect(actions.map { |a| a["action"] }).not_to include("workflow approve")
      expect(actions.flat_map { |a| a["args"] }).not_to include(nil)
    end

    it "says a held item waits on a person and offers approve for a gate" do
      make_current("held", reason: "gate")
      doc = command.active
      expect(doc["waiting_on"]).to include("on" => "person", "reason" => "gate", "run_id" => "r1", "run_state" => "running", "step" => "s1")
      expect(doc["next_actions"].first).to eq(Workspace::NextAction.build("workflow approve", "r1"))
    end

    it "says an active item waits on its run" do
      make_current("active")
      expect(command.active["waiting_on"]).to include("on" => "run")
    end
  end

  describe "history" do
    let(:old_time) { Time.utc(2026, 1, 1) }

    before do
      history.append("id" => "h1", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "outcome" => "succeeded", "finished_at" => "2026-01-01T00:00:00.000Z")
      history.append("id" => "h2", "kind" => "go", "spec" => {"text" => "x"}, "outcome" => "failed", "finished_at" => "2026-11-01T00:00:00.000Z")
    end

    it "lists and filters entries" do
      expect(command.history_list["entries"].map { |e| e["id"] }).to eq(%w[h1 h2])
      expect(command.history_list(state: "failed")["entries"].map { |e| e["workspace"] }).to eq(["api-w"])
    end

    it "shows one entry" do
      expect(command.history_show(id: "h1")["entry"]).to include("id" => "h1")
    end

    it "shows one entry of the project's own history, with an add-again command naming the project" do
      histories["api"].append("id" => "hp1", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "outcome" => "succeeded",
        "finished_at" => "2026-01-01T00:00:00.000Z", "target" => "other")
      doc = command.history_show(id: "hp1", project: "api")
      expect(doc).to include("project" => "api")
      expect(doc["entry"]).to include("id" => "hp1")
      expect(doc["next_actions"].first["args"]).to include("--project", "api", "--target", "other")
    end

    it "leaves out a target that is no longer a member, which add would refuse" do
      histories["api"].append("id" => "hp2", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "outcome" => "cancelled", "reason" => "workspace_gone",
        "finished_at" => "2026-01-01T00:00:00.000Z", "target" => "gone-w")
      args = command.history_show(id: "hp2", project: "api")["next_actions"].first["args"]
      expect(args).to include("--project", "api")
      expect(args).not_to include("--target")
    end

    describe "of a project item that add would refuse in a member's checkout" do
      def offered(kind: "workflow", **fields)
        histories["api"].append({"id" => "hp3", "kind" => kind, "spec" => {"workflow" => "rpiv", "argument" => "fix it"}, "outcome" => "failed",
                                 "started_at" => now.iso8601(3), "finished_at" => now.iso8601(3)}.merge(fields.transform_keys(&:to_s)))
        command.history_show(id: "hp3", project: "api")["next_actions"]
      end

      it "keeps the target and asks for a worktree when the target is on the default branch" do
        branches["/repo/other"] = "main"
        action = offered(target: "other").first

        expect(action["args"]).to eq(%w[workflow rpiv --worktree --target other --project api])
        expect(action["why"]).to include("--worktree").and include("other (on the default branch or the main checkout's)")
      end

      it "drops a target whose directory is gone, which no worktree could start from either" do
        project.members.last.exists = false
        action = offered(target: "other").first

        expect(action["args"]).to eq(%w[workflow rpiv --project api])
        expect(action["why"]).to include("--target other")
      end

      it "offers nothing when a worktree can't help: no repository, or no member whose directory is there" do
        project.vcs = "none"
        expect(offered(kind: "go")).to eq([])
        project.vcs = "git"
        project.members.each { |each| each.exists = false }
        histories["api"].clear(all: true)
        expect(offered).to eq([])
      end
    end

    it "asks for a worktree for a go item of a workspace where go can't run in place any more" do
      allow(go).to receive(:in_place_checkout).and_return(nil)
      action = command.history_show(id: "h2")["next_actions"].first

      expect(action["args"]).to eq(%w[go x --text --worktree --name api-w])
      expect(action["why"]).to include("--worktree")
    end

    describe "when the queue file can't be read" do
      def add_unstarted(history, **fields)
        history.append({"id" => "hq", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "outcome" => "cancelled", "finished_at" => now.iso8601(3)}.merge(fields.transform_keys(&:to_s)))
      end

      def expect_entry_with_warning(doc, queue, owner)
        message = "The command that adds item hq again can't be worked out: The work queue #{queue.path} can't be read (it is not valid JSON); nothing was changed. Fix or move it aside and retry."
        expect(doc).to include("entry" => include("id" => "hq"), "next_actions" => [], "warnings" => [{"code" => "add_again_unavailable", **owner, "message" => message}])
        expect(output.string).to include('"id": "hq"')
        expect(error_output.string).to eq("Warning: #{message}\n")
      end

      it "still shows a workspace's entry that has needs, with a warning in place of the add-again command" do
        add_unstarted(history, needs: [{"item" => "h1", "until" => "completed"}])
        File.write(store.path, "{not json")

        expect_entry_with_warning(command.history_show(id: "hq"), store, {"workspace" => "api-w"})
      end

      it "still shows a project's entry, with a warning in place of the add-again command" do
        add_unstarted(histories["api"])
        File.write(project_stores["api"].path, "{not json")

        expect_entry_with_warning(command.history_show(id: "hq", project: "api"), project_stores["api"], {"project" => "api"})
      end

      it "still offers the command for an entry whose command does not depend on the queue" do
        File.write(store.path, "{not json")

        expect(command.history_show(id: "h1")).to include("next_actions" => [include("action" => "work-queue add")], "warnings" => [])
      end
    end

    it "shows an entry of a checkout on a detached HEAD" do
      detached = Workspace::WorkspaceCheckout.new(git: instance_double(Workspace::Git, worktree_branch: nil),
        project_config: instance_double(Workspace::ProjectConfig, project_root_for: "/repo/api-w"), project_detector: instance_double(Workspace::ProjectDetector, detect: "api-w"))
      allow(checkout).to receive(:resolve) { |name, **options| detached.resolve(name, **options) }
      allow(go).to receive(:in_place_checkout).and_return(nil)

      expect(command.history_show(id: "h2")).to include("workspace" => "api-w", "entry" => include("id" => "h2"), "next_actions" => [include("args" => include("--worktree"))], "warnings" => [])
    end

    it "clears before a date" do
      expect(command.history_clear(before: Time.utc(2026, 6, 1), yes: true).first).to include("outcome" => "cleared", "count" => 1)
      expect(history.entries.map { |e| e["id"] }).to eq(["h2"])
    end

    it "clears all" do
      expect(command.history_clear(all: true, yes: true).first["count"]).to eq(2)
    end

    it "needs exactly one of before and all" do
      expect { command.history_clear(yes: true) }.to raise_error(Workspace::UsageError)
      expect { command.history_clear(before: old_time, all: true, yes: true) }.to raise_error(Workspace::UsageError)
    end

    it "asks on a tty and clears on yes" do
      allow(input).to receive(:tty?).and_return(true)
      expect(command.history_clear(all: true).first["outcome"]).to eq("cleared")
      expect(output.string).to include("[y/N]")
    end

    it "deletes nothing when the answer is no" do
      allow(input).to receive(:tty?).and_return(true)
      allow(input).to receive(:gets).and_return("n\n")
      expect(command.history_clear(all: true).first).to include("outcome" => "cancelled", "count" => 0)
      expect(history.entries.size).to eq(2)
    end

    it "refuses to ask under json, with no input or off a tty, with confirmation_required" do
      allow(input).to receive(:tty?).and_return(true)
      expect { command.history_clear(all: true, json: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("confirmation_required") }
      input.no_input!
      expect { command.history_clear(all: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("confirmation_required") }
      expect(history.entries.size).to eq(2)
    end

    it "refuses to ask off a tty" do
      expect { command.history_clear(all: true) }.to raise_error(Workspace::Error, /--yes/) { |e| expect(e.code).to eq("confirmation_required") }
      expect(history.entries.size).to eq(2)
    end

    it "carries next actions, and an add-again command for a shown entry" do
      expect(command.history_list["next_actions"].first["action"]).to eq("work-queue history show")
      expect(command.history_show(id: "h1")["next_actions"]).to eq([Workspace::NextAction.build("work-queue add", "workflow", "rpiv", "--name", "api-w")])
      expect(command.history_show(id: "h2")["next_actions"].first["args"]).to eq(%w[go x --text --name api-w])
    end

    it "reads a project's history without pruning or writing" do
      history.append("id" => "h0", "outcome" => "failed", "finished_at" => "2024-01-01T00:00:00.000Z")
      path = File.join(dir, "api-w-history.jsonl")
      before = File.read(path)
      entries = command.history_list(project: true)["entries"]
      expect(entries.map { |e| e["id"] }).not_to include("h0")
      expect(File.read(path)).to eq(before)
    end

    it "gives a project's history one show action per workspace that has entries" do
      histories["other"].append("id" => "o1", "outcome" => "succeeded", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "finished_at" => now.iso8601(3))
      names = command.history_list(project: true)["next_actions"].map { |a| a["args"].last }
      expect(names).to eq(%w[api-w other])
    end

    it "joins a project read with the project history's own entries, named by their project" do
      histories["api"].append("id" => "p1", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "outcome" => "skipped", "project" => "api", "finished_at" => now.iso8601(3))
      path = File.join(dir, "api-history.jsonl")
      before = File.read(path)

      entries = command.history_list(project: true)["entries"]
      expect(entries).to include(hash_including("id" => "p1", "project" => "api"))
      expect(entries.find { |e| e["id"] == "p1" }).not_to have_key("workspace")
      actions = command.history_list(project: true)["next_actions"]
      expect(actions.map { |a| a["args"] }).to contain_exactly(["--name", "api-w"], ["--project", "api"])
      expect(command.history_list["entries"].map { |e| e["id"] }).not_to include("p1")
      expect(File.read(path)).to eq(before)
    end
  end

  describe "watching" do
    let(:sleeps) { [] }
    let(:sleeper) {
      ->(seconds) {
        sleeps << seconds
        raise Interrupt if sleeps.size == 2
      }
    }
    let(:watched) do
      described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
        advance: advance, decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
        agent_ensurer: agent_ensurer, agent_running: agent_running, clock: clock, watch_loop: Workspace::WatchLoop.new(output: output, sleeper: sleeper), working_dir: "/repo/api-w",
        output: output, error_output: error_output, input: input, project_store_factory: ->(name) { project_stores[name] }, member_rule: member_rule,
        workflow_catalog: workflow_catalog, workflow_project: workflow_project)
    end

    it "draws the list as one frame, sleeps the interval and returns exit 0 on Ctrl-C" do
      queue_item

      expect(watched.watch_list(interval: 0.5)).to eq(exit_code: 0)
      expect(output.string).to include("api-w: off, daemon down")
      expect(output.string.scan("api-w: off").size).to eq(1)
      expect(sleeps).to eq([0.5, 0.5])
    end

    it "keeps redrawing until interrupted" do
      store.set_enabled(true)
      daemons_up["api-w"] = true

      watched.watch_list
      expect(sleeps.size).to eq(2)
    end

    it "puts the daemon_not_running warning in the frame and not on the error stream" do
      store.set_enabled(true)

      watched.watch_list

      expect(output.string).to include("Warning: The agent daemon of 'api-w' is not answering")
      expect(error_output.string).to eq("")
    end

    it "draws a project read's frame with the project's own row in it" do
      project_stores["api"].set_enabled(true)
      project_stores["api"].add(kind: "workflow", spec: {}, target: "other")
      daemons_up["api-w"] = true

      expect(watched.watch_list(project: true, interval: 0.5)).to eq(exit_code: 0)
      expect(member_git).not_to have_received(:worktree_branch)
      expect(output.string).not_to include("No member of")
      expect(output.string).to include("project 'api': on, daemon up")
      expect(error_output.string).to eq("")
    end

    it "draws the active item and returns exit 0" do
      make_current("held", reason: "gate")

      expect(watched.watch_active(interval: 1)).to eq(exit_code: 0)
      expect(output.string).to include("aaaa1111 held workflow")
      expect(sleeps).to eq([1, 1])
    end

    it "leaves plain list and active output and warnings as they were" do
      store.set_enabled(true)
      command.list
      command.active

      expect(output.string).not_to include("Warning:")
      expect(error_output.string).to include("Warning: The agent daemon of 'api-w' is not answering")
      expect(output.string).to include("Nothing is active in 'api-w'.")
    end
  end
  describe "a held item's detail" do
    let(:commits_detail) do
      {"start" => "aaa1111", "head" => "bbb2222", "start_branch" => "feature", "branch" => "feature", "problem" => "commits",
       "commits" => [{"sha" => "bbb2222", "subject" => "Add the thing"}], "paths" => ["lib/a.rb"], "paths_total" => 1}
    end

    def hold_for_branch(detail)
      make_current("held", reason: "failed_work_on_branch", detail: detail)
    end

    it "puts the detail on the rows of list, active and show, and leaves the key out without one" do
      hold_for_branch(commits_detail)
      expect(command.list["queues"].first["items"].first).to include("detail" => commits_detail)
      expect(command.active["item"]).to include("detail" => commits_detail)
      expect(command.show(id: "aaaa")["item"]).to include("detail" => commits_detail)
    end

    it "leaves the detail key out of a row with none" do
      make_current("held", reason: "gate")
      expect(command.list["queues"].first["items"].first).not_to have_key("detail")
    end

    it "names the commits and the changed paths in active, show and status" do
      hold_for_branch(commits_detail)
      command.active
      command.show(id: "aaaa")
      command.status
      expect(output.string.scan("bbb2222 Add the thing").size).to eq(3)
      expect(output.string).to include("lib/a.rb")
    end

    it "lists the held item's detail under list" do
      hold_for_branch(commits_detail)
      command.list
      expect(output.string).to include("aaaa1111: 1 commit since the run began")
    end

    {
      "unreadable" => ["Git could not be read in the checkout.", {}],
      "unknown_start" => ["The start of the run was not recorded", {}],
      "switched" => ["Branch other is checked out; the item started on feature.", {"branch" => "other"}],
      "moved" => ["HEAD moved from aaa1111 to bbb2222.", {}],
      "dirty" => ["The checkout has uncommitted changes.", {"paths" => ["x.rb"], "paths_total" => 1}],
      "cleared" => ["The checkout is clear; `workspace work-queue resume --name api-w` goes on.", {}]
    }.each do |problem, (sentence, extra)|
      it "says #{problem} in the advance sentence" do
        detail = commits_detail.merge("problem" => problem, "commits" => [], "paths" => [], "paths_total" => 0).merge(extra)
        hold_for_branch(detail)
        allow(advance).to receive(:call).and_return([{"outcome" => "held", "id" => "aaaa1111", "kind" => "workflow", "reason" => "failed_work_on_branch", "run_id" => "r1", "next_actions" => []}])
        command.advance
        expect(output.string).to include(sentence)
      end
    end

    it "says a dirty tree only as uncommitted changes, without naming paths" do
      hold_for_branch(commits_detail.merge("problem" => "dirty", "commits" => [], "paths" => ["secret.rb"], "paths_total" => 1))
      command.active
      expect(output.string).to include("The checkout has uncommitted changes.")
      expect(output.string).not_to include("secret.rb")
    end

    it "names the step of a gate and gives workflow approve with --step" do
      make_current("held", reason: "gate", detail: {"step" => "build"})
      allow(advance).to receive(:call).and_return([{"outcome" => "held", "id" => "aaaa1111", "kind" => "workflow", "reason" => "gate", "run_id" => "r1", "next_actions" => []}])
      command.advance
      expect(output.string).to include("Step build waits at its gate; approve it with `workspace workflow approve r1 --step build`.")
      expect(output.string).not_to include("Approve it with `workspace workflow approve r1`.")
    end

    it "strips control characters from a branch, a subject and a step" do
      hold_for_branch(commits_detail.merge("problem" => "switched", "branch" => "bad\e[31mname", "commits" => [{"sha" => "x", "subject" => "a\e]0;t\a"}]))
      command.active
      expect(output.string).not_to include("\e")
    end

    describe "the queue's own flags and the project path" do
      let(:cleared) { commits_detail.merge("problem" => "cleared", "commits" => [], "paths" => [], "paths_total" => 0) }
      let(:project_advance) { double("project_advance") }
      let(:project_command) do
        described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
          advance: advance, project_advance: project_advance, project_store_factory: ->(name) { project_stores[name] },
          decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
          agent_ensurer: agent_ensurer, agent_running: agent_running, clock: clock, working_dir: "/repo/api-w",
          output: output, error_output: error_output, input: input, workflow_catalog: workflow_catalog, workflow_project: workflow_project)
      end

      def hold_in_project(detail)
        project_stores["api"].set_enabled(true)
        project_stores["api"].add(kind: "workflow", spec: {"workflow" => "rpiv"})
        project_stores["api"].transaction do |queue|
          item = queue.claim_next(claimed_by: {"pid" => 1, "started" => nil})
          queue.record_run(item["id"], claim: item["claim"], run_id: "r1")
          queue.hold(item["id"], reason: "failed_work_on_branch", detail: detail)
        end
      end

      it "names the workspace in the resume command of active, show, status and list" do
        hold_for_branch(cleared)
        command.active
        command.show(id: "aaaa")
        command.status
        command.list
        expect(output.string.scan("`workspace work-queue resume --name api-w`").size).to eq(4)
      end

      it "names the project in the resume command of a project list and status" do
        hold_in_project(cleared)
        project_command.list(project: "api")
        project_command.status(project: "api")
        expect(output.string.scan("`workspace work-queue resume --project api`").size).to eq(2)
      end

      it "reads a project pass's held detail from the project store and points at status --project" do
        hold_in_project(cleared)
        allow(project_advance).to receive(:call).and_return([{"outcome" => "held", "id" => "aaaa1111", "kind" => "workflow", "reason" => "failed_work_on_branch", "run_id" => "r1", "next_actions" => []}])
        project_command.advance(project: "api")
        expect(output.string).to include("see `workspace work-queue status --project api`")
        expect(output.string).not_to include("work-queue active")
        expect(output.string).to include("`workspace work-queue resume --project api` goes on.")
      end

      it "prefers the detail on the row to the stored one" do
        hold_for_branch(commits_detail)
        row = {"outcome" => "held", "id" => "aaaa1111", "kind" => "workflow", "reason" => "failed_work_on_branch", "run_id" => "r1",
               "detail" => cleared, "next_actions" => []}
        allow(advance).to receive(:call).and_return([row])
        command.advance
        expect(output.string).to include("The checkout is clear")
        expect(output.string).not_to include("Add the thing")
      end

      it "strips control characters from a step id and a path" do
        make_current("held", reason: "gate", detail: {"step" => "b\e[31m"})
        command.active
        hold = store.snapshot["items"].first
        store.transaction { |q| q.refresh_detail(hold["id"], commits_detail.merge("paths" => ["a\e]0;x\a.rb"], "paths_total" => 1)) }
        expect(output.string).not_to include("\e")
      end
    end
  end

  describe "needs in list, show, active and the pass text" do
    def finish_item(id, outcome, **options)
      store.transaction { |queue| queue.finish(id, outcome: outcome, **options) }
    end

    def row_of(id, queues = command.list["queues"])
      queues.first["items"].find { |item| item["id"] == id }
    end

    let(:first) { queue_item }
    let(:follower) { queue_item(needs: [{"item" => first, "until" => "completed"}]) }

    it "gives a waiting item its needs, blockers and reason, and one line below the table" do
      follower
      result = command.list

      expect(row_of(follower, result["queues"])).to include("reason" => "need_waiting", "needs" => [{"item" => first, "until" => "completed"}],
        "blocked_by" => [{"item" => first, "title" => "rpiv", "until" => "completed", "state" => "queued"}])
      expect(row_of(first, result["queues"])).not_to include("needs", "blocked_by")
      expect(output.string).to include("  #{follower}: it needs #{first} (rpiv) to succeed; it is queued\n")
      expect(output.string.scan("  #{follower}: it needs").size).to eq(1)
    end

    it "gives a ready item an empty blocked_by and no line" do
      follower
      finish_item(first, "succeeded")
      row = row_of(follower)

      expect(row).to include("blocked_by" => [], "needs" => [{"item" => first, "until" => "completed"}])
      expect(row["reason"]).to be_nil
      expect(output.string).not_to include("it needs")
    end

    it "names a need that is not merged, with its commit" do
      first
      store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      finish_item(first, "succeeded", commit: "abcdef1234567890")
      merged = queue_item(needs: [{"item" => first, "until" => "merged"}])

      expect(row_of(merged)["blocked_by"]).to eq([{"item" => first, "title" => "rpiv", "until" => "merged", "state" => "not_merged", "commit" => "abcdef1234567890"}])
      expect(output.string).to include("commit abcdef12 is not there yet")
    end

    it "says a need failed, removed or without a commit, and what helps" do
      first
      finish_item(first, "failed")
      follower
      expect(row_of(follower)).to include("reason" => "need_failed")
      expect(output.string).to include("  #{follower}: it needs #{first} (rpiv) to succeed, but it ended as failed; ")
    end

    it "says a need on an item that was removed is failed" do
      first
      follower
      store.transaction { |queue| queue.remove([first]) }
      expect(row_of(follower)["blocked_by"]).to eq([{"item" => first, "title" => nil, "until" => "completed", "state" => "removed"}])
      expect(output.string).to include("it is no longer in the queue or its history")
    end

    it "says a need that left no commit can't be checked" do
      first
      store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      finish_item(first, "succeeded")
      merged = queue_item(needs: [{"item" => first, "until" => "merged"}])

      expect(row_of(merged)).to include("reason" => "need_failed")
      expect(output.string).to include("no commit was recorded for it")
    end

    it "does not read the history when no queued item has needs" do
      queue_item
      expect(histories["api-w"]).not_to receive(:entries)
      command.list
    end

    it "does not read the history when a pending item answers every need" do
      follower
      expect(histories["api-w"]).not_to receive(:entries)
      command.list
    end

    it "lists on, and claims no failure, when the history can't be read" do
      first
      store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      finish_item(first, "succeeded")
      follower
      allow(histories["api-w"]).to receive(:entries).and_raise(Errno::EACCES)
      row = row_of(follower)

      expect(row).to include("needs" => [{"item" => first, "until" => "completed"}])
      expect(row).not_to include("blocked_by")
      expect(row["reason"]).to be_nil
      expect(output.string).not_to include("it needs")
    end

    it "reads the queue before the history, so an item that ends in between is still listed" do
      first
      store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      finish_item(first, "succeeded")
      follower
      allow(histories["api-w"]).to receive(:entries) do
        store.transaction { |queue| queue.remove([follower]) }
        [{"id" => first, "outcome" => "succeeded"}]
      end

      expect(row_of(follower)).to include("blocked_by" => [])
    end

    it "prints a queue without needs as before" do
      queue_item
      command.list
      expect(output.string).not_to include("it needs")
      expect(command.list["queues"].first["items"].first.keys).not_to include("needs", "blocked_by")
    end

    it "uses the same lines in a watch frame" do
      follower
      io = StringIO.new
      loop = double("loop")
      allow(loop).to receive(:run) { |**, &block| block.call(io) }
      cmd = described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
        advance: advance, decisions: decisions, run_store: run_store, checkout: checkout, go: go, status_scope: status_scope,
        agent_ensurer: agent_ensurer, agent_running: agent_running, clock: clock, working_dir: "/repo/api-w", output: output,
        error_output: error_output, input: input, watch_loop: loop, workflow_catalog: workflow_catalog, workflow_project: workflow_project)
      cmd.watch_list(name: "api-w")

      expect(io.string).to include("  #{follower}: it needs #{first}")
    end

    it "gives a project's queue the same rows" do
      lead = project_stores["api"].add(kind: "workflow", spec: {})[1]["id"]
      project_stores["api"].add(kind: "workflow", spec: {}, needs: [{"item" => lead, "until" => "completed"}])
      queues = command.list(project: "api")["queues"]
      row = queues.find { |q| q["scope"] == "project" }["items"].last

      expect(row).to include("reason" => "need_waiting")
      expect(row["blocked_by"].first).to include("item" => lead, "state" => "queued")
    end

    it "shows the same lines and blockers for one item" do
      follower
      result = command.show(id: follower)

      expect(result["item"]).to include("reason" => "need_waiting", "blocked_by" => [include("item" => first, "state" => "queued")])
      expect(output.string).to include("  it needs #{first} (rpiv) to succeed; it is queued\n")
    end

    it "gives the active item its needs and an empty blocked_by" do
      store.set_enabled(true)
      first
      follower
      store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      finish_item(first, "succeeded")
      store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      result = command.active

      expect(result["item"]).to include("id" => follower, "blocked_by" => [], "needs" => [{"item" => first, "until" => "completed"}])
    end

    it "words a pass that started nothing for its needs, and the problem" do
      allow(advance).to receive(:call).and_return([{"outcome" => "unchanged", "reason" => "need_waiting", "id" => "bbbb2222",
                                                    "blocked_by" => [{"item" => "aaaa1111", "title" => "rpiv", "until" => "completed", "state" => "active"}], "problem" => "no network."}])
      command.advance

      expect(output.string).to eq("Nothing started: bbbb2222 needs aaaa1111 (rpiv) to succeed; it is active. The default branch could not be checked: no network.\n")
    end

    it "words a failed need's pass" do
      allow(advance).to receive(:call).and_return([{"outcome" => "unchanged", "reason" => "need_failed", "id" => "bbbb2222",
                                                    "blocked_by" => [{"item" => "aaaa1111", "title" => nil, "until" => "completed", "state" => "failed"}], "problem" => nil}])
      command.advance

      expect(output.string).to start_with("Nothing started: bbbb2222 needs aaaa1111 to succeed, but it ended as failed; ")
    end
  end
  describe "move, skip and cancel with a project" do
    let(:project_store) { project_stores["api"] }
    let(:project_advance) { double("project_advance", call: [{"outcome" => "started", "id" => "bbbb2222", "kind" => "workflow", "reason" => nil, "run_id" => "r9", "next_actions" => []}]) }
    let(:project_command) do
      described_class.new(store_factory: ->(name) { stores[name] }, history_factory: ->(name) { histories[name] },
        advance: advance, project_advance: project_advance, project_store_factory: ->(name) { project_stores[name] }, member_rule: member_rule, decisions: decisions,
        run_store: run_store, checkout: checkout, go: go, status_scope: status_scope, agent_ensurer: agent_ensurer, agent_running: agent_running,
        clock: clock, working_dir: "/repo/api-w", output: output, error_output: error_output, input: input,
        workflow_catalog: workflow_catalog, workflow_project: workflow_project)
    end

    def project_item(**options)
      project_store.add(kind: "workflow", spec: {"workflow" => "rpiv"}, **options)[1]["id"]
    end

    def project_current(state, run_id: "r1", reason: nil)
      project_store.set_enabled(true)
      project_item
      project_store.transaction do |queue|
        item = queue.claim_next(claimed_by: {"pid" => 1, "started" => nil})
        queue.record_run(item["id"], claim: item["claim"], run_id: run_id)
        queue.hold(item["id"], reason: reason, detail: nil) if state == "held"
        item["id"]
      end
    end

    describe "#move" do
      it "moves an item of the project's own queue and leaves the workspace's alone" do
        own = queue_item
        first = project_item
        second = project_item

        rows = command.move(id: second, project: "api", top: true)

        expect(rows).to eq([{"outcome" => "moved", "id" => second, "position" => 1, "kind" => "workflow", "project" => "api"}])
        expect(output.string).to eq("Moved #{second} to position 1 in project 'api'.\n")
        expect(project_store.snapshot["items"].map { |i| i["id"] }).to eq([second, first])
        expect(store.snapshot["items"].map { |i| i["id"] }).to eq([own])
      end

      it "refuses with stale_revision when the project's queue changed" do
        item = project_item

        expect { command.move(id: item, project: "api", top: true, if_revision: 99) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("stale_revision") }
      end

      it "refuses the starting item" do
        id = project_current("active")
        project_store.transaction { |queue| queue.items.find { |i| i["id"] == id }["state"] = "starting" }
        project_item

        expect { command.move(id: id, project: "api", top: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_starting") }
      end
    end

    describe "#skip" do
      it "skips the held item, resumes the project's queue and offers cancel with the run still going" do
        id = project_current("held", reason: "failed_check")
        project_store.pause("failed_check")

        row = command.skip(project: "api").first

        expect(row).to include("outcome" => "skipped", "id" => id, "run_id" => "r1", "project" => "api")
        expect(row["warnings"]).to eq([{"code" => "run_still_going", "message" => "Run r1 is still going in 'api-w'; it keeps that workspace busy until it ends."}])
        expect(row["next_actions"]).to eq([Workspace::NextAction.build("workflow cancel", "r1")])
        expect(output.string).to eq("Skipped #{id} in project 'api'; the queue is resumed.\n")
        expect(project_store.snapshot).to include("paused" => nil, "items" => [])
        expect(project_store.history.entries.first).to include("id" => id, "outcome" => "skipped")
        expect(decisions).not_to have_received(:cancel)
      end

      it "refuses an item that is not held, naming the project and its resume action" do
        project_item

        expect { command.skip(project: "api") }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("item_not_held")
          expect(e.message).to include("project 'api'").and include("Use `work-queue resume --project api`")
          expect(e.details["next_actions"]).to eq([Workspace::NextAction.build("work-queue resume", "--project", "api")])
        }
      end

      it "names the command for an item that is not held, with the project" do
        active = project_current("active")
        queued = project_item

        expect { command.skip(id: queued, project: "api") }.to raise_error(Workspace::Error, /`work-queue rm #{queued} --project api`/)
        expect { command.skip(id: active, project: "api") }.to raise_error(Workspace::Error, /`work-queue cancel #{active} --project api`/)
      end

      it "refuses a starting item" do
        project_item
        project_store.set_enabled(true)
        project_store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }

        expect { command.skip(project: "api") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_starting") }
      end
    end

    describe "#cancel" do
      it "cancels the project's current item without resolving a checkout, then pauses" do
        id = project_current("active")

        rows = command.cancel(project: "api")

        expect(checkout).not_to have_received(:resolve)
        expect(decisions).to have_received(:cancel).with("r1", actor: "person", via: nil)
        expect(rows).to eq([{"outcome" => "cancelled", "id" => id, "position" => nil, "kind" => "workflow", "run_id" => "r1", "project" => "api"}])
        expect(output.string).to eq("Cancelled #{id} in project 'api'; the queue is paused.\n")
        expect(project_store.snapshot["paused"]).to include("reason" => "cancelled")
      end

      it "runs the project's pass with and_continue and leaves no pause" do
        project_current("held", reason: "failed_check")

        rows = project_command.cancel(project: "api", and_continue: true)

        expect(rows.map { |r| r["outcome"] }).to eq(%w[cancelled started])
        expect(project_advance).to have_received(:call).with(project: project, members: project.members)
        expect(project_store.snapshot["paused"]).to be_nil
      end

      it "refuses a queued item and nothing current, naming the project" do
        id = project_item

        expect { command.cancel(project: "api") }.to raise_error(Workspace::Error, /Nothing is active in project 'api'/) { |e| expect(e.code).to eq("item_not_active") }
        expect { command.cancel(id: id, project: "api") }.to raise_error(Workspace::Error, /`work-queue rm #{id} --project api`/) { |e| expect(e.code).to eq("item_not_active") }
      end

      it "refuses a starting item" do
        project_item
        project_store.set_enabled(true)
        project_store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }

        expect { command.cancel(project: "api") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_starting") }
      end
    end
  end
end
