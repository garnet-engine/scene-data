module Garnet::SceneData::MaterialGraphCompiler
  # Inline function bodies into a private graph before type checking and
  # scheduling. The authoring document and its undo history stay untouched.
  class Expansion
    def initialize(@functions : Hash(String, MaterialFunctionDocument))
    end

    def expand(source : MaterialGraphDocument) : MaterialGraphDocument
      return source unless source.nodes.values.any?(&.type.==("function_call"))
      graph = MaterialGraphDocument.new(source.tree, source.node_registry)
      bind_arguments(graph)
      graph.nodes.values.each do |node|
        inline(graph, node, [] of String) if node.type == "function_call"
      end
      graph
    end

    # Give each exposed argument one source in the compiler's private graph.
    # Inlining can then fan it out, pass it through nested calls, or drive an
    # output directly without baking the instance value into a literal.
    private def bind_arguments(graph)
      graph.parameters.each_with_index do |param, index|
        call = graph.nodes[param.node]?
        next unless call && call.type == "function_call"
        type = param.data_type
        node_type = type == "Texture2D" ? "texture_param" : type.downcase
        unless type.in?("Float", "Vec2", "Vec3", "Vec4", "Bool", "Color", "Texture2D")
          raise Error.new("Unsupported argument type #{type} for #{param.name}", path: call.id)
        end
        id = "mg_parameter_#{index}"
        while graph.nodes.has_key?(id)
          id += "_"
        end
        field = type == "Texture2D" ? "texture" : "value"
        output = type == "Color" ? "rgba" : field
        graph.nodes[id] = MaterialGraphNode.new(id, node_type, inputs: {field => param.default})
        graph.parameters[index] = param.retarget(id, field)
        next if graph.edges.any? { |edge| edge.to_node == call.id && edge.to_port == param.port }
        graph.edges << MaterialGraphEdge.new(id, output, call.id, param.port)
      end
    end

    private def inline(graph, call, stack : Array(String)) : Nil
      path = call.inputs["function"]?.try(&.as_s?) || ""
      raise Error.new("Recursive or deeply nested function #{path}", path: call.id) if stack.includes?(path) || stack.size >= 32
      fn = @functions[path]? || raise Error.new("Missing material function #{path}", path: call.id)
      raise Error.new("Expanded material exceeds 4096 nodes", path: call.id) if graph.nodes.size + fn.nodes.size > 4096
      inputs = graph.edges.select(&.to_node.==(call.id)).to_h { |edge| {edge.to_port, {edge.from_node, edge.from_port}} }
      check_arguments(fn, call, inputs)
      outputs = graph.edges.select(&.from_node.==(call.id))
      graph.edges.reject!(&.touches?(call.id))
      graph.nodes.delete(call.id)
      remap = {} of String => String
      fn.nodes.each_value do |child|
        next if child.type.in?("function_input", "function_output")
        id = "#{call.id}__#{child.id}"
        raise Error.new("Duplicate expanded id #{id}", path: call.id) if graph.nodes.has_key?(id)
        graph.nodes[id] = MaterialGraphNode.new(id, child.type, inputs: child.inputs)
        remap[child.id] = id
      end
      wire(graph, fn, call, remap, inputs, outputs)
      remap.each_value do |id|
        child = graph.nodes[id]
        inline(graph, child, stack + [path]) if child.type == "function_call"
      end
    end

    private def check_arguments(fn, call, inputs)
      names = Set(String).new
      fn.inputs.each_with_index do |port, index|
        key = "in_#{index}"
        names << key
        next if inputs.has_key?(key)
        if value = call.inputs[key]?
          port.check_value(value)
        end
      end
      (inputs.keys + call.inputs.keys).each do |key|
        next if names.includes?(key) || !key.starts_with?("in_")
        raise Error.new("Unknown input #{key} on #{fn.name}", path: call.id)
      end
    rescue error : Error
      raise Error.new(error.message || "Invalid function input", path: call.id)
    end

    private def wire(graph, fn, call, remap, inputs, outputs)
      wired = Set(String).new
      fn.edges.each do |edge|
        from = fn.nodes[edge.from_node]
        to = fn.nodes[edge.to_node]
        value = if from.type == "function_input"
                  index = port_index(fn.inputs, from)
                  name = "in_#{index}"
                  inputs[name]? || call.inputs[name]? || fn.inputs[index].default
                else
                  {remap[from.id], edge.from_port}
                end
        if to.type == "function_output"
          name = "out_#{port_index(fn.outputs, to)}"
          wired << name
          outputs.each do |target|
            connect(graph, value, target.to_node, target.to_port) if target.from_port == name
          end
        else
          connect(graph, value, remap[to.id], edge.to_port)
        end
      end
      if missing = outputs.find { |edge| !wired.includes?(edge.from_port) }
        raise Error.new("Unconnected function output #{missing.from_port}", path: call.id)
      end
    end

    private def port_index(ports, node)
      name = node.inputs["name"]?.try(&.as_s?) || node.id
      ports.index(&.name.==(name)) || raise Error.new("Unknown function port #{name}", path: node.id)
    end

    private def connect(graph, value, node, port)
      if value.is_a?(JSON::Any)
        graph.nodes[node].inputs[port] = value
      else
        graph.edges << MaterialGraphEdge.new(value[0], value[1], node, port)
      end
    end
  end
end
