# frozen_string_literal: true

require "spec_helper"

RSpec.describe Workspace::WorkQueueTaskList do
  let(:workflows) do
    {
      "rpiv" => {"task" => {"required" => true}, "topic" => {"pattern" => "[a-z]+"}},
      "fix" => {"task" => {"required" => true}, "pr" => {"required" => true}},
      "bare" => {"pr" => {}}
    }
  end
  let(:asked) { [] }
  let(:origin) { {"type" => "file", "path" => "/work/tasks.json"} }
  let(:find_workflow) do
    lambda do |id|
      asked << id
      inputs = workflows.fetch(id) { raise Workspace::Error.new("No workflow named #{id.inspect}.", code: "unknown_workflow") }
      {"id" => id, "inputs" => inputs}
    end
  end

  def task(id, **keys)
    {"id" => id, "text" => "Do #{id}"}.merge(keys.transform_keys(&:to_s))
  end

  def document(*tasks, **keys)
    {"schema_version" => 1, "id" => "export-csv", "workflow" => "rpiv", "tasks" => tasks}.merge(keys.transform_keys(&:to_s))
  end

  def parse(list)
    text = list.is_a?(String) ? list : JSON.generate(list)
    described_class.parse(text, label: "tasks.json", origin: origin, find_workflow: find_workflow)
  end

  def refusal(list)
    parse(list)
    raise "the list was not refused"
  rescue Workspace::Error => e
    expect(e.code).to eq("invalid_task_list")
    e
  end

  def problems(list)
    refusal(list).details["problems"]
  end

  def order(*tasks)
    parse(document(*tasks)).tasks.map(&:id)
  end

  describe "a good list" do
    it "gives the list's id and each task with what the queue stores" do
      list = parse(document(task("T1", title: "Add the writer", size: "S", needs: []), task("T2", needs: ["T1"])))

      expect(list.id).to eq("export-csv")
      expect(list.tasks.map(&:to_h)).to eq([
        {id: "T1", needs: [], needs_until: {}, spec: {"workflow" => "rpiv", "prompt" => "Do T1"}, dedupe_key: "task-list:export-csv/T1",
         source: {"type" => "file", "path" => "/work/tasks.json", "list" => "export-csv", "task" => "T1", "title" => "Add the writer", "size" => "S"},
         worktree: false},
        {id: "T2", needs: ["T1"], needs_until: {"T1" => "completed"}, spec: {"workflow" => "rpiv", "prompt" => "Do T2"}, dedupe_key: "task-list:export-csv/T2",
         source: {"type" => "file", "path" => "/work/tasks.json", "list" => "export-csv", "task" => "T2"},
         worktree: false}
      ])
    end

    it "has no worktree unless the list or the task asks for one" do
      expect(parse(document(task("T1"))).tasks.map(&:worktree)).to eq([false])
      expect(parse(document(task("T1"), task("T2"), worktree: true)).tasks.map(&:worktree)).to eq([true, true])
    end

    it "lets a task's worktree override the list's, either way" do
      list = parse(document(task("T1", worktree: false), task("T2", worktree: true), task("T3"), worktree: true))
      expect(list.tasks.map(&:worktree)).to eq([false, true, true])

      list = parse(document(task("T1", worktree: true), task("T2")))
      expect(list.tasks.map(&:worktree)).to eq([true, false])
    end

    it "takes each of the sizes S, M and L" do
      list = parse(document(task("T1", size: "S"), task("T2", size: "M"), task("T3", size: "L")))

      expect(list.tasks.map { |task| task.source["size"] }).to eq(%w[S M L])
    end

    it "lets a task name its own workflow and inputs" do
      list = parse(document(task("T1", workflow: "fix", inputs: {"pr" => "12"}), task("T2")))

      expect(list.tasks.map(&:spec)).to eq([
        {"workflow" => "fix", "prompt" => "Do T1", "inputs" => {"pr" => "12"}},
        {"workflow" => "rpiv", "prompt" => "Do T2"}
      ])
    end

    it "needs no workflow on the list when every task names one" do
      list = document(task("T1", workflow: "rpiv")).except("workflow")
      expect(parse(list).tasks.first.spec["workflow"]).to eq("rpiv")
    end

    it "looks each workflow up once, a missing one too" do
      problems(document(task("T1"), task("T2"), task("T3", workflow: "nope"), task("T4", workflow: "nope")))
      expect(asked).to eq(%w[rpiv nope])
    end

    it "reads bytes that carry another encoding tag" do
      text = JSON.generate(document(task("T1", text: "Añade"))).b
      expect(parse(text).tasks.first.spec["prompt"]).to eq("Añade")
      expect(text.encoding).to eq(Encoding::BINARY)
    end
  end

  describe "the order" do
    it "is the list's own when that respects needs" do
      expect(order(task("T1"), task("T2", needs: ["T1"]), task("T3", needs: ["T1"]))).to eq(%w[T1 T2 T3])
    end

    it "moves a need that comes later ahead of the task that needs it" do
      expect(order(task("T1", needs: ["T3"]), task("T2"), task("T3"), task("T4"))).to eq(%w[T2 T3 T1 T4])
    end

    it "leaves independent tasks as listed" do
      expect(order(task("B"), task("C"), task("A"))).to eq(%w[B C A])
    end

    it "takes a need given twice as one" do
      list = parse(document(task("T1", needs: %w[T2 T2]), task("T2")))
      expect(list.tasks.map { |each| [each.id, each.needs] }).to eq([["T2", []], ["T1", ["T2"]]])
    end
  end

  describe "a task's needs" do
    def needs_until(*needs)
      parse(document(task("T1"), task("T2"), task("T3", needs: needs))).tasks.last.needs_until
    end

    def needs_problems(*needs)
      problems(document(task("T1"), task("T2", needs: needs)))
    end

    it "wait for an id to complete, and for an object to reach its until" do
      expect(needs_until("T1", {"task" => "T2", "until" => "merged"})).to eq("T1" => "completed", "T2" => "merged")
      expect(needs_until({"task" => "T1", "until" => "completed"}, {"task" => "T2"})).to eq("T1" => "completed", "T2" => "completed")
    end

    it "may name a task twice with the same until" do
      expect(needs_until("T1", {"task" => "T1", "until" => "completed"}, {"task" => "T1"})).to eq("T1" => "completed")
    end

    it "order the tasks in the object form too" do
      list = parse(document(task("T1", needs: [{"task" => "T2", "until" => "merged"}]), task("T2")))
      expect(list.tasks.map { |each| [each.id, each.needs] }).to eq([["T2", []], ["T1", ["T2"]]])
    end

    it "make a cycle in the object form too" do
      expect(problems(document(task("T1", needs: [{"task" => "T2", "until" => "merged"}]), task("T2", needs: ["T1"]))))
        .to eq(["needs form a cycle: T1 -> T2 -> T1"])
    end

    it "can't name a task with both until" do
      expect(needs_problems("T1", {"task" => "T1", "until" => "merged"}))
        .to eq(['T2: needs names "T1" with both until completed and until merged; give it once'])
    end

    it "take only the two untils" do
      rule = "until must be one of completed, merged"
      expect(needs_problems({"task" => "T1", "until" => "done"}, {"task" => "T1", "until" => nil}))
        .to eq(["T2: needs \"T1\" until \"done\"; #{rule}", "T2: needs \"T1\" until nil; #{rule}"])
    end

    it "take no other key, and an object only with a task" do
      expect(needs_problems({"task" => "T1", "untl" => "merged"}, {"until" => "merged"}, {})).to eq([
        'T2: needs: unknown key "untl" (keys: task, until)', "T2: needs has an object without a task", "T2: needs has an object without a task"
      ])
    end

    it "must name a task of the list, once for each wrong one" do
      expect(needs_problems("T9", {"task" => "T9", "until" => "merged"}, {"task" => nil}, ["T1"])).to eq(
        ['"T9"', "nil", '["T1"]'].map { |need| "T2: needs names #{need}, which is not the id of a task in the list" }
      )
    end
  end

  describe "cycles" do
    it "names two separate cycles and a task that needs itself" do
      found = problems(document(task("A", needs: ["B"]), task("B", needs: ["A"]), task("C", needs: ["C"]),
        task("D", needs: ["E"]), task("E", needs: ["F"]), task("F", needs: ["D"])))
      expect(found).to eq(["needs form a cycle: A -> B -> A", "needs form a cycle: C -> C", "needs form a cycle: D -> E -> F -> D"])
    end

    it "leaves a task that only waits for a cycle out of it" do
      expect(problems(document(task("T0", needs: ["T1"]), task("T1", needs: ["T2"]), task("T2", needs: ["T1"]))))
        .to eq(["needs form a cycle: T1 -> T2 -> T1"])
    end
  end

  describe "the refusal" do
    it "names a cycle, a repeated id, an unknown workflow and a missing text together" do
      error = refusal(document(task("T1", needs: ["T2"]), task("T2", needs: ["T1"]), task("T3"), task("T3"),
        task("T4", workflow: "nope"), task("T5").except("text")))

      expected = [
        "T3: the id is given to 2 tasks (tasks[2], tasks[3])",
        'T4: No workflow named "nope".',
        "T5: text is missing or blank; it says what the task's run works on",
        "needs form a cycle: T1 -> T2 -> T1"
      ]
      expect(error.details).to eq("source" => origin, "problems" => expected, "count" => 4)
      expect(error.message).to eq("The task list tasks.json has 4 problems:\n  #{expected.join("\n  ")}")
    end

    it "names a worktree that is not true or false, on the list and on a task" do
      expect(problems(document(task("T1", worktree: "yes"), task("T2", worktree: nil), task("T3", worktree: 1), worktree: "true"))).to eq([
        'worktree must be true or false, not "true"',
        'T1: worktree must be true or false, not "yes"',
        "T2: worktree must be true or false, not nil",
        "T3: worktree must be true or false, not 1"
      ])
    end

    it "escapes control characters of the label, an id and a workflow's message" do
      stub = ->(_id) { raise Workspace::Error, "bad \e[31m\nfile" }
      text = JSON.generate(document(task("\e[2J"), task("T2")))
      expect { described_class.parse(text, label: "a\e[1m", origin: origin, find_workflow: stub) }.to raise_error(Workspace::Error) { |e|
        expect(e.message).not_to include("\e")
        expect(e.message).to include('The task list a\\e[1m has 3 problems')
        expect(e.message).to include('tasks[0]: id "\\e[2J" must be 1 to 64 letters')
        expect(e.message).to include('T2: bad \\e[31m\\nfile')
      }
    end

    it "cuts a quoted value to 60 characters" do
      found = problems(document(task("T1", needs: ["x" * 500], size: "y" * 500)))
      expect(found).to eq(["T1: size #{("y" * 60).inspect} must be one of S, M, L", "T1: needs names #{("x" * 60).inspect}, which is not the id of a task in the list"])
    end
  end

  describe "the document" do
    it "refuses what is not JSON" do
      expect(problems("tasks: [T1]")).to contain_exactly(start_with("the list is not valid JSON: "))
      expect(problems("")).to contain_exactly(start_with("the list is not valid JSON: "))
      expect(problems("[" * 200)).to contain_exactly(start_with("the list is not valid JSON: "))
    end

    it "refuses a repeated key" do
      text = '{"schema_version": 1, "id": "a", "workflow": "rpiv", "tasks": [{"id": "T1", "text": "one", "text": "two"}]}'
      expect(problems(text)).to contain_exactly(start_with('the list is not valid JSON: duplicate key "text"'))
    end

    it "refuses bytes that are not UTF-8" do
      expect(problems("{\"id\": \"\xFF\"}")).to eq(["the list is not UTF-8 text"])
    end

    it "refuses an escape that makes broken text, in a value or a key" do
      broken = "the list has a \\u escape that is half of a character, or a NUL character"
      expect(problems('{"tasks": [{"text": "\udc00"}]}')).to eq([broken])
      expect(problems('{"\udc00": 1}')).to eq([broken])
      expect(problems('{"tasks": [{"text": "\ud800"}]}')).to eq([broken])
      expect(problems('{"tasks": [{"text": "\ud800x"}]}')).to eq([broken])
      expect(problems('{"tasks": [{"text": "\ud800\u0041"}]}')).to eq([broken])
      expect(problems('{"tasks": [{"text": "a\u0000b"}]}')).to eq([broken])
    end

    it "refuses one byte over the limit and takes one at it" do
      text = JSON.generate(document(task("T1")))
      at_limit = text.ljust(described_class::MAX_BYTES)
      expect(parse(at_limit).tasks.size).to eq(1)
      expect(problems("#{at_limit} ")).to eq(["the list is over the limit of 1048576 bytes"])
    end

    it "refuses a document that is not an object" do
      ["null", "false", "[]", '"T1"', "3"].each do |text|
        expect(problems(text)).to eq(["the list must be a JSON object with the keys schema_version, id, workflow, worktree, tasks"])
      end
    end

    it "names every problem of the list's own keys" do
      expect(problems("schema_version" => 2, "id" => "a/b", "workflow" => 7, "task" => [], "tasks" => [task("T1")])).to eq([
        'unknown key "task" (keys: schema_version, id, workflow, worktree, tasks)',
        "schema_version must be 1",
        "id \"a/b\" must be #{described_class::ID_RULE}",
        "workflow must be the id of a workflow"
      ])
    end

    it "takes only the number 1 as schema_version" do
      [nil, "1", 1.0, true].each do |version|
        expect(problems(document(task("T1"), schema_version: version))).to eq(["schema_version must be 1"])
      end
    end

    it "refuses more tasks than the limit and takes a chain as long as the limit" do
      chain = (1..described_class::MAX_TASKS).map { |n| task("T#{n}", needs: (n == 1) ? [] : ["T#{n - 1}"]) }
      expect(parse(document(*chain)).tasks.size).to eq(500)
      expect(problems(document(*chain, task("more")))).to eq(["tasks has 501 entries; the limit is 500"])
    end

    it "refuses tasks that are missing, empty or no array" do
      [nil, [], {}, "T1"].each do |tasks|
        expect(problems(document.merge("tasks" => tasks))).to eq(["tasks must be a non-empty array of objects"])
      end
    end
  end

  describe "a task" do
    it "must be an object" do
      expect(problems(document(nil))).to eq(["tasks[0]: the task must be an object"])
      expect(problems(document(nil, "T1", [], task("T2")))).to eq((0..2).map { |index| "tasks[#{index}]: the task must be an object" })
    end

    it "is named by its place when its id can't be used" do
      rule = "must be #{described_class::ID_RULE}"
      expect(problems(document(task("a/b"), task(3), task("x" * 65), task("T1\n"), {"text" => "x"}))).to eq([
        "tasks[0]: id \"a/b\" #{rule}", "tasks[1]: id 3 #{rule}", "tasks[2]: id #{("x" * 60).inspect} #{rule}",
        "tasks[3]: id \"T1\\n\" #{rule}", "tasks[4]: id nil #{rule}"
      ])
    end

    it "may need a task whose id is the only thing wrong" do
      expect(problems(document(task("a b"), task("T2", needs: ["a b"])))).to eq(["tasks[0]: id \"a b\" must be #{described_class::ID_RULE}"])
    end

    it "has every field's type checked" do
      wrong = {"id" => "T1", "title" => 1, "text" => ["x"], "size" => 2, "needs" => "T2", "workflow" => {}, "inputs" => []}
      expect(problems(document(wrong))).to eq([
        "T1: title must be text that is not blank",
        "T1: text is missing or blank; it says what the task's run works on",
        "T1: size 2 must be one of S, M, L",
        "T1: needs must be an array of task ids",
        "T1: inputs must be an object of input names and text values",
        "T1: workflow must be the id of a workflow, here or on the list"
      ])
    end

    it "refuses null where a key is given" do
      found = problems(document(task("T1", title: nil, size: nil, needs: nil, workflow: nil, inputs: nil)))
      expect(found.size).to eq(5)
    end

    it "refuses an unknown key" do
      expect(problems(document(task("T1", need: [])))).to eq(['T1: unknown key "need" (keys: id, title, text, size, needs, workflow, worktree, inputs)'])
    end

    it "refuses a need that names no task of the list, and one that is no id" do
      expect(problems(document(task("T1", needs: ["T9", 4, nil])))).to eq(
        ['"T9"', "4", "nil"].map { |need| "T1: needs names #{need}, which is not the id of a task in the list" }
      )
    end

    it "needs a workflow from itself or the list" do
      list = document(task("T1"), task("T2", workflow: "rpiv")).except("workflow")
      expect(problems(list)).to eq(["T1: workflow must be the id of a workflow, here or on the list"])
    end
  end

  describe "a task's workflow and inputs" do
    it "names a blank text once, not as a missing task input too" do
      expect(problems(document(task("T1", text: " \n")))).to eq(["T1: text is missing or blank; it says what the task's run works on"])
      expect(problems(document(task("T1", text: "\u00A0\u3000")))).to eq(["T1: text is missing or blank; it says what the task's run works on"])
    end

    it "refuses a workflow that would drop the text" do
      expect(problems(document(task("T1", workflow: "bare")))).to eq(["T1: workflow bare has no input \"task\", so the task's text would be lost"])
    end

    it "refuses inputs.task" do
      expect(problems(document(task("T1", inputs: {"task" => "other"})))).to eq(["T1: inputs.task can't be set, since it would replace the task's text"])
    end

    it "names every unknown, missing and mismatched input" do
      expect(problems(document(task("T1", inputs: {"topic" => "Bad One", "nope" => "1"}), task("T2", workflow: "fix")))).to eq([
        'T1: Workflow rpiv has no input "nope" (inputs: task, topic).',
        "T1: Input topic of workflow rpiv does not match its pattern [a-z]+.",
        "T2: Workflow fix needs input pr."
      ])
    end

    it "names an input that is no string once, and still says when the workflow has no such input" do
      expect(problems(document(task("T1", workflow: "fix", inputs: {"pr" => 12})))).to eq(["T1: inputs.pr must be a string"])
      expect(problems(document(task("T1", inputs: {"nope" => 1})))).to eq([
        "T1: inputs.nope must be a string", 'T1: Workflow rpiv has no input "nope" (inputs: task, topic).'
      ])
    end

    it "lets an error that is not a refusal through" do
      broken = ->(_id) { raise KeyError, "a fault in the lookup" }
      expect { described_class.parse(JSON.generate(document(task("T1"))), label: "x", origin: origin, find_workflow: broken) }.to raise_error(KeyError)
    end
  end
end
