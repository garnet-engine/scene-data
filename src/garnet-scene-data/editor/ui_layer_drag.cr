module Garnet::Editor
  class UIBuilder
    private def layer_payload(id) : U::DragPayload?
      return if @locked.includes?(id)
      return U::DragPayload.new("ui-node", [id], id) unless @multi.includes?(id) && @multi.size > 1
      file = current || return
      parent = parent_of(working_tree(file.document.tree)["root"], id) || return
      ids = parent["children"].as_a.map(&.["id"].as_s).select { |key| @multi.includes?(key) }
      return unless ids.size == @multi.size && ids.none? { |key| @locked.includes?(key) }
      U::DragPayload.new("ui-node", ids, "#{ids.size} layers")
    end

    private def layer_place(event, depth, container)
      return DropPlace::Into if depth == 0
      height = event.target[U::Bounds]?.try(&.rect).try(&.height) || 26_f32
      fraction = (event.local_position.try(&.[1]) || 0_f32) / height
      return DropPlace.at(fraction) if container
      fraction < 0.5 ? DropPlace::Before : DropPlace::After
    end

    private def layer_drop_target(entry, id, depth, container)
      entry << U::Draggable.new(-> { layer_payload(id) }) if depth > 0
      return unless container || depth > 0
      entry << U::Droppable.new(%w[ui-node ui-type], ->(payload : U::DragPayload) {
        payload.kind == "ui-type" || !payload.items.includes?(id)
      })
      guide = U::Widgets.panel(U::Style.new(background: H::ACCENT).with_display(false))
      guide << U::Semantics.new(:image, "Layer insertion", test_id: "ui-insert:#{id}")
      entry << guide
      state = entry[U::Interactive].state
      state.on(:drag_over) do |event|
        place = layer_place(event, depth, container)
        height = entry[U::Bounds]?.try(&.rect).try(&.height) || 26_f32
        layout = L::Style.new(absolute: true, x: 0, y: place.after? ? height - 2 : 0, height: 2, width: event.target_width)
        guide << guide[U::Style].with_layout(layout).with_display(!place.into?)
      end
      state.on(:drag_leave) { guide << guide[U::Style].with_display(false) }
      state.on(:drop) do |event|
        guide << guide[U::Style].with_display(false)
        if payload = event.payload
          place = layer_place(event, depth, container)
          event.defer { drop_layers(payload, id, place) }
        end
      end
    end

    private def drop_layers(payload, id, place)
      file = current || return
      root = working_tree(file.document.tree)["root"]
      parent = place.into? ? UIDocument.find(root, id) : parent_of(root, id)
      return unless parent
      destination = parent["id"].as_s
      siblings = parent["children"]?.try(&.as_a.map(&.["id"].as_s)) || [] of String
      if payload.kind == "ui-type"
        index = siblings.index!(id) + (place.after? ? 1 : 0) unless place.into?
        return add(root, payload.items.first, destination, index: index)
      end

      apply_edits(file, layer_moves(payload.items, siblings, destination, id, place))
      @collapsed.delete(destination)
      select_node(payload.items.first) if payload.items.size == 1
      note("")
    rescue error
      problem(error)
    end

    private def layer_moves(items, siblings, destination, id, place)
      # move_node detaches before indexing. Recompute the anchor after each
      # removal, inserting in reverse order only when using the trailing edge.
      ids = place.after? ? items.reverse : items
      ids.map do |key|
        siblings.delete(key)
        index = place.into? ? siblings.size : siblings.index!(id) + (place.after? ? 1 : 0)
        siblings.insert(index, key)
        JSON.parse({op: "move_node", id: key, parent: destination, index: index}.to_json)
      end
    end
  end
end
