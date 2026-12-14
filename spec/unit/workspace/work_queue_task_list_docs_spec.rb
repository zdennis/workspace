# frozen_string_literal: true

require "spec_helper"
require "yaml"

# Holds the "Task lists" section of docs/README.work-queue.md to the parser, so the format it shows is one that is taken.
RSpec.describe "the task list format in docs/README.work-queue.md" do
  let(:section) do
    readme = File.read(File.join(PROJECT_ROOT, "docs", "README.work-queue.md"), encoding: "UTF-8")
    readme[/^### Task lists\n.*?(?=^### )/m]
  end
  let(:example) { section[/^```json\n(.*?)^```/m, 1] }
  # The inputs the shipped presets declare, so the example is one a reader can queue.
  let(:find_workflow) do
    lambda do |id|
      preset = YAML.safe_load_file(File.join(PROJECT_ROOT, "lib", "workflows", "#{id}.yml"))
      {"id" => id, "inputs" => preset["inputs"]}
    end
  end

  def parse(text)
    Workspace::WorkQueueTaskList.parse(text, label: "the example", origin: {"type" => "file", "path" => "tasks.json"}, find_workflow: find_workflow)
  end

  # The first column of the table that follows a line.
  def table_keys(line)
    section[/^#{Regexp.escape(line)}\n\n((?:\|.*\n)+)/, 1].scan(/^\| `(\w+)` \|/).flatten
  end

  it "shows a list that is taken, in the order it says" do
    list = parse(example)

    order = section[/^These are queued as ([\w, ]+):/, 1].split(", ")
    expect(list.tasks.map(&:id)).to eq(order)
    expect(order).not_to eq(JSON.parse(example)["tasks"].map { |task| task["id"] })
  end

  it "names every key of a list and of a task, and no other" do
    expect(table_keys("The keys of the list:")).to match_array(Workspace::WorkQueueTaskList::LIST_KEYS)
    expect(table_keys("The keys of a task:")).to match_array(Workspace::WorkQueueTaskList::TASK_KEYS)
  end

  it "gives the limit on tasks that the parser has" do
    expect(section).to include("1 to #{Workspace::WorkQueueTaskList::MAX_TASKS} tasks")
  end
end
