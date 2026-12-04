require "./data"
require "./data_formulas"
require "./asset_document"

module Garnet::SceneData
  # One serializable edit of a `DataDocument`, the data-asset counterpart of
  # `Operation`. The editor, MCP agents and tests submit the same edits (see
  # `JSONSchema.data_operations`).
  #
  # | `op`                 | Fields                                                   |
  # |----------------------|----------------------------------------------------------|
  # | `set`                | `key value`, and `row` in a table                        |
  # | `unset`              | `key`, and `row` in a table                              |
  # | `set_row`            | `value` (all field values), and `row` in a table         |
  # | `add_row`            | `row`, optional `value` (field values) `index`           |
  # | `remove_row`         | `row`                                                    |
  # | `move_row`           | `row index`                                              |
  # | `rename_row`         | `row id` (the new row ID)                                |
  # | `replace_document`   | `value` (a whole version 1 data document)                |
  # | `set_many`           | `cells` (`[{"row", "key", "value", "unset?"}]`)          |
  # | `fill`               | `key rows`, optional `series` (`{start, step}`) / `value`|
  # | `set_formula`        | `key formula`                                            |
  # | `clear_formula`      | `key`                                                    |
  # | `set_view`           | `view` (`{name, filter?, sort?, columns?}`)              |
  # | `remove_view`        | `name`                                                   |
  # | `add_note_column`    | `name`                                                   |
  # | `remove_note_column` | `name`                                                   |
  #
  # ```json
  # {"op": "set", "row": "sword", "key": "price", "value": 150, "revision": 3}
  # ```
  #
  # `revision`, when present, must equal `DataDocument#revision` when the batch starts.
  struct DataOperation
    include JSON::Serializable

    # One cell edit inside a `set_many` batch.
    struct CellEdit
      include JSON::Serializable

      getter row : String?
      getter key : String
      getter value : JSON::Any?
      getter? unset : Bool = false

      def initialize(@key : String, @value : JSON::Any? = nil, *, @row : String? = nil, @unset : Bool = false)
      end
    end

    # Arithmetic series parameters for a `fill` operation.
    struct FillSeries
      include JSON::Serializable

      getter start : Float64
      getter step : Float64

      def initialize(@start : Float64, @step : Float64)
      end
    end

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
      SetMany
      Fill
      SetFormula
      ClearFormula
      SetView
      RemoveView
      AddNoteColumn
      RemoveNoteColumn
    end

    getter op : Kind
    # The row ID; omitted for a record document.
    getter row : String?
    # The field key of `set`, `unset`, `fill`, `set_formula`, `clear_formula`.
    getter key : String?
    # A field value, a row's field values or a whole document, depending on `op`.
    getter value : JSON::Any?
    # The position of `add_row` and `move_row`.
    getter index : Int32?
    # The new row ID of `rename_row`.
    getter id : String?
    # Bulk cell edits for `set_many`.
    getter cells : Array(CellEdit)?
    # Target row IDs for `fill`.
    getter rows : Array(String)?
    # Optional arithmetic series for `fill`.
    getter series : FillSeries?
    # Formula expression string for `set_formula`.
    getter formula : String?
    # Saved view definition for `set_view`.
    getter view : DataView?
    # View or note column name for `remove_view`, `add_note_column`, `remove_note_column`.
    getter name : String?
    # The document revision this operation expects, when set.
    property revision : UInt64?

    def initialize(@op : Kind, *, @row = nil, @key = nil, @value = nil, @index = nil, @id = nil,
                   @cells = nil, @rows = nil, @series = nil, @formula = nil, @view = nil,
                   @name = nil, @revision = nil)
    end

    # Parses one operation from JSON.
    def self.parse(source : String | JSON::Any) : self
      from_json(source.is_a?(String) ? source : source.to_json)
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

    # ameba:disable Naming/AccessorMethodName
    def self.set_many(cells : Array(CellEdit)) : self
      new(:set_many, cells: cells)
    end

    def self.fill(key : String, rows : Array(String), *, series : FillSeries? = nil, value : JSON::Any? = nil) : self
      new(:fill, key: key, rows: rows, series: series, value: value)
    end

    def self.set_formula(key : String, formula : String) : self
      new(:set_formula, key: key, formula: formula)
    end

    def self.clear_formula(key : String) : self
      new(:clear_formula, key: key)
    end

    # ameba:disable Naming/AccessorMethodName
    def self.set_view(view : DataView) : self
      new(:set_view, view: view)
    end

    def self.remove_view(name : String) : self
      new(:remove_view, name: name)
    end

    def self.add_note_column(name : String) : self
      new(:add_note_column, name: name)
    end

    def self.remove_note_column(name : String) : self
      new(:remove_note_column, name: name)
    end
  end

  # An editable data asset: one record or a table of rows following a data
  # schema registered with `Registry#register_data`.
  #
  # Supports:
  # - Sparse authored values validated against the schema on every edit
  # - Typed column formulas (`computed`) compiled & evaluated via `Garnet::Expression`
  # - Saved views (`views`) with expression filters, multi-column sorting and column order
  # - Editor-only `notes` columns (stripped on import)
  # - Bulk operations (`set_many`, `fill`), CSV & TSV import/export, TSV block paste, Find & Replace
  # - Full undo/redo history and atomic batch validation
  class DataDocument < AssetDocument
    alias Values = Hash(String, JSON::Any)
    alias Row = Tuple(String, Values)
    alias Notes = Hash(String, Hash(String, String))

    # A match returned by `#find_cells`.
    record SearchMatch, row : String, key : String, value : String

    HISTORY_LIMIT = 200
    NOTE_PREFIX   = "notes."

    getter registry : Registry
    # The asset kind (`"data"` or `"material"`).
    getter kind : String
    # The data schema ID.
    getter schema_id : String
    # Advances on each successful edit, undo and redo.
    getter revision : UInt64 = 0_u64
    # Extra pure expression functions contributed by `DataFunction` plugins.
    property extra_functions : Array(Garnet::Expression::Function) = [] of Garnet::Expression::Function

    @value : Values?
    @rows : Array(Row)?
    @computed = {} of String => String
    @views = [] of DataView
    @notes = Notes.new
    @undo = [] of JSON::Any
    @redo = [] of JSON::Any
    @compiled_revision : UInt64? = nil
    @compiled_formulas : DataFormulas::CompiledFormulas? = nil

    # Parses and validates *source*, upgrading it to the current schema version.
    def initialize(@registry : Registry, source : String | JSON::Any, *, @kind : String = "data",
                   @extra_functions : Array(Garnet::Expression::Function) = [] of Garnet::Expression::Function)
      envelope = DataEnvelope.parse(source)
      @schema_id = envelope.schema
      @value, @rows, @computed, @views, @notes = load(envelope)
      validate_state(@value, @rows, @computed, @views, @notes)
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

    # Map of computed column key => formula expression.
    def computed : Hash(String, String)
      @computed.dup
    end

    # Formula for *key*, or `nil` when *key* is not computed.
    def formula?(key : String) : String?
      @computed[key]?
    end

    # Whether *key* is computed by a column formula.
    def computed?(key : String) : Bool
      @computed.has_key?(key)
    end

    # Saved spreadsheet views in order.
    def views : Array(DataView)
      @views.dup
    end

    # Saved view named *name*, or `nil`.
    def view?(name : String) : DataView?
      @views.find(&.name.==(name))
    end

    # Names of editor-only notes columns in sorted order.
    def note_columns : Array(String)
      @notes.keys.sort!
    end

    # All editor-only note columns as `column -> {row_id -> text}`.
    def notes : Notes
      @notes.transform_values(&.dup)
    end

    # The note text in *column* for *row* (or `""` when empty).
    def note(column : String, row : String) : String
      @notes[column]?.try(&.[row]?) || ""
    end

    # Whether *key* names an editor-only note column (`"notes.<name>"`).
    def self.note_key?(key : String) : String?
      return nil unless key.starts_with?(NOTE_PREFIX)
      name = key.lchop(NOTE_PREFIX)
      name.empty? ? nil : name
    end

    # The authored values of *row* (nil for a record), without defaults or formulas.
    def values(row : String? = nil) : Values
      lookup(@value, @rows, row).dup
    end

    # The values of *row* with defaults filled in and `computed` formulas evaluated,
    # as games load them.
    def resolved(row : String? = nil, *,
                 active_lookups : Set(String) = Set(String).new,
                 problems : Array(DataProblem)? = nil) : Values
      base = resolved_authored(row)
      return base if @computed.empty?
      compiled = compiled_formulas(active_lookups)
      DataFormulas.evaluate_row(schema, compiled, row || "value", base, problems)
      base
    end

    # Resolves every row with formulas evaluated and strips `computed`, `views`,
    # and `notes` to produce the runtime artifact envelope. Raises `Error` if
    # any formula fails to evaluate or produces an out-of-range/invalid value.
    def to_runtime_envelope : DataEnvelope
      if list = @rows
        compiled = @computed.empty? ? nil : DataFormulas.compile_all(@registry, schema, @computed, extra: @extra_functions)
        resolved_rows = list.map do |(id, authored)|
          if comp = compiled
            full = resolved_authored_values(authored, id)
            DataFormulas.evaluate_row(schema, comp, id, full, nil)
            @registry.data_values(@schema_id, full, location(id))
            merged = authored.dup
            comp.order.each do |key|
              if val = full[key]?
                merged[key] = val
              end
            end
            {id, merged}
          else
            {id, authored.dup}
          end
        end
        DataEnvelope.new(@schema_id, schema.version, rows: resolved_rows)
      else
        authored = record(@value)
        if @computed.empty?
          DataEnvelope.new(@schema_id, schema.version, value: authored.dup)
        else
          comp = DataFormulas.compile_all(@registry, schema, @computed, extra: @extra_functions)
          full = resolved_authored_values(authored, nil)
          DataFormulas.evaluate_row(schema, comp, "value", full, nil)
          @registry.data_values(@schema_id, full, "value")
          merged = authored.dup
          comp.order.each do |key|
            if val = full[key]?
              merged[key] = val
            end
          end
          DataEnvelope.new(@schema_id, schema.version, value: merged)
        end
      end
    end

    # Collects all validation, formula, reference, and linter problems for this document.
    def problems(*, linters : Enumerable(Proc(DataDocument, Array(DataProblem))) = [] of Proc(DataDocument, Array(DataProblem))) : Array(DataProblem)
      found = [] of DataProblem
      compiled = compile_formulas_for_problems(found)
      if list = @rows
        collect_table_problems(list, compiled, found)
      elsif rec = @value
        collect_record_problems(rec, compiled, found)
      end
      linters.each { |linter| found.concat(linter.call(self)) }
      found
    end

    private def compile_formulas_for_problems(found : Array(DataProblem)) : DataFormulas::CompiledFormulas?
      return nil if @computed.empty?
      DataFormulas.compile_all(@registry, schema, @computed, extra: @extra_functions)
    rescue ex : Error
      col = ex.path.try(&.lchop("computed."))
      found << DataProblem.new(ex.message || "Formula error", code: ex.domain_code || ex.code,
        severity: :error, source: "formula", key: col)
      nil
    end

    private def collect_table_problems(list : Array(Row), compiled : DataFormulas::CompiledFormulas?, found : Array(DataProblem)) : Nil
      fields = schema.fields
      list.each do |(id, authored)|
        full = safe_resolved_authored(authored, id, found)
        if comp = compiled
          DataFormulas.evaluate_row(schema, comp, id, full, found)
          validate_computed_outputs(comp, id, full, found)
        end
        fields.each { |field| check_live_field_references(field, full[field.key]?, id, field.key, found) }
      end
    end

    private def collect_record_problems(rec : Values, compiled : DataFormulas::CompiledFormulas?, found : Array(DataProblem)) : Nil
      full = safe_resolved_authored(rec, nil, found)
      if comp = compiled
        DataFormulas.evaluate_row(schema, comp, "value", full, found)
      end
    end

    private def safe_resolved_authored(authored : Values, row : String?, found : Array(DataProblem)) : Values
      resolved_authored_values(authored, row)
    rescue ex : Error
      found << problem_from_error(ex, row)
      authored.dup
    end

    private def validate_computed_outputs(comp : DataFormulas::CompiledFormulas, row_id : String,
                                          full : Values, found : Array(DataProblem)) : Nil
      comp.order.each do |key|
        next if found.any? { |item| item.row == row_id && item.key == key }
        field = schema.field?(key) || next
        val = full[key]? || next
        next if !field.required? && val.raw.nil?
        begin
          field.validate(val, "rows.#{row_id}.#{key}")
        rescue ex : Error
          found << DataProblem.new(ex.message || "Invalid computed value", code: ex.code,
            severity: :error, source: "formula", row: row_id, key: key)
        end
      end
    end

    # Queries rows with computed formulas resolved, optionally filtered by an
    # expression, sorted by `sort` specs (`"-price"`, `"id"`), projected to
    # `columns`, and capped at `limit`. If *view* names a saved view, its
    # filter/sort/columns act as defaults.
    def query(*, filter : String? = nil, sort : Array(String)? = nil, columns : Array(String)? = nil,
              limit : Int32? = nil, view : String? = nil) : Array(Row)
      row_list = @rows || raise Error.new("Querying rows requires a table document")
      saved = resolve_saved_view(view)
      eff_filter = filter.nil? ? saved.try(&.filter) : filter.strip.presence
      eff_sort = sort || saved.try(&.sort) || [] of String
      eff_columns = columns || (saved && !saved.columns.empty? ? saved.columns : nil)

      results = filter_table_rows(row_list, eff_filter)
      results = sort_rows(results, eff_sort) unless eff_sort.empty?
      results = limit_rows(results, limit) if limit
      eff_columns ? project_rows(results, eff_columns) : results
    end

    private def resolve_saved_view(name : String?) : DataView?
      return nil unless name
      view?(name) || raise Error.new("Unknown view #{name}", code: "invalid_value", path: "view", actual: name)
    end

    private def filter_table_rows(row_list : Array(Row), filter : String?) : Array(Row)
      filter_prog = filter ? DataFormulas.compile_filter(@registry, schema, filter, extra: @extra_functions) : nil
      row_list.compact_map do |(id, _)|
        row_values = resolved(id)
        next if filter_prog && !DataFormulas.matches_filter?(schema, filter_prog, id, row_values)
        {id, row_values}
      end
    end

    private def limit_rows(results : Array(Row), max : Int32) : Array(Row)
      raise Error.new("limit must be non-negative", code: "out_of_range", path: "limit") if max < 0
      results.first(max)
    end

    private def project_rows(results : Array(Row), cols : Array(String)) : Array(Row)
      results.map do |(id, row_values)|
        projected = Values.new
        cols.each do |col|
          next if col == "id"
          if note_col = DataDocument.note_key?(col)
            projected[col] = JSON::Any.new(note(note_col, id))
          elsif row_values.has_key?(col)
            projected[col] = row_values[col]
          end
        end
        {id, projected}
      end
    end

    # Applies *operations* as one undoable edit and returns the new revision.
    #
    # Raises `Error` and leaves the document unchanged when any operation or
    # the edited document is invalid.
    def apply(operations : Enumerable(DataOperation)) : UInt64
      value, rows, computed, views, notes = copy_state
      operations.each do |operation|
        if (expected = operation.revision) && expected != @revision
          raise Error.new("Data document revision has changed", code: "revision_conflict", expected: expected.to_s, actual: @revision.to_s)
        end
        value, rows, computed, views, notes = apply_one(operation, value, rows, computed, views, notes)
      end
      validate_state(value, rows, computed, views, notes)
      commit(value, rows, computed, views, notes)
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
      validate_state(@value, @rows, @computed, @views, @notes)
    end

    def metadata : Hash(String, JSON::Any)
      meta = {
        "schema" => JSON::Any.new(@schema_id),
        "table"  => JSON::Any.new(table?),
        "rows"   => JSON.parse(row_ids.to_json),
      }
      meta["computed"] = JSON.parse(@computed.keys.sort!.to_json) unless @computed.empty?
      meta["views"] = JSON.parse(@views.map(&.name).to_json) unless @views.empty?
      meta["notes"] = JSON.parse(note_columns.to_json) unless @notes.empty?
      meta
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
      envelope(@value, @rows, @computed, @views, @notes).to_json_any
    end

    # The document as pretty-printed version 1 JSON.
    def to_json : String
      tree.to_pretty_json + "\n"
    end

    # Merges CSV *text* into the table and returns the number of rows read.
    def import_csv(text : String, *, replace : Bool = false) : Int32
      raise Error.new("CSV import needs a table document") unless table?
      csv = CSV.parse(text)
      import_delimited_rows(csv, replace: replace, format_name: "CSV")
    end

    # Merges TSV (tab-separated) *text* into the table and returns the number of rows read.
    def import_tsv(text : String, *, replace : Bool = false) : Int32
      raise Error.new("TSV import needs a table document") unless table?
      rows = parse_tsv_lines(text)
      import_delimited_rows(rows, replace: replace, format_name: "TSV")
    end

    # The table as CSV: an `id` column, then one column per field key (or *columns* in order).
    # Scalars are written as text, other values as JSON.
    def to_csv(columns : Array(String)? = nil, *, include_computed : Bool = false) : String
      raise Error.new("CSV export needs a table document") unless table?
      keys = export_columns(columns)
      CSV.build do |csv|
        csv.row(["id"] + keys)
        row_ids.each do |id|
          row_vals = include_computed ? resolved(id) : values(id)
          csv.row([id] + keys.map { |key| export_cell_text(id, key, row_vals) })
        end
      end
    end

    # The table as TSV (tab-separated), preserving *columns* order.
    def to_tsv(columns : Array(String)? = nil, *, include_computed : Bool = false) : String
      raise Error.new("TSV export needs a table document") unless table?
      keys = export_columns(columns)
      String.build do |io|
        io << (["id"] + keys).join('\t') << '\n'
        row_ids.each do |id|
          row_vals = include_computed ? resolved(id) : values(id)
          cells = [tsv_escape(id)] + keys.map { |key| tsv_escape(export_cell_text(id, key, row_vals)) }
          io << cells.join('\t') << '\n'
        end
      end
    end

    # Pastes a rectangular block of TSV text from the clipboard starting at
    # (*start_row*, *columns*[*start_col_index*]) as a single undoable `set_many` op.
    # Skips computed/read-only columns and returns the number of cells written.
    def paste_tsv(text : String, *, start_row : String, columns : Array(String),
                  start_col_index : Int32 = 0, visible_rows : Array(String)? = nil) : Int32
      raise Error.new("TSV paste needs a table document") unless table?
      row_order = visible_rows || row_ids
      start_row_index = row_order.index(start_row) || raise Error.new("Unknown row #{start_row}", code: "unknown_row", path: "rows.#{start_row}", actual: start_row)
      edits = [] of DataOperation::CellEdit
      parse_tsv_lines(text).each_with_index do |line_cells, r_offset|
        target_row = row_order[start_row_index + r_offset]? || break
        line_cells.each_with_index do |raw_cell, c_offset|
          col_key = columns[start_col_index + c_offset]? || break
          if edit = build_paste_edit(target_row, col_key, raw_cell.strip)
            edits << edit
          end
        end
      end
      return 0 if edits.empty?
      apply(DataOperation.set_many(edits))
      edits.size
    end

    private def build_paste_edit(target_row : String, col_key : String, cell : String) : DataOperation::CellEdit?
      return nil if col_key == "id" || computed?(col_key)
      if DataDocument.note_key?(col_key)
        return cell.empty? ? DataOperation::CellEdit.new(col_key, row: target_row, unset: true) : DataOperation::CellEdit.new(col_key, JSON::Any.new(cell), row: target_row)
      end
      field = schema.field?(col_key) || return nil
      return nil if field.read_only?
      return DataOperation::CellEdit.new(col_key, row: target_row, unset: true) if cell.empty?
      DataOperation::CellEdit.new(col_key, csv_value(field, cell, "#{target_row}.#{col_key}"), row: target_row)
    end

    # Searches for *query* across *column* (or all editable columns + notes when nil).
    def find_cells(query : String, *, column : String? = nil, case_sensitive : Bool = false,
                   rows : Array(String)? = nil) : Array(SearchMatch)
      raise Error.new("Find requires a table document") unless table?
      return [] of SearchMatch if query.empty?
      needle = case_sensitive ? query : query.downcase
      target_rows = rows || row_ids
      target_cols = column ? [column] : (schema.fields.map(&.key) + note_columns.map { |name| "#{NOTE_PREFIX}#{name}" })
      matches = [] of SearchMatch
      target_rows.each do |id|
        row_vals = resolved(id)
        target_cols.each do |col_key|
          text = export_cell_text(id, col_key, row_vals)
          haystack = case_sensitive ? text : text.downcase
          matches << SearchMatch.new(id, col_key, text) if haystack.includes?(needle)
        end
      end
      matches
    end

    # Replaces occurrences of *query* with *replacement* in *column* (or all editable
    # columns when nil), or only in cell *only* (`{row, key}`), as one undoable `set_many` op.
    def replace_cells(query : String, replacement : String, *, column : String? = nil,
                      case_sensitive : Bool = false, rows : Array(String)? = nil,
                      only : Tuple(String, String)? = nil) : Int32
      raise Error.new("Replace requires a table document") unless table?
      return 0 if query.empty?
      matches = find_cells(query, column: column, case_sensitive: case_sensitive, rows: rows)
      if target = only
        matches.select! { |match| match.row == target[0] && match.key == target[1] }
      end
      regex = Regex.new(Regex.escape(query), case_sensitive ? Regex::Options::None : Regex::Options::IGNORE_CASE)
      edits = matches.compact_map { |match| build_replace_edit(match, regex, replacement) }
      return 0 if edits.empty?
      apply(DataOperation.set_many(edits))
      edits.size
    end

    private def build_replace_edit(match : SearchMatch, regex : Regex, replacement : String) : DataOperation::CellEdit?
      return nil if match.key == "id" || computed?(match.key)
      replaced = match.value.gsub(regex, replacement)
      return nil if replaced == match.value
      return build_note_replace_edit(match.row, match.key, replaced) if DataDocument.note_key?(match.key)
      field = schema.field?(match.key) || return nil
      return nil if field.read_only?
      build_field_replace_edit(match.row, field, replaced)
    end

    private def build_note_replace_edit(row : String, key : String, replaced : String) : DataOperation::CellEdit
      replaced.empty? ? DataOperation::CellEdit.new(key, row: row, unset: true) : DataOperation::CellEdit.new(key, JSON::Any.new(replaced), row: row)
    end

    private def build_field_replace_edit(row : String, field : Field, replaced : String) : DataOperation::CellEdit
      if replaced.empty? && !field.kind.text? && (!field.required? || !field.default.nil?)
        return DataOperation::CellEdit.new(field.key, row: row, unset: true)
      end
      parsed = field.kind.text? ? JSON::Any.new(replaced) : csv_value(field, replaced, "#{row}.#{field.key}")
      DataOperation::CellEdit.new(field.key, parsed, row: row)
    end

    private def export_columns(columns : Array(String)?) : Array(String)
      if cols = columns
        cols.reject(&.==("id"))
      else
        schema.fields.map(&.key) + note_columns.map { |name| "#{NOTE_PREFIX}#{name}" }
      end
    end

    private def export_cell_text(row_id : String, key : String, row_vals : Values) : String
      if note_col = DataDocument.note_key?(key)
        note(note_col, row_id)
      else
        row_vals[key]?.try { |value| csv_text(value) } || ""
      end
    end

    private def import_delimited_rows(grid : Array(Array(String)), *, replace : Bool, format_name : String) : Int32
      header = grid.shift? || raise Error.new("The #{format_name} file is empty", code: "invalid_json")
      id_column = header.index { |name| name.strip.downcase == "id" } ||
                  raise Error.new("The #{format_name} header needs an id column", code: "missing_property", path: "id")
      columns = parse_delimited_columns(header, id_column, format_name)
      rows = [] of Row
      note_edits = [] of DataOperation::CellEdit
      existing = row_ids.to_set
      grid.each_with_index do |cells, line|
        next if cells.all?(&.strip.empty?)
        id = cells[id_column]?.try(&.strip).presence ||
             raise Error.new("#{format_name} row #{line + 2} has no id", code: "missing_property", path: "id")
        raise Error.new("#{format_name} row #{line + 2} repeats id #{id}", code: "duplicate", actual: id) if rows.any?(&.[0].==(id))
        base = replace || !existing.includes?(id) ? Values.new : values(id)
        rows << {id, delimited_row(cells, columns, id, base, note_edits)}
      end
      apply(delimited_import_ops(rows, note_edits, existing, replace))
      rows.size
    end

    private def parse_delimited_columns(header : Array(String), id_column : Int32, format_name : String) : Array(Field | String | Nil)
      header.map_with_index do |name, position|
        if position == id_column
          nil
        elsif note_col = DataDocument.note_key?(name.strip)
          note_col
        else
          csv_field(name.strip, format_name)
        end
      end
    end

    private def delimited_import_ops(rows : Array(Row), note_edits : Array(DataOperation::CellEdit),
                                     existing : Set(String), replace : Bool) : Array(DataOperation)
      ops = if replace
              env = DataEnvelope.new(@schema_id, schema.version, rows: rows, computed: @computed, views: @views, notes: Notes.new)
              [DataOperation.replace_document(env.to_json_any)]
            else
              rows.map { |(id, row_values)| existing.includes?(id) ? DataOperation.set_row(id, row_values) : DataOperation.add_row(id, row_values) }
            end
      ops << DataOperation.set_many(note_edits) unless note_edits.empty?
      ops
    end

    private def delimited_row(cells : Array(String), columns : Array(Field | String | Nil), id : String,
                              values : Values, note_edits : Array(DataOperation::CellEdit)) : Values
      columns.each_with_index do |col, position|
        next unless col
        cell = cells[position]?.try(&.strip) || ""
        case col
        when String
          key = "#{NOTE_PREFIX}#{col}"
          note_edits << (cell.empty? ? DataOperation::CellEdit.new(key, row: id, unset: true) : DataOperation::CellEdit.new(key, JSON::Any.new(cell), row: id))
        when Field
          next if computed?(col.key)
          if cell.empty?
            values.delete(col.key)
          else
            values[col.key] = csv_value(col, cell, "#{id}.#{col.key}")
          end
        end
      end
      values
    end

    private def parse_tsv_lines(text : String) : Array(Array(String))
      lines = text.gsub("\r\n", "\n").split('\n')
      while !lines.empty? && lines.last.empty?
        lines.pop
      end
      lines.map do |line|
        line.split('\t').map { |cell| tsv_unescape(cell) }
      end
    end

    private def tsv_escape(text : String) : String
      text.gsub("\\", "\\\\").gsub("\t", "\\t").gsub("\n", "\\n").gsub("\r", "\\r")
    end

    private def tsv_unescape(text : String) : String
      return text unless text.includes?('\\')
      String.build do |io|
        i = 0
        while i < text.size
          ch = text[i]
          if ch == '\\' && i + 1 < text.size
            nxt = text[i + 1]
            case nxt
            when 't'  then io << '\t'; i += 2; next
            when 'n'  then io << '\n'; i += 2; next
            when 'r'  then io << '\r'; i += 2; next
            when '\\' then io << '\\'; i += 2; next
            end
          end
          io << ch
          i += 1
        end
      end
    end

    private def csv_field(name : String, format_name : String = "CSV") : Field
      fields = schema.fields
      fields.find(&.key.==(name)) || fields.find { |field| field.label.try(&.downcase) == name.downcase } ||
        raise Error.new("Unknown #{format_name} column #{name}", code: "unknown_property", path: name,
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

    private def compiled_formulas(active_lookups : Set(String)) : DataFormulas::CompiledFormulas
      if active_lookups.empty? && @compiled_revision == @revision && (cached = @compiled_formulas)
        return cached
      end
      compiled = DataFormulas.compile_all(@registry, schema, @computed, extra: @extra_functions, active_lookups: active_lookups)
      if active_lookups.empty?
        @compiled_formulas = compiled
        @compiled_revision = @revision
      end
      compiled
    end

    private def resolved_authored(row : String?) : Values
      resolved_authored_values(values(row), row)
    end

    private def resolved_authored_values(authored : Values, row : String?) : Values
      if @computed.empty?
        @registry.data_values(@schema_id, authored, location(row))
      else
        # Supply temporary defaults for computed-only required fields during base validation.
        checked = authored.dup
        placeholders = [] of String
        schema.fields.each do |field|
          next unless @computed.has_key?(field.key)
          next if checked.has_key?(field.key) || !field.required? || !field.default.nil?
          checked[field.key] = placeholder_value(field)
          placeholders << field.key
        end
        resolved = @registry.data_values(@schema_id, checked, location(row))
        placeholders.each { |key| resolved.delete(key) }
        resolved
      end
    end

    private def placeholder_value(field : Field) : JSON::Any
      case field.kind
      when .boolean? then JSON::Any.new(false)
      when .number?  then JSON::Any.new(field.minimum || 0.0)
      when .enum?    then JSON::Any.new(field.options.try(&.first?) || "")
      when .vector2? then JSON::Any.new([JSON::Any.new(0.0), JSON::Any.new(0.0)])
      when .vector3? then JSON::Any.new([JSON::Any.new(0.0), JSON::Any.new(0.0), JSON::Any.new(0.0)])
      when .color?   then JSON::Any.new([JSON::Any.new(1.0), JSON::Any.new(1.0), JSON::Any.new(1.0), JSON::Any.new(1.0)])
      when .array?   then JSON::Any.new([] of JSON::Any)
      else                JSON::Any.new("")
      end
    end

    private def check_live_field_references(field : Field, val : JSON::Any?, row_id : String, key : String,
                                            problems : Array(DataProblem)) : Nil
      return if val.nil? || val.raw.nil?
      case field.kind
      when .data_reference? then check_live_data_reference(field, val, row_id, key, problems)
      when .text?           then check_live_enum_table(field, val, row_id, key, problems)
      when .array?
        elem = field.element || return
        val.as_a?.try &.each { |item| check_live_field_references(elem, item, row_id, key, problems) }
      when .record?
        val.as_h?.try { |nested| field.fields.each { |child| check_live_field_references(child, nested[child.key]?, row_id, key, problems) } }
      end
    end

    private def check_live_data_reference(field : Field, val : JSON::Any, row_id : String, key : String,
                                          problems : Array(DataProblem)) : Nil
      entry = val.as_h? || return
      table = entry["table"]?.try(&.as_s?) || return
      target_row = entry["row"]?.try(&.as_s?) || return
      envelope = @registry.find_data_envelope(table)
      unless envelope
        if !@registry.data_table_lookup.nil? || !@registry.asset_database.nil?
          problems << DataProblem.new("Missing target table #{table}", code: "invalid_value",
            severity: :error, source: "reference", row: row_id, key: key)
        end
        return
      end
      check_live_reference_target(field, envelope, table, target_row, row_id, key, problems)
    end

    private def check_live_reference_target(field : Field, envelope : DataEnvelope, table : String, target_row : String,
                                            row_id : String, key : String, problems : Array(DataProblem)) : Nil
      rows = envelope.rows
      unless rows
        problems << DataProblem.new("#{table} is not a table", code: "invalid_value",
          severity: :error, source: "reference", row: row_id, key: key)
        return
      end
      if (expected = field.reference_type) && !expected.empty? && envelope.schema != expected
        problems << DataProblem.new("#{table} has schema #{envelope.schema}, expected #{expected}",
          code: "invalid_value", severity: :error, source: "reference", row: row_id, key: key)
      elsif !rows.any?(&.[0].==(target_row))
        problems << DataProblem.new("Missing row #{target_row} in table #{table}", code: "unknown_row",
          severity: :error, source: "reference", row: row_id, key: key)
      end
    end

    private def check_live_enum_table(field : Field, val : JSON::Any, row_id : String, key : String,
                                      problems : Array(DataProblem)) : Nil
      enum_table = field.enum_table || return
      option = val.as_s? || return
      return if option.empty?
      rows = @registry.find_data_envelope(enum_table).try(&.rows) || return
      unless rows.any?(&.[0].==(option))
        problems << DataProblem.new("#{option} is not in enum table #{enum_table}", code: "invalid_value",
          severity: :error, source: "reference", row: row_id, key: key)
      end
    end

    private def problem_from_error(ex : Error, row_id : String?) : DataProblem
      key = nil.as(String?)
      if (path = ex.path) && row_id && path.starts_with?("rows.#{row_id}.")
        key = path.lchop("rows.#{row_id}.").split('.').first?
      end
      DataProblem.new(ex.message || "Validation error", code: ex.domain_code || ex.code,
        severity: :error, source: "validation", row: row_id, key: key)
    end

    private def sort_rows(rows : Array(Row), specs : Array(String)) : Array(Row)
      parsed = specs.map do |spec|
        if spec.starts_with?('-')
          {spec[1..], -1}
        elsif spec.starts_with?('+')
          {spec[1..], 1}
        else
          {spec, 1}
        end
      end
      rows.sort do |(id_a, vals_a), (id_b, vals_b)|
        cmp = 0
        parsed.each do |(key, dir)|
          cmp = if key == "id"
                  id_a <=> id_b
                elsif note_col = DataDocument.note_key?(key)
                  note(note_col, id_a) <=> note(note_col, id_b)
                else
                  compare_json(vals_a[key]?, vals_b[key]?)
                end
          cmp *= dir
          break if cmp != 0
        end
        cmp
      end
    end

    private def compare_json(lhs : JSON::Any?, rhs : JSON::Any?) : Int32
      left_nil = lhs.nil? || lhs.raw.nil?
      right_nil = rhs.nil? || rhs.raw.nil?
      return 0 if left_nil && right_nil
      return left_nil ? 1 : -1 if left_nil || right_nil
      compare_present_json(lhs.as(JSON::Any), rhs.as(JSON::Any))
    end

    private def compare_present_json(lhs : JSON::Any, rhs : JSON::Any) : Int32
      if (na = Properties.number(lhs)) && (nb = Properties.number(rhs))
        return (na <=> nb) || 0
      end
      compare_non_numeric(lhs, rhs)
    end

    private def compare_non_numeric(lhs : JSON::Any, rhs : JSON::Any) : Int32
      ra, rb = lhs.raw, rhs.raw
      if ra.is_a?(Bool) && rb.is_a?(Bool)
        return (ra ? 1 : 0) <=> (rb ? 1 : 0)
      end
      sa = ra.is_a?(String) ? ra : lhs.to_json
      sb = rb.is_a?(String) ? rb : rhs.to_json
      ci = sa.downcase <=> sb.downcase
      ci == 0 ? (sa <=> sb) : ci
    end

    private def load(envelope : DataEnvelope) : Tuple(Values?, Array(Row)?, Hash(String, String), Array(DataView), Notes)
      computed = envelope.computed.dup
      views = envelope.views.dup
      notes = envelope.notes.transform_values(&.dup)
      if rows = envelope.rows
        upgraded = rows.map { |(id, values)| {id, @registry.upgrade_data(@schema_id, envelope.schema_version, values, location(id))} }
        {nil, upgraded, computed, views, notes}
      else
        {@registry.upgrade_data(@schema_id, envelope.schema_version, record(envelope.value), "value"), nil, computed, views, notes}
      end
    end

    private def apply_one(operation : DataOperation, value : Values?, rows : Array(Row)?,
                          computed : Hash(String, String), views : Array(DataView), notes : Notes) : Tuple(Values?, Array(Row)?, Hash(String, String), Array(DataView), Notes)
      case operation.op
      when .replace_document?
        envelope = DataEnvelope.parse(operation.value || raise Error.new("replace_document needs a value", code: "invalid_json"))
        if envelope.schema != @schema_id
          raise Error.new("Expected #{@schema_id} data, found #{envelope.schema}", code: "invalid_value", expected: @schema_id, actual: envelope.schema)
        end
        return load(envelope)
      when .set?, .unset?, .set_row?, .set_many?, .fill?
        apply_value_op(operation, value, rows, notes)
      when .add_row?, .remove_row?, .move_row?, .rename_row?
        edit_rows(operation, table_rows(rows), notes)
      else
        apply_meta_op(operation, computed, views, notes)
      end
      {value, rows, computed, views, notes}
    end

    private def apply_value_op(operation : DataOperation, value : Values?, rows : Array(Row)?, notes : Notes) : Nil
      case operation.op
      when .set?
        val = operation.value || raise Error.new("set needs a value", code: "invalid_json")
        apply_cell_set(value, rows, notes, operation.row, required(operation.key, "key"), val)
      when .unset?
        apply_cell_unset(value, rows, notes, operation.row, required(operation.key, "key"))
      when .set_row?
        values = lookup(value, rows, operation.row)
        values.clear
        values.merge!(object(operation.value, "set_row"))
      when .set_many?
        apply_set_many(operation, value, rows, notes)
      when .fill?
        apply_fill(operation, table_rows(rows), notes)
      end
    end

    private def apply_set_many(operation : DataOperation, value : Values?, rows : Array(Row)?, notes : Notes) : Nil
      edits = operation.cells || raise Error.new("set_many needs a cells array", code: "missing_property", path: "cells")
      edits.each do |cell|
        if !cell.unset? && (cell_val = cell.value)
          apply_cell_set(value, rows, notes, cell.row, cell.key, cell_val)
        else
          apply_cell_unset(value, rows, notes, cell.row, cell.key)
        end
      end
    end

    private def apply_meta_op(operation : DataOperation, computed : Hash(String, String), views : Array(DataView), notes : Notes) : Nil
      case operation.op
      when .set_formula?
        computed[required(operation.key, "key")] = required(operation.formula, "formula")
      when .clear_formula?
        computed.delete(required(operation.key, "key"))
      when .set_view?
        view = operation.view || raise Error.new("set_view needs a view object", code: "missing_property", path: "view")
        if existing = views.index(&.name.==(view.name))
          views[existing] = view
        else
          views << view
        end
      when .remove_view?
        views.reject!(&.name.==(required(operation.name, "name")))
      when .add_note_column?
        name = required(operation.name, "name").strip
        raise Error.new("Note column name cannot be empty", code: "invalid_value", path: "name") if name.empty?
        notes[name] ||= {} of String => String
      when .remove_note_column?
        notes.delete(required(operation.name, "name"))
      end
    end

    private def apply_cell_set(value : Values?, rows : Array(Row)?, notes : Notes, row : String?, key : String, val : JSON::Any) : Nil
      if note_col = DataDocument.note_key?(key)
        row_id = row || (table? ? raise Error.new("Name the row to edit in a table", code: "missing_property", path: "row") : "value")
        lookup(value, rows, row) # verifies row exists
        text = val.as_s? || val.to_json
        (notes[note_col] ||= {} of String => String)[row_id] = text
      else
        lookup(value, rows, row)[key] = val
      end
    end

    private def apply_cell_unset(value : Values?, rows : Array(Row)?, notes : Notes, row : String?, key : String) : Nil
      if note_col = DataDocument.note_key?(key)
        row_id = row || (table? ? raise Error.new("Name the row to edit in a table", code: "missing_property", path: "row") : "value")
        lookup(value, rows, row)
        notes[note_col]?.try(&.delete(row_id))
      else
        lookup(value, rows, row).delete(key)
      end
    end

    private def apply_fill(operation : DataOperation, list : Array(Row), notes : Notes) : Nil
      key = required(operation.key, "key")
      target_rows = operation.rows || raise Error.new("fill needs a rows array", code: "missing_property", path: "rows")
      return if target_rows.empty?
      if series = operation.series
        apply_fill_series(list, notes, key, target_rows, series)
      elsif explicit = operation.value
        target_rows.each { |row_id| apply_cell_set(nil, list, notes, row_id, key, explicit) }
      else
        apply_fill_down(list, notes, key, target_rows)
      end
    end

    private def apply_fill_series(list : Array(Row), notes : Notes, key : String, target_rows : Array(String),
                                  series : DataOperation::FillSeries) : Nil
      whole = series.start == series.start.trunc && series.step == series.step.trunc
      target_rows.each_with_index do |row_id, idx|
        num = series.start + series.step * idx
        val = whole ? JSON::Any.new(num.to_i64) : JSON::Any.new(num)
        apply_cell_set(nil, list, notes, row_id, key, val)
      end
    end

    private def apply_fill_down(list : Array(Row), notes : Notes, key : String, target_rows : Array(String)) : Nil
      source_id = target_rows.first
      source_val = if note_col = DataDocument.note_key?(key)
                     notes[note_col]?.try(&.[source_id]?).try { |text| JSON::Any.new(text) }
                   else
                     lookup(nil, list, source_id)[key]?
                   end
      target_rows[1..].each do |row_id|
        if source_val
          apply_cell_set(nil, list, notes, row_id, key, source_val)
        else
          apply_cell_unset(nil, list, notes, row_id, key)
        end
      end
    end

    # Applies a row operation (`add_row`, `remove_row`, `move_row` or `rename_row`) to *list*.
    private def edit_rows(operation : DataOperation, list : Array(Row), notes : Notes) : Nil
      row = required(operation.row, "row")
      case operation.op
      when .add_row?
        unique(list, row)
        list.insert(index_in(list, operation.index || list.size), {row, operation.value ? object(operation.value, "add_row") : Values.new})
      when .remove_row?
        list.delete_at(position(list, row))
        notes.each_value(&.delete(row))
      when .move_row?
        entry = list.delete_at(position(list, row))
        list.insert(index_in(list, operation.index || raise Error.new("move_row needs an index", code: "invalid_json")), entry)
      else
        at = position(list, row)
        id = required(operation.id, "id")
        unique(list, id)
        list[at] = {id, list[at][1]}
        notes.each_value do |cells|
          if existing = cells.delete(row)
            cells[id] = existing
          end
        end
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

    private def validate_state(value : Values?, rows : Array(Row)?, computed : Hash(String, String),
                               views : Array(DataView), notes : Notes) : Nil
      unless computed.empty?
        DataFormulas.compile_all(@registry, schema, computed, extra: @extra_functions)
      end
      views.each do |view|
        if filter = view.filter
          DataFormulas.compile_filter(@registry, schema, filter, path: "views.#{view.name}.filter", extra: @extra_functions)
        end
        view.sort.each do |spec|
          col = spec.lstrip("-+")
          next if col == "id" || schema.field?(col) || DataDocument.note_key?(col)
          raise Error.new("Unknown sort column #{col} in view #{view.name}", code: "unknown_property",
            path: "views.#{view.name}.sort", actual: col)
        end
        view.columns.each do |col|
          next if col == "id" || schema.field?(col) || DataDocument.note_key?(col)
          raise Error.new("Unknown column #{col} in view #{view.name}", code: "unknown_property",
            path: "views.#{view.name}.columns", actual: col)
        end
      end
      if list = rows
        list.each do |(id, row_values)|
          raise Error.new("Row IDs can't be empty", code: "invalid_value", path: "rows") if id.empty?
          validate_row_authored(row_values, location(id), computed)
        end
      else
        validate_row_authored(record(value), "value", computed)
      end
    end

    private def validate_row_authored(authored : Values, loc : String, computed : Hash(String, String)) : Nil
      if computed.empty?
        @registry.data_values(@schema_id, authored, loc)
      else
        checked = authored.dup
        schema.fields.each do |field|
          next unless computed.has_key?(field.key)
          next if checked.has_key?(field.key) || !field.required? || !field.default.nil?
          checked[field.key] = placeholder_value(field)
        end
        @registry.data_values(@schema_id, checked, loc)
      end
    end

    private def location(row : String?) : String
      row ? "rows.#{row}" : "value"
    end

    private def copy_state : Tuple(Values?, Array(Row)?, Hash(String, String), Array(DataView), Notes)
      {
        @value.try(&.dup),
        @rows.try(&.map { |(id, values)| {id, values.dup} }),
        @computed.dup,
        @views.dup,
        @notes.transform_values(&.dup),
      }
    end

    private def envelope(value : Values?, rows : Array(Row)?, computed : Hash(String, String),
                         views : Array(DataView), notes : Notes) : DataEnvelope
      version = schema.version
      if list = rows
        DataEnvelope.new(@schema_id, version, rows: list, computed: computed, views: views, notes: notes)
      else
        DataEnvelope.new(@schema_id, version, value: record(value), computed: computed, views: views, notes: notes)
      end
    end

    private def commit(value : Values?, rows : Array(Row)?, computed : Hash(String, String),
                       views : Array(DataView), notes : Notes) : Nil
      before = tree
      @value, @rows, @computed, @views, @notes = value, rows, computed, views, notes
      @compiled_revision = nil
      @compiled_formulas = nil
      return if tree == before
      @undo << before
      @undo.shift if @undo.size > HISTORY_LIMIT
      @redo.clear
      @revision += 1
    end

    private def replay(from : Array(JSON::Any), to : Array(JSON::Any)) : Bool
      snapshot = from.pop? || return false
      to << tree
      @value, @rows, @computed, @views, @notes = load(DataEnvelope.parse(snapshot))
      @compiled_revision = nil
      @compiled_formulas = nil
      @revision += 1
      true
    end
  end
end
