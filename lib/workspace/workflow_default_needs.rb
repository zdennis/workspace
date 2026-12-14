module Workspace
  # Judges the `needs:` of the workflow `workflows.default` names, for the checkout a command runs in, so
  # `doctor` can say before a start whether it would be refused.
  class WorkflowDefaultNeeds
    # @!attribute id [String] the default workflow's id
    # @!attribute unmet [Array<Hash>] the items {WorkflowNeeds} found unmet
    # @!attribute not_checked [Array<String>] the kinds that could not be judged here
    Answer = Data.define(:id, :unmet, :not_checked)

    # @param catalog [Workspace::WorkflowCatalog] finds the definition
    # @param defaults [Workspace::WorkflowDefaults] reads `workflows.default`
    # @param project [Workspace::WorkflowProject] says which workspace and project a directory is
    # @param git [Workspace::Git] finds the checkout's top level
    # @param needs [Workspace::WorkflowNeeds] judges the needs
    def initialize(catalog:, defaults:, project:, git:, needs:)
      @catalog = catalog
      @defaults = defaults
      @project = project
      @git = git
      @needs = needs
    end

    # @param dir [String] the directory `doctor` runs in
    # @return [Answer, nil] nil when no default is set or it declares no needs
    # @raise [Workspace::Error] when the default can't be found or parsed
    def call(dir)
      workspace = @project.workspace(dir)
      project = @project.for_directory(dir)&.project
      id = @defaults.default(workspace: workspace, project: project)
      return nil if id.nil? || id.to_s.strip.empty?
      needs = WorkflowDefinition.needs(@catalog.find(id, project: project).to_h)
      return nil if needs.empty?
      top = @git.checkout_layout(dir)&.fetch(:toplevel)
      place = top && WorkflowNeeds::Place.in_directory(top)
      result = @needs.call(needs, cwd: top, place: place)
      Answer.new(id: id.to_s, unmet: result.unmet, not_checked: result.not_checked)
    end
  end
end
