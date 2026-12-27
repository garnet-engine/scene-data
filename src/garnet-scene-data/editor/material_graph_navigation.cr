module Garnet::Editor
  # Lay out both material graphs and functions in graph units. Use the
  # editor's real box dimensions and reserve room for hidden thumbnails.
  module MaterialGraphLayout
    extend self

    private alias Canvas = UIGraph::GraphEditor
    private alias Point = Tuple(Float64, Float64)
    private X_GAP = 88.0
    private Y_GAP = 36.0

    def positions(editor : Canvas) : Hash(String, Point)
      boxes = editor.boxes
      graph = editor.graph
      gap = graph.groups.empty? ? Y_GAP : Y_GAP + Canvas::GROUP_HEADER + 12.0
      outgoing = graph.edges.group_by(&.from.node)
      depth = {} of String => Int32
      graph.topological_order.reverse_each do |id|
        targets = outgoing[id]?
        depth[id] = targets ? targets.max_of { |e| depth[e.to.node] + 1 } : 0
      end
      # Start at the outputs. Feeders follow the vertical order of their
      # destination pins, with stable IDs breaking ties for shared inputs.
      placed = {} of String => Point
      x = 0.0
      heights = boxes.transform_values { |box| box.rect.height + MaterialsMode::NODE_PREVIEW_H - editor.preview_height }
      depth.keys.group_by { |id| depth[id] }.to_a.sort_by!(&.first).each do |_, column|
        column.sort_by! do |id|
          target_y = outgoing[id]?.try do |edges|
            edges.sum do |edge|
              port = boxes[edge.to.node].inputs.index { |input| input.name == edge.to.port } || 0
              placed[edge.to.node][1] + port * editor.style.row_height
            end / edges.size
          end
          {target_y || 0.0, id}
        end
        width = column.max_of { |id| boxes[id].rect.width }
        x -= width
        y = -(column.sum { |id| heights[id] } + gap * (column.size - 1)) / 2
        column.each do |id|
          placed[id] = {x, y}
          y += heights[id] + gap
        end
        x -= X_GAP
      end
      return placed if placed.empty?
      # A fresh session starts at the origin, before any saved view exists.
      left = placed.values.min_of(&.[0]) - 40.0
      top = placed.values.min_of(&.[1]) - 40.0
      placed.transform_values { |point| {point[0] - left, point[1] - top} }
    end

    # Fit around the actual boxes, including space for hidden previews.
    def fit(editor : Canvas, group : UIGraph::Group, positions = nil) : UIGraph::UpdateGroup?
      rect = member_bounds(editor, group.nodes, positions) || return
      UIGraph::UpdateGroup.new(group.id, rect: rect) unless rect == group.rect
    end

    def member_bounds(editor : Canvas, members, positions = nil) : UIGraph::Rect?
      rects = members.compact_map do |id|
        rect = editor.boxes[id]?.try(&.rect) || next
        x, y = positions.try(&.[id]?) || {rect.x, rect.y}
        UIGraph::Rect.new(x, y, rect.width, rect.height + MaterialsMode::NODE_PREVIEW_H - editor.preview_height)
      end
      bounds = UIGraph::EditorGeometry.union(rects) || return
      padding = UIGraph::AddGroup::GROUP_PADDING
      top = Canvas::GROUP_HEADER + padding / 2
      UIGraph::Rect.new(bounds.x - padding, bounds.y - top, bounds.width + padding * 2, bounds.height + top + padding)
    end

    # Prefer an open spot near the center of the current viewport. If that
    # area is full, the last candidate is clear of the entire graph.
    def insertion(editor : Canvas, spec : SceneData::MaterialGraphNodes::NodeSpec | UIGraph::NodeType) : Point
      style = editor.style
      rows = {spec.inputs.size, spec.outputs.size, 1}.max
      height = style.header_height + style.row_height * rows + MaterialsMode::NODE_PREVIEW_H + style.footer
      free_space(editor, spec.width, height)
    end

    def free_space(editor : Canvas, width : Float64, height : Float64, *, before : UIGraph::Rect? = nil) : Point
      cx, cy = editor.to_graph(editor.viewport_width / 2, editor.viewport_height / 2)
      x = before ? before.x - width - X_GAP : (cx - width / 2).round
      y = before ? before.y + before.height - height / 2 : (cy - height / 2).round
      rects = editor.boxes.values.map(&.rect)
      rects.concat(editor.graph.comments.map(&.rect))
      editor.graph.groups.each do |group|
        box = group.rect
        rects << UIGraph::Rect.new(box.x, box.y, box.width, Canvas::GROUP_HEADER)
      end
      extra = MaterialsMode::NODE_PREVIEW_H - editor.preview_height
      columns = before ? [0, -1, -2] : [0, 1, -1, 2, -2]
      columns.each do |column|
        [0, 1, -1, 2, -2].each do |row|
          left = x + column * (width + X_GAP)
          top = y + row * (height + Y_GAP)
          slot = UIGraph::Rect.new(left - 12, top - extra - 12, width + 24, height + extra + 24)
          return {left, top} if rects.none?(&.intersects?(slot))
        end
      end
      return {x, rects.max_of { |rect| rect.y + rect.height } + extra + Y_GAP} if before
      {rects.max_of { |rect| rect.x + rect.width } + X_GAP, y}
    end
  end

  class MaterialsMode
    private record GraphView, x : Float64, y : Float64, zoom : Float64, nodes : Array(String), edges : Array(UIGraph::Edge),
      groups : Array(String), comments : Array(String), overview : Bool do
      def self.capture(editor : UIGraph::GraphEditor, overview = false) : self
        new(editor.origin_x, editor.origin_y, editor.zoom, editor.selection.nodes.to_a, editor.selection.edges.to_a, editor.selection.groups.to_a, editor.selection.comments.to_a, overview)
      end

      def restore(editor : UIGraph::GraphEditor) : Nil
        editor.set_view(x, y, zoom)
        editor.select_items(nodes, groups, comments, edges)
      end
    end

    # Follow the measured canvas while the user is still looking at the
    # initial overview. A pan, zoom or jump to a node takes ownership of it.
    @overview_revision : UInt64?
    @overview_size : Tuple(Float64, Float64)?

    private def fit_graph_viewport
      editor = @graph_editor || return
      revision = @overview_revision || return
      if editor.view_revision != revision
        @overview_revision = nil
        editor.minimap = true
        return
      end
      return unless @docks.try(&.active?(:workbench)) && editor.entity[U::Box]?
      size = {editor.viewport_width, editor.viewport_height}
      return if size == @overview_size || size.min < 64
      frame_material_graph
    end

    private def frame_material_graph
      editor = @graph_editor || return
      editor.frame_all(24.0)
      # The zoom floor can leave a large graph extending beyond the canvas.
      editor.minimap = editor.zoom <= UIGraph::GraphEditor::MIN_ZOOM
      @overview_size = {editor.viewport_width, editor.viewport_height}
      @overview_revision = editor.view_revision
    end

    @graph_views = {} of String => GraphView
    @graph_snapshot : Tuple(UInt64, UInt64, UInt64?)?
    @callers = [] of String
    @find_field : U::TextField?
    @find_status : Entity?

    private def graph_style : UIGraph::EditorStyle
      style = UIGraph::EditorStyle.new
      style.background = Garnet::Color.hex(0x191d23)
      style.node_fill = Garnet::Color.hex(0x2b323d)
      style.node_border = Garnet::Color.hex(0x4d5968)
      style.muted = Garnet::Color.hex(0xcbd3df)
      style.selection = Garnet::Color.hex(0xffb670)
      style.grid = FOREGROUND.with_alpha(0.012_f32)
      style.grid_major = FOREGROUND.with_alpha(0.032_f32)
      style.minimap_fill = style.background.with_alpha(0.94_f32)
      style.popup_fill = CARD_BG
      @node_registry.categories.each do |name|
        style.category_colors[name] = UIGraph::EditorStyle.hue(name, 0.68_f32, 0.135_f32)
      end
      style
    end

    private def remember_graph : Nil
      if (ref = @open_reference) && (editor = @graph_editor)
        @graph_views[ref] = GraphView.capture(editor, @overview_revision == editor.view_revision)
      end
    end

    private def bind_graph(editor, doc) : Nil
      @node_preview_cache.clear unless @graph_snapshot == {doc.object_id, doc.revision, @preview_function_stamp}
      @graph_editor = editor
      @graph_snapshot = {doc.object_id, doc.revision, @preview_function_stamp}
      @graph_selection_rev = 0_u64
      saved = @open_reference.try { |ref| @graph_views[ref]? }
      saved.try(&.restore(editor))
      @overview_size = nil
      @overview_revision = saved && !saved.overview ? nil : editor.view_revision
      editor.on_activate = ->(id : String) { activate_graph_node(id) }
      sync_graph_selection
    end

    private def activate_graph_node(id : String) : Nil
      session = context.session || return
      node = @graph_editor.try(&.graph.node?(id)) || return
      ref = node.properties["function"]?.try(&.as_s?)
      return focus_graph_node(id) unless node.type == "function_call" && ref
      target = session.database.entry?(ref)
      unless target && target.kind == D::MaterialFunctionDocument::KIND
        context.log("Could not find material function #{ref}")
        return
      end
      caller = @open_reference || return
      if @callers.includes?(target.reference) || target.reference == caller
        context.log("Recursive material function #{target.reference}")
        return
      end
      @callers << caller
      open_asset(target.reference, follow_call: true)
    end

    private def return_to_caller : Nil
      session = context.session || return
      while ref = @callers.pop?
        next unless session.database.entry?(ref)
        open_asset(ref, follow_call: true)
        return
      end
    end

    private def group_nodes : Nil
      editor = @graph_editor || return
      unless editor.group_selection("Group")
        context.log("Select nodes to group first.")
      end
      sync_graph_selection
    end

    private def add_note : Nil
      editor = @graph_editor || return
      id = editor.graph.unique_id("note")
      width, height = UIGraph::GraphEditor::COMMENT_DEFAULT
      x, y = MaterialGraphLayout.free_space(editor, width, height)
      editor.emit([UIGraph::AddComment.new(id, "Note", UIGraph::Rect.new(x, y, width, height))] of UIGraph::Operation)
      editor.select_items(comments: [id])
      sx, sy = editor.to_screen(x, y)
      editor.frame_selection unless sx >= 0 && sy >= 0 && sx + width * editor.zoom <= editor.viewport_width && sy + height * editor.zoom <= editor.viewport_height
      sync_graph_selection
    end

    private def membership_inspector(panel, editor) : Bool
      selected = editor.selection
      return false if selected.groups.size != 1 || selected.nodes.empty?
      group = editor.graph.group?(selected.groups.first) || return false
      nodes = selected.nodes.to_a
      panel << make_label(group.title, size: 13_f32)
      panel << make_label("#{nodes.size} selected · #{group.nodes.size} in group", muted: true)
      actions = make_row(wrap: true)
      {"Add" => group.nodes | nodes, "Remove" => group.nodes - nodes}.each do |name, members|
        next if members == group.nodes
        actions << make_small_button(name == "Add" ? "Add to group" : "Remove from group", test_id: "materials-members:#{name}") do
          rect = MaterialGraphLayout.member_bounds(editor, members)
          editor.emit([UIGraph::UpdateGroup.new(group.id, nodes: members, rect: rect)] of UIGraph::Operation)
          editor.select_items(groups: [group.id])
          sync_graph_selection
        end
      end
      panel << actions
      true
    end

    private def frame_inspector(panel : Entity) : Bool
      editor = @graph_editor || return false
      selected = editor.selection
      return membership_inspector(panel, editor) unless selected.size == 1
      group = selected.groups.first?.try { |id| editor.graph.group?(id) }
      note = selected.comments.first?.try { |id| editor.graph.comment?(id) }
      item = group || note || return false
      heading = group ? "Node group" : "Note"
      panel << make_label(heading, size: 13_f32, test_id: "materials-annotation")
      frame_title(panel, item.is_a?(UIGraph::Group) ? item.title : item.text, heading) do |value|
        change_frame(item, text: value)
      end
      colors = make_row(wrap: true)
      {"Default" => "", "Blue" => "#63BFFF38", "Green" => "#63D6A438", "Amber" => "#FFB65738", "Rose" => "#FF859838"}.each do |name, color|
        colors << make_small_button(name, marked: (item.color || "") == color, test_id: "materials-color:#{name}") do
          change_frame(item, color: color)
        end
      end
      panel << colors
      actions = make_row(wrap: true)
      if group
        actions << make_small_button("Select nodes (#{group.nodes.size})", test_id: "materials-select-members") do
          editor.select_items(group.nodes)
          editor.frame_selection
          sync_graph_selection
        end
        actions << make_small_button("Fit", test_id: "materials-fit-group") do
          if edit = MaterialGraphLayout.fit(editor, group)
            editor.emit([edit] of UIGraph::Operation)
          end
        end
        actions << make_small_button("Ungroup", test_id: "materials-ungroup") { editor.emit([UIGraph::Ungroup.new(group.id)] of UIGraph::Operation) }
      elsif note
        actions << make_small_button("Delete note", test_id: "materials-delete-note") { editor.emit([UIGraph::RemoveComment.new(note.id)] of UIGraph::Operation) }
      end
      panel << actions
      true
    end

    private def frame_title(panel, current, heading, &update : String ->) : Nil
      submit = ->(value : String) do
        text = value.strip
        update.call(text) unless text.empty? || text == current
      end
      row = make_row
      field, input = AnimationInspector.text_input(context.font, current, grow: 1_f32, name: heading,
        test_id: "materials-annotation-text") { |text| submit.call(text) }
      input << U::SubmitOnEnter.new { submit.call(field.buffer.text) }
      row << input
      row << make_small_button("Apply", test_id: "materials-annotation-apply") { submit.call(field.buffer.text) }
      panel << row
    end

    private def change_frame(item, *, text : String? = nil, color : String? = nil) : Nil
      edit = if item.is_a?(UIGraph::Group)
               UIGraph::UpdateGroup.new(item.id, title: text, color: color)
             else
               UIGraph::UpdateComment.new(item.id, text: text, color: color)
             end
      apply_graph_ops([JSON.parse(edit.to_json)], "Edit graph annotation")
    end

    def arrange_graph : Nil
      editor = @graph_editor || return
      positions = MaterialGraphLayout.positions(editor)
      return if positions.empty?
      changed = positions.any? do |id, point|
        node = editor.graph.node(id)
        {node.x, node.y} != point
      end
      if changed
        ops = [JSON.parse({op: "move_nodes", positions: positions}.to_json)]
        editor.graph.groups.each do |group|
          if edit = MaterialGraphLayout.fit(editor, group, positions)
            ops << JSON.parse(edit.to_json)
          end
        end
        apply_graph_ops(ops, "Arrange material nodes")
      end
      frame_material_graph
    rescue error : UIGraph::Error
      context.report(error)
    end

    private def trace_graph(id : String, upstream : Bool) : Nil
      editor = @graph_editor || return
      nodes = upstream ? editor.graph.upstream(id) : editor.graph.downstream(id)
      editor.select_items([id] + nodes.to_a.sort!)
      editor.frame_selection
      sync_graph_selection
    end

    # Search existing nodes separately from the insert palette.
    def find_graph_node(query : String, reverse : Bool = false) : String?
      editor = @graph_editor || return
      doc = current_editable.try(&.asset_document)
      needle = query.strip.downcase
      names = Set(String).new
      if doc.is_a?(D::MaterialGraphDocument)
        doc.parameters.each do |param|
          names << param.node if [param.name, param.label, param.binding, param.group].any?(&.downcase.includes?(needle))
        end
      end
      matches = editor.graph.nodes.select do |node|
        names.includes?(node.id) || [node.id, node.type, editor.node_title(node), node.properties["function"]?.try(&.as_s?)].compact.any?(&.downcase.includes?(needle))
      end.sort_by! { |node| {node.x, node.y, node.id} }
      ids = matches.map(&.id)
      ids.concat(editor.graph.groups.select(&.title.downcase.includes?(needle)).map(&.id))
      ids.concat(editor.graph.comments.select(&.text.downcase.includes?(needle)).map(&.id))
      if ids.empty?
        show_find_status("No matches")
        return
      end
      selection = editor.selection
      index = ids.index(selection.nodes.first? || selection.groups.first? || selection.comments.first?)
      next_index = index ? (index + (reverse ? -1 : 1)) % ids.size : (reverse ? ids.size - 1 : 0)
      id = ids[next_index]
      focus_match(editor, id)
      show_find_status("#{next_index + 1} / #{ids.size}")
      id
    end

    private def focus_match(editor, id)
      if editor.graph.group?(id)
        editor.select_items(groups: [id])
      elsif editor.graph.comment?(id)
        editor.select_items(comments: [id])
      else
        editor.select_items([id])
      end
      editor.frame_selection
      sync_graph_selection
    end

    private def show_find_status(text : String) : Nil
      status = @find_status || return
      clear_children(status)
      status << make_label(text, size: 11_f32, muted: true, test_id: "materials-match-count")
    end

    private def graph_navigation : Entity
      row = make_row(wrap: true)
      if @callers.last?
        row << make_small_button("Back to caller", test_id: "materials-back") { return_to_caller }
      end
      row << make_small_button("Frame all", test_id: "materials-frame-all") { frame_material_graph }
      row << make_small_button("Arrange", test_id: "materials-arrange") { arrange_graph }
      row << make_small_button("Group", test_id: "materials-group") { group_nodes }
      row << make_small_button("+ Note", test_id: "materials-note") { add_note }
      row << AnimationInspector.divider
      row << make_label("Find", size: 11_f32, muted: true)
      field, input = AnimationInspector.text_input(context.font, @find_field.try(&.buffer.text) || "",
        width: 138_f32, name: "Find in graph", test_id: "materials-find") { |query| find_graph_node(query) }
      input << U::SubmitOnEnter.new { find_graph_node(field.buffer.text) }
      @find_field = field
      row << input
      row << make_small_button("Prev", test_id: "materials-find-prev") { find_graph_node(field.buffer.text, reverse: true) }
      row << make_small_button("Next", test_id: "materials-find-next") { find_graph_node(field.buffer.text) }
      row << (@find_status = make_row)
      row
    end
  end
end
