require "tmpdir"
require "fileutils"
require "json"

RSpec.describe "Workspace.build_cli work" do
  it "lists the goal of a workspace with a plan and the item of a workspace with a queue file, in a throwaway home" do
    Dir.mktmpdir("ws-work", "/tmp") do |home|
      home = File.realpath(home)
      saved = ENV.to_h
      begin
        ENV.replace("HOME" => home, "PATH" => ENV["PATH"], "XDG_STATE_HOME" => File.join(home, "state"), "XDG_CONFIG_HOME" => File.join(home, "config"))
        config = Workspace::Config.new
        %w[planned queued].each do |name|
          FileUtils.mkdir_p([config.tmuxinator_dir, File.join(home, name)])
          File.write(File.join(config.tmuxinator_dir, "workspace.#{name}.yml"), "name: workspace.#{name}\nroot: #{File.join(home, name)}\nwindows:\n  - main: echo\n")
        end
        run = lambda do |*argv|
          out = StringIO.new
          Workspace.build_cli(output: out, error_output: StringIO.new, input: StringIO.new, env: {"HOME" => home}, exit_handler: FakeExitHandler).run(argv)
          out.string
        end
        plan_path = JSON.parse(run.call("plan", "path", "--name", "planned", "--json"))["path"]
        FileUtils.mkdir_p(File.dirname(plan_path))
        File.write(plan_path, "---\nplan: 1\ntitle: Ship it\nstatus: done\n---\n## Tasks\n- [x] T1 first\n")
        FileUtils.mkdir_p(File.dirname(config.work_queue_path("queued")))
        store = Workspace::WorkQueueStore.new(path: config.work_queue_path("queued"), workspace: "queued",
          history: Workspace::WorkQueueHistory.new(path: config.work_queue_history_path("queued")))
        store.add(kind: "workflow", spec: {"workflow" => "rpiv", "inputs" => {}})
        needed = store.snapshot["items"].first["id"]
        _, follower, = store.add(kind: "workflow", spec: {"workflow" => "rpiv", "inputs" => {}}, needs: [{"item" => needed, "until" => "completed"}])

        doc = JSON.parse(run.call("work", "--json"))

        expect(doc).to include("ok" => true, "complete" => true)
        expect(doc["items"].map { |item| item["id"] }).to include("queue:queued:#{store.snapshot["items"].first["id"]}")
        waiting = doc["items"].find { |item| item["id"] == "queue:queued:#{follower["id"]}" }
        expect(waiting).to include("state" => "queued")
        expect(waiting["reason"]).to include("code" => "need_waiting")
        expect(waiting["blocked_by"]).to match([include("kind" => "queue_item", "id" => needed, "state" => "queued", "until" => "completed")])
        FileUtils.mkdir_p(File.dirname(config.project_work_queue_path("proj")))
        project_store = Workspace::WorkQueueStore.new(path: config.project_work_queue_path("proj"), project: "proj",
          history: Workspace::WorkQueueHistory.new(path: config.project_work_queue_history_path("proj")))
        project_store.add(kind: "workflow", spec: {"workflow" => "rpiv", "inputs" => {}})
        project_id = project_store.snapshot["items"].first["id"]

        doc = JSON.parse(run.call("work", "--json"))

        project_item = doc["items"].find { |item| item["id"] == "queue:@proj:#{project_id}" }
        expect(project_item).to include("workspace" => nil, "project" => "proj", "position" => 1, "queue" => {"project" => "proj"})
        goal = doc["items"].find { |item| item["workspace"] == "planned" }
        expect(goal).to include("id" => "goal:planned", "title" => "Ship it", "state" => "done")
        expect(goal["reason"]["since"]).to match(/\A\d{4}-\d\d-\d\dT/)
      ensure
        ENV.replace(saved)
      end
    end
  end
end
