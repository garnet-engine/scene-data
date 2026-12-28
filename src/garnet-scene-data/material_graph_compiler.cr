require "json"
require "./material_graph"
require "./material_functions"

module Garnet::SceneData
  # Deterministic Material Graph -> Slang compiler, static analyzer,
  # `.slang` reflection parser, shader stats estimator, and 4-backend
  # (`SPIR-V`, `MSL`, `GLSL`, `HLSL`) compile status reporter.
  module MaterialGraphCompiler
    # The engine's Varyings occupy locations 0 through 10. Keep the
    # generated interface within fifteen vectors on every mesh backend.
    FIRST_INTERPOLATOR = 11
    MAX_INTERPOLATORS  =  4
    BACKENDS           = %w[SPIR-V MSL GLSL HLSL]

    # One diagnostic mapped to a graph node and/or Slang line number.
    record CompileDiagnostic,
      severity : String,
      message : String,
      backend : String = "Slang",
      node_id : String? = nil,
      line : Int32? = nil,
      column : Int32? = nil,
      code : String = "compile_error" do
      def error? : Bool
        @severity == "error"
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "severity", @severity
          json.field "message", @message
          json.field "backend", @backend
          json.field "code", @code
          json.field "node_id", @node_id if @node_id
          json.field "line", @line if @line
          json.field "column", @column if @column
        end
      end
    end

    # Compile status for one target backend (`SPIR-V`, `MSL`, `GLSL`, `HLSL`).
    record BackendResult,
      backend : String,
      ok : Bool?,
      message : String,
      diagnostics : Array(CompileDiagnostic) = [] of CompileDiagnostic do
      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "backend", @backend
          json.field "ok", @ok
          json.field "message", @message
          json.field "diagnostics", @diagnostics
        end
      end
    end

    # Reflected uniform parameter from a compiled Material Graph or `.slang` shader.
    record ReflectedUniform,
      name : String,
      slang_type : String,
      port_type : String,
      offset : Int32,
      size_bytes : Int32,
      default : JSON::Any,
      label : String,
      group : String = "General",
      minimum : Float64? = nil,
      maximum : Float64? = nil,
      toggle : Bool = false,
      color : Bool = false do
      def to_field : Field
        kind = field_kind
        field = if kind.number? || kind.vector2? || kind.vector3?
                  Field.new(@name, kind, false, @minimum, @maximum, default: @default, label: @label)
                else
                  Field.new(@name, kind, false, default: @default, label: @label)
                end
        field.describe(group: @group)
      end

      private def field_kind : FieldKind
        return FieldKind::Boolean if @toggle || @port_type == "Bool" || @slang_type == "bool"
        return FieldKind::Color if @color || @port_type == "Color"
        case @slang_type
        when "float2" then FieldKind::Vector2
        when "float3" then FieldKind::Vector3
        when "float4" then FieldKind::Color
        else               FieldKind::Number
        end
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "name", @name
          json.field "slang_type", @slang_type
          json.field "port_type", @port_type
          json.field "offset", @offset
          json.field "size_bytes", @size_bytes
          json.field "default", @default
          json.field "label", @label
          json.field "group", @group
          json.field "minimum", @minimum if @minimum
          json.field "maximum", @maximum if @maximum
          json.field "toggle", true if @toggle
          json.field "color", true if @color
        end
      end
    end

    # Reflected texture slot from a Material Graph or `.slang` shader.
    record ReflectedTexture, name : String, binding : Int32, default_asset : String = "", label : String = "", group : String = "General",
      linear_override : Bool? = nil do
      def linear? : Bool
        @linear_override.nil? ? @binding.in?(3, 4, 5) : @linear_override == true
      end

      def to_field : Field
        Field.asset(@name, "texture", required: false, default: @default_asset.presence.try { |asset| JSON::Any.new(asset) }, label: @label.empty? ? @name : @label).describe(group: @group)
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "name", @name
          json.field "linear", @linear_override unless @linear_override.nil?
          json.field "binding", @binding
          json.field "default_asset", @default_asset
          json.field "group", @group unless @group == "General"
          json.field "label", @label
        end
      end
    end

    # Shader complexity & resource statistics.
    record ShaderStats,
      alu_estimate : Int32,
      texture_samples : Int32,
      uniform_bytes : Int32,
      variant_count : Int32,
      variant_budget : Int32,
      vertex_alu : Int32 = 0,
      per_light_alu : Int32 = 0,
      per_light_samples : Int32 = 0,
      half_nodes : Int32 = 0,
      vertex_samples : Int32 = 0,
      branches : Hash(String, String) = {} of String => String do
      def fragment_samples
        @texture_samples - @vertex_samples
      end

      def rgba8_bytes_per_fragment
        fragment_samples.to_i64 * 4
      end

      def fragment_alu
        @alu_estimate - @vertex_alu
      end

      def over_budget? : Bool
        @variant_count > @variant_budget
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "alu_estimate", @alu_estimate
          json.field "vertex_alu", @vertex_alu
          json.field "fragment_alu", fragment_alu
          json.field "per_light_alu", @per_light_alu
          json.field "per_light_samples", @per_light_samples
          json.field "half_nodes", @half_nodes
          json.field "texture_samples", @texture_samples
          json.field "vertex_samples", @vertex_samples
          json.field "fragment_samples", fragment_samples
          json.field "rgba8_bytes_per_fragment", rgba8_bytes_per_fragment
          json.field "branches", @branches
          json.field "uniform_bytes", @uniform_bytes
          json.field "variant_count", @variant_count
          json.field "variant_budget", @variant_budget
          json.field "over_budget", over_budget?
        end
      end
    end

    # Static SPIR-V counts for a single compiler family, before driver optimization.
    record InstructionCounts, instructions : Int32, functions : Int32, image_reads : Int32,
      image_writes : Int32, branches : Int32, loops : Int32 do
      include JSON::Serializable
    end

    record CompiledStage, program : String, name : String, stage : String, spirv : Hash(String, InstructionCounts) do
      include JSON::Serializable

      def key
        {program, stage, name}
      end
    end

    # Full result of compiling a Material Graph or `.slang` shader.
    class CompileResult
      getter id : String
      getter domain : String
      getter slang : String
      getter canvas_slang : String?
      getter? canvas_animated : Bool
      getter? reads_scene_color : Bool
      getter? reads_scene_depth : Bool
      getter canvas_lines : Hash(String, Int32)
      getter entry_point : String
      getter vertex_entry : String?
      getter interpolators : Hash(String, Int32)
      getter uniforms : Array(ReflectedUniform)
      getter textures : Array(ReflectedTexture)
      getter inactive_textures : Array(ReflectedTexture)
      getter texture_nodes : Hash(String, String)

      def texture_fields : Array(ReflectedTexture)
        @inactive_textures.empty? ? @textures : @textures + @inactive_textures
      end

      getter stats : ShaderStats
      getter compiled_stages = [] of CompiledStage
      getter target_sources = {} of String => Hash(String, String)
      getter target_bytes = {} of String => Hash(String, Int32)
      getter diagnostics : Array(CompileDiagnostic)
      getter backends : Array(BackendResult)
      getter node_lines : Hash(String, Int32)
      getter render_defaults : MaterialRenderDefaults?
      getter alternate : CompileResult?
      getter quality : String?
      getter mobile_quality = "low"

      # One quality choice controls all branches, including inlined functions.
      # Keep the active stage separate from the package's combined identity.
      def with_quality(@quality, @mobile_quality, other : CompileResult?) : self
        return self unless other
        unless other.ok?
          errors = other.diagnostics.select(&.error?)
          if errors.empty?
            errors << CompileDiagnostic.new("error", "Shader backend failed", code: "quality_backend")
          end
          errors.each do |diag|
            @diagnostics << diag.copy_with(message: "Alternate quality: #{diag.message}")
          end
          return self
        end
        return self if @slang == other.slang && @canvas_slang == other.canvas_slang && @textures == other.textures
        if @canvas_slang.nil? != other.canvas_slang.nil?
          @diagnostics << CompileDiagnostic.new("error", "Both quality tiers must support the same canvas targets", code: "quality_canvas")
        end
        @alternate = other
        @stats = @stats.copy_with(variant_count: @stats.variant_count * 2)
        if @stats.over_budget?
          @diagnostics << CompileDiagnostic.new("error", "Both quality tiers exceed the variant budget of #{@stats.variant_budget}", code: "variant_budget")
        end
        self
      end

      def initialize(@id : String, @domain : String, @slang : String, @entry_point : String,
                     @uniforms : Array(ReflectedUniform), @textures : Array(ReflectedTexture),
                     @stats : ShaderStats, @diagnostics : Array(CompileDiagnostic),
                     @backends : Array(BackendResult),
                     @node_lines : Hash(String, Int32) = {} of String => Int32,
                     @render_defaults : MaterialRenderDefaults? = nil,
                     @canvas_slang : String? = nil, @canvas_lines = {} of String => Int32, @canvas_animated = false, @vertex_entry : String? = nil,
                     @inactive_textures = [] of ReflectedTexture, @texture_nodes = {} of String => String,
                     @interpolators = {} of String => Int32, @reads_scene_color = false, @reads_scene_depth = false)
      end

      def ok? : Bool
        @diagnostics.none?(&.error?) && @backends.none? { |backend| backend.ok == false }
      end

      # Converts reflected uniforms & textures into `SceneData::Field`s for
      # registering `garnet.material_asset.<id>`.
      def schema_fields : Array(Field)
        fields = [] of Field
        @uniforms.each { |uniform| fields << uniform.to_field }
        textures = texture_fields + (@alternate.try(&.texture_fields) || [] of ReflectedTexture)
        textures.uniq(&.name).each { |tex| fields << tex.to_field }
        fields
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "id", @id
          json.field "domain", @domain
          json.field "reads_scene_color", @reads_scene_color
          json.field "reads_scene_depth", @reads_scene_depth
          json.field "render_defaults", @render_defaults if @render_defaults
          json.field "ok", ok?
          json.field "entry_point", @entry_point
          json.field "vertex_entry", @vertex_entry if @vertex_entry
          json.field "interpolators", @interpolators
          json.field "slang", @slang
          json.field "canvas_slang", @canvas_slang if @canvas_slang
          json.field "stats", @stats
          json.field "compiled_stages", @compiled_stages
          json.field "target_bytes", @target_bytes
          json.field "quality", @quality if @quality
          json.field "packaged_tiers", @alternate ? 2 : 1
          @alternate.try { |other| json.field "alternate_stats", other.stats }
          json.field "uniforms", @uniforms
          json.field "textures", @textures
          json.field "inactive_textures", @inactive_textures unless @inactive_textures.empty?
          json.field "diagnostics", @diagnostics
          json.field "backends", @backends
        end
      end
    end

    # Optional external native compiler hook (e.g. `garnet-shader-compiler` when linked).
    alias BackendHook = Proc(String, String, Array(BackendResult))
    class_property backend_compiler : BackendHook? = nil

    # Deterministic compilation of *doc* to Slang, reflection metadata, shader
    # stats, and 4-backend diagnostics.
    def self.compile(doc : MaterialGraphDocument, *, id : String = "material_graph",
                     functions : Hash(String, MaterialFunctionDocument) = {} of String => MaterialFunctionDocument) : CompileResult
      compile_graph(doc, id, functions, nil)
    end

    # Inspect the final mesh channels in a private preview program. Preserve
    # vertex work, bindings, material overrides and coverage from the graph.
    def self.compile_debug(doc : MaterialGraphDocument, view : Symbol, *,
                           functions : Hash(String, MaterialFunctionDocument) = {} of String => MaterialFunctionDocument) : CompileResult
      unless debug_channel?(doc.settings.domain, view)
        raise ArgumentError.new("No #{view} channel for #{doc.settings.domain}")
      end
      compile_graph(doc, "channel_preview", functions, view)
    end

    def self.debug_channel?(domain, view) : Bool
      case view
      when :albedo, :normals, :uvs then true
      when :roughness, :metallic   then domain.in?("surface", "terrain_layer", "decal")
      when :emission               then domain.in?("surface", "sprite", "decal", "volume")
      when :occlusion              then domain.in?("surface", "terrain_layer")
      else                              false
      end
    end

    private def self.compile_graph(doc, id, functions, debug)
      expanded = Expansion.new(functions).expand(doc)
      quality = doc.settings.quality
      result = Compiler.new(expanded, id, quality, debug).run
      if doc.settings.quality_mode == "both" && result.ok?
        other = Compiler.new(expanded, id, quality == "low" ? "high" : "low", debug).run
      end
      result.with_quality(quality, doc.settings.mobile_quality, other)
    rescue error : Error
      diagnostics = [CompileDiagnostic.new("error", error.message || "Invalid function", node_id: error.path, code: "material_function")]
      CompileResult.new(id, doc.settings.domain, "", "", [] of ReflectedUniform, [] of ReflectedTexture,
        ShaderStats.new(0, 0, 0, 0, doc.settings.variant_budget), diagnostics, BACKENDS.map { |name| BackendResult.new(name, false, "Function error", diagnostics) })
    end

    # A temporary unlit graph lets the editor inspect a disconnected socket
    # even if other parts of the material do not compile. Never register this
    # program in the project registry or include it in the material bake.
    def self.compile_output(doc : MaterialGraphDocument, node_id : String, port : String, *, channel : Int32? = nil,
                            functions : Hash(String, MaterialFunctionDocument) = {} of String => MaterialFunctionDocument) : CompileResult
      node = doc.nodes[node_id]? || raise Error.new("Unknown preview node #{node_id}", path: node_id)
      socket = node.output_ports(doc.node_registry, functions).find(&.name.==(port)) || raise Error.new("Unknown output #{port}", path: node_id)
      # Sky rays need the camera block even for isolated output previews.
      domain = doc.settings.domain == "post" && doc.nodes.each_value.any? { |candidate| candidate.type == "sky_direction" } ? "post" : "unlit"
      graph = MaterialGraphDocument.blank(domain, doc.node_registry)
      graph.apply_json([JSON.parse({op: "set_domain", variant_budget: doc.settings.variant_budget,
                                    double_sided: true, blend: "blend", quality_mode: doc.settings.quality || "fixed", precision: doc.settings.precision}.to_json)])
      graph.nodes.clear
      copy_dependencies(doc, graph, node_id)
      sink = "preview_sink"
      while graph.nodes.has_key?(sink) || graph.nodes.has_key?("#{sink}_scalar")
        sink += "_"
      end
      graph.nodes[sink] = MaterialGraphNode.new(sink, "#{domain}_output")
      scalar = "#{sink}_scalar"
      if channel
        unless 0 <= channel < MaterialGraphNodes.preview_channels(socket.data_type).size
          raise Error.new("Unknown channel #{channel} for #{port}", path: node_id)
        end
        graph.nodes[scalar] = MaterialGraphNode.new(scalar, "split_vec")
        graph.edges << MaterialGraphEdge.new(node_id, port, scalar, "in")
        graph.edges << MaterialGraphEdge.new(scalar, %w[x y z w][channel], sink, "color")
      elsif socket.data_type == "Bool"
        graph.nodes[scalar] = MaterialGraphNode.new(scalar, "saturate")
        graph.edges << MaterialGraphEdge.new(node_id, port, scalar, "x")
        graph.edges << MaterialGraphEdge.new(scalar, "out", sink, "color")
      else
        graph.edges << MaterialGraphEdge.new(node_id, port, sink, "color")
      end
      compile(graph, id: "output_preview", functions: functions)
    end

    private def self.copy_dependencies(doc, graph, node_id)
      incoming = doc.edges.group_by(&.to_node)
      pending = [node_id]
      while id = pending.pop?
        next if graph.nodes.has_key?(id)
        node = doc.nodes[id]? || next
        graph.nodes[id] = node.dup
        branch = node.branch_port(doc.settings.quality)
        incoming[id]?.try &.each do |edge|
          next if branch && edge.to_port != branch
          graph.edges << edge
          pending << edge.from_node
        end
      end
      doc.parameters.each do |param|
        graph.parameters << param if graph.nodes.has_key?(param.node)
      end
    end

    # Static analysis, reflection parsing, and 4-backend check of hand-written
    # `.slang` shader source code.
    def self.compile_slang(source : String, *, id : String = "custom_shader", domain : String = "surface") : CompileResult
      SlangAnalyzer.new(source, id, domain).run
    end

    # Internal deterministic Graph -> Slang compiler.
    private class Compiler
      TERRAIN        = Garnet::Scene::TerrainSurface::FIELD
      PARTICLE       = Garnet::Scene::MaterialLibrary3D::PARTICLE_FIELD
      SKY            = Garnet::Scene::Components::SkyMaterial3D::FIELD
      @sky = false
      @particle = false
      @terrain = false
      PROJECTOR = Garnet::Scene::MaterialLibrary3D::PROJECTOR_FIELD
      PROJECTOR_SIZE = Garnet::Scene::MaterialLibrary3D::PROJECTOR_VECTORS
      @diagnostics = [] of CompileDiagnostic
      @node_lines = {} of String => Int32
      @vertex_entry : String?
      @sums = Set(String).new
      @loop_nodes = Set(String).new
      @late_nodes = Set(String).new
      @first_light = false
      @vertex_order = [] of String
      @vertex_samplers = Set(String).new
      @vertex_channels = Hash(String, Set(String)).new { |map, id| map[id] = Set(String).new }
      @instance_stack = [] of MaterialGraphNode
      @emitting_vertex = false
      @interpolators = {} of String => Int32
      @reads_scene_color = false
      @reads_scene_depth = false
      @canvas = false
      @canvas_animated = false
      @canvas_lines = {} of String => Int32
      @half_nodes = Set(String).new
      @helpers = Set(String).new
      @branches = {} of String => String
      @uniforms = [] of ReflectedUniform
      @textures = [] of ReflectedTexture
      @inactive_textures = [] of ReflectedTexture
      @layer_maps = {} of String => Tuple(String, Bool)
      @layer_bindings = {} of String => String
      @texture_nodes = {} of String => String
      @param_by_port = {} of Tuple(String, String) => String
      @tex_by_node = {} of String => String
      @edge_by_to = {} of Tuple(String, String) => MaterialGraphEdge

      def initialize(@doc : MaterialGraphDocument, @id : String, @quality : String? = nil, @debug : Symbol? = nil)
        @doc.edges.each { |e| @edge_by_to[{e.to_node, e.to_port}] = e }
      end

      private def check_sky_inputs
        source = @doc.nodes.each_value.find { |node| node.type == "sky_direction" } || return
        @sky = true
        if @doc.settings.domain != "post"
          @diagnostics << CompileDiagnostic.new("error", "Sky Direction requires a Post-Process graph",
            node_id: source.id, code: "sky_domain")
        end
        if conflict = @doc.parameters.find { |param| param.binding == SKY }
          @diagnostics << CompileDiagnostic.new("error", "#{SKY} is reserved for sky inputs",
            node_id: conflict.node, code: "sky_binding")
        end
      end

      # Keep the slot and uniform layout stable when a quality switch
      # removes the splat node from just one of the variants.
      private def check_terrain_inputs
        source = @doc.nodes.each_value.find { |node| node.type == "terrain_splat" } || return
        @terrain = true
        unless @doc.settings.domain.in?("surface", "terrain_layer", "unlit")
          @diagnostics << CompileDiagnostic.new("error", "Terrain Splat requires a Terrain Layer, Surface or Unlit graph",
            node_id: source.id, code: "terrain_domain")
        end
        if conflict = @doc.parameters.find { |param| param.binding == TERRAIN }
          @diagnostics << CompileDiagnostic.new("error", "#{TERRAIN} is reserved for terrain inputs",
            node_id: conflict.node, code: "terrain_binding")
        end
      end

      # Keep the same trailing field in all variants, including those
      # where a quality switch disconnects the particle input.
      private def check_particle_inputs
        source = @doc.nodes.each_value.find { |node| node.type == "particle_info" } || return
        @particle = true
        if @terrain || !@doc.settings.domain.in?("surface", "unlit")
          @diagnostics << CompileDiagnostic.new("error", "Particle Info requires a Surface or Unlit graph without Terrain Splat",
            node_id: source.id, code: "particle_domain")
        end
        if conflict = @doc.parameters.find { |param| param.binding == PARTICLE }
          @diagnostics << CompileDiagnostic.new("error", "#{PARTICLE} is reserved for particle inputs",
            node_id: conflict.node, code: "particle_binding")
        end
      end

      private def check_inputs
        check_graph_validity
        check_terrain_inputs
        check_sky_inputs
        check_particle_inputs
        if @doc.settings.domain == "decal" && (conflict = @doc.parameters.find { |param| param.binding == PROJECTOR })
          @diagnostics << CompileDiagnostic.new("error", "#{PROJECTOR} is reserved for the decal projector",
            node_id: conflict.node, code: "projector_binding")
        end
      end

      def run : CompileResult
        check_inputs
        order = selected_order(topological_order)
        order.each do |id|
          @half_nodes << id if @doc.nodes[id].half_math?(@doc.settings.precision, @quality)
        end
        collect_reflection(order)
        fragments = partition_stages(order)
        collect_scene_inputs(order)
        assign_samplers(order.to_set)
        partition_lights(fragments)
        vertex_alu, vertex_samples = compute_costs(@vertex_order)
        # The baseline estimate includes one iteration. A chain shared
        # between the first light and the loop actually runs in both places.
        fragment_alu, tex_samples = compute_costs(fragments + (@loop_nodes & @late_nodes).to_a)
        tex_samples += @layer_maps.size
        fragment_alu += @layer_maps.size * 6
        count = @instance_stack.size
        fragment_alu += count + count * (count - 1) // 2 # enable tests and stable compare/swaps
        per_light_alu, per_light_samples = compute_costs(@loop_nodes.to_a)
        if fragments.any? { |id| coat_active?(@doc.nodes[id]) }
          # One additional GGX evaluation and Fresnel blend per light.
          per_light_alu += 48
          fragment_alu += 48
        end
        if @doc.settings.domain == "volume"
          vertex_alu += 45 # inverse basis
          fragment_alu = 55 + volume_steps * fragment_alu
          tex_samples = 1 + volume_steps * tex_samples
          per_light_alu *= volume_steps
          per_light_samples *= volume_steps
        end
        uniform_bytes = parameter_bytes
        # Include the worst-case projector path, even for shape previews.
        if @doc.settings.domain == "decal"
          uniform_bytes += PROJECTOR_SIZE * 16
          tex_samples += 1 # receiver depth
        end
        stats = ShaderStats.new(vertex_alu + fragment_alu, tex_samples + vertex_samples, uniform_bytes, @doc.variant_count, @doc.settings.variant_budget, vertex_alu, per_light_alu, per_light_samples, @half_nodes.size, vertex_samples, @branches)
        if stats.over_budget?
          @diagnostics << CompileDiagnostic.new("error",
            "Variant count #{stats.variant_count} exceeds budget #{stats.variant_budget}",
            backend: "Slang", code: "variant_budget")
        end
        entry = "#{camel_id(@id)}Fragment"
        slang = @diagnostics.any?(&.error?) ? "" : emit_slang(fragments, entry)
        if !@debug && !slang.empty? && @doc.settings.domain.in?("sprite", "post") && canvas_supported?(order)
          @canvas = true
          canvas = emit_slang(order, entry + "Canvas")
        end
        backends = evaluate_backends(slang, entry)
        CompileResult.new(@id, @doc.settings.domain, slang, entry, @uniforms, @textures, stats,
          @diagnostics, backends, @node_lines, @doc.settings.render_defaults, canvas, @canvas_lines, @canvas_animated, @vertex_entry, @inactive_textures, @texture_nodes, @interpolators, @reads_scene_color, @reads_scene_depth)
      end

      private def check_graph_validity : Nil
        reg = @doc.node_registry
        unless reg.domain?(@doc.settings.domain)
          @diagnostics << CompileDiagnostic.new("error", "Unknown domain #{@doc.settings.domain}", code: "unknown_domain")
        end
        @doc.nodes.keys.sort!.each do |nid|
          node = @doc.nodes[nid]
          unless reg.node?(node.type)
            @diagnostics << CompileDiagnostic.new("error", "Unknown node type #{node.type}", node_id: nid, code: "unknown_node_type")
          end
          if node.type == "vertex_interpolator" && (stage = node.inputs["stage"]?) && !stage.as_s?.in?("vertex", "pixel")
            @diagnostics << CompileDiagnostic.new("error", "Choose Vertex or Pixel for the interpolator.",
              node_id: nid, code: "interpolator_stage")
          end
          if node.type == "transform_dir" && (space = node.inputs["space"]?) && !space.as_s?.in?("world_to_tangent", "tangent_to_world")
            @diagnostics << CompileDiagnostic.new("error", "Choose tangent to world or world to tangent",
              node_id: nid, code: "invalid_direction_space")
          end
        end
        check_edges
        check_output_node
      end

      private def check_edges : Nil
        reg = @doc.node_registry
        ts = MaterialGraphNodes.type_system
        @doc.edges.each do |edge|
          fn = @doc.nodes[edge.from_node]?
          tn = @doc.nodes[edge.to_node]?
          unless fn && tn
            @diagnostics << CompileDiagnostic.new("error", "Edge references missing node", node_id: edge.to_node, code: "unknown_node")
            next
          end
          fspec = reg.node?(fn.type)
          tspec = reg.node?(tn.type)
          next unless fspec && tspec
          fp = fspec.output?(edge.from_port)
          tp = tspec.input?(edge.to_port)
          unless fp && tp
            @diagnostics << CompileDiagnostic.new("error", "Edge references unknown port", node_id: edge.to_node, code: "unknown_port")
            next
          end
          if ts.check(fp.data_type, tp.data_type).incompatible?
            @diagnostics << CompileDiagnostic.new("error",
              "Type mismatch: cannot connect #{fp.data_type} to #{tp.data_type}",
              node_id: edge.to_node, code: "type_mismatch")
          end
        end
      end

      private def check_output_node : Nil
        dom = @doc.node_registry.domain?(@doc.settings.domain) || return
        unless @doc.nodes.values.any? { |node| node.type == dom.output_node }
          @diagnostics << CompileDiagnostic.new("error",
            "Graph for domain #{@doc.settings.domain} is missing a #{dom.output_node} node",
            code: "missing_output")
        end
      end

      # Deterministic Kahn topological sort with lexicographic tie-breaking.
      private def topological_order : Array(String)
        indegree = {} of String => Int32
        adj = {} of String => Array(String)
        @doc.nodes.keys.sort!.each do |id|
          indegree[id] = 0
          adj[id] = [] of String
        end
        @doc.edges.each do |e|
          next unless indegree.has_key?(e.from_node) && indegree.has_key?(e.to_node)
          adj[e.from_node] << e.to_node
          indegree[e.to_node] += 1
        end
        ready = indegree.select { |_, deg| deg == 0 }.keys.sort!
        order = [] of String
        until ready.empty?
          cur = ready.shift
          order << cur
          adj[cur].sort!.each do |nxt|
            indegree[nxt] -= 1
            if indegree[nxt] == 0
              ready << nxt
              ready.sort!
            end
          end
        end
        if order.size < @doc.nodes.size
          cycle_nodes = (@doc.nodes.keys - order).sort!
          @diagnostics << CompileDiagnostic.new("error",
            "Cycle detected involving nodes: #{cycle_nodes.join(", ")}",
            node_id: cycle_nodes.first?, code: "cycle")
        end
        order
      end

      # Validate the entire graph first. Walk back from all sinks so detached
      # test chains remain inspectable and shared inputs survive if any active
      # consumer still needs them.
      private def selected_order(order : Array(String)) : Array(String)
        return order if @diagnostics.any?(&.error?) || !@doc.nodes.each_value.any?(&.branch_port)
        outgoing = @doc.edges.group_by(&.from_node)
        active = Set(String).new
        order.reverse_each do |id|
          if edges = outgoing[id]?
            needed = edges.any? do |edge|
              port = @doc.nodes[edge.to_node].branch_port(@quality)
              active.includes?(edge.to_node) && (!port || edge.to_port == port)
            end
            next unless needed
          end
          active << id
        end
        order.select { |id| active.includes?(id) }
      end

      # Detached nodes remain available for inspection, but must not
      # allocate an opaque capture or depth copy in the resulting game.
      private def collect_scene_inputs(order)
        return if @diagnostics.any?(&.error?)
        incoming = @doc.edges.group_by(&.to_node)
        sink = @doc.node_registry.domain(@doc.settings.domain).output_node
        live = Set(String).new
        order.reverse_each do |id|
          node = @doc.nodes[id]
          next unless node.type == sink || live.includes?(id)
          mark_scene_input(node)
          branch = node.branch_port(@quality)
          @branches[id] = branch if branch
          incoming[id]?.try &.each do |edge|
            live << edge.from_node unless branch && branch != edge.to_port
          end
        end
      end

      private def mark_scene_input(node)
        case node.type
        when "array_sample", "cube_sample", "volume_sample"
          owner = @edge_by_to[{node.id, "texture"}]?.try(&.from_node) || node.id
          unless @tex_by_node.has_key?(owner)
            @diagnostics << CompileDiagnostic.new("error", "Choose an atlas or assign the connected texture parameter.", node_id: node.id, code: "missing_atlas")
          end
        when "scene_color"
          @reads_scene_color = true unless @doc.settings.domain.in?("sprite", "post")
        when "depth_fade"
          @reads_scene_depth = true
          unless @doc.settings.blend.in?("blend", "additive")
            @diagnostics << CompileDiagnostic.new("error", "Depth Fade needs the opaque depth buffer. Choose Blend or Additive.",
              node_id: node.id, code: "depth_blend")
          end
        end
      end

      private def collect_interpolators(order)
        order.select { |id| @doc.nodes[id].interpolate? }.sort!.each_with_index do |id, slot|
          unless @doc.settings.domain.in?("surface", "unlit", "terrain_layer")
            @diagnostics << CompileDiagnostic.new("error", "Vertex Interpolator requires a Surface, Terrain Layer or Unlit graph.",
              node_id: id, code: "interpolator_domain")
            next
          end
          if slot >= MAX_INTERPOLATORS
            @diagnostics << CompileDiagnostic.new("error",
              "At most #{MAX_INTERPOLATORS} vertex interpolators per shader. Pack scalar values with Make Vec4 and Split Vector.",
              node_id: id, code: "interpolator_budget")
            next
          end
          @interpolators[id] = slot
        end
      end

      # Follow active edges backwards. A shared node has to run once per
      # stage. Detached chains stay in the fragment source for inspection.
      private def partition_stages(order : Array(String)) : Array(String)
        collect_interpolators(order)
        if @doc.settings.domain == "volume"
          @vertex_entry = "#{camel_id(@id)}Vertex"
          @reads_scene_depth = true
          3.times { |row| @interpolators["volume_basis_#{row}"] = row }
          return order
        end
        return order if @diagnostics.any?(&.error?) || !@doc.settings.domain.in?("surface", "unlit", "terrain_layer")
        kind = @doc.node_registry.domain(@doc.settings.domain).output_node
        output = @doc.nodes.values.find! { |node| node.type == kind }
        return order if @interpolators.empty? && !vertex_offset?(output)
        @vertex_entry = "#{camel_id(@id)}Vertex"
        outgoing = @doc.edges.group_by(&.from_node)
        vertices = Set(String).new
        pixels = Set(String).new
        order.reverse_each do |id|
          edges = outgoing[id]?
          pixels << id unless edges
          edges.try &.each do |edge|
            route_stage(id, edge, output, vertices, pixels)
          end
        end
        @vertex_order = order.select { |id| vertices.includes?(id) }
        @vertex_order.each { |id| check_vertex_node(@doc.nodes[id]) }
        order.select { |id| pixels.includes?(id) }
      end

      private def route_stage(id, edge, output, vertices, pixels)
        target = @doc.nodes[edge.to_node]
        return if (port = target.branch_port(@quality)) && edge.to_port != port
        direct = vertex_input?(target, output, edge)
        pixels << id if !direct && pixels.includes?(target.id)
        return unless direct || (vertices.includes?(target.id) && vertex_reads?(target, edge.to_port))
        vertices << id
        @vertex_channels[id] << edge.from_port if @doc.nodes[id].type.in?("layer_blend", "terrain_blend")
      end

      # A layer's height can displace the mesh even if its normal and albedo
      # need derivatives. Propagate only the requested channels and the mask.
      private def vertex_reads?(node, port)
        if node.type == "terrain_blend"
          return port == "weights" || @vertex_channels[node.id].includes?(port == "values" ? "value" : "rgb")
        end
        return true unless node.type == "layer_blend"
        return true if port.in?("mask", "height_a", "height_b", "height_strength")
        @vertex_channels[node.id].includes?(port.rpartition('_')[0])
      end

      private def vertex_input?(target, output, edge)
        @interpolators.has_key?(target.id) || (target == output && edge.to_port == (output.type == "terrain_layer_output" ? "height" : "world_offset"))
      end

      private def vertex_offset?(output)
        if output.type == "terrain_layer_output"
          return has_edge?(output.id, "height") || @param_by_port.has_key?({output.id, "height"}) ||
            MaterialGraphNodes.extract_float(output.inputs["height"]?, 0.5) != 0.5
        end
        return true if has_edge?(output.id, "world_offset") || @param_by_port.has_key?({output.id, "world_offset"})
        offset = MaterialGraphNodes.extract_floats(output.inputs["world_offset"]?, 3, [0.0, 0.0, 0.0])
        offset.any? { |axis| !axis.zero? }
      end

      private def check_vertex_node(node)
        return if node.type == "terrain_splat"
        if node.type.in?("texture_sample", "array_sample", "cube_sample", "volume_sample")
          owner = @edge_by_to[{node.id, "texture"}]?.try(&.from_node) || node.id
          if @tex_by_node.has_key?(owner)
            @vertex_samplers << owner
          else
            @diagnostics << CompileDiagnostic.new("error", "Vertex sampling requires an assigned texture or exposed texture parameter.",
              node_id: node.id, code: "vertex_texture")
          end
          return
        end
        spec = @doc.node_registry.node(node.type)
        return unless spec.slang_template || spec.texture_samples > 0 ||
                      node.type.in?("scene_light", "sum_lights", "indirect_light", "vertex_interpolator", "transform_dir", "uv_parallax", "parallax_occlusion",
                        "screen_uv", "facing", "scene_color", "depth_fade")
        @diagnostics << CompileDiagnostic.new("error",
          "#{spec.title} needs the fragment stage and cannot feed a vertex calculation. Use vertex attributes, parameters or procedural math.",
          node_id: node.id, code: "vertex_stage")
      end

      # In topological order, tag values that change with the current light.
      # A sum stops that dependency. Nodes downstream of a sum run after the
      # loop, and light-independent inputs (including textures) run before it.
      private def partition_lights(order)
        return if @diagnostics.any?(&.error?)
        return unless order.any? { |id| @doc.nodes[id].type.in?("scene_light", "sum_lights", "indirect_light") }
        inputs = Hash(String, Array(String)).new { |map, id| map[id] = [] of String }
        @doc.edges.each do |edge|
          branch = @doc.nodes[edge.to_node].branch_port(@quality)
          inputs[edge.to_node] << edge.from_node unless branch && edge.to_port != branch
        end
        varying, after = light_dependencies(order, inputs)
        schedule_lights(order, inputs, varying, after)
      end

      private def light_dependencies(order, inputs)
        varying = Set(String).new
        after = Set(String).new
        order.each do |id|
          node = @doc.nodes[id]
          if node.type.in?("scene_light", "sum_lights", "indirect_light") && !@doc.settings.domain.in?("surface", "unlit")
            @diagnostics << CompileDiagnostic.new("error", "Lighting nodes require a Surface or Unlit graph.",
              node_id: id, code: "lighting_domain")
          end
          after << id if inputs[id].any? { |src| after.includes?(src) }
          if node.type == "sum_lights"
            if after.includes?(id)
              @diagnostics << CompileDiagnostic.new("error", "Sum Lights cannot feed another Sum Lights. Combine their results after summing.",
                node_id: id, code: "nested_lights")
            end
            @sums << id
            after << id
          elsif node.type == "scene_light" || inputs[id].any? { |src| varying.includes?(src) }
            varying << id
          end
        end

        {varying, after}
      end

      private def schedule_lights(order, inputs, varying, after)
        # Only duplicate a chain if it also drives a first-light output.
        # Ignore inactive switch ports even when their sources are shared.
        @loop_nodes.concat(@sums)
        order.reverse_each do |id|
          if @loop_nodes.includes?(id)
            inputs[id].each { |src| @loop_nodes << src if varying.includes?(src) }
          end
          next if @sums.includes?(id) || (@loop_nodes.includes?(id) && !@late_nodes.includes?(id))
          @late_nodes << id if varying.includes?(id) || after.includes?(id)
          inputs[id].each { |src| @late_nodes << src if varying.includes?(src) }
        end
        @first_light = @late_nodes.any? { |id| @doc.nodes[id].type == "scene_light" }
      end

      private def emit_fragment_nodes(order, output, lines)
        order.each do |id|
          next if id == output || @loop_nodes.includes?(id) || @late_nodes.includes?(id)
          emit_node_code(@doc.nodes[id], lines)
        end
        emit_light_loop(order, lines) unless @sums.empty?
        if @first_light
          lines << "float3 mgDirection = float3(0.0);"
          lines << "float3 mgRadiance = float3(0.0);"
          lines << "float mgVisibility = 0.0;"
          lines << "float mgDirectional = 0.0;"
          lines << "if (garnetLightCount() > 0) {"
          lines << "    garnetLight(0, worldPos, mgDirection, mgRadiance);"
          lines << "    mgDirectional = garnetDirectional(0) ? 1.0 : 0.0;"
          lines << "    mgVisibility = garnetDirectional(0) ? garnetShadowPCSS(worldPos, worldN, mgDirection, input.position.xy) : 1.0;"
          lines << "}"
        end
        order.each do |id|
          emit_node_code(@doc.nodes[id], lines) if id != output && @late_nodes.includes?(id)
        end
      end

      private def emit_light_loop(order, lines)
        @sums.each { |id| lines << "float3 #{var_prefix(id)}_rgb = float3(0.0);" }
        lines << "bool mgShadowed = false;"
        lines << "for (int mgIndex = 0; mgIndex < garnetLightCount(); mgIndex++) {"
        lines << "    float3 mgDirection, mgRadiance;"
        lines << "    garnetLight(mgIndex, worldPos, mgDirection, mgRadiance);"
        lines << "    float mgDirectional = garnetDirectional(mgIndex) ? 1.0 : 0.0;"
        lines << "    float mgVisibility = 1.0;"
        lines << "    if (!mgShadowed && garnetDirectional(mgIndex)) {"
        lines << "        mgVisibility = garnetShadowPCSS(worldPos, worldN, mgDirection, input.position.xy);"
        lines << "        mgShadowed = true;"
        lines << "    }"
        body = [] of String
        order.each do |id|
          next unless @loop_nodes.includes?(id)
          node = @doc.nodes[id]
          if @sums.includes?(id)
            body << "// @node:#{id}"
            response = inp_expr(node, "response", "Vec3")
            shadow = inp_expr(node, "shadow", "Float")
            body << "#{var_prefix(id)}_rgb += #{response} * mgRadiance * lerp(1.0, mgVisibility, saturate(#{shadow}));"
          else
            emit_node_code(node, body)
          end
        end
        body.each { |line| lines << (line.starts_with?("// @node:") ? line : "    #{line}") }
        lines << "}"
      end

      private def collect_reflection(order : Array(String)) : Nil
        # Exposed inputs are part of the instance schema even when unused.
        offset = 0
        active = order.to_set
        @doc.parameters.sort_by(&.binding).each do |param|
          if param.data_type == "Texture2D"
            asset = extract_asset(param.default)
            texture = ReflectedTexture.new(param.binding, -1, asset, param.label, param.group)
            if active.includes?(param.node)
              @textures << texture
              @tex_by_node[param.node] = param.binding
            else
              @inactive_textures << texture
            end
          else
            stype = MaterialGraphNodes.slang_type(param.data_type)
            sz, align = slang_layout(stype)
            offset = align_to(offset, align)
            @uniforms << ReflectedUniform.new(param.binding, stype, param.data_type, offset, sz,
              param.default, param.label, param.group, param.minimum, param.maximum,
              param.toggle?, param.color?)
            @param_by_port[{param.node, param.port}] = param.binding
            offset += sz
          end
        end
        collect_layer_controls(offset) if @doc.settings.instance_layers? && @doc.settings.domain == "surface"
        collect_inline_textures(order)
      end

      private def collect_layer_controls(offset)
        output = @doc.nodes.values.find { |node| node.type == "surface_output" } || return
        @instance_stack = @doc.surface_layers(output).reverse!
        return if @instance_stack.empty?
        if @instance_stack.size > MaterialLayers::LIMIT
          @diagnostics << CompileDiagnostic.new("error", "Instance editing supports up to #{MaterialLayers::LIMIT} layers. Disable instance editing or reduce the stack.",
            node_id: output.id, code: "instance_layer_limit")
          return
        end
        if conflict = @doc.parameters.find { |param| MaterialLayers.control?(param.binding) || param.binding.starts_with?(MaterialLayers::INTERNAL) }
          @diagnostics << CompileDiagnostic.new("error", "Parameter #{conflict.binding} uses a reserved layer prefix",
            node_id: conflict.node, code: "instance_layer_binding")
          return
        end
        @instance_stack.each_with_index do |node, index|
          order = MaterialLayers.order_key(node.id)
          label = node.title.presence || node.id
          @uniforms << ReflectedUniform.new(order, "float", "Float", offset, 4, JSON::Any.new(index.to_f64), label, "Surface layers")
          @uniforms << ReflectedUniform.new(MaterialLayers.enabled_key(order), "float", "Float", offset + 4, 4, JSON::Any.new(true), "#{label} visible", "Surface layers", toggle: true)
          offset += 8
        end
        offset = align16(offset)
        @instance_stack.each do |layer|
          if slot = MaterialLayers::Slot.for(layer)
            offset = collect_layer_asset(layer, slot, offset)
          end
        end
      end

      private def collect_layer_asset(layer, slot, offset)
        %w[tint surface glow uv].each do |part|
          name = slot.field(part)
          @uniforms << ReflectedUniform.new(name, "float4", "Vec4", offset, 16, JSON.parse("[0,0,0,0]"), name, "Layer inputs")
          offset += 16
        end
        MaterialLayers::MAPS.first(slot.count).each do |part|
          name = slot.field(part)
          @textures << ReflectedTexture.new(name, -1, label: "#{layer.title || layer.id} · #{part}", group: "Layer inputs")
          @layer_maps[name] = {layer.id, part.in?("normal_map", "orm_map", "occlusion_map")}
        end
        offset
      end

      private def collect_inline_textures(order : Array(String)) : Nil
        order.sort.each do |nid|
          node = @doc.nodes[nid]
          next unless node.type == "texture_param" || @doc.node_registry.node?(node.type).try(&.input?("texture")).try(&.data_type) == "Texture2D"
          # A connected sampler already owns its texture binding. The local
          # asset is only a fallback if that wire is disconnected.
          next if @tex_by_node.has_key?(nid) || has_edge?(nid, "texture")
          asset = extract_asset(node.inputs["texture"]?)
          next if asset.empty?
          slot = "tex_#{sanitize(nid)}"
          @textures << ReflectedTexture.new(slot, -1, asset, node.title || slot)
          @tex_by_node[nid] = slot
        end
      end

      private def compute_costs(order : Array(String)) : Tuple(Int32, Int32)
        alu = 0
        tex = 0
        order.each do |nid|
          node = @doc.nodes[nid]? || next
          spec = @doc.node_registry.node?(node.type) || next
          if node.type == "color_ramp"
            ramp = MaterialColorRamp.new(node.inputs)
            cost = ramp.mode == "smooth" ? 7 : (ramp.mode == "constant" ? 2 : 4)
            alu += (ramp.stops.size - 1) * cost
          end
          alu += spec.alu_cost * node.noise_octaves
          alu += 28 if fog_active?(node) # distance and ground terms, excluding light scattering
          tex += spec.texture_samples
          if node.type == "parallax_occlusion"
            tex += node.occlusion_steps
            alu += node.occlusion_steps * 6
          end
        end
        {alu, tex}
      end

      # Keep existing mesh bakes usable, but never approximate missing mesh
      # inputs (depth, lighting, normals) on a canvas.
      private def canvas_supported?(order) : Bool
        unsupported = order.find do |id|
          node = @doc.nodes[id]
          node.type.in?("triplanar_sample", "parallax_occlusion", "uv_parallax", "transform_dir", "world_pos", "object_pos", "volume_uvw", "view_pos",
            "world_normal", "view_dir", "facing", "depth_fade", "fresnel") ||
            (node.type == "normal_sample" && @doc.settings.domain != "sprite")
        end
        if unsupported || @textures.size > 1
          reason = unsupported ? "#{@doc.nodes[unsupported].type} needs mesh inputs" : "Canvas supports one auxiliary texture"
          @diagnostics << CompileDiagnostic.new("warning", "Mesh preview only. #{reason}", node_id: unsupported, code: "canvas_unsupported")
          return false
        end
        true
      end

      private def emit_canvas_header(lines, entry)
        lines << "import garnet.draw2d;"
        emit_parameter_struct(lines)
        emit_helpers(lines)
        lines << "float garnetTime() { return parameters.mgCanvasState.x; }"
        lines << "float4 mg_straight(float4 c, bool premul) {"
        lines << "    if (premul && c.a > 0.0) c.rgb /= c.a;"
        lines << "    return c;"
        lines << "}"
        lines << "float4 mg_image(float2 uv) {"
        lines << "    float2 local = rotated() ? float2(1.0 - uv.y, uv.x) : uv;"
        lines << "    return mg_straight(sampleImage(draw.region.xy + local * draw.region.zw), premultiplied());"
        lines << "}"
        lines << "[shader(\"fragment\")]"
        lines << "float4 #{entry}(Varyings input) : SV_Target {"
        lines << "    float2 baseUV = input.maskcoord;"
      end

      private def canvas_output(node)
        rgb = inp_expr(node, "color", "Vec3")
        alpha = inp_expr(node, "alpha", "Float")
        # Unconnected ports preserve the image. Explicit graph connections
        # replace the corresponding channel, including sampled alpha.
        rgb = "sourcePixel.rgb * #{rgb}" unless has_edge?(node.id, "color")
        alpha = "sourcePixel.a * #{alpha}" unless has_edge?(node.id, "alpha")
        lines = [] of String
        if node.type == "sprite_output"
          rgb = sprite_light(node, rgb, lines)
          rgb = "(#{rgb}) + #{inp_expr(node, "emission", "Vec3")}"
        end
        lines.concat([
          "float4 sourcePixel = mg_image(baseUV);",
          "float alpha = saturate(#{alpha});",
          "float mode = parameters.mgCanvasState.y;",
          # A fullscreen pass can reuse an uncleared render target. Always
          # write a pixel, even for a hole in a cutout.
          "if (mode == 1.0 && alpha < parameters.mgCanvasState.z) return float4(0.0);",
          "if (mode < 2.0) alpha = 1.0;",
          "return finishDraw(float4((#{rgb}) * alpha, alpha), input);",
        ])
      end

      private def emit_slang(order : Array(String), entry : String) : String
        dom = @doc.node_registry.domain(@doc.settings.domain)
        vertex_lines = [] of String
        @emitting_vertex = true
        @vertex_order.each { |id| emit_node_code(@doc.nodes[id], vertex_lines) }
        @emitting_vertex = false
        @interpolators.each do |id, slot|
          next if dom.id == "volume"
          vertex_lines << "mgLink#{slot} = #{inp_expr(@doc.nodes[id], "in", "Vec4")};"
        end
        body_lines = [] of String
        out_node = @doc.nodes.values.find! { |node| node.type == dom.output_node }
        emit_fragment_nodes(order, out_node.id, body_lines)
        out_lines = @canvas ? canvas_output(out_node) : emit_domain_output(dom, out_node)
        source_lines = @canvas ? @canvas_lines : @node_lines

        lines = [] of String
        lines << "// Generated deterministically by Garnet MaterialGraphCompiler for #{@id}"
        lines << "// Domain: #{dom.id} | Blend: #{@doc.settings.blend} | Double-sided: #{@doc.settings.double_sided?}"
        if @canvas
          # Include time reads introduced by functions and custom nodes.
          @canvas_animated = body_lines.any?(&.matches?(/\bgarnetTime\s*\(/))
          emit_canvas_header(lines, entry)
        else
          emit_mesh_header(lines, dom, entry, vertex_lines, out_node)
        end
        append_nodes(lines, body_lines, source_lines)
        source_lines[out_node.id] = lines.size + 1
        out_lines.each { |line| lines << "    #{line}" }
        lines << "}"
        lines.join("\n") + "\n"
      end

      private def append_nodes(lines, body_lines, source_lines)
        body_lines.each do |line|
          if line.starts_with?("// @node:")
            source_lines[line.lchop("// @node:")] = lines.size + 1
          else
            lines << "    #{line}"
          end
        end
      end

      private def emit_vertex_inputs(lines, body)
        lines << "    float3 worldPos = input.worldPosition;"
        lines << "    float3 worldN = length(input.worldNormal) > 1e-4 ? normalize(input.worldNormal) : float3(0.0, 1.0, 0.0);"
        lines << "    float3 viewDir = normalize(garnetEyePosition() - worldPos);"
        lines << "    float2 baseUV = garnetBaseUV(input.texcoord);"
        append_nodes(lines, body, @node_lines)
      end

      private def link_params(direction)
        @interpolators.values.join do |slot|
          ", [[vk::location(#{FIRST_INTERPOLATOR + slot})]] #{direction}float4 mgLink#{slot} : TEXCOORD#{FIRST_INTERPOLATOR + slot}"
        end
      end

      private def vertex_signature(entry)
        args = "VertexInput mesh, uint instance : SV_VulkanInstanceID, uint vertexId : SV_VulkanVertexID"
        return "Varyings #{entry}(#{args}) {" if @interpolators.empty?
        # Slang assigns return values after explicit output parameters.
        # Declare the shared mesh fields first to preserve all pass locations.
        "void #{entry}(#{args}, out Varyings mgMesh#{link_params("out ")}) {"
      end

      private def volume_steps
        @quality == "low" ? 8 : 24
      end

      # Rasterize the box even when opaque geometry lies in front of the
      # exit face. The fragment program clips against the original depth.
      private def emit_volume_vertex(lines, entry)
        source = <<-SLANG
          [shader("vertex")]
          #{vertex_signature(entry)}
              mgMesh = meshVertex(mesh, instance, vertexId);
              mgMesh.position.z = 0.0;
              float4x4 model = draw.instanceParams.x > 0.5
                  ? transpose(float4x4(mesh.instanceCol0, mesh.instanceCol1, mesh.instanceCol2, mesh.instanceCol3))
                  : draw.models[instance];
              float3 x = mul(model, float4(1,0,0,0)).xyz;
              float3 y = mul(model, float4(0,1,0,0)).xyz;
              float3 z = mul(model, float4(0,0,1,0)).xyz;
              float det = dot(x, cross(y,z));
              float inv = abs(det) > 1e-12 ? 1.0 / det : 0.0;
              mgLink0 = float4(cross(y,z) * inv, 0.0);
              mgLink1 = float4(cross(z,x) * inv, 0.0);
              mgLink2 = float4(cross(x,y) * inv, 0.0);
          }
          SLANG
        source.each_line { |line| lines << line }
      end

      private def emit_vertex(lines, entry, body, output)
        return emit_volume_vertex(lines, entry) if output.type == "volume_output"
        # Time and Panner use the same built-in clock. Keep the vertex
        # expression in one function so node diagnostics point to one source.
        displaced = vertex_offset?(output)
        animated = displaced && body.any?(&.includes?("garnetTime()"))
        offset = if output.type == "terrain_layer_output"
                   "worldN * (#{inp_expr(output, "height", "Float")} - 0.5)"
                 else
                   inp_expr(output, "world_offset", "Vec3")
                 end
        if animated
          params = @interpolators.values.join { |slot| ", out float4 mgLink#{slot}" }
          lines << "float3 mgVertexOffset(Varyings input, float sampleTime#{params}) {"
          emit_vertex_inputs(lines, body.map(&.gsub("garnetTime()", "sampleTime")))
          lines << "    return #{offset};"
          lines << "}"
        end
        lines << %([shader("vertex")])
        lines << vertex_signature(entry)
        lines << "    Varyings input = meshVertex(mesh, instance, vertexId);"
        if animated
          current = @interpolators.values.join { |slot| ", mgLink#{slot}" }
          previous = @interpolators.values.join { |slot| ", mgUnused#{slot}" }
          @interpolators.each_value { |slot| lines << "    float4 mgUnused#{slot};" }
          lines << "    float3 offset = mgVertexOffset(input, garnetTime()#{current});"
          lines << "    float3 previousOffset = offset;"
          lines << "    if (draw.shadow.z == 3.0 && draw.environment[22].w != garnetTime())"
          lines << "        previousOffset = mgVertexOffset(input, draw.environment[22].w#{previous});"
        else
          emit_vertex_inputs(lines, body)
          lines << "    float3 offset = #{offset};" if displaced
        end
        emit_displacement(lines, animated) if displaced
        lines << (@interpolators.empty? ? "    return input;" : "    mgMesh = input;")
        lines << "}"
      end

      private def emit_displacement(lines, animated)
        lines << "    input.worldPosition += offset;"
        # Preserve the stock vertex path's skinning, outline and clip convention.
        lines << "    float4 delta = mul(draw.viewProjection, float4(offset, 0.0));"
        lines << "    input.currClip += delta;"
        # Match meshVertex's velocity branch. The previous camera can have
        # a different zoom or orientation, even for a constant world offset.
        prior = animated ? "previousOffset" : "offset"
        lines << "    input.prevClip += draw.shadow.z == 3.0 ? mul(draw.previousViewProjection, float4(#{prior}, 0.0)) : delta;"
        lines << "#if GARNET_VULKAN"
        lines << "    delta.y = -delta.y;"
        lines << "#endif"
        lines << "    input.position += delta;"
      end

      private def emit_mesh_header(lines, dom, entry, vertex_lines, out_node)
        dom.imports.each { |imp| lines << "import #{imp};" }
        lines << ""
        emit_parameter_struct(lines)
        emit_helpers(lines)
        emit_fragment_output(lines, out_node)
        @vertex_entry.try { |name| emit_vertex(lines, name, vertex_lines, out_node) }
        lines << "[shader(\"fragment\")]"
        lines << "float4 #{entry}(Varyings input, bool front : SV_IsFrontFace#{link_params("")}) : SV_Target {"
        lines << "    float3 worldPos = input.worldPosition;"
        lines << "    float3 worldN = length(input.worldNormal) > 1e-4 ? normalize(input.worldNormal) : float3(0.0, 1.0, 0.0);"
        lines << "    if (!front) worldN = -worldN;"
        emit_projector(lines) if dom.id == "decal"
        emit_volume_ray(lines) if dom.id == "volume"
        lines << "    float3 viewDir = normalize(garnetEyePosition() - worldPos);"
        lines << "    float2 baseUV = garnetBaseUV(input.texcoord);"
        emit_tangent_frame(lines) if @helpers.includes?("tangent_frame")
      end

      # Anchor the ray at the near plane for both perspective and orthographic
      # views. Its local direction is intentionally not normalized, so step
      # lengths remain in world units even on non-uniformly scaled boxes.
      private def emit_volume_ray(lines)
        source = <<-SLANG
          float2 ndc = input.position.xy * draw.sceneDepthParams.xy * 2.0 - 1.0;
          ndc.y *= draw.sceneDepthParams.w;
          float4 nearH = mul(draw.inverseViewProjection, float4(ndc, 0.0, 1.0));
          float3 rayStart = nearH.xyz / nearH.w;
          float3 ray = worldPos - rayStart;
          float rayEnd = length(ray);
          if (input.currClip.z < 0.0 || dot(input.worldNormal, ray) <= 0.0 || rayEnd <= 1e-6) discard;
          float3 rayDir = ray / rayEnd;
          float3 localDir = float3(dot(mgLink0.xyz,rayDir), dot(mgLink1.xyz,rayDir), dot(mgLink2.xyz,rayDir));
          float3 localStart = input.objectPosition - localDir * rayEnd;
          float3 side = step(float3(0.0), localDir) * 2.0 - 1.0;
          float3 entries = (-0.5 - side * localStart) / max(abs(localDir), float3(1e-8));
          float rayEntry = max(0.0, max(entries.x, max(entries.y, entries.z)));
          float depth = garnetSceneDepth(input.position.xy);
          float4 hit = mul(draw.inverseViewProjection, float4(ndc, depth, 1.0));
          if (abs(hit.w) > 1e-7) rayEnd = min(rayEnd, dot(hit.xyz / hit.w - rayStart, rayDir));
          if (rayEnd <= rayEntry) discard;
          float stepSize = (rayEnd - rayEntry) / #{volume_steps}.0;
          float transmission = 1.0;
          float3 accumulated = float3(0.0);
          for (int sampleIndex = 0; sampleIndex < #{volume_steps}; ++sampleIndex) {
              float distanceAlongRay = rayEntry + (float(sampleIndex) + 0.5) * stepSize;
              worldPos = rayStart + rayDir * distanceAlongRay;
              input.worldPosition = worldPos;
              input.objectPosition = localStart + localDir * distanceAlongRay;
              input.texcoord = float2(0.5 + input.objectPosition.x, 0.5 - input.objectPosition.y);
          SLANG
        source.each_line { |line| lines << "    #{line}" }
      end

      private def volume_output(node)
        density = inp_expr(node, "density", "Float")
        color = inp_expr(node, "base_color", "Vec3")
        emission = inp_expr(node, "emission", "Vec3")
        light = case @debug
                when :albedo   then color
                when :emission then emission
                when :uvs      then "float3(input.texcoord, 0.2)"
                when :normals  then "worldN * 0.5 + 0.5"
                else                "(#{color}) * garnetAmbient() + (#{emission})"
                end
        [
          "float opacity = 1.0 - exp(-max(0.0, #{density}) * stepSize);",
          "accumulated += transmission * opacity * (#{light});",
          "transmission *= 1.0 - opacity;",
          "}",
          "float coverage = 1.0 - transmission;",
          "return mg_output(accumulated / max(coverage, 1e-6), coverage);",
        ]
      end

      # A zero-filled tail keeps ordinary meshes and preview shapes on the
      # mesh path. A projector writes an affine inverse whose bottom right
      # element is one. Keep derivatives uniform until graph sampling ends.
      private def emit_projector(lines)
        source = <<-SLANG
          float mgDecalWeight = 1.0;
          if (parameters.#{PROJECTOR}[3].w > 0.5) {
              float d = garnetSceneDepth(input.position.xy);
              float2 ndc = input.position.xy * draw.sceneDepthParams.xy * 2.0 - 1.0;
              ndc.y *= draw.sceneDepthParams.w;
              float4 h = mul(draw.inverseViewProjection, float4(ndc, d, 1.0));
              worldPos = h.xyz / (abs(h.w) > 1e-6 ? h.w : 1.0);
              float3 localPos = (parameters.#{PROJECTOR}[0] * worldPos.x
                              + parameters.#{PROJECTOR}[1] * worldPos.y
                              + parameters.#{PROJECTOR}[2] * worldPos.z
                              + parameters.#{PROJECTOR}[3]).xyz;
              float4 forward = parameters.#{PROJECTOR}[4];
              float4 right = parameters.#{PROJECTOR}[5];
              float3 fades = parameters.#{PROJECTOR}[6].xyz;
              float3 n = cross(ddx(worldPos), ddyUp(worldPos));
              worldN = dot(n, n) > 1e-12 ? normalize(n) : forward.xyz;
              float alignment = dot(worldN, forward.xyz);
              float edge = max(abs(localPos.x), abs(localPos.y));
              mgDecalWeight = forward.w * smoothstep(right.w, min(right.w + max(fades.x, 0.001), 1.0), alignment);
              if (fades.y > 0.0005) mgDecalWeight *= 1.0 - smoothstep(0.5 - fades.y, 0.5, abs(localPos.z));
              if (fades.z > 0.0005) mgDecalWeight *= 1.0 - smoothstep(0.5 - fades.z, 0.5, edge);
              if (d >= 0.999999 || garnetClipped(worldPos) || max(edge, abs(localPos.z)) > 0.5) mgDecalWeight = 0.0;
              input.worldPosition = worldPos;
              input.worldNormal = worldN;
              input.objectPosition = localPos;
              float3 tangent = right.xyz - worldN * dot(worldN, right.xyz);
              input.worldTangent = dot(tangent, tangent) > 1e-6 ? float4(normalize(tangent), 1.0) : float4(0.0);
              input.texcoord = float2(0.5 + localPos.x, 0.5 - localPos.y);
              input.texcoord1 = input.texcoord;
              input.texcoord2 = input.texcoord;
              input.texcoord3 = input.texcoord;
          }
          SLANG
        source.each_line { |line| lines << "    #{line}" }
      end

      # Decode unit tangent and bitangent with the normal map helpers so
      # mirrored UVs and authored tangent handedness agree with Normal Sample.
      # The helpers return the normal when UVs collapse. In that case use
      # a stable orthogonal basis, even on meshes without UVs.
      private def emit_tangent_frame(lines)
        lines << "    bool mgHasTangent = dot(input.worldTangent.xyz, input.worldTangent.xyz) > 1e-8;"
        {"mgTangent" => "1.0, 0.5, 0.5", "mgBitangent" => "0.5, 1.0, 0.5"}.each do |name, axis|
          lines << "    float3 #{name} = mgHasTangent"
          lines << "        ? mappedNormalTangent(worldN, input.worldTangent, float3(#{axis}), 1.0)"
          lines << "        : mappedNormal(worldN, ddx(worldPos), ddy(worldPos), ddx(baseUV), ddy(baseUV), float3(#{axis}), 1.0);"
        end
        lines << "    if (abs(dot(mgTangent, worldN)) > 0.99) {"
        lines << "        float3 axis = abs(worldN.y) < 0.99 ? float3(0, 1, 0) : float3(0, 0, 1);"
        lines << "        mgTangent = normalize(cross(axis, worldN));"
        lines << "        mgBitangent = cross(worldN, mgTangent);"
        lines << "    }"
      end

      private def draw_state_field : String?
        return TERRAIN if @terrain
        PARTICLE if @particle
      end

      private def parameter_bytes
        uniform_bytes = align16(@uniforms.last?.try { |uniform| uniform.offset + uniform.size_bytes } || 0)
        uniform_bytes += 16 if draw_state_field
        uniform_bytes += 48 if @sky
        uniform_bytes
      end

      private def parameter_block?
        !draw_state_field.nil? || @sky || @canvas || @doc.settings.domain == "decal" || !@uniforms.empty?
      end

      private def emit_draw_fields(lines)
        lines << "    float4 #{SKY}[3];" if @sky
        lines << "    float4 mgCanvasState;" if @canvas
        if field = draw_state_field
          lines << "    float4 #{field};"
        end
        lines << "    float4 #{PROJECTOR}[#{PROJECTOR_SIZE}];" if @doc.settings.domain == "decal"
      end

      private def emit_parameter_struct(lines : Array(String)) : Nil
        return unless parameter_block?
        unless @instance_stack.empty?
          lines << "struct MGOverlay {"
          lines << "    float mask; float strength; float rank;"
          MaterialGraphNodes::LAYER_CHANNELS.each do |key, type|
            lines << "    #{MaterialGraphNodes.slang_type(type)} #{key};"
          end
          lines << "};"
        end
        struct_name = "#{pascal_id(@id)}Parameters"
        lines << "struct #{struct_name} {"
        @uniforms.each do |uniform|
          attrs = [] of String
          attrs << "[Color]" if uniform.color
          attrs << "[Toggle]" if uniform.toggle
          if (lo = uniform.minimum) && (hi = uniform.maximum)
            attrs << "[Range(#{lo}, #{hi})]"
          end
          # Slang escapes non-ASCII bytes as octal in reflection JSON.
          # MaterialBuild restores the original UTF-8 label from the graph.
          label = uniform.label.ascii_only? ? uniform.label : uniform.name
          attrs << "[Label(#{label.inspect})]"
          lines << "    #{attrs.join(" ")} #{uniform.slang_type} #{uniform.name};"
        end
        emit_draw_fields(lines)
        lines << "};"
        lines << "[[vk::binding(#{@canvas ? 4 : 9}, 0)]] ConstantBuffer<#{struct_name}> parameters;"
        lines << ""
      end

      # Mesh programs share the standard five texture slots on every backend.
      # Prefer the original layout so existing source keys stay valid.
      private def linear_sampler?(id, active)
        types = {"normal_sample", "parallax_occlusion"}
        return true if types.includes?(@doc.nodes[id].type)
        @doc.edges.any? do |edge|
          edge.from_node == id && edge.to_port == "texture" && active.includes?(edge.to_node) && types.includes?(@doc.nodes[edge.to_node].type)
        end
      end

      private def reserve_vertex_slots(linear, color)
        # Only the four physical map slots are visible to the vertex stage.
        # Allocate those first without changing reflection order.
        reserved = {} of String => Int32
        @vertex_samplers.each do |id|
          if slot = linear.shift? || color.delete(6)
            reserved[id] = slot
          else
            reason = @terrain ? "Terrain Splat reserves one vertex texture slot. Reduce vertex textures." : (@reads_scene_color ? "Scene Color leaves three vertex texture slots." : "Vertex sampling supports four distinct textures.")
            @diagnostics << CompileDiagnostic.new("error", reason,
              node_id: id, code: "vertex_texture_budget")
          end
        end
        reserved
      end

      private def sampler_budget
        reserved = [] of String
        reserved << "Scene Color" if @reads_scene_color
        reserved << "Terrain Splat" if @terrain
        ([(5 - reserved.size).to_s] + reserved).join(" plus ")
      end

      private def sampler_linear?(texture, node, active, reserved)
        if map = @layer_maps[texture.name]?
          return map[1]
        end
        reserved.has_key?(node) || linear_sampler?(node, active)
      end

      private def bind_sampler(name, node, slot)
        sampler = MaterialAssets::SAMPLERS[slot][0]
        if @layer_maps.has_key?(name)
          @layer_bindings[name] = sampler
        else
          @tex_by_node[node] = sampler
        end
      end

      private def assign_samplers(active : Set(String)) : Nil
        color = @reads_scene_color ? [0] : [0, 6]
        linear = @terrain ? [4, 3] : [4, 3, 5]
        @texture_nodes = @tex_by_node.invert
        @layer_maps.each { |name, map| @texture_nodes[name] = map[0] }
        reserved = reserve_vertex_slots(linear, color)
        @textures.map! do |tex|
          node = @texture_nodes[tex.name]
          data = sampler_linear?(tex, node, active, reserved)
          # Borrow from the far end to leave the other role's preferred slots free.
          slot = reserved[node]? || (data ? (linear.shift? || color.pop?) : (color.shift? || linear.pop?))
          if slot
            bind_sampler(tex.name, node, slot)
            override = data if data != slot.in?(3, 4, 5)
            tex.copy_with(binding: slot, linear_override: override)
          else
            limit = sampler_budget
            @diagnostics << CompileDiagnostic.new("error",
              "Mesh sampler limit reached (#{limit}). Share a Texture Parameter across samples or pack channels to fit #{tex.name}.",
              node_id: node, code: "texture_budget")
            tex
          end
        end
      end

      # Metal and Direct3D share one compiler family. Its half type maps
      # to MSL half and HLSL min16float. The other families must work without
      # Vulkan Float16 or optional GL extensions. Keep full-width uniforms,
      # varyings and node boundaries so a Full consumer never inherits half.
      private def emit_precision_types(lines)
        lines << "#if GARNET_METAL"
        lines << "typedef half MGHalf;"
        lines << "typedef half3 MGHalf3;"
        lines << "typedef half4 MGHalf4;"
        # The normal FP16 range stops at 2^-14. Smaller divisor guards
        # may flush to zero, depending on the device.
        lines << "static const MGHalf mgEpsilon = MGHalf(0.00006103515625);"
        lines << "#else"
        lines << "typedef float MGHalf;"
        lines << "typedef float3 MGHalf3;"
        lines << "typedef float4 MGHalf4;"
        lines << "static const MGHalf mgEpsilon = 1e-6;"
        lines << "#endif"
      end

      private def emit_helpers(lines : Array(String)) : Nil
        emit_precision_types(lines) unless @half_nodes.empty?
        return if @helpers.empty?
        emit_atlas_helpers(lines) if @helpers.includes?("atlas")
        emit_noise_helpers(lines) if @helpers.any?(&.starts_with?("noise_"))
        if @helpers.includes?("hsv")
          lines << "float3 mg_hsv_to_rgb(float3 c) {"
          lines << "    float3 p = abs(frac(c.xxx + float3(1.0, 2.0/3.0, 1.0/3.0)) * 6.0 - 3.0);"
          lines << "    return c.z * lerp(float3(1.0, 1.0, 1.0), saturate(p - 1.0), c.y);"
          lines << "}"
          lines << "float3 mg_rgb_to_hsv(float3 c) {"
          lines << "    float4 K = float4(0.0, -1.0/3.0, 2.0/3.0, -1.0);"
          lines << "    float4 p = lerp(float4(c.bg, K.wz), float4(c.gb, K.xy), step(c.b, c.g));"
          lines << "    float4 q = lerp(float4(p.xyw, c.r), float4(c.r, p.yzx), step(p.x, c.r));"
          lines << "    float d = q.x - min(q.w, q.y);"
          lines << "    return float3(abs(q.z + (q.w - q.y) / (6.0 * d + 1e-6)), d / (q.x + 1e-6), q.x);"
          lines << "}"
        end
        lines << ""
      end

      private def emit_noise_helpers(lines)
        lines << "float mg_hash21(float2 p, float seed, float period) {"
        lines << "    if (period < 0.0) return frac(sin(dot(p, float2(127.1, 311.7))) * 43758.5453);"
        lines << "    if (period > 0.0) p -= floor(p / period) * period;"
        lines << "    int3 k = int3(clamp(float3(p, floor(seed)), -16777216.0, 16777216.0));"
        lines << "    uint h = (uint(k.x) * 0x8da6b343u) ^ (uint(k.y) * 0xd8163841u) ^ (uint(k.z) * 0xcb1ab31fu);"
        lines << "    h = (h ^ (h >> 16)) * 0x7feb352du;"
        lines << "    h = (h ^ (h >> 15)) * 0x846ca68bu;"
        lines << "    return float(h >> 8) / 16777216.0;"
        lines << "}"
        if @helpers.includes?("noise_value")
          lines << "float mg_value_noise(float2 p, float seed, float period) {"
          lines << "    float2 i = floor(p); float2 f = frac(p); float2 u = f * f * (3.0 - 2.0 * f);"
          lines << "    return lerp(lerp(mg_hash21(i, seed, period), mg_hash21(i + float2(1.0, 0.0), seed, period), u.x), lerp(mg_hash21(i + float2(0.0, 1.0), seed, period), mg_hash21(i + float2(1.0, 1.0), seed, period), u.x), u.y);"
          lines << "}"
        end
        if @helpers.includes?("noise_perlin")
          lines << "float mg_gradient(float2 p, float2 d, float seed, float period) {"
          lines << "    float a = mg_hash21(p, seed, period) * 6.2831853;"
          lines << "    return dot(float2(cos(a), sin(a)), d);"
          lines << "}"
          lines << "float mg_perlin(float2 p, float seed, float period) {"
          lines << "    float2 i = floor(p), f = frac(p), x = float2(1,0), y = float2(0,1);"
          lines << "    float2 u = f*f*f*(f*(f*6.0-15.0)+10.0);"
          lines << "    float a = lerp(mg_gradient(i, f, seed, period), mg_gradient(i+x, f-x, seed, period), u.x);"
          lines << "    float b = lerp(mg_gradient(i+y, f-y, seed, period), mg_gradient(i+x+y, f-x-y, seed, period), u.x);"
          lines << "    return saturate(0.5 + 0.7071 * lerp(a, b, u.y));"
          lines << "}"
        end
        if @helpers.includes?("noise_voronoi")
          lines << "float2 mg_voronoi(float2 p, float seed, float period, float jitter) {"
          lines << "    float2 n = floor(p); float2 f = frac(p); float md = 8.0; float cid = 0.0;"
          lines << "    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {"
          lines << "        float2 g = float2(float(i), float(j));"
          lines << "        float h = mg_hash21(n + g, seed, period);"
          lines << "        float2 o = float2(h, frac(h * 17.3)) * jitter;"
          lines << "        float d = length(g + o - f);"
          lines << "        if (d < md) { md = d; cid = h; }"
          lines << "    }"
          lines << "    return float2(md, cid);"
          lines << "}"
        end
      end

      private def emit_node_code(node : MaterialGraphNode, lines : Array(String)) : Nil
        lines << "// @node:#{node.id}"
        v = var_prefix(node.id)
        if node.type == "vertex_interpolator"
          value = node.interpolate? ? "mgLink#{@interpolators[node.id]}" : inp_expr(node, "in", "Vec4")
          lines << "float4 #{v}_out = #{value};"
          return
        end
        if custom = @doc.node_registry.node?(node.type).try(&.slang_template)
          lines << custom.gsub("$id", v)
          return
        end
        if port = node.branch_port(@quality)
          lines << "float4 #{v}_out = #{inp_expr(node, port, "Vec4")};"
          return
        end
        emit_constant_node(node, v, lines) ||
          emit_math_node(node, v, lines) ||
          emit_vector_node(node, v, lines) ||
          emit_texture_uv_node(node, v, lines) ||
          emit_scene_noise_node(node, v, lines) ||
          emit_blend_function_node(node, v, lines)
      end

      private def emit_constant_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        case node.type
        when "float" then lines << "float #{v}_value = #{inp_expr(node, "value", "Float")};"
        when "vec2"  then lines << "float2 #{v}_value = #{inp_expr(node, "value", "Vec2")};"
        when "vec3"  then lines << "float3 #{v}_value = #{inp_expr(node, "value", "Vec3")};"
        when "vec4"  then lines << "float4 #{v}_value = #{inp_expr(node, "value", "Vec4")};"
        when "bool"  then lines << "bool #{v}_value = #{inp_expr(node, "value", "Bool")};"
        when "color"
          lines << "float4 #{v}_rgba = #{inp_expr(node, "value", "Color")};"
          lines << "float3 #{v}_rgb = #{v}_rgba.rgb;"
          lines << "float #{v}_a = #{v}_rgba.a;"
        when "texture_param"
          lines << "// texture parameter #{node.id}"
        else
          return false
        end
        true
      end

      UNARY_MATH_OPS = {
        "sqrt"      => "sqrt(max($x, 0.0))",
        "abs"       => "abs($x)",
        "neg"       => "(-($x))",
        "floor"     => "floor($x)",
        "ceil"      => "ceil($x)",
        "fract"     => "frac($x)",
        "sin"       => "sin($x)",
        "cos"       => "cos($x)",
        "tan"       => "tan($x)",
        "saturate"  => "saturate($x)",
        "one_minus" => "(1.0 - $x)",
        "exp"       => "exp($x)",
        "log"       => "log(max($x, 1e-6))",
      }

      BINARY_MATH_OPS = {
        "add"   => {"a", "b", "($a + $b)"},
        "sub"   => {"a", "b", "($a - $b)"},
        "mul"   => {"a", "b", "($a * $b)"},
        "div"   => {"a", "b", "($a / max($b, 1e-6))"},
        "pow"   => {"base", "exp", "pow(max($a, 0.0), $b)"},
        "mod"   => {"a", "b", "fmod($a, max($b, 1e-6))"},
        "atan2" => {"y", "x", "atan2($a, $b)"},
        "min"   => {"a", "b", "min($a, $b)"},
        "max"   => {"a", "b", "max($a, $b)"},
      }

      # Only rewrite the compiler's literal constants, before substituting
      # any user values. Untyped floats would widen mixed expressions.
      private def half_template(template)
        template.gsub(/\b(1e-6|0\.0|1\.0)\b/) { |value| value == "1e-6" ? "mgEpsilon" : "MGHalf(#{value})" }
      end

      private def emit_math_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        if tmpl = UNARY_MATH_OPS[node.type]?
          tmpl = half_template(tmpl) if @half_nodes.includes?(node.id)
          lines << "float #{v}_out = #{tmpl.gsub("$x", inp_expr(node, "x", "Float"))};"
          return true
        end
        if bin = BINARY_MATH_OPS[node.type]?
          pa, pb, tmpl = bin
          tmpl = half_template(tmpl) if @half_nodes.includes?(node.id)
          expr = tmpl.gsub("$a", inp_expr(node, pa, "Float")).gsub("$b", inp_expr(node, pb, "Float"))
          lines << "float #{v}_out = #{expr};"
          return true
        end
        emit_interp_math_node(node, v, lines)
      end

      private def emit_interp_math_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        case node.type
        when "clamp"
          lines << "float #{v}_out = clamp(#{inp_expr(node, "x", "Float")}, #{inp_expr(node, "min", "Float")}, #{inp_expr(node, "max", "Float")});"
        when "smoothstep"
          lines << "float #{v}_out = smoothstep(#{inp_expr(node, "edge0", "Float")}, #{inp_expr(node, "edge1", "Float")}, #{inp_expr(node, "x", "Float")});"
        when "step"
          lines << "float #{v}_out = step(#{inp_expr(node, "edge", "Float")}, #{inp_expr(node, "x", "Float")});"
        when "remap"
          x = inp_expr(node, "x", "Float")
          i0 = inp_expr(node, "in_min", "Float")
          i1 = inp_expr(node, "in_max", "Float")
          o0 = inp_expr(node, "out_min", "Float")
          o1 = inp_expr(node, "out_max", "Float")
          guard = @half_nodes.includes?(node.id) ? "mgEpsilon" : "1e-6"
          lines << "float #{v}_out = lerp(#{o0}, #{o1}, (#{x} - #{i0}) / max(#{i1} - #{i0}, #{guard}));"
        when "lerp"
          lines << "float4 #{v}_out = lerp(#{inp_expr(node, "a", "Vec4")}, #{inp_expr(node, "b", "Vec4")}, #{inp_expr(node, "t", "Float")});"
        else
          return false
        end
        true
      end

      private def emit_vector_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        emit_vector_construct_node(node, v, lines) || emit_vector_ops_node(node, v, lines)
      end

      private def emit_vector_construct_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        case node.type
        when "make_vec2"
          lines << "float2 #{v}_out = float2(#{inp_expr(node, "x", "Float")}, #{inp_expr(node, "y", "Float")});"
        when "make_vec3"
          lines << "float3 #{v}_out = float3(#{inp_expr(node, "x", "Float")}, #{inp_expr(node, "y", "Float")}, #{inp_expr(node, "z", "Float")});"
        when "make_vec4"
          lines << "float4 #{v}_out = float4(#{inp_expr(node, "x", "Float")}, #{inp_expr(node, "y", "Float")}, #{inp_expr(node, "z", "Float")}, #{inp_expr(node, "w", "Float")});"
        when "split_vec"
          lines << "float4 #{v}_src = #{inp_expr(node, "in", "Vec4")};"
          lines << "float #{v}_x = #{v}_src.x; float #{v}_y = #{v}_src.y; float #{v}_z = #{v}_src.z; float #{v}_w = #{v}_src.w;"
        when "swizzle"
          value = node.inputs["mask"]?
          mask = MaterialGraphNodes.swizzle_mask(value)
          if value && !value.as_s?.try(&.matches?(/\A[xyzwrgba]{1,4}\z/i))
            @diagnostics << CompileDiagnostic.new("warning", "Use 1–4 channels from XYZW or RGBA. Using #{mask}.",
              node_id: node.id, code: "invalid_swizzle")
          end
          lines << "float4 #{v}_out = (#{inp_expr(node, "in", "Vec4")}).#{mask};"
        else
          return false
        end
        true
      end

      private def emit_vector_ops_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        case node.type
        when "dot"       then lines << "float #{v}_out = dot(#{inp_expr(node, "a", "Vec3")}, #{inp_expr(node, "b", "Vec3")});"
        when "cross"     then lines << "float3 #{v}_out = cross(#{inp_expr(node, "a", "Vec3")}, #{inp_expr(node, "b", "Vec3")});"
        when "normalize" then lines << "float3 #{v}_out = normalize(#{inp_expr(node, "in", "Vec3")});"
        when "length"    then lines << "float #{v}_out = length(#{inp_expr(node, "in", "Vec3")});"
        when "distance"  then lines << "float #{v}_out = distance(#{inp_expr(node, "a", "Vec3")}, #{inp_expr(node, "b", "Vec3")});"
        when "reflect"   then lines << "float3 #{v}_out = reflect(#{inp_expr(node, "i", "Vec3")}, #{inp_expr(node, "n", "Vec3")});"
        when "refract"   then lines << "float3 #{v}_out = refract(#{inp_expr(node, "i", "Vec3")}, #{inp_expr(node, "n", "Vec3")}, #{inp_expr(node, "eta", "Float")});"
        when "transform_dir"
          emit_direction(node, v, lines)
        else
          return false
        end
        true
      end

      private def emit_direction(node, v, lines)
        @helpers << "tangent_frame"
        space = node.inputs["space"]?.try(&.as_s?) || "tangent_to_world"
        lines << "float3 #{v}_d = #{inp_expr(node, "dir", "Vec3")};"
        lines << "#{v}_d *= rsqrt(max(dot(#{v}_d, #{v}_d), 1e-20));"
        case space
        when "world_to_tangent"
          lines << "float3 #{v}_out = float3(dot(#{v}_d, mgTangent), dot(#{v}_d, mgBitangent), dot(#{v}_d, worldN));"
        when "tangent_to_world"
          lines << "float3 #{v}_out = mgTangent * #{v}_d.x + mgBitangent * #{v}_d.y + worldN * #{v}_d.z;"
        end
      end

      private def uv_expr(node : MaterialGraphNode) : String
        has_edge?(node.id, "uv") ? inp_expr(node, "uv", "Vec2") : "baseUV"
      end

      private def emit_texture_uv_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        emit_texture_sample_node(node, v, lines) || emit_uv_transform_node(node, v, lines)
      end

      private def emit_texture_sample_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        case node.type
        when "texture_sample"
          tex = texture_name_for(node)
          uv = uv_expr(node)
          sample = if @emitting_vertex
                     "#{tex}.SampleLevel(#{uv}, 0.0)"
                   elsif @canvas
                     if @tex_by_node.has_key?(node.id) || has_edge?(node.id, "texture")
                       "mg_straight(sampleAux(#{uv}), parameters.mgCanvasState.w > 0.0)"
                     else
                       "mg_image(#{uv})"
                     end
                   else
                     "#{tex}.Sample(#{uv})"
                   end
          emit_sample_outputs(lines, v, sample)
        when "array_sample", "volume_sample", "cube_sample"
          emit_atlas(node, v, lines)
        when "normal_sample"
          emit_normal_sample(node, v, lines)
        when "parallax_occlusion"
          emit_occlusion(node, v, lines)
        when "triplanar_sample"
          emit_triplanar(node, v, lines)
        else
          return false
        end
        true
      end

      # Explicit level zero keeps neighboring cells out of the filter footprint.
      # Match CubeMapData and cubeAtlasUV in the reflection probe shader.
      private def emit_atlas_helpers(lines)
        lines.concat(<<-SLANG.lines)
          float2 mg_cell(float2 uv, float slice, float2 grid, float2 size) {
              float i = clamp(floor(slice), 0.0, grid.x * grid.y - 1.0);
              float y = floor(i / grid.x);
              float2 margin = 0.5 * saturate(grid / size);
              return (float2(i - y * grid.x, y) + clamp(uv, margin, 1.0 - margin)) / grid;
          }
          SLANG
        return unless @helpers.includes?("cube_atlas")
        lines.concat(<<-SLANG.lines)
          float2 mg_cubeUV(float3 d, float2 size) {
              float3 a = abs(d);
              float axis = max(a.x, max(a.y, a.z));
              float3 face;
              if (a.x == axis) face = d.x >= 0 ? float3(-d.z,-d.y,0) : float3(d.z,-d.y,1);
              else if (a.y == axis) face = d.y >= 0 ? float3(d.x,d.z,2) : float3(d.x,-d.z,3);
              else face = d.z >= 0 ? float3(d.x,-d.y,4) : float3(-d.x,-d.y,5);
              return mg_cell(0.5 + face.xy * (0.5 / max(axis, 1e-6)), face.z, float2(3,2), size);
          }
          SLANG
      end

      private def atlas_read(tex, uv)
        return "#{tex}.SampleLevel(#{uv}, 0.0)" unless @canvas
        "mg_straight(auxImage.SampleLevel(draw.target.z != 0.0 ? float2(#{uv}.x, 1.0 - #{uv}.y) : #{uv}, 0.0), parameters.mgCanvasState.w > 0.0)"
      end

      private def emit_atlas(node, v, lines)
        @helpers << "atlas"
        tex = texture_name_for(node)
        size = @canvas ? "float2(imageSize(auxImage))" : "textureExtent(#{tex})"
        lines << "float2 #{v}_size = #{size};"
        if node.type == "cube_sample"
          @helpers << "cube_atlas"
          lines << "float2 #{v}_uv = mg_cubeUV(#{inp_expr(node, "direction", "Vec3")}, #{v}_size);"
        else
          cols = inp_expr(node, "columns", "Float")
          rows = inp_expr(node, "rows", "Float")
          lines << "float2 #{v}_grid = clamp(floor(float2(#{cols}, #{rows})), float2(1.0), #{v}_size);"
          if node.type == "volume_sample"
            lines << "float3 #{v}_uvw = saturate(#{inp_expr(node, "uvw", "Vec3")});"
            lines << "float #{v}_z = #{v}_uvw.z * (#{v}_grid.x * #{v}_grid.y - 1.0);"
            lines << "float2 #{v}_uv = mg_cell(#{v}_uvw.xy, #{v}_z, #{v}_grid, #{v}_size);"
            lines << "float2 #{v}_next = mg_cell(#{v}_uvw.xy, floor(#{v}_z) + 1.0, #{v}_grid, #{v}_size);"
          else
            lines << "float2 #{v}_uv = mg_cell(#{uv_expr(node)}, #{inp_expr(node, "index", "Float")}, #{v}_grid, #{v}_size);"
          end
        end
        sample = atlas_read(tex, "#{v}_uv")
        sample = "lerp(#{sample}, #{atlas_read(tex, "#{v}_next")}, frac(#{v}_z))" if node.type == "volume_sample"
        emit_sample_outputs(lines, v, sample)
      end

      private def emit_sample_outputs(lines, v, sample)
        lines << "float4 #{v}_rgba = #{sample};"
        lines << "float3 #{v}_rgb = #{v}_rgba.rgb;"
        lines << "float #{v}_r = #{v}_rgba.r; float #{v}_g = #{v}_rgba.g; float #{v}_b = #{v}_rgba.b; float #{v}_a = #{v}_rgba.a;"
      end

      private def emit_normal_sample(node, v, lines)
        tex = texture_name_for(node)
        str = inp_expr(node, "strength", "Float")
        uv = uv_expr(node)
        sample = if @canvas
                   tex == "base" ? "mg_image(#{uv})" : "mg_straight(sampleAux(#{uv}), parameters.mgCanvasState.w > 0.0)"
                 else
                   "#{tex}.Sample(#{uv})"
                 end
        lines << "float3 #{v}_raw = #{sample}.xyz;"
        if @doc.settings.domain == "sprite"
          lines << "float3 #{v}_axis = (#{v}_raw * 2.0 - 1.0) * float3(#{str}, #{str}, 1.0);"
          lines << "float3 #{v}_normal = dot(#{v}_axis, #{v}_axis) > 1e-12 ? normalize(#{v}_axis) : float3(0.0, 0.0, 1.0);"
        else
          lines << "float3 #{v}_normal = dot(input.worldTangent.xyz, input.worldTangent.xyz) > 1e-8 ? mappedNormalTangent(worldN, input.worldTangent, #{v}_raw, #{str}) : mappedNormal(worldN, ddx(worldPos), ddy(worldPos), ddx(#{uv}), ddy(#{uv}), #{v}_raw, #{str});"
        end
      end

      private def emit_triplanar(node : MaterialGraphNode, v : String, lines : Array(String)) : Nil
        tex = texture_name_for(node)
        pos = has_edge?(node.id, "pos") ? inp_expr(node, "pos", "Vec3") : "worldPos"
        nrm = has_edge?(node.id, "normal") ? inp_expr(node, "normal", "Vec3") : "worldN"
        sc = inp_expr(node, "scale", "Float")
        bl = inp_expr(node, "blend", "Float")
        lines << "float3 #{v}_w = pow(abs(#{nrm}), #{bl}); #{v}_w /= max(#{v}_w.x + #{v}_w.y + #{v}_w.z, 1e-5);"
        lines << "float4 #{v}_rgba = #{tex}.Sample((#{pos}).zy * #{sc}) * #{v}_w.x + #{tex}.Sample((#{pos}).xz * #{sc}) * #{v}_w.y + #{tex}.Sample((#{pos}).xy * #{sc}) * #{v}_w.z;"
        lines << "float3 #{v}_rgb = #{v}_rgba.rgb;"
      end

      # Use explicit gradients from the undisplaced UVs. Neighboring fragments
      # may leave the march on different iterations, invalidating implicit LOD.
      private def emit_occlusion(node, v, lines)
        tex = texture_name_for(node)
        flag = {"metallicRoughnessMap" => "x", "normalMap" => "y", "occlusionMap" => "z"}[tex]?
        lines << "float2 #{v}_out = #{uv_expr(node)};"
        lines << "float #{v}_hit_depth = 0.0;"
        unless flag
          @diagnostics << CompileDiagnostic.new("warning", "Choose a height map to displace UVs", node_id: node.id, code: "missing_height_map")
          return
        end
        @helpers << "tangent_frame"
        view = has_edge?(node.id, "view") ? inp_expr(node, "view", "Vec3") : "viewDir"
        channel = MaterialGraphNode::HEIGHT_CHANNELS[node.height_channel]
        steps = node.occlusion_steps
        lines << "{"
        lines << "    float3 eye = #{view};"
        lines << "    eye *= rsqrt(max(dot(eye, eye), 1e-20));"
        lines << "    float2 ray = float2(dot(eye, mgTangent), dot(eye, mgBitangent)) * (#{inp_expr(node, "depth", "Float")} / max(abs(dot(eye, worldN)), 0.15));"
        lines << "    float flag = draw.mapFlags.#{flag};"
        lines << "    float2 startUV = orientedUV(#{v}_out, flag);"
        lines << "    float2 gradX = ddx(startUV), gradY = ddy(startUV);"
        lines << "    if (flag != 0.0) {"
        lines << "        float previous = 1.0 - #{tex}.SampleGrad(startUV, gradX, gradY).#{channel};"
        lines << "        for (int layer = 1; layer <= #{steps} && previous > 0.0; ++layer) {"
        lines << "            float t = float(layer) / #{steps}.0;"
        lines << "            float2 probe = orientedUV(#{v}_out - ray * t, flag);"
        lines << "            float gap = 1.0 - #{tex}.SampleGrad(probe, gradX, gradY).#{channel} - t;"
        lines << "            if (gap <= 0.0) {"
        lines << "                #{v}_hit_depth = (float(layer - 1) + previous / (previous - gap)) / #{steps}.0;"
        lines << "                break;"
        lines << "            }"
        lines << "            previous = gap;"
        lines << "        }"
        lines << "        #{v}_out -= ray * #{v}_hit_depth;"
        lines << "    }"
        lines << "}"
      end

      private def emit_uv_transform_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        case node.type
        when "uv_coords"        then lines << "float2 #{v}_uv = baseUV;"
        when "uv_tiling_offset" then lines << "float2 #{v}_out = (#{uv_expr(node)}) * #{inp_expr(node, "tiling", "Vec2")} + #{inp_expr(node, "offset", "Vec2")};"
        when "uv_rotate"
          ang = inp_expr(node, "angle", "Float")
          cen = inp_expr(node, "center", "Vec2")
          lines << "float2 #{v}_d = (#{uv_expr(node)}) - (#{cen}); float #{v}_c = cos(#{ang}); float #{v}_s = sin(#{ang});"
          lines << "float2 #{v}_out = float2(#{v}_d.x * #{v}_c - #{v}_d.y * #{v}_s, #{v}_d.x * #{v}_s + #{v}_d.y * #{v}_c) + (#{cen});"
        when "uv_parallax"
          @helpers << "tangent_frame"
          view = has_edge?(node.id, "view") ? inp_expr(node, "view", "Vec3") : "viewDir"
          lines << "float3 #{v}_view = #{view};"
          lines << "#{v}_view *= rsqrt(max(dot(#{v}_view, #{v}_view), 1e-20));"
          lines << "float2 #{v}_slope = float2(dot(#{v}_view, mgTangent), dot(#{v}_view, mgBitangent));"
          lines << "float2 #{v}_out = (#{uv_expr(node)}) - #{v}_slope * ((#{inp_expr(node, "height", "Float")} - 0.5) * #{inp_expr(node, "depth", "Float")});"
        when "panner"
          t = has_edge?(node.id, "time") ? inp_expr(node, "time", "Float") : "garnetTime()"
          lines << "float2 #{v}_out = (#{uv_expr(node)}) + #{inp_expr(node, "speed", "Vec2")} * #{t};"
        else
          return false
        end
        true
      end

      # Screen coordinates are top-left on every backend. GL has a
      # bottom-left pixel origin and stores render targets bottom-up.
      SCREEN_UV = "orientedUV(input.position.xy * draw.sceneDepthParams.xy, -draw.sceneDepthParams.w)"

      SCENE_CONST_NODES = {
        "sky_direction" => <<-SLANG,
          float2 $v_plane = (baseUV - 0.5) * float2(2.0, -2.0);
          float3 $v_ray = float3($v_plane, -1.0);
          if (parameters.#{SKY}[2].w > 0.5) {
              $v_ray = parameters.#{SKY}[2].xyz + $v_plane.x * parameters.#{SKY}[0].xyz + $v_plane.y * parameters.#{SKY}[1].xyz;
          }
          float3 $v_direction = normalize($v_ray);
          float $v_height = $v_direction.y;
          float $v_angle = dot($v_ray.xz, $v_ray.xz) > 0.0 ? atan2($v_ray.x, -$v_ray.z) : 0.0;
          float2 $v_uv = float2(0.5 + $v_angle * 0.1591549431, 0.5 - asin(clamp($v_height, -1.0, 1.0)) * 0.3183098862);
          SLANG
        "particle_info" => <<-SLANG,
          float4 $v_state = parameters.#{PARTICLE};
          if ($v_state.w == 0.0) $v_state = float4(frac(garnetTime()), 0.5, 1.0, 1.0);
          bool $v_batched = $v_state.w >= 5.0;
          if ($v_batched) $v_state.xy = input.texcoord1;
          float2 $v_uv = $v_batched ? input.texcoord2 : baseUV;
          float $v_age = $v_state.x;
          float $v_remaining = 1.0 - $v_age;
          float $v_seed = $v_state.y;
          float $v_intensity = $v_state.z;
          float $v_kind = $v_state.w - 1.0;
          SLANG
        "time"           => "float $v_time = garnetTime(); float $v_sin_time = sin($v_time); float $v_cos_time = cos($v_time);",
        "scene_light"    => "float3 $v_direction = mgDirection; float $v_ndotl = saturate(dot(worldN, mgDirection)); float3 $v_radiance = mgRadiance; float $v_visibility = mgVisibility; float $v_directional = mgDirectional;",
        "indirect_light" => "float3 $v_rgb = garnetIndirect(input);",
        "world_pos"      => "float3 $v_xyz = worldPos;",
        "volume_uvw"     => "float3 $v_out = input.objectPosition + 0.5;",
        "object_pos"     => "float3 $v_xyz = input.objectPosition;",
        "view_pos"       => "float3 $v_xyz = garnetEyePosition();",
        "world_normal"   => "float3 $v_xyz = worldN;",
        "view_dir"       => "float3 $v_xyz = viewDir;",
        "vertex_color"   => "float4 $v_rgba = input.vertexColor; float3 $v_rgb = $v_rgba.rgb; float $v_a = $v_rgba.a;",
        "screen_uv"      => "float2 $v_uv = #{SCREEN_UV};",
        "facing"         => "bool $v_is_front = front; float $v_front = front ? 1.0 : -1.0;",
      }

      private def emit_scene_noise_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        if @canvas && node.type == "screen_uv"
          lines << "float2 #{v}_uv = input.maskcoord;"
          return true
        end
        if @canvas && node.type == "vertex_color"
          lines << "float4 #{v}_rgba = input.lightColor; float3 #{v}_rgb = #{v}_rgba.rgb; float #{v}_a = #{v}_rgba.a;"
          return true
        end
        if tmpl = SCENE_CONST_NODES[node.type]?
          tmpl.gsub("$v", v).each_line { |line| lines << line }
          return true
        end
        emit_scene_dynamic_node(node, v, lines) || emit_noise_node(node, v, lines)
      end

      private def scene_color_sample(node)
        if @doc.settings.domain.in?("sprite", "post")
          return "#{@canvas ? "mg_image" : "base.Sample"}(#{uv_expr(node)})"
        end
        custom = has_edge?(node.id, "uv") || @param_by_port.has_key?({node.id, "uv"}) || node.inputs.has_key?("uv")
        uv = custom ? inp_expr(node, "uv", "Vec2") : SCREEN_UV
        "emissiveMap.Sample(orientedUV(#{uv}, draw.mapFlags.w))"
      end

      private def emit_scene_dynamic_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        case node.type
        when "fresnel"
          n = has_edge?(node.id, "normal") ? inp_expr(node, "normal", "Vec3") : "worldN"
          vd = has_edge?(node.id, "view") ? inp_expr(node, "view", "Vec3") : "viewDir"
          lines << "float #{v}_out = pow(1.0 - saturate(dot(normalize(#{n}), normalize(#{vd}))), #{inp_expr(node, "power", "Float")});"
        when "depth_fade" then lines << "float #{v}_out = garnetSoftFade(input.position.xy, worldPos, #{inp_expr(node, "distance", "Float")});"
        when "scene_color"
          lines << "float3 #{v}_rgb = #{scene_color_sample(node)}.rgb;"
        else return false
        end
        true
      end

      private def emit_lattice_noise(node, v, lines)
        @helpers << node.type
        scale = inp_expr(node, "scale", "Float")
        seed = inp_expr(node, "seed", "Float")
        if node.noise_pattern == "tile"
          scale = "clamp(floor(abs(#{scale}) + 0.5), 1.0, 65536.0)"
          period = scale
        else
          period = node.noise_pattern == "legacy" ? "-1.0" : "0.0"
        end
        lines << "float2 #{v}_p = (#{uv_expr(node)}) * #{scale};"
        lines << "float #{v}_period = #{period};"
        args = "#{v}_p, #{seed}, #{v}_period"
        if node.type == "noise_voronoi"
          lines << "float2 #{v}_vor = mg_voronoi(#{args}, #{inp_expr(node, "jitter", "Float")});"
          lines << "float #{v}_distance = #{v}_vor.x; float #{v}_cell = #{v}_vor.y;"
          return
        end
        fn = node.type == "noise_perlin" ? "mg_perlin" : "mg_value_noise"
        lines << "float #{v}_out = #{fn}(#{args});"
        return if node.noise_octaves == 1
        lines << "float #{v}_weight = 1.0, #{v}_total = 1.0;"
        lines << "for (int octave = 1; octave < #{node.noise_octaves}; ++octave) {"
        lines << "    #{v}_p *= 2.0; #{v}_period *= 2.0;"
        lines << "    #{v}_weight *= saturate(#{inp_expr(node, "gain", "Float")});"
        lines << "    #{v}_out += #{v}_weight * #{fn}(#{args});"
        lines << "    #{v}_total += #{v}_weight;"
        lines << "}"
        lines << "#{v}_out /= #{v}_total;"
      end

      private def emit_noise_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        case node.type
        when "noise_perlin", "noise_value", "noise_voronoi"
          emit_lattice_noise(node, v, lines)
        when "checker"
          lines << "float2 #{v}_c = floor((#{uv_expr(node)}) * #{inp_expr(node, "scale", "Vec2")});"
          lines << "float #{v}_out = fmod(abs(#{v}_c.x + #{v}_c.y), 2.0);"
        when "gradient_linear"
          ang = inp_expr(node, "angle", "Float")
          lines << "float #{v}_out = saturate(dot(#{uv_expr(node)}, float2(cos(#{ang}), sin(#{ang}))));"
        when "gradient_radial"
          lines << "float #{v}_out = saturate(1.0 - distance(#{uv_expr(node)}, #{inp_expr(node, "center", "Vec2")}) / max(#{inp_expr(node, "radius", "Float")}, 1e-5));"
        else
          return false
        end
        true
      end

      private def emit_blend_function_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        emit_blend_mode_node(node, v, lines) || emit_color_fn_node(node, v, lines)
      end

      private def emit_color_ramp(node, v, lines)
        ramp = MaterialColorRamp.new(node.inputs)
        lines << "float #{v}_factor = #{inp_expr(node, "factor", "Float")};"
        lines << "float4 #{v}_out = float4(#{ramp.stops.first.color.join(", ")});"
        ramp.stops.each_cons_pair do |left, right|
          a, b = left.position, right.position
          weight = case ramp.mode
                   when "constant" then "step(#{b}, #{v}_factor)"
                   when "smooth"   then "smoothstep(#{a}, #{b}, #{v}_factor)"
                   else                 "saturate((#{v}_factor - #{a}) / (#{b} - #{a}))"
                   end
          lines << "#{v}_out = lerp(#{v}_out, float4(#{right.color.join(", ")}), #{weight});"
        end
        lines << "float #{v}_alpha = #{v}_out.a;"
      end

      private def arithmetic_literal(scalar, literal)
        scalar == "float" ? literal : "#{scalar}(#{literal})"
      end

      private def emit_blend_mode_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        scalar = @half_nodes.includes?(node.id) ? "MGHalf" : "float"
        case node.type
        when "color_ramp"
          emit_color_ramp(node, v, lines)
        when "blend_overlay"
          one = arithmetic_literal(scalar, "1.0")
          two = arithmetic_literal(scalar, "2.0")
          mid = arithmetic_literal(scalar, "0.5")
          a = inp_expr(node, "base", "Color")
          b = inp_expr(node, "blend", "Color")
          op = inp_expr(node, "opacity", "Float")
          lines << "#{scalar}4 #{v}_a = #{a}; #{scalar}4 #{v}_b = #{b};"
          lines << "#{scalar}3 #{v}_ov = lerp(#{two} * #{v}_a.rgb * #{v}_b.rgb, #{one} - #{two} * (#{one} - #{v}_a.rgb) * (#{one} - #{v}_b.rgb), step(#{mid}, #{v}_a.rgb));"
          lines << "float4 #{v}_out = float4(lerp(#{v}_a.rgb, #{v}_ov, #{op}), #{v}_a.a);"
        when "blend_multiply"
          a = inp_expr(node, "base", "Color")
          b = inp_expr(node, "blend", "Color")
          lines << "#{scalar}4 #{v}_a = #{a}; float4 #{v}_out = float4(lerp(#{v}_a.rgb, #{v}_a.rgb * (#{b}).rgb, #{inp_expr(node, "opacity", "Float")}), #{v}_a.a);"
        when "blend_screen"
          one = arithmetic_literal(scalar, "1.0")
          a = inp_expr(node, "base", "Color")
          b = inp_expr(node, "blend", "Color")
          lines << "#{scalar}4 #{v}_a = #{a}; float4 #{v}_out = float4(lerp(#{v}_a.rgb, #{one} - (#{one} - #{v}_a.rgb) * (#{one} - (#{b}).rgb), #{inp_expr(node, "opacity", "Float")}), #{v}_a.a);"
        else
          return false
        end
        true
      end

      private def emit_color_fn_node(node : MaterialGraphNode, v : String, lines : Array(String)) : Bool
        scalar = @half_nodes.includes?(node.id) ? "MGHalf" : "float"
        case node.type
        when "hsv_to_rgb"
          @helpers << "hsv"
          lines << "float3 #{v}_rgb = mg_hsv_to_rgb(#{inp_expr(node, "hsv", "Vec3")});"
        when "rgb_to_hsv"
          @helpers << "hsv"
          lines << "float3 #{v}_hsv = mg_rgb_to_hsv(#{inp_expr(node, "rgb", "Vec3")});"
        when "desaturate"
          c = inp_expr(node, "rgb", "Vec3")
          lines << "#{scalar}3 #{v}_c = #{c}; #{scalar} #{v}_l = dot(#{v}_c, #{scalar}3(0.2126, 0.7152, 0.0722));"
          lines << "float3 #{v}_out = lerp(#{v}_c, #{scalar}3(#{v}_l, #{v}_l, #{v}_l), #{inp_expr(node, "amount", "Float")});"
        when "contrast"
          mid = arithmetic_literal(scalar, "0.5")
          lines << "float3 #{v}_out = saturate((#{inp_expr(node, "rgb", "Vec3")} - #{mid}) * #{inp_expr(node, "amount", "Float")} + #{mid});"
        when "terrain_splat"
          emit_terrain_splat(lines, v)
        when "terrain_blend"
          emit_terrain_blend(lines, node, v)
        when "layer_blend"
          emit_layer_blend(lines, node, v)
        else
          return false
        end
        true
      end

      private def emit_terrain_blend(lines, node, v)
        lines << "float4 #{v}_weights = saturate(#{inp_expr(node, "weights", "Vec4")});"
        lines << "float #{v}_sum = dot(#{v}_weights, float4(1.0));"
        lines << "#{v}_weights = #{v}_sum > 1e-5 ? #{v}_weights / #{v}_sum : float4(1,0,0,0);"
        if !@emitting_vertex || @vertex_channels[node.id].includes?("rgb")
          terms = %w[sand grass earth rock].map_with_index { |key, i| "#{inp_expr(node, key, "Vec3")} * #{v}_weights[#{i}]" }
          lines << "float3 #{v}_rgb = #{terms.join(" + ")};"
        end
        if !@emitting_vertex || @vertex_channels[node.id].includes?("value")
          lines << "float #{v}_value = dot(#{v}_weights, #{inp_expr(node, "values", "Vec4")});"
        end
      end

      private def emit_terrain_splat(lines, v)
        sample = @emitting_vertex ? "SampleLevel(input.texcoord, 0.0)" : "Sample(input.texcoord)"
        # Match Terrain3D's RGB plus residual rock encoding. Without a
        # terrain (including node previews) show all four corner weights.
        source = <<-SLANG
          float4 #{v}_state = parameters.#{TERRAIN};
          float2 #{v}_p = saturate(input.texcoord);
          float4 #{v}_weights = float4(1.0 - #{v}_p.x, #{v}_p.x, 1.0 - #{v}_p.x, #{v}_p.x)
                              * float4(1.0 - #{v}_p.y, 1.0 - #{v}_p.y, #{v}_p.y, #{v}_p.y);
          float #{v}_wet = 0.0;
          float2 #{v}_uv = input.texcoord;
          if (#{v}_state.x > 0.0) {
              float slope = 1.0 - saturate(worldN.y);
              float cliff = smoothstep(#{v}_state.y, #{v}_state.y + 0.18, slope);
              float3 paint;
              if ((int(#{v}_state.w) & 1) != 0) {
                  paint = occlusionMap.#{sample}.rgb;
              } else {
                  float level = #{v}_state.w >= 2.0 ? #{v}_state.z : -0.32;
                  float rock = saturate((slope - #{v}_state.y * 0.65) / 0.25);
                  float sand = saturate(1.0 - (input.objectPosition.y - level - 0.65) / 1.4) * (1.0 - rock);
                  paint = float3(sand, saturate(1.0 - sand - rock), 0.0);
              }
              float remainder = max(1.0 - dot(paint, float3(1.0)), cliff);
              #{v}_weights = float4(paint * (1.0 - cliff), remainder);
              #{v}_weights /= max(dot(#{v}_weights, float4(1.0)), 1e-4);
              #{v}_uv = worldPos.xz * max(#{v}_state.x, 0.05);
              if (#{v}_state.w >= 2.0) #{v}_wet = 1.0 - smoothstep(-0.08, 0.42, worldPos.y - #{v}_state.z);
          }
          float #{v}_sand = #{v}_weights.r;
          float #{v}_grass = #{v}_weights.g;
          float #{v}_earth = #{v}_weights.b;
          float #{v}_rock = #{v}_weights.a;
          SLANG
        source.each_line { |line| lines << line }
      end

      private def emit_layer_blend(lines, node, v)
        if !@emitting_vertex && @instance_stack.includes?(node)
          # The stack is unshared. At its final node every overlay input is
          # available, and only the final result has a downstream consumer.
          emit_instance_stack(lines, v) if node == @instance_stack.last
        else
          emit_blend_channels(lines, node, v)
        end
      end

      # Evaluate the graph first so removing the reference restores any
      # connected B inputs. Masks, height and sorting stay on the graph.
      private def emit_layer_asset(lines, overlay, slot)
        lines << "if (parameters.#{slot.field("glow")}.w > 0.5) {"
        lines << "    float4 layerColor = parameters.#{slot.field("tint")};"
        lines << "    float4 layerSurface = parameters.#{slot.field("surface")};"
        lines << "    float4 layerGlow = parameters.#{slot.field("glow")};"
        lines << "    float4 layerUV = parameters.#{slot.field("uv")};"
        lines << "    #{overlay}.normal = worldN;"
        lines << "    #{overlay}.ao = 1.0;"
        MaterialLayers::MAPS.first(slot.count).each_with_index do |part, i|
          sampler = @layer_bindings[slot.field(part)]
          uv = i == 0 ? "layerGlow.w - 2.0" : "layerUV[#{i - 1}]"
          lines << "    if (#{uv} >= 0.0) {"
          lines << "        float2 uv = uvSet(input, #{uv});"
          lines << "        float4 texel = #{sampler}.Sample(uv);"
          lines << "        " + layer_map_code(part, overlay)
          lines << "    }"
        end
        lines << "    #{overlay}.base_color = layerColor.rgb;"
        lines << "    #{overlay}.alpha = layerColor.a;"
        lines << "    #{overlay}.metallic = layerSurface.x;"
        lines << "    #{overlay}.roughness = layerSurface.y;"
        lines << "    #{overlay}.emission = layerGlow.rgb;"
        lines << "}"
      end

      private def layer_map_code(part, overlay)
        case part
        when "texture"       then "layerColor *= texel;"
        when "normal_map"    then "#{overlay}.normal = dot(input.worldTangent.xyz, input.worldTangent.xyz) > 1e-8 ? mappedNormalTangent(worldN, input.worldTangent, texel.xyz, layerSurface.z) : mappedNormal(worldN, ddx(worldPos), ddy(worldPos), ddx(uv), ddy(uv), texel.xyz, layerSurface.z);"
        when "orm_map"       then "layerSurface.xy *= texel.bg;"
        when "occlusion_map" then "#{overlay}.ao = lerp(1.0, texel.r, layerSurface.w);"
        when "emissive_map"  then "layerGlow.rgb *= texel.rgb;"
        else                      raise ArgumentError.new("Unknown material map #{part}")
        end
      end

      private def emit_instance_stack(lines, v)
        @instance_stack.each_with_index do |layer, index|
          overlay = "mgOverlay#{index}"
          order = MaterialLayers.order_key(layer.id)
          lines << "MGOverlay #{overlay};"
          lines << "#{overlay}.rank = parameters.#{order};"
          lines << "#{overlay}.mask = parameters.#{MaterialLayers.enabled_key(order)} > 0.5 ? #{inp_expr(layer, "mask", "Float")} : 0.0;"
          lines << "#{overlay}.strength = #{inp_expr(layer, "height_strength", "Float")};"
          MaterialGraphNodes::LAYER_CHANNELS.each do |key, type|
            lines << "#{overlay}.#{key} = #{inp_expr(layer, "#{key}_b", type)};"
          end
          if slot = MaterialLayers::Slot.for(layer)
            emit_layer_asset(lines, overlay, slot)
          end
          # Stable insertion sort. Equal inherited ranks retain graph order.
          index.downto(1) do |i|
            a, b = "mgOverlay#{i - 1}", "mgOverlay#{i}"
            lines << "if (#{a}.rank > #{b}.rank) { MGOverlay tmp = #{a}; #{a} = #{b}; #{b} = tmp; }"
          end
        end
        previous = nil
        @instance_stack.size.times do |index|
          target = index == @instance_stack.size - 1 ? v : "mgBlend#{index}"
          emit_blend_channels(lines, @instance_stack.first, target, previous, "mgOverlay#{index}")
          previous = target
        end
      end

      private def emit_blend_channels(lines, node, v, previous = nil, overlay = nil)
        mask = overlay ? "#{overlay}.mask" : inp_expr(node, "mask", "Float")
        lines << "float #{v}_mask = saturate(#{mask});"
        ha = previous ? "#{previous}_height" : inp_expr(node, "height_a", "Float")
        hb = overlay ? "#{overlay}.height" : inp_expr(node, "height_b", "Float")
        strength = overlay ? "#{overlay}.strength" : inp_expr(node, "height_strength", "Float")
        # Fade the height bias at the endpoints so a painted 0 or 1 always wins.
        lines << "float #{v}_weight = saturate(#{v}_mask + ((#{hb}) - (#{ha})) * (#{strength}) * 4.0 * #{v}_mask * (1.0 - #{v}_mask));"
        MaterialGraphNodes::LAYER_CHANNELS.each do |key, type|
          next if @emitting_vertex && !@vertex_channels[node.id].includes?(key)
          a = previous ? "#{previous}_#{key}" : inp_expr(node, "#{key}_a", type)
          b = overlay ? "#{overlay}.#{key}" : inp_expr(node, "#{key}_b", type)
          expr = "lerp(#{a}, #{b}, #{v}_weight)"
          if key == "normal"
            lines << "float3 #{v}_n = #{expr};"
            expr = "dot(#{v}_n, #{v}_n) > 1e-10 ? normalize(#{v}_n) : float3(0.0, 0.0, 1.0)"
          end
          lines << "#{type == "Vec3" ? "float3" : "float"} #{v}_#{key} = #{expr};"
        end
      end

      # Keep fog optional so old materials retain their generated source
      # and a zero constant adds no work to the shader.
      private def fog_active?(node)
        return false unless node.type.in?("surface_output", "unlit_output", "terrain_layer_output", "decal_output")
        weight_active?(node, "fog")
      end

      private def weight_active?(node, port, default = 0.0)
        has_edge?(node.id, port) || @param_by_port.has_key?({node.id, port}) ||
          MaterialGraphNodes.extract_float(node.inputs[port]?, default) > 0
      end

      private def coat_active?(node)
        node.type.in?("surface_output", "terrain_layer_output", "decal_output") &&
          !has_edge?(node.id, "diffuse_light") && weight_active?(node, "coat")
      end

      private def mesh_output(node, color, alpha)
        fog = fog_active?(node) ? ", worldPos, saturate(#{inp_expr(node, "fog", "Float")})" : ""
        "return mg_output(#{color}, #{alpha}#{fog});"
      end

      # Mesh blending expects premultiplied RGB. The instance controls the
      # pipeline, so one bake must handle opaque, cutout, blend and additive.
      private def emit_fragment_output(lines : Array(String), node) : Nil
        fog = !@debug && fog_active?(node)
        extra = fog ? ", float3 position, float weight" : ""
        lines << "float4 mg_output(float3 rgb, float opacity#{extra}) {"
        lines << "    float alpha = saturate(opacity * draw.tint.a);"
        lines << "    if (draw.material.x == 1.0 && alpha < draw.material.y) discard;"
        lines << "    if (draw.material.x < 2.0) alpha = 1.0;"
        if @debug && @debug != :albedo
          lines << "    return float4(rgb * alpha, alpha);"
        elsif fog
          # Tint the object before mixing in the atmosphere. The background
          # already carries the scattered light under additive particles.
          lines << "    float3 source = rgb * draw.tint.rgb;"
          lines << "    float3 fogged = garnetFog(source, position);"
          lines << "    if (draw.material.x == 3.0) fogged -= garnetFog(float3(0.0), position);"
          lines << "    return float4(lerp(source, fogged, weight) * alpha, alpha);"
        else
          lines << "    return float4(rgb * draw.tint.rgb * alpha, alpha);"
        end
        lines << "}"
      end

      private def emit_domain_output(dom : MaterialGraphNodes::DomainSpec, out_node : MaterialGraphNode) : Array(String)
        lines = [] of String
        if @debug && dom.id.in?("unlit", "post", "sprite")
          if dom.id == "sprite" && authored_normal?(out_node)
            lines << "float3 axis = #{inp_expr(out_node, "normal", "Vec3")};"
            lines << "worldN = dot(axis, axis) > 1e-12 ? normalize(axis) : float3(0.0, 0.0, 1.0);"
          end
          emission = dom.id == "sprite" ? inp_expr(out_node, "emission", "Vec3") : "float3(0.0)"
          lines << debug_output(inp_expr(out_node, "color", "Vec3"), emission, inp_expr(out_node, "alpha", "Float"))
          return lines
        end
        case dom.id
        when "volume" then return volume_output(out_node)
        when "unlit", "post"
          c = inp_expr(out_node, "color", "Vec3")
          a = inp_expr(out_node, "alpha", "Float")
          lines << mesh_output(out_node, c, a)
        when "sprite"
          c = inp_expr(out_node, "color", "Vec3")
          a = inp_expr(out_node, "alpha", "Float")
          em = inp_expr(out_node, "emission", "Vec3")
          c = sprite_light(out_node, c, lines)
          lines << "return mg_output(#{c} * garnetIndirect(input) + #{em}, #{a});"
        else
          emit_physical_output(lines, dom.id, out_node)
        end
        lines
      end

      private def authored_vector?(node, port, default)
        return true if has_edge?(node.id, port) || @param_by_port.has_key?({node.id, port})
        MaterialGraphNodes.extract_floats(node.inputs[port]?, 3, default) != default
      end

      private def authored_normal?(node)
        authored_vector?(node, "normal", [0.0, 0.0, 1.0])
      end

      # Both sprite previews use sprite-local axes. Leave ordinary UI graphs
      # unchanged so they keep their original bake keys and unlit cost.
      private def sprite_light(node, rgb, lines)
        return rgb unless authored_normal?(node) || authored_vector?(node, "light_direction", [0.0, 0.0, 1.0]) ||
                          authored_vector?(node, "light_color", [1.0, 1.0, 1.0]) || authored_vector?(node, "ambient", [0.0, 0.0, 0.0])
        lines << "float3 spriteNormal = #{inp_expr(node, "normal", "Vec3")};"
        lines << "spriteNormal = dot(spriteNormal, spriteNormal) > 1e-12 ? normalize(spriteNormal) : float3(0.0, 0.0, 1.0);"
        lines << "float3 spriteLight = #{inp_expr(node, "light_direction", "Vec3")};"
        lines << "spriteLight *= rsqrt(max(dot(spriteLight, spriteLight), 1e-20));"
        lines << "float3 spriteLighting = #{inp_expr(node, "ambient", "Vec3")} + #{inp_expr(node, "light_color", "Vec3")} * saturate(dot(spriteNormal, spriteLight));"
        "(#{rgb}) * spriteLighting"
      end

      private def debug_output(color, emission, alpha)
        rgb = case @debug
              when :albedo    then color
              when :normals   then "worldN * 0.5 + 0.5"
              when :roughness then "float3(roughness)"
              when :metallic  then "float3(metallic)"
              when :uvs       then "float3(frac(input.texcoord), 0.2)"
              when :occlusion then "float3(ao)"
              when :emission  then emission
              else                 raise ArgumentError.new("Unknown material channel")
              end
        "return mg_output(#{rgb}, #{alpha});"
      end

      private def emit_physical_output(lines, domain, out_node)
        c = inp_expr(out_node, "base_color", "Vec3")
        m = inp_expr(out_node, "metallic", "Float")
        r = inp_expr(out_node, "roughness", "Float")
        em = domain == "terrain_layer" ? "float3(0.0)" : inp_expr(out_node, "emission", "Vec3")
        ao = domain == "decal" ? "1.0" : inp_expr(out_node, "ao", "Float")
        a = case domain
            when "terrain_layer" then "1.0"
            when "decal"         then inp_expr(out_node, "opacity", "Float")
            else                      inp_expr(out_node, "alpha", "Float")
            end
        shadows = !has_edge?(out_node.id, "diffuse_light") && weight_active?(out_node, "receive_shadow", 1.0)
        # Shadow bias follows the receiver geometry even with a normal map.
        lines << "float3 receiverN = worldN;" if shadows
        if authored_normal?(out_node)
          lines << "float3 authoredNormal = #{inp_expr(out_node, "normal", "Vec3")};"
          lines << "if (dot(authoredNormal, authoredNormal) > 1e-8) worldN = normalize(authoredNormal);"
          lines << "input.worldNormal = worldN;"
        end
        lines << "float3 baseColor = #{c};"
        lines << "float metallic = saturate(#{m});"
        lines << "float roughness = saturate(#{r});"
        lines << "float ao = saturate(#{ao});"
        lines << "float alpha = saturate(#{a});"
        if domain == "decal"
          lines << "if (mgDecalWeight <= 0.0) discard;"
          lines << "alpha *= mgDecalWeight;"
        end
        if @debug
          lines << debug_output("baseColor", em, "alpha")
          return
        end
        lines << "if (draw.material.z > 0.0) " + mesh_output(out_node, "baseColor + #{em}", "alpha")
        if has_edge?(out_node.id, "diffuse_light")
          lines << "float3 direct = baseColor * #{inp_expr(out_node, "diffuse_light", "Vec3")};"
        else
          emit_pbr_lights(lines, out_node, shadows)
        end
        lines << "float3 lit = baseColor * garnetIndirect(input) * ao + direct + #{em};"
        lines << mesh_output(out_node, "lit", "alpha")
      end

      private def emit_pbr_lights(lines, node, shadows)
        coat = coat_active?(node)
        if coat
          lines << "float coatWeight = saturate(#{inp_expr(node, "coat", "Float")});"
          lines << "float coatRoughness = saturate(#{inp_expr(node, "coat_roughness", "Float")});"
          lines << "float3 coatN = worldN;"
          if authored_vector?(node, "coat_normal", [0.0, 0.0, 0.0])
            lines << "float3 coatAxis = #{inp_expr(node, "coat_normal", "Vec3")};"
            lines << "if (dot(coatAxis, coatAxis) > 1e-8) coatN = normalize(coatAxis);"
          end
        end
        if shadows
          lines << "float receiveShadow = saturate(#{inp_expr(node, "receive_shadow", "Float")});"
          lines << "bool sunHandled = false;"
        end
        lines << "float3 direct = float3(0.0, 0.0, 0.0);"
        lines << "int lightCount = garnetLightCount();"
        lines << "for (int i = 0; i < lightCount; i++) {"
        lines << "    float3 L; float3 radiance;"
        lines << "    garnetLight(i, worldPos, L, radiance);"
        if shadows
          lines << "    if (!sunHandled && garnetDirectional(i)) {"
          lines << "        float visibility = garnetShadowPCSS(worldPos, receiverN, L, input.position.xy);"
          lines << "        radiance *= lerp(1.0, visibility, receiveShadow);"
          lines << "        sunHandled = true;"
          lines << "    }"
        end
        lines << "    float3 brdf = physicalLight(baseColor, worldN, viewDir, L, metallic, roughness);"
        if coat
          # Black dielectric gives only the specular lobe. Use the same
          # Schlick term as physicalLight to attenuate the underlying lobe.
          lines << "    float vh = sqrt(saturate(0.5 + 0.5 * dot(viewDir, L)));"
          lines << "    float reflectance = 0.04 + 0.96 * pow(1.0 - vh, 5.0);"
          lines << "    float3 coatSpec = physicalLight(float3(0.0), coatN, viewDir, L, 0.0, coatRoughness);"
          lines << "    brdf = brdf * (1.0 - coatWeight * reflectance) + coatWeight * coatSpec;"
        end
        lines << "    direct += brdf * radiance;"
        lines << "}"
      end

      private def has_edge?(node_id : String, port : String) : Bool
        @edge_by_to.has_key?({node_id, port})
      end

      private def inp_expr(node : MaterialGraphNode, port : String, expected_type : String) : String
        value = input_value(node, port, expected_type)
        return value unless @half_nodes.includes?(node.id)
        type = MaterialGraphNodes.slang_type(expected_type).sub("float", "MGHalf")
        "#{type}(#{value})"
      end

      private def input_value(node, port, expected_type) : String
        if edge = @edge_by_to[{node.id, port}]?
          from_node = @doc.nodes[edge.from_node]
          from_spec = @doc.node_registry.node(from_node.type)
          from_type = from_spec.output?(edge.from_port).try(&.data_type) || expected_type
          raw = "#{var_prefix(edge.from_node)}_#{edge.from_port}"
          return MaterialGraphNodes.coerce_slang(raw, from_type, expected_type)
        end
        if param_name = @param_by_port[{node.id, port}]?
          return "parameters.#{param_name}"
        end
        spec = @doc.node_registry.node?(node.type)
        val = node.inputs[port]? || spec.try(&.defaults[port]?)
        MaterialGraphNodes.slang_literal(val, expected_type)
      end

      private def texture_name_for(node : MaterialGraphNode) : String
        if edge = @edge_by_to[{node.id, "texture"}]?
          return @tex_by_node[edge.from_node]? || "base"
        end
        @tex_by_node[node.id]? || "base"
      end

      private def evaluate_backends(slang : String, entry : String) : Array(BackendResult)
        if @diagnostics.any?(&.error?)
          return BACKENDS.map { |backend| BackendResult.new(backend, false, "Blocked by graph errors", @diagnostics) }
        end
        if hook = MaterialGraphCompiler.backend_compiler
          return hook.call(slang, entry)
        end
        MaterialGraphCompiler.validate_backends(slang, entry)
      end

      private def var_prefix(node_id : String) : String
        "n_#{sanitize(node_id)}"
      end

      private def sanitize(name : String) : String
        String.build do |io|
          name.each_char do |char|
            io << (char.ascii_alphanumeric? || char == '_' ? char : '_')
          end
        end
      end

      private def camel_id(name : String) : String
        parts = sanitize(name).split('_').reject(&.empty?)
        return "materialGraph" if parts.empty?
        (parts.first[0].ascii_number? ? "m" : "") + parts.first.downcase + parts[1..].map(&.capitalize).join
      end

      private def pascal_id(name : String) : String
        parts = sanitize(name).split('_').reject(&.empty?)
        return "MaterialGraph" if parts.empty?
        parts.map(&.capitalize).join
      end

      private def extract_asset(val : JSON::Any?) : String
        return "" unless val
        if s = val.as_s?
          s
        elsif h = val.as_h?
          h["asset"]?.try(&.as_s?) || ""
        else
          ""
        end
      end

      private def slang_layout(stype : String) : Tuple(Int32, Int32)
        case stype
        when "float4"   then {16, 16}
        when "float3"   then {12, 16}
        when "float2"   then {8, 8}
        when "float4x4" then {64, 16}
        else                 {4, 4}
        end
      end

      private def align_to(offset : Int32, align : Int32) : Int32
        rem = offset % align
        rem == 0 ? offset : offset + (align - rem)
      end

      private def align16(size : Int32) : Int32
        align_to(size, 16)
      end
    end

    # Unknown until a native compiler has produced the stage artifacts.
    def self.validate_backends(slang : String, entry : String) : Array(BackendResult)
      BACKENDS.map { |backend| BackendResult.new(backend, nil, "Not built") }
    end

    # Hand-written `.slang` reflection parser & line-mapped diagnostic analyzer.
    private class SlangAnalyzer
      @diagnostics = [] of CompileDiagnostic
      @uniforms = [] of ReflectedUniform
      @textures = [] of ReflectedTexture

      def initialize(@source : String, @id : String, @domain : String)
      end

      def run : CompileResult
        entry = parse_entry_point
        parse_parameters
        parse_textures
        validate_syntax
        alu, tex_samples = estimate_stats
        uniform_bytes = begin
          raw = @uniforms.last?.try { |uniform| uniform.offset + uniform.size_bytes } || 0
          rem = raw % 16
          rem == 0 ? raw : raw + (16 - rem)
        end
        stats = ShaderStats.new(alu, tex_samples, uniform_bytes, 1, 32)
        backends = if @diagnostics.any?(&.error?)
                     BACKENDS.map { |backend| BackendResult.new(backend, false, @diagnostics.first.message, @diagnostics) }
                   elsif hook = MaterialGraphCompiler.backend_compiler
                     hook.call(@source, entry)
                   else
                     MaterialGraphCompiler.validate_backends(@source, entry)
                   end
        CompileResult.new(@id, @domain, @source, entry, @uniforms, @textures, stats, @diagnostics, backends)
      end

      private def parse_entry_point : String
        lines = @source.lines
        lines.each_with_index do |line, idx|
          next unless line.includes?("[shader(\"fragment\")]")
          target = lines[idx + 1]? || line
          if m = target.match(/\b([A-Za-z_][A-Za-z0-9_]*)\s*\(/)
            return m[1]
          end
        end
        @diagnostics << CompileDiagnostic.new("error",
          "Missing [shader(\"fragment\")] entry point declaration",
          backend: "Slang", line: 1, column: 1, code: "missing_entry")
        "fragmentMain"
      end

      private def parse_parameters : Nil
        in_struct = false
        offset = 0
        @source.lines.each_with_index do |raw_line, idx|
          line = strip_comment(raw_line).strip
          next if line.empty?
          if !in_struct
            in_struct = true if line.matches?(/\bstruct\s+[A-Za-z_][A-Za-z0-9_]*Parameters\b/)
            next
          end
          if line.starts_with?("}")
            in_struct = false
            next
          end
          unless line.ends_with?(';')
            @diagnostics << CompileDiagnostic.new("error", "Missing ';' on parameter field",
              backend: "Slang", line: idx + 1, column: line.size, code: "syntax_error")
            next
          end
          offset = parse_param_field(line, offset)
        end
      end

      private def parse_param_field(line : String, offset : Int32) : Int32
        toggle = line.includes?("[Toggle]")
        color = line.includes?("[Color]")
        label = line.match(/\[Label\("([^"]+)"\)\]/).try(&.[1])
        lo, hi = if m = line.match(/\[Range\(\s*([+-]?\d+(?:\.\d+)?)\s*,\s*([+-]?\d+(?:\.\d+)?)\s*\)\]/)
                   {m[1].to_f64, m[2].to_f64}
                 else
                   {nil, nil}
                 end
        cleaned = line.gsub(/\[[^\]]+\]/, "").strip.rchop(';').strip
        parts = cleaned.split(/\s+/)
        return offset unless parts.size >= 2
        stype = parts[-2]
        name = parts[-1]
        sz, align = field_layout(stype)
        rem = offset % align
        aligned = rem == 0 ? offset : offset + (align - rem)
        ptype = port_type_for(stype, color, toggle)
        @uniforms << ReflectedUniform.new(name, stype, ptype, aligned, sz, default_for(ptype),
          label || name, "Parameters", lo, hi, toggle, color)
        aligned + sz
      end

      private def parse_textures : Nil
        binding = 10
        @source.each_line do |raw_line|
          line = strip_comment(raw_line).strip
          next unless line.includes?("Texture2D")
          if m = line.match(/Texture2D(?:<[^>]+>)?\s+([A-Za-z_][A-Za-z0-9_]*)\s*;/)
            b = line.match(/binding\(\s*(\d+)/).try(&.[1].to_i) || binding
            @textures << ReflectedTexture.new(m[1], b, "", m[1])
            binding = {binding, b + 1}.max
          end
        end
      end

      private def validate_syntax : Nil
        depth = 0
        @source.lines.each_with_index do |raw_line, idx|
          line = strip_comment(raw_line)
          line.each_char_with_index do |char, col|
            depth += 1 if char == '{'
            if char == '}'
              depth -= 1
              if depth < 0
                @diagnostics << CompileDiagnostic.new("error", "Unexpected closing brace '}'",
                  backend: "Slang", line: idx + 1, column: col + 1, code: "syntax_error")
                depth = 0
              end
            end
          end
        end
        if depth > 0
          @diagnostics << CompileDiagnostic.new("error", "Unclosed '{' brace (#{depth} open)",
            backend: "Slang", line: @source.lines.size, column: 1, code: "syntax_error")
        end
      end

      private def estimate_stats : Tuple(Int32, Int32)
        alu = 0
        tex = 0
        @source.each_line do |raw|
          line = strip_comment(raw)
          tex += line.scan(/\.Sample(?:Grad|Level)?\s*\(/).size
          alu += line.scan(/\b(?:sin|cos|tan|pow|exp|log|sqrt|normalize|lerp|smoothstep|dot|cross|reflect|refract)\s*\(/).size * 3
          alu += line.scan(/[+\-*\/]/).size
        end
        { {alu, 4}.max, tex }
      end

      private def strip_comment(line : String) : String
        idx = line.index("//")
        idx ? line[0, idx] : line
      end

      private def field_layout(stype : String) : Tuple(Int32, Int32)
        case stype
        when "float4"   then {16, 16}
        when "float3"   then {12, 16}
        when "float2"   then {8, 8}
        when "float4x4" then {64, 16}
        else                 {4, 4}
        end
      end

      private def port_type_for(stype : String, color : Bool, toggle : Bool) : String
        return "Bool" if toggle || stype == "bool"
        return "Color" if color
        case stype
        when "float2" then "Vec2"
        when "float3" then "Vec3"
        when "float4" then "Vec4"
        else               "Float"
        end
      end

      private def default_for(ptype : String) : JSON::Any
        case ptype
        when "Bool"  then JSON::Any.new(false)
        when "Vec2"  then JSON.parse("[0.0, 0.0]")
        when "Vec3"  then JSON.parse("[0.0, 0.0, 0.0]")
        when "Vec4"  then JSON.parse("[0.0, 0.0, 0.0, 1.0]")
        when "Color" then JSON.parse("[1.0, 1.0, 1.0, 1.0]")
        else              JSON::Any.new(0.0)
        end
      end
    end
  end
end
