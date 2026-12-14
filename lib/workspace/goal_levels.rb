module Workspace
  # Picks the levels of a goal that come from a snapshot member row, a run and a
  # plan: its stage, its pane, the agent's turn and its step. Pure functions over
  # plain values; they read and write nothing.
  class GoalLevels
    # The spine's current stage, else the one the snapshot inferred from the plan, runs and panes.
    #
    # @param member [Hash] the snapshot's member row
    # @return [Hash, nil]
    def self.stage_of(member)
      spine = member["spine"]
      return nil unless spine
      return spine["inferred"] unless spine["exists"]
      return nil unless spine["current"]
      {"path" => spine["current"], "title" => spine["title"], "status" => spine["status"], "owner" => spine["owner"], "source" => "spine"}
    end

    # The run's pane, else the stage's owner, else the plan's owner, else the main agent pane.
    #
    # @param run [Workspace::WorkflowStatus::Row, nil]
    # @param stage [Hash, nil] from {.stage_of}
    # @param plan [Workspace::PlanFile::Plan, Symbol, nil] the plan, `:missing` or nil
    # @param panes [Array<Hash>, nil] the member's panes
    # @return [Hash, nil]
    def self.pane_for(run, stage, plan, panes)
      return nil unless panes
      candidates = [run&.pane, stage && stage["owner"], plan_owner(plan)].compact
      found = candidates.filter_map { |id| panes.find { |pane| pane["pane_id"] == id } }.first
      found || main_pane(panes)
    end

    # @param pane [Hash, nil]
    # @return [Hash, nil] the pane's state, with only its running sub-agents
    def self.turn_of(pane)
      return nil unless pane
      {"pane" => pane["pane_id"], "kind" => pane["kind"], "state" => pane["state"], "state_since" => pane["state_since"],
       "waiting_message" => pane["waiting_message"], "context_pct" => pane["context_pct"],
       "subagents" => Array(pane["agents"]).select { |agent| agent["state"] == "running" }.map { |agent| agent["name"] }}
    end

    # @param run [Workspace::WorkflowStatus::Row, nil]
    # @param plan [Workspace::PlanFile::Plan, Symbol, nil]
    # @return [Hash, nil] the run's current step (with `stuck` when the run's row has one), else the plan's current task
    def self.step_of(run, plan)
      if run
        current = run.current
        return {"source" => "workflow", "run" => run.id, "workflow" => run.workflow, "step" => current["step"], "attempt" => current["attempt"],
                "state" => current["state"], "reason" => current["reason"], "flags" => current["flags"]}.merge(current["stuck"] ? {"stuck" => current["stuck"]} : {})
      end
      task = plan && plan != :missing && current_task(plan)
      return nil unless task
      {"source" => "plan", "task" => {"id" => task.id, "title" => task.title, "state" => task.state, "owner" => task.owner}}
    end

    # @param plan [Workspace::PlanFile::Plan]
    # @return [Object, nil] the first in-progress task, else the first todo task
    def self.current_task(plan)
      plan.tasks.find { |task| task.state == "in_progress" } || plan.tasks.find { |task| task.state == "todo" }
    end

    def self.plan_owner(plan)
      return nil if plan.nil? || plan == :missing
      current_task(plan)&.owner || plan.owner_pane
    end

    def self.main_pane(panes)
      panes.reject { |pane| %w[shell unknown].include?(pane["kind"]) || pane["review"] }.min_by { |pane| [pane["window"].to_i, pane["index"].to_i] }
    end

    private_class_method :plan_owner, :main_pane
  end
end
