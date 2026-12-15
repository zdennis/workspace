# frozen_string_literal: true

module Workspace
  # Answers which project a workspace belongs to, from a project catalog. A one-shot command reads the catalog
  # once. A long-lived reader (the cockpit) gives `max_age`: the catalog is read again once the last read is
  # older than that, so a worktree started meanwhile gets its project.
  #
  # {ProjectCatalog#all} keeps its first answer, so a read again needs a catalog built anew: the catalog is
  # given as a factory, called once per read.
  class ProjectOfLookup
    # @param catalog_factory [#call] gives an object with `all` (projects with `name` and `members`)
    # @param max_age [Numeric, nil] seconds before a read again; nil never reads again
    # @param clock [#call] gives a monotonic time in seconds
    def initialize(catalog_factory:, max_age: nil, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @catalog_factory = catalog_factory
      @max_age = max_age
      @clock = clock
      @by_workspace = nil
      @read_at = nil
    end

    # @param workspace [String]
    # @return [String, nil] the project's name, or nil when no project has the workspace
    def call(workspace)
      now = @clock.call
      read(now) if @by_workspace.nil? || (@max_age && now - @read_at > @max_age)
      @by_workspace[workspace]
    end

    private

    def read(now)
      @by_workspace = @catalog_factory.call.all.each_with_object({}) do |project, found|
        project.members.each { |member| found[member.workspace] = project.name if member.workspace }
      end
      @read_at = now
    end
  end
end
