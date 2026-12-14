# frozen_string_literal: true

module Workspace
  # Says whether an item of a project's work queue may run in a member of the project as things stand: what a run's
  # end, a released lock or a started daemon does not change. An item without `worktree` runs in the member's own
  # checkout, so there it may only go to a linked worktree that is on a branch of its own.
  class WorkQueueMemberRule
    # The member's directory does not exist.
    GONE = "gone"
    # The member is the main checkout.
    MAIN_CHECKOUT = "main_checkout"
    # The member is a worktree made for another item, and this item does not name it as its target.
    ITEM_WORKTREE = "item_worktree"
    # The member is on the default branch or on the main checkout's ({ProtectedBranch}).
    DEFAULT_BRANCH = "default_branch"
    # The member's HEAD is detached, its branch has no commit yet, or git can't say.
    NO_BRANCH = "no_branch"

    # What {ProtectedBranch#call} asks of a project.
    Root = Data.define(:root)
    private_constant :Root

    # @param git [Git] answers `worktree_branch`
    # @param protected_branch [ProtectedBranch]
    def initialize(git:, protected_branch:)
      @git = git
      @protected_branch = protected_branch
    end

    # @param project [ProjectCatalog::Project]
    # @param members [Array<ProjectCatalog::Member>] where an item may start, in pick order
    # @return [Reading]
    def for(project, members)
      Reading.new(project: project, members: members, branch_refusal: method(:branch_refusal))
    end

    private

    def branch_refusal(member, project)
      branch = @git.worktree_branch(member.path)
      return NO_BRANCH unless branch
      DEFAULT_BRANCH if @protected_branch.call(branch, Root.new(root: project.path))
    rescue SystemCallError
      NO_BRANCH
    end

    # The rule over one project's members. Each member's branch is read from git when it is first needed and kept.
    class Reading
      # @api private
      def initialize(project:, members:, branch_refusal:)
        @project = project
        @members = members
        @branch_refusal = branch_refusal
        @branch_refusals = {}
      end

      # Reads the branches the given items can need, so that judging them later runs no git.
      #
      # @param items [Array<Hash>]
      # @return [void]
      def read_ahead(items)
        return unless git?
        items.reject { |item| item["worktree"] }.flat_map { |item| usable(item) }.uniq
          .each { |member| branch_refusal(member) if member.exists && member.kind != "main" }
      end

      # @param member [ProjectCatalog::Member]
      # @param item [Hash]
      # @param made [#call] gives the names of the workspaces made for items of the queue. It is called for each member
      #   it decides about and for no other, so one that reads the history should keep its answer.
      # @return [String, nil] the first reason that applies, in the order the constants have; nil when the member may
      #   run the item. An item with `worktree` is refused only by {GONE}, and a project that is not a git repository
      #   has only {GONE} and {ITEM_WORKTREE}.
      def refusal(member, item, made:)
        return GONE unless member.exists
        return if item["worktree"]
        return MAIN_CHECKOUT if git? && member.kind == "main"
        return ITEM_WORKTREE if target(item) != member.workspace && made.call.include?(member.workspace)
        branch_refusal(member) if git?
      end

      # @param item [Hash]
      # @param made [#call] as {#refusal}
      # @return [Array<Array(ProjectCatalog::Member, String)>] each member the item may use (the one its target names,
      #   else all) with its {#refusal} or nil, in pick order; empty when the target names no member
      def refusals(item, made:)
        usable(item).map { |member| [member, refusal(member, item, made: made)] }
      end

      # @param item [Hash]
      # @param made [#call] as {#refusal}
      # @return [Array<ProjectCatalog::Member>] the members that may run the item, in pick order
      def standing(item, made:)
        refusals(item, made: made).filter_map { |member, reason| member unless reason }
      end

      private

      def git? = @project.vcs == "git"

      # The workspace an item names, or nil for one that may run anywhere: no target, a blank one, or "any".
      def target(item)
        name = item["target"].to_s.strip
        name unless name.empty? || name == "any"
      end

      def usable(item)
        name = target(item)
        name ? @members.select { |member| member.workspace == name } : @members
      end

      def branch_refusal(member)
        @branch_refusals.fetch(member.path) { |path| @branch_refusals[path] = @branch_refusal.call(member, @project) }
      end
    end
  end
end
