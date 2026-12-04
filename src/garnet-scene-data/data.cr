require "csv"

module Garnet::SceneData
  # A typed reference to a row in another data table whose schema matches `T`.
  #
  # Serialized as `{"table": "<table-id-or-guid>", "row": "<row-id>"}`.
  # Validation checks that the target table and row exist when table lookup
  # is available (via `Registry#asset_database`, `Registry#data_table_lookup`,
  # or `Registry#register_data_table`).
  struct DataReference(T)
    getter table : String
    getter row : String

    def initialize(@table : String, @row : String)
      raise ArgumentError.new("DataReference requires a nonempty table and row") if @table.empty? || @row.empty?
    end

    def_equals_and_hash table, row

    # Resolves this reference against a loaded `DataTable(T)`, returning nil when absent.
    def resolve(data : DataTable(T)) : T?
      data[@row]?
    end

    def to_json_any : JSON::Any
      JSON::Any.new({"table" => JSON::Any.new(@table), "row" => JSON::Any.new(@row)})
    end

    def to_s(io : IO) : Nil
      io << @table << '.' << @row
    end
  end

  # A saved spreadsheet view of a data table: optional filter expression,
  # multi-column sort specifications (prefix `-` for descending, e.g. `"-price"`),
  # and an ordered list of visible column keys. Editor-only; stripped on import.
  struct DataView
    include JSON::Serializable

    getter name : String
    getter filter : String? = nil
    getter sort : Array(String) = [] of String
    getter columns : Array(String) = [] of String

    def initialize(@name : String, *, @filter : String? = nil,
                   @sort : Array(String) = [] of String,
                   @columns : Array(String) = [] of String)
      raise Error.new("View name cannot be empty", code: "invalid_value", path: "views") if @name.strip.empty?
    end

    def_equals_and_hash name, filter, sort, columns

    def self.parse(source : JSON::Any) : self
      obj = source.as_h? || raise Error.new("Expected a view object", code: "invalid_json", path: "views")
      unknown = obj.keys - %w[name filter sort columns]
      raise Error.new("Unknown view key #{unknown.first}", code: "invalid_json", path: "views") unless unknown.empty?
      name = obj["name"]?.try(&.as_s?).presence || raise Error.new("View needs a name", code: "missing_property", path: "views.name")
      filter = parse_filter(obj["filter"]?, name)
      sort = parse_string_list(obj["sort"]?, "views.#{name}.sort", "sort")
      columns = parse_string_list(obj["columns"]?, "views.#{name}.columns", "columns")
      new(name, filter: filter, sort: sort, columns: columns)
    end

    private def self.parse_filter(raw : JSON::Any?, name : String) : String?
      return nil if raw.nil? || raw.raw.nil?
      text = raw.as_s? || raise Error.new("View filter must be a string", code: "invalid_value", path: "views.#{name}.filter")
      text.strip.presence
    end

    private def self.parse_string_list(raw : JSON::Any?, path : String, label : String) : Array(String)
      return [] of String unless raw
      list = raw.as_a? || raise Error.new("View #{label} must be an array of strings", code: "invalid_value", path: path)
      list.map { |item| item.as_s? || raise Error.new("View #{label} entry must be a string", code: "invalid_value", path: path) }
    end

    def to_json_any : JSON::Any
      entry = {"name" => JSON::Any.new(@name)}
      if (expr = @filter) && !expr.empty?
        entry["filter"] = JSON::Any.new(expr)
      end
      unless @sort.empty?
        entry["sort"] = JSON::Any.new(@sort.map { |item| JSON::Any.new(item) })
      end
      unless @columns.empty?
        entry["columns"] = JSON::Any.new(@columns.map { |item| JSON::Any.new(item) })
      end
      JSON::Any.new(entry)
    end
  end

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
  # its sparse authored values. Optional editor/build sections:
  # - `computed`: column formulas (`field_key -> formula_expression`)
  # - `views`: saved spreadsheet views (`DataView`)
  # - `notes`: editor-only note columns (`column_name -> {row_id -> text}`)
  #
  # ```json
  # {"version": 1, "schema": "game.item", "schema_version": 1,
  #  "rows": [{"id": "sword", "values": {"name": "Sword", "price": 120}}],
  #  "computed": {"sell_price": "round(price * 0.4)"},
  #  "views": [{"name": "Expensive", "filter": "price >= 100", "sort": ["-price"]}]}
  # ```
  #
  # A record document has `"value": {...}` instead of `rows`.
  struct DataEnvelope
    getter schema : String, schema_version : Int32
    getter value : Hash(String, JSON::Any)?
    getter rows : Array(Tuple(String, Hash(String, JSON::Any)))?
    getter computed : Hash(String, String)
    getter views : Array(DataView)
    getter notes : Hash(String, Hash(String, String))

    def initialize(@schema : String, @schema_version : Int32, *, @value = nil, @rows = nil,
                   @computed : Hash(String, String) = {} of String => String,
                   @views : Array(DataView) = [] of DataView,
                   @notes : Hash(String, Hash(String, String)) = {} of String => Hash(String, String))
      raise ArgumentError.new("A data document holds a value or rows, not both") unless @value.nil? ^ @rows.nil?
    end

    # Whether this is a table (rows) rather than one record.
    def table? : Bool
      !@rows.nil?
    end

    # Whether this envelope contains any editor-only or computed sections.
    def has_extensions? : Bool
      !@computed.empty? || !@views.empty? || !@notes.empty?
    end

    # Parses and shape-checks a data document; raises `Error` (`invalid_json`).
    def self.parse(source : String | JSON::Any) : self
      tree = source.is_a?(String) ? parse_json(source) : source
      data = tree.as_h? || raise invalid("Expected a data document object")
      raise invalid("Expected a version 1 data document") unless data["version"]?.try(&.as_i?) == 1
      unknown = data.keys - %w[version schema schema_version value rows computed views notes]
      raise invalid("Unknown data document key #{unknown.first}") unless unknown.empty?
      schema = data["schema"]?.try(&.as_s?).presence || raise invalid("Expected a schema ID")
      version = data["schema_version"]?.try(&.as_i?) || 1
      computed = parse_computed(data["computed"]?)
      views = parse_views(data["views"]?)
      notes = parse_notes(data["notes"]?)
      if rows = data["rows"]?
        raise invalid("A data document holds a value or rows, not both") if data.has_key?("value")
        new(schema, version, rows: parse_rows(rows), computed: computed, views: views, notes: notes)
      else
        value = data["value"]?.try(&.as_h?) || raise invalid("Expected a value object or a rows array")
        new(schema, version, value: value, computed: computed, views: views, notes: notes)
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

    private def self.parse_computed(raw : JSON::Any?) : Hash(String, String)
      return {} of String => String unless raw
      map = raw.as_h? || raise invalid("Expected computed to be an object of field => formula")
      map.each_with_object({} of String => String) do |(key, value), result|
        formula = value.as_s? || raise invalid("Computed formula for #{key} must be a string")
        result[key] = formula
      end
    end

    private def self.parse_views(raw : JSON::Any?) : Array(DataView)
      return [] of DataView unless raw
      list = raw.as_a? || raise invalid("Expected views to be an array")
      seen = Set(String).new
      list.map do |item|
        view = DataView.parse(item)
        raise Error.new("Duplicate view #{view.name}", code: "duplicate", path: "views.#{view.name}", actual: view.name) unless seen.add?(view.name)
        view
      end
    end

    private def self.parse_notes(raw : JSON::Any?) : Hash(String, Hash(String, String))
      return {} of String => Hash(String, String) unless raw
      map = raw.as_h? || raise invalid("Expected notes to be an object of column => {row => text}")
      map.each_with_object({} of String => Hash(String, String)) do |(column, entries), result|
        raise invalid("Note column name cannot be empty") if column.strip.empty?
        cells = entries.as_h? || raise invalid("Expected notes.#{column} to be an object")
        result[column] = cells.each_with_object({} of String => String) do |(row_id, text), row_map|
          row_map[row_id] = text.as_s? || raise invalid("Expected notes.#{column}.#{row_id} to be a string")
        end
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
      unless computed.empty?
        data["computed"] = JSON::Any.new(computed.transform_values { |formula| JSON::Any.new(formula) })
      end
      unless views.empty?
        data["views"] = JSON::Any.new(views.map(&.to_json_any))
      end
      unless notes.empty?
        data["notes"] = JSON::Any.new(notes.transform_values do |cells|
          JSON::Any.new(cells.transform_values { |text| JSON::Any.new(text) })
        end)
      end
      JSON::Any.new(data)
    end
  end

  class Registry
    private class DataRegistration
      getter schema : Schema
      getter migrations = {} of Int32 => Proc(Values, Values)

      def initialize(@schema : Schema)
      end
    end

    @data = {} of String => DataRegistration
    @data_tables = {} of String => DataDocument

    # Optional resolver for live/open data documents by table reference
    # (logical ID, GUID or asset path). Set by `ProjectSession` so
    # `DataReference` validation, enum tables and `lookup(...)` formulas
    # see live unsaved edits before falling back to disk.
    property data_table_lookup : Proc(String, DataDocument?)?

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

    # Registers an in-memory `DataDocument` under *id* for `DataReference`,
    # enum table, and `lookup(...)` formula resolution without an asset database.
    def register_data_table(id : String, document : DataDocument) : Nil
      raise ArgumentError.new("Data table ID cannot be empty") if id.empty?
      @data_tables[id] = document
    end

    # Removes an in-memory data table registered with `#register_data_table`.
    def unregister_data_table(id : String) : Nil
      @data_tables.delete(id)
    end

    # Finds a live or registered `DataDocument` by table reference (ID, GUID or path).
    def find_data_document(table_ref : String) : DataDocument?
      if doc = @data_table_lookup.try(&.call(table_ref))
        return doc
      end
      if doc = @data_tables[table_ref]?
        return doc
      end
      if (database = @asset_database) && (entry = database.entry?(table_ref)) && entry.kind == "data"
        path = File.join(database.root, entry.path)
        if File.file?(path)
          return DataDocument.new(self, File.read(path))
        end
      end
      nil
    rescue Error | IO::Error
      nil
    end

    # Reads the lightweight `DataEnvelope` of *table_ref* without recursively
    # validating cross-table references (avoiding cycles on mutual refs).
    def find_data_envelope(table_ref : String) : DataEnvelope?
      if doc = @data_table_lookup.try(&.call(table_ref))
        return DataEnvelope.parse(doc.tree)
      end
      if doc = @data_tables[table_ref]?
        return DataEnvelope.parse(doc.tree)
      end
      if (database = @asset_database) && (entry = database.entry?(table_ref)) && entry.kind == "data"
        path = File.join(database.root, entry.path)
        return DataEnvelope.parse(File.read(path)) if File.file?(path)
      end
      nil
    rescue Error | IO::Error
      nil
    end

    # Lists `{row_id, display_label}` pairs for an enum table (or any table).
    def enum_table_options(table_ref : String) : Array(Tuple(String, String))
      envelope = find_data_envelope(table_ref) || return [] of Tuple(String, String)
      rows = envelope.rows || return [] of Tuple(String, String)
      rows.map do |(id, values)|
        label = values["label"]?.try(&.as_s?).presence || values["name"]?.try(&.as_s?).presence || id
        {id, label}
      end
    end

    # Lists `{row_id, display_label}` pairs for a referenced table.
    def data_table_rows(table_ref : String) : Array(Tuple(String, String))
      enum_table_options(table_ref)
    end

    # Lists known data table references matching *schema_id* (all tables when nil).
    def data_table_ids(schema_id : String? = nil) : Array(String)
      ids = [] of String
      @data_tables.each do |id, doc|
        next unless doc.table?
        next if schema_id && !schema_id.empty? && doc.schema_id != schema_id
        ids << id unless ids.includes?(id)
      end
      if database = @asset_database
        database.entries("data").each do |entry|
          ref = entry.reference
          next if ids.includes?(ref)
          if envelope = find_data_envelope(ref)
            next unless envelope.table?
            next if schema_id && !schema_id.empty? && envelope.schema != schema_id
            ids << ref
          end
        end
      end
      ids.sort!
    end

    private def check_data_field(field : Field, location : String) : Nil
      path = "#{location}.#{field.key}"
      raise ArgumentError.new("Data field #{path} can't reference entities") if field.kind.entity?
      raise ArgumentError.new("Data field #{path} can't be an action") if field.kind.action?
      field.element.try { |element| check_data_field(element, path) }
      field.fields.each { |child| check_data_field(child, path) } if field.kind.record?
    end

    private def validate_data_reference(field : Field, value : JSON::Any, path : String,
                                        collect : Proc(String, String, Nil)?) : Nil
      entry = value.as_h
      table = entry["table"].as_s
      row = entry["row"].as_s
      collect.try &.call("data", table)
      has_catalog = !@data_table_lookup.nil? || !@asset_database.nil? || !@data_tables.empty?
      return unless has_catalog
      envelope = find_data_envelope(table)
      unless envelope
        raise Error.new("#{path} references unknown data table #{table}", code: "invalid_value", path: path, actual: table)
      end
      unless envelope.table?
        raise Error.new("#{path} references #{table}, which is not a table", code: "invalid_value", path: path, actual: table)
      end
      if (expected = field.reference_type) && !expected.empty? && envelope.schema != expected
        raise Error.new("#{path} requires a #{expected} table, found #{envelope.schema}", code: "invalid_value",
          path: path, expected: expected, actual: envelope.schema)
      end
      rows = envelope.rows || raise Error.new("#{path} references #{table}, which is not a table", code: "invalid_value", path: path, actual: table)
      unless rows.any?(&.[0].==(row))
        raise Error.new("#{path} references unknown row #{row} in #{table}", code: "unknown_row", path: path, actual: row)
      end
    end

    private def validate_enum_table_value(table : String, option : String, path : String,
                                          collect : Proc(String, String, Nil)?) : Nil
      collect.try &.call("data", table)
      return if option.empty?
      envelope = find_data_envelope(table) || return
      rows = envelope.rows || return
      unless rows.any?(&.[0].==(option))
        raise Error.new("#{path} must be a row ID of enum table #{table}", code: "invalid_value",
          path: path, expected: "one of #{rows.map(&.[0]).join(", ")}", actual: option)
      end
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
      validate_fields(data_schema(id).fields, checked, location, Hash(String, Set(String)).new, nil, nil)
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
      binding = T.scene_binding
      register_data(binding.schema) unless @data.has_key?(binding.schema.id)
      if envelope.computed.empty?
        decoded = rows.map { |(id, values)| read_data(envelope, values, type, "rows.#{id}") }
        DataTable(T).new(envelope.schema, rows.map(&.[0]), decoded)
      else
        doc = DataDocument.new(self, envelope.to_json_any)
        decoded = doc.row_ids.map { |id| binding.read(Properties.new(doc.resolved(id), Hash(String, Garnet::Entity).new, self, "rows.#{id}")) }
        DataTable(T).new(envelope.schema, doc.row_ids, decoded)
      end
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
