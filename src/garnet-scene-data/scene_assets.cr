module Garnet::SceneData
  # A sparse override of one component on a source node of a placed scene asset.
  record Override, node : String, component : String, values : Hash(String, JSON::Any) do
    # Encodes *value* with *binding* as a complete override of its component on *node*.
    def self.new(node : String, binding : Binding(T), value : T) : self forall T
      new(node, binding.schema.id, binding.write(value))
    end
  end

  class Registry
    @scene_assets = {} of String => String

    # Register the source of a reusable scene under its logical asset ID.
    def scene_asset(id : String, source : String) : Nil
      if id.empty? || @scene_assets.has_key?(id)
        raise ArgumentError.new("Invalid or duplicate scene asset #{id}")
      end
      @scene_assets[id] = source
    end

    # Registers every asset of *kind* in *database* as a scene asset, under its
    # alias when it has one and its GUID otherwise. Returns the registered IDs.
    def scene_assets(database : Content::AssetDatabase, kind : String = "scene") : Array(String)
      database.entries(kind).map do |entry|
        id = entry.reference
        scene_asset(id, database.source(entry.guid).open(&.gets_to_end))
        id
      end
    end

    # Lists the registered scene asset IDs.
    def scene_assets : Array(String)
      @scene_assets.keys
    end

    # Returns a version 1 document whose root places scene asset *id*.
    #
    # When *id* is not a scene asset but a registered factory, the root is a
    # node built by that factory. *node* is the root's document ID and
    # defaults to the scene's own root ID (or the factory ID). *overrides*
    # address source nodes by their IDs within the scene asset.
    def instance_document(id : String, *, node : String? = nil, name : String? = nil,
                          overrides : Enumerable(Override) = [] of Override) : JSON::Any
      root = {} of String => JSON::Any
      if @scene_assets.has_key?(id)
        root["id"] = JSON::Any.new(node || asset_root_id(id))
        root["instance"] = JSON::Any.new(id)
        entries = overrides.map do |entry|
          JSON::Any.new({
            "node"      => JSON::Any.new(entry.node),
            "component" => JSON::Any.new(entry.component),
            "version"   => JSON::Any.new(schema(entry.component).version.to_i64),
            "values"    => JSON::Any.new(entry.values.dup),
          })
        end
        root["overrides"] = JSON::Any.new(entries) unless entries.empty?
      elsif @factories.has_key?(id)
        raise Error.new("Factory #{id} has no source nodes to override") unless overrides.empty?
        root["id"] = JSON::Any.new(node || id)
        root["factory"] = JSON::Any.new(id)
      else
        raise Error.new("Unknown scene asset or factory #{id}")
      end
      root["name"] = JSON::Any.new(name) if name
      JSON::Any.new({"version" => JSON::Any.new(1_i64), "root" => JSON::Any.new(root)})
    end

    # Builds registered scene asset (or factory) *id* as a detached instance.
    #
    # ```
    # gate = registry.instantiate("example.gate_scene", node: "west",
    #   overrides: [SceneData::Override.new("gate", Gate.scene_binding, Gate.new(96.0))])
    # world.adopt(gate.root)
    # gate["west/gate"] # descendant IDs are qualified by the placement ID
    # ```
    def instantiate(id : String, *, node : String? = nil, name : String? = nil,
                    overrides : Enumerable(Override) = [] of Override) : Instance
      build(instance_document(id, node: node, name: name, overrides: overrides))
    end

    # Expands reusable scene asset *id* into a standalone, editable node tree
    # detached from the source template.
    #
    # Unlike a placed `"instance"` node (which links back to the source asset
    # and restricts edits to sparse overrides), a cloned node tree can have
    # components and children freely added, removed, or modified. Descendant
    # IDs are converted from `"root/child"` to `"root-child"` and all internal
    # entity references are remapped accordingly.
    def clone_asset(id : String, *, node : String? = nil, name : String? = nil,
                    overrides : Enumerable(Override) = [] of Override,
                    existing_ids : Set(String)? = nil) : JSON::Any
      doc = instance_document(id, node: node, name: name, overrides: overrides)
      detach_node_tree(expanded(doc)["root"], existing_ids)
    end

    protected def expand_instance_standalone(instance_node : Values, existing_ids : Set(String)? = nil) : JSON::Any
      expanded_root = expand_node(JSON::Any.new(instance_node), Expansion.new, 0, nil, nil)
      detach_node_tree(expanded_root, existing_ids)
    end

    private def detach_node_tree(root_value : JSON::Any, existing_ids : Set(String)? = nil) : JSON::Any
      copy = root_value.clone.as_h
      root_id = string(copy, "id", "Clone")
      nodes = [copy]
      mapping = {} of String => String
      used = existing_ids ? existing_ids.dup : Set(String).new
      mapping[root_id] = root_id
      used << root_id
      prefix = "#{root_id}/"

      index = 0
      while index < nodes.size
        array(nodes[index], "children", root_id).each do |child|
          child_data = child.as_h
          old_id = string(child_data, "id", "Clone")
          suffix = old_id.starts_with?(prefix) ? old_id.lchop(prefix) : old_id
          base = "#{root_id}-#{suffix.tr("/", "-")}"
          candidate = base
          counter = 2
          while used.includes?(candidate)
            candidate = "#{base}-#{counter}"
            counter += 1
          end
          used << candidate
          mapping[old_id] = candidate
          nodes << child_data
        end
        index += 1
      end

      nodes.each { |n| remap_duplicate(n, mapping) }
      JSON::Any.new(copy)
    end

    protected def asset_root_id(id : String) : String
      source = @scene_assets[id]? || raise Error.new("Unknown scene asset #{id}")
      JSON.parse(source)["root"]["id"].as_s
    end

    protected def local_property(type : String, key : String, value : JSON::Any, instance : String, root : String) : JSON::Any
      field = schema(type).fields.find(&.key.==(key))
      return value unless field
      prefix = "#{instance}/"
      remap_reference(field, value, "#{instance}.#{type}") do |reference|
        reference == instance ? root : reference.lchop(prefix)
      end
    end

    protected def remap_duplicate(node : Values, mapping : Hash(String, String)) : Nil
      old = string(node, "id", "Duplicate")
      node["id"] = JSON::Any.new(mapping[old])
      array(node, "components", old).each do |entry|
        data = object(entry, old)
        type = string(data, "type", old)
        values = component_values(data, type, old)
        qualify_references(schema(type).fields, values, old) { |reference| mapping[reference]? || reference }
        data["version"] = JSON::Any.new(schema(type).version.to_i64)
        data["values"] = JSON::Any.new(values)
      end
    end

    protected def expanded(document : JSON::Any) : JSON::Any
      data = object(document, "Document").dup
      root = data["root"]? || raise Error.new("Scene requires a root entity")
      data["root"] = expand_node(root, Expansion.new, 0, nil, nil)
      JSON::Any.new(data)
    end

    private class Expansion
      getter active = Set(String).new
      property count = 0
    end

    private def expand_node(value : JSON::Any, expansion : Expansion, depth : Int32,
                            prefix : String?, source_root : String?) : JSON::Any
      expansion.count += 1
      if depth > 64 || expansion.count > 10_000
        raise Error.new("Expanded scene entity limit exceeded")
      end
      data = object(value, "Scene node").dup
      local_id = string(data, "id", "Scene node")
      if prefix && local_id.includes?('/')
        raise Error.new("Reusable scene node IDs cannot contain '/'")
      end
      id = qualify(local_id, prefix, source_root)
      if data.has_key?("instance")
        return expand_instance(data, id, expansion, depth)
      end

      data["id"] = JSON::Any.new(id)
      if prefix && data.has_key?("components")
        components = [] of JSON::Any
        array(data, "components", id).each { |entry| components << qualify_component(entry, id, prefix, source_root) }
        data["components"] = JSON::Any.new(components)
      end
      if data.has_key?("children")
        children = [] of JSON::Any
        array(data, "children", id).each { |child| children << expand_node(child, expansion, depth + 1, prefix, source_root) }
        data["children"] = JSON::Any.new(children)
      end
      JSON::Any.new(data)
    end

    private def expand_instance(data : Values, id : String, expansion : Expansion, depth : Int32) : JSON::Any
      asset = string(data, "instance", id)
      if data.has_key?("factory") || data.has_key?("components") || data.has_key?("children")
        raise Error.new("Scene instance #{id} uses its source hierarchy; configure it with overrides")
      end
      source = @scene_assets[asset]? || raise Error.new("Unknown scene asset #{asset} at #{id}")
      raise Error.new("Scene asset cycle at #{id}: #{asset}") unless expansion.active.add?(asset)
      begin
        document = object(JSON.parse(source), asset)
        unless document["version"]?.try(&.as_i?) == 1
          raise Error.new("Unsupported scene document version for #{asset}")
        end
        root_node = document["root"]? || raise Error.new("Scene asset #{asset} requires a root")
        root = object(root_node, asset)
        source_id = string(root, "id", asset)
        apply_overrides(root, array(data, "overrides", id), id)
        if name = data["name"]?
          root["name"] = name
        end
        expand_node(root_node, expansion, depth + 1, id, source_id)
      rescue ex : JSON::ParseException
        raise Error.new("Invalid scene asset #{asset} at #{id}: #{ex.message}")
      ensure
        expansion.active.delete(asset)
      end
    end

    private def apply_overrides(root : Values, overrides : Array(JSON::Any), id : String) : Nil
      seen = Set(Tuple(String, String)).new
      overrides.each do |entry|
        patch = object(entry, "Override at #{id}")
        target = string(patch, "node", id)
        type = string(patch, "component", id)
        location = "#{id}/#{target}.#{type}"
        raise Error.new("Duplicate override at #{location}") unless seen.add?({target, type})

        node = source_node(root, target) || raise Error.new("Unknown override node at #{location}")
        component = array(node, "components", location).find { |item| item["type"]?.try(&.as_s?) == type }
        data = component.try(&.as_h?) || raise Error.new("Unknown override component at #{location}")
        base = component_values(data, type, location)
        values = component_values(patch, type, location, override: true)
        data["version"] = JSON::Any.new(schema(type).version.to_i64)
        data["values"] = JSON::Any.new(base.merge(values))
      end
    end

    private def source_node(root : Values, id : String) : Values?
      pending = [root]
      until pending.empty?
        node = pending.pop
        return node if node["id"]?.try(&.as_s?) == id
        array(node, "children", id).reverse_each { |child| pending << object(child, id) }
      end
      nil
    end

    private def qualify_component(value : JSON::Any, id : String, prefix : String, root : String?) : JSON::Any
      data = object(value, "Component at #{id}").dup
      type = string(data, "type", id)
      location = "#{id}.#{type}"
      values = component_values(data, type, location)
      qualify_references(schema(type).fields, values, location) { |reference| qualify(reference, prefix, root) }
      data["version"] = JSON::Any.new(schema(type).version.to_i64)
      data["values"] = JSON::Any.new(values)
      JSON::Any.new(data)
    end

    private def qualify_references(fields : Array(Field), values : Values, location : String, &qualify : String -> String) : Nil
      fields.each do |field|
        if references?(field) && (value = values[field.key]? || field.default)
          values[field.key] = remap_reference(field, value, location, &qualify)
        end
      end
    end

    private def references?(field : Field) : Bool
      case field.kind
      when .entity?, .action? then true
      when .array?            then references?(field.element.not_nil!)
      when .record?           then field.fields.any? { |nested| references?(nested) }
      else                         false
      end
    end

    private def remap_reference(field : Field, value : JSON::Any, location : String, &remap : String -> String) : JSON::Any
      if field.kind.entity? && (reference = value.as_s?) && !reference.empty?
        JSON::Any.new(remap.call(reference))
      elsif field.kind.action? && !value.raw.nil?
        path = "#{location}.#{field.key}"
        action, arguments = read_action(value, field.event_slot, field.reference_type, path)
        qualify_references(action.schema.fields, arguments, path, &remap)
        action_value(action.schema.id, action.schema.version, arguments)
      elsif field.kind.array? && (items = value.as_a?)
        element = field.element.not_nil!
        JSON::Any.new(items.map_with_index { |item, index| remap_reference(element, item, "#{location}.#{field.key}[#{index}]", &remap) })
      elsif field.kind.record? && (nested = value.as_h?)
        copy = nested.dup
        qualify_references(field.fields, copy, "#{location}.#{field.key}", &remap)
        JSON::Any.new(copy)
      else
        value
      end
    end

    private def qualify(id : String, prefix : String?, root : String?) : String
      return id unless prefix
      id == root ? prefix : "#{prefix}/#{id}"
    end

    private def component_values(data : Values, type : String, location : String, *, override = false) : Values
      version = data["version"]?.try(&.as_i?) || raise Error.new("Expected component version at #{location}")
      input = data["values"]? || raise Error.new("Missing values at #{location}")
      upgrade(type, version, object(input, location), location, override: override)
    end
  end
end
