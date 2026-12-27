require "csv"

module Garnet::SceneData
  # Rows of one data schema, decoded to *T* and addressed by row ID or position.
  #
  # ```
  # items = registry.load_table(File.read("data/items.json"), Item)
  # items["sword"].price # => 120
  # items.ids            # => ["sword", "shield"]
  # items.sum(&.price)
  # ```
  class DataTable(T)
    include Indexable(T)

    # The data schema ID the rows follow.
    getter schema : String
    # Row IDs in document order.
    getter ids : Array(String)
    @rows : Array(T)
    @index : Hash(String, Int32)

    def initialize(@schema : String, @ids : Array(String), @rows : Array(T))
      raise ArgumentError.new("Expected one row per ID") unless @ids.size == @rows.size
      @index = @ids.each_with_index.to_h
    end

    def size : Int32
      @rows.size
    end

    def unsafe_fetch(index : Int) : T
      @rows.unsafe_fetch(index)
    end

    # The row with ID *id*; raises `KeyError` when there is none.
    def [](id : String) : T
      self[id]? || raise KeyError.new("No row #{id} in #{schema} table")
    end

    # The row with ID *id*, or `nil`.
    def []?(id : String) : T?
      @index[id]?.try { |position| @rows[position] }
    end

    # Whether a row has ID *id*.
    def has_id?(id : String) : Bool
      @index.has_key?(id)
    end

    # Yields each row with its ID, in document order.
    def each_with_id(& : T, String ->) : Nil
      @rows.each_with_index { |row, position| yield row, @ids[position] }
    end
  end

  # The parsed envelope of a version 1 data asset: a schema ID and version
  # with either one record (`value`) or rows (`rows`), each row an ID and
  # its sparse authored values.
  #
  # ```json
  # {"version": 1, "schema": "game.item", "schema_version": 1,
  #  "rows": [{"id": "sword", "values": {"name": "Sword", "price": 120}}]}
  # ```
  #
  # A record document has `"value": {...}` instead of `rows`.
  struct DataEnvelope
    getter schema : String, schema_version : Int32
    getter value : Hash(String, JSON::Any)?
    getter rows : Array(Tuple(String, Hash(String, JSON::Any)))?

    def initialize(@schema : String, @schema_version : Int32, *, @value = nil, @rows = nil)
      raise ArgumentError.new("A data document holds a value or rows, not both") unless @value.nil? ^ @rows.nil?
    end

    # Whether this is a table (rows) rather than one record.
    def table? : Bool
      !@rows.nil?
    end

    # Parses and shape-checks a data document; raises `Error` (`invalid_json`).
    def self.parse(source : String | JSON::Any) : self
      tree = source.is_a?(String) ? parse_json(source) : source
      data = tree.as_h? || raise invalid("Expected a data document object")
      raise invalid("Expected a version 1 data document") unless data["version"]?.try(&.as_i?) == 1
      unknown = data.keys - %w[version schema schema_version value rows]
      raise invalid("Unknown data document key #{unknown.first}") unless unknown.empty?
      schema = data["schema"]?.try(&.as_s?).presence || raise invalid("Expected a schema ID")
      version = data["schema_version"]?.try(&.as_i?) || 1
      if rows = data["rows"]?
        raise invalid("A data document holds a value or rows, not both") if data.has_key?("value")
        new(schema, version, rows: parse_rows(rows))
      else
        value = data["value"]?.try(&.as_h?) || raise invalid("Expected a value object or a rows array")
        new(schema, version, value: value)
      end
    end

    private def self.parse_rows(rows : JSON::Any) : Array(Tuple(String, Hash(String, JSON::Any)))
      list = rows.as_a? || raise invalid("Expected rows to be an array")
      seen = Set(String).new
      list.map_with_index do |row, position|
        entry = row.as_h? || raise invalid("Expected row #{position} to be an object")
        id = entry["id"]?.try(&.as_s?).presence || raise invalid("Expected row #{position} to have an id")
        raise Error.new("Duplicate row #{id}", code: "duplicate", path: "rows.#{id}", actual: id) unless seen.add?(id)
        extra = entry.keys - %w[id values]
        raise invalid("Unknown key #{extra.first} in row #{id}") unless extra.empty?
        values = entry["values"]?.try { |found| found.as_h? || raise invalid("Expected values of row #{id} to be an object") }
        {id, values || {} of String => JSON::Any}
      end
    end

    private def self.parse_json(source : String) : JSON::Any
      JSON.parse(source)
    rescue ex : JSON::ParseException
      raise invalid("Invalid data JSON: #{ex.message}")
    end

    private def self.invalid(message : String) : Error
      Error.new(message, code: "invalid_json")
    end

    # The envelope as a version 1 document.
    def to_json_any : JSON::Any
      data = {
        "version"        => JSON::Any.new(1_i64),
        "schema"         => JSON::Any.new(schema),
        "schema_version" => JSON::Any.new(schema_version.to_i64),
      }
      if list = rows
        data["rows"] = JSON::Any.new(list.map do |(id, values)|
          entry = {"id" => JSON::Any.new(id)}
          entry["values"] = JSON::Any.new(values) unless values.empty?
          JSON::Any.new(entry)
        end)
      elsif record = value
        data["value"] = JSON::Any.new(record)
      end
      JSON::Any.new(data)
    end
  end

  class Registry
    private class DataRegistration
      getter schema : Schema
      getter migrations = {} of Int32 => Proc(Values, Values)

      # Dynamic schemas can temporarily hide authored fields. Filter only
      # the resolved copy so saving a document preserves those overrides.
      getter inactive : Proc(String, Bool)?

      def initialize(@schema : Schema, @inactive : Proc(String, Bool)? = nil)
      end
    end

    @data = {} of String => DataRegistration

    # Registers *schema* for data assets. Raises `ArgumentError` for a
    # duplicate ID or for entity or action fields, which need a scene.
    def register_data(schema : Schema) : Nil
      raise ArgumentError.new("Already registered data schema #{schema.id}") if @data.has_key?(schema.id)
      schema.fields.each { |field| check_data_field(field, schema.id) }
      @data[schema.id] = DataRegistration.new(schema)
    end

    # Registers the data schema of an `Authored` type annotated with `Data`.
    def register_data(type : T.class) : Nil forall T
      register_data(T.scene_binding.schema)
    end

    private def check_data_field(field : Field, location : String) : Nil
      path = "#{location}.#{field.key}"
      raise ArgumentError.new("Data field #{path} can't reference entities") if field.kind.entity?
      raise ArgumentError.new("Data field #{path} can't be an action") if field.kind.action?
      field.element.try { |element| check_data_field(element, path) }
      field.fields.each { |child| check_data_field(child, path) } if field.kind.record?
    end

    # Returns data schema *id*; raises `Error` (`unknown_schema`) when it isn't registered.
    def data_schema(id : String) : Schema
      data_schema?(id) || raise Error.new("Unknown data schema #{id}", code: "unknown_schema", actual: id)
    end

    # Returns data schema *id*, or `nil`.
    def data_schema?(id : String) : Schema?
      @data[id]?.try(&.schema)
    end

    # Lists the registered data schemas.
    def data_schemas : Array(Schema)
      @data.values.map(&.schema)
    end

    # Registers a one-version upgrade of data values for schema *id*.
    def migrate_data(id : String, from : Int32, &block : Values -> Values) : Nil
      entry = @data[id]? || raise ArgumentError.new("Unknown data schema #{id}")
      if from <= 0 || from >= entry.schema.version || entry.migrations.has_key?(from)
        raise ArgumentError.new("Invalid or duplicate data migration from #{id} version #{from}")
      end
      entry.migrations[from] = block
    end

    # Upgrades sparse authored *values* written at *version* of schema *id*
    # to the current version, without filling defaults.
    def upgrade_data(id : String, version : Int32, values : Values, location : String) : Values
      entry = @data[id]? || raise Error.new("Unknown data schema #{id} at #{location}", code: "unknown_schema", path: location, actual: id)
      upgrade_values(entry.schema, entry.migrations, version, values, location)
    end

    # Validates current-version *values* of schema *id* and returns them
    # with defaults filled in. Raises `Error` with the offending path.
    def data_values(id : String, values : Values, location : String) : Values
      checked = values.dup
      schema = data_schema(id)
      if inactive = @data[id].inactive
        checked.reject! { |key, _| inactive.call(key) && !schema.field?(key) }
      end
      validate_fields(schema.fields, checked, location, Hash(String, Set(String)).new, nil, nil)
      checked
    end

    # Decodes the one-record data document *source* as *type*.
    def load_data(source : String | JSON::Any, type : T.class) : T forall T
      envelope = DataEnvelope.parse(source)
      value = envelope.value || raise Error.new("Expected a record data document, not a table", code: "invalid_json")
      read_data(envelope, value, type, envelope.schema)
    end

    # Decodes the table data document *source* as rows of *type*.
    def load_table(source : String | JSON::Any, type : T.class) : DataTable(T) forall T
      envelope = DataEnvelope.parse(source)
      rows = envelope.rows || raise Error.new("Expected a table data document, not a record", code: "invalid_json")
      decoded = rows.map { |(id, values)| read_data(envelope, values, type, "rows.#{id}") }
      DataTable(T).new(envelope.schema, rows.map(&.[0]), decoded)
    end

    private def read_data(envelope : DataEnvelope, values : Values, type : T.class, location : String) : T forall T
      binding = T.scene_binding
      register_data(binding.schema) unless @data.has_key?(binding.schema.id)
      if binding.schema.id != envelope.schema
        raise Error.new("Expected #{binding.schema.id} data, found #{envelope.schema}", code: "invalid_value",
          expected: binding.schema.id, actual: envelope.schema)
      end
      current = upgrade_data(envelope.schema, envelope.schema_version, values, location)
      binding.read(Properties.new(data_values(envelope.schema, current, location), Hash(String, Garnet::Entity).new, self, location))
    end
  end
end
