require "date"

module Workspace
  # A bundle's `bundle.yml`: its id, version, needs and description. Every fault of the file is
  # reported at once. It checks the shape only: whether the needs are met is {WorkflowNeeds}' answer.
  class BundleManifest
    # The file's name, at the top of a bundle.
    FILE = "bundle.yml".freeze

    # The keys the file may hold.
    KEYS = %w[id version needs description].freeze

    # Code of the error, and of each problem in it.
    INVALID_CODE = "bundle_invalid".freeze

    # The longest `version`, in characters.
    MAX_VERSION = 100

    # @return [String] a bundle id, as {IdPatterns::BUNDLE_ID} has it
    attr_reader :id

    # @return [String]
    attr_reader :version

    # @return [Hash] the needs by kind, as {WorkflowNeeds#call} takes them; empty when there are none
    attr_reader :needs

    # @return [String, nil]
    attr_reader :description

    # @param dir [String] a bundle's directory
    # @return [BundleManifest]
    # @raise [Workspace::Error] `bundle_invalid`, also when the directory has no `bundle.yml`
    def self.load(dir)
      path = File.join(dir, FILE)
      raise invalid([problem(nil, "is missing or is not a real file; a bundle needs one with an id and a version")]) unless File.file?(path) && !File.symlink?(path)
      parse(File.binread(path))
    rescue SystemCallError => e
      raise invalid([problem(nil, "can't be read (#{e.class})")])
    end

    # @param text [String] the file's text
    # @return [BundleManifest]
    # @raise [Workspace::Error] `bundle_invalid`; `details.problems` lists every fault as "file", "key" (nil for
    #   the whole file), "code" and "message"
    def self.parse(text)
      # Dates are read only so that an unquoted one can be refused with the advice to quote it.
      read = BundleYaml.read(text, permitted_classes: [Date, Time])
      problems = read.problems.map { |each| problem(each["key"], each["message"]) }
      unless read.data.is_a?(Hash)
        problems << problem(nil, "must be a YAML mapping with an id and a version") if problems.empty?
        raise invalid(problems)
      end
      manifest = new(read.data, report: ->(key, message) { problems << problem(key, message) })
      raise invalid(problems) if problems.any?
      manifest
    end

    def self.problem(key, message)
      {"file" => FILE, "key" => key, "code" => INVALID_CODE, "message" => message}
    end

    def self.invalid(problems)
      summary = problems.map { |each| each["key"] ? "#{each["key"]}: #{each["message"]}" : each["message"].sub(/\A(?!line )/, "it ") }.join("; ")
      Error.new("#{FILE} is not valid: #{summary}", code: INVALID_CODE, details: {"problems" => problems})
    end
    private_class_method :new, :problem, :invalid

    def initialize(raw, report:)
      @report = report
      (raw.keys - KEYS).each { |key| report.call(key.to_s, "unknown key (known: #{KEYS.join(", ")})") }
      @id = id_from(raw["id"])
      @version = version_from(raw["version"])
      @needs = WorkflowNeedsParser.new(report: ->(message) { report.call("needs", message) }).parse(raw["needs"])
      @description = description_from(raw["description"])
    end

    private

    def id_from(value)
      return value if value.is_a?(String) && IdPatterns::BUNDLE_ID.match?(value)
      return @report.call("id", "is required") && nil if value.nil?
      return @report.call("id", "must be text, got #{value.inspect[0, 40]}; write it in quotes") && nil unless value.is_a?(String)
      @report.call("id", "must be lowercase letters, digits and single hyphens, at most 40 characters, got #{value.inspect[0, 60]}")
      nil
    end

    def version_from(value)
      return @report.call("version", "is required") && nil if value.nil?
      unless value.is_a?(String)
        return @report.call("version", "must be text: write it in quotes, such as version: \"1.10\" (without them YAML reads 1.10 as the number 1.1)") && nil
      end
      return value if value.match?(/\S/) && !value.match?(/[[:cntrl:]]/) && value.length <= MAX_VERSION
      @report.call("version", "must be one line of text, at most #{MAX_VERSION} characters")
      nil
    end

    def description_from(value)
      return value if value.nil? || (value.is_a?(String) && value.match?(/\S/))
      @report.call("description", "must be text, got #{value.inspect[0, 40]}")
      nil
    end
  end
end
