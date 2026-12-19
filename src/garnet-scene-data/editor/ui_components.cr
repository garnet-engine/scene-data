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

    private def open_source(name)
      flush_field
      @component = name
      @selected = nil
      @multi.clear
      @locked.clear
      @collapsed.clear
      @canvas.fit
      @library_key = @mounted = @seen = nil
    end

    private def replace_screen(file, data)
      file.document.apply_json([JSON::Any.new({"op" => JSON::Any.new("replace_document"), "value" => data})])
    end

    private def component_editor(node, data)
      library = data["components"]?.try(&.as_h) || {} of String => JSON::Any
      if node["type"].as_s == "instance"
        name = node["component"].as_s
        panel << button("Edit #{name}", "edit-source") { open_source(name) }
        panel << button("Detach", "detach") { detach_instance(node, data) }
        panel << button("Reset overrides", "reset-overrides") { update(node, "overrides", nil) }
        library[name]["variants"]?.try(&.as_h.each_key do |variant|
          panel << button(variant, "variant:#{variant}") { update(node, "variant", variant) }
        end)
        component_overrides(node, library[name]["root"])
      elsif !@component
        panel << button("Create from selection", "make-component", false, :default) { extract_component(node) }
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

    private def component_overrides(instance, source)
      UIDocument.walk(source) do |child, _|
        next unless child["type"].as_s.in?("label", "button", "rich_text")
        id = child["id"].as_s
        changes = instance["overrides"]?.try(&.as_h) || {} of String => JSON::Any
        overrides = changes[id]?.try(&.as_h) || {} of String => JSON::Any
        key = child["type"].as_s == "rich_text" ? "markup" : "text"
        field(id, overrides[key]? || child[key]?, "override:#{id}") do |text|
          props = overrides.dup
          text.empty? ? props.delete(key) : (props[key] = JSON::Any.new(text))
          update(instance, "overrides", changes.merge({id => JSON::Any.new(props)}))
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
      edit({op: "update_node", id: node["id"], values: expanded.as_h.merge(JSON.parse(%({"component":null,"variant":null,"slots":null,"overrides":null})).as_h)})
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
