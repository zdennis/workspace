# frozen_string_literal: true

require "json"

module Workspace
  # A checked task list (`tasks.json`): the tasks `work-queue add --from` and `--from-run` put on a queue, in an order
  # that respects `needs`. {parse} checks everything and refuses the list with every problem named, so nothing of a bad
  # list is ever queued. It reads no file and no queue: the text and the workflow lookup are handed in.
  #
  #   {"schema_version": 1, "id": "export-csv", "workflow": "rpiv",
  #    "tasks": [{"id": "T1", "title": "Add the writer", "text": "...", "size": "S", "needs": []}]}
  class WorkQueueTaskList
    # The longest list read, in bytes.
    MAX_BYTES = 1024 * 1024
    # The problem for an escape that makes broken text, whichever json the Ruby ships.
    BROKEN_ESCAPE = "the list has a \\u escape that is half of a character, or a NUL character"

    # The most tasks in a list: well past what a queue holds, and few enough that ordering them takes no time.
    MAX_TASKS = 500

    # A list or task id. It has no `/`, so two pairs of ids never make the same dedupe key.
    ID = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/
    ID_RULE = "1 to 64 letters, digits, '.', '_' and '-', starting with a letter or digit"

    LIST_KEYS = %w[schema_version id workflow worktree tasks].freeze
    TASK_KEYS = %w[id title text size needs workflow worktree inputs].freeze
    NEED_KEYS = %w[task until].freeze
    SIZES = %w[S M L].freeze

    # One task, ready to queue: `id`, `needs` (the ids of other tasks of the list), `needs_until` (each of those ids to
    # `completed` or `merged`), `spec` (what {WorkQueueStarters#workflow} reads), `dedupe_key` (`task-list:LIST/TASK`),
    # `source` (where it came from) and `worktree` (whether it runs in a worktree of its own: the task's own value, else
    # the list's, else false).
    Task = Data.define(:id, :needs, :needs_until, :spec, :dedupe_key, :source, :worktree)

    # @return [String] the list's id
    attr_reader :id

    # @return [Array<Task>] the tasks in the order to queue them: list order, except that a task comes after its needs
    attr_reader :tasks

    # @param text [String] the list's JSON, in any encoding tag; its bytes are read as UTF-8
    # @param label [String] the list's name in the error message, such as its path
    # @param origin [Hash{String=>Object}] where the list came from, kept in each task's `source`
    # @param find_workflow [#call] takes a workflow id and returns its {WorkflowDefinition}, or raises
    #   {Workspace::Error}; asked once for each id
    # @return [WorkQueueTaskList]
    # @raise [Workspace::Error] code `invalid_task_list`, with `details` of `source` (the origin), `problems` (all of
    #   them) and `count`
    def self.parse(text, label:, origin:, find_workflow:)
      check = Check.new(origin: origin, find_workflow: find_workflow)
      list = check.call(text)
      problems = check.problems
      return list if problems.empty?
      shown = problems.map { |problem| "\n  #{TerminalText.escape(problem)}" }.join
      raise Workspace::Error.new("The task list #{TerminalText.escape(label)} has #{problems.size} problem#{"s" unless problems.size == 1}:#{shown}",
        code: "invalid_task_list", details: {"source" => origin, "problems" => problems, "count" => problems.size})
    end

    # @param id [String]
    # @param tasks [Array<Task>] in the order to queue them
    def initialize(id:, tasks:)
      @id = id
      @tasks = tasks.freeze
    end

    # One reading of one list: goes on past each problem it can, so a person sees them all at once.
    class Check
      # @return [Array<String>] what is wrong with the list, unescaped
      attr_reader :problems

      # @param origin [Hash{String=>Object}]
      # @param find_workflow [#call]
      def initialize(origin:, find_workflow:)
        @origin = origin
        @find_workflow = find_workflow
        @workflows = {}
        @problems = []
      end

      # @param text [String]
      # @return [WorkQueueTaskList, nil] only to be used when {#problems} is empty
      def call(text)
        @list = load(text)
        return if @problems.any?
        return add("the list must be a JSON object with the keys #{LIST_KEYS.join(", ")}") unless @list.is_a?(Hash)
        check_list
        entries = @list["tasks"]
        return add("tasks must be a non-empty array of objects") unless entries.is_a?(Array) && !entries.empty?
        return add("tasks has #{entries.size} entries; the limit is #{MAX_TASKS}") if entries.size > MAX_TASKS
        labels = entries.each_with_index.map { |entry, index| usable_id(entry) || "tasks[#{index}]" }
        check_repeats(entries)
        @ids = entries.filter_map { |entry| entry["id"] if entry.is_a?(Hash) && entry["id"].is_a?(String) }.to_set
        tasks = entries.zip(labels).filter_map { |entry, where| check_task(where, entry) }
        WorkQueueTaskList.new(id: @list["id"], tasks: ordered(tasks.uniq(&:id)))
      end

      private

      def add(problem)
        @problems << problem
        nil
      end

      def load(text)
        return add("the list is over the limit of #{MAX_BYTES} bytes") if text.bytesize > MAX_BYTES
        text = text.dup.force_encoding(Encoding::UTF_8)
        return add("the list is not UTF-8 text") unless text.valid_encoding?
        # A repeated key would otherwise drop a value in silence. The json of an older Ruby ignores the option.
        document = JSON.parse(text, allow_duplicate_key: false)
        # An escape such as \udc00 makes a String that isn't valid text, and matching one raises. A command line can't hold a NUL.
        return add(BROKEN_ESCAPE) unless text?(document)
        document
      rescue JSON::ParserError => e
        # json 3 refuses a lone surrogate escape itself, where json 2 parses it into broken text.
        return add(BROKEN_ESCAPE) if e.message.match?(/surrogate/)
        add("the list is not valid JSON: #{e.message.scrub.lines.first.to_s.strip[0, 200]}")
      end

      def text?(value)
        case value
        when String then value.valid_encoding? && !value.include?("\0")
        when Array then value.all? { |each| text?(each) }
        when Hash then value.all? { |key, each| text?(key) && text?(each) }
        else true
        end
      end

      def check_list
        check_keys("", @list, LIST_KEYS)
        add("schema_version must be 1") unless @list["schema_version"].eql?(1)
        add("id #{quote(@list["id"])} must be #{ID_RULE}") unless usable_id(@list)
        add("workflow must be the id of a workflow") if @list.key?("workflow") && !filled?(@list["workflow"])
        add("worktree must be true or false, not #{quote(@list["worktree"])}") if @list.key?("worktree") && !boolean?(@list["worktree"])
      end

      def check_repeats(entries)
        entries.each_index.group_by { |index| usable_id(entries[index]) }.each do |id, places|
          next if id.nil? || places.one?
          add("#{id}: the id is given to #{places.size} tasks (#{places.map { |index| "tasks[#{index}]" }.join(", ")})")
        end
      end

      # A task with an id that can't be used is checked like any other, then left out of the order.
      def check_task(where, entry)
        return add("#{where}: the task must be an object") unless entry.is_a?(Hash)
        id = usable_id(entry)
        check_keys("#{where}: ", entry, TASK_KEYS)
        add("#{where}: id #{quote(entry["id"])} must be #{ID_RULE}") unless id
        add("#{where}: title must be text that is not blank") if entry.key?("title") && !filled?(entry["title"])
        add("#{where}: text is missing or blank; it says what the task's run works on") unless filled?(entry["text"])
        add("#{where}: size #{quote(entry["size"])} must be one of #{SIZES.join(", ")}") if entry.key?("size") && !SIZES.include?(entry["size"])
        add("#{where}: worktree must be true or false, not #{quote(entry["worktree"])}") if entry.key?("worktree") && !boolean?(entry["worktree"])
        needs_until = check_needs(where, entry)
        inputs = check_inputs(where, entry)
        workflow = check_workflow(where, entry, inputs)
        return unless id
        Task.new(id: id, needs: needs_until.keys, needs_until: needs_until,
          spec: {"workflow" => workflow, "prompt" => entry["text"]}.merge(inputs.empty? ? {} : {"inputs" => inputs}),
          dedupe_key: "task-list:#{@list["id"]}/#{id}",
          source: @origin.merge("list" => @list["id"], "task" => id).merge(entry.slice("title", "size")),
          worktree: worktree_of(entry))
      end

      # @return [Hash{String=>String}] the id of each needed task of the list to its `until`
      def check_needs(where, entry)
        needs = entry.fetch("needs", [])
        unless needs.is_a?(Array)
          add("#{where}: needs must be an array of task ids")
          return {}
        end
        asked = Hash.new { |hash, id| hash[id] = [] }
        needs.uniq.each do |need|
          next asked[need] |= [WorkQueueNeeds::COMPLETED] unless need.is_a?(Hash)
          check_keys("#{where}: needs: ", need, NEED_KEYS)
          next add("#{where}: needs has an object without a task") unless need.key?("task")
          asked[need["task"]] |= check_until(where, need)
        end
        known, unknown = asked.partition { |id, _| @ids.include?(id) }
        unknown.each { |id, _| add("#{where}: needs names #{quote(id)}, which is not the id of a task in the list") }
        known.each { |id, untils| add("#{where}: needs names #{quote(id)} with both until #{untils.join(" and until ")}; give it once") if untils.size > 1 }
        known.to_h { |id, untils| [id, untils.first] }
      end

      # @return [Array<String>] the need's one `until`, or none when it is wrong
      def check_until(where, need)
        allowed = [WorkQueueNeeds::COMPLETED, WorkQueueNeeds::MERGED]
        value = need.fetch("until", WorkQueueNeeds::COMPLETED)
        return [value] if allowed.include?(value)
        add("#{where}: needs #{quote(need["task"])} until #{quote(value)}; until must be one of #{allowed.join(", ")}")
        []
      end

      # @return [Hash{String=>Object}] the inputs as given, wrong values included; {} when they are no object
      def check_inputs(where, entry)
        inputs = entry.fetch("inputs", {})
        unless inputs.is_a?(Hash)
          add("#{where}: inputs must be an object of input names and text values")
          return {}
        end
        add("#{where}: inputs.task can't be set, since it would replace the task's text") if inputs.key?("task")
        inputs.except("task").each do |name, value|
          add("#{where}: inputs.#{name[0, 60]} must be a string") unless value.is_a?(String)
        end
        inputs
      end

      # @return [String, nil] the id of the task's workflow
      def check_workflow(where, entry, inputs)
        id = entry.fetch("workflow", @list["workflow"])
        unless filled?(id)
          # A bad value on the list itself is already named once, not again for each task.
          add("#{where}: workflow must be the id of a workflow, here or on the list") if entry.key?("workflow") || !@list.key?("workflow")
          return
        end
        definition, problem = find_workflow(id)
        if problem
          add("#{where}: #{problem}")
        else
          check_against(where, definition, inputs.except("task"), entry["text"])
        end
        id
      end

      def check_against(where, definition, inputs, text)
        given = inputs.transform_values { |value| value.is_a?(String) ? value : "" }
        # Values already named as wrong: don't report them as missing too.
        named = inputs.keys.reject { |name| inputs[name].is_a?(String) }
        named << "task" unless filled?(text)
        declared = definition["inputs"]
        if declared.key?("task")
          given["task"] = text if filled?(text)
        else
          # The starter would leave the text out without a word.
          add("#{where}: workflow #{definition["id"]} has no input \"task\", so the task's text would be lost")
        end
        relaxed = declared.to_h { |name, spec| [name, named.include?(name) ? spec.merge("required" => false) : spec] }
        WorkflowInputs.problems(definition.merge("inputs" => relaxed), given).each { |each| add("#{where}: #{each}") }
      end

      def find_workflow(id)
        @workflows[id] ||= begin
          [@find_workflow.call(id).to_h, nil]
        rescue Workspace::Error => e
          [nil, e.message]
        end
      end

      # List order, except that a task waits until its needs are placed. Each cycle is named once and then taken out,
      # so the tasks that only wait for it can be placed and other cycles are found too.
      def ordered(tasks)
        by_id = tasks.to_h { |task| [task.id, task] }
        # A need whose own id can't be used has no place in the order.
        waiting = by_id.transform_values { |task| task.needs.select { |need| by_id.key?(need) } }
        placed = []
        until waiting.empty?
          ready, = waiting.find { |_, needs| needs.empty? }
          done = ready ? [ready] : name_cycle(waiting)
          placed.concat(done)
          done.each { |id| waiting.delete(id) }
          waiting.transform_values! { |needs| needs - done }
        end
        by_id.values_at(*placed)
      end

      # Every task left needs one that is also left, so following the needs comes back to a task already seen.
      def name_cycle(waiting)
        path = []
        id = waiting.keys.first
        until path.include?(id)
          path << id
          id = waiting[id].first
        end
        cycle = path.drop(path.index(id))
        add("needs form a cycle: #{[*cycle, id].join(" -> ")}")
        cycle
      end

      def check_keys(prefix, hash, allowed)
        (hash.keys - allowed).each { |key| add("#{prefix}unknown key #{quote(key)} (keys: #{allowed.join(", ")})") }
      end

      def usable_id(entry)
        id = entry["id"] if entry.is_a?(Hash)
        id if id.is_a?(String) && ID.match?(id)
      end

      # A wrong value is already named as a problem, so it counts as not asking.
      def worktree_of(entry)
        entry.fetch("worktree") { @list["worktree"] } == true
      end

      def boolean?(value)
        value == true || value == false
      end

      def filled?(value)
        value.is_a?(String) && value.match?(/[^[:space:]]/)
      end

      def quote(value)
        value.is_a?(String) ? value[0, 60].inspect : value.inspect[0, 60]
      end
    end
    private_constant :Check
  end
end
