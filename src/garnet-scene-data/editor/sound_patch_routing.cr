module Garnet::Editor
  class SoundMode
    @routing_node : String?
    @routing_input : String?
    @wire_from : PG::PortRef?
    @wire_page = 0
    ROUTE_PAGE = 5

    private def toggle_patch_route
      @wire_from = nil
      @exposing_node = @routing_input = nil
      @routing_node = @routing_node == @selected ? nil : @selected
      @seen = nil
    end

    private def patch_router_insert(gui, node, inputs)
      graph = @patch_editor.try(&.graph) || return
      name = inputs.find { |item| item == @routing_input } || inputs.first
      gui.column(padding: 8, gap: 5, shrink: 0, box: CARD) do
        gui.label("Insert before #{name.tr("_", " ")}", size: 12)
        if inputs.size > 1
          gui.row(gap: 4, wrap: true, shrink: 0) do
            inputs.each do |item|
              button(gui, item.tr("_", " ").capitalize, "route-input:#{item}", item == name) do
                @routing_input = item
                @seen = nil
              end
            end
          end
        end
        gui.label("Branch sends hits to Yes.", size: 11, color: MUTED)
        gui.label("Sequence and Shuffle use A and B.", size: 11, color: MUTED)
        gui.label("A keeps this wire. B starts empty.", size: 11, color: MUTED)
        gui.row(gap: 4, wrap: true, shrink: 0) do
          PatchGraph::ROUTERS.each do |type, label|
            button(gui, label, "patch-insert:#{type}") do
              id = graph.unique_id("#{node.id}_#{name}_route"[0, 120])
              apply_patch_control({op: "insert_router", node: node.id, name: name, type: type, id: id}, focus_id: id)
            end
          end
        end
      end
    end

    private def patch_router_controls(gui, node)
      graph = @patch_editor.try(&.graph) || return
      active = !!@footprint.try(&.scope_ports.has_key?(node.id))
      gui.column(padding: 8, gap: 5, shrink: 0, box: CARD) do
        router_description(gui, node)
        gui.label("Connect a path to Output to monitor", size: 11, color: PRIMARY) unless active
        limit = router_limit(node)
        node.op.output_ports.each_key do |port|
          edges = graph.edges_from(PG::PortRef.new(node.id, port))
          index = Audio::PATCH_ROUTE_STEPS.index(port)
          disabled = !!(index && index >= limit)
          next if disabled && edges.empty?
          route_output(gui, node, port, edges, active, disabled)
        end
      end
    end

    private def router_limit(node)
      return Audio::PATCH_ROUTE_STEPS.size unless node.op.trigger_sequence? || node.op.trigger_shuffle?
      node.inputs[2] >= 0 ? Audio::PATCH_ROUTE_STEPS.size : node.values[2].round.to_i
    end

    private def router_description(gui, node)
      case node.op
      when .threshold?
        if node.inputs[1] < 0 && node.inputs[2] < 0
          high = node.values[1]
          low = (high - node.values[2]).round(6)
          gui.label("Rise ≥ #{high}  ·  Fall < #{low}", size: 12, color: SIGNAL)
        else
          gui.label("Rise at threshold or above", size: 12, color: SIGNAL)
          gui.label("Fall below threshold − hysteresis", size: 11, color: MUTED)
        end
        gui.label("Out holds 1 while high, 0 while low.", size: 11, color: MUTED)
      when .trigger_branch?
        gui.label("Yes ≥ 0.5  ·  No < 0.5", size: 12, color: SIGNAL)
        gui.label("Out holds the last decision (1 or 0).", size: 11, color: MUTED)
      else
        gui.label(node.op.trigger_shuffle? ? "Shuffle without replacement" : "Advance in letter order", size: 12, color: SIGNAL)
        gui.label("Out holds the step number, 0 on reset.", size: 11, color: MUTED)
        gui.label("Done fires with the last step.", size: 11, color: MUTED)
        gui.label("Step count sampled on each hit", size: 11, color: MUTED) if node.inputs[2] >= 0
      end
    end

    private def route_output(gui, node, port, edges, active, disabled)
      key = "#{node.id}.#{port}"
      from = PG::PortRef.new(node.id, port)
      gui.row(gap: 4, align: :center, wrap: true, shrink: 0) do
        if active
          pinned = @patch_scope.try { |scope| scope.pinned? && scope.node == node.id && scope.port == port }
          button(gui, "Scope #{port.capitalize}", "route-probe:#{port}", !!pinned) do
            current.try { |file| select_patch_probe(file.reference, node.id, port) }
          end
        else
          gui.label(port.capitalize, size: 12)
        end
        if disabled
          gui.label("Outside step count", size: 11, color: PRIMARY)
        elsif port != "out"
          gui.label(size: 11, color: SIGNAL, revision: -> { @monitor.revision }) { trigger_status(key) }
        end
        route_wire_button(gui, from, edges) if port != "out" && !disabled
      end
      route_picker(gui, from) if @wire_from == from && !disabled
      edges.each do |edge|
        target = edge.to
        label = "#{target.node}.#{target.port}"
        button(gui, "→ #{label}", "route-target:#{port}:#{label}") do
          choose_item(target.node)
          @patch_editor.try(&.frame_selection)
        end
      end
    end

    private def route_wire_button(gui, from, edges)
      row = gui.parent
      button(gui, edges.empty? ? "Wire" : "+ Wire", "route-wire:#{from.port}", @wire_from == from) do
        @wire_from = @wire_from == from ? nil : from
        reveal_route_picker(row) if row && @wire_from
        @wire_page = 0
        @seen = nil
      end
    end

    # Make room below the clicked row, even when it was the last visible
    # control. Layout boxes are relative to their parents, before scrolling.
    private def reveal_route_picker(row)
      top = 0_f32
      until row == @inspector
        top += row[U::Box].rect.y
        row = row.parent || return
      end
      position = @inspector[U::Scroll].position
      offset = top - @inspector[U::Box].rect.height / 3
      position.offset = offset if offset > position.offset
    end

    # Use the graph's normal connection rules but never replace an existing
    # destination or take over a preset's exposed child trigger.
    private def route_choices(graph, from, data)
      targets = [] of PG::PortRef
      graph.nodes.each do |node|
        type = graph.node_type?(node) || next
        type.inputs.each do |pin|
          next unless pin.data_type == "trigger"
          to = PG::PortRef.new(node.id, pin.name)
          next if data["render_presets"]?.try(&.as_h.any? { |_, preset| preset["hits"].as_h.has_key?(to.to_s) })
          check = graph.check_connection(from, to)
          targets << to if check.ok? && check.replaces.empty?
        end
      end
      targets.sort_by!(&.to_s)
    end

    private def route_picker(gui, from)
      graph = @patch_editor.try(&.graph) || return
      file = current || return
      targets = route_choices(graph, from, file.document.tree)
      if targets.empty?
        gui.label("No free trigger inputs", size: 11, color: MUTED)
        return
      end
      last = (targets.size - 1) // ROUTE_PAGE
      page = @wire_page.clamp(0, last)
      revision = @patch_revision
      gui.column(padding: 5, gap: 3, shrink: 0, box: CARD) do
        gui.row(align: :center, gap: 4, shrink: 0) do
          gui.label("Connect #{from.port.capitalize} to", size: 11, color: MUTED)
          if last > 0
            button(gui, "#{page + 1}/#{last + 1} ›", "route-next") do
              @wire_page = (page + 1) % (last + 1)
              @seen = nil
            end
          end
        end
        targets[page * ROUTE_PAGE, ROUTE_PAGE].each do |target|
          button(gui, target.to_s, "route-connect:#{target}") do
            next unless current.try(&.document.same?(file.document))
            op = JSON.parse({op: "connect", from: from, to: target}.to_json)
            file.document.apply_json([op], expected_revision: revision)
            @wire_from = nil
            @notice = ""
            @seen = nil
          end
        end
      end
    end
  end
end
