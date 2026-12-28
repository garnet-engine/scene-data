require "json"
require "garnet-ui-graph/model"
require "./asset_document"
require "./animation_assets"
require "./material_color_ramp"
require "./material_graph_nodes"

module Garnet::SceneData
  # Exposed parameter bound to a node's input port in a `MaterialGraphDocument`.
  struct MaterialParameter
    getter name : String
    # Immutable key used by material documents, animations and the shader ABI.
    # Graphs written before renames used the initial name for all three.
    getter binding : String
    getter node : String
    getter port : String
    getter data_type : String
    getter default : JSON::Any
    getter minimum : Float64?
    getter maximum : Float64?
    getter group : String
    getter label : String
    getter? toggle : Bool
    getter? color : Bool

    def initialize(@name : String, @node : String, @port : String, @data_type : String,
                   @default : JSON::Any, *, @minimum : Float64? = nil, @maximum : Float64? = nil,
                   @group : String = "General", label : String? = nil,
                   @toggle : Bool = false, @color : Bool = false, binding : String? = nil)
      @binding = binding || @name
      @label = label || @name.tr("_", " ").capitalize
    end

    def with_default(value : JSON::Any) : self
      self.class.new(@name, @node, @port, @data_type, value.clone, minimum: @minimum, maximum: @maximum,
        group: @group, label: @label, toggle: @toggle, color: @color, binding: @binding)
    end

    def retarget(node : String, port : String) : self
      self.class.new(@name, node, port, @data_type, @default, minimum: @minimum, maximum: @maximum,
        group: @group, label: @label, toggle: @toggle, color: @color, binding: @binding)
    end

    def renamed(name : String, label : String? = nil, *, group = @group, minimum = @minimum, maximum = @maximum) : self
      # Preserve an intentionally authored inspector label. Let the default
      # label follow the name, including when undo restores the first name.
      label ||= @label unless @label == @name.tr("_", " ").capitalize
      self.class.new(name, @node, @port, @data_type, @default, minimum: minimum, maximum: maximum,
        group: group, label: label, toggle: @toggle, color: @color, binding: @binding)
    end

    def check_range : Nil
      return unless @data_type == "Float" && (lo = @minimum) && (hi = @maximum)
      unless lo < hi
        raise Error.new("Minimum must be less than maximum", code: "invalid_value", path: "range")
      end
      value = AnimationFields.number(@default, @name)
      unless value.in?(lo..hi)
        raise Error.new("Default for #{@name} must be between #{lo} and #{hi}", code: "out_of_range", path: "range")
      end
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "name", @name
        json.field "binding", @binding unless @binding == @name
        json.field "node", @node
        json.field "port", @port
        json.field "type", @data_type
        json.field "default", @default
        if (lo = @minimum) && (hi = @maximum)
          json.field "range", [lo, hi]
        end
        json.field "group", @group unless @group.empty?
        json.field "label", @label
        json.field "toggle", true if @toggle
        json.field "color", true if @color
      end
    end

    def self.from_json_any(raw : JSON::Any, path : String = "parameters") : self
      obj = raw.as_h? || raise Error.new("Parameter must be an object", code: "invalid_value", path: path)
      name = obj["name"]?.try(&.as_s?) || raise Error.new("Missing parameter name", code: "missing_property", path: "#{path}.name")
      node = obj["node"]?.try(&.as_s?) || raise Error.new("Missing parameter node", code: "missing_property", path: "#{path}.node")
      port = obj["port"]?.try(&.as_s?) || raise Error.new("Missing parameter port", code: "missing_property", path: "#{path}.port")
      dtype = obj["type"]?.try(&.as_s?) || "Float"
      default = obj["default"]? || JSON::Any.new(0.0)
      lo, hi = parse_range(obj["range"]?)
      group = obj["group"]?.try(&.as_s?) || "General"
      label = obj["label"]?.try(&.as_s?)
      toggle = obj["toggle"]?.try(&.as_bool?) || false
      color = obj["color"]?.try(&.as_bool?) || (dtype == "Color")
      binding = AnimationFields.string(obj, "binding") if obj.has_key?("binding")
      new(name, node, port, dtype, default, minimum: lo, maximum: hi, group: group, label: label,
        toggle: toggle, color: color, binding: binding)
    end

    private def self.parse_range(raw : JSON::Any?) : Tuple(Float64?, Float64?)
      arr = raw.try(&.as_a?)
      return {nil, nil} unless arr && arr.size == 2
      lo = arr[0].as_f? || arr[0].as_i64?.try(&.to_f64)
      hi = arr[1].as_f? || arr[1].as_i64?.try(&.to_f64)
      {lo, hi}
    end
  end

  # One node inside a `MaterialGraphDocument` or `MaterialFunctionDocument`.
  class MaterialGraphNode
    getter id : String
    getter type : String
    property x : Float64
    property y : Float64
    property title : String?
    getter inputs : Hash(String, JSON::Any)

    def initialize(@id : String, @type : String, @x : Float64 = 0.0, @y : Float64 = 0.0,
                   @title : String? = nil, inputs : Hash(String, JSON::Any) = {} of String => JSON::Any)
      @inputs = inputs.dup
      check_precision(@inputs["precision"]?)
      check_layer_source(@inputs["layer_source"]?)
      MaterialColorRamp.new(@inputs) if @type == "color_ramp"
    end

    private def check_layer_source(value)
      return unless @type == "layer_blend" && value
      return if value.raw.nil?
      unless MaterialLayers::SOURCES.has_key?(value.as_s? || "")
        raise Error.new("Unknown layer source", code: "invalid_value", path: "layer_source")
      end
    end

    def set_input(port : String, value : JSON::Any?) : Nil
      check_layer_source(value) if port == "layer_source"
      check_precision(value) if port == "precision"
      target = @type == "color_ramp" ? @inputs.dup : @inputs
      if value.nil? || value.raw.nil?
        target.delete(port)
      else
        target[port] = value.clone
      end
      MaterialColorRamp.new(target) if @type == "color_ramp"
      @inputs = target
    end

    # Only built-in calculations can change width. Keep storage, texture
    # coordinates, transforms and the mesh interface at their declared types.
    PRECISION_NODES = %w[
      add sub mul div pow mod atan2 min max sqrt abs neg floor ceil fract sin cos tan
      saturate one_minus exp log clamp lerp smoothstep step remap dot cross normalize
      length distance reflect refract blend_overlay blend_multiply blend_screen desaturate contrast
    ].to_set

    def precision_control? : Bool
      PRECISION_NODES.includes?(@type)
    end

    def precision : String
      @inputs["precision"]?.try(&.as_s?) || "inherit"
    end

    def half_math?(setting : String, quality : String?) : Bool
      return false unless precision_control?
      mode = precision == "inherit" ? setting : precision
      mode == "half" || (mode == "tier" && quality == "low")
    end

    private def check_precision(value)
      return unless precision_control? && value
      return if value.raw.nil?
      return if value.as_s?.in?("inherit", "full", "half")
      raise Error.new("Invalid node precision", code: "invalid_value", path: "#{@id}.precision")
    end

    def interpolate? : Bool
      @type == "vertex_interpolator" && @inputs["stage"]?.try(&.as_s?) != "pixel"
    end

    # Both the thumbnail evaluator and the shader scheduler use this choice.
    def branch_port(quality : String? = nil) : String?
      case @type
      when "static_switch"  then @inputs["default"]?.try(&.as_bool?) ? "true_val" : "false_val"
      when "quality_branch" then quality || (@inputs["tier"]?.try(&.as_s?) == "low" ? "low" : "high")
      end
    end

    # Documents saved before seeded noise have no pattern field. Preserve
    # the previous shader until the artist explicitly changes that pattern.
    def noise_pattern : String
      case @inputs["pattern"]?.try(&.as_s?)
      when "tile" then "tile"
      when "free" then "free"
      else             "legacy"
      end
    end

    def noise_octaves : Int32
      return 1 unless @type.in?("noise_perlin", "noise_value")
      (@inputs["octaves"]?.try(&.as_i64?) || 1).clamp(1, 6).to_i
    end

    OCCLUSION_STEPS = {"low" => 8, "medium" => 16, "high" => 32}
    HEIGHT_CHANNELS = {"r", "g", "b", "a"}

    def occlusion_steps : Int32
      OCCLUSION_STEPS[@inputs["quality"]?.try(&.as_s?)]? || OCCLUSION_STEPS["medium"]
    end

    def height_channel : Int32
      HEIGHT_CHANNELS.index(@inputs["channel"]?.try(&.as_s?)) || 0
    end

    def output_ports(registry, functions) : Array(UIGraph::PortSpec)
      return registry.node(@type).outputs unless @type == "function_call"
      path = @inputs["function"]?.try(&.as_s?) || ""
      functions[path]?.try(&.call_type.outputs) || [] of UIGraph::PortSpec
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "id", @id
        json.field "type", @type
        json.field "position", [@x.round(2), @y.round(2)]
        json.field "title", @title if @title
        unless @inputs.empty?
          json.field "inputs" do
            json.object do
              @inputs.keys.sort!.each { |k| json.field k, @inputs[k] }
            end
          end
        end
      end
    end

    def dup : MaterialGraphNode
      cloned = {} of String => JSON::Any
      @inputs.each { |k, v| cloned[k] = v.clone }
      MaterialGraphNode.new(@id, @type, @x, @y, @title, cloned)
    end
  end

  # One directed edge connecting `[from_node, from_port]` to `[to_node, to_port]`.
  record MaterialGraphEdge, from_node : String, from_port : String, to_node : String, to_port : String do
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "from", [@from_node, @from_port]
        json.field "to", [@to_node, @to_port]
      end
    end

    def touches?(node_id : String) : Bool
      @from_node == node_id || @to_node == node_id
    end
  end

  # Static switch declaration (compile-time keyword variant).
  record StaticSwitchSpec, id : String, keyword : String, default : Bool = false,
    label : String? = nil, group : String = "Variants" do
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "id", @id
        json.field "keyword", @keyword
        json.field "default", @default
        json.field "label", @label if @label
        json.field "group", @group
      end
    end
  end

  # Mesh state lives outside the shader stages. Capture it by value so a
  # background build cannot pick up settings from a later edit.
  record MaterialRenderDefaults, alpha : String = "opaque", double_sided : Bool = true,
    casts_shadow : Bool = true, unlit : Bool = false, volume : Bool? = nil do
    include JSON::Serializable
  end

  # Output domain & pipeline settings of a `MaterialGraphDocument`.
  struct MaterialGraphSettings
    BLEND_MODES = %w[opaque cutout blend additive]

    property domain : String
    property blend : String
    property? double_sided : Bool
    property? casts_shadow : Bool
    property variant_budget : Int32
    property? instance_layers = false
    property precision = "full"
    property quality_mode = "fixed"
    property preview_quality = "high"
    property mobile_quality = "low"

    def quality : String?
      case @quality_mode
      when "both"        then @preview_quality
      when "low", "high" then @quality_mode
      end
    end

    def update_options(values)
      if raw = values["instance_layers"]?
        raise Error.new("Expected a boolean", code: "invalid_value", path: "instance_layers") if raw.as_bool?.nil?
        @instance_layers = raw.as_bool
      end
      @precision = choice(values, "precision", @precision, %w[full half tier])
      @quality_mode = choice(values, "quality_mode", @quality_mode, %w[fixed low high both])
      @preview_quality = choice(values, "preview_quality", @preview_quality, %w[low high])
      @mobile_quality = choice(values, "mobile_quality", @mobile_quality, %w[low high])
    end

    private def choice(values, key, current, options)
      raw = values[key]? || return current
      value = raw.as_s?
      return value if value && options.includes?(value)
      raise Error.new("Invalid #{key}", code: "invalid_value", path: key)
    end

    # A volume draws its exit faces and integrates to opaque scene depth.
    # Writing depth or culling the back faces would invalidate that interval.
    def enforce_volume_state
      return unless @domain == "volume"
      @blend = "blend"
      @double_sided = true
      @casts_shadow = false
    end

    def render_defaults : MaterialRenderDefaults
      MaterialRenderDefaults.new(@blend, @double_sided, @casts_shadow, @domain.in?("unlit", "post", "volume"), @domain == "volume" ? true : nil)
    end

    def initialize(@domain : String = "surface", @blend : String = "opaque",
                   @double_sided : Bool = false, @casts_shadow : Bool = true,
                   @variant_budget : Int32 = 32)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "domain", @domain
        json.field "blend", @blend
        json.field "double_sided", @double_sided
        json.field "casts_shadow", @casts_shadow
        json.field "variant_budget", @variant_budget
        json.field "instance_layers", true if @instance_layers
        json.field "precision", @precision unless @precision == "full"
        json.field "quality_mode", @quality_mode
        json.field "preview_quality", @preview_quality
        json.field "mobile_quality", @mobile_quality
      end
    end
  end

  # Shared parsing & graph-mutation helpers for `MaterialGraphDocument` and
  # `MaterialFunctionDocument`.
  module MaterialGraphOps
    extend self

    def parse_port_pair(raw : JSON::Any?, path : String) : Tuple(String, String)
      raise Error.new("Missing port reference", code: "missing_property", path: path) unless raw
      if pair = raw.as_a?
        if pair.size == 2 && (n = pair[0].as_s?) && (p = pair[1].as_s?)
          return {n, p}
        end
      elsif text = raw.as_s?
        n, dot, p = text.rpartition('.')
        return {n, p} unless dot.empty? || n.empty? || p.empty?
      end
      raise Error.new("Expected [node, port] pair", code: "invalid_value", path: path)
    end

    def parse_point(raw : JSON::Any?, default : Tuple(Float64, Float64) = {0.0, 0.0}) : Tuple(Float64, Float64)
      arr = raw.try(&.as_a?)
      return default unless arr && arr.size == 2
      x = MaterialGraphNodes.extract_float(arr[0]?, default[0])
      y = MaterialGraphNodes.extract_float(arr[1]?, default[1])
      {x, y}
    end

    def parse_nodes(raw : JSON::Any?) : Hash(String, MaterialGraphNode)
      result = {} of String => MaterialGraphNode
      return result unless raw
      if arr = raw.as_a?
        arr.each_with_index { |item, i| add_parsed_node(result, nil, item, "nodes[#{i}]") }
      elsif obj = raw.as_h?
        obj.each { |id, item| add_parsed_node(result, id, item, "nodes.#{id}") }
      end
      result
    end

    private def add_parsed_node(result : Hash(String, MaterialGraphNode), key_id : String?, raw : JSON::Any, path : String) : Nil
      obj = raw.as_h? || raise Error.new("Node must be an object", code: "invalid_value", path: path)
      id = key_id || obj["id"]?.try(&.as_s?) || raise Error.new("Missing node id", code: "missing_property", path: "#{path}.id")
      type = obj["type"]?.try(&.as_s?) || raise Error.new("Missing node type", code: "missing_property", path: "#{path}.type")
      x, y = parse_point(obj["position"]?)
      title = obj["title"]?.try(&.as_s?)
      inputs = {} of String => JSON::Any
      (obj["inputs"]?.try(&.as_h?) || obj["properties"]?.try(&.as_h?)).try do |map|
        map.each { |k, v| inputs[k] = v.clone }
      end
      result[id] = MaterialGraphNode.new(id, type, x, y, title, inputs)
    end

    def parse_edges(raw : JSON::Any?) : Array(MaterialGraphEdge)
      list = raw.try(&.as_a?) || return [] of MaterialGraphEdge
      list.map_with_index do |item, i|
        obj = item.as_h? || raise Error.new("Edge must be an object", code: "invalid_value", path: "edges[#{i}]")
        fn, fp = parse_port_pair(obj["from"]?, "edges[#{i}].from")
        tn, tp = parse_port_pair(obj["to"]?, "edges[#{i}].to")
        MaterialGraphEdge.new(fn, fp, tn, tp)
      end
    end

    # Detects whether adding edge `(from_node -> to_node)` creates a cycle.
    def creates_cycle?(edges : Array(MaterialGraphEdge), from_node : String, to_node : String) : Bool
      return true if from_node == to_node
      visited = Set(String).new
      stack = [to_node]
      while current = stack.pop?
        return true if current == from_node
        next unless visited.add?(current)
        edges.each do |edge|
          stack << edge.to_node if edge.from_node == current
        end
      end
      false
    end

    # Converts a `UIGraph::Operation` emitted by `UIGraph::GraphEditor` into
    # JSON operations accepted by `MaterialGraphDocument` / `MaterialFunctionDocument`.
    def ui_operations_to_json(ops : Array(UIGraph::Operation)) : Array(JSON::Any)
      out = [] of JSON::Any
      ops.each do |op|
        case op
        when UIGraph::AddNode
          payload = {
            "op"       => JSON::Any.new("add_node"),
            "id"       => JSON::Any.new(op.id),
            "type"     => JSON::Any.new(op.type),
            "position" => JSON::Any.new([JSON::Any.new(op.x), JSON::Any.new(op.y)]),
          }
          if title = op.title
            payload["title"] = JSON::Any.new(title)
          end
          payload["inputs"] = JSON::Any.new(op.properties) unless op.properties.empty?
          out << JSON::Any.new(payload)
        when UIGraph::RemoveNode
          out << JSON::Any.new({"op" => JSON::Any.new("remove_node"), "id" => JSON::Any.new(op.id)})
        when UIGraph::MoveNodes, UIGraph::SetTitle, UIGraph::AddGroup, UIGraph::UpdateGroup,
             UIGraph::Ungroup, UIGraph::AddComment, UIGraph::UpdateComment, UIGraph::RemoveComment
          out << JSON.parse(op.to_json)
        when UIGraph::Connect
          out << JSON::Any.new({
            "op"   => JSON::Any.new("connect"),
            "from" => JSON::Any.new([JSON::Any.new(op.from.node), JSON::Any.new(op.from.port)]),
            "to"   => JSON::Any.new([JSON::Any.new(op.to.node), JSON::Any.new(op.to.port)]),
          })
        when UIGraph::Disconnect
          payload = {"op" => JSON::Any.new("disconnect")}
          op.from.try { |port| payload["from"] = JSON::Any.new([JSON::Any.new(port.node), JSON::Any.new(port.port)]) }
          op.to.try { |port| payload["to"] = JSON::Any.new([JSON::Any.new(port.node), JSON::Any.new(port.port)]) }
          out << JSON::Any.new(payload)
        when UIGraph::SetProperty
          out << JSON::Any.new({
            "op"    => JSON::Any.new("set_input"),
            "node"  => JSON::Any.new(op.node),
            "port"  => JSON::Any.new(op.name),
            "value" => op.value || JSON::Any.new(nil),
          })
        end
      end
      out
    end
  end

  # Graphs and reusable functions share the canvas editor's layout model.
  # Keep its optional annotations outside shader inputs and compiled assets.
  module MaterialCanvas
    ANNOTATION_OPS = %w[group ungroup update_group add_comment update_comment remove_comment set_title]

    @groups = {} of String => UIGraph::Group
    @comments = {} of String => UIGraph::Comment

    # Each call can have a different signature. Keep the stable function_call
    # type for editing and clipboard operations, resolving its pins per node.
    private class FunctionGraph < UIGraph::Graph
      @interfaces = {} of String => UIGraph::NodeType

      def initialize(registry, data, functions, owner)
        super(registry)
        load(data)
        calls = {} of String => UIGraph::NodeType
        missing = {} of String => Array(String)
        nodes.each do |node|
          if owner.is_a?(MaterialFunctionDocument) && node.type.in?("function_input", "function_output")
            if port = owner.declaration(owner.nodes[node.id])
              @interfaces[node.id] = port.interface_type(node.type)
            end
          end
          next unless node.type == "function_call"
          path = node.properties["function"]?.try(&.as_s?) || ""
          if fn = functions[path]?
            @interfaces[node.id] = calls[path] ||= fn.call_type
          else
            missing[node.id] = node.properties.keys
          end
        end
        restore_call_pins(owner, missing) unless missing.empty?
      end

      # An unresolved asset has no signature. Keep just the sockets used by
      # wires or overrides, even for sparse slots on a damaged reference.
      private def restore_call_pins(owner, missing)
        owner.edges.each do |edge|
          missing[edge.from_node]?.try(&.push(edge.from_port))
          missing[edge.to_node]?.try(&.push(edge.to_port))
        end
        spec = owner.node_registry.node("function_call")
        missing.each do |id, keys|
          pins = keys.uniq!.sort_by! { |key| {key.size, key} }.compact_map { |key| spec.input?(key) || spec.output?(key) }
          @interfaces[id] = UIGraph::NodeType.new(spec.id, spec.title, pins, width: spec.width)
        end
      end

      def node_type?(node : UIGraph::Node) : UIGraph::NodeType?
        @interfaces[node.id]? || super
      end
    end

    def to_ui_graph(functions = {} of String => MaterialFunctionDocument) : UIGraph::Graph
      nodes = @nodes.transform_values do |node|
        entry = {"type" => JSON::Any.new(node.type), "position" => JSON::Any.new([JSON::Any.new(node.x), JSON::Any.new(node.y)])}
        node.title.try { |title| entry["title"] = JSON::Any.new(title) }
        entry["properties"] = JSON::Any.new(node.inputs) unless node.inputs.empty?
        JSON::Any.new(entry)
      end
      edges = @edges.map do |edge|
        JSON::Any.new({
          "from" => JSON::Any.new([JSON::Any.new(edge.from_node), JSON::Any.new(edge.from_port)]),
          "to"   => JSON::Any.new([JSON::Any.new(edge.to_node), JSON::Any.new(edge.to_port)]),
        })
      end
      data = {"nodes" => JSON::Any.new(nodes), "edges" => JSON::Any.new(edges)}
      data["groups"] = JSON.parse(@groups.to_json) unless @groups.empty?
      data["comments"] = JSON.parse(@comments.to_json) unless @comments.empty?
      FunctionGraph.new(@node_registry.to_ui_registry, data, functions, self)
    end

    private def write_annotations(json)
      json.field "groups", @groups unless @groups.empty?
      json.field "comments", @comments unless @comments.empty?
    end

    private def read_annotations(obj)
      @groups.clear
      @comments.clear
      return unless obj.has_key?("groups") || obj.has_key?("comments")
      graph = UIGraph::Graph.parse(@node_registry.to_ui_registry, JSON::Any.new(obj.select("groups", "comments")))
      capture_annotations(graph)
      validate_annotations
    rescue error : UIGraph::Error
      raise Error.new(error.message || error.code, code: "invalid_value", path: error.path)
    end

    private def capture_annotations(graph)
      @groups = graph.groups.sort_by!(&.id).to_h { |item| {item.id, item} }
      @comments = graph.comments.sort_by!(&.id).to_h { |item| {item.id, item} }
    end

    private def validate_annotations
      @groups.each_value do |group|
        if @nodes.has_key?(group.id) || @comments.has_key?(group.id)
          raise Error.new("Duplicate group id #{group.id}", code: "duplicate", path: "groups.#{group.id}")
        end
        group.nodes.each do |id|
          raise Error.new("Unknown group member #{id}", code: "unknown_entity", path: "groups.#{group.id}") unless @nodes.has_key?(id)
        end
      end
      @comments.each_key do |id|
        raise Error.new("Duplicate note id #{id}", code: "duplicate", path: "comments.#{id}") if @nodes.has_key?(id)
      end
    end

    private def apply_canvas_edit(op, obj, item) : Bool
      return false unless ANNOTATION_OPS.includes?(op) || (op == "move_nodes" && (obj.has_key?("groups") || obj.has_key?("comments")))
      graph = to_ui_graph
      edit = UIGraph::Operation.from_json(item)
      graph.apply([edit])
      case edit
      when UIGraph::MoveNodes
        edit.nodes.each do |id|
          target = graph.node(id)
          @nodes[id].x, @nodes[id].y = target.x, target.y
        end
      when UIGraph::SetTitle
        @nodes[edit.node].title = edit.title
      end
      capture_annotations(graph)
      true
    rescue error : UIGraph::Error
      raise Error.new(error.message || error.code, code: "invalid_value", path: error.path)
    end
  end

  # Editable `.matgraph.json` Material Graph asset document (`kind: "material_graph"`).
  #
  # Implements the full operation set from `docs/editor-modes/materials.md` §7:
  # `add_node`, `remove_node`, `move_nodes`, `connect`, `disconnect`, `set_input`,
  # `expose_parameter`, `set_parameter`, `rename_parameter`, `unexpose_parameter`, `set_domain`, `collapse_to_function`,
  # `add_layer`, `move_layer`, `remove_layer`, `add_static_switch`, `replace_document`.
  class MaterialGraphDocument < SnapshotAssetDocument
    include MaterialCanvas

    KIND       = "material_graph"
    EXTENSIONS = [".matgraph.json"]
    OPERATIONS = %w[add_node remove_node move_nodes connect disconnect set_input
      expose_parameter set_parameter rename_parameter unexpose_parameter set_domain collapse_to_function
      add_layer move_layer remove_layer add_static_switch replace_document] + MaterialCanvas::ANNOTATION_OPS

    DOMAIN_ERRORS = {
      "unknown_node"      => "A node id that does not exist in the graph",
      "unknown_node_type" => "A node type that is not registered",
      "unknown_port"      => "A port name that does not exist on the node",
      "unknown_domain"    => "A material domain that is not registered",
      "type_mismatch"     => "Incompatible port types cannot be connected",
      "cycle"             => "Material graphs must be acyclic DAGs",
      "variant_budget"    => "Static switch variant count exceeds the graph's budget",
    }

    getter node_registry : MaterialGraphNodes::Registry
    getter settings : MaterialGraphSettings = MaterialGraphSettings.new
    getter nodes = {} of String => MaterialGraphNode
    getter edges = [] of MaterialGraphEdge
    getter parameters = [] of MaterialParameter
    getter switches = [] of StaticSwitchSpec
    # Collapsed `.matfn.json` payloads emitted by `collapse_to_function` ops.
    getter collapsed_functions = {} of String => JSON::Any

    def initialize(source : String | JSON::Any, @node_registry : MaterialGraphNodes::Registry = MaterialGraphNodes::Registry.default)
      parsed = source.is_a?(String) ? parse_json(source) : source
      restore(parsed)
    end

    def self.blank(domain : String = "surface", node_registry : MaterialGraphNodes::Registry = MaterialGraphNodes::Registry.default) : self
      dom = node_registry.domain(domain)
      tree = JSON.parse({
        "version"  => 1,
        "settings" => {
          "domain"         => dom.id,
          "blend"          => dom.id.in?("sprite", "post") ? "blend" : "opaque",
          "double_sided"   => false,
          "casts_shadow"   => true,
          "variant_budget" => 32,
        },
        "nodes" => {
          "out" => {
            "id"       => "out",
            "type"     => dom.output_node,
            "position" => [520.0, 200.0],
            "inputs"   => node_registry.node(dom.output_node).defaults,
          },
        },
        "edges"      => [] of String,
        "parameters" => [] of String,
        "switches"   => [] of String,
      }.to_json)
      new(tree, node_registry)
    end

    def kind : String
      KIND
    end

    def tree : JSON::Any
      JSON.parse(serialize_json)
    end

    def metadata : Hash(String, JSON::Any)
      {
        "domain"          => JSON::Any.new(@settings.domain),
        "node_count"      => JSON::Any.new(@nodes.size.to_i64),
        "edge_count"      => JSON::Any.new(@edges.size.to_i64),
        "parameter_count" => JSON::Any.new(@parameters.size.to_i64),
        "variant_count"   => JSON::Any.new(variant_count.to_i64),
      }
    end

    # Total shader keyword combinations (`2 ** static_switches`).
    def variant_count : Int32
      count = @nodes.values.count(&.type.==("static_switch"))
      count = @switches.size if @switches.size > count
      count >= 20 ? 1_048_576 : (1 << count)
    end

    private def validate_parameter_names : Nil
      taken = Set(String).new
      @parameters.each_with_index do |param, index|
        [param.name, param.binding].uniq.each do |key|
          if key.strip.empty?
            raise Error.new("Empty material parameter name", code: "invalid_value", path: "parameters[#{index}]")
          end
          unless taken.add?(key)
            raise Error.new("#{key} is already in use", code: "duplicate", path: "parameters[#{index}]")
          end
        end
      end
    end

    def validate : Nil
      validate_parameter_names
      @node_registry.domain(@settings.domain)
      unless MaterialGraphSettings::BLEND_MODES.includes?(@settings.blend)
        raise Error.new("Unknown blend mode #{@settings.blend}", code: "invalid_value", path: "settings.blend")
      end
      @nodes.each_value do |node|
        @node_registry.node(node.type)
      end
      @edges.each_with_index do |edge, idx|
        validate_edge(edge, "edges[#{idx}]")
      end
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      check_revision(expected_revision)
      before = tree
      begin
        operations.each { |item| apply_one(item) }
        refresh_switches
        validate_annotations
        validate
      rescue error
        restore(before)
        raise error
      end
      record(before)
      [JSON::Any.new({"op" => JSON::Any.new("replace_document"), "value" => before})]
    end

    protected def restore(tree : JSON::Any) : Nil
      obj = tree.as_h? || raise Error.new("Material graph must be a JSON object", code: "invalid_json")
      restore_settings(obj["settings"]?)
      @layer_start = obj["layer_start"]?.try(&.as_i?) || 1
      @nodes = MaterialGraphOps.parse_nodes(obj["nodes"]?)
      @edges = MaterialGraphOps.parse_edges(obj["edges"]?)
      read_annotations(obj)
      @parameters = (obj["parameters"]?.try(&.as_a?) || [] of JSON::Any).map_with_index do |param, idx|
        MaterialParameter.from_json_any(param, "parameters[#{idx}]")
      end
      validate_parameter_names
      @switches = parse_switches(obj["switches"]?)
      refresh_switches
    end

    # The palette, paste and dedicated switch operation all create the same
    # node. Keep the serialized index in step with edits and older documents.
    private def refresh_switches : Nil
      previous = @switches.to_h { |entry| {entry.id, entry} }
      @switches = @nodes.values.compact_map do |node|
        next unless node.type == "static_switch"
        entry = previous[node.id]?
        keyword = node.inputs["keyword"]?.try(&.as_s?) || "USE_FEATURE"
        StaticSwitchSpec.new(node.id, keyword.upcase, node.branch_port == "true_val",
          node.title || entry.try(&.label), entry.try(&.group) || "Variants")
      end
    end

    private def restore_settings(raw : JSON::Any?) : Nil
      s = raw.try(&.as_h?) || {} of String => JSON::Any
      domain = s["domain"]?.try(&.as_s?) || "surface"
      blend = s["blend"]?.try(&.as_s?) || "opaque"
      double_sided = s["double_sided"]?.try(&.as_bool?) || false
      casts_shadow = s["casts_shadow"]?.try(&.as_bool?) != false
      budget = s["variant_budget"]?.try(&.as_i?) || 32
      @settings = MaterialGraphSettings.new(domain, blend, double_sided, casts_shadow, budget)
      @settings.update_options(s)
      @settings.enforce_volume_state
    end

    private def parse_switches(raw : JSON::Any?) : Array(StaticSwitchSpec)
      arr = raw.try(&.as_a?) || return [] of StaticSwitchSpec
      arr.compact_map do |item|
        h = item.as_h? || next
        id = h["id"]?.try(&.as_s?) || next
        kw = h["keyword"]?.try(&.as_s?) || next
        StaticSwitchSpec.new(id, kw, h["default"]?.try(&.as_bool?) || false,
          h["label"]?.try(&.as_s?), h["group"]?.try(&.as_s?) || "Variants")
      end
    end

    private def apply_one(item : JSON::Any) : Nil
      obj = AnimationFields.object(item)
      check_operation_revision(obj)
      op = AnimationFields.string(obj, "op")
      apply_canvas_edit(op, obj, item) || apply_graph_op(op, obj) || apply_meta_op(op, obj) ||
        raise Error.new("Unknown material_graph operation #{op}", code: "invalid_value", path: "op")
    end

    private def apply_graph_op(op : String, obj : Hash(String, JSON::Any)) : Bool
      case op
      when "add_layer", "move_layer", "remove_layer" then edit_surface_stack(op, obj)
      when "add_node"                                then op_add_node(obj)
      when "remove_node"                             then op_remove_node(obj)
      when "move_nodes"                              then op_move_nodes(obj)
      when "connect"                                 then op_connect(obj)
      when "disconnect"                              then op_disconnect(obj)
      when "set_input"                               then op_set_input(obj)
      else                                                return false
      end
      true
    end

    private def apply_meta_op(op : String, obj : Hash(String, JSON::Any)) : Bool
      case op
      when "expose_parameter"     then op_expose_parameter(obj)
      when "rename_parameter"     then op_set_parameter(obj, AnimationFields.string(obj, "to").strip)
      when "set_parameter"        then op_set_parameter(obj)
      when "unexpose_parameter"   then op_unexpose_parameter(obj)
      when "set_domain"           then op_set_domain(obj)
      when "collapse_to_function" then op_collapse_to_function(obj)
      when "add_static_switch"    then op_add_static_switch(obj)
      when "replace_document"     then restore(obj["value"]? || raise Error.new("Missing value", code: "missing_property", path: "value"))
      else                             return false
      end
      true
    end

    private def op_add_node(obj : Hash(String, JSON::Any)) : Nil
      id = AnimationFields.string(obj, "id")
      raise Error.new("Node #{id} already exists", code: "duplicate", path: "id") if @nodes.has_key?(id)
      type = AnimationFields.string(obj, "type")
      spec = @node_registry.node(type)
      x, y = MaterialGraphOps.parse_point(obj["position"]?)
      inputs = {} of String => JSON::Any
      spec.defaults.each { |k, v| inputs[k] = v.clone }
      obj["inputs"]?.try(&.as_h?).try &.each { |k, v| inputs[k] = v.clone }
      @nodes[id] = MaterialGraphNode.new(id, type, x, y, obj["title"]?.try(&.as_s?), inputs)
    end

    private def op_remove_node(obj : Hash(String, JSON::Any)) : Nil
      id = AnimationFields.string(obj, "id")
      raise Error.new("Unknown node #{id}", code: "unknown_entity", path: "id", domain: KIND, domain_code: "unknown_node") unless @nodes.delete(id)
      retire_layer_id(id)
      @groups.each_value(&.nodes.delete(id))
      @edges.reject!(&.touches?(id))
      @parameters.reject! { |param| param.node == id }
      @switches.reject! { |entry| entry.id == id }
    end

    private def op_move_nodes(obj : Hash(String, JSON::Any)) : Nil
      if positions = obj["positions"]?.try(&.as_h?)
        positions.each do |id, point|
          node = fetch_node(id)
          node.x, node.y = MaterialGraphOps.parse_point(point, {node.x, node.y})
        end
        return
      end
      ids = AnimationFields.array(obj, "nodes").map { |v| v.as_s? || raise Error.new("Node id must be string", code: "invalid_value", path: "nodes") }
      dx, dy = MaterialGraphOps.parse_point(obj["delta"]?)
      ids.each do |id|
        node = fetch_node(id)
        node.x += dx
        node.y += dy
      end
    end

    private def op_connect(obj : Hash(String, JSON::Any)) : Nil
      fn, fp = MaterialGraphOps.parse_port_pair(obj["from"]?, "from")
      tn, tp = MaterialGraphOps.parse_port_pair(obj["to"]?, "to")
      edge = MaterialGraphEdge.new(fn, fp, tn, tp)
      validate_edge(edge, "connect")
      if MaterialGraphOps.creates_cycle?(@edges, fn, tn)
        raise Error.new("Connecting #{fn}.#{fp} to #{tn}.#{tp} creates a cycle",
          code: "invalid", path: "connect", domain: KIND, domain_code: "cycle")
      end
      @edges.reject! { |e| e.to_node == tn && e.to_port == tp }
      @edges << edge
    end

    private def op_disconnect(obj : Hash(String, JSON::Any)) : Nil
      from_pair = obj["from"]?.try { |v| MaterialGraphOps.parse_port_pair(v, "from") }
      to_pair = obj["to"]?.try { |v| MaterialGraphOps.parse_port_pair(v, "to") }
      unless from_pair || to_pair
        raise Error.new("disconnect requires from and/or to", code: "missing_property", path: "to")
      end
      @edges.reject! do |edge|
        match_from = from_pair.nil? || (edge.from_node == from_pair[0] && edge.from_port == from_pair[1])
        match_to = to_pair.nil? || (edge.to_node == to_pair[0] && edge.to_port == to_pair[1])
        match_from && match_to
      end
    end

    private def op_set_input(obj : Hash(String, JSON::Any)) : Nil
      node_id = AnimationFields.string(obj, "node")
      port = AnimationFields.string(obj, "port")
      node = fetch_node(node_id)
      node.set_input(port, obj["value"]?)
      # Exposed inputs read from the parameter block. An inspector edit must
      # change the inherited default as well as the value shown on the node.
      if index = @parameters.index { |param| param.node == node_id && param.port == port }
        default = node.inputs[port]? || @node_registry.node(node.type).defaults[port]? || JSON::Any.new(0.0)
        @parameters[index] = @parameters[index].with_default(default)
        @parameters[index].check_range
      end
    end

    private def op_expose_parameter(obj : Hash(String, JSON::Any)) : Nil
      node_id = AnimationFields.string(obj, "node")
      port = AnimationFields.string(obj, "port")
      name = AnimationFields.string(obj, "name")
      node = fetch_node(node_id)
      spec = @node_registry.node(node.type)
      dtype = resolved_param_type(obj, node, spec, port)
      default = obj["default"]? || node.inputs[port]? || spec.defaults[port]? || JSON::Any.new(0.0)
      node.inputs[port] = default.clone if obj.has_key?("default")
      lo, hi = parse_range_field(obj["range"]?)
      existing = @parameters.find { |param| param.node == node_id && param.port == port }
      @parameters.delete(existing) if existing
      @parameters << MaterialParameter.new(name, node_id, port, dtype, default.clone,
        minimum: lo, maximum: hi, group: obj["group"]?.try(&.as_s?) || "General",
        label: obj["label"]?.try(&.as_s?),
        toggle: obj["toggle"]?.try(&.as_bool?) || (dtype == "Bool"),
        color: obj["color"]?.try(&.as_bool?) || (dtype == "Color"), binding: existing.try(&.binding))
      @parameters.last.check_range
    end

    private def resolved_param_type(obj : Hash(String, JSON::Any), node : MaterialGraphNode,
                                    spec : MaterialGraphNodes::NodeSpec, port : String) : String
      port_spec = spec.input?(port) || spec.output?(port)
      obj["type"]?.try(&.as_s?) || port_spec.try(&.data_type) || infer_type(node.type, node.inputs[port]?)
    end

    private def op_set_parameter(obj : Hash(String, JSON::Any), target : String? = nil) : Nil
      name = AnimationFields.string(obj, "name")
      target ||= obj.has_key?("to") ? AnimationFields.string(obj, "to").strip : name
      index = @parameters.index(&.name.==(name)) ||
              raise Error.new("Unknown parameter #{name}", code: "unknown_entity", path: "name")
      unless target.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
        raise Error.new("Use letters, digits or _. Start with a letter or _.", code: "invalid_value", path: "to")
      end
      if obj.has_key?("label")
        label = AnimationFields.string(obj, "label").strip.presence || target.tr("_", " ").capitalize
      end
      param = @parameters[index]
      group = obj.has_key?("group") ? (AnimationFields.string(obj, "group").strip.presence || "General") : param.group
      lo, hi = parameter_limits(param, obj["range"]?)
      @parameters[index] = param.renamed(target, label, group: group, minimum: lo, maximum: hi)
      @parameters[index].check_range if obj.has_key?("range")
    end

    private def parameter_limits(param, raw)
      return {param.minimum, param.maximum} unless raw
      if !raw.raw.nil? && param.data_type != "Float"
        raise Error.new("Only scalar numbers support a slider", code: "invalid_value", path: "range")
      end
      parse_range_field(raw)
    end

    private def op_unexpose_parameter(obj : Hash(String, JSON::Any)) : Nil
      if name = obj["name"]?.try(&.as_s?)
        @parameters.reject! { |param| param.name == name }
      else
        node = AnimationFields.string(obj, "node")
        port = AnimationFields.string(obj, "port")
        @parameters.reject! { |param| param.node == node && param.port == port }
      end
    end

    private def change_domain(domain)
      if @settings.domain == "volume" && domain != "volume"
        @settings.blend = domain.in?("sprite", "post") ? "blend" : "opaque"
        @settings.double_sided = false
        @settings.casts_shadow = true
      end
      @settings.domain = domain
    end

    private def op_set_domain(obj : Hash(String, JSON::Any)) : Nil
      domain = obj["domain"]?.try(&.as_s?) || @settings.domain
      dom = @node_registry.domain(domain)
      old_domain = @settings.domain
      change_domain(dom.id)
      if blend = obj["blend"]?.try(&.as_s?)
        raise Error.new("Invalid blend mode #{blend}", code: "invalid_value", path: "blend") unless MaterialGraphSettings::BLEND_MODES.includes?(blend)
        @settings.blend = blend
      end
      @settings.double_sided = obj["double_sided"].as_bool if obj.has_key?("double_sided") && !obj["double_sided"].as_bool?.nil?
      @settings.casts_shadow = obj["casts_shadow"].as_bool if obj.has_key?("casts_shadow") && !obj["casts_shadow"].as_bool?.nil?
      if budget = obj["variant_budget"]?.try(&.as_i?)
        raise Error.new("variant_budget must be >= 1", code: "out_of_range", path: "variant_budget") if budget < 1
        @settings.variant_budget = budget
      end
      @settings.update_options(obj)
      @settings.enforce_volume_state
      swap_output_node(dom) if domain != old_domain
    end

    private def swap_output_node(dom : MaterialGraphNodes::DomainSpec) : Nil
      old_out = @nodes.values.find(&.type.ends_with?("_output"))
      return unless old_out
      spec = @node_registry.node(dom.output_node)
      new_inputs = {} of String => JSON::Any
      spec.defaults.each { |k, v| new_inputs[k] = v.clone }
      old_out.inputs.each { |k, v| new_inputs[k] = v.clone if spec.input?(k) }
      @nodes[old_out.id] = MaterialGraphNode.new(old_out.id, dom.output_node, old_out.x, old_out.y, old_out.title, new_inputs)
      @edges.reject! { |e| e.to_node == old_out.id && spec.input?(e.to_port).nil? }
    end

    private def op_add_static_switch(obj : Hash(String, JSON::Any)) : Nil
      id = AnimationFields.string(obj, "id")
      keyword = AnimationFields.string(obj, "keyword").upcase
      default_val = obj["default"]?.try(&.as_bool?) || false
      x, y = MaterialGraphOps.parse_point(obj["position"]?, {240.0, 180.0})
      raise Error.new("Node #{id} already exists", code: "duplicate", path: "id") if @nodes.has_key?(id)
      @nodes[id] = MaterialGraphNode.new(id, "static_switch", x, y, obj["label"]?.try(&.as_s?),
        {"keyword" => JSON::Any.new(keyword), "default" => JSON::Any.new(default_val)})
      @switches.reject! { |entry| entry.id == id }
      @switches << StaticSwitchSpec.new(id, keyword, default_val, obj["label"]?.try(&.as_s?),
        obj["group"]?.try(&.as_s?) || "Variants")
    end

    private def op_collapse_to_function(obj : Hash(String, JSON::Any)) : Nil
      path = AnimationFields.string(obj, "path")
      selected = extraction_selection(obj)
      call_id = obj["id"]?.try(&.as_s?) || next_node_id("fn")
      raise Error.new("Node #{call_id} already exists", code: "duplicate", path: "id") if @nodes.has_key?(call_id)
      fn_name = obj["name"]?.try(&.as_s?) || File.basename(path, ".matfn.json")
      fn_doc, in_edges, out_edges, cx, cy = build_collapsed_function(selected, fn_name, call_id)
      @collapsed_functions[path] = fn_doc.tree

      @groups.each_value do |group|
        if group.nodes.any? { |id| selected.includes?(id) }
          group.nodes = group.nodes.reject { |id| selected.includes?(id) } + [call_id]
        end
      end
      selected.each { |id| @nodes.delete(id) }
      @edges.reject! { |e| selected.includes?(e.from_node) || selected.includes?(e.to_node) }
      values = {"function" => JSON::Any.new(path)}
      @parameters.each { |param| values[param.port] = param.default.clone if param.node == call_id }
      @nodes[call_id] = MaterialGraphNode.new(call_id, "function_call", cx, cy, fn_name, values)
      in_edges.each { |e| @edges << e }
      out_edges.each { |e| @edges << e }
    end

    private def extraction_selection(obj)
      node_ids = AnimationFields.array(obj, "nodes").map { |v| v.as_s? || raise Error.new("Node id must be string", code: "invalid_value", path: "nodes") }
      raise Error.new("Select at least one node to collapse", code: "invalid_value", path: "nodes") if node_ids.empty?
      selected = node_ids.to_set
      selected.each do |id|
        node = fetch_node(id)
        if node.type.ends_with?("_output")
          raise Error.new("Cannot collapse domain output node #{id} into a function", code: "invalid_value", path: "nodes")
        end
      end

      # Keep exposed constants on the caller. Their editable values have no
      # input socket to connect inside the new function.
      @parameters.each do |param|
        next unless selected.includes?(param.node)
        spec = @node_registry.node(@nodes[param.node].type)
        selected.delete(param.node) unless spec.input?(param.port)
      end
      if selected.empty?
        raise Error.new("Include a node that uses the exposed value", code: "invalid_value", path: "nodes")
      end
      check_extraction_paths(selected)
      selected
    end

    # A path leaving and re-entering the selection would wire the new
    # call to itself. Check before emitting an asset, including during dry runs.
    private def check_extraction_paths(selected)
      outgoing = @edges.group_by(&.from_node)
      pending = [] of String
      @edges.each do |edge|
        pending << edge.to_node if selected.includes?(edge.from_node) && !selected.includes?(edge.to_node)
      end
      visited = Set(String).new
      while id = pending.pop?
        next unless visited.add?(id)
        outgoing[id]?.try &.each do |edge|
          if selected.includes?(edge.to_node)
            raise Error.new("Extraction would create a cycle through #{id}. Include the intervening nodes.",
              code: "invalid", path: "nodes", domain: KIND, domain_code: "cycle")
          end
          pending << edge.to_node
        end
      end
    end

    private def build_collapsed_function(selected : Set(String), name : String, call_id : String)
      sub_nodes = selected.to_a.sort!.map { |id| @nodes[id].dup }
      cx = sub_nodes.sum(&.x) / sub_nodes.size
      cy = sub_nodes.sum(&.y) / sub_nodes.size
      internal_edges = @edges.select { |e| selected.includes?(e.from_node) && selected.includes?(e.to_node) }
      incoming = @edges.select { |e| !selected.includes?(e.from_node) && selected.includes?(e.to_node) }
      outgoing = @edges.select { |e| selected.includes?(e.from_node) && !selected.includes?(e.to_node) }

      fn_nodes = {} of String => MaterialGraphNode
      sub_nodes.each { |node| fn_nodes[node.id] = node }
      fn_edges = internal_edges.dup
      fn_inputs = [] of MaterialFunctionPort
      fn_outputs = [] of MaterialFunctionPort
      rewired_in = [] of MaterialGraphEdge
      rewired_out = [] of MaterialGraphEdge

      # A fan-out is one socket, regardless of how many wires cross the
      # boundary. Sort by source so a saved graph and a live draft agree.
      left = sub_nodes.min_of(&.x) - 280.0
      right = sub_nodes.max_of(&.x) + 280.0
      # Exposed inputs get independent sockets even if they temporarily
      # share a wire. Disconnecting must restore each instance binding.
      exposed = @parameters.each_index.select { |i| selected.includes?(@parameters[i].node) }.to_a
      exposed.sort_by! { |i| @parameters[i].binding }
      local_inputs = internal_edges.map { |e| {e.to_node, e.to_port} }.to_set
      external_inputs = incoming.to_h { |e| { {e.to_node, e.to_port}, e } }
      exposed.each_with_index do |index, idx|
        param = @parameters[index]
        target = {param.node, param.port}
        if local_inputs.includes?(target)
          raise Error.new("Disconnect #{param.name} or leave its source outside the selection", code: "invalid_value", path: "nodes")
        end
        slot = "in_#{idx}"
        id = add_boundary_node(fn_nodes, "input", slot, param.data_type, left, cy + idx * 156.0, param.name)
        fn_inputs << MaterialFunctionPort.new(param.name, param.data_type, param.default.clone)
        fn_edges << MaterialGraphEdge.new(id, "value", param.node, param.port)
        if edge = external_inputs.delete(target)
          rewired_in << MaterialGraphEdge.new(edge.from_node, edge.from_port, call_id, slot)
        end
        @parameters[index] = param.retarget(call_id, slot)
      end
      labels = fn_inputs.map(&.name).to_set
      boundary_sources(external_inputs.values).each do |source, wires|
        idx = fn_inputs.size
        slot = "in_#{idx}"
        dtype = source_type(source)
        label = slot
        while labels.includes?(label)
          label += "_"
        end
        id = add_boundary_node(fn_nodes, "input", slot, dtype, left, cy + idx * 156.0, label)
        fn_inputs << MaterialFunctionPort.new(label, dtype, MaterialFunctionPort.initial_value(dtype))
        wires.each { |edge| fn_edges << MaterialGraphEdge.new(id, "value", edge.to_node, edge.to_port) }
        rewired_in << MaterialGraphEdge.new(source[0], source[1], call_id, slot)
      end

      boundary_sources(outgoing).each_with_index do |(source, wires), idx|
        slot = "out_#{idx}"
        dtype = source_type(source)
        id = add_boundary_node(fn_nodes, "output", slot, dtype, right, cy + idx * 156.0)
        fn_outputs << MaterialFunctionPort.new(slot, dtype, MaterialFunctionPort.initial_value(dtype))
        fn_edges << MaterialGraphEdge.new(source[0], source[1], id, "value")
        wires.each { |edge| rewired_out << MaterialGraphEdge.new(call_id, slot, edge.to_node, edge.to_port) }
      end

      fn_doc = MaterialFunctionDocument.from_parts(name, "Custom", fn_inputs, fn_outputs, fn_nodes, fn_edges, @node_registry)
      {fn_doc, rewired_in, rewired_out, cx, cy}
    end

    private def boundary_sources(edges)
      edges.group_by { |edge| {edge.from_node, edge.from_port} }.to_a.sort_by!(&.first)
    end

    private def source_type(source)
      @node_registry.node(@nodes[source[0]].type).output?(source[1]).try(&.data_type) || "any"
    end

    private def add_boundary_node(nodes, kind, slot, dtype, x, y, label = slot)
      id = "fn_#{slot}"
      while nodes.has_key?(id)
        id += "_"
      end
      nodes[id] = MaterialGraphNode.new(id, "function_#{kind}", x, y, label,
        {"name" => JSON::Any.new(label), "data_type" => JSON::Any.new(dtype)})
      id
    end

    private def next_node_id(prefix : String) : String
      idx = 1
      while @nodes.has_key?("#{prefix}_#{idx}")
        idx += 1
      end
      "#{prefix}_#{idx}"
    end

    private def fetch_node(id : String) : MaterialGraphNode
      @nodes[id]? || raise Error.new("Unknown node #{id}", code: "unknown_entity", path: id, domain: KIND, domain_code: "unknown_node")
    end

    private def validate_edge(edge : MaterialGraphEdge, path : String) : Nil
      from_node = fetch_node(edge.from_node)
      to_node = fetch_node(edge.to_node)
      from_spec = @node_registry.node(from_node.type)
      to_spec = @node_registry.node(to_node.type)
      from_port = from_spec.output?(edge.from_port) || raise Error.new(
        "Node #{edge.from_node} (#{from_node.type}) has no output port #{edge.from_port}",
        code: "unknown_property", path: path, domain: KIND, domain_code: "unknown_port")
      to_port = to_spec.input?(edge.to_port) || raise Error.new(
        "Node #{edge.to_node} (#{to_node.type}) has no input port #{edge.to_port}",
        code: "unknown_property", path: path, domain: KIND, domain_code: "unknown_port")
      if MaterialGraphNodes.type_system.check(from_port.data_type, to_port.data_type).incompatible?
        raise Error.new("Cannot connect #{from_port.data_type} (#{edge.from_node}.#{edge.from_port}) to #{to_port.data_type} (#{edge.to_node}.#{edge.to_port})",
          code: "invalid_value", path: path, domain: KIND, domain_code: "type_mismatch")
      end
    end

    INFER_BY_NODE_TYPE = {
      "color"         => "Color",
      "vec2"          => "Vec2",
      "vec3"          => "Vec3",
      "vec4"          => "Vec4",
      "bool"          => "Bool",
      "texture_param" => "Texture2D",
    }

    private def infer_type(node_type : String, val : JSON::Any?) : String
      if known = INFER_BY_NODE_TYPE[node_type]?
        return known
      end
      if arr = val.try(&.as_a?)
        return {2 => "Vec2", 3 => "Vec3", 4 => "Color"}[arr.size]? || "Float"
      end
      val && !val.as_bool?.nil? ? "Bool" : "Float"
    end

    private def parse_range_field(raw : JSON::Any?) : Tuple(Float64?, Float64?)
      return {nil, nil} if raw.nil? || raw.raw.nil?
      arr = raw.as_a?
      unless arr && arr.size == 2
        raise Error.new("Enter both minimum and maximum", code: "invalid_value", path: "range")
      end
      {AnimationFields.number(arr[0], "Minimum"), AnimationFields.number(arr[1], "Maximum")}
    end

    private def parse_json(source : String) : JSON::Any
      JSON.parse(source)
    rescue ex : JSON::ParseException
      raise Error.new("Invalid material graph JSON: #{ex.message}", code: "invalid_json")
    end

    private def serialize_json : String
      JSON.build do |json|
        json.object do
          json.field "version", 1
          write_annotations(json)
          json.field "settings", @settings
          json.field "layer_start", @layer_start if @layer_start > 1
          json.field "nodes" do
            json.object do
              @nodes.keys.sort!.each { |id| json.field id, @nodes[id] }
            end
          end
          json.field "edges" do
            json.array do
              @edges.sort_by { |e| {e.to_node, e.to_port, e.from_node, e.from_port} }.each(&.to_json(json))
            end
          end
          json.field "parameters", @parameters.sort_by(&.name)
          json.field "switches", @switches.sort_by(&.keyword)
        end
      end
    end
  end

  # Typed input or output port of a reusable `MaterialFunctionDocument`.
  record MaterialFunctionPort, name : String, data_type : String, default : JSON::Any = JSON::Any.new(0.0) do
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "name", @name
        json.field "type", @data_type
        json.field "default", @default
      end
    end

    def interface_type(kind)
      pin = if kind == "function_input"
              UIGraph::PortSpec.output("value", data_type, label: data_type)
            else
              UIGraph::PortSpec.input("value", data_type, label: data_type)
            end
      UIGraph::NodeType.new(kind, name, [pin], width: 176.0)
    end

    def self.initial_value(type : String) : JSON::Any
      return JSON::Any.new(false) if type == "Bool"
      return JSON::Any.new("") if type.in?("Texture2D", "Sampler")
      if vector = MaterialGraphNodes::VECTOR_DEFAULTS[type]?
        return JSON::Any.new(vector[1].map { |part| JSON::Any.new(part) })
      end
      JSON::Any.new(0.0)
    end

    def check_value(value : JSON::Any) : Nil
      valid = case @data_type
              when "Float" then numeric?(value)
              when "Bool"  then !value.as_bool?.nil?
              when "Vec2", "Vec3", "Vec4", "Color"
                parts = value.as_a?
                count = MaterialGraphNodes::VECTOR_DEFAULTS[@data_type][0]
                numeric?(value) || (parts && parts.size == count && parts.all? { |item| numeric?(item) })
              else
                true
              end
      raise Error.new("Expected #{@data_type} for #{@name}", code: "invalid_value", path: @name) unless valid
    end

    private def numeric?(value)
      value.as_i64? || value.as_f?.try(&.finite?)
    end

    def self.from_json_any(raw : JSON::Any) : self
      h = raw.as_h? || raise Error.new("Function port must be an object", code: "invalid_value")
      name = h["name"]?.try(&.as_s?) || "port"
      dtype = h["type"]?.try(&.as_s?) || "Float"
      default = h["default"]? || JSON::Any.new(0.0)
      new(name, dtype, default)
    end
  end

  # Reusable Material Function document (`.matfn.json`, `kind: "material_function"`).
  # Ships with 5 stock built-in templates (`wind_sway`, `detail_blend`,
  # `height_blend`, `parallax_pom`, `stochastic_anti_tile`).
  class MaterialFunctionDocument < SnapshotAssetDocument
    include MaterialCanvas

    KIND       = "material_function"
    EXTENSIONS = [".matfn.json"]
    OPERATIONS = %w[add_node remove_node move_nodes connect disconnect set_input
      set_meta add_input remove_input add_output remove_output replace_document] + MaterialCanvas::ANNOTATION_OPS

    STOCK_TEMPLATES = %w[wind_sway detail_blend height_blend parallax_pom stochastic_anti_tile]

    getter node_registry : MaterialGraphNodes::Registry
    getter name : String = "Custom Function"
    getter category : String = "Functions"
    getter description : String = ""
    getter inputs = [] of MaterialFunctionPort
    getter outputs = [] of MaterialFunctionPort
    getter nodes = {} of String => MaterialGraphNode
    getter edges = [] of MaterialGraphEdge

    def initialize(source : String | JSON::Any, @node_registry : MaterialGraphNodes::Registry = MaterialGraphNodes::Registry.default)
      parsed = source.is_a?(String) ? parse_json(source) : source
      restore(parsed)
    end

    def self.from_parts(name : String, category : String, inputs : Array(MaterialFunctionPort),
                        outputs : Array(MaterialFunctionPort), nodes : Hash(String, MaterialGraphNode),
                        edges : Array(MaterialGraphEdge),
                        node_registry : MaterialGraphNodes::Registry = MaterialGraphNodes::Registry.default,
                        description : String = "") : self
      raw = JSON.build do |json|
        json.object do
          json.field "version", 1
          json.field "name", name
          json.field "category", category
          json.field "description", description
          json.field "inputs", inputs
          json.field "outputs", outputs
          json.field "nodes" do
            json.object { nodes.keys.sort!.each { |id| json.field id, nodes[id] } }
          end
          json.field "edges", edges
        end
      end
      new(raw, node_registry)
    end

    def self.blank(name : String = "New Function", node_registry : MaterialGraphNodes::Registry = MaterialGraphNodes::Registry.default) : self
      nodes = {
        "in_0"  => MaterialGraphNode.new("in_0", "function_input", 80.0, 160.0, "In", {"name" => JSON::Any.new("in_0"), "data_type" => JSON::Any.new("Float")}),
        "out_0" => MaterialGraphNode.new("out_0", "function_output", 440.0, 160.0, "Out", {"name" => JSON::Any.new("out_0"), "data_type" => JSON::Any.new("Float")}),
      }
      edges = [MaterialGraphEdge.new("in_0", "value", "out_0", "value")]
      from_parts(name, "Functions",
        [MaterialFunctionPort.new("in_0", "Float", JSON::Any.new(0.0))],
        [MaterialFunctionPort.new("out_0", "Float", JSON::Any.new(0.0))],
        nodes, edges, node_registry)
    end

    # Builds one of the 5 stock built-in Material Function templates:
    # `wind_sway`, `detail_blend`, `height_blend`, `parallax_pom`, `stochastic_anti_tile`.
    def self.stock(template : String, node_registry : MaterialGraphNodes::Registry = MaterialGraphNodes::Registry.default) : self
      case template
      when "wind_sway"            then stock_wind_sway(node_registry)
      when "detail_blend"         then stock_detail_blend(node_registry)
      when "height_blend"         then stock_height_blend(node_registry)
      when "parallax_pom"         then stock_parallax_pom(node_registry)
      when "stochastic_anti_tile" then stock_stochastic_anti_tile(node_registry)
      else
        raise Error.new("Unknown stock material function #{template}", code: "invalid_value", path: "template")
      end
    end

    private def self.stock_wind_sway(reg : MaterialGraphNodes::Registry) : self
      nodes = {
        "in_amp"  => MaterialGraphNode.new("in_amp", "function_input", 40.0, 360.0, "Amplitude", {"name" => JSON::Any.new("amplitude"), "data_type" => JSON::Any.new("Float")}),
        "in_freq" => MaterialGraphNode.new("in_freq", "function_input", 40.0, 200.0, "Frequency", {"name" => JSON::Any.new("frequency"), "data_type" => JSON::Any.new("Float")}),
        "t"       => MaterialGraphNode.new("t", "time", 40.0, 40.0),
        "phase"   => MaterialGraphNode.new("phase", "mul", 268.0, 120.0),
        "wave"    => MaterialGraphNode.new("wave", "sin", 496.0, 120.0),
        "scaled"  => MaterialGraphNode.new("scaled", "mul", 724.0, 200.0),
        "out_0"   => MaterialGraphNode.new("out_0", "function_output", 952.0, 200.0, "Offset", {"name" => JSON::Any.new("offset"), "data_type" => JSON::Any.new("Float")}),
      }
      edges = [
        MaterialGraphEdge.new("t", "time", "phase", "a"),
        MaterialGraphEdge.new("in_freq", "value", "phase", "b"),
        MaterialGraphEdge.new("phase", "out", "wave", "x"),
        MaterialGraphEdge.new("wave", "out", "scaled", "a"),
        MaterialGraphEdge.new("in_amp", "value", "scaled", "b"),
        MaterialGraphEdge.new("scaled", "out", "out_0", "value"),
      ]
      from_parts("Wind Sway", "Foliage",
        [MaterialFunctionPort.new("amplitude", "Float", JSON::Any.new(0.15)),
         MaterialFunctionPort.new("frequency", "Float", JSON::Any.new(2.0))],
        [MaterialFunctionPort.new("offset", "Float", JSON::Any.new(0.0))],
        nodes, edges, reg, description: "Sinusoidal foliage wind sway displacement")
    end

    private def self.stock_detail_blend(reg : MaterialGraphNodes::Registry) : self
      nodes = {
        "in_base"   => MaterialGraphNode.new("in_base", "function_input", 40.0, 40.0, "Base", {"name" => JSON::Any.new("base"), "data_type" => JSON::Any.new("Color")}),
        "in_detail" => MaterialGraphNode.new("in_detail", "function_input", 40.0, 180.0, "Detail", {"name" => JSON::Any.new("detail"), "data_type" => JSON::Any.new("Color")}),
        "in_str"    => MaterialGraphNode.new("in_str", "function_input", 40.0, 320.0, "Strength", {"name" => JSON::Any.new("strength"), "data_type" => JSON::Any.new("Float")}),
        "overlay"   => MaterialGraphNode.new("overlay", "blend_overlay", 280.0, 160.0),
        "out_0"     => MaterialGraphNode.new("out_0", "function_output", 520.0, 160.0, "Result", {"name" => JSON::Any.new("result"), "data_type" => JSON::Any.new("Color")}),
      }
      edges = [
        MaterialGraphEdge.new("in_base", "value", "overlay", "base"),
        MaterialGraphEdge.new("in_detail", "value", "overlay", "blend"),
        MaterialGraphEdge.new("in_str", "value", "overlay", "opacity"),
        MaterialGraphEdge.new("overlay", "out", "out_0", "value"),
      ]
      from_parts("Detail Blend", "Surface",
        [MaterialFunctionPort.new("base", "Color", JSON.parse("[1,1,1,1]")),
         MaterialFunctionPort.new("detail", "Color", JSON.parse("[0.5,0.5,0.5,1]")),
         MaterialFunctionPort.new("strength", "Float", JSON::Any.new(0.5))],
        [MaterialFunctionPort.new("result", "Color", JSON.parse("[1,1,1,1]"))],
        nodes, edges, reg, description: "Overlay-blends high-frequency surface detail over base albedo")
    end

    private def self.stock_height_blend(reg : MaterialGraphNodes::Registry) : self
      nodes = {
        "in_ha"   => MaterialGraphNode.new("in_ha", "function_input", 40.0, 180.0, "Height A", {"name" => JSON::Any.new("height_a"), "data_type" => JSON::Any.new("Float")}),
        "in_hb"   => MaterialGraphNode.new("in_hb", "function_input", 40.0, 40.0, "Height B", {"name" => JSON::Any.new("height_b"), "data_type" => JSON::Any.new("Float")}),
        "in_mask" => MaterialGraphNode.new("in_mask", "function_input", 40.0, 320.0, "Mask", {"name" => JSON::Any.new("mask"), "data_type" => JSON::Any.new("Float")}),
        "diff"    => MaterialGraphNode.new("diff", "sub", 268.0, 100.0),
        "bias"    => MaterialGraphNode.new("bias", "add", 496.0, 180.0),
        "sharp"   => MaterialGraphNode.new("sharp", "smoothstep", 724.0, 180.0, inputs: {"edge0" => JSON::Any.new(0.35), "edge1" => JSON::Any.new(0.65)}),
        "out_0"   => MaterialGraphNode.new("out_0", "function_output", 952.0, 180.0, "Weight", {"name" => JSON::Any.new("weight"), "data_type" => JSON::Any.new("Float")}),
      }
      edges = [
        MaterialGraphEdge.new("in_hb", "value", "diff", "a"),
        MaterialGraphEdge.new("in_ha", "value", "diff", "b"),
        MaterialGraphEdge.new("diff", "out", "bias", "a"),
        MaterialGraphEdge.new("in_mask", "value", "bias", "b"),
        MaterialGraphEdge.new("bias", "out", "sharp", "x"),
        MaterialGraphEdge.new("sharp", "out", "out_0", "value"),
      ]
      from_parts("Height Blend", "Terrain",
        [MaterialFunctionPort.new("height_a", "Float", JSON::Any.new(0.5)),
         MaterialFunctionPort.new("height_b", "Float", JSON::Any.new(0.5)),
         MaterialFunctionPort.new("mask", "Float", JSON::Any.new(0.5))],
        [MaterialFunctionPort.new("weight", "Float", JSON::Any.new(0.5))],
        nodes, edges, reg, description: "Height-modulated crisp transition mask between two layers")
    end

    private def self.stock_parallax_pom(reg : MaterialGraphNodes::Registry) : self
      nodes = {
        "in_uv"    => MaterialGraphNode.new("in_uv", "function_input", 40.0, 40.0, "UV", {"name" => JSON::Any.new("uv"), "data_type" => JSON::Any.new("Vec2")}),
        "in_h"     => MaterialGraphNode.new("in_h", "function_input", 40.0, 180.0, "Height Map", {"name" => JSON::Any.new("height_map"), "data_type" => JSON::Any.new("Texture2D")}),
        "in_depth" => MaterialGraphNode.new("in_depth", "function_input", 40.0, 320.0, "Depth", {"name" => JSON::Any.new("depth"), "data_type" => JSON::Any.new("Float")}),
        "pom"      => MaterialGraphNode.new("pom", "parallax_occlusion", 280.0, 140.0),
        "out_0"    => MaterialGraphNode.new("out_0", "function_output", 536.0, 100.0, "Parallax UV", {"name" => JSON::Any.new("uv"), "data_type" => JSON::Any.new("Vec2")}),
        "out_1"    => MaterialGraphNode.new("out_1", "function_output", 536.0, 240.0, "Hit Depth", {"name" => JSON::Any.new("hit_depth"), "data_type" => JSON::Any.new("Float")}),
      }
      edges = [
        MaterialGraphEdge.new("in_uv", "value", "pom", "uv"),
        MaterialGraphEdge.new("in_h", "value", "pom", "texture"),
        MaterialGraphEdge.new("in_depth", "value", "pom", "depth"),
        MaterialGraphEdge.new("pom", "out", "out_0", "value"),
        MaterialGraphEdge.new("pom", "hit_depth", "out_1", "value"),
      ]
      from_parts("Parallax POM", "Relief",
        [MaterialFunctionPort.new("uv", "Vec2", JSON.parse("[0,0]")),
         MaterialFunctionPort.new("height_map", "Texture2D", JSON::Any.new("")),
         MaterialFunctionPort.new("depth", "Float", JSON::Any.new(0.04))],
        [MaterialFunctionPort.new("uv", "Vec2", JSON.parse("[0,0]")), MaterialFunctionPort.new("hit_depth", "Float")],
        nodes, edges, reg, description: "Trace a height map for displaced UVs and normalized hit depth")
    end

    private def self.stock_stochastic_anti_tile(reg : MaterialGraphNodes::Registry) : self
      nodes = {
        "in_uv"    => MaterialGraphNode.new("in_uv", "function_input", 40.0, 40.0, "UV", {"name" => JSON::Any.new("uv"), "data_type" => JSON::Any.new("Vec2")}),
        "in_scale" => MaterialGraphNode.new("in_scale", "function_input", 40.0, 200.0, "Scale", {"name" => JSON::Any.new("scale"), "data_type" => JSON::Any.new("Float")}),
        "vor"      => MaterialGraphNode.new("vor", "noise_voronoi", 280.0, 180.0, inputs: {"pattern" => JSON::Any.new("free")}),
        "rot"      => MaterialGraphNode.new("rot", "uv_rotate", 520.0, 40.0),
        "out_0"    => MaterialGraphNode.new("out_0", "function_output", 760.0, 40.0, "Varied UV", {"name" => JSON::Any.new("uv"), "data_type" => JSON::Any.new("Vec2")}),
      }
      edges = [
        MaterialGraphEdge.new("in_uv", "value", "vor", "uv"),
        MaterialGraphEdge.new("in_scale", "value", "vor", "scale"),
        MaterialGraphEdge.new("in_uv", "value", "rot", "uv"),
        MaterialGraphEdge.new("vor", "cell", "rot", "angle"),
        MaterialGraphEdge.new("rot", "out", "out_0", "value"),
      ]
      from_parts("Stochastic Anti-Tile", "UVs",
        [MaterialFunctionPort.new("uv", "Vec2", JSON.parse("[0,0]")),
         MaterialFunctionPort.new("scale", "Float", JSON::Any.new(4.0))],
        [MaterialFunctionPort.new("uv", "Vec2", JSON.parse("[0,0]"))],
        nodes, edges, reg, description: "Breaks visible texture repetition using Voronoi cell UV rotation")
    end

    def kind : String
      KIND
    end

    def tree : JSON::Any
      JSON.parse(serialize_json)
    end

    def metadata : Hash(String, JSON::Any)
      {
        "name"         => JSON::Any.new(@name),
        "category"     => JSON::Any.new(@category),
        "input_count"  => JSON::Any.new(@inputs.size.to_i64),
        "output_count" => JSON::Any.new(@outputs.size.to_i64),
      }
    end

    def call_type : UIGraph::NodeType
      pins = @inputs.map_with_index { |port, i| UIGraph::PortSpec.input("in_#{i}", port.data_type, label: port.name) }
      @outputs.each_with_index { |port, i| pins << UIGraph::PortSpec.output("out_#{i}", port.data_type, label: port.name) }
      UIGraph::NodeType.new("function_call", @name, pins, category: @category, description: @description, width: 192.0)
    end

    def declaration(node : MaterialGraphNode) : MaterialFunctionPort?
      ports = node.type == "function_input" ? @inputs : @outputs
      name = node.inputs["name"]?.try(&.as_s?) || node.id
      ports.find(&.name.==(name))
    end

    def validate : Nil
      @nodes.each_value { |node| @node_registry.node(node.type) }
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      check_revision(expected_revision)
      before = tree
      begin
        operations.each { |item| apply_one(item) }
        validate_annotations
        validate
      rescue error
        restore(before)
        raise error
      end
      record(before)
      [JSON::Any.new({"op" => JSON::Any.new("replace_document"), "value" => before})]
    end

    protected def restore(tree : JSON::Any) : Nil
      obj = tree.as_h? || raise Error.new("Material function must be a JSON object", code: "invalid_json")
      @name = obj["name"]?.try(&.as_s?) || "Material Function"
      @category = obj["category"]?.try(&.as_s?) || "Functions"
      @description = obj["description"]?.try(&.as_s?) || ""
      @inputs = (obj["inputs"]?.try(&.as_a?) || [] of JSON::Any).map { |port| MaterialFunctionPort.from_json_any(port) }
      @outputs = (obj["outputs"]?.try(&.as_a?) || [] of JSON::Any).map { |port| MaterialFunctionPort.from_json_any(port) }
      @nodes = MaterialGraphOps.parse_nodes(obj["nodes"]?)
      @edges = MaterialGraphOps.parse_edges(obj["edges"]?)
      read_annotations(obj)
    end

    private def apply_one(item : JSON::Any) : Nil
      obj = AnimationFields.object(item)
      check_operation_revision(obj)
      op = AnimationFields.string(obj, "op")
      apply_canvas_edit(op, obj, item) || apply_graph_op(op, obj) || apply_meta_op(op, obj) ||
        raise Error.new("Unknown material_function operation #{op}", code: "invalid_value", path: "op")
    end

    private def apply_graph_op(op : String, obj : Hash(String, JSON::Any)) : Bool
      case op
      when "add_node"    then op_add_node(obj)
      when "remove_node" then op_remove_node(obj)
      when "move_nodes"  then op_move_nodes(obj)
      when "connect"     then op_connect(obj)
      when "disconnect"  then op_disconnect(obj)
      when "set_input"   then op_set_input(obj)
      else                    return false
      end
      true
    end

    private def apply_meta_op(op : String, obj : Hash(String, JSON::Any)) : Bool
      case op
      when "set_meta"         then op_set_meta(obj)
      when "add_input"        then append_port(@inputs, obj)
      when "remove_input"     then @inputs.reject! { |port| port.name == AnimationFields.string(obj, "name") }
      when "add_output"       then append_port(@outputs, obj)
      when "remove_output"    then @outputs.reject! { |port| port.name == AnimationFields.string(obj, "name") }
      when "replace_document" then restore(obj["value"]? || raise Error.new("Missing value", code: "missing_property", path: "value"))
      else                         return false
      end
      true
    end

    private def op_set_meta(obj : Hash(String, JSON::Any)) : Nil
      @name = obj["name"].as_s if obj["name"]?.try(&.as_s?)
      @category = obj["category"].as_s if obj["category"]?.try(&.as_s?)
      @description = obj["description"].as_s if obj["description"]?.try(&.as_s?)
    end

    private def append_port(ports, obj) : Nil
      name = AnimationFields.string(obj, "name").strip
      raise Error.new("Enter a port name", code: "invalid_value", path: "name") if name.empty?
      raise Error.new("Port #{name} already exists", code: "duplicate", path: "name") if ports.any?(&.name.==(name))
      type = obj["type"]?.try(&.as_s?) || "Float"
      raise Error.new("Unknown port type", code: "invalid_value", path: "type") unless MaterialGraphNodes::PORT_TYPES.includes?(type)
      port = MaterialFunctionPort.new(name, type, obj["default"]? || MaterialFunctionPort.initial_value(type))
      port.check_value(port.default)
      ports << port
    end

    private def op_add_node(obj : Hash(String, JSON::Any)) : Nil
      id = AnimationFields.string(obj, "id")
      raise Error.new("Node #{id} already exists", code: "duplicate", path: "id") if @nodes.has_key?(id)
      type = AnimationFields.string(obj, "type")
      spec = @node_registry.node(type)
      x, y = MaterialGraphOps.parse_point(obj["position"]?)
      inputs = {} of String => JSON::Any
      spec.defaults.each { |k, v| inputs[k] = v.clone }
      obj["inputs"]?.try(&.as_h?).try &.each { |k, v| inputs[k] = v.clone }
      @nodes[id] = MaterialGraphNode.new(id, type, x, y, obj["title"]?.try(&.as_s?), inputs)
    end

    private def op_remove_node(obj : Hash(String, JSON::Any)) : Nil
      id = AnimationFields.string(obj, "id")
      raise Error.new("Unknown node #{id}", code: "unknown_entity", path: "id") unless @nodes.delete(id)
      @groups.each_value(&.nodes.delete(id))
      @edges.reject!(&.touches?(id))
    end

    private def op_move_nodes(obj : Hash(String, JSON::Any)) : Nil
      if positions = obj["positions"]?.try(&.as_h?)
        positions.each do |id, point|
          node = @nodes[id]? || raise Error.new("Unknown node #{id}", code: "unknown_entity", path: id)
          node.x, node.y = MaterialGraphOps.parse_point(point, {node.x, node.y})
        end
        return
      end
      ids = AnimationFields.array(obj, "nodes").map { |v| v.as_s? || "" }
      dx, dy = MaterialGraphOps.parse_point(obj["delta"]?)
      ids.each do |id|
        node = @nodes[id]? || raise Error.new("Unknown node #{id}", code: "unknown_entity", path: id)
        node.x += dx
        node.y += dy
      end
    end

    private def op_connect(obj : Hash(String, JSON::Any)) : Nil
      fn, fp = MaterialGraphOps.parse_port_pair(obj["from"]?, "from")
      tn, tp = MaterialGraphOps.parse_port_pair(obj["to"]?, "to")
      raise Error.new("Cycle detected", code: "invalid", path: "connect") if MaterialGraphOps.creates_cycle?(@edges, fn, tn)
      @edges.reject! { |e| e.to_node == tn && e.to_port == tp }
      @edges << MaterialGraphEdge.new(fn, fp, tn, tp)
    end

    private def op_disconnect(obj : Hash(String, JSON::Any)) : Nil
      from_pair = obj["from"]?.try { |v| MaterialGraphOps.parse_port_pair(v, "from") }
      to_pair = obj["to"]?.try { |v| MaterialGraphOps.parse_port_pair(v, "to") }
      @edges.reject! do |edge|
        match_from = from_pair.nil? || (edge.from_node == from_pair[0] && edge.from_port == from_pair[1])
        match_to = to_pair.nil? || (edge.to_node == to_pair[0] && edge.to_port == to_pair[1])
        match_from && match_to
      end
    end

    private def op_set_input(obj : Hash(String, JSON::Any)) : Nil
      id = AnimationFields.string(obj, "node")
      port = AnimationFields.string(obj, "port")
      node = @nodes[id]? || raise Error.new("Unknown node #{id}", code: "unknown_entity", path: id)
      if node.type.in?("function_input", "function_output") && port.in?("name", "default")
        return edit_declaration(node, port, obj["value"]? || JSON::Any.new(nil))
      end
      node.set_input(port, obj["value"]?)
    end

    # Callers connect by slot index. Replace the declaration in place and
    # update all local references together, without touching any caller.
    private def edit_declaration(node, property, value) : Nil
      input = node.type == "function_input"
      ports = input ? @inputs : @outputs
      previous = declaration(node) || raise Error.new("Missing function port", path: node.id)
      index = ports.index!(previous)
      if property == "default"
        raise Error.new("Only inputs have defaults", path: node.id) unless input
        previous.check_value(value)
        ports[index] = MaterialFunctionPort.new(previous.name, previous.data_type, value.clone)
        # Older files may have a shadow value on the node itself.
        references(node.type, previous.name).each(&.inputs.delete("default"))
      else
        name = value.as_s?.try(&.strip.presence) || raise Error.new("Enter a port name", code: "invalid_value", path: node.id)
        return if name == previous.name
        raise Error.new("Port #{name} already exists", code: "duplicate", path: node.id) if ports.any?(&.name.==(name))
        references(node.type, previous.name).each do |ref|
          ref.inputs["name"] = JSON::Any.new(name)
          ref.title = name if ref.title.try(&.downcase) == previous.name.downcase
        end
        ports[index] = MaterialFunctionPort.new(name, previous.data_type, previous.default)
      end
    end

    private def references(type, name)
      @nodes.values.select { |entry| entry.type == type && (entry.inputs["name"]?.try(&.as_s?) || entry.id) == name }
    end

    private def parse_json(source : String) : JSON::Any
      JSON.parse(source)
    rescue ex : JSON::ParseException
      raise Error.new("Invalid material function JSON: #{ex.message}", code: "invalid_json")
    end

    private def serialize_json : String
      JSON.build do |json|
        json.object do
          json.field "version", 1
          json.field "name", @name
          json.field "category", @category
          json.field "description", @description
          json.field "inputs", @inputs
          json.field "outputs", @outputs
          json.field "nodes" do
            json.object { @nodes.keys.sort!.each { |id| json.field id, @nodes[id] } }
          end
          json.field "edges", @edges
          write_annotations(json)
        end
      end
    end
  end

  # Editable hand-written `.slang` shader document (`kind: "shader"`).
  # Saves raw Slang text on disk while exposing structured JSON operations
  # (`set_source`, `set_domain`, `replace_document`) for MCP and undo/redo.
  class ShaderDocument < SnapshotAssetDocument
    KIND       = "shader"
    EXTENSIONS = [".slang"]
    OPERATIONS = %w[set_source set_domain replace_document]

    DEFAULT_SOURCE = <<-SLANG
      import garnet.lighting;

      struct CustomParameters {
          [Color] [Label("Base Tint")] float4 tint;
          [Range(0, 1)] [Label("Roughness")] float roughness;
          [Range(0, 1)] [Label("Metallic")] float metallic;
          [Toggle] [Label("Double Bright")] float doubleBright;
      };

      [[vk::binding(9, 0)]] ConstantBuffer<CustomParameters> parameters;

      [shader("fragment")]
      float4 customFragment(Varyings input) : SV_Target {
          float3 baseColor = parameters.tint.rgb * (parameters.doubleBright > 0.5 ? 2.0 : 1.0);
          float3 N = normalize(input.worldNormal);
          float3 lit = baseColor * (garnetIndirect(input) + max(N.y, 0.0) * 0.6);
          return float4(lit, parameters.tint.a);
      }
      SLANG

    getter source : String = DEFAULT_SOURCE
    getter domain : String = "surface"

    def initialize(input : String | JSON::Any)
      if input.is_a?(JSON::Any)
        restore(input)
      else
        stripped = input.lstrip
        if stripped.starts_with?('{')
          begin
            restore(JSON.parse(input))
            return
          rescue JSON::ParseException
          end
        end
        @source = input
      end
    end

    def self.blank(domain : String = "surface") : self
      doc = new(DEFAULT_SOURCE)
      doc.apply_json([JSON::Any.new({"op" => JSON::Any.new("set_domain"), "domain" => JSON::Any.new(domain)})]) if domain != "surface"
      doc
    end

    def kind : String
      KIND
    end

    def tree : JSON::Any
      JSON::Any.new({
        "source" => JSON::Any.new(@source),
        "domain" => JSON::Any.new(@domain),
      })
    end

    # Writes raw `.slang` source code to disk on save.
    def to_json : String
      @source.ends_with?('\n') ? @source : "#{@source}\n"
    end

    def metadata : Hash(String, JSON::Any)
      {
        "domain" => JSON::Any.new(@domain),
        "lines"  => JSON::Any.new(@source.lines.size.to_i64),
      }
    end

    def validate : Nil
      raise Error.new("Shader source cannot be empty", code: "invalid_value", path: "source") if @source.strip.empty?
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      check_revision(expected_revision)
      before = tree
      begin
        operations.each do |item|
          obj = AnimationFields.object(item)
          check_operation_revision(obj)
          case op = AnimationFields.string(obj, "op")
          when "set_source"
            @source = AnimationFields.string(obj, "source")
          when "set_domain"
            @domain = AnimationFields.string(obj, "domain")
          when "replace_document"
            restore(obj["value"]? || raise Error.new("Missing value", code: "missing_property", path: "value"))
          else
            raise Error.new("Unknown shader operation #{op}", code: "invalid_value", path: "op")
          end
        end
        validate
      rescue error
        restore(before)
        raise error
      end
      record(before)
      [JSON::Any.new({"op" => JSON::Any.new("replace_document"), "value" => before})]
    end

    protected def restore(tree : JSON::Any) : Nil
      obj = tree.as_h? || raise Error.new("Shader document must be a JSON object", code: "invalid_json")
      @source = obj["source"]?.try(&.as_s?) || DEFAULT_SOURCE
      @domain = obj["domain"]?.try(&.as_s?) || "surface"
    end
  end

  # `Content::Importer` for `.matgraph.json` assets.
  class MaterialGraphImporter < Content::Importer
    def initialize(@registry : Registry)
    end

    def kind : String
      MaterialGraphDocument::KIND
    end

    def extensions : Array(String)
      MaterialGraphDocument::EXTENSIONS
    end

    def import(source : Content::Source, settings : JSON::Any, output : IO) : Nil
      text = source.open(&.gets_to_end)
      doc = MaterialGraphDocument.new(text)
      doc.validate
      output << doc.to_json
    end
  end

  # `Content::Importer` for `.matfn.json` assets.
  class MaterialFunctionImporter < Content::Importer
    def initialize(@registry : Registry)
    end

    def kind : String
      MaterialFunctionDocument::KIND
    end

    def extensions : Array(String)
      MaterialFunctionDocument::EXTENSIONS
    end

    def import(source : Content::Source, settings : JSON::Any, output : IO) : Nil
      text = source.open(&.gets_to_end)
      doc = MaterialFunctionDocument.new(text)
      doc.validate
      output << doc.to_json
    end
  end

  # `Content::Importer` for `.slang` shader assets.
  class ShaderImporter < Content::Importer
    def initialize(@registry : Registry)
    end

    def kind : String
      ShaderDocument::KIND
    end

    def extensions : Array(String)
      ShaderDocument::EXTENSIONS
    end

    # A plain .slang file can be a compute kernel, a vertex stage, or a
    # shared include. Only opt-in material sources get automatic sidecars.
    # Existing assets explicitly tracked as "shader" bypass discovery.
    def claims?(path : String, absolute_path : String) : Bool
      path.downcase.ends_with?(".material.slang")
    end

    def import(source : Content::Source, settings : JSON::Any, output : IO) : Nil
      text = source.open(&.gets_to_end)
      doc = ShaderDocument.new(text)
      doc.validate
      output << doc.to_json
    end
  end

  # `DocumentType` for `.matgraph.json` (`kind: "material_graph"`).
  class MaterialGraphDocumentType < DocumentType
    def kind : String
      MaterialGraphDocument::KIND
    end

    def extensions : Array(String)
      MaterialGraphDocument::EXTENSIONS
    end

    def open(registry : Registry, source : String | JSON::Any) : AssetDocument
      MaterialGraphDocument.new(source)
    end

    def create_blank(registry : Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : AssetDocument
      case options["template"]?.try(&.as_s?)
      when "terrain_blend" then return terrain_blend
      when "sky"           then return sky
      when "soft_particle" then return soft_particle
      when "fog_volume"    then return fog_volume
      end
      domain = options["domain"]?.try(&.as_s?) || "surface"
      MaterialGraphDocument.blank(domain)
    end

    private def sky
      graph = MaterialGraphDocument.blank("post")
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"set_domain","blend":"opaque","casts_shadow":false},
          {"op":"add_node","type":"sky_direction","id":"sky","position":[-240,80]},
          {"op":"add_node","type":"smoothstep","id":"rise","position":[0,50]},
          {"op":"add_node","type":"lerp","id":"gradient","position":[260,0]},
          {"op":"move_nodes","positions":{"out":[540,0]}},
          {"op":"connect","from":["sky","height"],"to":["rise","x"]},
          {"op":"connect","from":["rise","out"],"to":["gradient","t"]},
          {"op":"connect","from":["gradient","out"],"to":["out","color"]},
          {"op":"expose_parameter","node":"rise","port":"edge1","name":"falloff","label":"Gradient height","group":"Sky","range":[0.01,1.0],"default":0.65},
          {"op":"expose_parameter","node":"gradient","port":"a","name":"horizon","label":"Horizon","group":"Sky","color":true,"default":[0.78,0.9,1,1]},
          {"op":"expose_parameter","node":"gradient","port":"b","name":"zenith","label":"Zenith","group":"Sky","color":true,"default":[0.04,0.23,0.68,1]}
        ]
        JSON
      MaterialGraphDocument.new(graph.tree)
    end

    private def fog_volume
      graph = MaterialGraphDocument.blank("volume")
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"expose_parameter","node":"out","port":"density","name":"fog_density","label":"Density","group":"Fog","range":[0.0,8.0]},
          {"op":"expose_parameter","node":"out","port":"base_color","name":"fog_color","label":"Albedo","group":"Fog"},
          {"op":"expose_parameter","node":"out","port":"emission","name":"fog_emission","label":"Emission","group":"Fog"}
        ]
        JSON
      MaterialGraphDocument.new(graph.tree)
    end

    private def soft_particle
      graph = MaterialGraphDocument.blank("unlit")
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"set_domain","blend":"blend","double_sided":true,"casts_shadow":false},
          {"op":"add_node","type":"particle_info","id":"particle","position":[-270,30]},
          {"op":"add_node","type":"gradient_radial","id":"shape","position":[-270,310]},
          {"op":"add_node","type":"depth_fade","id":"depth","position":[-270,510]},
          {"op":"add_node","type":"mul","id":"life","position":[0,80]},
          {"op":"add_node","type":"mul","id":"edge","position":[0,340]},
          {"op":"add_node","type":"mul","id":"opacity","position":[260,260]},
          {"op":"add_node","type":"vertex_color","id":"curve","position":[0,-130]},
          {"op":"add_node","type":"vec3","id":"tint","position":[0,-270]},
          {"op":"add_node","type":"blend_multiply","id":"shade","position":[260,-170]},
          {"op":"add_node","type":"mul","id":"fade","position":[500,260]},
          {"op":"move_nodes","positions":{"out":[760,100]}},
          {"op":"connect","from":["particle","uv"],"to":["shape","uv"]},
          {"op":"connect","from":["curve","rgba"],"to":["shade","blend"]},
          {"op":"connect","from":["tint","value"],"to":["shade","base"]},
          {"op":"connect","from":["shade","out"],"to":["out","color"]},
          {"op":"connect","from":["curve","a"],"to":["fade","a"]},
          {"op":"connect","from":["particle","remaining"],"to":["life","a"]},
          {"op":"connect","from":["particle","intensity"],"to":["life","b"]},
          {"op":"connect","from":["shape","out"],"to":["edge","a"]},
          {"op":"connect","from":["depth","out"],"to":["edge","b"]},
          {"op":"connect","from":["life","out"],"to":["opacity","a"]},
          {"op":"connect","from":["edge","out"],"to":["opacity","b"]},
          {"op":"connect","from":["opacity","out"],"to":["fade","b"]},
          {"op":"connect","from":["fade","out"],"to":["out","alpha"]},
          {"op":"expose_parameter","node":"tint","port":"value","name":"particle_color","label":"Color","group":"Particle","color":true,"default":[1,0.6,0.2]},
          {"op":"expose_parameter","node":"shape","port":"radius","name":"radius","label":"Radius","group":"Particle","range":[0.01,0.5]},
          {"op":"expose_parameter","node":"depth","port":"distance","name":"softness","label":"Fade distance","group":"Particle","default":0.45,"range":[0.01,5.0]}
        ]
        JSON
      MaterialGraphDocument.new(graph.tree)
    end

    private def terrain_blend
      graph = MaterialGraphDocument.blank("terrain_layer")
      ops = JSON.parse(<<-JSON).as_a
        [
          {"op":"add_node","type":"terrain_splat","id":"paint","position":[0,200]},
          {"op":"add_node","type":"terrain_blend","id":"layers","position":[260,200]},
          {"op":"connect","from":["paint","weights"],"to":["layers","weights"]},
          {"op":"connect","from":["layers","rgb"],"to":["out","base_color"]},
          {"op":"connect","from":["layers","value"],"to":["out","roughness"]},
          {"op":"expose_parameter","node":"layers","port":"values","name":"layer_roughness",
           "label":"Roughness · sand, grass, earth, rock","group":"Terrain"}
        ]
        JSON
      %w[sand grass earth rock].each do |layer|
        ops << JSON.parse({op: "expose_parameter", node: "layers", port: layer, name: "layer_#{layer}",
                           color: true, label: layer.capitalize, group: "Terrain"}.to_json)
      end
      graph.apply_json(ops)
      MaterialGraphDocument.new(graph.tree)
    end

    def document_schema(registry : Registry, subschema : String? = nil) : JSON::Any
      JSON.parse({
        "$schema"    => "https://json-schema.org/draft/2020-12/schema",
        "title"      => "Garnet Material Graph",
        "type"       => "object",
        "required"   => %w[version settings nodes edges],
        "properties" => {
          "version"    => {"type" => "integer", "const" => 1},
          "settings"   => {"type" => "object"},
          "nodes"      => {"type" => "object"},
          "edges"      => {"type" => "array"},
          "groups"     => {"type" => "object"},
          "comments"   => {"type" => "object"},
          "parameters" => {"type" => "array"},
          "switches"   => {"type" => "array"},
        },
      }.to_json)
    end

    def operations_schema(registry : Registry) : JSON::Any
      AnimationFields.schema("Material Graph Operations", MaterialGraphDocument::OPERATIONS)
    end

    def importer(registry : Registry) : Content::Importer?
      MaterialGraphImporter.new(registry)
    end

    def error_codes : Hash(String, String)
      MaterialGraphDocument::DOMAIN_ERRORS
    end
  end

  # `DocumentType` for `.matfn.json` (`kind: "material_function"`).
  class MaterialFunctionDocumentType < DocumentType
    def kind : String
      MaterialFunctionDocument::KIND
    end

    def extensions : Array(String)
      MaterialFunctionDocument::EXTENSIONS
    end

    def open(registry : Registry, source : String | JSON::Any) : AssetDocument
      MaterialFunctionDocument.new(source)
    end

    def create_blank(registry : Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : AssetDocument
      if template = options["template"]?.try(&.as_s?)
        return MaterialFunctionDocument.stock(template)
      end
      MaterialFunctionDocument.blank(options["name"]?.try(&.as_s?) || "New Function")
    end

    def document_schema(registry : Registry, subschema : String? = nil) : JSON::Any
      JSON.parse({
        "$schema"    => "https://json-schema.org/draft/2020-12/schema",
        "title"      => "Garnet Material Function",
        "type"       => "object",
        "required"   => %w[version name inputs outputs nodes edges],
        "properties" => {"groups" => {"type" => "object"}, "comments" => {"type" => "object"}},
      }.to_json)
    end

    def operations_schema(registry : Registry) : JSON::Any
      AnimationFields.schema("Material Function Operations", MaterialFunctionDocument::OPERATIONS)
    end

    def importer(registry : Registry) : Content::Importer?
      MaterialFunctionImporter.new(registry)
    end
  end

  # `DocumentType` for `.slang` shaders (`kind: "shader"`).
  class ShaderDocumentType < DocumentType
    def kind : String
      ShaderDocument::KIND
    end

    def extensions : Array(String)
      ShaderDocument::EXTENSIONS
    end

    def open(registry : Registry, source : String | JSON::Any) : AssetDocument
      ShaderDocument.new(source)
    end

    def create_blank(registry : Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : AssetDocument
      ShaderDocument.blank(options["domain"]?.try(&.as_s?) || "surface")
    end

    def document_schema(registry : Registry, subschema : String? = nil) : JSON::Any
      JSON.parse({
        "$schema"  => "https://json-schema.org/draft/2020-12/schema",
        "title"    => "Garnet Slang Shader",
        "type"     => "object",
        "required" => %w[source domain],
      }.to_json)
    end

    def operations_schema(registry : Registry) : JSON::Any
      AnimationFields.schema("Shader Operations", ShaderDocument::OPERATIONS)
    end

    def importer(registry : Registry) : Content::Importer?
      ShaderImporter.new(registry)
    end
  end
end

require "./material_layers"
