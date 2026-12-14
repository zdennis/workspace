module Workspace
  # Works out what installing or removing a bundle does to one project's settings. Pure functions
  # over hashes: nothing is read or written, and no argument is changed.
  #
  # A key is the bundle's only while it holds a value the record says the bundle wrote. Any other
  # value is the person's and stays. A key whose value is null counts as not there, as it does for
  # every reader of config, and a list is one value.
  module BundleSettings
    # What happens to one key.
    #
    # - `key`: the dotted leaf key
    # - `outcome`:
    #   - `:set`: the bundle's value is written
    #   - `:unchanged`: the bundle wrote this value before
    #   - `:shared`: the same value was already there, and the bundle didn't write it
    #   - `:kept`: the person's value stays
    #   - `:unset`: the bundle's value is taken out
    #   - `:absent`: the record lists the key, it isn't there, and it stays that way
    # - `old`, `new`: the value before and after, nil for none. When a value that is not a mapping stands where the
    #   key needs one, both are that value.
    # - `wanted`: the bundle's value, nil when the bundle doesn't hold the key
    # - `ownership`: `owned` or `shared` as the record is to say it, nil when the key is not to be listed
    # - `values`: the values to list in an `installing` record, newest first
    Row = Data.define(:key, :outcome, :old, :new, :wanted, :ownership, :values) do
      # @return [Boolean] whether the settings file changes for this key
      def change? = %i[set unset].include?(outcome)
    end

    # - `rows`: one {Row} for each key of the bundle or the record, sorted by key
    # - `settings`: the project's whole settings afterwards; may share values with the arguments
    Result = Data.define(:rows, :settings) do
      # @return [Boolean] whether the settings file has to be written
      def change? = rows.any?(&:change?)

      # @return [Hash] the project's `settings` mapping for the record saved before the write. A key that isn't there
      #   and stays that way is marked `absent`, so it isn't taken for one the install didn't get to.
      def installing_record
        rows.select(&:ownership).to_h do |row|
          [row.key, {"values" => row.values, "ownership" => row.ownership, "absent" => (true if row.outcome == :absent)}.compact]
        end
      end

      # @return [Hash] the project's `settings` mapping for the record saved at the end: one value for each key, and
      #   none for a key the bundle no longer holds
      def installed_record
        rows.select { |row| row.ownership && !row.wanted.nil? }
          .to_h { |row| [row.key, {"values" => row.values.first(1), "ownership" => row.ownership}] }
      end
    end

    # A key's value in the settings; `blocked` when it is a value that stands where a mapping is needed.
    Spot = Data.define(:value, :blocked)
    private_constant :Spot

    # @param current [Hash] the project's settings
    # @param wanted [Hash] the bundle's defaults, nested as in `project.yml`
    # @param recorded [Hash] the project's `settings` mapping in the bundle record; empty when it has none
    # @param repair [Boolean] whether to write a recorded key that is no longer there
    # @param interrupted [Boolean] whether +recorded+ is from a record that is still `installing`: a missing key not
    #   marked `absent` may be one the install didn't get to, so it is written without +repair+ too
    # @return [Result]
    def self.plan(current:, wanted:, recorded:, repair:, interrupted: false)
      leaves = ProjectDefaults.leaves(wanted).compact
      keys = (recorded.keys - leaves.keys) + leaves.keys
      settings = current
      rows = keys.map do |key|
        spot = find(settings, key)
        row = leaves.key?(key) ? wanted_row(key, spot, leaves[key], recorded[key], repair, interrupted) : dropped_row(key, spot, recorded[key])
        settings = put(settings, key.split("."), row.new) if row.outcome == :set
        settings = take(settings, key.split(".")) if row.outcome == :unset
        row
      end
      Result.new(rows: rows.sort_by(&:key), settings: settings)
    end

    # Takes back what the bundle wrote. The rows are `:unset`, `:kept` or `:absent`.
    #
    # @param current [Hash] the project's settings
    # @param recorded [Hash] the project's `settings` mapping in the bundle record
    # @return [Result]
    def self.undo(current:, recorded:)
      plan(current: current, wanted: {}, recorded: recorded, repair: false)
    end

    def self.wanted_row(key, spot, wanted, entry, repair, interrupted)
      if spot.value.nil?
        return recorded_row(key, :absent, spot, wanted, entry) if entry && !repair && (!interrupted || entry["absent"])
      elsif !spot.blocked && spot.value == wanted && !bundles?(spot, entry)
        return Row.new(key: key, outcome: :shared, old: wanted, new: wanted, wanted: wanted, ownership: BundleStore::SHARED, values: [wanted])
      elsif !bundles?(spot, entry)
        return recorded_row(key, :kept, spot, wanted, entry)
      end
      Row.new(key: key, outcome: (spot.value == wanted) ? :unchanged : :set, old: spot.value, new: wanted, wanted: wanted,
        ownership: BundleStore::OWNED, values: [wanted, *(entry["values"] if owned?(entry))].uniq)
    end
    private_class_method :wanted_row

    def self.dropped_row(key, spot, entry)
      return recorded_row(key, :absent, spot, nil, entry) if spot.value.nil?
      return recorded_row(key, :kept, spot, nil, entry) unless bundles?(spot, entry)
      recorded_row(key, :unset, spot, nil, entry).with(new: nil)
    end
    private_class_method :dropped_row

    # A row that leaves the value alone and lists what the record already had, if anything.
    def self.recorded_row(key, outcome, spot, wanted, entry)
      Row.new(key: key, outcome: outcome, old: spot.value, new: spot.value, wanted: wanted,
        ownership: entry && entry["ownership"], values: entry ? entry["values"] : [])
    end
    private_class_method :recorded_row

    def self.bundles?(spot, entry) = !spot.blocked && owned?(entry) && entry["values"].include?(spot.value)
    private_class_method :bundles?

    def self.owned?(entry) = !entry.nil? && entry["ownership"] == BundleStore::OWNED
    private_class_method :owned?

    def self.find(settings, key)
      *parents, last = key.split(".")
      node = parents.reduce(settings) do |mapping, part|
        inner = mapping[part]
        return Spot.new(value: inner, blocked: !inner.nil?) unless inner.is_a?(Hash)
        inner
      end
      Spot.new(value: node[last], blocked: false)
    end
    private_class_method :find

    def self.put(mapping, parts, value)
      first, *rest = parts
      mapping.merge(first => rest.empty? ? value : put(mapping[first] || {}, rest, value))
    end
    private_class_method :put

    def self.take(mapping, parts)
      first, *rest = parts
      inner = rest.empty? ? {} : take(mapping[first], rest)
      inner.empty? ? mapping.except(first) : mapping.merge(first => inner)
    end
    private_class_method :take
  end
end
