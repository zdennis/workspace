require "digest"

module Workspace
  # The `extends:` half of a workflow definition: finds the parent, has it checked as a
  # definition of its own, and lays the child's file over its mapping. It works on the raw
  # YAML mappings, before {WorkflowDefinition} checks the result, so one set of checks covers
  # a definition that extends and one that doesn't.
  #
  # Two kinds of trouble are kept apart. {#failure} is a parent that can't be used (missing,
  # a cycle, a chain too long, or itself invalid): the child is then not checked at all, since
  # every other message would be noise. {#problems} are faults in the child's own `extends:`,
  # `replace:` and `steps:` against a good parent, which are listed with the rest.
  class WorkflowExtends
    # The most workflows an `extends:` chain may reach above the one being read.
    MAX_DEPTH = 4

    # @return [Array<Hash{String=>Object}>] the workflows extended, nearest first: "id", "source", "path", "sha256" (of that file's text)
    #   and "import_sha256s" (the digest of each step that file imports, in its step order; empty when it imports none)
    attr_reader :parents

    # @return [Hash{String=>String}] step id to where the step came from: the `extends:` parent's id (the
    #   parent's own origin for a step it inherited itself), or "own" for a step this definition adds or replaces; empty without `extends:`
    attr_reader :origins

    # @return [Array<String>] faults in the child's own `extends:`, `replace:` and `steps:`
    attr_reader :problems

    # @return [Array<String>] why the parent can't be used; empty when it can
    attr_reader :failure

    # @return [Array<Hash{String=>String}>] things the merge did that are probably a mistake, never an error: "code" (`review_dropped`), "step" and "message"
    attr_reader :notes

    # @return [Array<String>] the inherited steps whose bare-name `import:` a parent left as written because no import lookup was given
    attr_reader :unchecked

    # @param id [String] the id of the definition being read
    # @param source [String] where it came from: "global", "builtin", "file" or "stdin"
    # @param lookup [#call, nil] given a workflow id and `below:` (a source name or nil), answers the parent's "text", "path" and "source", or nil
    # @param chain [Array<Array(String, String)>] the id and file of each definition from the first one read down to this one, to refuse a cycle
    # @param import_lookup [#call, nil] the import lookup each parent is parsed with ({WorkflowDefinition.parse}): a parent's
    #   bare-name imports resolve from the parent's own layer (the "source" the lookup answers), and its file references
    #   stay inside the "confine_dir" the lookup answers with it, if any
    def initialize(id:, source:, lookup:, chain:, import_lookup: nil)
      @id = id
      @source = source
      @lookup = lookup
      @chain = chain
      @import_lookup = import_lookup
      @unchecked = []
      @parents = []
      @origins = {}
      @problems = []
      @failure = []
      @notes = []
    end

    # @param raw [Hash] the definition's YAML mapping
    # @return [Hash] the mapping to check: the same one when it extends nothing, else the parent's with this one laid over it.
    #   A key the child sets replaces the parent's value, except `inputs` and `reviewers`, which merge by name, `permissions` and `require`, whose lists join (a child can only add rules and proofs), and `needs`, a union (lists join without duplicates, a feature on both sides keeps the higher revision; a part the child gives a nil, or a badly shaped value, is not merged over); `id`, `schema_version` and `version` are never inherited. `replace:` swaps whole steps in
    #   place; `steps:` adds new ones, each after the step its `after:` names, else at the end.
    def resolve(raw)
      raw = raw.dup
      own = raw.delete("extends")
      replacements = raw.delete("replace")
      if own.nil?
        @problems << "replace only means something with extends:" unless replacements.nil?
        return raw
      end
      unless own.is_a?(String) && IdPatterns::WORKFLOW_ID.match?(own)
        @failure << "extends must be the id of a workflow (#{IdPatterns::WORKFLOW_ID_RULE}), got #{own.inspect[0, 60]}"
        return raw
      end
      parent = parent_of(own)
      return raw unless parent
      definition, found = parent
      @parents = [{"id" => own, "source" => found["source"], "path" => found["path"], "sha256" => Digest::SHA256.hexdigest(found["text"].to_s),
                   "import_sha256s" => definition.imports.map { |entry| entry["sha256"] }}] + definition.parents
      base = anchor_prompt_files(definition.resolved_raw, found["path"])
      merged = base.except("id", "schema_version", "version").merge(raw.except("steps"))
      merged["inputs"] = merge_inputs(base["inputs"], raw["inputs"]) if raw.key?("inputs")
      merged["reviewers"] = merge_inputs(base["reviewers"], raw["reviewers"]) if raw.key?("reviewers")
      merged["permissions"] = base["permissions"] + raw["permissions"] if base["permissions"].is_a?(Array) && raw["permissions"].is_a?(Array)
      merged["require"] = base["require"] + raw["require"] if base["require"].is_a?(Array) && raw["require"].is_a?(Array)
      merged["needs"] = merge_needs(base["needs"], raw["needs"]) if raw.key?("needs") || base.key?("needs")
      refuse_groups(own, base["steps"], replacements, raw["steps"])
      merged["steps"] = merged_steps("#{own} (#{found["path"]})", base["steps"], replacements, raw["steps"])
      parent_origins = definition.origins
      @origins = merged["steps"].keys.to_h do |step_id|
        inherited = base["steps"].is_a?(Hash) && base["steps"].key?(step_id) && merged["steps"][step_id].equal?(base["steps"][step_id])
        [step_id.to_s, inherited ? inherited_origin(parent_origins[step_id.to_s], own) : "own"]
      end
      note_unchecked(base["steps"], merged["steps"], own)
      merged
    end

    private

    # A parent step whose import wasn't checked still holds its `import:`; inherited unchanged, it is unchecked here too.
    def note_unchecked(parent_steps, steps, parent_id)
      return unless parent_steps.is_a?(Hash)
      steps.each do |step_id, step|
        next unless step.equal?(parent_steps[step_id]) && step.is_a?(Hash) && step.key?("import") && !step.key?("fan_out")
        @unchecked << step_id.to_s
        @notes << {"code" => "import_not_checked", "step" => step_id.to_s,
                   "message" => "step #{step_id}: import #{step["import"]} (inherited from #{parent_id}) names a step library that can't be found here, where no workflows are known, so the step is not checked"}
      end
    end

    # A `fan_out` group on either side of an `extends:` is refused for now: the merge's replace and after rules place
    # flat steps, and know nothing of a group's siblings.
    def refuse_groups(parent_id, parent_steps, replacements, added)
      group_ids(parent_steps).each do |group|
        @problems << "extends #{parent_id}: workflow #{parent_id} has the fan_out group #{group}, and a workflow with a fan_out group can't be extended yet"
      end
      (group_ids(replacements) + group_ids(added)).uniq.each do |group|
        @problems << "step #{group} is a fan_out group, which workflow #{@id} can't declare while it has extends: yet"
      end
    end

    def group_ids(steps)
      return [] unless steps.is_a?(Hash)
      steps.select { |_, step| step.is_a?(Hash) && step.key?("fan_out") }.keys.map(&:to_s)
    end

    # A step the parent itself inherited keeps that origin; one the parent defined (or that has none recorded) came from the parent.
    def inherited_origin(parent_origin, parent_id)
      (parent_origin.nil? || parent_origin == "own") ? parent_id : parent_origin
    end

    # The parent as a definition read and checked on its own, with the file it came from; nil, with {#failure} set, when it can't be used.
    def parent_of(parent_id)
      if @chain.size > MAX_DEPTH
        @failure << "extends goes more than #{MAX_DEPTH} workflows up (#{(@chain.map(&:first) + [parent_id]).join(" -> ")})"
        return nil
      end
      unless @lookup
        @failure << "extends #{parent_id}: this definition can't be checked here, where no workflows are known"
        return nil
      end
      found = @lookup.call(parent_id, below: (parent_id == @id) ? @source : nil)
      unless found
        @failure << ((parent_id == @id) ? "extends #{parent_id}: no other workflow has that id, so there is nothing for it to extend" : "extends #{parent_id}: no workflow has that id")
        return nil
      end
      key = found["path"] || parent_id
      if @chain.any? { |_, each| each == key }
        @failure << "extends makes a cycle: #{(@chain.map(&:first) + [parent_id]).join(" -> ")}"
        return nil
      end
      begin
        [WorkflowDefinition.parse(found["text"].to_s, id: parent_id, source: found["source"], path: found["path"],
          parent_lookup: @lookup, chain: @chain + [[parent_id, key]], import_lookup: @import_lookup, confine_dir: found["confine_dir"]), found]
      rescue Workspace::Error => e
        @failure.concat((e.details["problems"] || [e.message]).map { |problem| "extends #{parent_id} (#{found["path"]}): #{problem}" })
        nil
      end
    end

    # The inputs of both, the child's winning by name. A child value that is not a mapping is kept as written, so it is reported.
    def merge_inputs(parent, child)
      return parent if child.nil?
      return child if !child.is_a?(Hash) || !(parent.nil? || parent.is_a?(Hash))
      (parent || {}).merge(child)
    end

    # The `needs` of both as a union, never raising: a part joins only when both sides have the right type, otherwise the
    # child's value stands as written so the definition's own check reports it. A nil, on the child's side, keeps the parent's.
    def merge_needs(parent, child)
      return parent if child.nil?
      return child unless parent.is_a?(Hash) && child.is_a?(Hash)
      child.each_with_object(parent.dup) do |(key, value), merged|
        merged[key] = if value.nil?
          parent[key]
        elsif parent[key].is_a?(Array) && value.is_a?(Array)
          (parent[key] + value).uniq
        elsif key == "workspace" && parent[key].is_a?(Hash) && value.is_a?(Hash)
          merge_features(parent[key], value)
        else
          value
        end
      end
    end

    # The feature revisions of both, the higher winning. A child revision that is not a whole number of 1 or more stays as written.
    def merge_features(parent, child)
      child.each_with_object(parent.dup) do |(name, revision), merged|
        old = parent[name]
        merged[name] = (old.is_a?(Integer) && revision.is_a?(Integer) && revision >= 1) ? [old, revision].max : revision
      end
    end

    # A parent's relative `prompt_file:` (of a step or a reviewer) names a file beside the parent, not beside the child.
    def anchor_prompt_files(raw, parent_path)
      return raw unless parent_path
      anchored = raw.dup
      %w[steps reviewers].each do |key|
        entries = raw[key]
        next unless entries.is_a?(Hash)
        anchored[key] = entries.transform_values do |entry|
          (entry.is_a?(Hash) && entry["prompt_file"].is_a?(String)) ? entry.merge("prompt_file" => File.expand_path(entry["prompt_file"], File.dirname(parent_path))) : entry
        end
      end
      anchored
    end

    def note_review_dropped(step_id, old, new, parent_id)
      return unless old.is_a?(Hash) && !old["review"].nil? && new.is_a?(Hash) && new["review"].nil?
      @notes << {"code" => "review_dropped", "step" => step_id,
                 "message" => "replace step #{step_id} swaps a step of #{parent_id} that had a review: for one with none, so nothing reviews it now. Repeat review: in the replacing step to keep it."}
    end

    def merged_steps(parent_id, parent_steps, replacements, added)
      list = parent_steps.map { |step_id, step| [step_id.to_s, step] }
      unless replacements.nil? || replacements.is_a?(Hash)
        @problems << "replace must be a mapping of step id to the whole new step, got #{replacements.inspect[0, 60]}"
        replacements = nil
      end
      (replacements || {}).each do |step_id, step|
        index = list.index { |each, _| each == step_id.to_s }
        if index.nil?
          @problems << "replace names step #{step_id.to_s.inspect}, which #{parent_id} doesn't have (its steps: #{list.map(&:first).join(", ")})"
        elsif step.is_a?(Hash) && step.key?("after")
          @problems << "replace step #{step_id}: after: is for added steps; a replaced step keeps its place"
        else
          note_review_dropped(step_id.to_s, list[index].last, step, parent_id)
          list[index] = [step_id.to_s, step]
        end
      end
      return list.to_h if added.nil?
      unless added.is_a?(Hash)
        @problems << "steps must be a mapping of step id to step"
        return list.to_h
      end
      anchors = {}
      added.each do |step_id, step|
        step_id = step_id.to_s
        if list.any? { |each, _| each == step_id }
          @problems << "step #{step_id} is already a step of #{parent_id}: put it under replace: to change it"
          next
        end
        after = step.is_a?(Hash) ? step["after"] : nil
        step = step.except("after") if step.is_a?(Hash)
        anchor = anchors[after] || after
        index = anchor.nil? ? list.size - 1 : list.index { |each, _| each == anchor.to_s }
        if index.nil?
          @problems << "step #{step_id}: after names step #{after.inspect[0, 40]}, which the steps so far don't have (#{list.map(&:first).join(", ")})"
          index = list.size - 1
        end
        list.insert(index + 1, [step_id, step])
        anchors[after] = step_id
      end
      list.to_h
    end
  end
end
