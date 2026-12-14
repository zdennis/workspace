module Workspace
  # The strict parse of a definition's `needs:` mapping: checks every key and entry, reports each
  # fault through the given callable and keeps only the good entries. Shared with the checks of
  # other files that name a plain relative path through {.plain_relative_path?}.
  class WorkflowNeedsParser
    LISTS = %w[files programs remotes packs].freeze
    KEYS = (LISTS + ["workspace"]).freeze

    # A normal relative path: no control character (NUL included), no empty, `.` or `..` part (so no `a//b`,
    # `./x`, a leading or trailing `/`), no part with a leading or trailing space, and not starting with `~`.
    #
    # @param path [Object]
    # @return [Boolean]
    def self.plain_relative_path?(path)
      return false unless path.is_a?(String) && path.valid_encoding? && !path.empty?
      return false if path.match?(/[[:cntrl:]]/) || path.start_with?("~")
      path.split("/", -1).none? { |part| part.empty? || part == "." || part == ".." || part != part.strip }
    end

    # @param report [#call] receives each problem message
    def initialize(report:)
      @report = report
    end

    # @param value [Object] the raw `needs:` value
    # @return [Hash] the good entries by kind; empty when nothing valid is declared
    def parse(value)
      return {} if value.nil?
      unless value.is_a?(Hash)
        problem "needs must be a mapping, got #{value.inspect[0, 60]}"
        return {}
      end
      unknown_keys(value)
      needs = {}
      LISTS.each do |key|
        next unless value.key?(key)
        list = list(key, value[key])
        needs[key] = list if list.any?
      end
      features = features(value["workspace"]) if value.key?("workspace")
      needs["workspace"] = features if features&.any?
      needs
    end

    private

    def problem(message)
      @report.call(message)
    end

    def unknown_keys(mapping)
      extra = mapping.keys.map(&:to_s) - KEYS
      problem "needs has unknown key#{"s" if extra.size > 1} #{extra.join(", ")} (known: #{KEYS.join(", ")})" if extra.any?
    end

    def list(key, value)
      return [] if value.nil?
      unless value.is_a?(Array)
        problem "needs #{key} must be a list, got #{value.inspect[0, 60]}"
        return []
      end
      value.select { |item|
        reason = item_problem(key, item)
        problem "needs #{key} entry #{item.inspect[0, 60]} #{reason}" if reason
        reason.nil?
      }.uniq
    end

    def item_problem(key, item)
      return "must be text" unless item.is_a?(String) && !item.empty?
      case key
      when "files"
        return "must not hold {{ (placeholders are not filled here)" if item.include?("{{")
        "must be a plain relative path" unless self.class.plain_relative_path?(item)
      when "programs"
        "must be a bare program name (no slash, space, or leading ~ or -)" if item.match?(%r{[/\s]|\A[~-]}) || item.match?(/[[:cntrl:]]/)
      when "remotes"
        "must be a remote name (no leading -, space or control character)" if item.start_with?("-") || item.match?(/\s/) || item.match?(/[[:cntrl:]]/)
      when "packs"
        "must be a library name (lowercase letters, digits and single hyphens)" unless IdPatterns::LIBRARY_NAME.match?(item)
      end
    end

    def features(value)
      return {} if value.nil?
      unless value.is_a?(Hash)
        problem "needs workspace must be a mapping of feature name to revision, got #{value.inspect[0, 60]}"
        return {}
      end
      value.each_with_object({}) do |(name, revision), features|
        if !name.is_a?(String) || name.strip.empty?
          problem "needs workspace feature name #{name.inspect[0, 40]} must be text"
        elsif revision.is_a?(Integer) && revision >= 1
          features[name] = revision
        else
          problem "needs workspace #{name.to_s[0, 40]} must be a whole number of 1 or more, got #{revision.inspect[0, 40]}"
        end
      end
    end
  end
end
