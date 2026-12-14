require "yaml"

module Workspace
  # Reads one YAML file of a bundle. The programs that act on these files later use more than one
  # YAML reader, and the readers differ on what some documents mean. This refuses those documents,
  # so what is checked here is what is read later. Pure: it takes text and touches no file.
  class BundleYaml
    # What one read found: the value, and each fault as "key" (nil for the whole text) and "message".
    Result = Struct.new(:data, :problems, keyword_init: true)

    # @param text [String]
    # @param permitted_classes [Array<Class>] as for `YAML.safe_load`
    # @return [Result] "data" is nil when the text can't be read as YAML, or is empty
    def self.read(text, permitted_classes: [])
      text = text.dup.force_encoding(Encoding::UTF_8)
      return refused("is not valid UTF-8 text") unless text.valid_encoding?
      documents = Psych.parse_stream(text).children
      return refused("holds more than one YAML document; only the first would be read") if documents.size > 1
      problems = documents.flat_map { |document| key_problems(document) }
      Result.new(data: YAML.safe_load(text, permitted_classes: permitted_classes), problems: problems)
    rescue Psych::Exception, ArgumentError => e
      refused("can't be read as YAML (#{e.message.lines.first.to_s.strip.delete_prefix("(<unknown>): ")})")
    end

    def self.refused(message)
      Result.new(data: nil, problems: [{"key" => nil, "message" => message}])
    end

    def self.key_problems(node)
      own = node.is_a?(Psych::Nodes::Mapping) ? mapping_problems(node.children.each_slice(2).map(&:first)) : []
      own + (node.children || []).flat_map { |child| key_problems(child) }
    end

    def self.mapping_problems(keys)
      plain, odd = keys.partition { |key| key.is_a?(Psych::Nodes::Scalar) && key.tag.nil? }
      names = plain.map(&:value)
      problems = []
      problems << {"key" => nil, "message" => "line #{odd.first.start_line + 1}: a key must be plain text, with no tag"} if odd.any?
      problems << {"key" => "<<", "message" => "merge keys (<<) are not allowed in a bundle; write the keys out"} if names.include?("<<")
      names.tally.each { |name, count| problems << {"key" => name, "message" => "is written #{count} times in one mapping"} if count > 1 && name != "<<" }
      problems
    end
    private_class_method :refused, :key_problems, :mapping_problems
  end
end
