# frozen_string_literal: true

module Workspace
  # Checks the inputs given to a workflow against its definition: no unknown names, every
  # required one present, every set value matching its `pattern:`. Pure: definition and
  # inputs in, the full set of input values (or a refusal) out.
  module WorkflowInputs
    INPUT_VALUE_LIMIT = 4096

    # @param data [Hash] the definition as a hash (`WorkflowDefinition#to_h`)
    # @param inputs [Hash, nil] the values given, keyed by name
    # @return [Hash{String=>String}] every declared input with its value ("" when unset)
    # @raise [UsageError] for an input the workflow does not declare
    # @raise [Workspace::Error] `input_required` or `invalid_input`
    def self.check(data, inputs)
      inputs = (inputs || {}).transform_keys(&:to_s)
      unknown = unknown_names(data, inputs)
      raise UsageError, unknown_message(data, unknown.first) if unknown.any?
      missing = missing_inputs(data, inputs)
      if missing.any?
        raise Workspace::Error.new("Workflow #{data["id"]} needs input #{missing.keys.join(", ")}. Pass --input #{missing.keys.first}=VALUE.",
          code: "input_required",
          details: {"workflow" => data["id"], "inputs" => missing.map { |name, spec| {"name" => name, "description" => spec["description"]} }})
      end
      name, spec = data["inputs"].find { |key, value| mismatched?(value, inputs[key]) }
      if name
        raise Workspace::Error.new(mismatch_message(data, name, spec),
          code: "invalid_input", details: {"workflow" => data["id"], "input" => name, "pattern" => spec["pattern"]})
      end
      data["inputs"].keys.to_h { |key| [key, inputs[key].to_s] }
    end

    # Every problem at once, where {check} stops at the first. Never raises and never quotes a value.
    #
    # @param data [Hash] the definition as a hash (`WorkflowDefinition#to_h`)
    # @param inputs [Hash, nil] the values given, keyed by name
    # @param fix_hints [Boolean] when true, each missing-required sentence also names the fix
    #   (` Pass --input <name>=VALUE.`), the tail {check} puts on its `input_required` error
    # @return [Array<String>] one sentence for each unknown name, then each missing required
    #   input, then each value that is not UTF-8 text or misses its pattern; empty when all is well
    def self.problems(data, inputs, fix_hints: false)
      inputs = (inputs || {}).transform_keys(&:to_s)
      # Set aside first: stripping or matching a value that is not valid text raises.
      unreadable, readable = data["inputs"].partition { |name, _| !utf8?(inputs[name].to_s) }.map(&:to_h)
      declared = data.merge("inputs" => readable)
      unknown_names(data, inputs).map { |name| unknown_message(data, name) } +
        missing_inputs(declared, inputs).keys.map { |name| missing_message(data, name, fix_hints) } +
        unreadable.keys.map { |name| "Input #{name} of workflow #{data["id"]} is not valid UTF-8 text." } +
        readable.select { |name, spec| mismatched?(spec, inputs[name]) }.map { |name, spec| mismatch_message(data, name, spec) }
    end

    def self.unknown_names(data, inputs)
      inputs.keys - data["inputs"].keys
    end

    def self.unknown_message(data, name)
      "Workflow #{data["id"]} has no input #{name[0, 60].inspect} " \
        "(inputs: #{data["inputs"].keys.join(", ").then { |list| list.empty? ? "none" : list }})."
    end

    def self.missing_message(data, name, fix_hints)
      sentence = "Workflow #{data["id"]} needs input #{name}."
      fix_hints ? "#{sentence} Pass --input #{name}=VALUE." : sentence
    end

    def self.missing_inputs(data, inputs)
      data["inputs"].select { |name, spec| spec["required"] && inputs[name].to_s.strip.empty? }
    end

    # Only a truly empty value is unset and passes; whitespace is checked like any other. A value too long, or one the pattern takes too long to judge, is a mismatch.
    def self.mismatched?(spec, value)
      pattern = spec["pattern"]
      value = value.to_s
      return false if pattern.nil? || value.empty?
      value.length > INPUT_VALUE_LIMIT || !matches?(pattern, value)
    end

    # The value is never echoed.
    def self.mismatch_message(data, name, spec)
      "Input #{name} of workflow #{data["id"]} does not match its pattern #{spec["pattern"]}."
    end

    def self.utf8?(value)
      value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?)
    end

    # Ruby 3.2 and later bound the match by time; older Rubies rely on the length cap alone.
    def self.matches?(pattern, value)
      source = "\\A(?:#{pattern})\\z"
      regexp = Regexp.respond_to?(:timeout) ? Regexp.new(source, timeout: 1) : Regexp.new(source)
      regexp.match?(value)
    rescue RegexpError
      false
    end

    private_class_method :unknown_names, :unknown_message, :missing_message, :missing_inputs, :mismatched?, :mismatch_message, :utf8?, :matches?
  end
end
