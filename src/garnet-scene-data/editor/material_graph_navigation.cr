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
        y = -(column.sum { |id| heights[id] } + Y_GAP * (column.size - 1)) / 2
        column.each do |id|
          placed[id] = {x, y}
          y += heights[id] + Y_GAP
        end
        x -= X_GAP
      end
      return placed if placed.empty?
      # A fresh session starts at the origin, before any saved view exists.
      left = placed.values.min_of(&.[0]) - 40.0
      top = placed.values.min_of(&.[1]) - 40.0
      placed.transform_values { |point| {point[0] - left, point[1] - top} }
    end

    # Prefer an open spot near the center of the current viewport. If that
    # area is full, the last candidate is clear of the entire graph.
    def insertion(editor : Canvas, spec : SceneData::MaterialGraphNodes::NodeSpec) : Point
      style = editor.style
      rows = {spec.inputs.size, spec.outputs.size, 1}.max
      height = style.header_height + style.row_height * rows + MaterialsMode::NODE_PREVIEW_H + style.footer
      cx, cy = editor.to_graph(editor.viewport_width / 2, editor.viewport_height / 2)
      x = (cx - spec.width / 2).round
      y = (cy - height / 2).round
      rects = editor.boxes.values.map(&.rect)
      extra = MaterialsMode::NODE_PREVIEW_H - editor.preview_height
      [0, 1, -1, 2, -2].each do |column|
        [0, 1, -1, 2, -2].each do |row|
          left = x + column * (spec.width + X_GAP)
          top = y + row * (height + Y_GAP)
          slot = UIGraph::Rect.new(left - 12, top - extra - 12, spec.width + 24, height + extra + 24)
          return {left, top} if rects.none?(&.intersects?(slot))
        end
      end
      {rects.max_of { |rect| rect.x + rect.width } + X_GAP, y}
    end
  end

  class MaterialsMode
    private record GraphView, x : Float64, y : Float64, zoom : Float64, nodes : Array(String), edges : Array(UIGraph::Edge) do
      def self.capture(editor : UIGraph::GraphEditor) : self
        new(editor.origin_x, editor.origin_y, editor.zoom, editor.selection.nodes.to_a, editor.selection.edges.to_a)
      end

      def restore(editor : UIGraph::GraphEditor) : Nil
        editor.set_view(x, y, zoom)
        editor.select_items(nodes, edges: edges)
      end
    end

    @graph_views = {} of String => GraphView
    @graph_snapshot : Tuple(UInt64, UInt64)?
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
        @graph_views[ref] = GraphView.capture(editor)
      end
    end

    private def bind_graph(editor, doc) : Nil
      @node_preview_cache.clear unless @graph_snapshot == {doc.object_id, doc.revision}
      @graph_editor = editor
      @graph_snapshot = {doc.object_id, doc.revision}
      @graph_selection_rev = 0_u64
      if ref = @open_reference
        @graph_views[ref]?.try(&.restore(editor))
      end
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

    def arrange_graph : Nil
      editor = @graph_editor || return
      positions = MaterialGraphLayout.positions(editor)
      return if positions.empty?
      changed = positions.any? do |id, point|
        node = editor.graph.node(id)
        {node.x, node.y} != point
      end
      if changed
        op = JSON.parse({op: "move_nodes", positions: positions}.to_json)
        apply_graph_ops([op], "Arrange material nodes")
      end
      editor.frame_all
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
          names << param.node if [param.name, param.label, param.binding].any?(&.downcase.includes?(needle))
        end
      end
      matches = editor.graph.nodes.select do |node|
        names.includes?(node.id) || [node.id, node.type, editor.node_title(node), node.properties["function"]?.try(&.as_s?)].compact.any?(&.downcase.includes?(needle))
      end.sort_by! { |node| {node.x, node.y, node.id} }
      if matches.empty?
        show_find_status("No matches")
        return
      end
      index = matches.index { |node| node.id == editor.selection.nodes.first? }
      next_index = index ? (index + (reverse ? -1 : 1)) % matches.size : (reverse ? matches.size - 1 : 0)
      id = matches[next_index].id
      focus_graph_node(id)
      show_find_status("#{next_index + 1} / #{matches.size}")
      id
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
      row << make_small_button("Frame all", test_id: "materials-frame-all") { @graph_editor.try(&.frame_all) }
      row << make_small_button("Arrange", test_id: "materials-arrange") { arrange_graph }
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
