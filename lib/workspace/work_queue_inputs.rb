# frozen_string_literal: true

module Workspace
  # The queue-time input problems of one stored queue item, judged against the workflow
  # definition its run will start: the ref or the prompt seeds inputs at start, so what
  # {WorkflowInputs} alone calls missing may not be. Pure: spec and definition in, the
  # sentences out.
  module WorkQueueInputs
    # @param spec [Hash] the stored queue item spec (`"workflow"`, `"ref"`, `"prompt"`, `"inputs"`)
    # @param definition [Hash] the definition as a hash (`WorkflowDefinition#to_h`)
    # @return [Array<String>] one sentence per problem; empty when all is well
    def self.problems(spec:, definition:)
      given = (spec["inputs"] || {}).transform_keys(&:to_s)
      if spec["ref"].to_s.strip != ""
        # The ref seeds inputs at start, so no required one can be judged now; the name
        # and pattern rules still hold for what was given.
        relaxed = definition.merge("inputs" => definition["inputs"].transform_values { |input| input.merge("required" => false) })
        return WorkflowInputs.problems(relaxed, given, fix_hints: true)
      end
      prompt = spec["prompt"]
      if prompt.is_a?(String) && !prompt.empty?
        unless definition["inputs"].key?("task")
          return ["workflow #{definition["id"]} has no input \"task\", so the task's text would be lost"]
        end
        given = given.merge("task" => prompt) unless given.key?("task")
      end
      WorkflowInputs.problems(definition, given, fix_hints: true)
    end
  end
end
