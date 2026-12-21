module Garnet::Editor
  # Compare authored IDs within each definition. A different parent or sibling
  # order is a layout edit, not a deleted widget and a new one.
  class UIScreenDiff
    record Change, label : String, detail : String?
    getter changes = [] of Change

    def initialize(before : JSON::Any, after : JSON::Any)
      compare_nodes("Screen", before["root"], after["root"])
      compare_fields("Screen", before, after, %w[root components component_links])
      old = before["components"]?.try(&.as_h) || {} of String => JSON::Any
      current = after["components"]?.try(&.as_h) || {} of String => JSON::Any
      (old.keys | current.keys).each do |name|
        if !old.has_key?(name)
          @changes << Change.new("Added component · #{name}", nil)
        elsif !current.has_key?(name)
          @changes << Change.new("Removed component · #{name}", nil)
        elsif old[name] != current[name]
          compare_nodes(name, old[name]["root"], current[name]["root"])
          compare_fields(name, old[name], current[name], %w[root layer_keys])
        end
      end
      compare_links(before, after)
    end

    private def compare_links(before, after)
      old = before["component_links"]?.try(&.as_h) || {} of String => JSON::Any
      current = after["component_links"]?.try(&.as_h) || {} of String => JSON::Any
      (old.keys | current.keys).each do |name|
        difference("#{name} · source", old[name]?.try(&.["source"]), current[name]?.try(&.["source"]))
      end
    end

    private def index(root)
      nodes = {} of String => JSON::Any
      parents = {} of String => JSON::Any
      UIDocument.walk(root) do |node, _|
        nodes[node["id"].as_s] = node
        node["children"]?.try(&.as_a.each { |child| parents[child["id"].as_s] = node["id"] })
      end
      {nodes, parents}
    end

    private def compare_nodes(scope, before, after)
      return if before == after
      old, old_parents = index(before)
      current, parents = index(after)
      current.each do |id, node|
        if previous = old.delete(id)
          path = "#{scope} · #{id} · "
          difference(path + "parent", old_parents[id]?, parents[id]?)
          difference(path + "child order", order(previous), order(node))
          compare_fields("#{scope} · #{id}", previous, node, %w[children])
        else
          @changes << Change.new("#{scope} · added #{id}", node["type"].as_s)
        end
      end
      old.each_key { |id| @changes << Change.new("#{scope} · removed #{id}", nil) }
    end

    private def order(node)
      node["children"]?.try { |children| JSON::Any.new(children.as_a.map(&.["id"])) }
    end

    private def compare_fields(scope, before, after, skip)
      (before.as_h.keys | after.as_h.keys).each do |field|
        difference("#{scope} · #{field}", before[field]?, after[field]?) unless skip.includes?(field)
      end
    end

    private def difference(path : String, before : JSON::Any?, after : JSON::Any?) : Nil
      return if before == after
      if before && after && before.as_h? && after.as_h?
        (before.as_h.keys | after.as_h.keys).each do |key|
          difference("#{path}.#{key}", before[key]?, after[key]?)
        end
      else
        @changes << Change.new(path, "#{display(before)} → #{display(after)}")
      end
    end

    private def display(value)
      return "—" unless value
      value.as_s? || value.to_json
    end
  end
end
