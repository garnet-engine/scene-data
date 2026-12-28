require "json"
require "garnet-ui-graph/model"

module Garnet::SceneData
  # Typed port definitions, domain contracts, and the built-in 90+ node catalog
  # for Garnet Material Graphs (`.matgraph.json`) and Material Functions (`.matfn.json`).
  module MaterialGraphNodes
    # Canonical port data types supported by the Material Graph type system.
    PORT_TYPES = {"Float", "Vec2", "Vec3", "Vec4", "Color", "Texture2D", "Bool", "Sampler"}

    # Output domain contract for a material graph or hand-written shader.
    record DomainSpec,
      id : String,
      label : String,
      output_node : String,
      surface_struct : String,
      imports : Array(String),
      consumer : String,
      description : String = ""

    # Definition of one Material Graph node type: its typed ports, default
    # inline inputs, ALU/texture cost estimates, and UI metadata.
    class NodeSpec
      getter id : String
      getter title : String
      getter category : String
      getter inputs : Array(UIGraph::PortSpec)
      getter outputs : Array(UIGraph::PortSpec)
      getter defaults : Hash(String, JSON::Any)
      getter keywords : Array(String)
      getter description : String
      getter alu_cost : Int32
      getter texture_samples : Int32
      getter slang_template : String?
      getter width : Float64

      def initialize(@id : String, @title : String, @category : String,
                     @inputs : Array(UIGraph::PortSpec) = [] of UIGraph::PortSpec,
                     @outputs : Array(UIGraph::PortSpec) = [] of UIGraph::PortSpec,
                     @defaults : Hash(String, JSON::Any) = {} of String => JSON::Any,
                     @keywords : Array(String) = [] of String,
                     @description : String = "",
                     @alu_cost : Int32 = 1,
                     @texture_samples : Int32 = 0,
                     @slang_template : String? = nil,
                     @width : Float64 = 176.0)
      end

      # Document operations also run without a project. Recognize slot
      # syntax here, then resolve actual arity when inlining the function.
      def input?(name : String) : UIGraph::PortSpec?
        if @id == "function_call" && name.matches?(/\Ain_(0|[1-9][0-9]*)\z/) && UIGraph::Graph.valid_id?(name)
          return UIGraph::PortSpec.input(name, "any")
        end
        @inputs.find { |port| port.name == name }
      end

      def output?(name : String) : UIGraph::PortSpec?
        if @id == "function_call" && name.matches?(/\Aout_(0|[1-9][0-9]*)\z/) && UIGraph::Graph.valid_id?(name)
          return UIGraph::PortSpec.output(name, "any")
        end
        @outputs.find { |port| port.name == name }
      end

      def to_ui_node_type : UIGraph::NodeType
        UIGraph::NodeType.new(
          @id, @title, @inputs + @outputs,
          category: @category,
          properties: @defaults,
          keywords: @keywords,
          description: @description,
          width: @width
        )
      end
    end

    # Keep the historical short-mask and filtering rules. Slang requires a
    # single naming scheme, so map color aliases to coordinates before emitting.
    def self.swizzle_mask(value : JSON::Any?) : String
      mask = (value.try(&.as_s?) || "xyzw").downcase.tr("rgba", "xyzw").gsub(/[^xyzw]/, "")
      return "xyzw" if mask.empty?
      mask.ljust(4, mask[-1])[0, 4]
    end

    def self.preview_channels(data_type : String) : Array(String)
      case data_type
      when "Vec2"  then %w[X Y]
      when "Vec3"  then %w[X Y Z]
      when "Vec4"  then %w[X Y Z W]
      when "Color" then %w[R G B A]
      else              [] of String
      end
    end

    # Builds the Material Graph `UIGraph::TypeSystem` with implicit scalar/vector
    # promotions and conversions matching Slang/HLSL semantics.
    def self.type_system : UIGraph::TypeSystem
      ts = UIGraph::TypeSystem.new
      # Scalar broadcast to vectors/color.
      %w[Vec2 Vec3 Vec4 Color].each { |vec| ts.allow_conversion("Float", vec, "splat_#{vec.downcase}") }
      # Vector / Color interop.
      ts.allow_conversion("Vec3", "Color", "vec3_to_color")
      ts.allow_conversion("Color", "Vec3", "color_to_vec3")
      ts.allow_conversion("Vec4", "Color", "vec4_to_color")
      ts.allow_conversion("Color", "Vec4", "color_to_vec4")
      ts.allow_conversion("Vec3", "Vec4", "vec3_to_vec4")
      ts.allow_conversion("Vec4", "Vec3", "vec4_to_vec3")
      ts.allow_conversion("Vec2", "Vec3", "vec2_to_vec3")
      ts.allow_conversion("Vec2", "Vec4", "vec2_to_vec4")
      ts.allow_conversion("Vec3", "Vec2", "vec3_to_vec2")
      ts.allow_conversion("Vec4", "Vec2", "vec4_to_vec2")
      # Component extraction to scalar.
      %w[Vec2 Vec3 Vec4 Color Bool].each { |src| ts.allow_conversion(src, "Float", "#{src.downcase}_to_float") }
      ts.allow_conversion("Float", "Bool", "float_to_bool")
      ts
    end

    # Slang type name for a graph port type.
    def self.slang_type(port_type : String) : String
      case port_type
      when "Float"     then "float"
      when "Vec2"      then "float2"
      when "Vec3"      then "float3"
      when "Vec4"      then "float4"
      when "Color"     then "float4"
      when "Bool"      then "bool"
      when "Texture2D" then "Texture2D"
      when "Sampler"   then "SamplerState"
      else                  "float"
      end
    end

    COERCE_TEMPLATES = {
      {"Float", "Vec2"}  => "float2($e, $e)",
      {"Float", "Vec3"}  => "float3($e, $e, $e)",
      {"Float", "Vec4"}  => "float4($e, $e, $e, $e)",
      {"Float", "Color"} => "float4($e, $e, $e, 1.0)",
      {"Vec3", "Color"}  => "float4($e, 1.0)",
      {"Color", "Vec3"}  => "($e).rgb",
      {"Vec4", "Color"}  => "$e",
      {"Color", "Vec4"}  => "$e",
      {"Vec3", "Vec4"}   => "float4($e, 1.0)",
      {"Vec4", "Vec3"}   => "($e).xyz",
      {"Vec2", "Vec3"}   => "float3($e, 0.0)",
      {"Vec2", "Vec4"}   => "float4($e, 0.0, 1.0)",
      {"Vec3", "Vec2"}   => "($e).xy",
      {"Vec4", "Vec2"}   => "($e).xy",
      {"Vec2", "Float"}  => "($e).x",
      {"Vec3", "Float"}  => "($e).x",
      {"Vec4", "Float"}  => "($e).x",
      {"Color", "Float"} => "($e).r",
      {"Bool", "Float"}  => "(($e) ? 1.0 : 0.0)",
      {"Float", "Bool"}  => "(($e) > 0.5)",
    }

    # Emits a Slang conversion expression from *from_type* to *to_type*.
    def self.coerce_slang(expr : String, from_type : String, to_type : String) : String
      return expr if from_type == to_type || from_type == "any" || to_type == "any"
      if template = COERCE_TEMPLATES[{from_type, to_type}]?
        template.gsub("$e", expr)
      else
        expr
      end
    end

    VECTOR_DEFAULTS = {
      "Vec2"  => {2, [0.0, 0.0]},
      "Vec3"  => {3, [0.0, 0.0, 0.0]},
      "Vec4"  => {4, [0.0, 0.0, 0.0, 1.0]},
      "Color" => {4, [1.0, 1.0, 1.0, 1.0]},
    }

    # Formats a JSON default/inline value as a Slang literal of *port_type*.
    def self.slang_literal(value : JSON::Any?, port_type : String) : String
      if vec = VECTOR_DEFAULTS[port_type]?
        return format_vec(value, vec[0], vec[1])
      end
      case port_type
      when "Float"     then format_float(extract_float(value, 0.0))
      when "Bool"      then (value.try(&.as_bool?) || false) ? "true" : "false"
      when "Texture2D" then "base"
      when "Sampler"   then "baseSampler"
      else                  "0.0"
      end
    end

    def self.extract_float(value : JSON::Any?, default : Float64 = 0.0) : Float64
      return default unless value
      if f = value.as_f?
        f.finite? ? f : default
      elsif i = value.as_i64?
        i.to_f64
      elsif b = value.as_bool?
        b ? 1.0 : 0.0
      else
        default
      end
    end

    def self.extract_floats(value : JSON::Any?, count : Int32, defaults : Array(Float64)) : Array(Float64)
      if arr = value.try(&.as_a?)
        Array(Float64).new(count) { |i| extract_float(arr[i]?, defaults[i]? || 0.0) }
      elsif value && (value.as_f? || value.as_i64?)
        scalar = extract_float(value, defaults.first? || 0.0)
        Array(Float64).new(count, scalar)
      else
        Array(Float64).new(count) { |i| defaults[i]? || 0.0 }
      end
    end

    private def self.format_float(v : Float64) : String
      rounded = v.round(6)
      text = rounded.to_s
      text.includes?('.') || text.includes?('e') ? text : "#{text}.0"
    end

    private def self.format_vec(value : JSON::Any?, count : Int32, defaults : Array(Float64)) : String
      nums = extract_floats(value, count, defaults).map { |v| format_float(v) }
      "float#{count}(#{nums.join(", ")})"
    end

    # Built-in material output domains.
    def self.builtin_domains : Array(DomainSpec)
      [
        DomainSpec.new("surface", "Surface (PBR Lit)", "surface_output", "GarnetSurface",
          ["garnet.lighting"], "MeshDrawable3D", "Standard physically-based lit 3D mesh surface"),
        DomainSpec.new("unlit", "Unlit", "unlit_output", "GarnetUnlitSurface",
          ["garnet.lighting"], "MeshDrawable3D", "Unlit emissive or stylized 3D surface"),
        DomainSpec.new("volume", "Fog Volume", "volume_output", "GarnetFogVolume",
          ["garnet.lighting"], "MeshDrawable3D", "Depth-clipped fog inside a transformed unit box"),
        DomainSpec.new("decal", "Decal", "decal_output", "GarnetDecalSurface",
          ["garnet.lighting"], "Decal3D", "Scene-depth projected box decal surface"),
        DomainSpec.new("post", "Post-Process", "post_output", "GarnetPostOutput",
          ["garnet.lighting"], "PostProcess3D", "Fullscreen post-processing pass"),
        DomainSpec.new("sprite", "2D Sprite / UI", "sprite_output", "GarnetSpriteSurface",
          ["garnet.lighting"], "Sprite", "Lit or stylized 2D sprite and UI surface"),
        DomainSpec.new("terrain_layer", "Terrain Layer", "terrain_layer_output", "GarnetTerrainLayer",
          ["garnet.lighting"], "Terrain3D", "Blendable terrain material layer with height and splat channels"),
      ]
    end

    # Helper builders for concise port declarations.
    private def self.inp(name : String, type : String, label : String? = nil) : UIGraph::PortSpec
      UIGraph::PortSpec.input(name, type, label: label)
    end

    private def self.out(name : String, type : String, label : String? = nil) : UIGraph::PortSpec
      UIGraph::PortSpec.output(name, type, label: label)
    end

    private def self.j(val : Float64) : JSON::Any
      JSON::Any.new(val)
    end

    private def self.j(val : Bool) : JSON::Any
      JSON::Any.new(val)
    end

    private def self.j(val : String) : JSON::Any
      JSON::Any.new(val)
    end

    private def self.jv(*vals : Float64) : JSON::Any
      JSON::Any.new(vals.to_a.map { |v| JSON::Any.new(v) })
    end

    # Registry of Material Graph nodes and domains, seeded with built-in
    # nodes and extensible by editor plugins (`MaterialNodePlugin`, `MaterialDomainPlugin`).
    class Registry
      @nodes = {} of String => NodeSpec
      @domains = {} of String => DomainSpec

      def initialize(*, load_builtins : Bool = true)
        if load_builtins
          MaterialGraphNodes.builtin_domains.each { |domain| register_domain(domain) }
          MaterialGraphNodes.builtin_nodes.each { |spec| register_node(spec) }
        end
      end

      def register_node(spec : NodeSpec) : NodeSpec
        @nodes[spec.id] = spec
      end

      def register_domain(spec : DomainSpec) : DomainSpec
        @domains[spec.id] = spec
      end

      def node?(id : String) : NodeSpec?
        @nodes[id]?
      end

      def node(id : String) : NodeSpec
        @nodes[id]? || raise Error.new("Unknown material node type #{id}", code: "invalid_value",
          domain: "material_graph", domain_code: "unknown_node_type")
      end

      def domain?(id : String) : DomainSpec?
        @domains[id]?
      end

      def domain(id : String) : DomainSpec
        @domains[id]? || raise Error.new("Unknown material domain #{id}", code: "invalid_value",
          domain: "material_graph", domain_code: "unknown_domain")
      end

      def nodes : Array(NodeSpec)
        @nodes.values.sort_by! { |spec| {spec.category, spec.title, spec.id} }
      end

      def domains : Array(DomainSpec)
        @domains.values.sort_by!(&.id)
      end

      def categories : Array(String)
        @nodes.values.map(&.category).uniq!.sort!
      end

      def size : Int32
        @nodes.size
      end

      # Builds a `UIGraph::Registry` mirroring every registered node and the
      # Material Graph type system, ready for `UIGraph::GraphEditor`.
      def to_ui_registry : UIGraph::Registry
        reg = UIGraph::Registry.new("material_graph", cycles: :forbid, types: MaterialGraphNodes.type_system)
        nodes.each { |spec| reg.register(spec.to_ui_node_type) }
        reg
      end

      @@default : Registry?

      def self.default : Registry
        @@default ||= new
      end
    end

    # All built-in core Material Graph nodes (90+ nodes across 9 categories).
    def self.builtin_nodes : Array(NodeSpec)
      constant_nodes + math_nodes + vector_nodes + texture_uv_nodes +
        scene_geometry_nodes + noise_nodes + color_blend_nodes +
        terrain_nodes + domain_output_nodes + function_nodes
    end

    private def self.terrain_nodes : Array(NodeSpec)
      [
        NodeSpec.new("terrain_splat", "Terrain Splat", "Terrain",
          outputs: [out("weights", "Vec4", "Weights"), out("sand", "Float", "Sand · R"),
                    out("grass", "Float", "Grass · G"), out("earth", "Float", "Earth · B"),
                    out("rock", "Float", "Rock · remainder"), out("wet", "Float", "Wetness"),
                    out("uv", "Vec2", "Tiled UV")],
          keywords: %w[terrain splatmap paint masks slope cliff water], alu_cost: 28, texture_samples: 1, width: 190.0),
        NodeSpec.new("terrain_blend", "Terrain Blend", "Terrain",
          [inp("weights", "Vec4", "Weights"), inp("sand", "Vec3", "Sand"), inp("grass", "Vec3", "Grass"),
           inp("earth", "Vec3", "Earth"), inp("rock", "Vec3", "Rock"), inp("values", "Vec4", "Layer values")],
          [out("rgb", "Vec3", "Color"), out("value", "Float", "Value")],
          defaults: {"weights" => jv(1.0, 0.0, 0.0, 0.0), "sand" => jv(0.8, 0.58, 0.32),
                     "grass" => jv(0.14, 0.38, 0.06), "earth" => jv(0.32, 0.15, 0.06),
                     "rock" => jv(0.29, 0.30, 0.34), "values" => jv(0.8, 0.9, 0.65, 0.55)},
          keywords: %w[terrain layers blend roughness height weights], alu_cost: 12, width: 190.0),
      ]
    end

    private def self.constant_nodes : Array(NodeSpec)
      [
        NodeSpec.new("float", "Float", "Constants & Parameters",
          outputs: [out("value", "Float", "Value")],
          defaults: {"value" => j(0.0)}, keywords: %w[scalar number constant], alu_cost: 0),
        NodeSpec.new("vec2", "Vec2", "Constants & Parameters",
          outputs: [out("value", "Vec2", "Value")],
          defaults: {"value" => jv(0.0, 0.0)}, keywords: %w[float2 vector constant], alu_cost: 0),
        NodeSpec.new("vec3", "Vec3", "Constants & Parameters",
          outputs: [out("value", "Vec3", "Value")],
          defaults: {"value" => jv(0.0, 0.0, 0.0)}, keywords: %w[float3 vector constant], alu_cost: 0),
        NodeSpec.new("vec4", "Vec4", "Constants & Parameters",
          outputs: [out("value", "Vec4", "Value")],
          defaults: {"value" => jv(0.0, 0.0, 0.0, 1.0)}, keywords: %w[float4 vector constant], alu_cost: 0),
        NodeSpec.new("color", "Color", "Constants & Parameters",
          outputs: [out("rgba", "Color", "RGBA"), out("rgb", "Vec3", "RGB"), out("a", "Float", "A")],
          defaults: {"value" => jv(1.0, 1.0, 1.0, 1.0)}, keywords: %w[tint albedo rgb constant], alu_cost: 0),
        NodeSpec.new("bool", "Bool", "Constants & Parameters",
          outputs: [out("value", "Bool", "Value")],
          defaults: {"value" => j(false)}, keywords: %w[toggle flag boolean], alu_cost: 0),
        NodeSpec.new("texture_param", "Texture Parameter", "Constants & Parameters",
          outputs: [out("texture", "Texture2D", "Texture")],
          defaults: {"texture" => j("")}, keywords: %w[tex2d map asset parameter], alu_cost: 0),
        NodeSpec.new("static_switch", "Static Switch", "Constants & Parameters",
          inputs: [inp("true_val", "Vec4", "True"), inp("false_val", "Vec4", "False")],
          outputs: [out("out", "Vec4", "Out")],
          defaults: {"keyword" => j("USE_FEATURE"), "default" => j(false),
                     "true_val" => jv(0.0, 0.0, 0.0, 1.0), "false_val" => jv(0.0, 0.0, 0.0, 1.0)},
          keywords: %w[keyword variant branch toggle], alu_cost: 0),
      ]
    end

    private def self.math_nodes : Array(NodeSpec)
      binary_math + unary_math + interpolation_math
    end

    private def self.binary_math : Array(NodeSpec)
      [
        NodeSpec.new("add", "Add", "Math", [inp("a", "Float", "A"), inp("b", "Float", "B")], [out("out", "Float", "Out")],
          defaults: {"a" => j(0.0), "b" => j(0.0)}, keywords: %w[plus sum +], alu_cost: 1),
        NodeSpec.new("sub", "Subtract", "Math", [inp("a", "Float", "A"), inp("b", "Float", "B")], [out("out", "Float", "Out")],
          defaults: {"a" => j(0.0), "b" => j(0.0)}, keywords: %w[minus diff -], alu_cost: 1),
        NodeSpec.new("mul", "Multiply", "Math", [inp("a", "Float", "A"), inp("b", "Float", "B")], [out("out", "Float", "Out")],
          defaults: {"a" => j(1.0), "b" => j(1.0)}, keywords: %w[times product *], alu_cost: 1),
        NodeSpec.new("div", "Divide", "Math", [inp("a", "Float", "A"), inp("b", "Float", "B")], [out("out", "Float", "Out")],
          defaults: {"a" => j(1.0), "b" => j(1.0)}, keywords: %w[quotient /], alu_cost: 2),
        NodeSpec.new("pow", "Power", "Math", [inp("base", "Float", "Base"), inp("exp", "Float", "Exp")], [out("out", "Float", "Out")],
          defaults: {"base" => j(1.0), "exp" => j(2.0)}, keywords: %w[exponent ^], alu_cost: 4),
        NodeSpec.new("mod", "Modulo", "Math", [inp("a", "Float", "A"), inp("b", "Float", "B")], [out("out", "Float", "Out")],
          defaults: {"a" => j(0.0), "b" => j(1.0)}, keywords: %w[fmod remainder %], alu_cost: 3),
        NodeSpec.new("atan2", "Atan2", "Math", [inp("y", "Float", "Y"), inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"y" => j(0.0), "x" => j(1.0)}, keywords: %w[angle trig], alu_cost: 5),
        NodeSpec.new("min", "Min", "Math", [inp("a", "Float", "A"), inp("b", "Float", "B")], [out("out", "Float", "Out")],
          defaults: {"a" => j(0.0), "b" => j(1.0)}, keywords: %w[minimum], alu_cost: 1),
        NodeSpec.new("max", "Max", "Math", [inp("a", "Float", "A"), inp("b", "Float", "B")], [out("out", "Float", "Out")],
          defaults: {"a" => j(0.0), "b" => j(1.0)}, keywords: %w[maximum], alu_cost: 1),
      ]
    end

    private def self.unary_math : Array(NodeSpec)
      [
        NodeSpec.new("sqrt", "Sqrt", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(1.0)}, keywords: %w[root], alu_cost: 3),
        NodeSpec.new("abs", "Abs", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.0)}, keywords: %w[absolute], alu_cost: 1),
        NodeSpec.new("neg", "Negate", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.0)}, keywords: %w[invert minus], alu_cost: 1),
        NodeSpec.new("floor", "Floor", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.0)}, keywords: %w[round down], alu_cost: 1),
        NodeSpec.new("ceil", "Ceil", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.0)}, keywords: %w[round up], alu_cost: 1),
        NodeSpec.new("fract", "Fract", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.0)}, keywords: %w[frac fractional repeat], alu_cost: 1),
        NodeSpec.new("sin", "Sin", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.0)}, keywords: %w[sine wave trig], alu_cost: 4),
        NodeSpec.new("cos", "Cos", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.0)}, keywords: %w[cosine wave trig], alu_cost: 4),
        NodeSpec.new("tan", "Tan", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.0)}, keywords: %w[tangent trig], alu_cost: 5),
        NodeSpec.new("saturate", "Saturate", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.5)}, keywords: %w[clamp01], alu_cost: 1),
        NodeSpec.new("one_minus", "One Minus", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.0)}, keywords: %w[invert 1-x], alu_cost: 1),
        NodeSpec.new("exp", "Exp", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(0.0)}, keywords: %w[exponential], alu_cost: 4),
        NodeSpec.new("log", "Log", "Math", [inp("x", "Float", "X")], [out("out", "Float", "Out")],
          defaults: {"x" => j(1.0)}, keywords: %w[logarithm ln], alu_cost: 4),
      ]
    end

    private def self.interpolation_math : Array(NodeSpec)
      [
        NodeSpec.new("clamp", "Clamp", "Math",
          [inp("x", "Float", "X"), inp("min", "Float", "Min"), inp("max", "Float", "Max")],
          [out("out", "Float", "Out")],
          defaults: {"x" => j(0.5), "min" => j(0.0), "max" => j(1.0)}, keywords: %w[limit range], alu_cost: 2),
        NodeSpec.new("lerp", "Lerp", "Math",
          [inp("a", "Vec4", "A"), inp("b", "Vec4", "B"), inp("t", "Float", "T")],
          [out("out", "Vec4", "Out")],
          defaults: {"a" => jv(0.0, 0.0, 0.0, 1.0), "b" => jv(1.0, 1.0, 1.0, 1.0), "t" => j(0.5)},
          keywords: %w[mix blend interpolate], alu_cost: 2),
        NodeSpec.new("smoothstep", "Smoothstep", "Math",
          [inp("edge0", "Float", "Edge 0"), inp("edge1", "Float", "Edge 1"), inp("x", "Float", "X")],
          [out("out", "Float", "Out")],
          defaults: {"edge0" => j(0.0), "edge1" => j(1.0), "x" => j(0.5)}, keywords: %w[hermite ramp], alu_cost: 4),
        NodeSpec.new("step", "Step", "Math",
          [inp("edge", "Float", "Edge"), inp("x", "Float", "X")],
          [out("out", "Float", "Out")],
          defaults: {"edge" => j(0.5), "x" => j(0.5)}, keywords: %w[threshold], alu_cost: 1),
        NodeSpec.new("remap", "Remap", "Math",
          [inp("x", "Float", "X"), inp("in_min", "Float", "In Min"), inp("in_max", "Float", "In Max"),
           inp("out_min", "Float", "Out Min"), inp("out_max", "Float", "Out Max")],
          [out("out", "Float", "Out")],
          defaults: {"x" => j(0.5), "in_min" => j(0.0), "in_max" => j(1.0), "out_min" => j(0.0), "out_max" => j(1.0)},
          keywords: %w[fit range map], alu_cost: 4),
      ]
    end

    private def self.vector_nodes : Array(NodeSpec)
      [
        NodeSpec.new("make_vec2", "Make Vec2", "Vectors",
          [inp("x", "Float", "X"), inp("y", "Float", "Y")], [out("out", "Vec2", "Out")],
          defaults: {"x" => j(0.0), "y" => j(0.0)}, keywords: %w[combine float2], alu_cost: 1),
        NodeSpec.new("make_vec3", "Make Vec3", "Vectors",
          [inp("x", "Float", "X"), inp("y", "Float", "Y"), inp("z", "Float", "Z")], [out("out", "Vec3", "Out")],
          defaults: {"x" => j(0.0), "y" => j(0.0), "z" => j(0.0)}, keywords: %w[combine float3], alu_cost: 1),
        NodeSpec.new("make_vec4", "Make Vec4", "Vectors",
          [inp("x", "Float", "X"), inp("y", "Float", "Y"), inp("z", "Float", "Z"), inp("w", "Float", "W")],
          [out("out", "Vec4", "Out")],
          defaults: {"x" => j(0.0), "y" => j(0.0), "z" => j(0.0), "w" => j(1.0)}, keywords: %w[combine float4], alu_cost: 1),
        NodeSpec.new("split_vec", "Split Vector", "Vectors",
          [inp("in", "Vec4", "In")],
          [out("x", "Float", "X"), out("y", "Float", "Y"), out("z", "Float", "Z"), out("w", "Float", "W")],
          keywords: %w[break separate channels rgba xyzw], alu_cost: 0),
        NodeSpec.new("swizzle", "Swizzle", "Vectors",
          [inp("in", "Vec4", "In")], [out("out", "Vec4", "Out")],
          defaults: {"mask" => j("xyzw")}, keywords: %w[reorder mask channel], alu_cost: 0),
        NodeSpec.new("dot", "Dot Product", "Vectors",
          [inp("a", "Vec3", "A"), inp("b", "Vec3", "B")], [out("out", "Float", "Out")],
          defaults: {"a" => jv(0.0, 1.0, 0.0), "b" => jv(0.0, 1.0, 0.0)}, keywords: %w[inner scalar], alu_cost: 2),
        NodeSpec.new("cross", "Cross Product", "Vectors",
          [inp("a", "Vec3", "A"), inp("b", "Vec3", "B")], [out("out", "Vec3", "Out")],
          defaults: {"a" => jv(1.0, 0.0, 0.0), "b" => jv(0.0, 1.0, 0.0)}, keywords: %w[perpendicular], alu_cost: 3),
        NodeSpec.new("normalize", "Normalize", "Vectors",
          [inp("in", "Vec3", "In")], [out("out", "Vec3", "Out")],
          defaults: {"in" => jv(0.0, 1.0, 0.0)}, keywords: %w[unit length], alu_cost: 3),
        NodeSpec.new("length", "Length", "Vectors",
          [inp("in", "Vec3", "In")], [out("out", "Float", "Out")],
          defaults: {"in" => jv(0.0, 0.0, 0.0)}, keywords: %w[magnitude norm], alu_cost: 3),
        NodeSpec.new("distance", "Distance", "Vectors",
          [inp("a", "Vec3", "A"), inp("b", "Vec3", "B")], [out("out", "Float", "Out")],
          defaults: {"a" => jv(0.0, 0.0, 0.0), "b" => jv(0.0, 0.0, 0.0)}, keywords: %w[dist], alu_cost: 4),
        NodeSpec.new("reflect", "Reflect", "Vectors",
          [inp("i", "Vec3", "Incident"), inp("n", "Vec3", "Normal")], [out("out", "Vec3", "Out")],
          defaults: {"i" => jv(0.0, -1.0, 0.0), "n" => jv(0.0, 1.0, 0.0)}, keywords: %w[mirror bounce], alu_cost: 3),
        NodeSpec.new("refract", "Refract", "Vectors",
          [inp("i", "Vec3", "Incident"), inp("n", "Vec3", "Normal"), inp("eta", "Float", "IOR Ratio")],
          [out("out", "Vec3", "Out")],
          defaults: {"i" => jv(0.0, -1.0, 0.0), "n" => jv(0.0, 1.0, 0.0), "eta" => j(0.75)},
          keywords: %w[glass snell ior], alu_cost: 6),
        NodeSpec.new("transform_dir", "Transform Direction", "Vectors",
          [inp("dir", "Vec3", "Dir")], [out("out", "Vec3", "Out")],
          defaults: {"space" => j("tangent_to_world"), "dir" => jv(0.0, 0.0, 1.0)},
          keywords: %w[space world tangent basis normal], alu_cost: 12),
      ]
    end

    private def self.texture_uv_nodes : Array(NodeSpec)
      atlas_outputs = [out("rgba", "Color", "RGBA"), out("rgb", "Vec3", "RGB"), out("r", "Float", "R"),
                       out("g", "Float", "G"), out("b", "Float", "B"), out("a", "Float", "A")]
      grid = [inp("columns", "Float", "Columns"), inp("rows", "Float", "Rows")]
      [
        NodeSpec.new("array_sample", "Sample 2D Array Atlas", "Textures & UVs",
          [inp("texture", "Texture2D", "Atlas"), inp("uv", "Vec2", "UV"), inp("index", "Float", "Slice")] + grid,
          atlas_outputs.dup, defaults: {"texture" => j(""), "columns" => j(1.0), "rows" => j(1.0), "index" => j(0.0)},
          keywords: %w[flipbook sheet frame tile texture], alu_cost: 15, texture_samples: 1),
        NodeSpec.new("volume_sample", "Sample 3D Volume Atlas", "Textures & UVs",
          [inp("texture", "Texture2D", "Atlas"), inp("uvw", "Vec3", "UVW")] + grid,
          atlas_outputs.dup, defaults: {"texture" => j(""), "columns" => j(1.0), "rows" => j(1.0), "uvw" => jv(0.5, 0.5, 0.5)},
          keywords: %w[texture slices density trilinear], alu_cost: 30, texture_samples: 2),
        NodeSpec.new("cube_sample", "Sample Cubemap Atlas", "Textures & UVs",
          [inp("texture", "Texture2D", "3 × 2 atlas"), inp("direction", "Vec3", "Direction")],
          atlas_outputs.dup, defaults: {"texture" => j(""), "direction" => jv(0.0, 0.0, 1.0)},
          keywords: %w[environment sky reflection texture cube], alu_cost: 27, texture_samples: 1),
        NodeSpec.new("texture_sample", "Sample Texture 2D", "Textures & UVs",
          [inp("texture", "Texture2D", "Texture"), inp("uv", "Vec2", "UV")],
          [out("rgba", "Color", "RGBA"), out("rgb", "Vec3", "RGB"), out("r", "Float", "R"),
           out("g", "Float", "G"), out("b", "Float", "B"), out("a", "Float", "A")],
          defaults: {"texture" => j("")}, keywords: %w[tex2d albedo image sample], alu_cost: 2, texture_samples: 1),
        NodeSpec.new("normal_sample", "Sample Normal Map", "Textures & UVs",
          [inp("texture", "Texture2D", "Normal Map"), inp("uv", "Vec2", "UV"), inp("strength", "Float", "Strength")],
          [out("normal", "Vec3", "Normal")],
          defaults: {"texture" => j(""), "strength" => j(1.0)}, keywords: %w[bump tangent normal], alu_cost: 5, texture_samples: 1),
        NodeSpec.new("triplanar_sample", "Triplanar Sample", "Textures & UVs",
          [inp("texture", "Texture2D", "Texture"), inp("pos", "Vec3", "Position"), inp("normal", "Vec3", "Normal"),
           inp("scale", "Float", "Scale"), inp("blend", "Float", "Blend")],
          [out("rgba", "Color", "RGBA"), out("rgb", "Vec3", "RGB")],
          defaults: {"texture" => j(""), "scale" => j(1.0), "blend" => j(4.0)},
          keywords: %w[world projection box map], alu_cost: 14, texture_samples: 3),
        NodeSpec.new("uv_coords", "UV Coordinates", "Textures & UVs",
          outputs: [out("uv", "Vec2", "UV")],
          defaults: {"set" => j(0.0)}, keywords: %w[texcoord uv0 uv1], alu_cost: 0),
        NodeSpec.new("uv_tiling_offset", "UV Tiling & Offset", "Textures & UVs",
          [inp("uv", "Vec2", "UV"), inp("tiling", "Vec2", "Tiling"), inp("offset", "Vec2", "Offset")],
          [out("out", "Vec2", "UV")],
          defaults: {"tiling" => jv(1.0, 1.0), "offset" => jv(0.0, 0.0)}, keywords: %w[scale repeat scroll], alu_cost: 2),
        NodeSpec.new("uv_rotate", "UV Rotate", "Textures & UVs",
          [inp("uv", "Vec2", "UV"), inp("angle", "Float", "Angle"), inp("center", "Vec2", "Center")],
          [out("out", "Vec2", "UV")],
          defaults: {"angle" => j(0.0), "center" => jv(0.5, 0.5)}, keywords: %w[spin turn], alu_cost: 6),
        NodeSpec.new("parallax_occlusion", "Parallax Occlusion", "Textures & UVs",
          [inp("texture", "Texture2D", "Height Map"), inp("uv", "Vec2", "UV"),
           inp("depth", "Float", "Depth"), inp("view", "Vec3", "World View Dir")],
          [out("out", "Vec2", "UV"), out("hit_depth", "Float", "Hit Depth")],
          defaults: {"texture" => j(""), "depth" => j(0.04), "quality" => j("medium"), "channel" => j("r")},
          keywords: %w[pom relief height displacement raymarch], alu_cost: 24, texture_samples: 1),
        NodeSpec.new("uv_parallax", "UV Parallax", "Textures & UVs",
          [inp("uv", "Vec2", "UV"), inp("height", "Float", "Height"), inp("depth", "Float", "Depth"), inp("view", "Vec3", "World View Dir")],
          [out("out", "Vec2", "UV")],
          defaults: {"height" => j(0.5), "depth" => j(0.04)}, keywords: %w[relief bump offset height], alu_cost: 16),
        NodeSpec.new("panner", "UV Panner", "Textures & UVs",
          [inp("uv", "Vec2", "UV"), inp("speed", "Vec2", "Speed"), inp("time", "Float", "Time")],
          [out("out", "Vec2", "UV")],
          defaults: {"speed" => jv(0.25, 0.0)}, keywords: %w[scroll animate flow], alu_cost: 2),
      ]
    end

    private def self.scene_geometry_nodes : Array(NodeSpec)
      [
        NodeSpec.new("time", "Time", "Scene & Geometry",
          outputs: [out("time", "Float", "Time"), out("sin_time", "Float", "Sin Time"), out("cos_time", "Float", "Cos Time")],
          keywords: %w[clock elapsed animate], alu_cost: 2),
        NodeSpec.new("world_pos", "World Position", "Scene & Geometry",
          outputs: [out("xyz", "Vec3", "XYZ")], keywords: %w[position ws], alu_cost: 0),
        NodeSpec.new("volume_uvw", "Volume Coordinates", "Scene & Geometry",
          outputs: [out("out", "Vec3", "UVW")], keywords: %w[volume box fog density local], alu_cost: 1),
        NodeSpec.new("object_pos", "Object Position", "Scene & Geometry",
          outputs: [out("xyz", "Vec3", "XYZ")], keywords: %w[local position os], alu_cost: 2),
        NodeSpec.new("view_pos", "View Position", "Scene & Geometry",
          outputs: [out("xyz", "Vec3", "XYZ")], keywords: %w[camera eye position], alu_cost: 1),
        NodeSpec.new("world_normal", "World Normal", "Scene & Geometry",
          outputs: [out("xyz", "Vec3", "XYZ")], keywords: %w[normal geometry], alu_cost: 1),
        NodeSpec.new("view_dir", "View Direction", "Scene & Geometry",
          outputs: [out("xyz", "Vec3", "XYZ")], keywords: %w[camera eye vector], alu_cost: 3),
        NodeSpec.new("scene_light", "Scene Light", "Lighting",
          outputs: [out("direction", "Vec3", "Direction"), out("ndotl", "Float", "N · L"),
                    out("radiance", "Vec3", "Radiance"), out("visibility", "Float", "Visibility"), out("directional", "Float", "Directional")],
          description: "The current light inside Sum Lights, or the first light elsewhere.",
          keywords: %w[light direction sun shadow attenuation toon diffuse custom], alu_cost: 3),
        NodeSpec.new("sum_lights", "Sum Lights", "Lighting",
          [inp("response", "Vec3", "Response"), inp("shadow", "Float", "Shadow")], [out("rgb", "Vec3", "RGB")],
          defaults: {"response" => jv(1.0, 1.0, 1.0), "shadow" => j(1.0)},
          description: "Multiply your response by each light’s radiance and shadow, then add the results.",
          keywords: %w[accumulate loop custom lighting diffuse toon shader], alu_cost: 6, width: 196.0),
        NodeSpec.new("indirect_light", "Indirect Light", "Lighting",
          outputs: [out("rgb", "Vec3", "RGB")], keywords: %w[lightmap probe ambient irradiance], alu_cost: 1),
        NodeSpec.new("vertex_interpolator", "Vertex Interpolator", "Scene & Geometry",
          [inp("in", "Vec4", "Value")], [out("out", "Vec4", "Out")],
          defaults: {"in" => jv(0.0, 0.0, 0.0, 1.0)}, keywords: %w[varying vertex pixel fragment interpolate custom UV], alu_cost: 0),
        NodeSpec.new("sky_direction", "Sky Direction", "Scene & Geometry",
          outputs: [out("direction", "Vec3", "Direction"), out("height", "Float", "Height"), out("uv", "Vec2", "Panorama UV")],
          description: "World ray, signed elevation and panoramic UV for a camera sky. Use in a Post-Process graph.",
          keywords: %w[sky skybox horizon camera world panorama equirectangular atmosphere], alu_cost: 14),
        NodeSpec.new("particle_info", "Particle Info", "Scene & Geometry",
          outputs: [out("age", "Float", "Age"), out("remaining", "Float", "Remaining"),
                    out("seed", "Float", "Seed"), out("intensity", "Float", "Intensity"), out("kind", "Float", "Style"),
                    out("uv", "Vec2", "Local UV")],
          description: "Age, life remaining, seed, intensity, style and local UV before flipbook tiling for 3D emitters and VFX batches.",
          keywords: %w[particle emitter life lifetime fire smoke spark random vfx flipbook], alu_cost: 8, width: 184.0),
        NodeSpec.new("vertex_color", "Vertex Color", "Scene & Geometry",
          outputs: [out("rgba", "Color", "RGBA"), out("rgb", "Vec3", "RGB"), out("a", "Float", "A")],
          keywords: %w[vcolor mesh], alu_cost: 0),
        NodeSpec.new("fresnel", "Fresnel", "Scene & Geometry",
          [inp("normal", "Vec3", "Normal"), inp("view", "Vec3", "View Dir"), inp("power", "Float", "Power")],
          [out("out", "Float", "Out")],
          defaults: {"power" => j(3.0)}, keywords: %w[rim edge grazing], alu_cost: 5),
        NodeSpec.new("depth_fade", "Depth Fade", "Scene & Geometry",
          [inp("distance", "Float", "Distance")], [out("out", "Float", "Out")],
          defaults: {"distance" => j(1.0)}, keywords: %w[soft particle shoreline depth], alu_cost: 8, texture_samples: 1),
        NodeSpec.new("scene_color", "Scene Color", "Scene & Geometry",
          [inp("uv", "Vec2", "Screen UV")], [out("rgb", "Vec3", "RGB")],
          keywords: %w[grab refraction background], alu_cost: 2, texture_samples: 1),
        NodeSpec.new("screen_uv", "Screen UV", "Scene & Geometry",
          outputs: [out("uv", "Vec2", "UV")], keywords: %w[viewport fragcoord], alu_cost: 2),
        NodeSpec.new("facing", "Is Front Face", "Scene & Geometry",
          outputs: [out("front", "Float", "Front"), out("is_front", "Bool", "Bool")],
          keywords: %w[two sided backface], alu_cost: 0),
        NodeSpec.new("quality_branch", "Quality Branch", "Scene & Geometry",
          [inp("high", "Vec4", "High"), inp("low", "Vec4", "Low")],
          [out("out", "Vec4", "Out")],
          defaults: {"tier" => j("high"), "high" => jv(0.0, 0.0, 0.0, 1.0), "low" => jv(0.0, 0.0, 0.0, 1.0)},
          keywords: %w[lod platform quality tier], alu_cost: 0),
      ]
    end

    private def self.noise_nodes : Array(NodeSpec)
      [
        NodeSpec.new("noise_value", "Value Noise", "Procedural Noise",
          [inp("uv", "Vec2", "UV"), inp("scale", "Float", "Scale"), inp("seed", "Float", "Seed"), inp("gain", "Float", "Gain")],
          [out("out", "Float", "Out")],
          defaults: {"scale" => j(4.0), "seed" => j(0.0), "pattern" => j("free"), "octaves" => JSON::Any.new(1_i64), "gain" => j(0.5)},
          keywords: %w[procedural random hash fbm seamless tile], alu_cost: 14),
        NodeSpec.new("noise_perlin", "Perlin Noise", "Procedural Noise",
          [inp("uv", "Vec2", "UV"), inp("scale", "Float", "Scale"), inp("seed", "Float", "Seed"), inp("gain", "Float", "Gain")],
          [out("out", "Float", "Out")],
          defaults: {"scale" => j(4.0), "seed" => j(0.0), "pattern" => j("free"), "octaves" => JSON::Any.new(1_i64), "gain" => j(0.5)},
          keywords: %w[gradient fbm procedural seamless tile], alu_cost: 22),
        NodeSpec.new("noise_voronoi", "Voronoi Noise", "Procedural Noise",
          [inp("uv", "Vec2", "UV"), inp("scale", "Float", "Scale"), inp("jitter", "Float", "Jitter"), inp("seed", "Float", "Seed")],
          [out("distance", "Float", "Distance"), out("cell", "Float", "Cell")],
          defaults: {"scale" => j(4.0), "jitter" => j(1.0), "seed" => j(0.0), "pattern" => j("free")},
          keywords: %w[worley cellular caustics seamless tile], alu_cost: 32),
        NodeSpec.new("checker", "Checkerboard", "Procedural Noise",
          [inp("uv", "Vec2", "UV"), inp("scale", "Vec2", "Scale")],
          [out("out", "Float", "Out")],
          defaults: {"scale" => jv(8.0, 8.0)}, keywords: %w[grid pattern tile], alu_cost: 4),
        NodeSpec.new("gradient_linear", "Linear Gradient", "Procedural Noise",
          [inp("uv", "Vec2", "UV"), inp("angle", "Float", "Angle")],
          [out("out", "Float", "Out")],
          defaults: {"angle" => j(0.0)}, keywords: %w[ramp fade], alu_cost: 4),
        NodeSpec.new("gradient_radial", "Radial Gradient", "Procedural Noise",
          [inp("uv", "Vec2", "UV"), inp("center", "Vec2", "Center"), inp("radius", "Float", "Radius")],
          [out("out", "Float", "Out")],
          defaults: {"center" => jv(0.5, 0.5), "radius" => j(0.5)}, keywords: %w[circle vignette mask], alu_cost: 5),
      ]
    end

    private def self.color_blend_nodes : Array(NodeSpec)
      [
        NodeSpec.new("color_ramp", "Color Ramp", "Blending & Color",
          [inp("factor", "Float", "Factor")],
          [out("out", "Color", "Color"), out("alpha", "Float", "Alpha")],
          defaults: {"factor" => j(0.5)}, keywords: %w[palette gradient map lookup mask bands toon], alu_cost: 1),
        NodeSpec.new("blend_overlay", "Blend Overlay", "Blending & Color",
          [inp("base", "Color", "Base"), inp("blend", "Color", "Blend"), inp("opacity", "Float", "Opacity")],
          [out("out", "Color", "Out")],
          defaults: {"opacity" => j(1.0)}, keywords: %w[photoshop composite], alu_cost: 6),
        NodeSpec.new("blend_multiply", "Blend Multiply", "Blending & Color",
          [inp("base", "Color", "Base"), inp("blend", "Color", "Blend"), inp("opacity", "Float", "Opacity")],
          [out("out", "Color", "Out")],
          defaults: {"opacity" => j(1.0)}, keywords: %w[darken composite], alu_cost: 3),
        NodeSpec.new("blend_screen", "Blend Screen", "Blending & Color",
          [inp("base", "Color", "Base"), inp("blend", "Color", "Blend"), inp("opacity", "Float", "Opacity")],
          [out("out", "Color", "Out")],
          defaults: {"opacity" => j(1.0)}, keywords: %w[lighten composite], alu_cost: 4),
        NodeSpec.new("hsv_to_rgb", "HSV to RGB", "Blending & Color",
          [inp("hsv", "Vec3", "HSV")], [out("rgb", "Vec3", "RGB")],
          defaults: {"hsv" => jv(0.0, 1.0, 1.0)}, keywords: %w[hue saturation value color], alu_cost: 8),
        NodeSpec.new("rgb_to_hsv", "RGB to HSV", "Blending & Color",
          [inp("rgb", "Vec3", "RGB")], [out("hsv", "Vec3", "HSV")],
          defaults: {"rgb" => jv(1.0, 1.0, 1.0)}, keywords: %w[hue saturation value color], alu_cost: 10),
        NodeSpec.new("desaturate", "Desaturate", "Blending & Color",
          [inp("rgb", "Vec3", "RGB"), inp("amount", "Float", "Amount")], [out("out", "Vec3", "RGB")],
          defaults: {"amount" => j(1.0)}, keywords: %w[grayscale luma monochrome], alu_cost: 3),
        NodeSpec.new("contrast", "Contrast", "Blending & Color",
          [inp("rgb", "Vec3", "RGB"), inp("amount", "Float", "Amount")], [out("out", "Vec3", "RGB")],
          defaults: {"amount" => j(1.0)}, keywords: %w[grade tone], alu_cost: 3),
        layer_blend_node,
      ]
    end

    LAYER_CHANNELS = {
      "base_color" => "Vec3", "metallic" => "Float", "roughness" => "Float",
      "normal" => "Vec3", "emission" => "Vec3", "ao" => "Float",
      "alpha" => "Float", "height" => "Float",
    }

    private def self.layer_blend_node
      inputs = [inp("mask", "Float", "Mask"), inp("height_strength", "Float", "Height influence")]
      defaults = {"mask" => j(0.5), "height_strength" => j(0.0)}
      outputs = LAYER_CHANNELS.map do |key, type|
        label = key == "ao" ? "AO" : key.tr("_", " ").capitalize
        %w[a b].each do |suffix|
          port = "#{key}_#{suffix}"
          inputs << inp(port, type, "#{label} #{suffix.upcase}")
          defaults[port] = case key
                           when "alpha", "ao"            then j(1.0)
                           when "roughness"              then j(0.5)
                           when "normal"                 then jv(0.0, 0.0, 1.0)
                           when "base_color", "emission" then jv(0.0, 0.0, 0.0)
                           else                               j(0.0)
                           end
        end
        out(key, type, label)
      end
      NodeSpec.new("layer_blend", "Material Layer Blend", "Blending & Color", inputs, outputs,
        defaults: defaults, keywords: %w[stack layer terrain detail mask height pbr], alu_cost: 28, width: 204.0)
    end

    private def self.domain_output_nodes : Array(NodeSpec)
      pbr_inputs = [
        inp("receive_shadow", "Float", "Receive Shadow"),
        inp("coat", "Float", "Clear Coat"),
        inp("coat_roughness", "Float", "Coat Roughness"),
        inp("coat_normal", "Vec3", "Coat Normal"),
      ]
      pbr_defaults = {
        "receive_shadow" => j(1.0), "coat" => j(0.0),
        "coat_roughness" => j(0.2), "coat_normal" => jv(0.0, 0.0, 0.0),
      }
      [
        NodeSpec.new("surface_output", "Surface Output", "Domain Output",
          inputs: [
            inp("base_color", "Vec3", "Base Color"),
            inp("metallic", "Float", "Metallic"),
            inp("roughness", "Float", "Roughness"),
            inp("normal", "Vec3", "Normal"),
            inp("emission", "Vec3", "Emission"),
            inp("ao", "Float", "AO"),
            inp("alpha", "Float", "Alpha"), inp("world_offset", "Vec3", "World Offset"),
            inp("diffuse_light", "Vec3", "Diffuse Light"),
            inp("fog", "Float", "Scene Fog"),
          ] + pbr_inputs,
          defaults: {
            "base_color" => jv(0.8, 0.8, 0.8), "metallic" => j(0.0), "roughness" => j(0.5),
            "normal" => jv(0.0, 0.0, 1.0), "emission" => jv(0.0, 0.0, 0.0), "ao" => j(1.0), "alpha" => j(1.0), "world_offset" => jv(0.0, 0.0, 0.0),
            "fog" => j(0.0),
          }.merge(pbr_defaults),
          keywords: %w[pbr master output lit], alu_cost: 18, width: 196.0),
        NodeSpec.new("volume_output", "Fog Volume Output", "Domain Output",
          inputs: [inp("density", "Float", "Density"), inp("base_color", "Vec3", "Albedo"), inp("emission", "Vec3", "Emission")],
          defaults: {"density" => j(1.0), "base_color" => jv(0.68, 0.8, 0.92), "emission" => jv(0.0, 0.0, 0.0)},
          keywords: %w[volume extinction fog mist], alu_cost: 16, width: 196.0),
        NodeSpec.new("unlit_output", "Unlit Output", "Domain Output",
          inputs: [inp("color", "Vec3", "Color"), inp("alpha", "Float", "Alpha"), inp("world_offset", "Vec3", "World Offset"), inp("fog", "Float", "Scene Fog")],
          defaults: {"color" => jv(1.0, 1.0, 1.0), "alpha" => j(1.0), "world_offset" => jv(0.0, 0.0, 0.0), "fog" => j(0.0)},
          keywords: %w[master unlit emissive], alu_cost: 2, width: 184.0),
        NodeSpec.new("decal_output", "Decal Output", "Domain Output",
          inputs: [
            inp("base_color", "Vec3", "Base Color"), inp("metallic", "Float", "Metallic"),
            inp("roughness", "Float", "Roughness"), inp("normal", "Vec3", "Normal"),
            inp("emission", "Vec3", "Emission"), inp("opacity", "Float", "Opacity"),
            inp("fog", "Float", "Scene Fog"),
          ] + pbr_inputs,
          defaults: {
            "base_color" => jv(0.8, 0.8, 0.8), "metallic" => j(0.0), "roughness" => j(0.8),
            "normal" => jv(0.0, 0.0, 1.0), "emission" => jv(0.0, 0.0, 0.0), "opacity" => j(1.0),
            "fog" => j(0.0),
          }.merge(pbr_defaults),
          keywords: %w[projected decal master], alu_cost: 18, width: 190.0),
        NodeSpec.new("post_output", "Post-Process Output", "Domain Output",
          inputs: [inp("color", "Vec3", "Color"), inp("alpha", "Float", "Alpha")],
          defaults: {"color" => jv(1.0, 1.0, 1.0), "alpha" => j(1.0)},
          keywords: %w[screen filter postprocess master], alu_cost: 2, width: 184.0),
        NodeSpec.new("sprite_output", "Sprite Output", "Domain Output",
          inputs: [
            inp("color", "Vec3", "Color"), inp("alpha", "Float", "Alpha"),
            inp("normal", "Vec3", "Normal"), inp("emission", "Vec3", "Emission"),
            inp("light_direction", "Vec3", "Light Direction"), inp("light_color", "Vec3", "Light Color"),
            inp("ambient", "Vec3", "Ambient"),
          ],
          defaults: {
            "color" => jv(1.0, 1.0, 1.0), "alpha" => j(1.0), "normal" => jv(0.0, 0.0, 1.0), "emission" => jv(0.0, 0.0, 0.0),
            "light_direction" => jv(0.0, 0.0, 1.0), "light_color" => jv(1.0, 1.0, 1.0), "ambient" => jv(0.0, 0.0, 0.0),
          },
          keywords: %w[2d sprite ui master directional lighting], alu_cost: 8, width: 196.0),
        NodeSpec.new("terrain_layer_output", "Terrain Layer Output", "Domain Output",
          inputs: [
            inp("base_color", "Vec3", "Base Color"), inp("normal", "Vec3", "Normal"),
            inp("roughness", "Float", "Roughness"), inp("metallic", "Float", "Metallic"),
            inp("height", "Float", "Height"), inp("ao", "Float", "AO"),
            inp("fog", "Float", "Scene Fog"),
          ] + pbr_inputs,
          defaults: {
            "base_color" => jv(0.45, 0.55, 0.35), "normal" => jv(0.0, 0.0, 1.0),
            "roughness" => j(0.85), "metallic" => j(0.0), "height" => j(0.5), "ao" => j(1.0),
            "fog" => j(0.0),
          }.merge(pbr_defaults),
          keywords: %w[terrain splat height master], alu_cost: 18, width: 196.0),
      ]
    end

    private def self.function_nodes : Array(NodeSpec)
      [
        NodeSpec.new("function_input", "Function Input", "Functions",
          outputs: [out("value", "any", "Value")],
          defaults: {"name" => j("in"), "data_type" => j("Float")},
          keywords: %w[matfn parameter input], alu_cost: 0),
        NodeSpec.new("function_output", "Function Output", "Functions",
          inputs: [inp("value", "any", "Value")],
          defaults: {"name" => j("out"), "data_type" => j("Float")},
          keywords: %w[matfn result output], alu_cost: 0),
        NodeSpec.new("function_call", "Material Function", "Functions",
          defaults: {"function" => j("")},
          keywords: %w[subgraph matfn call reuse], alu_cost: 8, width: 192.0),
      ]
    end
  end
end
