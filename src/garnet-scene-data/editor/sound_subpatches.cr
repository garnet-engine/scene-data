module Garnet::Editor
  class SoundMode
    # Embed one saved definition per source GUID. The mixer can play the
    # result without access to an editor session or the source documents.
    def use_subpatch(reference : String)
      file = current || return
      return unless file.kind == "soundpatch"
      source = patch_entry(reference)
      tree = file.document.tree
      graph = PatchGraph.graph(tree)
      definitions = tree["subpatches"]?.try(&.as_h) || {} of String => JSON::Any
      operations = [] of JSON::Any
      key = definitions.find { |_, value| value["source"]? == source.guid }.try(&.first)
      unless key
        key = definition_key(source, definitions)
        operations << subpatch_update(source, key)
      end
      id = graph.unique_id(key)
      bottom = graph.nodes.max_of { |node| node.y + 120 + (graph.node_type?(node).try(&.ports.size) || 0) * 24 }
      operations << JSON.parse({op: "add_node", id: id, type: "patch:#{key}", position: [0.0, bottom]}.to_json)
      file.document.apply_json(operations, expected_revision: @patch_revision)
      @selected = id
      @fit_patch = true
      @notice = ""
      @seen = nil
    rescue error
      problem(error)
    end

    private def patch_entry(reference)
      entry = context.assets.try(&.entry?(reference))
      raise ArgumentError.new("Source patch is unavailable") unless entry && entry.kind == "soundpatch"
      raise ArgumentError.new("A patch cannot contain itself") if entry.reference == @reference
      entry
    end

    private def definition_key(source, definitions)
      stem = File.basename(source.path, ".soundpatch.json").gsub(/[^a-zA-Z0-9_-]/, "_")[0, 80].presence || "patch"
      key = stem
      index = 1
      while definitions.has_key?(key)
        index += 1
        key = "#{stem}_#{index}"
      end
      key
    end

    private def subpatch_update(source, name)
      session = context.session || raise ArgumentError.new("Open a project")
      parent = session.database.entry(@reference.to_s)
      if session.open_document?(source.reference).try(&.dirty?)
        raise ArgumentError.new("Save the source patch first")
      end
      data = JSON.parse(File.read(File.join(session.database.root, source.path)))
      Audio::SoundPatch.from_json(data)
      rebase_patch(data, Path[source.path].parent, Path[parent.path].parent, parent.guid)
      JSON.parse({op: "set_subpatch", name: name, value: {source: source.guid, patch: data}}.to_json)
    end

    # Nested clips are already relative to the outer source document.
    private def rebase_patch(data, from, to, owner) : Nil
      data["nodes"].as_h.each_value do |node|
        next unless node["type"] == "clip"
        properties = node["properties"].as_h
        path = properties["clip"].as_s
        relative = from.join(path).normalize.to_posix.to_s
        database = context.assets || raise ArgumentError.new("Open a project")
        entry = database.entry?(relative) || database.entry?(path)
        raise ArgumentError.new("Missing subpatch clip · #{path}") unless entry && entry.kind == "sound"
        properties["clip"] = JSON::Any.new(Path[entry.path].relative_to(to).to_posix.to_s)
      end
      if definitions = data["subpatches"]?
        definitions.as_h.each_value do |value|
          raise ArgumentError.new("Circular subpatch source") if value["source"]? == owner
          rebase_patch(value["patch"], from, to, owner)
        end
      end
    end

    private def refresh_subpatch
      file = current || return
      return unless file.kind == "soundpatch"
      tree = file.document.tree
      node = Audio::SoundPatch.from_json(tree).nodes.find { |item| item.id == @selected }
      key = node.try(&.definition) || raise ArgumentError.new("Select a subpatch")
      ref = tree["subpatches"][key]["source"]?.try(&.as_s) || raise ArgumentError.new("Embedded patch has no source")
      update = subpatch_update(patch_entry(ref), key)
      file.document.apply_json([update], expected_revision: @patch_revision)
      @notice = "Updated all #{key} instances"
      @seen = nil
    rescue error
      problem(error)
    end

    private def unused_subpatches(gui, patch)
      unused = patch.subpatches.keys - patch.nodes.compact_map(&.definition)
      return if unused.empty?
      section(gui, "Unused subpatches")
      unused.each do |name|
        button(gui, "Remove #{name}", "patch-forget:#{name}") do
          edit({op: "remove_subpatch", name: name})
        end
      end
    end

    private def subpatch_inspector(gui, data, node, name)
      definition = data["subpatches"][name]
      ref = definition["source"]?.try(&.as_s)
      source = ref.try { |id| context.assets.try(&.entry?(id)) }
      gui.label("Shared patch · #{name}", color: MUTED)
      if source && source.kind == "soundpatch"
        gui.row(wrap: true, gap: 4, shrink: 0) do
          button(gui, "Open source", "patch-open-source") { open_asset(source.reference) }
          button(gui, "Refresh all uses", "patch-refresh") { refresh_subpatch }
        end
      else
        gui.label("Embedded copy · No source", color: MUTED)
      end
      if overrides = data["nodes"][node.id]["properties"]?
        overrides.as_h.each_key do |pin|
          button(gui, "Reset #{pin} to source", "patch-reset:#{pin}") do
            edit({op: "reset_subpatch_input", node: node.id, name: pin})
          end
        end
      end
    end

    private def patch_attachment(data, id, edges)
      node = data["nodes"][id]
      result = JSON.parse({node: node, edges: edges}.to_json)
      type = node["type"].as_s
      result.as_h["definition"] = data["subpatches"][type[6..]] if type.starts_with?("patch:")
      result
    end
  end
end
