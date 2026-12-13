module Garnet::SceneData
  # A sparse override of one component on a source node of a placed scene asset.
  record Override, node : String, component : String, values : Hash(String, JSON::Any) do
    # Encodes *value* with *binding* as a complete override of its component on *node*.
    def self.new(node : String, binding : Binding(T), value : T) : self forall T
      new(node, binding.schema.id, binding.write(value))
    end
  end

  class Registry
    @scene_assets = {} of String => String | Proc(String)
    @asset_roots = {} of String => String?
    # Advances each time `#replace_scene_asset` changes a scene asset.
    getter scene_assets_revision = 0_u64

    # Register the source of a reusable scene under its logical asset ID.
    # A callable source is resolved on use. It can be invoked from a scene
    # worker and must return a fresh, complete document each time.
    def scene_asset(id : String, source : String | Proc(String)) : Nil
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

    # Replaces the source of registered scene asset *id*, such as after
    # editing it, so documents placing it expand the new version.
    def replace_scene_asset(id : String, source : String) : Nil
      raise Error.new("Unknown scene asset #{id}") unless @scene_assets.has_key?(id)
      return if @scene_assets[id] == source
      @scene_assets[id] = source
      @asset_roots.delete(id)
      @scene_assets_revision += 1
    end

    # Returns the source of registered scene asset *id*, or `nil`.
    def scene_asset_source?(id : String) : String?
      source = @scene_assets[id]?
      source.is_a?(Proc(String)) ? source.call : source
    end

    def scene_asset?(id : String) : Bool
      @scene_assets.has_key?(id)
    end

    # The ID that source-local node *local* of scene asset *asset* has in that
    # asset's own document. They differ only for a variant, whose document
    # qualifies its base's nodes by the variant root's ID.
    def source_node_id(asset : String, local : String) : String
      root = JSON.parse(scene_asset_source?(asset) || raise Error.new("Unknown scene asset #{asset}"))["root"]
      return local unless root["instance"]?
      id = root["id"].as_s
      local == id ? id : "#{id}/#{local}"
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
      expanded_root = local_tree(JSON::Any.new(instance_node), Expansion.new, 0, strict: false)
      detach_node_tree(JSON::Any.new(expanded_root), existing_ids)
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
      asset_root_id?(id) || raise Error.new("Unknown scene asset #{id}")
    end

    # The root node ID of scene asset *id*, or `nil` when it isn't registered or has none.
    def asset_root_id?(id : String) : String?
      return @asset_roots[id] if @asset_roots.has_key?(id)
      source = scene_asset_source?(id) || return
      @asset_roots[id] = begin
        JSON.parse(source)["root"]?.try(&.["id"]?).try(&.as_s?)
      rescue JSON::ParseException
        nil
      end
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
      data["root"] = JSON::Any.new(local_tree(root, Expansion.new, 0, strict: false))
      JSON::Any.new(data)
    end

    private class Expansion
      getter active = Set(String).new
      property count = 0
    end

    # Expands the node tree *value* in its own ID namespace: plain nodes keep
    # their IDs and a placed instance becomes its source's tree with IDs
    # qualified by the placement ID (`"west/gate"`). *strict* rejects `/` in
    # authored IDs, which only qualified IDs may contain.
    private def local_tree(value : JSON::Any, expansion : Expansion, depth : Int32, *, strict : Bool) : Values
      expansion.count += 1
      if depth > 64 || expansion.count > 10_000
        raise Error.new("Expanded scene entity limit exceeded")
      end
      data = object(value, "Scene node").dup
      id = string(data, "id", "Scene node")
      raise Error.new("Reusable scene node IDs cannot contain '/'") if strict && id.includes?('/')
      if data.has_key?("instance")
        tree = instance_tree(data, id, expansion, depth)
        root = string(tree, "id", id)
        return requalify(tree) { |reference| qualify(reference, id, root) }
      end
      if data.has_key?("children")
        children = array(data, "children", id).map { |child| JSON::Any.new(local_tree(child, expansion, depth + 1, strict: strict)) }
        data["children"] = JSON::Any.new(children)
      end
      data
    end

    # The tree of the scene asset placed by instance node *data*, with IDs
    # local to that asset (its root keeps the asset's root ID), after the
    # placement's own edits. A variant (an asset whose root places another
    # asset) is its base's tree with the variant's edits and root ID.
    private def instance_tree(data : Values, id : String, expansion : Expansion, depth : Int32) : Values
      asset = string(data, "instance", id)
      if data.has_key?("factory") || data.has_key?("components") || data.has_key?("children")
        raise Error.new("Scene instance #{id} uses its source hierarchy; configure it with overrides")
      end
      source = scene_asset_source?(asset) || raise Error.new("Unknown scene asset #{asset} at #{id}")
      raise Error.new("Scene asset cycle at #{id}: #{asset}") unless expansion.active.add?(asset)
      begin
        document = object(JSON.parse(source), asset)
        unless document["version"]?.try(&.as_i?) == 1
          raise Error.new("Unsupported scene document version for #{asset}")
        end
        root_value = document["root"]? || raise Error.new("Scene asset #{asset} requires a root")
        root = object(root_value, asset)
        root_id = string(root, "id", asset)
        tree = if root.has_key?("instance")
                 base = instance_tree(root, root_id, expansion, depth + 1)
                 base_root = string(base, "id", asset)
                 base_root == root_id ? base : requalify(base) { |reference| reference == base_root ? root_id : reference }
               else
                 local_tree(root_value, expansion, depth + 1, strict: true)
               end
        apply_instance_edits(tree, data, id, expansion, depth)
        data["name"]?.try { |name| tree["name"] = name }
        data["active"]?.try { |active| tree["active"] = active }
        tree
      rescue ex : JSON::ParseException
        raise Error.new("Invalid scene asset #{asset} at #{id}: #{ex.message}")
      ensure
        expansion.active.delete(asset)
      end
    end

    # A copy of *tree* with every node ID and entity reference passed through *remap*.
    private def requalify(tree : Values, &remap : String -> String) : Values
      copy = tree.dup
      id = remap.call(string(copy, "id", "Scene node"))
      copy["id"] = JSON::Any.new(id)
      if copy.has_key?("components")
        copy["components"] = JSON::Any.new(array(copy, "components", id).map { |entry| qualify_component(entry, id, &remap) })
      end
      if copy.has_key?("children")
        copy["children"] = JSON::Any.new(array(copy, "children", id).map { |child| JSON::Any.new(requalify(object(child, id), &remap)) })
      end
      copy
    end

    private record TreeNode, data : Values, parent : Values?

    private def index_tree(root : Values) : Hash(String, TreeNode)
      index = {} of String => TreeNode
      pending = [{root, nil.as(Values?)}]
      while entry = pending.pop?
        node, parent = entry
        index[string(node, "id", "Scene node")] = TreeNode.new(node, parent)
        array(node, "children", "Scene node").each { |child| pending << {object(child, "Scene node"), node} }
      end
      index
    end

    # Applies the structural edits and field overrides of instance node
    # *data* (placed as *id*) to *tree*, in this order: removed nodes, added
    # nodes, removed components, added components, field overrides.
    private def apply_instance_edits(tree : Values, data : Values, id : String, expansion : Expansion, depth : Int32) : Nil
      index = index_tree(tree)
      root = string(tree, "id", id)
      unless (removed = array(data, "removed_nodes", id)).empty?
        removed.each do |entry|
          target = entry.as_s? || raise Error.new("Expected a node ID in removed_nodes at #{id}")
          raise Error.new("Cannot remove the root of scene instance #{id}") if target == root
          node = index[target]? || raise Error.new("Unknown removed node #{id}/#{target}", code: "unknown_entity", path: "#{id}/#{target}")
          array(node.parent.not_nil!, "children", id).reject!(&.as_h.same?(node.data))
        end
        index = index_tree(tree)
      end
      if added = data["added_nodes"]?
        object(added, "#{id}.added_nodes").each do |parent, children|
          node = index[parent]? || raise Error.new("Unknown parent #{id}/#{parent} for added nodes", code: "unknown_entity", path: "#{id}/#{parent}")
          target = (node.data["children"] ||= JSON::Any.new([] of JSON::Any)).as_a
          array_value(children, "#{id}.added_nodes.#{parent}").each do |child|
            built = local_tree(child, expansion, depth + 1, strict: true)
            index_tree(built).each_key do |key|
              raise Error.new("Added node #{id}/#{key} duplicates a node of the source scene", code: "duplicate", path: "#{id}/#{key}") if index.has_key?(key)
            end
            target << JSON::Any.new(built)
          end
        end
        index = index_tree(tree)
      end
      array(data, "removed_components", id).each do |entry|
        patch = object(entry, "Removed component at #{id}")
        target, type = string(patch, "node", id), string(patch, "component", id)
        items = own_components(instance_node(index, id, target, type), id)
        unless items.reject! { |item| item["type"]?.try(&.as_s?) == type }
          raise Error.new("Unknown removed component at #{id}/#{target}.#{type}", path: "#{id}/#{target}.#{type}")
        end
      end
      array(data, "added_components", id).each do |entry|
        patch = object(entry, "Added component at #{id}")
        target, type = string(patch, "node", id), string(patch, "type", id)
        location = "#{id}/#{target}.#{type}"
        items = own_components(instance_node(index, id, target, type), id)
        if items.any? { |item| item["type"]?.try(&.as_s?) == type }
          raise Error.new("Duplicate component at #{location}", code: "duplicate", path: location)
        end
        items << JSON::Any.new({"type" => JSON::Any.new(type), "version" => JSON::Any.new(schema(type).version.to_i64),
                                "values" => JSON::Any.new(component_values(patch, type, location))})
      end
      apply_overrides(index, array(data, "overrides", id), id)
    end

    private def instance_node(index : Hash(String, TreeNode), id : String, target : String, type : String) : Values
      node = index[target]? || raise Error.new("Unknown override node at #{id}/#{target}.#{type}", code: "unknown_entity", path: "#{id}/#{target}")
      node.data
    end

    # Replaces *node*'s component list with copies it can change without
    # touching the source or authored JSON they came from.
    private def own_components(node : Values, id : String) : Array(JSON::Any)
      items = array(node, "components", id).map { |item| JSON::Any.new(object(item, id).dup) }
      node["components"] = JSON::Any.new(items)
      items
    end

    private def array_value(value : JSON::Any, location : String) : Array(JSON::Any)
      value.as_a? || raise Error.new("Expected an array at #{location}")
    end

    private def apply_overrides(index : Hash(String, TreeNode), overrides : Array(JSON::Any), id : String) : Nil
      seen = Set(Tuple(String, String)).new
      overrides.each do |entry|
        patch = object(entry, "Override at #{id}")
        target = string(patch, "node", id)
        type = string(patch, "component", id)
        location = "#{id}/#{target}.#{type}"
        raise Error.new("Duplicate override at #{location}") unless seen.add?({target, type})

        items = own_components(instance_node(index, id, target, type), id)
        component = items.find { |item| item["type"]?.try(&.as_s?) == type }
        data = component.try(&.as_h?) || raise Error.new("Unknown override component at #{location}")
        base = component_values(data, type, location)
        values = component_values(patch, type, location, override: true)
        data["version"] = JSON::Any.new(schema(type).version.to_i64)
        data["values"] = JSON::Any.new(base.merge(values))
      end
    end

    private def qualify_component(value : JSON::Any, id : String, &remap : String -> String) : JSON::Any
      data = object(value, "Component at #{id}").dup
      type = string(data, "type", id)
      location = "#{id}.#{type}"
      values = component_values(data, type, location)
      qualify_references(schema(type).fields, values, location, &remap)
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
