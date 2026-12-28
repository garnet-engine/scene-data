require "./data"
require "./asset_document"

module Garnet::SceneData
  # One serializable edit of a `DataDocument`, the data-asset counterpart of
  # `Operation`. The editor, MCP agents and tests submit the same edits (see
  # `JSONSchema.data_operations`).
  #
  # | `op`               | Fields                                        |
  # |--------------------|-----------------------------------------------|
  # | `set`              | `key value`, and `row` in a table             |
  # | `unset`            | `key`, and `row` in a table                   |
  # | `set_row`          | `value` (all field values), and `row` in a table |
  # | `add_row`          | `row`, optional `value` (field values) `index` |
  # | `remove_row`       | `row`                                         |
  # | `move_row`         | `row index`                                   |
  # | `rename_row`       | `row id` (the new row ID)                     |
  # | `replace_document` | `value` (a whole version 1 data document)     |
  #
  # ```json
  # {"op": "set", "row": "sword", "key": "price", "value": 150, "revision": 3}
  # ```
  #
  # `revision`, when present, must equal `DataDocument#revision` when the batch starts.
  struct DataOperation
    include JSON::Serializable

    # Names the edit.
    enum Kind
      Set
      Unset
      SetRow
      AddRow
      RemoveRow
      MoveRow
      RenameRow
      ReplaceDocument
    end

    getter op : Kind
    # The row ID; omitted for a record document.
    getter row : String?
    # The field key of `set` and `unset`.
    getter key : String?
    # A field value, a row's field values or a whole document, depending on `op`.
    getter value : JSON::Any?
    # The position of `add_row` and `move_row`.
    getter index : Int32?
    # The new row ID of `rename_row`.
    getter id : String?
    # The document revision this operation expects, when set.
    property revision : UInt64?

    def initialize(@op : Kind, *, @row = nil, @key = nil, @value = nil, @index = nil, @id = nil, @revision = nil)
    end

    # Parses one operation from JSON.
    def self.parse(source : String | JSON::Any) : self
      operation = from_json(source.is_a?(String) ? source : source.to_json)
      # JSON::Serializable decodes both a missing value and an explicit
      # null as Nil. Only the latter can clear an inherited optional field.
      return operation unless operation.op.set? && operation.value.nil?
      tree = source.is_a?(String) ? JSON.parse(source) : source
      return operation unless tree.as_h.has_key?("value")
      new(:set, row: operation.row, key: operation.key, value: JSON::Any.new(nil), revision: operation.revision)
    rescue ex : JSON::ParseException | JSON::SerializableError
      raise Error.new("Invalid data operation: #{ex.message}", code: "invalid_json")
    end

    # Parses a JSON array of operations.
    def self.parse_all(source : String | JSON::Any) : Array(self)
      tree = source.is_a?(String) ? JSON.parse(source) : source
      list = tree.as_a? || raise Error.new("Expected an array of data operations", code: "invalid_json")
      list.map { |entry| parse(entry) }
    rescue ex : JSON::ParseException
      raise Error.new("Invalid data operations: #{ex.message}", code: "invalid_json")
    end

    def self.set(row : String?, key : String, value : JSON::Any) : self
      new(:set, row: row, key: key, value: value)
    end

    def self.unset(row : String?, key : String) : self
      new(:unset, row: row, key: key)
    end

    def self.set_row(row : String?, values : Hash(String, JSON::Any)) : self
      new(:set_row, row: row, value: JSON::Any.new(values))
    end

    def self.add_row(row : String, values = {} of String => JSON::Any, index : Int32? = nil) : self
      new(:add_row, row: row, value: JSON::Any.new(values), index: index)
    end

    def self.remove_row(row : String) : self
      new(:remove_row, row: row)
    end

    def self.move_row(row : String, index : Int32) : self
      new(:move_row, row: row, index: index)
    end

    def self.rename_row(row : String, id : String) : self
      new(:rename_row, row: row, id: id)
    end

    def self.replace_document(value : JSON::Any) : self
      new(:replace_document, value: value)
    end
  end

  # An editable data asset: one record or a table of rows following a data
  # schema registered with `Registry#register_data`.
  #
  # Every edit validates the whole document against the schema before it is
  # kept, so the document is always loadable with `Registry#load_data` or
  # `Registry#load_table`. Values stay sparse: fields left at their default
  # aren't written. Loading upgrades older schema versions with the
  # registry's data migrations.
  #
  # ```
  # document = SceneData::DataDocument.new(registry, File.read("data/items.json"))
  # document.apply([SceneData::DataOperation.set("sword", "price", JSON::Any.new(150))])
  # document.import_csv(File.read("items.csv"))
  # File.write("data/items.json", document.to_json)
  # ```
  class DataDocument < AssetDocument
    alias Values = Hash(String, JSON::Any)
    alias Row = Tuple(String, Values)

    HISTORY_LIMIT = 200

    getter registry : Registry
    # The asset kind (`"data"` or `"material"`).
    getter kind : String
    # The data schema ID.
    getter schema_id : String
    # Advances on each successful edit, undo and redo.
    getter revision : UInt64 = 0_u64
    @value : Values?
    @rows : Array(Row)?
    @undo = [] of JSON::Any
    @redo = [] of JSON::Any

    # Parses and validates *source*, upgrading it to the current schema version.
    def initialize(@registry : Registry, source : String | JSON::Any, *, @kind : String = "data")
      envelope = DataEnvelope.parse(source)
      @schema_id = envelope.schema
      @value, @rows = load(envelope)
      validate(@value, @rows)
    end

    # A new, empty document of schema *schema*: a table, or one record with its defaults.
    def self.blank(registry : Registry, schema : String, *, table : Bool = true, kind : String = "data") : self
      version = registry.data_schema(schema).version
      envelope = table ? DataEnvelope.new(schema, version, rows: [] of Row) : DataEnvelope.new(schema, version, value: Values.new)
      new(registry, envelope.to_json_any, kind: kind)
    end

    # The data schema.
    def schema : Schema
      @registry.data_schema(@schema_id)
    end

    # Whether the document is a table rather than one record.
    def table? : Bool
      !@rows.nil?
    end

    # Row IDs in order; empty for a record.
    def row_ids : Array(String)
      @rows.try(&.map(&.[0])) || [] of String
    end

    # The authored values of *row* (nil for a record), without defaults.
    def values(row : String? = nil) : Values
      lookup(@value, @rows, row).dup
    end

    # The values of *row* with defaults filled in, as games load them.
    def resolved(row : String? = nil) : Values
      @registry.data_values(@schema_id, values(row), location(row))
    end

    # Applies *operations* as one undoable edit and returns the new revision.
    #
    # Raises `Error` and leaves the document unchanged when any operation or
    # the edited document is invalid.
    def apply(operations : Enumerable(DataOperation)) : UInt64
      value, rows = copy(@value, @rows)
      operations.each do |operation|
        if (expected = operation.revision) && expected != @revision
          raise Error.new("Data document revision has changed", code: "revision_conflict", expected: expected.to_s, actual: @revision.to_s)
        end
        value, rows = apply_one(operation, value, rows)
      end
      validate(value, rows)
      commit(value, rows)
      @revision
    end

    # :ditto:
    def apply(operation : DataOperation) : UInt64
      apply([operation])
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      if expected_revision && expected_revision != @revision
        raise Error.new("Data document revision has changed", code: "revision_conflict",
          expected: expected_revision.to_s, actual: @revision.to_s)
      end
      before = tree
      parsed = operations.map do |item|
        op = DataOperation.parse(item)
        if expected_revision && op.revision.nil?
          op.revision = expected_revision
        end
        op
      end
      apply(parsed)
      [JSON.parse(DataOperation.replace_document(before).to_json)]
    end

    def validate : Nil
      validate(@value, @rows)
    end

    def metadata : Hash(String, JSON::Any)
      {
        "schema" => JSON::Any.new(@schema_id),
        "table"  => JSON::Any.new(table?),
        "rows"   => JSON.parse(row_ids.to_json),
      }
    end

    def undo : Bool
      replay(@undo, @redo)
    end

    def redo : Bool
      replay(@redo, @undo)
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    # The document as a version 1 JSON tree.
    def tree : JSON::Any
      envelope(@value, @rows).to_json_any
    end

    # The document as pretty-printed version 1 JSON.
    def to_json : String
      tree.to_pretty_json + "\n"
    end

    # Merges CSV *text* into the table and returns the number of rows read.
    #
    # The header names an `id` column and field columns, by key or label.
    # A row with a known ID updates the fields its columns name; an empty
    # cell resets the field to its default. Other rows are added in CSV
    # order. With *replace*, the table becomes exactly the CSV's rows.
    # Cells are converted by field kind: numbers, `true`/`false`/`yes`/`no`/
    # `1`/`0`, text and choices as written, and JSON for vectors, colors,
    # arrays and records. One undoable edit.
    def import_csv(text : String, *, replace : Bool = false) : Int32
      raise Error.new("CSV import needs a table document") unless table?
      csv = CSV.parse(text)
      header = csv.shift? || raise Error.new("The CSV file is empty", code: "invalid_json")
      id_column = header.index { |name| name.strip.downcase == "id" } || raise Error.new("The CSV header needs an id column", code: "missing_property", path: "id")
      columns = header.map_with_index { |name, position| position == id_column ? nil : csv_field(name.strip) }
      rows = [] of Row
      existing = row_ids.to_set
      csv.each_with_index do |cells, line|
        next if cells.all?(&.strip.empty?)
        id = cells[id_column]?.try(&.strip).presence || raise Error.new("CSV row #{line + 2} has no id", code: "missing_property", path: "id")
        raise Error.new("CSV row #{line + 2} repeats id #{id}", code: "duplicate", actual: id) if rows.any?(&.[0].==(id))
        rows << {id, csv_row(cells, columns, id, replace || !existing.includes?(id) ? Values.new : values(id))}
      end
      if replace
        apply(DataOperation.replace_document(DataEnvelope.new(@schema_id, schema.version, rows: rows).to_json_any))
      else
        apply(rows.map { |(id, values)| existing.includes?(id) ? DataOperation.set_row(id, values) : DataOperation.add_row(id, values) })
      end
      rows.size
    end

    # Writes the cells of one CSV row into *values*: an empty cell removes the field.
    private def csv_row(cells : Array(String), columns : Array(Field?), id : String, values : Values) : Values
      columns.each_with_index do |field, position|
        next unless field
        cell = cells[position]?.try(&.strip) || ""
        if cell.empty?
          values.delete(field.key)
        else
          values[field.key] = csv_value(field, cell, "#{id}.#{field.key}")
        end
      end
      values
    end

    # The table as CSV: an `id` column, then one column per field key.
    # Scalars are written as text, other values as JSON.
    def to_csv : String
      raise Error.new("CSV export needs a table document") unless table?
      fields = schema.fields
      CSV.build do |csv|
        csv.row(["id"] + fields.map(&.key))
        row_ids.each do |id|
          values = values(id)
          csv.row([id] + fields.map { |field| values[field.key]?.try { |value| csv_text(value) } || "" })
        end
      end
    end

    private def csv_field(name : String) : Field
      fields = schema.fields
      fields.find(&.key.==(name)) || fields.find { |field| field.label.try(&.downcase) == name.downcase } ||
        raise Error.new("Unknown CSV column #{name}", code: "unknown_property", path: name,
          expected: "id or one of #{fields.join(", ", &.key)}", actual: name)
    end

    private def csv_value(field : Field, cell : String, path : String) : JSON::Any
      case field.kind
      when .number?
        cell.to_i64?.try { |number| return JSON::Any.new(number) }
        cell.to_f64?.try { |number| return JSON::Any.new(number) }
        raise Error.new("#{path} must be a number: #{cell}", code: "invalid_value", path: path, actual: cell)
      when .boolean?
        case cell.downcase
        when "true", "yes", "1" then JSON::Any.new(true)
        when "false", "no", "0" then JSON::Any.new(false)
        else
          raise Error.new("#{path} must be true or false: #{cell}", code: "invalid_value", path: path, actual: cell)
        end
      when .text?, .asset?, .enum?
        JSON::Any.new(cell)
      else
        begin
          JSON.parse(cell)
        rescue JSON::ParseException
          raise Error.new("#{path} must be JSON for a #{field.kind.label.downcase} field: #{cell}", code: "invalid_value", path: path, actual: cell)
        end
      end
    end

    private def csv_text(value : JSON::Any) : String
      case raw = value.raw
      when String then raw
      when Nil    then ""
      when Int64, Float64, Bool
        raw.to_s
      else
        value.to_json
      end
    end

    private def load(envelope : DataEnvelope) : Tuple(Values?, Array(Row)?)
      if rows = envelope.rows
        {nil, rows.map { |(id, values)| {id, @registry.upgrade_data(@schema_id, envelope.schema_version, values, location(id))} }}
      else
        {@registry.upgrade_data(@schema_id, envelope.schema_version, record(envelope.value), "value"), nil}
      end
    end

    private def apply_one(operation : DataOperation, value : Values?, rows : Array(Row)?) : Tuple(Values?, Array(Row)?)
      case operation.op
      in .set?
        values = lookup(value, rows, operation.row)
        values[required(operation.key, "key")] = operation.value || raise Error.new("set needs a value", code: "invalid_json")
      in .unset?
        lookup(value, rows, operation.row).delete(required(operation.key, "key"))
      in .set_row?
        values = lookup(value, rows, operation.row)
        values.clear
        values.merge!(object(operation.value, "set_row"))
      in .add_row?, .remove_row?, .move_row?, .rename_row?
        edit_rows(operation, table_rows(rows))
      in .replace_document?
        envelope = DataEnvelope.parse(operation.value || raise Error.new("replace_document needs a value", code: "invalid_json"))
        if envelope.schema != @schema_id
          raise Error.new("Expected #{@schema_id} data, found #{envelope.schema}", code: "invalid_value", expected: @schema_id, actual: envelope.schema)
        end
        return load(envelope)
      end
      {value, rows}
    end

    # Applies a row operation (`add_row`, `remove_row`, `move_row` or `rename_row`) to *list*.
    private def edit_rows(operation : DataOperation, list : Array(Row)) : Nil
      row = required(operation.row, "row")
      case operation.op
      when .add_row?
        unique(list, row)
        list.insert(index_in(list, operation.index || list.size), {row, operation.value ? object(operation.value, "add_row") : Values.new})
      when .remove_row?
        list.delete_at(position(list, row))
      when .move_row?
        entry = list.delete_at(position(list, row))
        list.insert(index_in(list, operation.index || raise Error.new("move_row needs an index", code: "invalid_json")), entry)
      else
        at = position(list, row)
        id = required(operation.id, "id")
        unique(list, id)
        list[at] = {id, list[at][1]}
      end
    end

    private def unique(list : Array(Row), id : String) : Nil
      raise Error.new("Row #{id} already exists", code: "duplicate", path: "rows.#{id}", actual: id) if list.any?(&.[0].==(id))
    end

    private def index_in(list : Array(Row), index : Int32) : Int32
      raise Error.new("Row index #{index} is out of range", code: "out_of_range") unless 0 <= index <= list.size
      index
    end

    private def lookup(value : Values?, rows : Array(Row)?, row : String?) : Values
      if list = rows
        id = row || raise Error.new("Name the row to edit in a table", code: "missing_property", path: "row")
        list.find(&.[0].==(id)).try(&.[1]) || raise Error.new("Unknown row #{id}", code: "unknown_row", path: "rows.#{id}", actual: id)
      else
        raise Error.new("A record document has no rows", code: "invalid_json", actual: row) if row
        record(value)
      end
    end

    private def record(value : Values?) : Values
      value || raise Error.new("A table document has no single record; name a row", code: "missing_property", path: "row")
    end

    private def table_rows(rows : Array(Row)?) : Array(Row)
      rows || raise Error.new("A record document has no rows", code: "invalid_json")
    end

    private def position(list : Array(Row), id : String) : Int32
      list.index(&.[0].==(id)) || raise Error.new("Unknown row #{id}", code: "unknown_row", path: "rows.#{id}", actual: id)
    end

    private def required(text : String?, name : String) : String
      text.presence || raise Error.new("The operation needs a #{name}", code: "missing_property", path: name)
    end

    private def object(value : JSON::Any?, op : String) : Values
      value.try(&.as_h?).try(&.dup) || raise Error.new("#{op} needs an object of field values", code: "invalid_json")
    end

    private def validate(value : Values?, rows : Array(Row)?) : Nil
      if list = rows
        list.each do |(id, values)|
          raise Error.new("Row IDs can't be empty", code: "invalid_value", path: "rows") if id.empty?
          @registry.data_values(@schema_id, values, location(id))
        end
      else
        @registry.data_values(@schema_id, record(value), "value")
      end
    end

    private def location(row : String?) : String
      row ? "rows.#{row}" : "value"
    end

    private def copy(value : Values?, rows : Array(Row)?) : Tuple(Values?, Array(Row)?)
      {value.try(&.dup), rows.try(&.map { |(id, values)| {id, values.dup} })}
    end

    private def envelope(value : Values?, rows : Array(Row)?) : DataEnvelope
      version = schema.version
      if list = rows
        DataEnvelope.new(@schema_id, version, rows: list)
      else
        DataEnvelope.new(@schema_id, version, value: record(value))
      end
    end

    private def commit(value : Values?, rows : Array(Row)?) : Nil
      before = tree
      @value, @rows = value, rows
      return if tree == before
      @undo << before
      @undo.shift if @undo.size > HISTORY_LIMIT
      @redo.clear
      @revision += 1
    end

    private def replay(from : Array(JSON::Any), to : Array(JSON::Any)) : Bool
      snapshot = from.pop? || return false
      to << tree
      @value, @rows = load(DataEnvelope.parse(snapshot))
      @revision += 1
      true
    end
  end
end
