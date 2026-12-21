require "garnet-ui"

module Garnet::Editor
  # One row of a `HierarchyTree`: an item (a node) or a section header.
  #
  # *key* identifies the row to its `TreeSource`. *hidden* and *locked*
  # are nil for rows without those toggles. *element* names the row for
  # `UI::Attention`, and *fingerprint* says when it changed.
  record TreeRow, key : String, label : String, test_id : String, depth : Int32 = 0, header : Bool = false,
    expandable : Bool = false, expanded : Bool = false, muted : Bool = false, hidden : Bool? = nil,
    locked : Bool? = nil, renamable : Bool = false, element : String? = nil, fingerprint : UInt64 = 0_u64,
    name : String = "" do
    # The text a rename starts from.
    def rename_text : String
      name.empty? ? label : name
    end
  end

  # Where a dragged row lands relative to the row it is dropped on.
  enum DropPlace
    Before
    Into
    After

    def self.at(fraction)
      fraction < 0.25 ? Before : (fraction > 0.75 ? After : Into)
    end
  end

  # What a `HierarchyTree` shows and what its rows do. Modes subclass it
  # for their own trees (scene nodes, assets, UI elements…); the widget
  # pulls `#rows` and `#selection_revision` every frame and rebuilds
  # nothing unless a revision moved.
  abstract class TreeSource
    # Increments whenever `#rows` would return something else.
    abstract def revision : UInt64
    # The rows, in display order: collapsed branches' children left out.
    abstract def rows : Array(TreeRow)
    # Increments whenever `#selected?` would answer differently.
    abstract def selection_revision : UInt64
    abstract def selected?(row : TreeRow) : Bool

    # A row's label was clicked: *range* (Shift) extends the selection
    # from the anchor, *toggle* (⌘, or Ctrl elsewhere) adds or removes it.
    abstract def activate(row : TreeRow, range : Bool, toggle : Bool) : Nil

    # A row was double-clicked. By default this renames it when it can be.
    def open(row : TreeRow, tree : HierarchyTree) : Nil
      tree.begin_rename(row.key) if row.renamable
    end

    def toggle_expanded(row : TreeRow) : Nil
    end

    def toggle_hidden(row : TreeRow) : Nil
    end

    def toggle_locked(row : TreeRow) : Nil
    end

    # Renames *row* to *name*, raising to refuse.
    def rename(row : TreeRow, name : String) : Nil
    end

    # Drops *row* onto *target* (a drag between rows).
    def drop(row : TreeRow, target : TreeRow) : Nil
    end

    # Drops *row* before, onto or after *target*: a drop on the top or
    # bottom quarter of a row places it beside the row rather than in it.
    # By default only a drop onto the row does anything (`#drop`).
    def drop(row : TreeRow, target : TreeRow, place : DropPlace) : Nil
      drop(row, target) if place.into?
    end

    # Drops *row* at window point *x*, *y* outside the tree, such as onto
    # an inspector's reference field. Does nothing by default.
    def drop_outside(row : TreeRow, x : Float32, y : Float32) : Nil
    end

    # The payload kinds rows take from drags that start elsewhere, such
    # as assets from the Assets mode (see `UI::Droppable`). None by default.
    def drop_kinds : Array(String)
      [] of String
    end

    # Whether *row* takes a drop of *payload*.
    def accepts_drop?(row : TreeRow, payload : UI::DragPayload) : Bool
      false
    end

    # *payload* was dropped on *row*.
    def drop_payload(row : TreeRow, payload : UI::DragPayload) : Nil
    end

    # Reports an error a row action raised.
    def report(error : Exception) : Nil
      raise error
    end
  end

  # A virtualized tree for editor panels. Only the visible rows exist as
  # entities: the list keeps one slot per visible row and binds each slot
  # to the row at its `UI::RowIndex`, so trees of any size cost the same.
  #
  # Each row has an indent, a disclosure triangle for branches, its label
  # (click to select, Shift and ⌘/Ctrl to extend, double-click or
  # `#begin_rename` to rename in place, drag onto another row to drop it
  # there) and, where the source gives them, eye and lock toggles.
  #
  # ```
  # tree = Editor::HierarchyTree.new(source, font, theme)
  # panel << tree.entity
  # ```
  class HierarchyTree
    ROW_HEIGHT = 25_f32
    INDENT     = 11_f32
    MAX_INDENT =      8
    # Two clicks on a row this close together open it.
    DOUBLE_CLICK = 400.milliseconds

    alias U = Garnet::UI
    alias L = Garnet::Layout

    DISCLOSURE_RIGHT = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0)
      path.line_to(8, 4)
      path.line_to(0, 8)
      path.close
    end
    DISCLOSURE_DOWN = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0)
      path.line_to(8, 0)
      path.line_to(4, 8)
      path.close
    end
    EYE_OPEN = Garnet::Vector::Path.build do |path|
      path.move_to(0, 5)
      path.quadratic_to(6, -1, 12, 5)
      path.quadratic_to(6, 11, 0, 5)
      path.close
      path.circle(6, 5, 2)
    end
    EYE_SHUT = Garnet::Vector::Path.build do |path|
      path.move_to(0, 4)
      path.quadratic_to(6, 9, 12, 4)
      path.line_to(12, 6)
      path.quadratic_to(6, 11, 0, 6)
      path.close
    end
    LOCK_SHUT = Garnet::Vector::Path.build do |path|
      path.rect(0, 5, 10, 7)
      path.move_to(2, 5)
      path.line_to(2, 2)
      path.quadratic_to(5, -1, 8, 2)
      path.line_to(8, 5)
      path.line_to(6.6, 5)
      path.line_to(6.6, 2.6)
      path.quadratic_to(5, 1, 3.4, 2.6)
      path.line_to(3.4, 5)
      path.close
    end
    LOCK_OPEN = Garnet::Vector::Path.build do |path|
      path.rect(0, 5, 10, 7)
      path.move_to(2, 5)
      path.line_to(2, 2)
      path.quadratic_to(5, -1, 8, 2)
      path.line_to(8, 3)
      path.line_to(6.6, 3)
      path.line_to(6.6, 2.6)
      path.quadratic_to(5, 1, 3.4, 2.6)
      path.line_to(3.4, 5)
      path.close
    end

    getter source : TreeSource
    # The list element to put in a panel.
    getter entity : Entity = Entity.new
    # The key of the row being renamed, if any.
    getter renaming : String?
    @rows = [] of TreeRow
    @seen = UInt64::MAX
    @rename_revision = 0_u64
    @last_click : Tuple(String, Time::Instant)?
    @slots = [] of Entity

    def initialize(@source : TreeSource, @font : Garnet::Text::FontFamily, @theme : U::Theme)
      tree = self
      @entity = U::Widgets.virtual_list(-> { tree.rows.size }, ROW_HEIGHT) { |slot| tree.build_slot(slot) }
      @entity << U::Semantics.new(:tree, "Hierarchy")
    end

    # The rows shown now, refreshed from the source when its revision moved.
    def rows : Array(TreeRow)
      revision = @source.revision
      unless revision == @seen
        @seen = revision
        @rows = @source.rows
        @index = nil
        if (key = @renaming) && !@rows.any?(&.key.==(key))
          @renaming = nil
          @rename_revision &+= 1
        end
      end
      @rows
    end

    @index : Hash(String, Int32)?

    # The position of the row with *key*, if it is shown.
    def index(key : String) : Int32?
      rows
      (@index ||= @rows.each_with_index.to_h { |row, position| {row.key, position} })[key]?
    end

    # Shows *key*'s row in place of its label as a text field holding its
    # name, focused; Return renames it, Escape or clicking away cancels.
    # Scrolls the row into view. Returns false when it isn't shown or
    # can't be renamed.
    def begin_rename(key : String) : Bool
      at = index(key) || return false
      return false unless @rows[at].renamable
      @renaming = key
      @rename_revision &+= 1
      reveal(key)
      true
    end

    def cancel_rename : Nil
      return unless @renaming
      @renaming = nil
      @rename_revision &+= 1
    end

    # Scrolls so *key*'s row is visible.
    def reveal(key : String) : Nil
      at = index(key) || return
      position = @entity[U::Scroll].position
      height = @entity[U::Box]?.try(&.rect.height) || return
      top = at * ROW_HEIGHT
      if top < position.offset
        position.offset = top
      elsif top + ROW_HEIGHT > position.offset + height
        position.offset = top + ROW_HEIGHT - height
      end
    end

    # The row a slot shows now.
    def row_at(slot : Entity) : TreeRow?
      rows[slot[U::RowIndex].value]?
    end

    # The row under window point *x*, *y* and where a drop there lands: the
    # top and bottom quarters of a node's row are beside it, the rest (and
    # all of a header) in it.
    def drop_target(x : Float32, y : Float32) : Tuple(TreeRow, DropPlace)?
      @slots.each do |slot|
        next unless slot[U::Style].layout.display?
        rect = slot[U::Bounds]?.try(&.rect) || next
        next unless rect.x <= x < rect.x + rect.width && rect.y <= y < rect.y + rect.height
        row = row_at(slot) || return
        return {row, DropPlace::Into} if row.header
        fraction = (y - rect.y) / rect.height
        return {row, DropPlace.at(fraction)}
      end
      nil
    end

    # Whether window point *x*, *y* is over the tree.
    def inside?(x : Float32, y : Float32) : Bool
      rect = @entity[U::Bounds]?.try(&.rect) || return false
      rect.x <= x < rect.x + rect.width && rect.y <= y < rect.y + rect.height
    end

    # The row under window point (*x*, *y*), if any.
    def row_under(x : Float32, y : Float32) : TreeRow?
      @slots.each do |slot|
        next unless slot[U::Style].layout.display?
        rect = slot[U::Bounds]?.try(&.rect) || next
        return row_at(slot) if rect.x <= x < rect.x + rect.width && rect.y <= y < rect.y + rect.height
      end
      nil
    end

    protected def build_slot(slot : Entity) : Entity
      @slots << slot
      slot << U::Bounds.new
      U.build(@font, text_size: 13) do |gui|
        gui.row(align: :center, gap: 2, height: ROW_HEIGHT, grow: 1) do
          indent = gui.panel(width: 0, shrink: 0)
          holder = gui.panel(width: 19, height: 24, shrink: 0) do
            gui.button(nil, U::CursorHint.new(:hand), width: 19, height: 24, padding: 6, shrink: 0)
          end
          disclosure = holder.children.first
          label = gui.button("", style: U::Style.new(layout: L::Style.new(grow: 1_f32, basis: L::Length.points(0_f32),
            height: L::Length.points(ROW_HEIGHT), padding: 4_f32), clip: true, rounded_clip: false))
          label << U::Bounds.new
          rename = U::TextField.new("", @font, 13_f32)
          editor = gui.add(U::Widgets.text_field(rename, U::Style.new(layout: L::Style.new(grow: 1_f32,
            basis: L::Length.points(0_f32), height: L::Length.points(ROW_HEIGHT - 2), padding: 3_f32, display: false),
            background: @theme.color(:background), rounded_clip: false)))
          editor << U::BoxStyle.new(fill: :background, radius: 3_f32, border: U::Border.new(1_f32, :primary))
          eye = gui.button(nil, U::CursorHint.new(:hand), width: 22, height: 22, padding: 5, shrink: 0)
          lock = gui.button(nil, U::CursorHint.new(:hand), width: 22, height: 22, padding: 5, shrink: 0)
          content = gui.parent || raise "unreachable"
          parts = Parts.new(slot, content, indent, holder, disclosure, label, editor, rename, eye, lock)
          bind_slot(parts)
          wire(parts)
        end
      end
    end

    # The entities of one slot, built once and reused for whatever row it shows.
    private record Parts, slot : Entity, content : Entity, indent : Entity, holder : Entity, disclosure : Entity,
      label : Entity, editor : Entity, rename : U::TextField, eye : Entity, lock : Entity

    private def bind_slot(parts : Parts) : Nil
      tree = self
      source = @source
      slot = parts.slot
      hover = parts.label[U::Interactive].state
      parts.content << U::Bind.apply(-> { {slot[U::RowIndex].value, source.revision, source.selection_revision,
                                           tree.rename_revision, hover.hovered? || hover.focused?} }) do |_node, state|
        if row = tree.row_at(slot)
          show_row(parts, row, source.selected?(row), state[4])
          show_label(parts, row, tree.renaming == row.key)
        end
      end
    end

    # The row's highlight, attention name, indent and disclosure.
    private def show_row(parts : Parts, row : TreeRow, selected : Bool, hovered : Bool) : Nil
      content = parts.content
      content << U::BoxStyle.new(fill: selected ? :accent : (hovered ? :background : nil),
        left: selected ? U::Border.new(2_f32, :primary) : nil)
      if element = row.element
        content << Garnet::Name.new(element)
        content << U::Fingerprint.new(row.fingerprint)
      else
        content.delete(Garnet::Name)
        content.delete(U::Fingerprint)
      end
      indent = parts.indent
      indent << indent[U::Style].with_layout(L::Style.new(width: L::Length.points({row.depth, MAX_INDENT}.min * INDENT),
        shrink: 0_f32))
      parts.holder << parts.holder[U::Style].with_display(!row.header)
      disclosure = parts.disclosure
      disclosure << disclosure[U::Style].with_display(row.expandable)
      return unless row.expandable
      disclosure << U::Icon.new(row.expanded ? DISCLOSURE_DOWN : DISCLOSURE_RIGHT, :muted)
      disclosure << U::Semantics.new(:button, "#{row.expanded ? "Collapse" : "Expand"} #{row.label}",
        test_id: "disclosure:#{row.key}")
    end

    # The row's label or, while it is renamed, its name field, and its toggles.
    private def show_label(parts : Parts, row : TreeRow, renaming : Bool) : Nil
      label, editor = parts.label, parts.editor
      color = @theme.color(row.muted ? :muted : :foreground)
      label << U::Caption.new(U::Label.new(row.label, @font, row.header ? 12_f32 : 13_f32, color))
      label << U::Semantics.new(row.header ? U::Role::Button : U::Role::TreeItem, row.label, test_id: row.test_id)
      label << label[U::Style].with_display(!renaming)
      editor << editor[U::Style].with_display(renaming)
      if renaming && editor[U::Semantics]?.try(&.test_id) != "rename:#{row.key}"
        parts.rename.buffer.replace_all(row.rename_text)
        editor << U::Semantics.new(:text_field, "Rename #{row.label}", test_id: "rename:#{row.key}")
        editor << U::RequestFocus.new
      elsif !renaming
        editor << U::Semantics.new(:text_field, "Rename")
      end
      hidden, locked = row.hidden, row.locked
      toggle(parts.eye, hidden, hidden ? EYE_SHUT : EYE_OPEN, "#{hidden ? "Show" : "Hide"} #{row.label}", "hide:#{row.key}")
      toggle(parts.lock, locked, locked ? LOCK_SHUT : LOCK_OPEN, "#{locked ? "Unlock" : "Lock"} #{row.label}", "lock:#{row.key}")
    end

    # Shows a row's eye or lock toggle: bright when on, faint when off,
    # and not at all when the row has none.
    private def toggle(button : Entity, state : Bool?, icon : Garnet::Vector::Path, name : String, test_id : String) : Nil
      button << button[U::Style].with_display(!state.nil?)
      return if state.nil?
      button << U::Icon.new(icon, state ? :foreground : :border)
      button << U::Semantics.new(:button, name, test_id: test_id)
    end

    protected def rename_revision : UInt64
      @rename_revision
    end

    private def wire(parts : Parts) : Nil
      source = @source
      on_row(parts.slot, parts.disclosure) { |row| source.toggle_expanded(row) }
      on_row(parts.slot, parts.eye) { |row| source.toggle_hidden(row) }
      on_row(parts.slot, parts.lock) { |row| source.toggle_locked(row) }
      wire_clicks(parts)
      wire_drag(parts)
      wire_payload_drop(parts)
      wire_rename(parts)
    end

    # Rows take drags from other panels when the source names payload kinds.
    private def wire_payload_drop(parts : Parts) : Nil
      kinds = @source.drop_kinds
      return if kinds.empty?
      tree, source, slot = self, @source, parts.slot
      parts.label << U::Droppable.new(kinds, ->(payload : U::DragPayload) {
        (row = tree.row_at(slot)) ? source.accepts_drop?(row, payload) : false
      })
      parts.label[U::Interactive].state.on(:drop) do |event|
        payload = event.payload || next
        event.defer do
          row = tree.row_at(slot) || next
          guard(source) { source.drop_payload(row, payload) }
        end
      end
    end

    # A click selects; two plain clicks on the same row open it.
    private def wire_clicks(parts : Parts) : Nil
      tree, source, slot = self, @source, parts.slot
      parts.label[U::Interactive].state.on(:click) do |event|
        range, toggle = event.shift?, event.primary?
        event.defer do
          row = tree.row_at(slot) || next
          now = Time.instant
          last = @last_click
          @last_click = range || toggle ? nil : {row.key, now}
          if last && @last_click && last[0] == row.key && now - last[1] <= DOUBLE_CLICK
            @last_click = nil
            guard(source) { source.open(row, tree) }
          else
            cancel_rename
            guard(source) { source.activate(row, range, toggle) }
          end
        end
      end
    end

    # Dragging a row onto another drops it there; dropping it outside the
    # tree hands it to `TreeSource#drop_outside`.
    private def wire_drag(parts : Parts) : Nil
      tree, source, slot = self, @source, parts.slot
      state = parts.label[U::Interactive].state
      start = nil.as(Tuple(Float32, Float32)?)
      state.on(:pointer_down) { |event| start = {event.x, event.y} }
      state.on(:pointer_cancel) { |_event| start = nil }
      state.on(:pointer_up) do |event|
        origin, start = start, nil
        next unless origin && (event.x - origin[0]).abs + (event.y - origin[1]).abs > 8_f32
        row = tree.row_at(slot)
        next unless row
        x, y = event.x, event.y
        if found = tree.drop_target(x, y)
          next if found[0].key == row.key
          target, place = found
          event.prevent_default
          event.defer { guard(source) { source.drop(row, target, place) } }
        elsif !tree.inside?(x, y)
          event.prevent_default
          event.defer { guard(source) { source.drop_outside(row, x, y) } }
        end
      end
    end

    # Return in the name field renames; leaving it cancels.
    private def wire_rename(parts : Parts) : Nil
      tree, source, slot, rename = self, @source, parts.slot, parts.rename
      typing = parts.editor[U::Interactive].state
      typing.on(:click) do |event|
        # Return activates a text field without a pointer position.
        next if event.local_position
        event.defer do
          row = tree.row_at(slot)
          next unless row && tree.renaming == row.key
          text = rename.buffer.text.strip
          cancel_rename
          guard(source) { source.rename(row, text) } unless text.empty? || text == row.rename_text
        end
      end
      typing.on(:blur) { |event| event.defer { cancel_rename if tree.renaming == tree.row_at(slot).try(&.key) } }
    end

    private def on_row(slot : Entity, control : Entity, &action : TreeRow ->) : Nil
      source = @source
      control[U::Interactive].state.on(:click) do |event|
        event.defer do
          row = row_at(slot)
          guard(source) { action.call(row) } if row
        end
      end
    end

    private def guard(source : TreeSource, &) : Nil
      yield
    rescue error : Garnet::Error | ArgumentError | KeyError | IO::Error | JSON::ParseException
      source.report(error)
    end
  end
end
