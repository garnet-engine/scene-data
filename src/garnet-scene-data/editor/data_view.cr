require "./workspace"

# The Data mode's view: the project's data assets, a grid of the open
# table's rows (or the open record), and an editor for the selected row.
#
# Edits go through `SceneData::DataDocument#apply`, the same operations
# the MCP tools take, so they validate, undo and save the same way.
class Garnet::Editor::Workspace
  # Cells longer than this are shortened in the grid.
  DATA_CELL_LIMIT = 24

  @data_view : Entity?
  @data_assets_panel : Entity?
  @data_grid : Entity?
  @data_editor : Entity?
  @data_open : String?
  @data_row : String?
  @data_seen : Tuple(String?, String?, UInt64, Int32)?
  @data_inputs = {} of Symbol => U::TextField
  @data_create_schema : String?
  @data_create_table = true

  # The open data asset's reference, if any.
  def data_open : String?
    @data_open
  end

  # The selected row of the open table, if any.
  def data_row : String?
    @data_row
  end

  # The Data mode's root view, built once.
  def data_workspace : Entity
    @data_view ||= begin
      assets = list
      grid = list
      editor = list
      @data_assets_panel, @data_grid, @data_editor = assets, grid, editor
      side = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(320_f32), min_height: 0_f32, shrink: 0_f32)))
      side << U::BoxStyle.new(fill: :surface, left: U::Border.new(1_f32, :border))
      side << editor
      browser = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(220_f32), min_height: 0_f32, shrink: 0_f32)))
      browser << U::BoxStyle.new(fill: :surface, right: U::Border.new(1_f32, :border))
      browser << assets
      root = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
        basis: L::Length.points(0_f32))))
      root << browser
      root << grid
      root << side
      root
    end
  end

  # Opens data asset *id* in the Data mode and selects its first row.
  def open_data(id : String) : Nil
    session = data_session
    file = session.data(id)
    @data_open = file.reference
    @data_row = file.document.row_ids.first?
    @data_seen = nil
  end

  # Selects row *id* of the open table.
  def select_data_row(id : String?) : Nil
    @data_row = id
    @data_seen = nil
  end

  # The open data asset, if any.
  def data_file : E::DataFile?
    reference = @data_open || return
    session = @project_session || return
    session.data_ids.includes?(reference) ? session.data(reference) : nil
  end

  # Rebuilds the view when the assets, the open document or the selection changed.
  def refresh_data_view : Nil
    data_workspace
    session = @project_session
    file = data_file
    @data_open = nil if file.nil?
    seen = {@data_open, @data_row, file.try(&.document.revision) || 0_u64, session.try(&.data_assets.size) || -1}
    return if seen == @data_seen
    @data_seen = seen
    build_data_assets(session)
    build_data_grid(file)
    build_data_editor(file)
  end

  # Saves the open data assets; false when none is open, so the editor saves the scene.
  def data_save : Bool
    session = @project_session || return false
    return false if session.data_ids.empty?
    session.data_ids.each do |id|
      file = session.data(id)
      next unless file.dirty?
      file.save
      log("Saved #{id}")
    end
    @data_seen = nil
    build_toolbar
    true
  end

  # Undoes or redoes in the open data asset.
  def data_history(undo : Bool) : Bool
    if file = data_file
      undo ? file.document.undo : file.document.redo
      @data_row = nil unless @data_row.try { |row| file.document.row_ids.includes?(row) }
      @data_seen = nil
      build_toolbar
    end
    true
  end

  def data_history_state : {Bool, Bool}
    document = data_file.try(&.document)
    {document.try(&.can_undo?) || false, document.try(&.can_redo?) || false}
  end

  # Applies *operations* to the open data asset as one undoable edit.
  def apply_data(operations : Array(D::DataOperation)) : Nil
    file = data_file || raise ArgumentError.new("Open a data asset first")
    file.document.apply(operations)
    @data_seen = nil
    build_toolbar
  end

  # The Data mode's text field *name*, kept across rebuilds.
  private def data_input(name : Symbol) : U::TextField
    @data_inputs[name] ||= U::TextField.new("", @font, 12_f32)
  end

  private def data_session : E::ProjectSession
    @project_session || raise ArgumentError.new("Data assets need an open project")
  end

  private def clear(panel : Entity) : Nil
    panel.children.to_a.each &.kill!
  end

  private def build_data_assets(session : E::ProjectSession?) : Nil
    panel = @data_assets_panel || return
    clear(panel)
    panel << label("Data assets", size: 14_f32)
    unless session
      panel << label("Open a project to edit data assets", muted: true, size: 12_f32)
      return
    end
    references = session.data_assets
    panel << label("No data assets yet", muted: true, size: 12_f32) if references.empty?
    references.each do |reference|
      panel << button(reference, variant: :quiet, marked: reference == @data_open, test_id: "data:#{reference}") { open_data(reference) }
    end
    build_data_create(panel, session)
  end

  private def build_data_create(panel : Entity, session : E::ProjectSession) : Nil
    schemas = session.registry.data_schemas.map(&.id).sort!
    panel << label("New data asset", muted: true, size: 12_f32)
    if schemas.empty?
      panel << label("The project registers no data schemas", muted: true, size: 12_f32)
      return
    end
    @data_create_schema = schemas.first unless schemas.includes?(@data_create_schema)
    choices = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, gap: 4_f32, shrink: 0_f32)))
    schemas.each do |id|
      choices << button(session.registry.data_schema(id).label || id, variant: :quiet, marked: id == @data_create_schema,
        test_id: "data-schema:#{id}") { @data_create_schema = id; @data_seen = nil }
    end
    panel << choices
    kind = inline
    kind << button("Table", variant: :quiet, marked: @data_create_table, test_id: "data-new-table") { @data_create_table = true; @data_seen = nil }
    kind << button("Record", variant: :quiet, marked: !@data_create_table, test_id: "data-new-record") { @data_create_table = false; @data_seen = nil }
    panel << kind
    panel << field(data_input(:create_id), "New data asset ID", grow: 0_f32, test_id: "data-new-id")
    panel << field(data_input(:create_path), "New data asset path", grow: 0_f32, test_id: "data-new-path")
    panel << button("Create", test_id: "data-create") do
      id, path = data_input(:create_id).buffer.text.strip, data_input(:create_path).buffer.text.strip
      schema = @data_create_schema || raise ArgumentError.new("Choose a data schema")
      session.create_data(id, path, schema, table: @data_create_table)
      log("Creating data asset #{id} at #{path}")
      data_input(:create_id).buffer.replace_all("")
      data_input(:create_path).buffer.replace_all("")
    end
  end

  private def build_data_grid(file : E::DataFile?) : Nil
    panel = @data_grid || return
    clear(panel)
    unless file
      panel << label("Choose a data asset to edit", muted: true)
      return
    end
    document = file.document
    schema = document.schema
    heading = inline
    heading << label(file.reference, size: 15_f32)
    heading << label("#{schema.label || schema.id}#{file.dirty? ? " · unsaved" : ""}", muted: true, size: 12_f32)
    panel << heading
    unless document.table?
      panel << label("One record; edit its fields on the right.", muted: true, size: 12_f32)
      return
    end
    fields = schema.fields
    header = inline
    header << data_cell("ID", muted: true, width: 120_f32)
    fields.each { |info| header << data_cell(field_label(info), muted: true) }
    panel << header
    document.row_ids.each do |id|
      values = document.resolved(id)
      row = button("", variant: :quiet, marked: id == @data_row, test_id: "data-row:#{id}") { select_data_row(id) }
      row.delete(U::Caption)
      row << row[U::Style].with_layout(L::Style.new(direction: :row, align: :center, height: L::Length.points(26_f32), padding: 2_f32, gap: 4_f32, shrink: 0_f32))
      row << data_cell(id, width: 120_f32)
      fields.each { |info| row << data_cell(data_summary(values[info.key]?)) }
      panel << row
    end
    panel << label("No rows yet; add one on the right or import a CSV file.", muted: true, size: 12_f32) if document.row_ids.empty?
  end

  private def data_cell(text : String, *, muted = false, width = 96_f32) : Entity
    cell = label(text, muted: muted, size: 12_f32)
    cell << cell[U::Style].with_layout(L::Style.new(width: L::Length.points(width), padding: 3_f32, shrink: 0_f32))
    cell
  end

  private def data_summary(value : JSON::Any?) : String
    text = field_text(value)
    text.size > DATA_CELL_LIMIT ? "#{text[0, DATA_CELL_LIMIT - 1]}…" : text
  end

  private def build_data_editor(file : E::DataFile?) : Nil
    panel = @data_editor || return
    clear(panel)
    return unless file
    document = file.document
    if document.table?
      build_row_tools(panel, file)
      row = @data_row
      return unless row && document.row_ids.includes?(row)
      panel << label("Row #{row}", size: 14_f32)
    else
      row = nil
      panel << label("Record", size: 14_f32)
    end
    values = document.values(row)
    document.schema.fields.each { |info| panel << data_field_line(info, row, values) }
  end

  # One field of the row editor: its control, Set, and Reset when it has a value to drop.
  private def data_field_line(info : D::Field, row : String?, values : Hash(String, JSON::Any)) : Entity
    line = inline
    commit = ->(value : JSON::Any) { apply_data([D::DataOperation.set(row, info.key, value)]); nil }
    read = value_control(line, info, values[info.key]? || info.default, "data", field_label(info), on_commit: commit)
    info.units.try { |units| line << label(units, muted: true, size: 11_f32) }
    unless info.kind.array? || info.kind.record?
      line << button("Set", variant: :quiet, test_id: "data-set:#{info.key}") do
        value = read.call || raise D::Error.new("Enter a value for #{info.key}")
        commit.call(value)
      end
    end
    if values.has_key?(info.key) && (!info.required? || info.default)
      line << button("Reset", variant: :quiet, test_id: "data-reset:#{info.key}") { apply_data([D::DataOperation.unset(row, info.key)]) }
    end
    line
  end

  private def build_row_tools(panel : Entity, file : E::DataFile) : Nil
    panel << label("Rows", size: 14_f32)
    add = inline
    add << field(data_input(:new_row), "New row ID", test_id: "data-new-row")
    add << button("Add Row", test_id: "data-add-row") do
      id = data_input(:new_row).buffer.text.strip
      raise ArgumentError.new("Enter a row ID") if id.empty?
      index = @data_row.try { |current| file.document.row_ids.index(current).try(&.+(1)) }
      apply_data([D::DataOperation.add_row(id, data_defaults(file.document.schema), index)])
      data_input(:new_row).buffer.replace_all("")
      select_data_row(id)
    end
    panel << add
    if row = @data_row
      ids = file.document.row_ids
      position = ids.index(row) || 0
      moves = inline
      moves << button("Up", variant: :quiet, enabled: position > 0, test_id: "data-row-up") { apply_data([D::DataOperation.move_row(row, position - 1)]) }
      moves << button("Down", variant: :quiet, enabled: position < ids.size - 1, test_id: "data-row-down") { apply_data([D::DataOperation.move_row(row, position + 1)]) }
      moves << button("Remove", variant: :danger, test_id: "data-row-remove") do
        apply_data([D::DataOperation.remove_row(row)])
        select_data_row(file.document.row_ids[{position, file.document.row_ids.size - 1}.min]?)
      end
      panel << moves
      rename = inline
      rename << field(data_input(:rename), "Rename row", test_id: "data-rename-row")
      rename << button("Rename", variant: :quiet, test_id: "data-rename") do
        id = data_input(:rename).buffer.text.strip
        apply_data([D::DataOperation.rename_row(row, id)])
        data_input(:rename).buffer.replace_all("")
        select_data_row(id)
      end
      panel << rename
    end
    csv = inline
    csv << field(data_input(:csv_path), "CSV file", test_id: "data-csv-path")
    csv << button("Import CSV", variant: :quiet, test_id: "data-import-csv") { import_data_csv(replace: false) }
    csv << button("Replace", variant: :quiet, test_id: "data-replace-csv") { import_data_csv(replace: true) }
    panel << csv
  end

  # Values for a new row: each required field without a default gets a
  # blank value of its kind, so the row starts valid where it can.
  private def data_defaults(schema : D::Schema) : Hash(String, JSON::Any)
    schema.fields.each_with_object({} of String => JSON::Any) do |info, values|
      next unless info.required? && info.default.nil?
      values[info.key] = blank_value(info)
    end
  end

  # Imports the CSV file at project-relative *path* (by default the one
  # named in the CSV field) into the open table and returns the rows read.
  def import_data_csv(*, replace : Bool, path : String? = nil) : Int32
    file = data_file || raise ArgumentError.new("Open a data table first")
    relative = path || data_input(:csv_path).buffer.text.strip
    raise ArgumentError.new("Enter the path of a CSV file") if relative.empty?
    session = data_session
    source = session.project.local_path(relative)
    count = file.document.import_csv(File.read(source), replace: replace)
    log("Imported #{count} row#{count == 1 ? "" : "s"} from #{relative} into #{file.reference}")
    @data_seen = nil
    build_toolbar
    count
  end
end
