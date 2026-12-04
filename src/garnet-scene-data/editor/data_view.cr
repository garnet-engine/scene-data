require "./workspace"
require "./data_plugins"
require "./data_chart"

# Full designer spreadsheet workspace for the built-in Data mode:
# - Left panel: Tables & Records grouped by schema category, search, counts, dirty & error badges, New Data Asset form
# - Top Toolbar & Formula Bar: active cell / column formula input, saved View switcher & popover,
#   Fill Down / Fill Series / Paste TSV, Find & Replace bar, CSV/TSV Import & Export, Chart toggle
# - Center Spreadsheet Grid (`data_grid.cr`): virtualized rows, frozen `id`, resizable/reorderable
#   sortable columns, multi-cell rectangular selection, in-cell type-aware editors (numbers + drag-scrub,
#   booleans, colors, enum/enum-table dropdowns, DataReference searchable picker + Go to Row, nested sub-grids)
# - Right Inspector: structured Row Editor with Set/Reset, atomic Rename Row, and "Used By" references
# - Bottom Drawer: tabbed Problems (click to select cell) & live `Graphics::Drawing` Bar/Line Chart
class Garnet::Editor::Workspace
  DATA_CELL_LIMIT     =      28
  DATA_ROW_HEIGHT     =  28_f32
  DATA_VIRTUAL_WINDOW =      40
  DATA_DEFAULT_COL_W  =  88_f32
  DATA_ID_COL_W       = 104_f32

  @data_view : Entity?
  @data_assets_panel : Entity?
  @data_toolbar_panel : Entity?
  @data_formula_panel : Entity?
  @data_find_panel : Entity?
  @data_grid : Entity?
  @data_drawer_panel : Entity?
  @data_editor : Entity?

  @data_open : String?
  @data_row : String?
  @data_col : String?
  @data_anchor : Tuple(Int32, Int32)?
  @data_focus : Tuple(Int32, Int32)?
  @data_dragging_sel = false
  @data_editing_cell : Tuple(String, String)?
  @data_inline_input : U::TextField?

  @data_active_view : String?
  @data_sort : Array(String) = [] of String
  @data_col_order : Array(String) = [] of String
  @data_col_widths = {} of String => Float32
  @data_virtual_start = 0
  @data_col_offset = 0

  @data_view_editor_open = false
  @data_view_cols = [] of String
  @data_series_open = false
  @data_tsv_open = false
  @data_note_open = false
  @data_find_open = false
  @data_find_column : String?
  @data_find_index = 0
  @data_formula_error : String?

  @data_drawer_open = true
  @data_drawer_tab : Symbol = :problems
  @data_chart_mode : E::DataChart::Mode = E::DataChart::Mode::Bar
  @data_chart_columns = [] of String
  @data_chart_drawing : G::Drawing?

  @data_seen : UInt64?
  @data_ui_rev = 0_u64
  @data_inputs = {} of Symbol => U::TextField
  @data_create_schema : String?
  @data_create_table = true
  @data_plugins : E::DataPluginRegistry?
  @data_cached_rows = [] of D::DataDocument::Row
  @data_cached_cols = [] of String
  @data_cached_problems = [] of D::DataProblem

  # Runtime + compile-time plugin registry for Data mode (`DataCellEditor`,
  # `DataFunction`, `DataSync`, `DataLint`).
  def data_plugins : E::DataPluginRegistry
    @data_plugins ||= E::DataPluginRegistry.new
  end

  # The open data asset's reference, if any.
  def data_open : String?
    @data_open
  end

  # The selected row of the open table, if any.
  def data_row : String?
    @data_row
  end

  # The active column key of the open table, if any.
  def data_col : String?
    @data_col
  end

  # The active `{row_id, column_key}` cell, if any.
  def data_active_cell : Tuple(String, String)?
    if (r = @data_row) && (c = @data_col)
      {r, c}
    end
  end

  # The active saved view name, or nil for "All".
  def data_active_view : String?
    @data_active_view
  end

  # Whether the Find & Replace bar is currently shown.
  def data_find_open? : Bool
    @data_find_open
  end

  # Whether the bottom drawer (Problems / Chart) is currently open.
  def data_drawer_open? : Bool
    @data_drawer_open
  end

  # Active bottom drawer tab (`:problems` or `:chart`).
  def data_drawer_tab : Symbol
    @data_drawer_tab
  end

  # Current chart mode (`Bar` or `Line`).
  def data_chart_mode : E::DataChart::Mode
    @data_chart_mode
  end

  # Most recently rendered `Graphics::Drawing` for the Chart Drawer.
  def data_chart_drawing : G::Drawing?
    @data_chart_drawing
  end

  # Current problems collected for the open data document.
  def data_problems : Array(D::DataProblem)
    @data_cached_problems
  end

  # The Data mode's root view, built once.
  def data_workspace : Entity
    @data_view ||= begin
      assets = list
      toolbar = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, padding: 6_f32, gap: 4_f32, shrink: 0_f32)))
      toolbar << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))
      formula = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, padding: 5_f32, gap: 4_f32, shrink: 0_f32)))
      formula << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))
      find_bar = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, padding: 5_f32, gap: 4_f32, shrink: 0_f32)))
      grid = U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
        basis: L::Length.points(0_f32), padding: 6_f32, gap: 2_f32))
      drawer = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, padding: 6_f32, gap: 4_f32, shrink: 0_f32)))
      drawer << U::BoxStyle.new(fill: :surface, top: U::Border.new(1_f32, :border))
      editor = list

      @data_assets_panel = assets
      @data_toolbar_panel = toolbar
      @data_formula_panel = formula
      @data_find_panel = find_bar
      @data_grid = grid
      @data_drawer_panel = drawer
      @data_editor = editor

      browser = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(236_f32), min_height: 0_f32, shrink: 0_f32)))
      browser << U::BoxStyle.new(fill: :surface, right: U::Border.new(1_f32, :border))
      browser << assets

      center = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
        basis: L::Length.points(0_f32))))
      center << toolbar
      center << formula
      center << find_bar
      center << grid
      center << drawer

      side = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(320_f32), min_height: 0_f32, shrink: 0_f32)))
      side << U::BoxStyle.new(fill: :surface, left: U::Border.new(1_f32, :border))
      side << editor

      root = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
        basis: L::Length.points(0_f32))))
      root << browser
      root << center
      root << side
      root
    end
  end

  # Opens data asset *id* in the Data mode and selects its first row and column.
  def open_data(id : String) : Nil
    session = data_session
    file = session.data(id)
    file.document.extra_functions = data_plugins.all_functions(@plugins)
    @data_open = file.reference
    @data_row = file.document.row_ids.first?
    @data_col = file.document.schema.fields.first?.try(&.key)
    @data_anchor = (@data_row && @data_col) ? {0, 0} : nil
    @data_focus = @data_anchor
    @data_editing_cell = nil
    @data_active_view = nil
    @data_sort = [] of String
    @data_col_order = [] of String
    @data_virtual_start = 0
    @data_col_offset = 0
    @data_formula_error = nil
    @data_chart_columns.clear
    sync_formula_bar_text(file.document)
    invalidate_data_ui
  end

  # Selects row *id* of the open table.
  def select_data_row(id : String?) : Nil
    @data_row = id
    @data_editing_cell = nil
    if id && (row_idx = @data_cached_rows.index(&.[0].==(id)))
      col_idx = @data_col.try { |key| @data_cached_cols.index(key) } || 0
      @data_col ||= @data_cached_cols[col_idx]?
      @data_anchor = {row_idx, col_idx}
      @data_focus = {row_idx, col_idx}
    end
    data_file.try { |file| sync_formula_bar_text(file.document) }
    invalidate_data_ui
  end

  # Selects cell (*row_id*, *key*), optionally extending the rectangular
  # multi-cell selection from the current anchor when *extend_selection* is true.
  def select_data_cell(row_id : String, key : String, *, extend_selection : Bool = false, edit : Bool = false) : Nil
    row_idx = @data_cached_rows.index(&.[0].==(row_id))
    col_idx = @data_cached_cols.index(key)
    @data_row = row_id
    @data_col = key
    if row_idx && col_idx
      if extend_selection && @data_anchor
        @data_focus = {row_idx, col_idx}
      else
        @data_anchor = {row_idx, col_idx}
        @data_focus = {row_idx, col_idx}
      end
    end
    @data_editing_cell = edit ? {row_id, key} : nil
    @data_formula_error = nil
    data_file.try { |file| sync_formula_bar_text(file.document) }
    invalidate_data_ui
  end

  # Selects a rectangular range of cells by visible row/column indices.
  def select_data_range(row_start : Int32, col_start : Int32, row_end : Int32, col_end : Int32) : Nil
    @data_anchor = {row_start, col_start}
    @data_focus = {row_end, col_end}
    @data_row = @data_cached_rows[row_start]?.try(&.[0])
    @data_col = @data_cached_cols[col_start]?
    @data_editing_cell = nil
    data_file.try { |file| sync_formula_bar_text(file.document) }
    invalidate_data_ui
  end

  # Returns the rectangular `{r_min..r_max, c_min..c_max}` index bounds of the
  # current multi-cell selection, or nil when nothing is selected.
  def data_selection_bounds : Tuple(Range(Int32, Int32), Range(Int32, Int32))?
    anchor = @data_anchor || return nil
    focus = @data_focus || anchor
    r_lo, r_hi = {anchor[0], focus[0]}.minmax
    c_lo, c_hi = {anchor[1], focus[1]}.minmax
    {r_lo..r_hi, c_lo..c_hi}
  end

  # Lists `{row_id, col_key}` pairs inside the current rectangular selection.
  def data_selection_cells : Array(Tuple(String, String))
    bounds = data_selection_bounds || return [] of Tuple(String, String)
    rows_range, cols_range = bounds
    cells = [] of Tuple(String, String)
    rows_range.each do |row_idx|
      row = @data_cached_rows[row_idx]? || next
      cols_range.each do |col_idx|
        col = @data_cached_cols[col_idx]? || next
        cells << {row[0], col}
      end
    end
    cells
  end

  # The open data asset, if any.
  def data_file : E::DataFile?
    reference = @data_open || return
    session = @project_session || return
    session.data_ids.includes?(reference) ? session.data(reference) : nil
  end

  # Switches the active saved view (*name*, or nil for "All").
  # ameba:disable Naming/AccessorMethodName
  def set_data_view(name : String?) : Nil
    @data_active_view = name
    @data_sort = [] of String
    @data_virtual_start = 0
    invalidate_data_ui
  end

  # Toggles the Find & Replace bar.
  def toggle_data_find_replace : Nil
    @data_find_open = !@data_find_open
    @data_find_index = 0
    invalidate_data_ui
  end

  # Toggles the Chart Drawer (opens the drawer on the Chart tab, or collapses it).
  def toggle_data_chart : Nil
    if @data_drawer_open && @data_drawer_tab == :chart
      @data_drawer_open = false
    else
      @data_drawer_open = true
      @data_drawer_tab = :chart
    end
    invalidate_data_ui
  end

  # Sets the chart visualization mode (`Bar` or `Line`).
  # ameba:disable Naming/AccessorMethodName
  def set_data_chart_mode(mode : E::DataChart::Mode) : Nil
    @data_chart_mode = mode
    invalidate_data_ui
  end

  # Fills down the first selected row's value across every selected row/column.
  def data_fill_down : Int32
    file = data_file || raise ArgumentError.new("Open a data table first")
    bounds = data_selection_bounds
    unless bounds
      raise ArgumentError.new("Select two or more rows to fill down")
    end
    rows_range, cols_range = bounds
    target_rows = rows_range.compact_map { |idx| @data_cached_rows[idx]?.try(&.[0]) }
    return 0 if target_rows.size < 2
    ops = [] of D::DataOperation
    cols_range.each do |col_idx|
      col = @data_cached_cols[col_idx]? || next
      next if file.document.computed?(col)
      ops << D::DataOperation.fill(col, target_rows)
    end
    return 0 if ops.empty?
    apply_data(ops)
    target_rows.size - 1
  end

  # Fills an arithmetic series (`start`, `step`) across selected rows in the active column.
  def data_fill_series(start : Float64? = nil, step : Float64? = nil) : Int32
    file = data_file || raise ArgumentError.new("Open a data table first")
    bounds = data_selection_bounds
    target_rows = if bounds
                    bounds[0].compact_map { |idx| @data_cached_rows[idx]?.try(&.[0]) }
                  else
                    @data_cached_rows.map(&.[0])
                  end
    return 0 if target_rows.empty?
    key = @data_col || file.document.schema.fields.find(&.kind.number?).try(&.key) ||
          raise ArgumentError.new("Select a numeric column for fill series")
    start_val = start || data_input(:series_start).buffer.text.strip.to_f64? || 1.0
    step_val = step || data_input(:series_step).buffer.text.strip.to_f64? || 1.0
    apply_data([D::DataOperation.fill(key, target_rows, series: D::DataOperation::FillSeries.new(start_val, step_val))])
    target_rows.size
  end

  # Pastes rectangular TSV *text* starting at the active cell as one `set_many` op.
  def paste_data_tsv(text : String) : Int32
    file = data_file || raise ArgumentError.new("Open a data table first")
    start_row = @data_row || @data_cached_rows.first?.try(&.[0]) || raise ArgumentError.new("Select a starting cell to paste into")
    start_col_idx = @data_col.try { |key| @data_cached_cols.index(key) } || 0
    count = file.document.paste_tsv(text, start_row: start_row, columns: @data_cached_cols,
      start_col_index: start_col_idx, visible_rows: @data_cached_rows.map(&.[0]))
    log("Pasted #{count} cell#{count == 1 ? "" : "s"} into #{file.reference}")
    invalidate_data_ui
    build_toolbar
    count
  end

  # Exports the open table to CSV (writes to *path* when given, returns the CSV string).
  def export_data_csv(path : String? = nil) : String
    file = data_file || raise ArgumentError.new("Open a data table first")
    csv = file.document.to_csv(@data_cached_cols.empty? ? nil : @data_cached_cols)
    if target = path || data_input(:csv_path).buffer.text.strip.presence
      dest = data_session.project.local_path(target)
      Dir.mkdir_p(File.dirname(dest))
      File.write(dest, csv)
      log("Exported CSV of #{file.reference} to #{target}")
    else
      log("Exported CSV of #{file.reference} (#{file.document.row_ids.size} rows)")
    end
    csv
  end

  # Exports the open table to TSV (writes to *path* when given, returns the TSV string).
  def export_data_tsv(path : String? = nil) : String
    file = data_file || raise ArgumentError.new("Open a data table first")
    tsv = file.document.to_tsv(@data_cached_cols.empty? ? nil : @data_cached_cols)
    if target = path
      dest = data_session.project.local_path(target)
      Dir.mkdir_p(File.dirname(dest))
      File.write(dest, tsv)
      log("Exported TSV of #{file.reference} to #{target}")
    else
      log("Exported TSV of #{file.reference} (#{file.document.row_ids.size} rows)")
    end
    tsv
  end

  # Renames *old_id* to *new_id* in the open table, fixing up every cross-document
  # reference in one atomic `ProjectSession#transact` step.
  def rename_data_row(old_id : String, new_id : String) : Nil
    file = data_file || raise ArgumentError.new("Open a data table first")
    session = data_session
    session.rename_data_row(file.reference, old_id, new_id)
    @data_row = new_id if @data_row == old_id
    invalidate_data_ui
    build_toolbar
  end

  # Focuses the cell named by *problem* (clearing any view filter hiding that row).
  def focus_data_problem(problem : D::DataProblem) : Nil
    file = data_file || return
    ensure_row_visible(file, problem.row)
    target_row = problem.row || @data_row || @data_cached_rows.first?.try(&.[0])
    target_col = problem.key || @data_col || @data_cached_cols.first?
    if target_row && target_col
      select_data_cell(target_row, target_col, edit: !file.document.computed?(target_col))
    elsif target_row
      select_data_row(target_row)
    end
  end

  private def ensure_row_visible(file : E::DataFile, row : String?) : Nil
    return unless row && @data_active_view
    return if @data_cached_rows.any?(&.[0].==(row))
    @data_active_view = nil
    recompute_data_cache(file)
  end

  # Jumps to a "Used By" reference: either another data table row or a scene node.
  def jump_to_data_usage(usage : E::RowReferenceUsage) : Nil
    if usage.kind == "data"
      open_data(usage.document)
      unless usage.node_or_row.empty?
        select_data_cell(usage.node_or_row, usage.key)
      end
    elsif usage.kind == "scene"
      session = @project_session || return
      session.activate(usage.document)
      select_nodes([usage.node_or_row])
      set_mode("scenes")
    end
  end

  # Current Find & Replace matches for the active query & column scope.
  def data_find_matches : Array(D::DataDocument::SearchMatch)
    file = data_file || return [] of D::DataDocument::SearchMatch
    return [] of D::DataDocument::SearchMatch unless file.document.table?
    query = data_input(:find_query).buffer.text
    return [] of D::DataDocument::SearchMatch if query.empty?
    file.document.find_cells(query, column: @data_find_column, rows: @data_cached_rows.map(&.[0]))
  end

  # Replaces the current Find match (one `set_many` undo step).
  def data_replace_one : Int32
    file = data_file || return 0
    matches = data_find_matches
    return 0 if matches.empty?
    idx = @data_find_index % matches.size
    match = matches[idx]
    query = data_input(:find_query).buffer.text
    replacement = data_input(:replace_text).buffer.text
    count = file.document.replace_cells(query, replacement, column: @data_find_column,
      rows: @data_cached_rows.map(&.[0]), only: {match.row, match.key})
    if count > 0
      select_data_cell(match.row, match.key)
      invalidate_data_ui
      build_toolbar
    end
    count
  end

  # Replaces every Find match in scope (one `set_many` undo step).
  def data_replace_all : Int32
    file = data_file || return 0
    query = data_input(:find_query).buffer.text
    replacement = data_input(:replace_text).buffer.text
    count = file.document.replace_cells(query, replacement, column: @data_find_column,
      rows: @data_cached_rows.map(&.[0]))
    if count > 0
      log("Replaced #{count} cell#{count == 1 ? "" : "s"} in #{file.reference}")
      invalidate_data_ui
      build_toolbar
    end
    count
  end

  # Rebuilds the Data workspace when assets, open document, or UI state changed.
  def refresh_data_view : Nil
    data_workspace
    session = @project_session
    file = data_file
    @data_open = nil if file.nil?
    if file
      file.document.extra_functions = data_plugins.all_functions(@plugins)
    end
    search_text = data_input(:asset_search).buffer.text
    find_q = @data_find_open ? data_input(:find_query).buffer.text : ""
    sig = {@data_open, @data_row, @data_col, @data_anchor, @data_focus, @data_editing_cell,
           file.try(&.document.revision) || 0_u64, file.try(&.dirty?) || false,
           session.try(&.data_assets.size) || -1, @data_ui_rev, search_text, find_q}.hash
    return if sig == @data_seen
    @data_seen = sig
    recompute_data_cache(file)
    build_data_assets(session)
    build_data_toolbar(file)
    build_data_formula_bar(file)
    build_data_find_bar(file)
    build_data_grid(file)
    build_data_drawer(file)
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
    invalidate_data_ui
    build_toolbar
    true
  end

  # Undoes or redoes in the open data asset.
  def data_history(undo : Bool) : Bool
    if file = data_file
      undo ? file.document.undo : file.document.redo
      @data_row = nil unless @data_row.try { |row| file.document.row_ids.includes?(row) }
      @data_editing_cell = nil
      sync_formula_bar_text(file.document)
      invalidate_data_ui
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
    sync_formula_bar_text(file.document)
    invalidate_data_ui
    build_toolbar
  end

  # Imports the CSV file at project-relative *path* into the open table.
  def import_data_csv(*, replace : Bool, path : String? = nil) : Int32
    file = data_file || raise ArgumentError.new("Open a data table first")
    relative = path || data_input(:csv_path).buffer.text.strip
    raise ArgumentError.new("Enter the path of a CSV file") if relative.empty?
    session = data_session
    source = session.project.local_path(relative)
    count = file.document.import_csv(File.read(source), replace: replace)
    log("Imported #{count} row#{count == 1 ? "" : "s"} from #{relative} into #{file.reference}")
    invalidate_data_ui
    build_toolbar
    count
  end

  private def invalidate_data_ui : Nil
    @data_ui_rev &+= 1
    @data_seen = nil
  end

  private def data_input(name : Symbol) : U::TextField
    @data_inputs[name] ||= U::TextField.new("", @font, 12_f32)
  end

  private def data_session : E::ProjectSession
    @project_session || raise ArgumentError.new("Data assets need an open project")
  end

  private def clear(panel : Entity) : Nil
    panel.children.to_a.each &.kill!
  end

  private def recompute_data_cache(file : E::DataFile?) : Nil
    unless file
      @data_cached_rows = [] of D::DataDocument::Row
      @data_cached_cols = [] of String
      @data_cached_problems = [] of D::DataProblem
      return
    end
    doc = file.document
    @data_cached_cols = compute_visible_columns(doc)
    @data_cached_rows = compute_visible_rows(doc)
    linters = [->(document : D::DataDocument) { data_plugins.lint(document, file.reference, @plugins) }]
    @data_cached_problems = doc.problems(linters: linters)
    if err = @data_formula_error
      @data_cached_problems.unshift(D::DataProblem.new(err, code: "formula_error", severity: :error,
        source: "formula", row: @data_row, key: @data_col))
    end
    if @data_chart_columns.empty?
      @data_chart_columns = doc.schema.fields.select(&.kind.number?).map(&.key).first(2)
    end
  end

  private def compute_visible_columns(doc : D::DataDocument) : Array(String)
    all_keys = doc.schema.fields.map(&.key) + doc.note_columns.map { |name| "#{D::DataDocument::NOTE_PREFIX}#{name}" }
    if (view_name = @data_active_view) && (saved = doc.view?(view_name)) && !saved.columns.empty?
      return saved.columns.reject(&.==("id")).select { |key| all_keys.includes?(key) }
    end
    unless @data_col_order.empty?
      ordered = @data_col_order.select { |key| all_keys.includes?(key) }
      all_keys.each { |key| ordered << key unless ordered.includes?(key) }
      return ordered
    end
    all_keys
  end

  private def compute_visible_rows(doc : D::DataDocument) : Array(D::DataDocument::Row)
    return [] of D::DataDocument::Row unless doc.table?
    sort = @data_sort.empty? ? nil : @data_sort
    doc.query(view: @data_active_view, sort: sort)
  rescue D::Error
    doc.row_ids.map { |id| {id, doc.values(id)} }
  end

  private def sync_formula_bar_text(doc : D::DataDocument) : Nil
    data_input(:formula_bar).buffer.replace_all(formula_bar_value(doc))
  end

  private def formula_bar_value(doc : D::DataDocument) : String
    col = @data_col || return ""
    if formula = doc.formula?(col)
      return "= #{formula}"
    end
    return field_text(doc.values[col]? || doc.schema.field?(col).try(&.default)) unless doc.table?
    row = @data_row
    return "" unless row && doc.row_ids.includes?(row)
    if note_col = D::DataDocument.note_key?(col)
      doc.note(note_col, row)
    else
      field_text(doc.values(row)[col]? || doc.schema.field?(col).try(&.default))
    end
  end

  # ---- Left Panel: Tables & Records Browser ----

  private def build_data_assets(session : E::ProjectSession?) : Nil
    panel = @data_assets_panel || return
    clear(panel)
    panel << label("Tables & Records", size: 14_f32)
    unless session
      panel << label("Open a project to edit data assets", muted: true, size: 12_f32)
      return
    end
    panel << field(data_input(:asset_search), "Filter tables…", grow: 0_f32, test_id: "data-asset-search")
    query = data_input(:asset_search).buffer.text.strip.downcase
    references = session.data_assets
    if references.empty?
      panel << label("No data assets yet", muted: true, size: 12_f32)
    else
      grouped = Hash(String, Array(Tuple(String, String, Int32?, Bool, Int32))).new do |hash, key|
        hash[key] = [] of Tuple(String, String, Int32?, Bool, Int32)
      end
      references.each do |reference|
        info = summarize_data_asset(session, reference)
        next unless query.empty? || reference.downcase.includes?(query) || info[0].downcase.includes?(query)
        grouped[info[0]] << {reference, info[1], info[2], info[3], info[4]}
      end
      grouped.keys.sort!.each do |category|
        panel << label(category, muted: true, size: 11_f32)
        grouped[category].sort_by(&.[0]).each do |(reference, _schema_id, row_count, dirty, prob_count)|
          count_text = row_count ? " (#{row_count})" : " (rec)"
          dirty_mark = dirty ? " •" : ""
          badge = prob_count > 0 ? " ⚠#{prob_count}" : ""
          title = "#{reference}#{count_text}#{dirty_mark}#{badge}"
          panel << button(title, variant: :quiet, marked: reference == @data_open,
            test_id: "data:#{reference}") { open_data(reference) }
        end
      end
    end
    build_data_create(panel, session)
  end

  private def summarize_data_asset(session : E::ProjectSession, reference : String) : Tuple(String, String, Int32?, Bool, Int32)
    if open_file = session.open_document?(reference).as?(E::DataFile)
      doc = open_file.document
      schema = doc.schema
      cat = schema.category.try(&.presence) || "Data"
      count = doc.table? ? doc.row_ids.size : nil
      probs = reference == @data_open ? @data_cached_problems.size : doc.problems.size
      return {cat, doc.schema_id, count, open_file.dirty?, probs}
    end
    if env = session.registry.find_data_envelope(reference)
      schema = session.registry.data_schema?(env.schema)
      cat = schema.try(&.category).try(&.presence) || "Data"
      count = env.rows.try(&.size)
      return {cat, env.schema, count, false, 0}
    end
    {"Data", "", nil, false, 0}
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
        test_id: "data-schema:#{id}") { @data_create_schema = id; invalidate_data_ui }
    end
    panel << choices
    kind = inline
    kind << button("Table", variant: :quiet, marked: @data_create_table, test_id: "data-new-table") { @data_create_table = true; invalidate_data_ui }
    kind << button("Record", variant: :quiet, marked: !@data_create_table, test_id: "data-new-record") { @data_create_table = false; invalidate_data_ui }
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

  # ---- Top Toolbar & View Switcher ----

  private def build_data_toolbar(file : E::DataFile?) : Nil
    panel = @data_toolbar_panel || return
    clear(panel)
    unless file
      panel << label("Data Mode · Choose or create a data asset", muted: true, size: 13_f32)
      return
    end
    doc = file.document
    schema = doc.schema

    row1 = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, align: :center, gap: 6_f32, shrink: 0_f32)))
    row1 << label(file.reference, size: 14_f32)
    row1 << label("#{schema.label || schema.id}#{file.dirty? ? " · unsaved" : ""}", muted: true, size: 11_f32)

    if doc.table?
      row1 << label("Views:", muted: true, size: 11_f32)
      row1 << button("All", variant: :quiet, marked: @data_active_view.nil?, test_id: "data-view:all") { set_data_view(nil) }
      doc.views.each do |view|
        row1 << button(view.name, variant: :quiet, marked: @data_active_view == view.name,
          test_id: "data-view:#{view.name}") { set_data_view(view.name) }
      end
      row1 << button("Edit View", variant: :quiet, marked: @data_view_editor_open, test_id: "data-view-edit") do
        open_data_view_editor(doc)
      end
    end
    panel << row1

    return unless doc.table?
    row2 = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, align: :center, gap: 4_f32, shrink: 0_f32)))
    row2 << button("Fill Down", variant: :quiet, test_id: "data-fill-down") { command { data_fill_down } }
    row2 << button("Fill Series", variant: :quiet, marked: @data_series_open, test_id: "data-fill-series") do
      @data_series_open = !@data_series_open
      invalidate_data_ui
    end
    row2 << button("Paste TSV", variant: :quiet, marked: @data_tsv_open, test_id: "data-paste-tsv") do
      @data_tsv_open = !@data_tsv_open
      invalidate_data_ui
    end
    row2 << button("Find & Replace", variant: :quiet, marked: @data_find_open, test_id: "data-find-toggle") { toggle_data_find_replace }
    row2 << button("Export CSV", variant: :quiet, test_id: "data-export-csv") { command { export_data_csv } }
    row2 << button("Export TSV", variant: :quiet, test_id: "data-export-tsv") { command { export_data_tsv } }
    row2 << button("+ Note Col", variant: :quiet, marked: @data_note_open, test_id: "data-add-note-col") do
      @data_note_open = !@data_note_open
      invalidate_data_ui
    end
    row2 << button("Chart", variant: :quiet, marked: @data_drawer_open && @data_drawer_tab == :chart,
      test_id: "data-toggle-chart") { toggle_data_chart }
    panel << row2

    build_data_view_editor_popover(panel, doc) if @data_view_editor_open
    build_data_series_popover(panel) if @data_series_open
    build_data_tsv_popover(panel) if @data_tsv_open
    build_data_note_popover(panel) if @data_note_open
  end

  private def open_data_view_editor(doc : D::DataDocument) : Nil
    @data_view_editor_open = !@data_view_editor_open
    if @data_view_editor_open
      if (name = @data_active_view) && (saved = doc.view?(name))
        data_input(:view_name).buffer.replace_all(saved.name)
        data_input(:view_filter).buffer.replace_all(saved.filter || "")
        data_input(:view_sort).buffer.replace_all(saved.sort.join(", "))
        @data_view_cols = saved.columns.empty? ? @data_cached_cols.dup : saved.columns.dup
      else
        data_input(:view_name).buffer.replace_all("")
        data_input(:view_filter).buffer.replace_all("")
        data_input(:view_sort).buffer.replace_all(@data_sort.join(", "))
        @data_view_cols = @data_cached_cols.dup
      end
    end
    invalidate_data_ui
  end

  private def build_data_view_editor_popover(panel : Entity, doc : D::DataDocument) : Nil
    pop = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, padding: 6_f32, gap: 4_f32, shrink: 0_f32)))
    pop << U::BoxStyle.new(fill: :popover, radius: 4_f32, border: U::Border.new(1_f32, :border))
    pop << U::Semantics.new(:dialog, "Saved View Editor", test_id: "data-view-popover")

    fields_row = inline
    fields_row << label("Name:", muted: true, size: 11_f32)
    fields_row << field(data_input(:view_name), "View name", test_id: "data-view-name")
    fields_row << label("Filter:", muted: true, size: 11_f32)
    fields_row << field(data_input(:view_filter), "tier >= 2 && price < 500", test_id: "data-view-filter")
    fields_row << label("Sort:", muted: true, size: 11_f32)
    fields_row << field(data_input(:view_sort), "-price, id", test_id: "data-view-sort")
    pop << fields_row

    cols_row = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, gap: 4_f32, align: :center, shrink: 0_f32)))
    cols_row << label("Columns:", muted: true, size: 11_f32)
    all_keys = doc.schema.fields.map(&.key) + doc.note_columns.map { |name| "#{D::DataDocument::NOTE_PREFIX}#{name}" }
    all_keys.each do |key|
      shown = @data_view_cols.includes?(key)
      cols_row << button(key, variant: :quiet, marked: shown, test_id: "data-view-col:#{key}") do
        if @data_view_cols.includes?(key)
          @data_view_cols.delete(key)
        else
          @data_view_cols << key
        end
        invalidate_data_ui
      end
    end
    pop << cols_row

    actions = inline
    actions << button("Save View", test_id: "data-view-save") do
      command do
        name = data_input(:view_name).buffer.text.strip
        filter = data_input(:view_filter).buffer.text.strip.presence
        sort = data_input(:view_sort).buffer.text.split(',').map(&.strip).reject(&.empty?)
        view = D::DataView.new(name, filter: filter, sort: sort, columns: @data_view_cols.dup)
        apply_data([D::DataOperation.set_view(view)])
        @data_active_view = view.name
        @data_view_editor_open = false
        invalidate_data_ui
      end
    end
    if active = @data_active_view
      actions << button("Delete View", variant: :danger, test_id: "data-view-delete") do
        command do
          apply_data([D::DataOperation.remove_view(active)])
          @data_active_view = nil
          @data_view_editor_open = false
          invalidate_data_ui
        end
      end
    end
    actions << button("Close", variant: :quiet, test_id: "data-view-close") do
      @data_view_editor_open = false
      invalidate_data_ui
    end
    pop << actions
    panel << pop
  end

  private def build_data_series_popover(panel : Entity) : Nil
    bar = inline
    bar << label("Series Start:", muted: true, size: 11_f32)
    bar << field(data_input(:series_start), "1", test_id: "data-series-start")
    bar << label("Step:", muted: true, size: 11_f32)
    bar << field(data_input(:series_step), "1", test_id: "data-series-step")
    bar << button("Apply Series", test_id: "data-series-apply") do
      command do
        data_fill_series
        @data_series_open = false
        invalidate_data_ui
      end
    end
    panel << bar
  end

  private def build_data_tsv_popover(panel : Entity) : Nil
    bar = inline
    bar << label("TSV:", muted: true, size: 11_f32)
    bar << field(data_input(:tsv_paste), "Paste tab-separated rows", test_id: "data-tsv-input")
    bar << button("Paste Block", test_id: "data-tsv-apply") do
      command do
        paste_data_tsv(data_input(:tsv_paste).buffer.text)
        data_input(:tsv_paste).buffer.replace_all("")
        @data_tsv_open = false
        invalidate_data_ui
      end
    end
    panel << bar
  end

  private def build_data_note_popover(panel : Entity) : Nil
    bar = inline
    bar << label("Note Column:", muted: true, size: 11_f32)
    bar << field(data_input(:note_col_name), "designer_note", test_id: "data-note-col-name")
    bar << button("Add Column", test_id: "data-note-col-add") do
      command do
        name = data_input(:note_col_name).buffer.text.strip
        apply_data([D::DataOperation.add_note_column(name)])
        data_input(:note_col_name).buffer.replace_all("")
        @data_note_open = false
        invalidate_data_ui
      end
    end
    panel << bar
  end

  # ---- Formula Bar ----

  private def build_data_formula_bar(file : E::DataFile?) : Nil
    panel = @data_formula_panel || return
    clear(panel)
    unless file
      panel << panel[U::Style].with_display(false)
      return
    end
    panel << panel[U::Style].with_display(true)
    doc = file.document
    col = @data_col
    is_formula = col ? doc.computed?(col) : false
    ref_text = formula_bar_ref_label(col, is_formula)

    bar = inline
    ref_lbl = label(ref_text, size: 12_f32)
    ref_lbl << U::Semantics.new(:text, ref_text, test_id: "data-formula-ref")
    bar << ref_lbl

    formula_field = field(data_input(:formula_bar), "Value or = formula (e.g. = round(price * 0.4))", test_id: "data-formula-input")
    on_return(formula_field) { commit_formula_bar(doc) }
    bar << formula_field

    bar << button("Apply", variant: :quiet, test_id: "data-formula-apply") { commit_formula_bar(doc) }
    if col && is_formula
      bar << button("Clear ƒ", variant: :quiet, test_id: "data-formula-clear") do
        command do
          apply_data([D::DataOperation.clear_formula(col)])
          @data_formula_error = nil
        end
      end
    end
    panel << bar

    if err = @data_formula_error
      err_lbl = label("Formula error: #{err}", size: 11_f32)
      err_lbl << U::Semantics.new(:text, err, test_id: "data-formula-error")
      panel << err_lbl
    end
  end

  private def formula_bar_ref_label(col : String?, is_formula : Bool) : String
    return "ƒ #{col} =" if col && is_formula
    return "#{@data_row}.#{col}" if @data_row && col
    col || "No cell"
  end

  private def commit_formula_bar(doc : D::DataDocument) : Nil
    col = @data_col || return
    raw = data_input(:formula_bar).buffer.text
    trimmed = raw.strip
    begin
      if trimmed.starts_with?('=')
        expr = trimmed[1..].strip
        if expr.empty?
          apply_data([D::DataOperation.clear_formula(col)])
        else
          apply_data([D::DataOperation.set_formula(col, expr)])
        end
      elsif doc.computed?(col)
        apply_data([D::DataOperation.set_formula(col, trimmed)])
      else
        row = doc.table? ? @data_row : nil
        return if doc.table? && row.nil?
        commit_cell_text(doc, row, col, raw)
      end
      @data_formula_error = nil
    rescue ex : Exception
      @data_formula_error = ex.message || "Invalid formula or value"
      @data_drawer_open = true
      @data_drawer_tab = :problems
      invalidate_data_ui
    end
  end

  private def commit_cell_text(doc : D::DataDocument, row : String?, col : String, text : String) : Nil
    if D::DataDocument.note_key?(col)
      if text.empty?
        apply_data([D::DataOperation.unset(row, col)])
      else
        apply_data([D::DataOperation.set(row, col, JSON::Any.new(text))])
      end
      return
    end
    info = doc.schema.field?(col) || return
    if text.empty? && (!info.required? || !info.default.nil?) && !info.kind.text?
      apply_data([D::DataOperation.unset(row, col)])
    else
      parsed = parse_cell_value(info, text)
      apply_data([D::DataOperation.set(row, col, parsed)])
    end
  end

  private def parse_cell_value(info : D::Field, text : String) : JSON::Any
    case info.kind
    when .number?
      text.strip.to_i64?.try { |v| return JSON::Any.new(v) }
      text.strip.to_f64?.try { |v| return JSON::Any.new(v) }
      raise D::Error.new("#{info.key} must be a number", code: "invalid_value", path: info.key, actual: text)
    when .boolean?
      case text.strip.downcase
      when "true", "yes", "1", "on"  then JSON::Any.new(true)
      when "false", "no", "0", "off" then JSON::Any.new(false)
      else                                raise D::Error.new("#{info.key} must be true or false", code: "invalid_value", path: info.key, actual: text)
      end
    when .text?, .asset?, .enum?
      JSON::Any.new(text)
    else
      JSON.parse(text)
    end
  end

  # ---- Find & Replace Bar ----

  private def build_data_find_bar(file : E::DataFile?) : Nil
    panel = @data_find_panel || return
    clear(panel)
    unless file && file.document.table? && @data_find_open
      panel << panel[U::Style].with_display(false)
      return
    end
    panel << panel[U::Style].with_display(true)
    matches = data_find_matches

    bar = inline
    bar << label("Find:", muted: true, size: 11_f32)
    bar << field(data_input(:find_query), "Search text…", test_id: "data-find-query")
    bar << label("Replace:", muted: true, size: 11_f32)
    bar << field(data_input(:replace_text), "Replacement…", test_id: "data-replace-input")
    scope_label = @data_find_column ? "Col: #{@data_find_column}" : "All cols"
    bar << button(scope_label, variant: :quiet, test_id: "data-find-scope") do
      @data_find_column = @data_find_column.nil? ? @data_col : nil
      invalidate_data_ui
    end
    count_lbl = label("#{matches.size} match#{matches.size == 1 ? "" : "es"}", muted: true, size: 11_f32)
    count_lbl << U::Semantics.new(:text, "#{matches.size} matches", test_id: "data-find-count")
    bar << count_lbl
    bar << button("Next", variant: :quiet, enabled: !matches.empty?, test_id: "data-find-next") do
      unless matches.empty?
        @data_find_index = (@data_find_index + 1) % matches.size
        m = matches[@data_find_index]
        select_data_cell(m.row, m.key)
      end
    end
    bar << button("Replace", variant: :quiet, enabled: !matches.empty?, test_id: "data-replace-one") { command { data_replace_one } }
    bar << button("Replace All", variant: :quiet, enabled: !matches.empty?, test_id: "data-replace-all") { command { data_replace_all } }
    bar << button("×", variant: :quiet, test_id: "data-find-close") { toggle_data_find_replace }
    panel << bar
  end

  # ---- Bottom Drawer: Problems & Quick Chart ----

  private def build_data_drawer(file : E::DataFile?) : Nil
    panel = @data_drawer_panel || return
    clear(panel)
    unless file
      panel << panel[U::Style].with_display(false)
      return
    end
    panel << panel[U::Style].with_display(true)

    tabs = inline
    prob_count = @data_cached_problems.size
    tabs << button("Problems (#{prob_count})", variant: :quiet,
      marked: @data_drawer_open && @data_drawer_tab == :problems, test_id: "data-drawer-tab:problems") do
      @data_drawer_open = true
      @data_drawer_tab = :problems
      invalidate_data_ui
    end
    tabs << button("Chart", variant: :quiet,
      marked: @data_drawer_open && @data_drawer_tab == :chart, test_id: "data-drawer-tab:chart") do
      @data_drawer_open = true
      @data_drawer_tab = :chart
      invalidate_data_ui
    end
    tabs << spacer
    tabs << button(@data_drawer_open ? "Hide" : "Show", variant: :quiet, test_id: "data-drawer-toggle") do
      @data_drawer_open = !@data_drawer_open
      invalidate_data_ui
    end
    panel << tabs
    return unless @data_drawer_open

    if @data_drawer_tab == :problems
      build_data_problems_tab(panel)
    else
      build_data_chart_tab(panel, file.document)
    end
  end

  private def build_data_problems_tab(panel : Entity) : Nil
    box = U::Widgets.scroll_view(L::Style.new(height: L::Length.points(124_f32), shrink: 0_f32, gap: 2_f32))
    if @data_cached_problems.empty?
      box << label("No problems in this table.", muted: true, size: 12_f32)
    else
      @data_cached_problems.each_with_index do |problem, idx|
        icon = problem.severity == :error ? "✖" : (problem.severity == :warning ? "⚠" : "ℹ")
        where = problem.path ? "[#{problem.path}] " : ""
        text = "#{icon} #{where}#{problem.message} (#{problem.source})"
        box << button(text, variant: :quiet, test_id: "data-problem:#{idx}") { focus_data_problem(problem) }
      end
    end
    panel << box
  end

  private def build_data_chart_tab(panel : Entity, doc : D::DataDocument) : Nil
    unless doc.table?
      panel << label("Charts require a table document.", muted: true, size: 12_f32)
      return
    end
    numeric_fields = doc.schema.fields.select(&.kind.number?)
    if numeric_fields.empty?
      panel << label("No numeric columns to plot.", muted: true, size: 12_f32)
      return
    end

    controls = inline
    controls << button("Bar", variant: :quiet, marked: @data_chart_mode.bar?, test_id: "data-chart-mode:bar") do
      set_data_chart_mode(E::DataChart::Mode::Bar)
    end
    controls << button("Line", variant: :quiet, marked: @data_chart_mode.line?, test_id: "data-chart-mode:line") do
      set_data_chart_mode(E::DataChart::Mode::Line)
    end
    controls << label("Columns:", muted: true, size: 11_f32)
    numeric_fields.each do |num_field|
      active = @data_chart_columns.includes?(num_field.key)
      controls << button(num_field.label || num_field.key, variant: :quiet, marked: active, test_id: "data-chart-col:#{num_field.key}") do
        if @data_chart_columns.includes?(num_field.key)
          @data_chart_columns.delete(num_field.key) if @data_chart_columns.size > 1
        else
          @data_chart_columns << num_field.key
        end
        invalidate_data_ui
      end
    end
    panel << controls

    series = E::DataChart.extract_series(doc.schema, @data_cached_rows, @data_chart_columns)
    labels = @data_cached_rows.map(&.[0])
    widget, drawing = E::DataChart.build_widget(series, labels, @data_chart_mode, @font)
    @data_chart_drawing = drawing
    panel << widget
  end

  # ---- Right Inspector: Row Editor & Used By ----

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
    resolved = document.resolved(row)
    document.schema.fields.each { |info| panel << data_field_line(info, row, values, resolved, document) }
    unless document.note_columns.empty? || row.nil?
      panel << label("Notes (editor-only)", muted: true, size: 12_f32)
      document.note_columns.each do |note_col|
        key = "#{D::DataDocument::NOTE_PREFIX}#{note_col}"
        line = inline
        line << label(note_col, muted: true, size: 12_f32)
        input = U::TextField.new(document.note(note_col, row), @font, 12_f32)
        ctrl = field(input, note_col, test_id: "data-note:#{note_col}")
        on_return(ctrl) { command { commit_cell_text(document, row, key, input.buffer.text) } }
        line << ctrl
        panel << line
      end
    end
    if row && (session = @project_session)
      build_data_used_by(panel, session, file.reference, row)
    end
  end

  private def build_data_used_by(panel : Entity, session : E::ProjectSession, table_ref : String, row_id : String) : Nil
    usages = session.row_used_by(table_ref, row_id)
    heading = label("Used By (#{usages.size})", size: 13_f32)
    heading << U::Semantics.new(:text, "Used By (#{usages.size})", test_id: "data-used-by")
    panel << heading
    if usages.empty?
      panel << label("Not referenced by any scene or table.", muted: true, size: 11_f32)
      return
    end
    usages.each do |usage|
      panel << button(usage.location, variant: :quiet,
        test_id: "data-used-by:#{usage.document}:#{usage.node_or_row}") do
        jump_to_data_usage(usage)
      end
    end
  end

  # One field of the row editor: computed badge, DataReference picker, enum table, or value_control.
  private def data_field_line(info : D::Field, row : String?, values : Hash(String, JSON::Any),
                              resolved : Hash(String, JSON::Any), doc : D::DataDocument) : Entity
    if formula = doc.formula?(info.key)
      line = inline
      line << label("ƒ #{field_label(info)}", muted: true, size: 12_f32)
      line << spacer
      line << label("#{field_text(resolved[info.key]?)}  (= #{formula})", size: 12_f32)
      return line
    end

    if info.kind.data_reference?
      return data_reference_inspector_line(info, row, values, doc)
    end

    if enum_table = info.enum_table
      return data_enum_table_inspector_line(info, enum_table, row, values)
    end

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

  private def data_reference_inspector_line(info : D::Field, row : String?, values : Hash(String, JSON::Any),
                                            doc : D::DataDocument) : Entity
    box = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, gap: 3_f32, shrink: 0_f32)))
    header = inline
    header << label(field_label(info), muted: true, size: 12_f32)
    current = values[info.key]?.try(&.as_h?)
    cur_table = current.try(&.["table"]?).try(&.as_s?)
    cur_row = current.try(&.["row"]?).try(&.as_s?)
    header << label(cur_table && cur_row ? "#{cur_table}.#{cur_row}" : "Unset", size: 12_f32)
    if cur_table && cur_row
      header << button("Go to Row", variant: :quiet, test_id: "data-goto-ref:#{info.key}") do
        open_data(cur_table)
        select_data_row(cur_row)
      end
    end
    if values.has_key?(info.key) && !info.required?
      header << button("Reset", variant: :quiet, test_id: "data-reset:#{info.key}") { apply_data([D::DataOperation.unset(row, info.key)]) }
    end
    box << header

    choices = -> do
      list = [] of E::ReferenceChoice
      doc.registry.data_table_ids(info.reference_type).each do |tbl|
        doc.registry.data_table_rows(tbl).each do |(rid, rlabel)|
          list << E::ReferenceChoice.new("#{tbl}\0#{rid}", rlabel, "#{tbl}.#{rid}")
        end
      end
      list
    end
    picker = E::ReferencePicker.new(choices, -> { (cur_table && cur_row) ? "#{cur_table}\0#{cur_row}" : nil }, @font,
      test_id: "data-ref-picker:#{info.key}", none: !info.required?, limit: 12) do |picked|
      if picked
        tbl, rid = picked.split('\0', 2)
        apply_data([D::DataOperation.set(row, info.key, JSON::Any.new({"table" => JSON::Any.new(tbl), "row" => JSON::Any.new(rid)}))])
      else
        apply_data([D::DataOperation.unset(row, info.key)])
      end
    end
    box << picker.entity
    box
  end

  private def data_enum_table_inspector_line(info : D::Field, enum_table : String, row : String?,
                                             values : Hash(String, JSON::Any)) : Entity
    box = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, gap: 2_f32, shrink: 0_f32)))
    header = inline
    header << label("#{field_label(info)} (#{enum_table})", muted: true, size: 12_f32)
    current = values[info.key]?.try(&.as_s?) || info.default.try(&.as_s?)
    if values.has_key?(info.key) && (!info.required? || info.default)
      header << button("Reset", variant: :quiet, test_id: "data-reset:#{info.key}") { apply_data([D::DataOperation.unset(row, info.key)]) }
    end
    box << header
    pills = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, gap: 4_f32, shrink: 0_f32)))
    @registry.enum_table_options(enum_table).each do |(opt_id, opt_label)|
      pills << button(opt_label, variant: :quiet, marked: current == opt_id,
        test_id: "data-enum:#{info.key}:#{opt_id}") do
        apply_data([D::DataOperation.set(row, info.key, JSON::Any.new(opt_id))])
      end
    end
    box << pills
    box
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
        command { rename_data_row(row, id) }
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

  private def data_defaults(schema : D::Schema) : Hash(String, JSON::Any)
    schema.fields.each_with_object({} of String => JSON::Any) do |info, values|
      next unless info.required? && info.default.nil?
      values[info.key] = blank_value(info)
    end
  end
end
