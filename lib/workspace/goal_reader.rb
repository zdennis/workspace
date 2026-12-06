require "time"

module Workspace
  # Reads one workspace's goal for the agent daemon, the way `goal show` judges it, from reads the
  # daemon already holds: its own monitor's panes, the plan and spine files, the ask store and the
  # run files. It builds only the keys of the snapshot member row that {Workspace::GoalState} reads,
  # then picks the levels with {Workspace::GoalLevels}. It never runs git per call: delivery is read
  # with its checkout and branch at most once per `delivery_ttl`, and only when {GoalState} asks.
  class GoalReader
    # Answers {WorkflowStatus}'s daemon read from the daemon's own monitor instead of its socket.
    class MonitorClient
      # @param monitor [#snapshot] the daemon's session monitor
      def initialize(monitor:)
        @monitor = monitor
      end

      # @param _name [String] the workspace; the monitor is this workspace's own
      # @param timeout [Numeric, nil] ignored: the monitor answers from memory
      # @param rescan [Boolean] ignored
      # @return [Hash] the monitor's snapshot
      def fetch(_name, timeout: nil, rescan: false)
        @monitor.snapshot
      end
    end

    # The keys of {#read}'s Hash.
    KEYS = %w[state waiting_on step next_event reason_code title since].freeze

    # @param workspace [String]
    # @param monitor [#snapshot] the daemon's session monitor
    # @param plan [#path_for] gives the plan file's path for a workspace
    # @param plan_state [Workspace::PlanState]
    # @param plan_config [Workspace::PlanConfig]
    # @param spine [#read] gives the workspace's {Workspace::SpineTree}
    # @param ask_store [#list] the workspace's {Workspace::AskStore}
    # @param workflow_status [Workspace::WorkflowStatus] built over a {MonitorClient}
    # @param delivery [#call, nil] given the checkout path and the branch, gives {Workspace::DeliveryFacts#read}'s Hash;
    #   nil does not judge delivery (no git is run, and a finished plan or spine reads as done)
    # @param checkout [String, #call, nil] the checkout path
    # @param branch [String, #call, nil] the branch whose delivery is judged
    # @param clock [#call] returns the current Time
    # @param delivery_ttl [Numeric] seconds a delivery reading is kept
    def initialize(workspace:, monitor:, plan:, plan_state:, plan_config:, spine:, ask_store:, workflow_status:, delivery:, checkout:, branch:,
      clock: -> { Time.now }, delivery_ttl: 60)
      @workspace = workspace
      @monitor = monitor
      @plan = plan
      @plan_state = plan_state
      @plan_config = plan_config
      @spine = spine
      @ask_store = ask_store
      @workflow_status = workflow_status
      @delivery = delivery
      @checkout = checkout
      @branch = branch
      @clock = clock
      @delivery_ttl = delivery_ttl
      @delivery_read_at = nil
      @delivery_facts = nil
    end

    # @param runs [Array<Hash>, nil] the workspace's run rows as {WorkflowStatus#runs} gives them, when the caller has
    #   read them already; nil reads them
    # @return [Hash{String=>String, nil}] frozen; `state`, `waiting_on`, `step`, `next_event`, `reason_code` and
    #   `title` (the plan's frontmatter title, else its current task's; nil with no plan) and `since` (the plan file's
    #   modification time as ISO-8601 UTC; nil with no plan)
    # @raise [Workspace::Error, SystemCallError] when a source can't be read; the caller skips the pass. A bug raises as itself.
    def read(runs: nil)
      panes = Array(@monitor.snapshot["panes"])
      plan_path = @plan.path_for(@workspace)
      plan = PlanFile.read(plan_path)
      questions = @ask_store.list(open_only: true).map { |record| {"id" => record["id"]} }
      member = {"running" => true, "daemon" => {"up" => true}, "panes" => panes, "questions" => questions,
                "plan" => plan_block(plan, panes, questions.size), "spine" => spine_block}
      run = ordered(runs).first
      stage = GoalLevels.stage_of(member)
      pane = GoalLevels.pane_for(run, stage, plan || :missing, panes)
      status = GoalState.new(name: @workspace, member: member, run: run, turn: GoalLevels.turn_of(pane), pane: pane,
        plan_present: !plan.nil?, delivery: @delivery && -> { delivery })
      step = run ? status.step_id : plan && GoalLevels.current_task(plan)&.id
      {"state" => status.state, "waiting_on" => status.waiting_on, "step" => step,
       "next_event" => status.next_step&.dig("event"), "reason_code" => status.reason_code, "title" => title_of(plan),
       "since" => plan && plan_mtime(plan_path)}.freeze
    end

    private

    def plan_mtime(path)
      File.mtime(path).utc.iso8601
    rescue SystemCallError
      nil
    end

    # The runs of the workspace, newest first, as `goal show` sorts them.
    def ordered(rows)
      (rows || @workflow_status.runs(workspace: @workspace)["runs"]).map { |each| WorkflowStatus::Row.from_h(each) }.sort_by { |run| run.created_at.to_s }.reverse
    end

    def title_of(plan)
      return nil unless plan
      plan.frontmatter["title"] || GoalLevels.current_task(plan)&.title
    end

    def plan_block(plan, panes, open_asks)
      return nil unless plan
      row = @plan_state.row(workspace: @workspace, project: nil, path: @plan.path_for(@workspace), plan: plan, session_live: true, panes: panes,
        open_asks: open_asks, stall_seconds: @plan_config.stall_seconds_for(@workspace))
      {"state" => row["state"]}
    end

    # The spine from its files alone: the current stage is the first top-level stage not completed or
    # skipped, by its effective state (so a stage that claims completed while its check is pending is
    # not done), without the git, pull request and pane facts `SpineEvaluator` would add. A workspace
    # with no `spine/` folder gets no inferred stage.
    def spine_block
      tree = @spine.read(@workspace)
      return {"exists" => false} unless tree.exists
      states = tree.stages.map(&:effective_state)
      counts = SpineRollup::STATES.to_h { |state| [state, 0] }
      states.each { |state| counts[counts.key?(state) ? state : "unknown"] += 1 }
      current = tree.stages.zip(states).find { |_, state| !%w[completed skipped].include?(state) }&.first
      {"exists" => true, "stages" => states.size, "counts" => counts, "current" => current&.path, "title" => current&.title,
       "status" => current&.status, "owner" => current&.file&.value("owner")}
    end

    def delivery
      now = @clock.call
      if @delivery_read_at.nil? || now - @delivery_read_at >= @delivery_ttl
        @delivery_facts = @delivery.call(value_of(@checkout), value_of(@branch))
        @delivery_read_at = now
      end
      @delivery_facts
    end

    def value_of(value) = value.respond_to?(:call) ? value.call : value
  end
end
