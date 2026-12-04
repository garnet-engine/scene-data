require "./data_view"

# Center interactive spreadsheet grid for the Data mode:
# virtualized row windowing, frozen `id` column, resizable & reorderable
# sortable columns, `ƒ` computed column markers, multi-cell rectangular
# selection, and type-aware in-cell editors (including nested sub-grids for
# arrays and records, number drag-scrubbing, color swatches, enum/enum-table
# dropdowns, and searchable `DataReference` pickers with "Go to Row").
class Garnet::Editor::Workspace
  DATA_SEL_FILL      = Garnet::Color.srgb(0.20_f32, 0.34_f32, 0.54_f32, 0.55_f32)
  DATA_FOCUS_BORDER  = Garnet::Color.srgb(0.42_f32, 0.72_f32, 0.98_f32, 1.0_f32)
  DATA_COMPUTED_FILL = Garnet::Color.srgb(0.16_f32, 0.18_f32, 0.24_f32, 0.65_f32)
  DATA_ERROR_BORDER  = Garnet::Color.srgb(0.92_f32, 0.34_f32, 0.36_f32, 1.0_f32)
  DATA_HEADER_FILL   = Garnet::Color.srgb(0.14_f32, 0.16_f32, 0.20_f32, 1.0_f32)

  private def build_data_grid(file : E::DataFile?) : Nil
    panel = @data_grid || return
    clear(panel)
    unless file
      panel << label("Choose a data asset to edit", muted: true)
      return
    end
    doc = file.document
    unless doc.table?
      panel << label("One record; edit its fields in the inspector on the right.", muted: true, size: 12_f32)
      return
    end

    # Track scroll position to shift virtualized window on large tables.
    attach_virtual_scroll_hook(panel)

    cols = @data_cached_cols
    rows = @data_cached_rows
    panel << build_data_grid_header(doc, cols)

    if rows.empty?
      empty_msg = @data_active_view ? "No rows match view #{@data_active_view}." : "No rows yet; add one on the right or import a CSV file."
      panel << label(empty_msg, muted: true, size: 12_f32)
      return
    end

    render_virtual_rows(panel, doc, rows, cols)
  end

  private def attach_virtual_scroll_hook(panel : Entity) : Nil
    panel << U::BeforeLayout.new do
      if scroll = panel[U::Scroll]?
        want = (scroll.position.offset / DATA_ROW_HEIGHT).to_i.clamp(0, {0, @data_cached_rows.size - 1}.max)
        if (want - @data_virtual_start).abs >= (DATA_VIRTUAL_WINDOW // 3)
          @data_virtual_start = want
          invalidate_data_ui
        end
      end
    end
  end

  private def render_virtual_rows(panel : Entity, doc : D::DataDocument, rows : Array(D::DataDocument::Row), cols : Array(String)) : Nil
    start_idx = @data_virtual_start.clamp(0, {0, rows.size - 1}.max)
    end_idx = {rows.size, start_idx + DATA_VIRTUAL_WINDOW}.min
    add_virtual_spacer(panel, start_idx)
    problem_cells = build_problem_cell_set
    bounds = data_selection_bounds
    (start_idx...end_idx).each do |row_idx|
      row_id, row_values = rows[row_idx]
      panel << build_data_grid_row(doc, row_idx, row_id, row_values, cols, bounds, problem_cells)
      if (editing = @data_editing_cell) && editing[0] == row_id
        build_inline_expanded_editor(doc, row_id, editing[1]).try { |detail| panel << detail }
      end
    end
    add_virtual_spacer(panel, rows.size - end_idx)
  end

  private def add_virtual_spacer(panel : Entity, row_count : Int32) : Nil
    return unless row_count > 0
    panel << U::Widgets.panel(U::Style.new(layout: L::Style.new(
      height: L::Length.points(row_count.to_f32 * DATA_ROW_HEIGHT), shrink: 0_f32)))
  end

  private def build_problem_cell_set : Set(Tuple(String, String))
    set = Set(Tuple(String, String)).new
    @data_cached_problems.each do |prob|
      if (r = prob.row) && (k = prob.key)
        set << {r, k}
      end
    end
    set
  end

  private def data_col_width(key : String) : Float32
    @data_col_widths[key]? || DATA_DEFAULT_COL_W
  end

  private def build_data_grid_header(doc : D::DataDocument, cols : Array(String)) : Entity
    header = U::Widgets.panel(U::Style.new(layout: L::Style.new(
      direction: :row, align: :center, height: L::Length.points(DATA_ROW_HEIGHT),
      padding: 2_f32, gap: 4_f32, shrink: 0_f32)))
    header << U::BoxStyle.new(fill: DATA_HEADER_FILL, bottom: U::Border.new(1_f32, :border))

    # Frozen ID header (sortable) + horizontal scroll controls keeping ID pinned
    id_box = U::Widgets.panel(U::Style.new(layout: L::Style.new(
      direction: :row, align: :center, width: L::Length.points(DATA_ID_COL_W),
      height: L::Length.points(24_f32), gap: 2_f32, shrink: 0_f32), clip: true))
    id_btn = button("ID#{sort_arrow("id")}", variant: :quiet, test_id: "data-col:id") { cycle_data_sort("id") }
    id_btn << id_btn[U::Style].with_layout(L::Style.new(grow: 1_f32, min_width: 0_f32,
      height: L::Length.points(22_f32), padding: 2_f32))
    id_box << id_btn
    if cols.size > 5
      hl = button("◀", variant: :quiet, enabled: @data_col_offset > 0, test_id: "data-hscroll-left") do
        @data_col_offset = {@data_col_offset - 1, 0}.max
        invalidate_data_ui
      end
      hl << hl[U::Style].with_layout(L::Style.new(width: L::Length.points(16_f32), height: L::Length.points(20_f32), shrink: 0_f32))
      id_box << hl
      hr = button("▶", variant: :quiet, enabled: @data_col_offset < cols.size - 1, test_id: "data-hscroll-right") do
        @data_col_offset = {@data_col_offset + 1, cols.size - 1}.min
        invalidate_data_ui
      end
      hr << hr[U::Style].with_layout(L::Style.new(width: L::Length.points(16_f32), height: L::Length.points(20_f32), shrink: 0_f32))
      id_box << hr
    end
    header << id_box

    offset = @data_col_offset.clamp(0, {0, cols.size - 1}.max)
    cols[offset..].each_with_index do |key, rel_idx|
      header << build_column_header_cell(doc, key, offset + rel_idx, cols.size)
    end
    header
  end

  private def build_column_header_cell(doc : D::DataDocument, key : String, col_idx : Int32, total_cols : Int32) : Entity
    width = data_col_width(key)
    cell = U::Widgets.panel(U::Style.new(layout: L::Style.new(
      direction: :row, align: :center, width: L::Length.points(width),
      height: L::Length.points(24_f32), gap: 2_f32, shrink: 0_f32), clip: true))

    prefix = if doc.computed?(key)
               "ƒ "
             elsif D::DataDocument.note_key?(key)
               "✎ "
             else
               ""
             end
    col_label = if note_name = D::DataDocument.note_key?(key)
                  note_name
                elsif info = doc.schema.field?(key)
                  field_label(info)
                else
                  key
                end

    title = "#{prefix}#{col_label}#{sort_arrow(key)}"
    hdr_btn = button(title, variant: :quiet, test_id: "data-col:#{key}") { cycle_data_sort(key) }
    hdr_btn << hdr_btn[U::Style].with_layout(L::Style.new(grow: 1_f32, min_width: 0_f32,
      height: L::Length.points(22_f32), padding: 2_f32))
    cell << hdr_btn

    if col_idx > 0
      left_btn = button("‹", variant: :quiet, test_id: "data-col-left:#{key}") { reorder_data_column(key, -1) }
      left_btn << left_btn[U::Style].with_layout(L::Style.new(width: L::Length.points(14_f32), height: L::Length.points(20_f32), shrink: 0_f32))
      cell << left_btn
    end
    if col_idx < total_cols - 1
      right_btn = button("›", variant: :quiet, test_id: "data-col-right:#{key}") { reorder_data_column(key, 1) }
      right_btn << right_btn[U::Style].with_layout(L::Style.new(width: L::Length.points(14_f32), height: L::Length.points(20_f32), shrink: 0_f32))
      cell << right_btn
    end

    # Drag-resizable column divider
    handle = U::Widgets.panel(U::Style.new(layout: L::Style.new(
      width: L::Length.points(5_f32), height: L::Length.points(20_f32), shrink: 0_f32)))
    handle << U::Interactive.new
    handle << U::CursorHint.new(:resize_horizontal)
    handle << U::Semantics.new(:column_header, "Resize #{key}", test_id: "data-col-resize:#{key}")
    drag_start_x = 0_f32
    drag_start_w = width
    dragging_col = false
    handle[U::Interactive].state.on(:pointer_down) do |event|
      drag_start_x = event.x
      drag_start_w = data_col_width(key)
      dragging_col = true
    end
    handle[U::Interactive].state.on(:pointer_move) do |event|
      next unless dragging_col
      new_w = (drag_start_w + (event.x - drag_start_x)).clamp(56_f32, 360_f32)
      if (new_w - data_col_width(key)).abs >= 4_f32
        @data_col_widths[key] = new_w
        event.defer { invalidate_data_ui }
      end
    end
    handle[U::Interactive].state.on(:pointer_up) { dragging_col = false }
    cell << handle
    cell
  end

  private def sort_arrow(key : String) : String
    if @data_sort.first? == key
      " ▲"
    elsif @data_sort.first? == "-#{key}"
      " ▼"
    else
      ""
    end
  end

  private def cycle_data_sort(key : String) : Nil
    if @data_sort.first? == key
      @data_sort = ["-#{key}"]
    elsif @data_sort.first? == "-#{key}"
      @data_sort = [] of String
    else
      @data_sort = [key]
    end
    invalidate_data_ui
  end

  private def reorder_data_column(key : String, delta : Int32) : Nil
    order = @data_cached_cols.dup
    idx = order.index(key) || return
    target = (idx + delta).clamp(0, order.size - 1)
    return if target == idx
    order.swap(idx, target)
    @data_col_order = order
    invalidate_data_ui
  end

  private def build_data_grid_row(doc : D::DataDocument, row_idx : Int32, row_id : String,
                                  row_values : D::DataDocument::Values, cols : Array(String),
                                  bounds : Tuple(Range(Int32, Int32), Range(Int32, Int32))?,
                                  problem_cells : Set(Tuple(String, String))) : Entity
    row_panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(
      direction: :row, align: :center, height: L::Length.points(DATA_ROW_HEIGHT),
      padding: 2_f32, gap: 4_f32, shrink: 0_f32)))

    # Frozen ID cell
    id_btn = button(row_id, variant: :quiet, marked: row_id == @data_row, test_id: "data-row:#{row_id}") do
      select_data_row(row_id)
    end
    id_btn << id_btn[U::Style].with_layout(L::Style.new(width: L::Length.points(DATA_ID_COL_W),
      height: L::Length.points(24_f32), padding: 3_f32, shrink: 0_f32))
    row_panel << id_btn

    offset = @data_col_offset.clamp(0, {0, cols.size - 1}.max)
    cols[offset..].each_with_index do |key, rel_idx|
      col_idx = offset + rel_idx
      selected = bounds ? (bounds[0].includes?(row_idx) && bounds[1].includes?(col_idx)) : false
      focused = (@data_row == row_id && @data_col == key)
      has_err = problem_cells.includes?({row_id, key})
      row_panel << build_data_grid_cell(doc, row_idx, col_idx, row_id, key, row_values, selected, focused, has_err)
    end
    row_panel
  end

  private def build_data_grid_cell(doc : D::DataDocument, row_idx : Int32, col_idx : Int32,
                                   row_id : String, key : String, row_values : D::DataDocument::Values,
                                   selected : Bool, focused : Bool, has_err : Bool) : Entity
    width = data_col_width(key)
    is_computed = doc.computed?(key)
    info = doc.schema.field?(key)
    editing = (@data_editing_cell == {row_id, key})

    if special = build_special_grid_cell(doc, row_idx, col_idx, row_id, key, info, row_values[key]?, width, selected, focused, has_err, is_computed, editing)
      return special
    end

    display = cell_display_text(doc, row_id, key, info, row_values[key]?)
    btn = button(display, variant: :quiet, test_id: "data-cell:#{row_id}:#{key}") { }
    btn << btn[U::Style].with_layout(L::Style.new(width: L::Length.points(width),
      height: L::Length.points(24_f32), padding: 3_f32, shrink: 0_f32))
    apply_cell_box_style(btn, selected, focused, has_err, is_computed)
    wire_cell_pointer(btn, doc, row_idx, col_idx, row_id, key, info, row_values[key]?, is_computed)
    btn
  end

  private def build_special_grid_cell(doc : D::DataDocument, row_idx : Int32, col_idx : Int32,
                                      row_id : String, key : String, info : D::Field?, val : JSON::Any?,
                                      width : Float32, selected : Bool, focused : Bool, has_err : Bool,
                                      is_computed : Bool, editing : Bool) : Entity?
    if custom = build_custom_plugin_cell(doc, row_id, key, info, val, width, selected, focused, has_err, editing)
      return custom
    end
    if editable_bool_field?(info, is_computed)
      return build_bool_cell(doc, row_idx, col_idx, row_id, key, val, width, selected, focused, has_err)
    end
    if editing && !is_computed && inline_scalar_field?(info)
      return build_inline_text_cell(doc, row_id, key, info, val, width, has_err)
    end
    return build_color_cell(row_idx, col_idx, row_id, key, val, width, selected, focused, has_err, is_computed) if info.try(&.kind.color?)
    nil
  end

  private def editable_bool_field?(info : D::Field?, is_computed : Bool) : Bool
    !is_computed && !info.nil? && info.kind.boolean? && !info.read_only?
  end

  private def build_custom_plugin_cell(doc : D::DataDocument, row_id : String, key : String, info : D::Field?,
                                       val : JSON::Any?, width : Float32, selected : Bool, focused : Bool,
                                       has_err : Bool, editing : Bool) : Entity?
    return nil unless editing && info
    plugin = data_plugins.cell_editor_for(doc.schema, info, @plugins) || return nil
    wrap = cell_shell(width, selected, focused, has_err, false)
    wrap << plugin.build(val, info, @font, ->(updated : JSON::Any) do
      apply_data([D::DataOperation.set(row_id, key, updated)])
      @data_editing_cell = nil
      nil
    end)
    wrap
  end

  private def inline_scalar_field?(info : D::Field?) : Bool
    info.nil? || info.kind.text? || info.kind.number? || info.kind.asset?
  end

  private def cell_shell(width : Float32, selected : Bool, focused : Bool, has_err : Bool, computed : Bool) : Entity
    box = U::Widgets.panel(U::Style.new(layout: L::Style.new(
      direction: :row, align: :center, width: L::Length.points(width),
      height: L::Length.points(24_f32), padding: 2_f32, gap: 4_f32, shrink: 0_f32), clip: true))
    apply_cell_box_style(box, selected, focused, has_err, computed)
    box
  end

  private def apply_cell_box_style(entity : Entity, selected : Bool, focused : Bool, has_err : Bool, computed : Bool) : Nil
    fill = if selected
             DATA_SEL_FILL
           elsif computed
             DATA_COMPUTED_FILL
           else
             nil
           end
    border = if has_err
               U::Border.new(1.5_f32, DATA_ERROR_BORDER)
             elsif focused
               U::Border.new(1.5_f32, DATA_FOCUS_BORDER)
             else
               nil
             end
    entity << U::BoxStyle.new(fill: fill, radius: 2_f32, border: border) if fill || border
  end

  private def cell_display_text(doc : D::DataDocument, row_id : String, key : String,
                                info : D::Field?, val : JSON::Any?) : String
    if note_col = D::DataDocument.note_key?(key)
      return shorten_cell(doc.note(note_col, row_id))
    end
    if info
      return format_structured_cell(info, val) if info.kind.array? || info.kind.record? || info.kind.data_reference?
    end
    text = field_text(val)
    if (units = info.try(&.units)) && !text.empty?
      text = "#{text} #{units}"
    end
    shorten_cell(text)
  end

  private def format_structured_cell(info : D::Field, val : JSON::Any?) : String
    case info.kind
    when .array?
      count = val.try(&.as_a?).try(&.size) || 0
      "[#{count} item#{count == 1 ? "" : "s"}]"
    when .record?
      keys = val.try(&.as_h?).try(&.size) || 0
      "{#{keys} field#{keys == 1 ? "" : "s"}}"
    else
      ref = val.try(&.as_h?)
      tbl = ref.try(&.["table"]?).try(&.as_s?)
      row = ref.try(&.["row"]?).try(&.as_s?)
      (tbl && row) ? shorten_cell("↗ #{tbl}.#{row}") : "—"
    end
  end

  private def shorten_cell(text : String) : String
    text.size > DATA_CELL_LIMIT ? "#{text[0, DATA_CELL_LIMIT - 1]}…" : text
  end

  private def build_bool_cell(doc : D::DataDocument, row_idx : Int32, col_idx : Int32,
                              row_id : String, key : String, val : JSON::Any?, width : Float32,
                              selected : Bool, focused : Bool, has_err : Bool) : Entity
    shell = cell_shell(width, selected, focused, has_err, false)
    checked = val.try(&.as_bool?) || false
    cb = U::Widgets.checkbox(nil, U::Style.new(layout: L::Style.new(
      width: L::Length.points(18_f32), height: L::Length.points(18_f32), shrink: 0_f32)), checked: checked)
    cb << U::Semantics.new(:checkbox, "#{row_id}.#{key}", test_id: "data-cell:#{row_id}:#{key}")
    cb[U::Interactive].state.on(:click) do |event|
      event.defer do
        next_val = cb[U::Checked].checked?
        select_data_cell(row_id, key)
        apply_data([D::DataOperation.set(row_id, key, JSON::Any.new(next_val))])
      end
    end
    shell << cb
    shell << label(checked ? "true" : "false", muted: !checked, size: 11_f32)
    shell
  end

  private def build_color_cell(row_idx : Int32, col_idx : Int32, row_id : String, key : String,
                               val : JSON::Any?, width : Float32, selected : Bool, focused : Bool,
                               has_err : Bool, is_computed : Bool) : Entity
    shell = cell_shell(width, selected, focused, has_err, is_computed)
    arr = val.try(&.as_a?) || [] of JSON::Any
    r = (arr[0]?.try { |v| D::Properties.number(v) } || 1.0).to_f32
    g = (arr[1]?.try { |v| D::Properties.number(v) } || 1.0).to_f32
    b = (arr[2]?.try { |v| D::Properties.number(v) } || 1.0).to_f32
    a = (arr[3]?.try { |v| D::Properties.number(v) } || 1.0).to_f32
    swatch = U::Widgets.panel(U::Style.new(layout: L::Style.new(
      width: L::Length.points(14_f32), height: L::Length.points(14_f32), shrink: 0_f32)))
    swatch << U::BoxStyle.new(fill: Garnet::Color.new(r, g, b, a), radius: 3_f32, border: U::Border.new(1_f32, :border))
    shell << swatch
    btn = button(shorten_cell(field_text(val)), variant: :quiet, test_id: "data-cell:#{row_id}:#{key}") do
      select_data_cell(row_id, key, edit: !is_computed)
    end
    btn << btn[U::Style].with_layout(L::Style.new(grow: 1_f32, min_width: 0_f32, height: L::Length.points(20_f32)))
    shell << btn
    shell
  end

  private def build_inline_text_cell(doc : D::DataDocument, row_id : String, key : String,
                                     info : D::Field?, val : JSON::Any?, width : Float32, has_err : Bool) : Entity
    shell = cell_shell(width, true, true, has_err, false)
    initial = if note_col = D::DataDocument.note_key?(key)
                doc.note(note_col, row_id)
              else
                field_text(val)
              end
    input = @data_inline_input
    if input.nil?
      input = U::TextField.new(initial, @font, 12_f32)
      @data_inline_input = input
    end
    ctrl = field(input, "#{row_id}.#{key}", test_id: "data-edit:#{row_id}:#{key}")
    ctrl << U::RequestFocus.new
    on_return(ctrl) do
      command do
        commit_cell_text(doc, row_id, key, input.buffer.text)
        @data_editing_cell = nil
        @data_inline_input = nil
      end
    end
    shell << ctrl
    shell
  end

  private def wire_cell_pointer(btn : Entity, doc : D::DataDocument, row_idx : Int32, col_idx : Int32,
                                row_id : String, key : String, info : D::Field?, val : JSON::Any?,
                                is_computed : Bool) : Nil
    state = btn[U::Interactive].state
    scrub = {0_f32, 0.0}
    num_field = (!is_computed && info && info.kind.number? && !info.read_only?) ? info : nil

    state.on(:pointer_down) do |event|
      if event.shift?
        event.defer { select_data_cell(row_id, key, extend_selection: true) }
        next
      end
      @data_dragging_sel = true
      num_field.try { |field_info| scrub = {event.x, initial_scrub_value(field_info, val)} }
      want_edit = should_open_cell_editor?(row_id, key, info, is_computed)
      event.defer do
        @data_inline_input = nil
        select_data_cell(row_id, key, edit: want_edit)
      end
    end

    state.on(:pointer_move) do |event|
      handle_cell_pointer_move(event, state, row_idx, col_idx, row_id, key, num_field, scrub)
    end
    state.on(:pointer_up) { @data_dragging_sel = false }
  end

  private def handle_cell_pointer_move(event : U::Event, state : U::Interaction, row_idx : Int32, col_idx : Int32,
                                       row_id : String, key : String, num_field : D::Field?,
                                       scrub : Tuple(Float32, Float64)) : Nil
    if num_field && state.pressed? && event.alt?
      apply_number_scrub(event, row_id, key, num_field, scrub[0], scrub[1])
    elsif @data_dragging_sel && !state.pressed? && @data_anchor
      @data_focus = {row_idx, col_idx}
      event.defer { invalidate_data_ui }
    end
  end

  private def initial_scrub_value(info : D::Field, val : JSON::Any?) : Float64
    val.try { |item| D::Properties.number(item) } || info.default.try { |item| D::Properties.number(item) } || 0.0
  end

  private def should_open_cell_editor?(row_id : String, key : String, info : D::Field?, is_computed : Bool) : Bool
    return false if is_computed || (info && info.read_only?)
    return true if @data_row == row_id && @data_col == key
    info ? popover_editor_field?(info) : false
  end

  private def popover_editor_field?(info : D::Field) : Bool
    return true if info.enum_table
    info.kind.in?(D::FieldKind::Enum, D::FieldKind::DataReference, D::FieldKind::Array, D::FieldKind::Record, D::FieldKind::Color)
  end

  private def apply_number_scrub(event : U::Event, row_id : String, key : String, info : D::Field,
                                 start_x : Float32, origin : Float64) : Nil
    dx = (event.x - start_x).to_f64
    return unless dx.abs >= 4.0
    step = info.step || 1.0
    next_v = stepped(origin + (dx / 4.0) * step, step)
    info.minimum.try { |low| next_v = {next_v, low}.max }
    info.maximum.try { |high| next_v = {next_v, high}.min }
    encoded = (next_v == next_v.trunc && step == step.trunc) ? JSON::Any.new(next_v.to_i64) : JSON::Any.new(next_v.round(4))
    event.defer { command { apply_data([D::DataOperation.set(row_id, key, encoded)]) } }
  end

  # Builds inline type-aware popup/sub-grid editors below the active row for
  # non-scalar kinds: enums, enum tables, colors, DataReference pickers, and
  # nested sub-grids for arrays & records (never raw JSON!).
  private def build_inline_expanded_editor(doc : D::DataDocument, row_id : String, key : String) : Entity?
    return nil if doc.computed?(key)
    info = doc.schema.field?(key) || return nil
    current = doc.values(row_id)[key]? || info.default
    if enum_table = info.enum_table
      return build_inline_enum_table_editor(row_id, key, enum_table, @registry.enum_table_options(enum_table), current.try(&.as_s?))
    end
    case info.kind
    when .enum?           then build_inline_choice_editor(row_id, key, info.options || [] of String, current.try(&.as_s?))
    when .data_reference? then build_inline_data_reference_editor(doc, row_id, info, current)
    when .color?          then build_inline_color_editor(row_id, info, current)
    when .array?, .record?
      build_inline_nested_subgrid(row_id, info, current)
    else
      nil
    end
  end

  private def build_inline_choice_editor(row_id : String, key : String, options : Array(String), current : String?) : Entity
    box = inline_popover_box("data-cell-editor:#{row_id}:#{key}")
    bar = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, gap: 4_f32, align: :center, shrink: 0_f32)))
    bar << label("#{row_id}.#{key}:", muted: true, size: 11_f32)
    options.each do |opt|
      bar << button(opt, variant: :quiet, marked: opt == current, test_id: "data-cell-choice:#{row_id}:#{key}:#{opt}") do
        apply_data([D::DataOperation.set(row_id, key, JSON::Any.new(opt))])
        @data_editing_cell = nil
      end
    end
    bar << button("×", variant: :quiet) { @data_editing_cell = nil; invalidate_data_ui }
    box << bar
    box
  end

  private def build_inline_enum_table_editor(row_id : String, key : String, table : String,
                                             options : Array(Tuple(String, String)), current : String?) : Entity
    box = inline_popover_box("data-cell-editor:#{row_id}:#{key}")
    bar = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, gap: 4_f32, align: :center, shrink: 0_f32)))
    bar << label("#{row_id}.#{key} (#{table}):", muted: true, size: 11_f32)
    options.each do |(opt_id, opt_label)|
      bar << button(opt_label, variant: :quiet, marked: opt_id == current,
        test_id: "data-cell-choice:#{row_id}:#{key}:#{opt_id}") do
        apply_data([D::DataOperation.set(row_id, key, JSON::Any.new(opt_id))])
        @data_editing_cell = nil
      end
    end
    bar << button("×", variant: :quiet) { @data_editing_cell = nil; invalidate_data_ui }
    box << bar
    box
  end

  private def build_inline_data_reference_editor(doc : D::DataDocument, row_id : String, info : D::Field,
                                                 current : JSON::Any?) : Entity
    box = inline_popover_box("data-cell-editor:#{row_id}:#{info.key}")
    cur = current.try(&.as_h?)
    cur_table = cur.try(&.["table"]?).try(&.as_s?)
    cur_row = cur.try(&.["row"]?).try(&.as_s?)

    top = inline
    top << label("Reference #{row_id}.#{info.key}:", muted: true, size: 11_f32)
    if cur_table && cur_row
      top << button("Go to Row (#{cur_table}.#{cur_row})", variant: :quiet,
        test_id: "data-goto-ref:#{row_id}:#{info.key}") do
        open_data(cur_table)
        select_data_row(cur_row)
      end
    end
    top << spacer
    top << button("×", variant: :quiet) { @data_editing_cell = nil; invalidate_data_ui }
    box << top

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
      test_id: "data-cell-ref:#{row_id}:#{info.key}", none: !info.required?, limit: 10) do |picked|
      if picked
        tbl, rid = picked.split('\0', 2)
        apply_data([D::DataOperation.set(row_id, info.key, JSON::Any.new({"table" => JSON::Any.new(tbl), "row" => JSON::Any.new(rid)}))])
      else
        apply_data([D::DataOperation.unset(row_id, info.key)])
      end
      @data_editing_cell = nil
    end
    box << picker.entity
    box
  end

  private def build_inline_color_editor(row_id : String, info : D::Field, current : JSON::Any?) : Entity
    box = inline_popover_box("data-cell-editor:#{row_id}:#{info.key}")
    arr = current.try(&.as_a?) || [JSON::Any.new(1.0), JSON::Any.new(1.0), JSON::Any.new(1.0), JSON::Any.new(1.0)]
    bar = inline
    bar << label("#{row_id}.#{info.key} RGBA:", muted: true, size: 11_f32)
    inputs = Array(U::TextField).new(4) do |idx|
      val = arr[idx]?.try { |v| D::Properties.number(v).try(&.round(3).to_s) } || (idx == 3 ? "1.0" : "0.0")
      tf = U::TextField.new(val, @font, 12_f32)
      bar << field(tf, "c#{idx}", test_id: "data-cell-color:#{row_id}:#{info.key}:#{idx}")
      tf
    end
    bar << button("Apply", variant: :quiet, test_id: "data-cell-color-apply:#{row_id}:#{info.key}") do
      command do
        nums = inputs.map { |field_input| JSON::Any.new((field_input.buffer.text.strip.to_f64? || 0.0).clamp(0.0, 1.0)) }
        apply_data([D::DataOperation.set(row_id, info.key, JSON::Any.new(nums))])
        @data_editing_cell = nil
      end
    end
    bar << button("×", variant: :quiet) { @data_editing_cell = nil; invalidate_data_ui }
    box << bar
    box
  end

  # Inline nested sub-grid for Array and Record fields (structured controls, never raw JSON).
  private def build_inline_nested_subgrid(row_id : String, info : D::Field, current : JSON::Any?) : Entity
    box = inline_popover_box("data-subgrid:#{row_id}:#{info.key}")
    header = inline
    header << label("#{row_id}.#{info.key} (#{info.kind.label})", size: 12_f32)
    header << spacer
    header << button("Done", variant: :quiet, test_id: "data-subgrid-close:#{row_id}:#{info.key}") do
      @data_editing_cell = nil
      invalidate_data_ui
    end
    box << header
    commit = ->(value : JSON::Any) do
      apply_data([D::DataOperation.set(row_id, info.key, value)])
      nil
    end
    structure(box, info, current || blank_value(info), "subgrid.#{row_id}.#{info.key}", commit)
    box
  end

  private def inline_popover_box(test_id : String) : Entity
    box = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, padding: 6_f32, gap: 4_f32, shrink: 0_f32)))
    box << U::BoxStyle.new(fill: :popover, radius: 4_f32, border: U::Border.new(1_f32, DATA_FOCUS_BORDER))
    box << U::Semantics.new(:dialog, test_id, test_id: test_id)
    box
  end
end
