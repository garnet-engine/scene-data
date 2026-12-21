module Garnet::Editor
  class UIBuilder
    private LAYER_HEIGHT   =  28_f32
    private LAYER_VIEWPORT = 336_f32

    @reveal_layer = false
    @layer_target : Tuple(Entity, Float32)?
    @revealed_offset : Float32?
    @picked_descendant : String?
    private record ScreenLayers, id : String, collapsed : Set(String), locked : Set(String), filter : String
    @screen_layers : ScreenLayers?

    # Both authored and expanded IDs can contain slashes. If two instances
    # share a prefix, ask the runtime expander which one owns the child.
    private def owning_layer(data, root, id)
      candidates = [] of JSON::Any
      UIDocument.walk(root) do |node, _|
        name = node["id"].as_s
        return node if name == id
        candidates << node if node["type"] == "instance" && id.starts_with?("#{name}/")
      end
      return candidates.first? if candidates.size <= 1
      candidates.find do |instance|
        expanded = U::Declarative::Templates.new(data, @device.downcase).resolve(instance)
        UIDocument.find(expanded, id)
      end
    end

    private def select_node(id : String, modifiers = Garnet::Input::Modifiers::None) : Nil
      data = current.try { |file| working_tree(file.document.tree) } || return
      root = data["root"]? || return
      node = owning_layer(data, root, id) || return
      owner = node["id"].as_s
      @layers_filter = "" unless layer_matches?(node)
      expand_ancestors(root, owner) unless @collapsed.empty?
      choose_layer(owner, modifiers)
      @picked_descendant = id if id != owner && @selected == owner
      @reveal_layer = true
      @library_key = nil
    end

    private def picked_source(instance, data)
      picked = @picked_descendant || return
      prefix = "#{instance["id"]}/"
      return unless picked.starts_with?(prefix)
      source = descendant_source(data, instance, picked.lchop(prefix)) || return
      name, local = source
      linked = data["component_links"]?.try(&.[name]?).try(&.["source"].as_s)
      @properties << button("Edit #{local} in #{name}", "reveal-source", variant: :default) do
        if linked
          note("Source layer unavailable", true) unless reveal_reference([linked, name, local])
        else
          open_source(name)
          select_node(local)
        end
      end
    end

    # Component expansion qualifies local IDs at instance boundaries only.
    # Slot replacements belong to the caller, not the shared definition.
    private def descendant_source(data, instance, path)
      library = data["components"]? || return
      while name = instance["component"]?.try(&.as_s)
        root = library[name]?.try(&.["root"]) || return
        node = owning_layer(data, root, path) || return
        id = node["id"].as_s
        return if replaced_slot_child?(instance, root, id)
        return {name, id} if path == id
        path = path.lchop("#{id}/")
        instance = node
      end
    end

    private def replaced_slot_child?(instance, root, id)
      instance["slots"]?.try &.as_h.any? do |slot, _|
        container = UIDocument.find(root, slot)
        container && slot != id && UIDocument.find(container, id)
      end
    end

    private def expand_ancestors(node, id) : Bool
      return true if node["id"] == id
      return false unless node["children"]?.try(&.as_a.any? { |child| expand_ancestors(child, id) })
      @collapsed.delete(node["id"].as_s)
      true
    end

    private def layer_matches?(node)
      @layers_filter.empty? || node["id"].as_s.downcase.includes?(@layers_filter) || node["type"].as_s.includes?(@layers_filter)
    end

    private def visible_offset(offset, height, top, size)
      offset.clamp({top + size - height, 0_f32}.max, top)
    end

    # Virtual rows need the inner scroll position before they mount. The
    # outer scroll view can only be adjusted after the palette has laid out.
    private def reveal_virtual_row(list, index)
      top = index * LAYER_HEIGHT
      @layer_scroll = visible_offset(@layer_scroll, LAYER_VIEWPORT, top, LAYER_HEIGHT)
      @layer_target = {list, top - @layer_scroll}
    end

    # Track the row through a resize until the designer scrolls either the
    # panel or its virtual list independently.
    private def scrolled_since_reveal?(row, position)
      offset = @revealed_offset || return false
      offset != position.offset || (row == @list && row[U::Scroll].position.offset != @layer_scroll)
    end

    private def finish_layer_reveal
      target = @layer_target || return
      row, inset = target
      return @layer_target = nil if row.dead?
      box = row[U::Box]?.try(&.rect) || return
      viewport = @library[U::Box]?.try(&.rect) || return
      return if viewport.height < LAYER_HEIGHT || box.height <= 0
      position = @library[U::Scroll].position
      return @layer_target = nil if scrolled_since_reveal?(row, position)
      size = row == @list ? LAYER_HEIGHT : box.height
      next_offset = visible_offset(position.offset, viewport.height, box.y + inset, size)
      position.offset = next_offset unless position.offset == next_offset
      @revealed_offset = next_offset
    end
  end
end
