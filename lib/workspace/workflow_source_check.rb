require "yaml"

module Workspace
  # Checks one staged directory of workflow definitions (and its `steps/` library) as a
  # workflow source layer: every `.yml` file through {WorkflowDefinition.parse} against a
  # {WorkflowCatalog}, no `prompt_file:` anywhere, no link in `steps/`. Any other file a
  # source carries is auxiliary: it is never parsed and produces no problem. With
  # `tree_refusals:` it also walks the whole tree for the refusals a carried source answers
  # to — a link anywhere, and a source-owned `manifest.json` — which is how a local source,
  # read in place, plays by the same rules as a fetched one. Also says which ids the layer
  # would hide from a layer below it. Reads files; writes nothing.
  class WorkflowSourceCheck
    # Code of a problem entry for a definition that sets `prompt_file:`.
    PROMPT_FILE_CODE = "workflow_source_prompt_file".freeze

    # @param catalog [Workspace::WorkflowCatalog] a catalog whose layers include the staged directory
    # @param layer [String] the layer's name in that catalog, such as `source:2` or `bundle:ID`
    def initialize(catalog:, layer:)
      @catalog = catalog
      @layer = layer
    end

    # @param dir [String] a staged directory
    # @return [Array<String>] the ids named by its `*.yml` files, sorted (a file name that is not a workflow id is listed as is)
    def names(dir)
      Dir.glob(File.join(dir, "*.yml")).map { |path| File.basename(path, ".yml") }.sort
    end

    # @param dir [String] a staged directory
    # @param tree_refusals [Boolean] when true, also walks the whole tree for the refusals a carried
    #   source answers to: a link anywhere, and a source-owned `manifest.json`. A caller that only
    #   checks definitions (a bundle's `workflows/` tree) passes no keyword and keeps the narrower check
    # @param local [Boolean] whether +dir+ is a local source read in place, where the fetcher wrote
    #   nothing; a `manifest.json` at the root is then source-owned, while for a fetched tree it is
    #   workspace's own and only a nested one refuses
    # @return [Array<Hash{String=>String}>] "file", "code" and "message" for every problem in its definitions and its `steps/` library; empty when it is sound
    def problems(dir, tree_refusals: false, local: false)
      base = names(dir).flat_map { |id| problems_of(id, dir) } + library_problems_of(dir)
      tree_refusals ? base + tree_problems(dir, local) : base
    end

    # @param dir [String] a staged directory
    # @param ids [Array<String>] the ids of its definitions, as {#names} lists them
    # @return [Array<Hash{String=>String}>] "code" `shadowed` and "message" for each id that is hidden by, or hides, a definition of the same id
    #   in another layer; an id that `extends:` itself on purpose is not reported. Then one for each file of the `steps/` library that
    #   takes the place of another layer's for an `import:` outside this layer
    def shadowing(dir, ids)
      hidden_by_ids(dir, ids) + hidden_by_steps(dir)
    end

    private

    # The tree-wide refusals a fetched source gets at fetch time and a local source gets here, so a
    # source plays by the same rules whatever its kind: a link anywhere refuses, and so does a
    # `manifest.json`, which workspace writes itself — at any depth below the root always, at the
    # root only for a local source, whose directory holds no fetcher-written manifest. Paths a
    # fetch skips (a dot-prefixed name at any level) are skipped here too, so the two kinds judge
    # the same tree alike. Auxiliary files are otherwise carried, never parsed and silent.
    def tree_problems(dir, local)
      Dir.glob("**/*", base: dir, flags: File::FNM_DOTMATCH).sort.filter_map do |rel|
        # The `steps/` library walk already judges the directory itself and its direct
        # children, with their own wording; the tree-wide link check covers what is deeper.
        # A `manifest.json` refuses wherever it sits.
        path = File.join(dir, rel)
        next unless visible?(rel)
        if File.symlink?(path)
          next if rel == "steps" || rel.match?(%r{\Asteps/[^/]+\z})
          problem(rel, "invalid_workflow", "is a link; a source's files must be real files")
        elsif File.basename(rel) == WorkflowSourceFetcher::MANIFEST && File.file?(path) && (rel.include?("/") || local)
          problem(rel, "invalid_workflow", "is a manifest.json; workspace writes its own, so a source may not carry one")
        end
      end
    end

    def visible?(rel)
      rel.split(File::SEPARATOR).none? { |part| part.start_with?(".") }
    end

    def hidden_by_ids(dir, ids)
      ids.filter_map do |id|
        found = @catalog.locate(id)
        text = File.read(File.join(dir, "#{id}.yml"), encoding: Encoding::UTF_8)
        if found && found.first != @layer
          {"code" => "shadowed", "message" => "A #{found.first} definition of #{id} (#{found.last}) is found first, so #{@layer} #{id} is not the one a run reads."}
        elsif extends_self?(text, id)
          nil
        elsif (hidden = @catalog.parent(id, below: @layer))
          {"code" => "shadowed", "message" => "#{@layer} #{id} shadows the #{hidden["source"]} definition of the same id (#{hidden["path"]})."}
        end
      end
    end

    # A step library of this layer that is itself hidden needs no word: its own definitions still import it.
    def hidden_by_steps(dir)
      Dir.glob("*.yml", base: File.join(dir, "steps")).sort.filter_map do |file|
        name = File.basename(file, ".yml")
        found = @catalog.import_step(name, layer: nil)
        next unless found["layer"] == @layer && found["shadows"].any?
        {"code" => "shadowed", "message" => "The step library #{name} of #{@layer} is now found before #{found["shadows"].first}, so your own workflows that import #{name} get it."}
      end
    end

    def problems_of(id, dir)
      file = "#{id}.yml"
      path = File.join(dir, file)
      unless IdPatterns::WORKFLOW_ID.match?(id)
        return [problem(file, "invalid_workflow", "the file's name must be a workflow id: #{IdPatterns::WORKFLOW_ID_RULE}")]
      end
      text = File.read(path, encoding: Encoding::UTF_8)
      return [problem(file, "invalid_workflow", "is not valid UTF-8 text")] unless text.valid_encoding?
      return [problem(file, PROMPT_FILE_CODE, "sets prompt_file:, which a workflow source may not (use prompt:)")] if prompt_file?(text)
      WorkflowDefinition.parse(text, id: id, source: @layer, path: path, parent_lookup: @catalog.parent_lookup,
        import_lookup: @catalog.import_lookup, confine_dir: @catalog.confine_dir(@layer))
      []
    rescue Workspace::Error => e
      (e.details["problems"] || [e.message]).map { |message| problem(file, (e.code == "error") ? "invalid_workflow" : e.code, message) }
    rescue SystemCallError => e
      [problem(file, "invalid_workflow", "can't be read (#{e.class})")]
    end

    # Every file of the source's `steps/` library is checked, used or not: a link anywhere in the directory,
    # a `prompt_file:` and any fault of the library's shape refuse the source.
    def library_problems_of(dir)
      steps_dir = File.join(dir, "steps")
      return [] unless File.exist?(steps_dir) || File.symlink?(steps_dir)
      return [problem("steps", "invalid_workflow", "is a link; a source's steps/ must be a real directory")] if File.symlink?(steps_dir)
      return [problem("steps", "invalid_workflow", "is not a directory")] unless File.directory?(steps_dir)
      Dir.children(steps_dir).sort.flat_map do |child|
        file = "steps/#{child}"
        path = File.join(steps_dir, child)
        if File.symlink?(path)
          [problem(file, "invalid_workflow", "is a link; a source's step library files must be real files")]
        elsif child.end_with?(".yml") && File.file?(path)
          library_file_problems(file, path)
        else
          []
        end
      end
    end

    def library_file_problems(file, path)
      text = File.read(path, encoding: Encoding::UTF_8)
      return [problem(file, PROMPT_FILE_CODE, "sets prompt_file:, which a workflow source may not (use prompt:)")] if text.valid_encoding? && prompt_file?(text)
      WorkflowImports.library_problems(text, dir: File.dirname(path)).map { |message| problem(file, "invalid_workflow", message) }
    rescue SystemCallError => e
      [problem(file, "invalid_workflow", "can't be read (#{e.class})")]
    end

    def problem(file, code, message)
      {"file" => file, "code" => code, "message" => message}
    end

    # Any `prompt_file:` anywhere in the file, including inside a `replace:` step a later
    # `extends:` would merge in, refuses the source — the resolved definition a run reads
    # must not carry one.
    def prompt_file?(text)
      found = ->(node) do
        case node
        when Hash then node.any? { |key, value| key == "prompt_file" || found.call(value) }
        when Array then node.any? { |each| found.call(each) }
        else false
        end
      end
      found.call(YAML.safe_load(text))
    rescue Psych::Exception, ArgumentError
      false
    end

    def extends_self?(text, id)
      doc = YAML.safe_load(text)
      doc.is_a?(Hash) && doc["extends"] == id
    rescue Psych::Exception, ArgumentError
      false
    end
  end
end
