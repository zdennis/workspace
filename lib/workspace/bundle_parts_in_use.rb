module Workspace
  # Names the definitions outside a bundle that build on workflows or step libraries the bundle is about to lose, in a
  # removal or an update.
  class BundlePartsInUse
    IN_USE_CODE = "bundle_part_in_use".freeze

    # @param catalog [Workspace::WorkflowCatalog] one that still finds the installed bundle's definitions
    def initialize(catalog:)
      @catalog = catalog
    end

    # A definition of the person's that is found before the bundle's one of the same id stays in effect, so nothing that
    # extends that id is named, unless it builds on the bundle's itself.
    #
    # @param id [String] the bundle's id
    # @param dir [String, nil] the `workflows` directory of its snapshot, nil when that is gone
    # @param workflows [Array<String>] the ids of the workflows that go
    # @param steps [Array<String>] the names of the step libraries that go
    # @param after [Workspace::WorkflowCatalog, nil] for an update: one that finds the new version's definitions. A workflow
    #   that reached the part only through one the new version no longer builds on it is left out
    # @param holder [String] how the message names the bundle, after "which"
    # @return [Array<Hash{String=>String}>] a warning ("code" and "message") for each part in use
    def warnings(id, dir:, workflows:, steps:, holder:, after: nil)
      return [] unless dir
      layer = WorkflowCatalog.bundle_layer(id)
      workflows.filter_map { |name| warning(extending(name, layer, after), "extend", "the workflow #{name}, directly or through another", holder) } +
        steps.filter_map { |name| warning(importing(File.join(dir, "steps", "#{name}.yml"), layer), "import", "the step library #{name}", holder) }
    end

    private

    def extending(name, layer, after)
      own = in_layer?(name, layer) ? [] : [name]
      return [] if own.any? && !@catalog.extends_own_id_in?(name, layer)
      children = @catalog.extended_by(name).reject { |child| in_layer?(child, layer) }
      children &= after.extended_by(name) if after
      own | children
    end

    def importing(path, layer)
      @catalog.importers_of(path).reject { |each| each["source"] == layer }
        .map { |each| each["project"] ? "#{each["id"]} (project #{each["project"]})" : each["id"] }
    end

    def in_layer?(name, layer) = @catalog.locate(name)&.first == layer

    def warning(users, verb, part, holder)
      return if users.empty?
      {"code" => IN_USE_CODE, "message" => "#{users.join(", ")} #{(users.size == 1) ? "#{verb}s" : verb} #{part}, which #{holder}."}
    end
  end
end
