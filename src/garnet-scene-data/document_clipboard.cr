require "./document"

module Garnet::SceneData
  class Document
    # Copies the subtrees rooted at *ids* as a clipboard payload (see
    # `Draft#copy_nodes`).
    def copy_nodes(ids : Enumerable(String)) : JSON::Any
      @draft.copy_nodes(ids)
    end

    # The operations that paste *clipboard* under *parent* (see
    # `Draft#paste_operations`).
    def paste_operations(parent : String, clipboard : JSON::Any, index : Int32? = nil) : Array(Operation)
      @draft.paste_operations(parent, clipboard, index)
    end

    # Pastes *clipboard* under *parent* as one undoable edit and returns
    # the IDs of the pasted subtrees' roots, in order.
    def paste(parent : String, clipboard : JSON::Any, index : Int32? = nil, *,
              expected_revision : UInt64 = revision) : Array(String)
      operations = paste_operations(parent, clipboard, index)
      edit(record_undo: true, expected_revision: expected_revision) do |draft|
        operations.each { |operation| draft.apply(operation) }
      end
      operations.map { |operation| @draft.pasted_id(parent, operation) }
    end
  end

  class Draft
    # Copies the subtrees rooted at *ids* as a clipboard payload: a JSON
    # object `{"version": 1, "nodes": [...]}` holding each subtree as
    # authored (or, for a node of a placed scene, as it resolves). A node
    # under another copied node is copied with it, not again, and the
    # subtrees keep document order. References between copied nodes are
    # kept; `#paste` gives them new IDs.
    #
    # The payload is plain JSON, so the editor, `garnet scene apply` and
    # agents can carry it between documents.
    def copy_nodes(ids : Enumerable(String)) : JSON::Any
      wanted = ids.to_set
      raise Error.new("Select at least one node to copy") if wanted.empty?
      root_id = nodes.first.id
      if wanted.includes?(root_id)
        raise Error.new("Cannot copy the document root", code: "invalid_value", path: root_id)
      end
      parents = nodes.to_h { |node| {node.id, node.parent} }
      wanted.each do |id|
        raise Error.new("Unknown entity ID #{id}", code: "unknown_entity", path: id, actual: id) unless parents.has_key?(id)
      end
      tops = nodes.compact_map do |node|
        next unless wanted.includes?(node.id)
        ancestor = node.parent
        covered = false
        while ancestor
          covered = true if wanted.includes?(ancestor)
          ancestor = parents[ancestor]?
        end
        node.id unless covered
      end
      copies = tops.map do |id|
        # An authored node copies as authored (a placement as a placement,
        # overrides and all); a node of a placed scene as it resolves.
        source = authored[id]?.try(&.data) || resolved(id)
        JSON::Any.new(source.clone)
      end
      JSON::Any.new({"version" => JSON::Any.new(1_i64), "nodes" => JSON::Any.new(copies)})
    end

    # The operations that paste *clipboard* (from `#copy_nodes`) under
    # *parent*, at *index* among its children (the end when nil): each
    # node gets an ID not used in this document, based on its old one,
    # and references between pasted nodes follow. Applying them is one
    # undoable edit; `#paste` does that.
    def paste_operations(parent : String, clipboard : JSON::Any, index : Int32? = nil) : Array(Operation)
      payload = clipboard.as_h? || raise Error.new("A clipboard is a JSON object", code: "invalid_json")
      entries = payload["nodes"]?.try(&.as_a?) || raise Error.new("A clipboard has a nodes list", code: "invalid_json", path: "nodes")
      used = nodes.map(&.id).to_set
      authored.each_key { |id| used << id }
      entries.map_with_index do |entry, offset|
        copy = entry.as_h?.try(&.clone) || raise Error.new("A clipboard node is a JSON object", code: "invalid_json", path: "nodes.#{offset}")
        subtree = [copy]
        cursor = 0
        while cursor < subtree.size
          list(subtree[cursor], "children").each { |child| subtree << child.as_h }
          cursor += 1
        end
        mapping = {} of String => String
        subtree.each do |node|
          old = node["id"]?.try(&.as_s?) || raise Error.new("A clipboard node has no id", code: "invalid_json", path: "nodes.#{offset}")
          mapping[old] = fresh_paste_id(old, used)
        end
        subtree.each { |node| @registry.remap_duplicate(node, mapping) }
        Operation.insert_node(parent, JSON::Any.new(copy), index.try(&.+(offset)))
      end
    end

    # The ID a pasted root has in the document: qualified when *parent*
    # is inside a placed scene.
    protected def pasted_id(parent : String, operation : Operation) : String
      local = operation.value.try(&.["id"]?).try(&.as_s?) || raise Error.new("A pasted node has no id")
      if (origin = override_origin(parent)) && !authored.has_key?(local)
        "#{origin[0]}/#{local}"
      else
        local
      end
    end

    # *base*, or *base* with the lowest free `-2`, `-3`… suffix, without
    # a trailing copy number already on it.
    private def fresh_paste_id(base : String, used : Set(String)) : String
      stem = base.split('/').last
      stem = stem.sub(/-\d+\z/, "") unless stem.matches?(/\A\d+\z/)
      stem = "node" if stem.empty?
      candidate = used.includes?(stem) ? nil : stem
      counter = 2
      until candidate
        attempt = "#{stem}-#{counter}"
        candidate = attempt unless used.includes?(attempt)
        counter += 1
      end
      used << candidate
      candidate
    end
  end
end
