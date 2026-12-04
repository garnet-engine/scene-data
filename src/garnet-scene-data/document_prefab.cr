require "./document"

module Garnet::SceneData
  # One change a placed scene instance makes to its source scene (see
  # `Document#instance_changes`). *node* is the change's node in the
  # document that places the scene; *component* and *key* narrow it like
  # `Operation.revert` does, so each change can be applied or reverted on
  # its own.
  record InstanceChange, kind : InstanceChange::Kind, node : String, component : String? = nil,
    key : String? = nil do
    enum Kind
      # A field value the instance overrides.
      Value
      # A component the instance adds to a source node.
      AddedComponent
      # A component the instance removes from a source node.
      RemovedComponent
      # A node the instance adds.
      AddedNode
      # A source node the instance removes.
      RemovedNode
    end
  end

  class Document
    # Every change placed instance *placement* makes to its source scene,
    # in a stable order (see `Draft#instance_changes`).
    def instance_changes(placement : String) : Array(InstanceChange)
      @draft.instance_changes(placement)
    end

    # The nodes *ids* as a reusable scene document (see `Draft#extract_prefab`).
    def extract_prefab(ids : Enumerable(String), root_id : String) : JSON::Any
      @draft.extract_prefab(ids, root_id)
    end

    # Turns the nodes *ids* into a reusable scene: registers their
    # `#extract_prefab` document with the registry as scene asset *asset*,
    # then replaces them with a placement of it (see
    # `#replace_with_instance`). Returns the scene document, for the caller
    # to save as the asset's file.
    def create_prefab(ids : Enumerable(String), asset : String, placement : String? = nil) : JSON::Any
      template = extract_prefab(ids, asset)
      @registry.scene_asset(asset, template.to_json)
      replace_with_instance(ids, asset, placement)
      template
    end

    # Replaces the sibling nodes *ids* with a placement of registered
    # scene asset *asset* where the first of them was, as one undoable
    # edit, and returns the placement's ID (*placement*, or a free ID based
    # on the last part of *asset*: `gate` for `props.gate`).
    def replace_with_instance(ids : Enumerable(String), asset : String, placement : String? = nil, *,
                              expected_revision : UInt64 = revision) : String
      operations, id = @draft.replace_with_instance_operations(ids, asset, placement)
      edit(record_undo: true, expected_revision: expected_revision) do |draft|
        operations.each { |operation| draft.apply(operation) }
      end
      id
    end
  end

  class Draft
    # Every change placed instance *placement* makes to its source scene:
    # overridden field values, added and removed components, and added and
    # removed nodes, each in the order it is stored.
    def instance_changes(placement : String) : Array(InstanceChange)
      location = authored[placement]?
      raise Error.new("#{placement} is not a placed scene", code: "invalid_value", path: placement) unless location && location.data.has_key?("instance")
      scope = instance_scope(placement)
      changes = [] of InstanceChange
      list(scope.data, "overrides").each do |entry|
        node = scope.qualify(entry["node"].as_s)
        type = entry["component"].as_s
        entry["values"]?.try(&.as_h?).try &.each_key do |key|
          changes << InstanceChange.new(:value, node, type, key)
        end
      end
      {"added_components" => InstanceChange::Kind::AddedComponent, "removed_components" => InstanceChange::Kind::RemovedComponent}.each do |key, kind|
        list(scope.data, key).each do |entry|
          type = (entry["component"]? || entry["type"]?).try(&.as_s?) || next
          changes << InstanceChange.new(kind, scope.qualify(entry["node"].as_s), type)
        end
      end
      scope.data["added_nodes"]?.try(&.as_h?).try &.each_value do |children|
        children.as_a?.try &.each do |child|
          child["id"]?.try(&.as_s?).try { |id| changes << InstanceChange.new(:added_node, id) }
        end
      end
      list(scope.data, "removed_nodes").each do |entry|
        changes << InstanceChange.new(:removed_node, scope.qualify(entry.as_s))
      end
      changes
    end

    # The nodes *ids* as a version 1 reusable scene document with root ID
    # *root_id*. One node's subtree becomes the scene itself (see
    # `#extract_template`); several sibling subtrees go under a new root
    # with an identity transform. Node IDs become local to the scene and
    # references between the extracted nodes follow them.
    def extract_prefab(ids : Enumerable(String), root_id : String) : JSON::Any
      tops = prefab_roots(ids)
      return extract_template(tops.first, root_id: root_id) if tops.size == 1
      copies = tops.map do |id|
        data = authored[id]?.try(&.data)
        (data && !data.has_key?("instance") ? data : resolved(id)).clone
      end
      nodes = [] of Values
      copies.each { |copy| nodes << copy }
      cursor = 0
      while cursor < nodes.size
        list(nodes[cursor], "children").each { |child| nodes << child.as_h }
        cursor += 1
      end
      used = Set{root_id}
      mapping = {} of String => String
      nodes.each do |node|
        old = node["id"].as_s
        base = old.split('/').last
        base = "node" if base.empty?
        candidate = base
        counter = 2
        while used.includes?(candidate)
          candidate = "#{base}-#{counter}"
          counter += 1
        end
        used << candidate
        mapping[old] = candidate
      end
      nodes.each { |node| @registry.remap_duplicate(node, mapping) }
      root = {"id" => JSON::Any.new(root_id), "children" => JSON::Any.new(copies.map { |copy| JSON::Any.new(copy) })} of String => JSON::Any
      if schema = @registry.schema?(TRANSFORM3D)
        root["components"] = JSON::Any.new([JSON::Any.new({
          "type" => JSON::Any.new(TRANSFORM3D), "version" => JSON::Any.new(schema.version.to_i64),
          "values" => JSON::Any.new(Values.new),
        })])
      end
      JSON::Any.new({"version" => JSON::Any.new(1_i64), "root" => JSON::Any.new(root)})
    end

    # The operations that replace *ids* with a placement of *asset*, and
    # the placement's ID.
    protected def replace_with_instance_operations(ids : Enumerable(String), asset : String,
                                                   placement : String?) : Tuple(Array(Operation), String)
      tops = prefab_roots(ids)
      tops.each do |id|
        unless authored.has_key?(id)
          raise Error.new("#{id} belongs to a placed scene; apply or unpack it first", code: "invalid_value", path: id)
        end
      end
      first = locate(tops.first)
      parent = first.parent || raise Error.new("Cannot replace the document root", code: "invalid_value", path: tops.first)
      tops.each do |id|
        next if locate(id).parent == parent
        raise Error.new("Make a reusable scene from nodes under one parent", code: "invalid_value", path: id)
      end
      siblings = first.siblings || [] of JSON::Any
      # The first node in document order, so no removed sibling is before it.
      index = siblings.index(&.as_h.same?(first.data)) || siblings.size
      used = nodes.map(&.id).to_set
      authored.each_key { |id| used << id }
      tops.each { |id| used.delete(id) }
      id = placement || asset.split(/[\/.]/).last.gsub(/[^A-Za-z0-9_-]/, "-")
      if used.includes?(id)
        raise Error.new("Node ID #{id} is taken", code: "duplicate", path: id) if placement
        stem = id
        counter = 2
        while used.includes?(id)
          id = "#{stem}-#{counter}"
          counter += 1
        end
      end
      operations = tops.map { |top| Operation.remove_node(top) }
      operations << Operation.instantiate(parent, id, asset, index: index)
      {operations, id}
    end

    private TRANSFORM3D = "garnet.transform3d"

    # The top-level nodes among *ids*, in document order.
    private def prefab_roots(ids : Enumerable(String)) : Array(String)
      wanted = ids.to_set
      raise Error.new("Select the nodes to make a reusable scene from") if wanted.empty?
      parents = nodes.to_h { |node| {node.id, node.parent} }
      wanted.each do |id|
        raise Error.new("Unknown entity ID #{id}", code: "unknown_entity", path: id, actual: id) unless parents.has_key?(id)
        raise Error.new("Cannot make a reusable scene from the document root", code: "invalid_value", path: id) unless parents[id]
      end
      nodes.compact_map do |node|
        next unless wanted.includes?(node.id)
        ancestor = node.parent
        covered = false
        while ancestor
          covered = true if wanted.includes?(ancestor)
          ancestor = parents[ancestor]?
        end
        node.id unless covered
      end
    end
  end
end
