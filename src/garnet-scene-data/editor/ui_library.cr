module Garnet::Editor
  class UIBuilder
    private alias Catalog = U::Declarative::Catalog
    private alias LayerRow = Tuple(JSON::Any, Int32)
    @group = "Controls"
    @search = ""
    @layers_filter = ""
    @multi = Set(String).new
    @locked = Set(String).new
    @library_key : UInt64?
    @list : Entity?
    @layer_scroll = 0_f32

    # Only view state travels alongside an edit. A direct document write or
    # replay outside this mode invalidates the correspondence with its history.
    private record LayerFocus, selected : String?, multi : Set(String), scroll : Float32, library : Float32
    @layer_undo = [] of LayerFocus
    @layer_redo = [] of LayerFocus
    @layer_revision : UInt64?
    @restored_scroll : Float32?

    private def reset_layer_history
      @layer_undo.clear
      @layer_redo.clear
      @layer_revision = @restored_scroll = nil
    end

    private def layer_focus
      offset = @restored_scroll || @list.try(&.[U::Scroll].position.offset) || 0_f32
      LayerFocus.new(@selected, @multi.dup, offset, @library[U::Scroll].position.offset)
    end

    private def remember_layer_edit(doc, previous)
      return if doc.revision == previous
      reset_layer_history unless @layer_revision == previous
      @layer_undo << layer_focus
      @layer_undo.shift if @layer_undo.size > UIDocument::HISTORY_LIMIT
      @layer_redo.clear
      @layer_revision = doc.revision
    end

    private def replay_layer_edit(doc, undo)
      reset_layer_history unless @layer_revision == doc.revision
      from, into = undo ? {@layer_undo, @layer_redo} : {@layer_redo, @layer_undo}
      return unless undo ? doc.undo : doc.redo
      @picked_descendant = @layer_target = nil
      @reveal_layer = false
      @layer_revision = doc.revision
      focus = from.pop? || return reset_layer_history
      into << layer_focus
      @selected = focus.selected
      @multi = focus.multi
      @restored_scroll = focus.scroll
      @library[U::Scroll].position.offset = focus.library
      @library_key = nil
    end

    private def container?(kind)
      Catalog::ENTRIES[kind]?.try(&.container) || false
    end

    private def palette(root)
      if component = @component
        @library << button("‹  Screen   /   #{component}", "leave-source", true) { open_source(nil) }
      end
      line = H.row
      input, widget = H.text_input(context.font, @search, grow: 1_f32, name: "Find widget", test_id: "ui-find-widget") do |query|
        @search = query.strip
        @library_key = nil
        @seen = nil
      end
      line << H.text_label(context.font, "Search", muted: true)
      line << widget
      line << H.icon_button(Icons::CLOSE_X, "Clear search", size: 22_f32, variant: :quiet, test_id: "ui-clear-widget") do
        input.buffer.replace_all("")
        @search = ""
        @seen = nil
      end
      @library << line
      groups = H.row(wrap: true)
      Catalog::ENTRIES.values.map(&.group).uniq!.each do |group|
        groups << button(group, "group:#{group}", @group == group && @search.empty?) do
          @group = group
          @search = ""
          @seen = @library_key = nil
        end
      end
      @library << groups
      types = Catalog::ENTRIES.select do |kind, meta|
        @search.empty? ? meta.group == @group : kind.tr("_", " ").includes?(@search.downcase.tr("_", " "))
      end.keys
      types.each_slice(2) do |pair|
        row = H.row
        pair.each { |kind| row << source_button(root, kind) }
        row << H.spacer if pair.size == 1
        @library << row
      end
      @library << H.text_label(context.font, "No matching controls", muted: true) if types.empty?
    end

    private def source_button(root, kind)
      icon = case kind
             when "slider", "switch", "checkbox", "radio_group" then Icons::PARAMETERS
             when "label", "rich_text", "text_field"            then Icons::DOPESHEET
             when "image"                                       then Icons::PICK_MODEL
             when "stack", "tabs"                               then Icons::STATE_MACHINE
             else                                                    Icons::PLUS
             end
      source = H.icon_label_button(context.font, icon, kind.tr("_", " ").capitalize, icon_color: H::MUTED, test_id: "ui-add:#{kind}") do
        add(root, kind)
      end
      source << U::Style.new(layout: L::Style.new(direction: :row, grow: 1, basis: 0, min_width: 0, height: 26, align: :center, gap: 6, padding: 5), clip: true)
      source << draggable("ui-type", kind)
      source
    end

    private def layers(root)
      line = H.row
      line << H.text_label(context.font, "Layers", muted: true)
      _, search = H.text_input(context.font, @layers_filter, grow: 1_f32, name: "Filter layers", test_id: "ui-filter-layers") do |query|
        @layers_filter = query.strip.downcase
        @seen = nil
      end
      line << search
      line << H.icon_button(Icons::CLOSE_X, "Clear filter", size: 20_f32, variant: :quiet) { @layers_filter = ""; @seen = @library_key = nil }
      @library << line
      rows = [] of LayerRow
      flatten(root, 0, rows)
      target = rows.index { |row| row[0]["id"] == @selected } if @reveal_layer
      @reveal_layer = false
      @layer_target = nil
      @revealed_offset = nil
      if rows.size <= 20
        rows.each_with_index do |row, index|
          entry = hierarchy(*row)
          @library << entry
          @layer_target = {entry, 0_f32} if index == target
        end
        return
      end
      list = U::Widgets.virtual_list(-> { rows.size }, LAYER_HEIGHT, layout: L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 4 * LAYER_HEIGHT, shrink: 0)) do |slot|
        holder = U::Widgets.panel
        holder << U::Bind.apply(-> { slot[U::RowIndex].value }) do |item, index|
          item.children.to_a.each { |child| item.delete(child); child.kill! }
          if row = rows[index]?
            item << hierarchy(*row)
          end
        end
        holder
      end
      list << U::Semantics.new(:scroll_view, "Layers", test_id: "ui-layer-list")
      @layer_target = {list, target * LAYER_HEIGHT} if target
      list[U::Scroll].position.offset = @layer_scroll
      @library << list
      @list = list
    end

    private def flatten(node, depth, rows)
      id = node["id"].as_s
      rows << {node, depth} if layer_matches?(node)
      return if @collapsed.includes?(id) && @layers_filter.empty?
      node["children"]?.try(&.as_a.each { |child| flatten(child, depth + 1, rows) })
    end

    private def choose_layer(id, modifiers)
      if modifiers.shift? && (anchor = @selected) && (screen = current.try { |file| working_tree(file.document.tree)["root"]? })
        rows = [] of LayerRow
        flatten(screen, 0, rows)
        ids = rows.map(&.[0]["id"].as_s)
        if (first = ids.index(anchor)) && (last = ids.index(id))
          lo, hi = {first, last}.minmax
          @multi = ids[lo..hi].to_set
        end
      elsif modifiers.control? || modifiers.super?
        @selected.try { |key| @multi << key }
        @multi.delete(id) unless @multi.add?(id)
        id = @multi.first? || id unless @multi.includes?(id)
      else
        @multi.clear
      end
      @picked_descendant = nil
      @selected = id
      @state = "normal"
      @tokens = nil
      note("")
    end

    private def toggle_lock(id)
      @locked.delete(id) unless @locked.add?(id)
      @library_key = nil
      note("")
    end

    private def layer_action(id, node, line)
      visible = node["style"]?.try(&.["visible"]?.try(&.as_bool)) != false
      line << H.icon_button(visible ? Icons::KEYFRAME : Icons::KEYFRAME_OUTLINE, "Toggle visibility", size: 18_f32,
        enabled: !@locked.includes?(id), variant: :quiet, test_id: "ui-eye:#{id}") do
        edit({op: "set_style", id: id, values: {"visible" => !visible}})
        @library_key = nil
      end
      line << H.icon_button(Icons::SNAP, "Lock edits", marked: @locked.includes?(id), size: 18_f32, variant: :quiet,
        test_id: "ui-lock:#{id}") { toggle_lock(id) }
    end
  end
end

require "./ui_layer_reveal"
