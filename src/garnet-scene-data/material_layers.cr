module Garnet::SceneData
  # These keys are part of the material ABI. Escape underscores too so
  # arbitrary UTF-8 node IDs cannot alias an already escaped identifier.
  module MaterialLayers
    ORDER    = "mgLayerOrder_"
    ENABLED  = "mgLayerEnabled_"
    LIMIT    = 8
    ASSET    = "mgLayerAsset_"
    INTERNAL = "mgLayerData_"
    SOURCES  = {"graph" => 0, "values" => 0, "color" => 1, "pbr" => 3, "full" => 5}
    MAPS     = %w[texture normal_map orm_map occlusion_map emissive_map]
    UV_KEYS  = %w[uv_set normal_uv_set orm_uv_set occlusion_uv_set emissive_uv_set]

    def self.asset_key(order : String) : String
      ASSET + order.lchop(ORDER)
    end

    # An instance stores only the reference. Derive the same private bindings
    # from the escaped layer ID for graph analysis, live builds and player bakes.
    record Slot, suffix : String, count : Int32 do
      def key
        ASSET + suffix
      end

      def field(part)
        "#{INTERNAL}#{part}_#{suffix}"
      end

      def self.for(node)
        mode = node.inputs["layer_source"]?.try(&.as_s?) || "graph"
        return if mode == "graph"
        new(MaterialLayers.order_key(node.id).lchop(ORDER), SOURCES[mode])
      end

      def bind(target, values)
        tint = values["tint"].as_a.dup
        tint << JSON::Any.new(1.0) if tint.size == 3
        target[field("tint")] = JSON::Any.new(tint)
        target[field("surface")] = JSON::Any.new(%w[metallic roughness normal_scale occlusion_strength].map { |name| values[name] })
        strength = MaterialGraphNodes.extract_float(values["emission_strength"]?)
        glow = values["emission"].as_a.first(3).map { |v| JSON::Any.new(MaterialGraphNodes.extract_float(v) * strength) }
        # UV -1 means no map. The all-zero default block uses glow.w == 0
        # for graph inputs, 1 for a solid tint and 2..5 for a base map.
        uvs = MAPS.map_with_index do |name, i|
          if texture = values[name]?.try(&.as_s?)
            raise Error.new("Layer #{key} has no slot for #{name}", code: "invalid_value", path: key) if i >= count
            target[field(name)] = JSON::Any.new(texture)
            MaterialGraphNodes.extract_float(values[UV_KEYS[i]]?).round.clamp(0.0, 3.0)
          else
            -1.0
          end
        end
        glow << JSON::Any.new(uvs.shift + 2.0)
        target[field("glow")] = JSON::Any.new(glow)
        target[field("uv")] = JSON::Any.new(uvs.map { |v| JSON::Any.new(v) })
      end
    end

    # Only fold complete layer layouts. Hand-written shader parameters
    # with similar names must remain ordinary editable fields.
    def self.slots(fields : Array(Field)) : Array(Slot)
      keys = fields.map(&.key).to_set
      fields.compact_map do |field|
        next unless field.key.starts_with?(ORDER) && keys.includes?(enabled_key(field.key))
        suffix = field.key.lchop(ORDER)
        slot = Slot.new(suffix, 0)
        next unless %w[tint surface glow uv].all? { |part| keys.includes?(slot.field(part)) }
        Slot.new(suffix, MAPS.count { |name| keys.includes?(slot.field(name)) })
      end
    end

    def self.order_key(id : String) : String
      ORDER + id.gsub(/[^a-zA-Z0-9]/) { |char| "_#{char.to_slice.hexstring}" }
    end

    def self.enabled_key(order : String) : String
      ENABLED + order.lchop(ORDER)
    end

    def self.control?(key : String) : Bool
      key.starts_with?(ORDER) || key.starts_with?(ENABLED) || key.starts_with?(ASSET)
    end
  end

  class MaterialGraphDocument
    # Retired IDs can still have dormant overrides in child materials.
    # Never allocate them for an unrelated layer, even after reopening.
    @layer_start = 1

    private def retire_layer_id(id)
      if match = /\Alayer([0-9]+)\z/.match(id)
        number = match[1].to_i? || return
        @layer_start = number + 1 if @layer_start <= number < Int32::MAX
      end
    end

    def next_layer_number : Int64
      index = @layer_start.to_i64.clamp(1_i64, nil)
      while @nodes.has_key?("layer#{index}")
        index += 1
      end
      index
    end

    # Layers are ordinary blend nodes. Only manage complete, unshared bundles
    # so hand-wired branches remain part of the base and never get detached.
    private def layer_channels(target)
      MaterialGraphNodes::LAYER_CHANNELS.keys.reject { |key| target.type == "surface_output" && key == "height" }
    end

    private def base_port(target, key)
      target.type == "surface_output" ? key : "#{key}_a"
    end

    def surface_layers(output : MaterialGraphNode) : Array(MaterialGraphNode)
      stack = [] of MaterialGraphNode
      target = output
      loop do
        ports = layer_channels(target)
        incoming = @edges.select { |edge| edge.to_node == target.id }
        source = incoming.find { |edge| edge.to_port == base_port(target, "base_color") }
        break unless source && (layer = @nodes[source.from_node]?) && layer.type == "layer_blend"
        break if stack.includes?(layer) || @edges.count { |edge| edge.from_node == layer.id } != ports.size
        connected = ports.all? do |key|
          incoming.includes?(MaterialGraphEdge.new(layer.id, key, target.id, base_port(target, key)))
        end
        break unless connected
        break if @parameters.any? { |param| param.node == target.id && ports.any? { |key| param.port == base_port(target, key) } }
        stack << layer
        target = layer
      end
      stack
    end

    private def edit_surface_stack(op, obj)
      output = @nodes.values.find { |node| node.type == "surface_output" } || raise Error.new("Layers require a surface output")
      id = AnimationFields.string(obj, "id")
      current = surface_layers(output)
      stack = current.dup
      case op
      when "add_layer"
        raise Error.new("Duplicate layer ID", path: "id") if @nodes.has_key?(id) || id.blank?
        inputs = @node_registry.node("layer_blend").defaults.clone
        inputs["mask"] = JSON::Any.new(0.0)
        layer = MaterialGraphNode.new(id, "layer_blend", output.x, output.y, obj["title"]?.try(&.as_s?), inputs)
        @nodes[id] = layer
        output.x += 310
        stack.unshift(layer)
      when "move_layer"
        move_layer(stack, id, AnimationFields.string(obj, "direction"))
      when "remove_layer"
        raise Error.new("Unknown or disconnected layer", path: "id") unless stack.reject! { |layer| layer.id == id }.size < current.size
      end

      # Transfer the original surface's inputs and bindings only when its
      # receiving node changes. Keep all B inputs and masks with their layer.
      ids = current.map(&.id)
      @edges.reject! { |edge| ids.includes?(edge.from_node) }
      transfer_base(current.last? || output, stack.last? || output)
      op_remove_node(obj) if op == "remove_layer"
      target = output
      stack.each do |source|
        layer_channels(target).each do |key|
          @edges << MaterialGraphEdge.new(source.id, key, target.id, base_port(target, key))
        end
        target = source
      end
    end

    private def move_layer(stack, id, direction)
      index = stack.index { |layer| layer.id == id } || raise Error.new("Unknown or disconnected layer", path: "id")
      raise Error.new("Expected up or down", path: "direction") unless direction.in?("up", "down")
      other = index + (direction == "up" ? -1 : 1)
      raise Error.new("Layer is already at the edge", path: "direction") unless other.in?(0...stack.size)
      stack[index].x, stack[other].x = stack[other].x, stack[index].x
      stack[index].y, stack[other].y = stack[other].y, stack[index].y
      stack.swap(index, other)
    end

    private def transfer_base(source, target)
      return if source == target
      layer_channels(source).each do |key|
        next if key == "height" && target.type == "surface_output"
        old_port = base_port(source, key)
        new_port = base_port(target, key)
        default = @node_registry.node(source.type).defaults[old_port]?
        target.set_input(new_port, source.inputs[old_port]? || default)
        source.set_input(old_port, default)
        @edges.map! do |edge|
          if edge.to_node == source.id && edge.to_port == old_port
            MaterialGraphEdge.new(edge.from_node, edge.from_port, target.id, new_port)
          else
            edge
          end
        end
        @parameters.map! do |param|
          param.node == source.id && param.port == old_port ? param.retarget(target.id, new_port) : param
        end
      end
    end
  end
end
