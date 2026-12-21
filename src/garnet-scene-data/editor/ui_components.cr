require "./ui_component_project"
require "./ui_component_inputs"

module Garnet::Editor
  class UIBuilder
    @component : String?

    private def working_tree(data)
      if (name = @component) && (source = data["components"]?.try(&.[name]?))
        JSON::Any.new(data.as_h.merge({"root" => source["root"]}))
      else
        @component = nil
        data
      end
    end

    @template_list : JSON::Any?

    # Render a linked template in its collection while editing the original
    # component. The synthetic parent never participates in edits or history.
    private def template_list
      data = current.try(&.document.tree) || return
      root = working_tree(data)["root"]
      parent = parent_of(root, @selected)
      while parent
        if parent["type"].as_s == "collection"
          fields = parent.as_h.select("type", "bind", "columns", "min_cell_width", "row_height", "sort_by", "descending")
          fields["id"] = JSON::Any.new("__preview_items")
          fields["style"] = JSON.parse(%({"height":"100%","width":"100%"}))
          return JSON::Any.new(fields)
        end
        parent = parent_of(root, parent["id"].as_s)
      end
      @template_list if @component
    end

    private def template_preview(data)
      return data unless @component && (list = @template_list) && data
      root = JSON::Any.new(list.as_h.merge({"children" => JSON::Any.new([data["root"]])}))
      JSON::Any.new(data.as_h.merge({"root" => root}))
    end

    private def open_source(name)
      flush_field
      if name && !@component && (id = @selected)
        @screen_layers = ScreenLayers.new(id, @collapsed.dup, @locked.dup, @layers_filter)
      end
      @exposing = nil
      @picked_descendant = nil
      @layers_filter = ""
      @template_list = name ? template_list : nil
      @component = name
      reset_layer_history
      @selected = nil
      @multi.clear
      @locked.clear
      @collapsed.clear
      @canvas.fit
      @library_key = @mounted = @seen = nil
      if !name && (origin = @screen_layers)
        @screen_layers = nil
        @collapsed = origin.collapsed
        @locked = origin.locked
        @layers_filter = origin.filter
        select_node(origin.id)
      end
    end

    private def replace_screen(file, data)
      file.document.apply_json([JSON::Any.new({"op" => JSON::Any.new("replace_document"), "value" => data})])
    end

    private def component_editor(node, data)
      library = data["components"]?.try(&.as_h) || {} of String => JSON::Any
      if node["type"].as_s == "instance"
        name = node["component"].as_s
        link = data["component_links"]?.try(&.[name]?)
        if link
          source = link["source"].as_s
          panel << button("Open #{source}", "edit-source") { reveal_component_source(source, name) }
        else
          panel << button("Edit #{name}", "edit-source") { open_source(name) }
        end
        panel << button("Detach", "detach") { detach_instance(node, data) }
        panel << button("Reset overrides", "reset-overrides") { update(node, "overrides", nil) }
        instance_inputs(node, library[name])
        component_variants(node, library[name], !link)
        component_slots(node, library[name]["root"])
        component_overrides(node, library[name]["root"], data)
      elsif !@component
        panel << button("Create from selection", "make-component", false, :default) { extract_component(node) }
      end
      if source_name = @component
        if node["type"].as_s.in?("row", "column", "panel", "scroll_view")
          slot = node["slot"]?.try(&.as_bool) || false
          panel << button("Content slot", "content-slot", slot) { update(node, "slot", slot ? nil : true) }
        end
        input_source(source_name, node, data)
      end
      unless @component
        linked_screen_actions
        panel << button("Project components", "project-components") { browse_components }
      end
      return if library.empty?
      heading(panel, "Insert instance")
      library.each_key do |component_name|
        next if @component == component_name
        panel << button(component_name, "instance:#{component_name}") do
          add(data["root"], "", copy: JSON.parse({id: component_name, type: "instance", component: component_name}.to_json))
        end
      end
    end

    private def reveal_component_source(source, name)
      session = context.session || return
      data = session.document(source).document.tree
      layer = data["components"][name]["root"]["id"].as_s
      note("Source #{name} unavailable", true) unless reveal_reference([source, name, layer])
    rescue error
      problem(error)
    end

    private def component_variants(node, definition, editable)
      if variants = definition["variants"]?
        row = H.row(wrap: true)
        row << button("Base", "variant-base", !node["variant"]?) { update(node, "variant", nil) }
        variants.as_h.each_key do |variant|
          row << button(variant, "variant:#{variant}", node["variant"]? == variant) { update(node, "variant", variant) }
        end
        panel << row
      end
      return unless editable && node["overrides"]?.try(&.as_h.any? { |_, patch| !patch.as_h.empty? })
      field("Save variant", nil, "new-variant") do |key|
        save_variant(node, key.strip) unless key.blank?
      end
    end

    private def save_variant(node, key)
      id = node["id"].as_s
      change_definition(node["component"].as_s, id) do |definition, data|
        instance = UIDocument.find(working_tree(data)["root"], id) || raise ArgumentError.new("Missing instance")
        variants = definition.as_h["variants"] ||= JSON.parse("{}")
        raise ArgumentError.new("Choose a unique variant name") if variants[key]?
        base = instance["variant"]?.try { |v| variants[v.as_s].clone } || JSON.parse("{}")
        instance["overrides"].as_h.each do |child, properties|
          target = base.as_h[child] ||= JSON.parse("{}")
          properties.as_h.each do |name, value|
            inherited = target[name]?
            target.as_h[name] = if inherited && name.in?("style", "props")
                                  JSON::Any.new(inherited.as_h.merge(value.as_h))
                                else
                                  value
                                end
          end
        end
        variants.as_h[key] = base
        instance.as_h["variant"] = JSON::Any.new(key)
        instance.as_h.delete("overrides")
        # Inputs take precedence over variants. Avoid silently changing the
        # result when a local patch shadows a public property.
        before = U::Declarative::Templates.new(data).resolve(node)
        after = U::Declarative::Templates.new(data).resolve(instance)
        raise ArgumentError.new("Reset conflicting inputs before saving this variant") unless before == after
      end
    end

    private def component_slots(node, source)
      slots = node["slots"]?.try(&.as_h) || {} of String => JSON::Any
      UIDocument.walk(source) do |child, _|
        id = child["id"].as_s
        next unless child["slot"]?.try(&.as_bool) || slots.has_key?(id)
        row = H.row(wrap: true)
        row << H.text_label(context.font, id, muted: true)
        row << button("Paste content", "fill:#{id}", false, :quiet, !!@clipboard) do
          if content = @clipboard
            update(node, "slots", slots.merge({id => JSON::Any.new([content.clone])}))
          end
        end
        if slots.has_key?(id)
          row << button("Restore", "restore:#{id}") do
            remaining = slots.reject(id)
            update(node, "slots", remaining.empty? ? nil : remaining)
          end
        end
        panel << row
      end
    end

    private def component_overrides(instance, source, data)
      resolved = {} of String => JSON::Any
      UIDocument.walk(U::Declarative::Templates.new(data).resolve(instance)) do |item, _|
        resolved[item["id"].as_s] = item
      end
      UIDocument.walk(source) do |child, _|
        next unless child["type"].as_s.in?("label", "button", "rich_text")
        id = child["id"].as_s
        changes = instance["overrides"]?.try(&.as_h) || {} of String => JSON::Any
        overrides = changes[id]?.try(&.as_h) || {} of String => JSON::Any
        key = child["type"].as_s == "rich_text" ? "markup" : "text"
        prefix = instance["id"].as_s
        full_id = id == source["id"].as_s ? prefix : "#{prefix}/#{id}"
        actual = resolved[full_id]? || next
        attribute_field(actual, key, id, "override:#{id}") do |text|
          props = overrides.dup
          text.empty? ? props.delete(key) : (props[key] = JSON::Any.new(text))
          next_changes = changes.dup
          props.empty? ? next_changes.delete(id) : (next_changes[id] = JSON::Any.new(props))
          update(instance, "overrides", next_changes.empty? ? nil : next_changes)
        end
      end
    end

    private def extract_component(node)
      file = current || return
      data = file.document.tree
      id = node["id"].as_s
      return note("Unlock #{id} to edit it", true) if @locked.includes?(id)
      library = data.as_h["components"] ||= JSON.parse("{}")
      return note("Choose a unique widget ID", true) if library[id]?
      original = UIDocument.find(data["root"], id) || return
      library.as_h[id] = JSON::Any.new({"root" => original.clone})
      original.as_h.clear
      original.as_h.merge!(JSON.parse({type: "instance", id: id, component: id}.to_json).as_h)
      replace_screen(file, data)
      note("Created #{id}")
    rescue error
      problem(error)
    end

    private def detach_instance(node, data)
      expanded = U::Declarative::Templates.new(data).resolve(node)
      edit({op: "update_node", id: node["id"], values: expanded.as_h.merge(JSON.parse(%({"component":null,"variant":null,"slots":null,"props":null,"overrides":null})).as_h)})
    rescue error
      problem(error)
    end

    private def group_layers(root)
      file = current || return
      parent = parent_of(root, @selected) || return note("Select sibling layers", true)
      ids = parent["children"].as_a.map(&.["id"].as_s)
      chosen = ids.select { |id| @multi.includes?(id) }
      return note("Select sibling layers", true) unless chosen.size == @multi.size
      index = ids.index!(chosen.first)
      id = "group"
      while UIDocument.find(root, id)
        id += "_1"
      end
      ops = [JSON.parse({op: "add_node", parent: parent["id"], index: index, node: {id: id, type: "column"}}.to_json)]
      chosen.each { |key| ops << JSON.parse({op: "move_node", id: key, parent: id}.to_json) }
      apply_edits(file, ops)
      select_node(id)
    rescue error
      problem(error)
    end

    private def remove_layers
      file = current || return
      apply_edits(file, @multi.map { |id| JSON.parse({op: "remove_node", id: id}.to_json) })
      @multi.clear
      note("")
    rescue error
      problem(error)
    end
  end
end
