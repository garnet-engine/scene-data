require "garnet-graphics"
require "./material_graph"
require "./material_preview_textures"

module Garnet::SceneData
  # Per-node 2D CPU preview renderer and graph-to-material preview evaluator.
  # Evaluates any node's subgraph over a 2D UV grid (`DEFAULT_SIZE = 32`) so
  # `UIGraph::GraphEditor#node_preview` displays live per-node thumbnails.
  module MaterialGraphPreview
    alias G = Garnet::Graphics
    DEFAULT_SIZE = 32

    private alias Sample = StaticArray(Float64, 4)

    alias Functions = Hash(String, MaterialFunctionDocument)

    # Resolve function inputs from the caller, or their declared defaults
    # when previewing the standalone function.
    def self.render_node(doc : MaterialGraphDocument | MaterialFunctionDocument, node_id : String, *,
                         size : Int32 = DEFAULT_SIZE, port : String? = nil, time : Float64 = 0.0,
                         functions : Functions = Functions.new, channel : Int32? = nil,
                         textures : TextureCache? = nil) : G::Image
      raise ArgumentError.new("Invalid channel") if channel && !channel.in?(0..3)
      render_with(Evaluator.new(doc, time, functions, textures), node_id, size, port, channel)
    end

    # Builds a `Graphics::Drawing` suitable for `UIGraph::GraphEditor#node_preview`.
    def self.node_drawing(image : G::Image, width : Float32 = 148_f32, height : Float32 = 52_f32) : G::Drawing
      texture = G::Texture.new(image)
      G::Drawing.record { |canvas| canvas.draw_image(G::TextureRegion.new(texture), width, height) }
    end

    # Evaluates the domain output node of *doc* at the center UV `(0.5, 0.5)` to
    # produce a representative `Graphics::Material3D` for live 3D previews.
    def self.preview_material(doc : MaterialGraphDocument, *, time : Float64 = 0.0, functions : Functions = Functions.new,
                              textures : TextureCache? = nil) : G::Material3D
      return G::Material3D.new unless doc.nodes.each_value.any?(&.type.ends_with?("_output"))
      texel = Surface.new(doc, :lit, time: time, functions: functions, textures: textures).sample(0.5, 0.5)
      if texel.ao < 1_f32
        value = (texel.ao * 255).round.to_u8
        image = G::Image.new(1, 1, Bytes[value, value, value, 255], color_space: G::ColorSpace::Linear)
        occlusion = G::MaterialMap3D.new(G::Texture.new(image))
      end
      phys = G::PhysicalMaterial3D.new(texel.metallic, texel.roughness, texel.emission, occlusion_map: occlusion)
      mesh_defaults(doc, texel.color, phys)
    end

    private def self.render_with(evaluator : Evaluator, node_id : String, size : Int32, port : String?, channel : Int32?) : G::Image
      pixels = Bytes.new(size * size * 4)
      steps = evaluator.plan(node_id, port)
      inv = 1.0 / size
      size.times do |y|
        v = (y + 0.5) * inv
        size.times do |x|
          u = (x + 0.5) * inv
          steps.each(&.call(u, v))
          s = evaluator.result(node_id, port)
          s = Sample.new(s[channel]) if channel
          off = (y * size + x) * 4
          pixels[off] = to_u8(s[0])
          pixels[off + 1] = to_u8(s[1])
          pixels[off + 2] = to_u8(s[2])
          pixels[off + 3] = 255_u8
        end
      end
      G::Image.new(size, size, pixels)
    end

    private def self.to_u8(v : Float64) : UInt8
      clamped = v.finite? ? v.clamp(0.0, 1.0) : 0.0
      (Garnet::Color.linear_to_srgb(clamped.to_f32) * 255.0).round.clamp(0.0, 255.0).to_u8
    end

    # Render state for a graph that has no material instance of its own.
    # The evaluated surface supplies color, opacity and physical channels.
    def self.mesh_defaults(doc : MaterialGraphDocument, tint = Garnet::Color::WHITE, physical : G::PhysicalMaterial3D? = nil) : G::Material3D
      settings = doc.settings
      G::Material3D.new(tint, physical: physical, alpha: MaterialAssets::ALPHA[settings.blend]? || G::Alpha3D::Opaque,
        unlit: settings.render_defaults.unlit, double_sided: settings.double_sided?, casts_shadow: settings.casts_shadow?)
    end

    # A single render owns its evaluation slots. The plan visits shared
    # inputs once per fragment, including inputs to nested functions.
    class Surface
      alias V3 = Garnet::Math::Vec3
      record Pixel, color : Garnet::Color, metallic : Float32, roughness : Float32,
        emission : Garnet::Color, ao : Float32, normal : V3?

      @solid : Pixel?
      @volume : Bool
      @grid : Array(Pixel?)?
      @edge = 0
      @steps : Array(Proc(Float64, Float64, Nil))
      @color : Proc(Sample)
      @alpha : Proc(Sample)
      @roughness : Proc(Sample)
      @metallic : Proc(Sample)
      @emission : Proc(Sample)
      @ao : Proc(Sample)?
      @normal : Proc(Sample)?

      def initialize(doc : MaterialGraphDocument, view : Symbol, *, time : Float64 = 0.0,
                     functions : Functions = Functions.new, textures : TextureCache? = nil,
                     values : Hash(String, JSON::Any)? = nil)
        doc = instance_graph(doc, values) if values
        output = doc.nodes.values.find(&.type.ends_with?("_output")) || raise Error.new("Missing material output")
        evaluator = Evaluator.new(doc, time, functions, textures)
        evaluator.layer_inputs(values) if doc.settings.instance_layers?
        color = output.type.in?("unlit_output", "post_output", "sprite_output") ? "color" : "base_color"
        @volume = output.type == "volume_output"
        alpha = @volume ? "density" : (output.type == "decal_output" ? "opacity" : "alpha")
        @steps = evaluator.plan_inputs(output, ports(view, color, alpha))
        @color = evaluator.reader(output, color)
        @alpha = output.type == "terrain_layer_output" ? -> { Sample.new(1.0) } : evaluator.reader(output, alpha)
        @roughness = evaluator.reader(output, "roughness")
        @metallic = evaluator.reader(output, "metallic")
        @emission = evaluator.reader(output, "emission")
        @ao = evaluator.reader(output, "ao") if output.type.in?("surface_output", "terrain_layer_output")
        @normal = evaluator.reader(output, "normal") if view.in?(:lit, :normals) && authored_normal?(doc, output)
        @solid = evaluate if @steps.empty?
      end

      private def ports(view, color, alpha)
        case view
        when :lit                             then [color, alpha, "normal", "metallic", "roughness", "ao", "emission"]
        when :albedo                          then [alpha, color]
        when :normals                         then [alpha, "normal"]
        when :occlusion                       then [alpha, "ao"]
        when :roughness, :metallic, :emission then [alpha, view.to_s]
        else                                       [alpha]
        end
      end

      private def authored_normal?(doc, output)
        return true if doc.edges.any? { |edge| edge.to_node == output.id && edge.to_port == "normal" }
        return true if doc.parameters.any? { |param| param.node == output.id && param.port == "normal" }
        default = [0.0, 0.0, 1.0]
        MaterialGraphNodes.extract_floats(output.inputs["normal"]?, 3, default) != default
      end

      # The shader ABI indexes parameters by immutable binding, even when
      # the designer has renamed the control. Never edit the open graph.
      private def instance_graph(doc, values)
        return doc if values.empty?
        ops = doc.parameters.compact_map do |param|
          next unless value = values[param.binding]?
          next if value == param.default
          JSON.parse({op: "set_input", node: param.node, port: param.port, value: value}.to_json)
        end
        return doc if ops.empty? && !doc.settings.instance_layers?
        graph = MaterialGraphDocument.new(doc.tree, doc.node_registry)
        graph.apply_json(ops) unless ops.empty?
        apply_layer_controls(graph, values) if graph.settings.instance_layers?
        graph
      end

      private def apply_layer_controls(graph, values)
        output = graph.nodes.values.find(&.type.==("surface_output")) || return
        stack = graph.surface_layers(output).reverse!
        return if stack.empty?
        ops = [] of JSON::Any
        ids = stack.map(&.id)
        ordered = ids.map_with_index do |id, index|
          order = MaterialLayers.order_key(id)
          rank = MaterialGraphNodes.extract_float(values[order]?, index.to_f64)
          {rank, index, id}
        end.sort!
        # Replay the ordinary layer operations on the private document.
        # Equal ranks preserve the original bottom-to-top graph order.
        target = 0
        ordered.each do |_, _, id|
          key = MaterialLayers.enabled_key(MaterialLayers.order_key(id))
          if values[key]?.try(&.as_bool?) == false
            ops << JSON.parse({op: "remove_layer", id: id}.to_json)
            ids.delete(id)
          else
            index = ids.index!(id)
            (index - target).times { ops << JSON.parse({op: "move_layer", id: id, direction: "down"}.to_json) }
            ids.insert(target, ids.delete_at(index))
            target += 1
          end
        end
        graph.apply_json(ops) unless ops.empty?
      end

      private def channel(value)
        value.finite? ? value.clamp(0.0, 1.0).to_f32 : 0_f32
      end

      private def rgb(value, alpha = 1_f32)
        Garnet::Color.new(channel(value[0]), channel(value[1]), channel(value[2]), alpha)
      end

      # Limit repeated graph execution on large previews. Keep the geometry
      # and depth buffer at full resolution. Mesh UVs outside the unit square
      # stay unquantized so that procedural graphs can see the tile index.
      def prepare(size : Int32) : Nil
        return if @solid
        @edge = ::Math.sqrt(262144.0 / @steps.size.clamp(1, nil)).to_i.clamp(16, TextureCache::MAX_EDGE)
        @grid = size > @edge ? Array(Pixel?).new(@edge * @edge, nil) : nil
      end

      def sample(u, v) : Pixel
        if solid = @solid
          return solid
        end
        if (grid = @grid) && 0 <= u < 1 && 0 <= v < 1
          x = (u * @edge).to_i
          y = (v * @edge).to_i
          return grid[y * @edge + x] ||= evaluate_at((x + 0.5) / @edge, (y + 0.5) / @edge)
        end
        evaluate_at(u.to_f64, v.to_f64)
      end

      private def evaluate_at(u, v)
        @steps.each(&.call(u, v))
        evaluate
      end

      private def evaluate
        # The software swatch represents a unit path through the center slice.
        alpha = @alpha.call[0]
        alpha = 1.0 - ::Math.exp(-alpha.clamp(0.0, nil)) if @volume
        color = rgb(@color.call, channel(alpha))
        normal = @normal.try do |read|
          xyz = read.call
          V3.new(xyz[0].to_f32, xyz[1].to_f32, xyz[2].to_f32).normalized?
        end
        em = @emission.call
        emission = Garnet::Color.new(em[0].clamp(0.0, 8.0).to_f32, em[1].clamp(0.0, 8.0).to_f32, em[2].clamp(0.0, 8.0).to_f32)
        Pixel.new(color, channel(@metallic.call[0]), channel(@roughness.call[0]), emission,
          @ao.try { |read| channel(read.call[0]) } || 1_f32, normal)
      end
    end

    # CPU subgraph evaluator at a single `(u, v)` coordinate.
    private class Evaluator
      # Each call site has a separate evaluator. A shared output is computed
      # once per pixel even when it fans out into several function instances.
      record Step, owner : Evaluator, id : String, port : String?

      private class Slot
        property value : Sample
        getter? uniform : Bool

        def initialize(@value, @uniform)
        end
      end

      private record Wire, from_node : String, from_port : String, cast : Symbol
      @incoming = {} of String => Hash(String, Wire)
      @ramps = {} of String => MaterialColorRamp
      @swizzles = {} of String => StaticArray(Int32, 4)

      @nodes : Hash(String, MaterialGraphNode)
      @registry : MaterialGraphNodes::Registry
      @samples = {} of Tuple(String, String?) => Slot
      @constants = {} of Tuple(String, String) => Sample
      @texture_defaults = {} of Tuple(String, String) => JSON::Any
      @node_textures = {} of String => TextureSample?
      @calls = {} of String => Evaluator
      @inputs = {} of String => Tuple(String, JSON::Any)
      getter quality : String?
      getter outputs = {} of String => String

      def initialize(doc : MaterialGraphDocument | MaterialFunctionDocument, @time : Float64, @functions : Functions, @textures : TextureCache?,
                     @caller : Evaluator? = nil, @call : MaterialGraphNode? = nil)
        @quality = doc.is_a?(MaterialGraphDocument) ? doc.settings.quality : @caller.try(&.quality)
        @nodes = doc.nodes
        @registry = doc.node_registry
        doc.edges.each do |edge|
          wires = @incoming[edge.to_node] ||= {} of String => Wire
          wires[edge.to_port] = Wire.new(edge.from_node, edge.from_port, wire_cast(edge))
        end
        if doc.is_a?(MaterialGraphDocument)
          doc.parameters.each do |param|
            @texture_defaults[{param.node, param.port}] = param.default if param.data_type == "Texture2D"
          end
        else
          doc.nodes.each_value do |node|
            name = node.inputs["name"]?.try(&.as_s?) || node.id
            case node.type
            when "function_input"
              if index = doc.inputs.index(&.name.==(name))
                @inputs[node.id] = {"in_#{index}", doc.inputs[index].default}
              end
            when "function_output"
              if index = doc.outputs.index(&.name.==(name))
                @outputs["out_#{index}"] = node.id
              end
            end
          end
        end
      end

      private record LayerInput, tint : Sample, surface : Sample, glow : Sample, maps : Array(TextureSample?)
      @layer_assets = {} of String => LayerInput

      def layer_inputs(values)
        return unless values
        @nodes.each_value do |node|
          next unless node.type == "layer_blend"
          slot = MaterialLayers::Slot.for(node) || next
          next unless values[slot.key]?.try(&.as_s?)
          maps = MaterialLayers::MAPS.map do |name|
            if asset = values[slot.field(name)]?.try(&.as_s?)
              @textures.try(&.fetch(asset, normal: name == "normal_map", data: name.in?("orm_map", "occlusion_map")))
            end
          end
          @layer_assets[node.id] = LayerInput.new(json_to_sample(values[slot.field("tint")]),
            json_to_sample(values[slot.field("surface")]), json_to_sample(values[slot.field("glow")]), maps)
        end
      end

      def plan_inputs(node, ports)
        roots = ports.compact_map { |port| input_step(node.id, port) }
        schedule(roots.to_a)
      end

      # Constant ports include defaults and exposed parameters. Resolve
      # their JSON once when building the plan, outside the raster loop.
      def reader(node, port)
        if wire_for(node.id, port)
          -> { eval_input(node, port) }
        else
          value = eval_input(node, port)
          -> { value }
        end
      end

      def plan(id, port)
        schedule([Step.new(self, id, port)])
      end

      # Bind arithmetic inputs to slots once. Each pixel updates the same
      # slots in dependency order without resolving names or parsing JSON.
      protected def bind(id, port) : Proc(Float64, Float64, Nil)?
        node = @nodes[id]? || return
        scalar = scalar_math(node)
        uniform = (scalar || uniform_operation?(node, port)) && uniform_inputs?(id, port)
        slot = @samples[{id, port}] = Slot.new(vec(0.0), uniform)
        if uniform
          # Preview time is fixed for this image.
          slot.value = scalar ? vec(scalar.call) : sample_node(node, port, 0.5, 0.5)
          return
        end
        if scalar
          ->(_u : Float64, _v : Float64) { slot.value = vec(scalar.call); nil }
        else
          ->(u : Float64, v : Float64) { slot.value = sample_node(node, port, u, v); nil }
        end
      end

      private def uniform_operation?(node, port)
        return port != "uv" if node.type == "particle_info"
        node.type.in?("float", "vec2", "vec3", "vec4", "bool", "color", "time",
          "function_input", "function_output", "function_call", "static_switch", "quality_branch", "vertex_interpolator")
      end

      private def uniform_inputs?(id, port)
        dependencies(id, port) { |source| return false unless source.owner.uniform?(source.id, source.port) }
        true
      end

      protected def uniform?(id, port)
        @samples[{id, port}]?.try(&.uniform?)
      end

      # Walk only requested outputs. Postorder keeps the evaluation stack
      # flat for long chains and follows function inputs back to their caller.
      private def schedule(roots)
        steps = [] of Proc(Float64, Float64, Nil)
        seen = Set(Step).new
        active = Set(Step).new
        pending = roots.map { |root| {root, false} }
        while item = pending.pop?
          step, expanded = item
          if expanded
            active.delete(step)
            step.owner.bind(step.id, step.port).try { |op| steps << op }
          elsif active.includes?(step)
            # An invalid document loaded from disk can bypass connect checks.
            return steps.clear
          elsif seen.add?(step)
            active << step
            pending << {step, true}
            step.owner.dependencies(step.id, step.port) { |source| pending << {source, false} }
          end
        end
        steps
      end

      protected def input_step(id, port) : Step?
        if wire = wire_for(id, port)
          Step.new(self, wire.from_node, wire.from_port)
        end
      end

      protected def dependencies(id, port, & : Step ->) : Nil
        node = @nodes[id]? || return
        case node.type
        when "function_call"
          child = resolve_call(node) || return
          output = child.outputs[port || "out_0"]? || return
          yield Step.new(child, output, nil)
        when "function_output"
          input_step(id, "value").try { |source| yield source }
        when "function_input"
          bound_input(id).try { |source| yield source }
        else
          edges = @incoming[id]? || return
          edges.each do |input, edge|
            next unless reads_input?(node, port, input)
            yield Step.new(self, edge.from_node, edge.from_port)
          end
        end
      end

      # Keep unused layer channels and inactive quality branches out of
      # the plan. Textures flow through texture_source as resources.
      private def reads_input?(node, port, input)
        return false if input == "texture"
        if branch = node.branch_port(@quality)
          return input == branch
        end
        if node.type == "layer_blend"
          key = port || "base_color"
          return input.in?("mask", "height_a", "height_b", "height_strength", "#{key}_a", "#{key}_b")
        end
        return input != "alpha" if node.type == "sprite_output"
        return input == output_input(node) if node.type.ends_with?("_output")
        true
      end

      private def bound_input(id)
        binding = @inputs[id]? || return
        call = @call || return
        @caller.try &.input_step(call.id, binding[0])
      end

      def result(id, port) : Sample
        @samples[{id, port}]?.try(&.value) || vec(0.0)
      end

      private def sample_node(node, port, u, v) : Sample
        eval_const(node, port, u, v) ||
          eval_interp(node) ||
          eval_vector(node, port) ||
          eval_uv_scene(node, port, u, v) ||
          eval_noise_blend(node, port, u, v) ||
          eval_output(node)
      end

      # Resolve conversions once per wire. A Float copied to a Vec4
      # fills W, while a Float copied to a Color gets opaque alpha.
      private def wire_cast(edge) : Symbol
        src = @nodes[edge.from_node]? || return :none
        dst = @nodes[edge.to_node]? || return :none
        from = @registry.node?(src.type).try(&.output?(edge.from_port)).try(&.data_type)
        to = @registry.node?(dst.type).try(&.input?(edge.to_port)).try(&.data_type)
        return :none if from == to || {from, to}.includes?("any")
        return :bool if to == "Bool"
        return :scalar if to == "Float"
        return :splat if from == "Float" && to == "Vec4"
        return :scalar if from == "Float"
        return :xy if {from, to}.includes?("Vec2")
        return :xyz if {from, to}.includes?("Vec3")
        :none
      end

      def eval_input(node : MaterialGraphNode, port : String, fallback : JSON::Any? = nil) : Sample
        if edge = wire_for(node.id, port)
          s = result(edge.from_node, edge.from_port)
          return case edge.cast
          when :bool   then vec(s[0] > 0.5 ? 1.0 : 0.0)
          when :scalar then vec(s[0])
          when :splat  then Sample.new(s[0])
          when :xy     then Sample[s[0], s[1], 0.0, 1.0]
          when :xyz    then Sample[s[0], s[1], s[2], 1.0]
          else              s
          end
        end
        @constants[{node.id, port}] ||= begin
          spec = @registry.node?(node.type)
          raw = node.inputs[port]? || fallback || spec.try(&.defaults[port]?)
          !raw && spec.try(&.input?(port)).try(&.data_type) == "Color" ? Sample.new(1.0) : json_to_sample(raw)
        end
      end

      private def eval_const(node : MaterialGraphNode, port : String?, u : Float64, v : Float64) : Sample?
        if branch = node.branch_port(@quality)
          return eval_input(node, branch)
        end
        case node.type
        when "float", "vec2", "vec3", "vec4", "bool" then json_to_sample(node.inputs["value"]?)
        when "color"
          sample = json_to_sample(node.inputs["value"]?, [1.0, 1.0, 1.0, 1.0])
          port == "a" ? vec(sample[3]) : sample
        when "texture_param" then texture_for(node).try(&.sample(u, v)) || checker_sample(u, v, 4.0, 4.0)
        else                      eval_fn_node(node, port)
        end
      end

      private def eval_fn_node(node, port) : Sample?
        case node.type
        when "function_input"
          binding = @inputs[node.id]? || return json_to_sample(node.inputs["default"]?)
          if (caller = @caller) && (call = @call)
            return caller.eval_input(call, binding[0], binding[1])
          end
          json_to_sample(binding[1])
        when "vertex_interpolator"
          eval_input(node, "in")
        when "function_output"
          eval_input(node, "value")
        when "function_call"
          child = resolve_call(node) || return vec(0.0)
          output = child.outputs[port || "out_0"]? || return vec(0.0)
          child.result(output, nil)
        end
      end

      private def resolve_call(node) : Evaluator?
        if child = @calls[node.id]?
          return child
        end
        fn = @functions[node.inputs["function"]?.try(&.as_s?) || ""]? || return
        return if visiting?(fn)
        @calls[node.id] = Evaluator.new(fn, @time, @functions, @textures, self, node)
      end

      protected getter caller : Evaluator?, call : MaterialGraphNode?, nodes, inputs

      protected def visiting?(fn : MaterialFunctionDocument) : Bool
        current = self
        loop do
          return true if current.nodes.same?(fn.nodes)
          current = current.caller || return false
        end
      end

      private def scalar_math(node : MaterialGraphNode) : Proc(Float64)?
        eval_binary_math(node) ||
          eval_unary_math_a(node) ||
          eval_unary_math_b(node)
      end

      private def eval_binary_math(node : MaterialGraphNode) : Proc(Float64)?
        case node.type
        when "add" then binary(node, "a", "b") { |lhs, rhs| lhs + rhs }
        when "sub" then binary(node, "a", "b") { |lhs, rhs| lhs - rhs }
        when "mul" then binary(node, "a", "b") { |lhs, rhs| lhs * rhs }
        when "div" then binary(node, "a", "b") { |lhs, rhs| lhs / {rhs, 1e-6}.max }
        when "pow" then binary(node, "base", "exp") { |lhs, rhs| {lhs, 0.0}.max ** rhs }
        else            eval_binary_math_ext(node)
        end
      end

      private def eval_binary_math_ext(node : MaterialGraphNode) : Proc(Float64)?
        case node.type
        when "min"   then binary(node, "a", "b") { |lhs, rhs| {lhs, rhs}.min }
        when "max"   then binary(node, "a", "b") { |lhs, rhs| {lhs, rhs}.max }
        when "mod"   then binary(node, "a", "b") { |lhs, rhs| lhs.remainder({rhs, 1e-6}.max) }
        when "atan2" then binary(node, "y", "x") { |y, x| ::Math.atan2(y, x) }
        end
      end

      private def eval_unary_math_a(node : MaterialGraphNode) : Proc(Float64)?
        case node.type
        when "sqrt"  then unary(node, "x") { |val| ::Math.sqrt({val, 0.0}.max) }
        when "abs"   then unary(node, "x", &.abs)
        when "neg"   then unary(node, "x") { |val| -val }
        when "floor" then unary(node, "x", &.floor)
        when "ceil"  then unary(node, "x", &.ceil)
        when "fract" then unary(node, "x") { |val| val - val.floor }
        end
      end

      private def eval_unary_math_b(node : MaterialGraphNode) : Proc(Float64)?
        case node.type
        when "sin"       then unary(node, "x") { |val| ::Math.sin(val) }
        when "cos"       then unary(node, "x") { |val| ::Math.cos(val) }
        when "tan"       then unary(node, "x") { |val| ::Math.tan(val) }
        when "saturate"  then unary(node, "x", &.clamp(0.0, 1.0))
        when "one_minus" then unary(node, "x") { |val| 1.0 - val }
        when "exp"       then unary(node, "x") { |val| ::Math.exp(val) }
        when "log"       then unary(node, "x") { |val| ::Math.log({val, 1e-6}.max) }
        end
      end

      private def eval_interp(node : MaterialGraphNode) : Sample?
        case node.type
        when "clamp"
          val = eval_input(node, "x")[0]
          lo = eval_input(node, "min")[0]
          hi = eval_input(node, "max")[0]
          vec(val.clamp(lo, hi))
        when "lerp"
          a = eval_input(node, "a")
          b = eval_input(node, "b")
          t = eval_input(node, "t")[0]
          Sample.new { |i| a[i] + (b[i] - a[i]) * t }
        when "smoothstep"
          e0 = eval_input(node, "edge0")[0]
          e1 = eval_input(node, "edge1")[0]
          val = eval_input(node, "x")[0]
          t = ((val - e0) / {(e1 - e0).abs, 1e-6}.max).clamp(0.0, 1.0)
          vec(t * t * (3.0 - 2.0 * t))
        when "step"
          e = eval_input(node, "edge")[0]
          val = eval_input(node, "x")[0]
          vec(val < e ? 0.0 : 1.0)
        when "remap"
          val = eval_input(node, "x")[0]
          i0 = eval_input(node, "in_min")[0]
          i1 = eval_input(node, "in_max")[0]
          o0 = eval_input(node, "out_min")[0]
          o1 = eval_input(node, "out_max")[0]
          t = (val - i0) / {i1 - i0, 1e-6}.max
          vec(o0 + (o1 - o0) * t)
        end
      end

      private def eval_vector(node : MaterialGraphNode, port : String?) : Sample?
        eval_vector_construct(node, port) || eval_vector_math(node)
      end

      private def eval_vector_construct(node : MaterialGraphNode, port : String?) : Sample?
        case node.type
        when "make_vec2"
          Sample[eval_input(node, "x")[0], eval_input(node, "y")[0], 0.0, 1.0]
        when "make_vec3"
          Sample[eval_input(node, "x")[0], eval_input(node, "y")[0], eval_input(node, "z")[0], 1.0]
        when "make_vec4"
          Sample[eval_input(node, "x")[0], eval_input(node, "y")[0],
            eval_input(node, "z")[0], eval_input(node, "w")[0]]
        when "split_vec"
          s = eval_input(node, "in")
          idx = {"x" => 0, "y" => 1, "z" => 2, "w" => 3}[port || "x"]? || 0
          vec(s[idx])
        when "swizzle"
          source = eval_input(node, "in")
          indices = @swizzles[node.id] ||= begin
            mask = MaterialGraphNodes.swizzle_mask(node.inputs["mask"]?)
            StaticArray(Int32, 4).new { |i| "xyzw".index!(mask[i]) }
          end
          Sample.new { |i| source[indices[i]] }
        end
      end

      private def eval_vector_math(node : MaterialGraphNode) : Sample?
        case node.type
        when "dot"
          a = eval_input(node, "a")
          b = eval_input(node, "b")
          vec(a[0] * b[0] + a[1] * b[1] + a[2] * b[2])
        when "cross"
          a = eval_input(node, "a")
          b = eval_input(node, "b")
          Sample[a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0], 1.0]
        when "normalize", "transform_dir"
          a = eval_input(node, node.type == "normalize" ? "in" : "dir")
          # The thumbnail patch has identity tangent and world axes.
          unit_direction(a)
        when "length"
          a = eval_input(node, "in")
          vec(::Math.sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]))
        when "distance"
          a = eval_input(node, "a")
          b = eval_input(node, "b")
          dx, dy, dz = a[0] - b[0], a[1] - b[1], a[2] - b[2]
          vec(::Math.sqrt(dx * dx + dy * dy + dz * dz))
        when "reflect", "refract"
          incident = eval_input(node, "i")
          normal = eval_input(node, "n")
          eta = eval_input(node, "eta")[0] if node.type == "refract"
          ray_direction(incident, normal, eta)
        end
      end

      private def ray_direction(incident, normal, eta) : Sample
        dot = incident[0] * normal[0] + incident[1] * normal[1] + incident[2] * normal[2]
        if eta
          k = 1.0 - eta * eta * (1.0 - dot * dot)
          return vec(0.0) if k < 0.0 # total internal reflection
          scale = eta * dot + ::Math.sqrt(k)
        else
          eta = 1.0
          scale = 2.0 * dot
        end
        Sample.new { |i| i == 3 ? 1.0 : eta * incident[i] - scale * normal[i] }
      end

      private def texture_for(node) : TextureSample?
        textures = @textures || return
        @node_textures.fetch(node.id) do
          raw = texture_source(node, "texture")
          asset = raw.try(&.as_s?) || raw.try(&.as_h?).try(&.["asset"]?).try(&.as_s?)
          @node_textures[node.id] = asset ? textures.fetch(asset, normal: node.type == "normal_sample", data: node.type == "parallax_occlusion") : nil
        end
      end

      # Texture wires pass a resource, not the color sampled at the caller's UV.
      # Follow them before evaluating the UVs at the receiving sample node.
      private def texture_source(node, port) : JSON::Any?
        owner = self
        seen = Set(Step).new
        fallback = nil
        while seen.add?(Step.new(owner, node.id, port))
          wire = owner.wire_for(node.id, port)
          return owner.texture_default(node, port) || fallback unless wire
          source = owner.nodes[wire.from_node]? || break
          if source.type == "function_input" && (binding = owner.inputs[source.id]?)
            fallback = binding[1] || fallback
            node = owner.call || break
            owner = owner.caller || break
            port = binding[0]
          else
            node = source
            port = "texture"
          end
        end
        fallback
      end

      protected def wire_for(id, port)
        @incoming[id]?.try(&.[port]?)
      end

      protected def texture_default(node, port)
        @texture_defaults[{node.id, port}]? || node.inputs[port]?
      end

      private def eval_uv_input(node : MaterialGraphNode, u : Float64, v : Float64) : Sample
        wire_for(node.id, "uv") ? eval_input(node, "uv") : Sample[u, v, 0.0, 1.0]
      end

      private def eval_uv_scene(node : MaterialGraphNode, port : String?, u : Float64, v : Float64) : Sample?
        if node.type == "sky_direction"
          ray = unit_direction(Sample[2.0 * u - 1.0, 1.0 - 2.0 * v, -1.0, 1.0])
          return vec(ray[1]) if port == "height"
          if port == "uv"
            return Sample[0.5 + ::Math.atan2(ray[0], -ray[2]) / (2 * ::Math::PI), 0.5 - ::Math.asin(ray[1]) / ::Math::PI, 0.0, 1.0]
          end
          return ray
        end
        return Sample[u, v, 0.0, 1.0] if node.type == "particle_info" && port == "uv"
        return terrain_preview(port, u, v) if node.type == "terrain_splat"
        eval_uv_node(node, port, u, v) || eval_scene_node(node, port, u, v) || eval_lighting(node, port)
      end

      private def terrain_preview(port, u, v)
        weights = Sample[(1 - u) * (1 - v), u * (1 - v), (1 - u) * v, u * v]
        case port
        when "sand"  then vec(weights[0])
        when "grass" then vec(weights[1])
        when "earth" then vec(weights[2])
        when "rock"  then vec(weights[3])
        when "wet"   then vec(0.0)
        when "uv"    then Sample[u, v, 0.0, 1.0]
        else              weights
        end
      end

      private def eval_uv_node(node : MaterialGraphNode, port : String?, u : Float64, v : Float64) : Sample?
        case node.type
        when "uv_coords", "screen_uv"
          Sample[u, v, 0.0, 1.0]
        when "uv_parallax"
          uv = eval_uv_input(node, u, v)
          view = view_direction(node, u, v)
          offset = (eval_input(node, "height")[0] - 0.5) * eval_input(node, "depth")[0]
          Sample[uv[0] - view[0] * offset, uv[1] - view[1] * offset, 0.0, 1.0]
        when "panner"
          uv = eval_uv_input(node, u, v)
          speed = eval_input(node, "speed")
          t = wire_for(node.id, "time") ? eval_input(node, "time")[0] : @time
          Sample[uv[0] + speed[0] * t, uv[1] + speed[1] * t, 0.0, 1.0]
        when "uv_tiling_offset"
          uv = eval_uv_input(node, u, v)
          t = eval_input(node, "tiling")
          o = eval_input(node, "offset")
          nu, nv = uv[0] * t[0] + o[0], uv[1] * t[1] + o[1]
          Sample[nu, nv, 0.0, 1.0]
        when "uv_rotate"
          uv = eval_uv_input(node, u, v)
          ang = eval_input(node, "angle")[0]
          cen = eval_input(node, "center")
          dx, dy = uv[0] - cen[0], uv[1] - cen[1]
          ca, sa = ::Math.cos(ang), ::Math.sin(ang)
          Sample[dx * ca - dy * sa + cen[0], dx * sa + dy * ca + cen[1], 0.0, 1.0]
        else
          eval_texture(node, port, u, v)
        end
      end

      private def eval_texture(node, port, u, v) : Sample?
        case node.type
        when "parallax_occlusion"
          parallax_occlusion(node, port, u, v)
        when "array_sample", "volume_sample", "cube_sample", "texture_sample"
          color = sample_color(node, u, v)
          channel = {"r", "g", "b", "a"}.index(port)
          channel ? vec(color[channel]) : color
        when "scene_color"
          uv = eval_uv_input(node, u, v)
          checker_sample(uv[0], uv[1], 6.0, 6.0)
        when "triplanar_sample"
          tex = texture_for(node) || return checker_sample(u, v, 6.0, 6.0)
          triplanar(node, tex, u, v)
        when "normal_sample"
          tex = texture_for(node) || return Sample[0.0, 0.0, 1.0, 1.0]
          uv = eval_uv_input(node, u, v)
          normal_sample(tex.sample(uv[0], uv[1]), eval_input(node, "strength")[0])
        end
      end

      private def sample_color(node, u, v)
        if node.type == "texture_sample"
          uv = eval_uv_input(node, u, v)
          return texture_for(node).try(&.sample(uv[0], uv[1])) || checker_sample(uv[0], uv[1], 6.0, 6.0)
        end
        tex = texture_for(node) || return checker_sample(u, v, 6.0, 6.0)
        return cube_color(tex, eval_input(node, "direction")) if node.type == "cube_sample"
        cols, rows = tex.grid_size(eval_input(node, "columns")[0], eval_input(node, "rows")[0])
        if node.type == "array_sample"
          uv = eval_uv_input(node, u, v)
          return tex.cell(uv[0], uv[1], cols, rows, eval_input(node, "index")[0])
        end
        uvw = eval_input(node, "uvw")
        z = uvw[2].clamp(0.0, 1.0) * (cols * rows - 1)
        a = tex.cell(uvw[0], uvw[1], cols, rows, z)
        b = tex.cell(uvw[0], uvw[1], cols, rows, z + 1)
        Sample.new { |i| a[i] + (b[i] - a[i]) * (z - z.floor) }
      end

      # Same axes and tie breaking as Garnet's reflection probe cubemaps.
      private def cube_color(tex, dir)
        x, y, z = dir[0], dir[1], dir[2]
        axis = {x.abs, y.abs, z.abs}.max
        face, s, t = if x.abs == axis
                       x >= 0 ? {0.0, -z, -y} : {1.0, z, -y}
                     elsif y.abs == axis
                       y >= 0 ? {2.0, x, z} : {3.0, x, -z}
                     else
                       z >= 0 ? {4.0, x, -y} : {5.0, -x, -y}
                     end
        scale = 0.5 / axis.clamp(1e-6, nil)
        tex.cell(0.5 + s * scale, 0.5 + t * scale, 3.0, 2.0, face)
      end

      private def parallax_occlusion(node, port, u, v) : Sample
        uv = eval_uv_input(node, u, v)
        tex = texture_for(node)
        return port == "hit_depth" ? vec(0.0) : uv unless tex
        view = view_direction(node, u, v)
        scale = eval_input(node, "depth")[0] / {view[2].abs, 0.15}.max
        dx, dy = view[0] * scale, view[1] * scale
        hit = trace_height(tex, uv, dx, dy, node.height_channel, node.occlusion_steps)
        return vec(hit) if port == "hit_depth"
        Sample[uv[0] - dx * hit, uv[1] - dy * hit, 0.0, 1.0]
      end

      # Signed distance to the height field along a unit-depth ray. Interpolate
      # the first sign change instead of snapping to a quality-dependent layer.
      private def trace_height(tex, uv, dx, dy, channel, steps) : Float64
        previous = 1.0 - tex.sample(uv[0], uv[1])[channel]
        return 0.0 if previous <= 0.0
        1.upto(steps) do |i|
          t = i / steps
          gap = 1.0 - tex.sample(uv[0] - dx * t, uv[1] - dy * t)[channel] - t
          return (i - 1 + previous / (previous - gap)) / steps if gap <= 0.0
          previous = gap
        end
        1.0
      end

      # A flat XY patch with a +Z tangent frame stands in for the live mesh.
      private def normal_sample(raw, strength)
        x = (raw[0] * 2 - 1) * strength
        y = (raw[1] * 2 - 1) * strength
        z = raw[2] * 2 - 1
        length = ::Math.sqrt(x*x + y*y + z*z)
        return Sample[0.0, 0.0, 1.0, 1.0] if length < 1e-6
        Sample[x / length, y / length, z / length, 1.0]
      end

      private def triplanar(node, tex, u, v)
        pos = wire_for(node.id, "pos") ? eval_input(node, "pos") : Sample[u, v, 0.5, 1.0]
        normal = wire_for(node.id, "normal") ? eval_input(node, "normal") : Sample[0.0, 0.0, 1.0, 1.0]
        scale = eval_input(node, "scale")[0]
        blend = eval_input(node, "blend")[0]
        weights = StaticArray(Float64, 3).new { |i| normal[i].abs ** blend }
        total = {weights.sum, 1e-5}.max
        x = tex.sample(pos[2] * scale, pos[1] * scale)
        y = tex.sample(pos[0] * scale, pos[2] * scale)
        z = tex.sample(pos[0] * scale, pos[1] * scale)
        Sample.new { |i| (x[i] * weights[0] + y[i] * weights[1] + z[i] * weights[2]) / total }
      end

      private def eval_lighting(node, port) : Sample?
        case node.type
        # A white directional key on the thumbnail's +Z plane.
        when "scene_light"
          return Sample[0.6, 0.0, 0.8, 1.0] if port == "direction"
          vec(port == "ndotl" ? 0.8 : 1.0)
        when "sum_lights"     then eval_input(node, "response")
        when "indirect_light" then vec(0.2)
        end
      end

      private def eval_scene_node(node : MaterialGraphNode, port : String?, u : Float64, v : Float64) : Sample?
        case node.type
        when "particle_info"                         then particle_preview(port)
        when "time"                                  then eval_time_port(port)
        when "world_pos", "object_pos", "volume_uvw" then Sample[u, v, 0.5, 1.0]
        when "view_pos"                              then Sample[0.5, 0.5, 1.0, 1.0]
        when "view_dir"                              then view_direction(node, u, v)
        when "world_normal"                          then Sample[0.0, 0.0, 1.0, 1.0]
        when "vertex_color"                          then Sample[1.0, 1.0, 1.0, 1.0]
        when "fresnel"                               then eval_fresnel(node, u, v)
        when "depth_fade"                            then vec((u * 0.5 + v * 0.5).clamp(0.0, 1.0))
        when "facing"                                then vec(1.0)
        end
      end

      private def particle_preview(port)
        age = @time - @time.floor
        case port
        when "age"       then vec(age)
        when "remaining" then vec(1.0 - age)
        when "seed"      then vec(0.5)
        when "intensity" then vec(1.0)
        else                  vec(0.0)
        end
      end

      private def eval_time_port(port : String?) : Sample
        val = case port
              when "sin_time" then ::Math.sin(@time)
              when "cos_time" then ::Math.cos(@time)
              else                 @time
              end
        vec(val)
      end

      private def unit_direction(a : Sample) : Sample
        length = ::Math.sqrt({a[0] * a[0] + a[1] * a[1] + a[2] * a[2], 1e-20}.max)
        Sample[a[0] / length, a[1] / length, a[2] / length, 1.0]
      end

      # Eye at (0.5, 0.5, 1) over the same XY patch as World Position.
      private def view_direction(node, u, v) : Sample
        return unit_direction(eval_input(node, "view")) if wire_for(node.id, "view")
        unit_direction(Sample[0.5 - u, 0.5 - v, 0.5, 1.0])
      end

      private def eval_fresnel(node : MaterialGraphNode, u : Float64, v : Float64) : Sample
        view = view_direction(node, u, v)
        dot = view[2]
        if wire_for(node.id, "normal")
          normal = unit_direction(eval_input(node, "normal"))
          dot = view[0] * normal[0] + view[1] * normal[1] + view[2] * normal[2]
        end
        vec((1.0 - dot.clamp(0.0, 1.0)) ** eval_input(node, "power")[0])
      end

      private def eval_noise_blend(node : MaterialGraphNode, port : String?, u : Float64, v : Float64) : Sample?
        eval_noise_node(node, port, u, v) || eval_blend_node(node) || eval_color_op(node, port, u, v)
      end

      private def eval_noise_node(node : MaterialGraphNode, port : String?, u : Float64, v : Float64) : Sample?
        case node.type
        when "noise_value", "noise_perlin", "noise_voronoi"
          eval_lattice(node, port, u, v)
        when "checker"
          uv = eval_uv_input(node, u, v)
          sc = eval_input(node, "scale")
          vec(((uv[0] * sc[0]).floor + (uv[1] * sc[1]).floor).abs % 2.0)
        when "gradient_linear"
          uv = eval_uv_input(node, u, v)
          ang = eval_input(node, "angle")[0]
          vec((uv[0] * ::Math.cos(ang) + uv[1] * ::Math.sin(ang)).clamp(0.0, 1.0))
        when "gradient_radial"
          uv = eval_uv_input(node, u, v)
          cen = eval_input(node, "center")
          rad = {eval_input(node, "radius")[0], 1e-5}.max
          d = ::Math.sqrt((uv[0] - cen[0]) ** 2 + (uv[1] - cen[1]) ** 2)
          vec((1.0 - d / rad).clamp(0.0, 1.0))
        end
      end

      private def eval_blend_node(node : MaterialGraphNode) : Sample?
        case node.type
        when "blend_multiply"
          a = eval_input(node, "base")
          b = eval_input(node, "blend")
          op = eval_input(node, "opacity")[0]
          Sample.new { |i| i == 3 ? a[3] : a[i] + (a[i] * b[i] - a[i]) * op }
        when "blend_screen"
          a = eval_input(node, "base")
          b = eval_input(node, "blend")
          op = eval_input(node, "opacity")[0]
          Sample.new { |i| i == 3 ? a[3] : a[i] + ((1.0 - (1.0 - a[i]) * (1.0 - b[i])) - a[i]) * op }
        when "blend_overlay"
          a = eval_input(node, "base")
          b = eval_input(node, "blend")
          op = eval_input(node, "opacity")[0]
          Sample.new do |i|
            next a[3] if i == 3
            ov = a[i] < 0.5 ? 2.0 * a[i] * b[i] : 1.0 - 2.0 * (1.0 - a[i]) * (1.0 - b[i])
            a[i] + (ov - a[i]) * op
          end
        end
      end

      private def eval_color_op(node : MaterialGraphNode, port : String?, u, v) : Sample?
        case node.type
        when "color_ramp"
          ramp = @ramps[node.id] ||= MaterialColorRamp.new(node.inputs)
          rgba = ramp.sample(eval_input(node, "factor")[0])
          port == "alpha" ? vec(rgba[3]) : rgba
        when "desaturate"
          c = eval_input(node, "rgb")
          amt = eval_input(node, "amount")[0]
          luma = c[0] * 0.2126 + c[1] * 0.7152 + c[2] * 0.0722
          Sample[c[0] + (luma - c[0]) * amt, c[1] + (luma - c[1]) * amt, c[2] + (luma - c[2]) * amt, 1.0]
        when "contrast"
          c = eval_input(node, "rgb")
          amt = eval_input(node, "amount")[0]
          Sample[((c[0] - 0.5) * amt + 0.5).clamp(0.0, 1.0), ((c[1] - 0.5) * amt + 0.5).clamp(0.0, 1.0),
            ((c[2] - 0.5) * amt + 0.5).clamp(0.0, 1.0), 1.0]
        when "hsv_to_rgb"
          hsv = eval_input(node, "hsv")
          hsv_to_rgb(hsv[0], hsv[1], hsv[2])
        when "rgb_to_hsv"
          rgb_to_hsv(eval_input(node, "rgb"))
        when "terrain_blend"
          eval_terrain_blend(node, port)
        when "layer_blend"
          eval_layer(node, port || "base_color", u, v)
        end
      end

      private def eval_terrain_blend(node, port)
        weights = eval_input(node, "weights").map(&.clamp(0.0, 1.0))
        sum = weights.sum
        weights = sum > 1e-5 ? weights.map { |weight| weight / sum } : Sample[1.0, 0.0, 0.0, 0.0]
        if port == "value"
          values = eval_input(node, "values")
          return vec(4.times.sum { |i| values[i] * weights[i] })
        end
        colors = {"sand", "grass", "earth", "rock"}.map { |key| eval_input(node, key) }
        Sample.new { |i| i == 3 ? 1.0 : 4.times.sum { |layer| colors[layer][i] * weights[layer] } }
      end

      private def layer_value(node, key, u, v)
        source = @layer_assets[node.id]? || return
        maps = source.maps
        surface = source.surface
        case key
        when "base_color", "alpha"
          color = modulate_map(source.tint, maps[0], u, v)
          key == "alpha" ? vec(color[3]) : color
        when "metallic"
          vec(surface[0] * map_channel(maps[2], u, v, 2))
        when "roughness"
          vec(surface[1] * map_channel(maps[2], u, v, 1))
        when "emission"
          modulate_map(source.glow, maps[4], u, v)
        when "normal"
          maps[1].try { |tex| normal_sample(tex.sample(u, v), surface[2]) } || Sample[0.0, 0.0, 1.0, 1.0]
        when "ao"
          vec(1.0 + (map_channel(maps[3], u, v, 0) - 1.0) * surface[3])
        end
      end

      private def map_channel(texture, u, v, channel)
        texture.try(&.sample(u, v)[channel]) || 1.0
      end

      private def modulate_map(value, texture, u, v)
        return value unless texture
        texel = texture.sample(u, v)
        Sample.new { |i| value[i] * texel[i] }
      end

      private def eval_layer(node, key, u, v)
        mask = eval_input(node, "mask")[0].clamp(0.0, 1.0)
        bias = eval_input(node, "height_b")[0] - eval_input(node, "height_a")[0]
        strength = eval_input(node, "height_strength")[0]
        weight = (mask + bias * strength * 4 * mask * (1 - mask)).clamp(0.0, 1.0)
        a = eval_input(node, "#{key}_a")
        b = layer_value(node, key, u, v) || eval_input(node, "#{key}_b")
        mixed = Sample.new { |i| a[i] + (b[i] - a[i]) * weight }
        return vec(mixed[0]) if MaterialGraphNodes::LAYER_CHANNELS[key]? == "Float"
        return mixed unless key == "normal"
        len = ::Math.sqrt(mixed[0] ** 2 + mixed[1] ** 2 + mixed[2] ** 2)
        return Sample[0.0, 0.0, 1.0, 1.0] if len <= 1e-5
        Sample[mixed[0] / len, mixed[1] / len, mixed[2] / len, 1.0]
      end

      private def eval_output(node : MaterialGraphNode) : Sample
        color = eval_input(node, output_input(node))
        return color unless node.type == "sprite_output"
        normal = eval_input(node, "normal")
        n = normal[0]**2 + normal[1]**2 + normal[2]**2 > 1e-12 ? unit_direction(normal) : Sample[0.0, 0.0, 1.0, 1.0]
        light = unit_direction(eval_input(node, "light_direction"))
        diffuse = (n[0]*light[0] + n[1]*light[1] + n[2]*light[2]).clamp(0.0, 1.0)
        radiance = eval_input(node, "light_color")
        ambient = eval_input(node, "ambient")
        emission = eval_input(node, "emission")
        Sample.new { |i| i == 3 ? color[i] : color[i] * (ambient[i] + radiance[i] * diffuse) + emission[i] }
      end

      private def output_input(node)
        node.type.in?("unlit_output", "post_output", "sprite_output") ? "color" : "base_color"
      end

      # All scalar math inputs consume X, including casts from larger vectors.
      private def scalar_input(node, port)
        if wire = wire_for(node.id, port)
          return @samples[{wire.from_node, wire.from_port}]? || Slot.new(vec(0.0), true)
        end
        Slot.new(eval_input(node, port), true)
      end

      private def binary(node, pa, pb, &op : Float64, Float64 -> Float64)
        a = scalar_input(node, pa)
        b = scalar_input(node, pb)
        -> { op.call(a.value[0], b.value[0]) }
      end

      private def unary(node, px, &op : Float64 -> Float64)
        x = scalar_input(node, px)
        -> { op.call(x.value[0]) }
      end

      private def vec(x : Float64) : Sample
        Sample[x, x, x, 1.0]
      end

      private def json_to_sample(raw : JSON::Any?, defaults : Array(Float64) = [0.0, 0.0, 0.0, 1.0]) : Sample
        return Sample[defaults[0], defaults[1], defaults[2], defaults[3]] unless raw
        if arr = raw.as_a?
          Sample[
            MaterialGraphNodes.extract_float(arr[0]?, defaults[0]),
            MaterialGraphNodes.extract_float(arr[1]?, defaults[1]),
            MaterialGraphNodes.extract_float(arr[2]?, defaults[2]),
            MaterialGraphNodes.extract_float(arr[3]?, defaults[3]),
          ]
        elsif !raw.as_f?.nil? || !raw.as_i64?.nil? || !raw.as_bool?.nil?
          s = MaterialGraphNodes.extract_float(raw, defaults[0])
          Sample[s, s, s, 1.0]
        else
          Sample[defaults[0], defaults[1], defaults[2], defaults[3]]
        end
      end

      private def eval_lattice(node, port, u, v) : Sample
        uv = eval_uv_input(node, u, v)
        scale = eval_input(node, "scale")[0]
        seed = eval_input(node, "seed")[0]
        return vec(0.0) unless scale.finite? && seed.finite?
        mode = node.noise_pattern
        scale = (scale.abs + 0.5).floor.clamp(1.0, 65536.0) if mode == "tile"
        period = mode == "tile" ? scale : (mode == "legacy" ? -1.0 : 0.0)
        lattice = Lattice.new(seed.floor.clamp(-16777216.0, 16777216.0).to_i.to_u32!, period)
        x, y = uv[0] * scale, uv[1] * scale
        return vec(0.0) unless x.finite? && y.finite?
        if node.type == "noise_voronoi"
          jitter = eval_input(node, "jitter")[0]
          distance, cell = voronoi(x, y, jitter, lattice)
          return vec(port == "cell" ? cell : distance)
        end
        gain = node.noise_octaves > 1 ? eval_input(node, "gain")[0].clamp(0.0, 1.0) : 0.0
        vec(fractal_noise(x, y, lattice, node.type == "noise_perlin", node.noise_octaves, gain))
      end

      # Match mg_hash21, including wrapping 32-bit arithmetic. Wrap the
      # lattice vertices, not the sample, so the derivatives meet at seams.
      private record Lattice, seed : UInt32, period : Float64 do
        def hash21(x : Float64, y : Float64) : Float64
          if period < 0.0
            s = ::Math.sin(x.to_f32 * 127.1_f32 + y.to_f32 * 311.7_f32) * 43758.5453_f32
            return (s - s.floor).to_f64
          end
          a = coordinate(x)
          b = coordinate(y)
          value = (a &* 0x8da6b343_u32) ^ (b &* 0xd8163841_u32) ^ (seed &* 0xcb1ab31f_u32)
          value = (value ^ (value >> 16)) &* 0x7feb352d_u32
          value = (value ^ (value >> 15)) &* 0x846ca68b_u32
          (value >> 8) / 16777216.0
        end

        private def coordinate(x)
          x = x % period if period > 0.0
          x.clamp(-16777216.0, 16777216.0).to_i.to_u32!
        end

        def corner(x, y, dx, dy, perlin)
          h = hash21(x, y)
          return h unless perlin
          angle = h * 6.2831853
          ::Math.cos(angle) * dx + ::Math.sin(angle) * dy
        end
      end

      private def fractal_noise(x, y, lattice, perlin, octaves, gain)
        weight = 1.0
        sum = total = 0.0
        octaves.times do
          sum += weight * noise_layer(x, y, lattice, perlin)
          total += weight
          weight *= gain
          break if weight.zero?
          x *= 2.0
          y *= 2.0
          lattice = Lattice.new(lattice.seed, lattice.period * 2.0)
        end
        sum / total
      end

      private def fade(t, perlin)
        return t * t * (3.0 - 2.0 * t) unless perlin
        t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
      end

      private def noise_layer(x, y, lattice, perlin)
        ix, iy = x.floor, y.floor
        fx, fy = x - ix, y - iy
        ux, uy = fade(fx, perlin), fade(fy, perlin)
        a = lattice.corner(ix, iy, fx, fy, perlin)
        b = lattice.corner(ix + 1.0, iy, fx - 1.0, fy, perlin)
        c = lattice.corner(ix, iy + 1.0, fx, fy - 1.0, perlin)
        d = lattice.corner(ix + 1.0, iy + 1.0, fx - 1.0, fy - 1.0, perlin)
        lower = a + (b - a) * ux
        value = lower + (c + (d - c) * ux - lower) * uy
        perlin ? (0.5 + 0.7071 * value).clamp(0.0, 1.0) : value
      end

      private def voronoi(x : Float64, y : Float64, jitter : Float64, lattice : Lattice) : Tuple(Float64, Float64)
        nx, ny = x.floor, y.floor
        fx, fy = x - nx, y - ny
        min_d = 8.0
        cid = 0.0
        (-1..1).each do |j|
          (-1..1).each do |i|
            h = lattice.hash21(nx + i, ny + j)
            ox = h * jitter
            offset = h.to_f32 * 17.3_f32
            oy = (offset - offset.floor) * jitter
            dx = i + ox - fx
            dy = j + oy - fy
            d = ::Math.sqrt(dx * dx + dy * dy)
            if d < min_d
              min_d = d
              cid = h
            end
          end
        end
        {min_d, cid}
      end

      private def checker_sample(u : Float64, v : Float64, sx : Float64, sy : Float64) : Sample
        cx = (u * {sx, 1.0}.max).floor.to_i
        cy = (v * {sy, 1.0}.max).floor.to_i
        c = (cx + cy).odd? ? 0.85 : 0.25
        Sample[c, c, c, 1.0]
      end

      # Same channel ordering, tie handling and epsilon as mg_rgb_to_hsv.
      private def rgb_to_hsv(c : Sample) : Sample
        r, g, b = c[0], c[1], c[2]
        high, low, red_offset, other_offset = g >= b ? {g, b, 0.0, -1.0 / 3.0} : {b, g, -1.0, 2.0 / 3.0}
        value, other, offset = r >= high ? {r, high, red_offset} : {high, r, other_offset}
        delta = value - {low, other}.min
        hue = (offset + (other - low) / (6.0 * delta + 1e-6)).abs
        Sample[hue, delta / (value + 1e-6), value, 1.0]
      end

      private def hsv_to_rgb(h : Float64, s : Float64, v : Float64) : Sample
        return vec(0.0) unless h.finite?
        hh = (h - h.floor) * 6.0
        sector = hh.floor.to_i % 6
        f = hh - hh.floor
        p = v * (1.0 - s)
        q = v * (1.0 - s * f)
        t = v * (1.0 - s * (1.0 - f))
        r, g, b = case sector
                  when 0 then {v, t, p}
                  when 1 then {q, v, p}
                  when 2 then {p, v, t}
                  when 3 then {p, q, v}
                  when 4 then {t, p, v}
                  else        {v, p, q}
                  end
        Sample[r, g, b, 1.0]
      end
    end
  end
end
