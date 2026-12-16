require "garnet-animation"
require "garnet-ui-graph"

module Garnet::Editor
  # Bidirectional projection between one `Animation::GraphLayer` of an
  # `Animation::AnimationGraph` (`.animgraph.json`) and a `UIGraph::Graph`
  # canvas so `UIGraph::GraphEditor` edits animation state machines through
  # `SceneData::AnimGraphDocument` operations.
  module AnimationGraphProjection
    alias A = Garnet::Animation
    alias UG = Garnet::UIGraph

    ENTRY_ID  = "entry"
    ANY_ID    = "any"
    PORT_IN   = "in"
    PORT_OUT  = "out"
    FLOW_TYPE = "flow"

    NODE_ENTRY   = "entry"
    NODE_ANY     = "any"
    NODE_CLIP    = "clip"
    NODE_BLEND1D = "blend1d"
    NODE_BLEND2D = "blend2d"

    ENTRY_POS = {-220.0, 40.0}
    ANY_POS   = {-220.0, 160.0}

    # Builds the `UIGraph::Registry` describing state-machine node types.
    def self.registry : UG::Registry
      reg = UG::Registry.new("animgraph", cycles: :allow, reroute: false)
      reg.register(UG::NodeType.new(
        NODE_ENTRY, "Entry",
        [UG::PortSpec.output(PORT_OUT, FLOW_TYPE, label: "Start", multiplicity: :single)],
        category: "Flow", width: 120.0, keywords: ["start", "initial"],
      ))
      reg.register(UG::NodeType.new(
        NODE_ANY, "Any State",
        [UG::PortSpec.output(PORT_OUT, FLOW_TYPE, label: "Out", multiplicity: :multiple)],
        category: "Flow", width: 130.0, keywords: ["global", "any"],
      ))
      reg.register(UG::NodeType.new(
        NODE_CLIP, "Clip State",
        [
          UG::PortSpec.input(PORT_IN, FLOW_TYPE, label: "In", multiplicity: :multiple),
          UG::PortSpec.output(PORT_OUT, FLOW_TYPE, label: "Out", multiplicity: :multiple),
        ],
        category: "States", width: 170.0, keywords: ["clip", "motion", "anim"],
      ))
      reg.register(UG::NodeType.new(
        NODE_BLEND1D, "Blend Space 1D",
        [
          UG::PortSpec.input(PORT_IN, FLOW_TYPE, label: "In", multiplicity: :multiple),
          UG::PortSpec.output(PORT_OUT, FLOW_TYPE, label: "Out", multiplicity: :multiple),
        ],
        category: "States", width: 185.0, keywords: ["blend", "1d", "locomotion"],
      ))
      reg.register(UG::NodeType.new(
        NODE_BLEND2D, "Blend Space 2D",
        [
          UG::PortSpec.input(PORT_IN, FLOW_TYPE, label: "In", multiplicity: :multiple),
          UG::PortSpec.output(PORT_OUT, FLOW_TYPE, label: "Out", multiplicity: :multiple),
        ],
        category: "States", width: 185.0, keywords: ["blend", "2d", "strafe"],
      ))
      reg
    end

    # Breadth-first columns keep cycles stable and disconnected states visible.
    def self.arrange(layer : A::GraphLayer) : Array(JSON::Any)
      depth = {layer.initial_state => 0}
      pending = Deque{layer.initial_state}
      until pending.empty?
        source = pending.shift
        layer.transitions.each do |rule|
          next unless rule.from == source || rule.from.nil?
          next if depth.has_key?(rule.to)
          depth[rule.to] = depth[source] + 1
          pending << rule.to
        end
      end
      rows = Hash(Int32, Int32).new(0)
      last = depth.values.max + 1
      layer.states.map do |state|
        col = depth.fetch(state.name, last)
        pos = [40.0 + col * 260, 40.0 + rows[col] * 150]
        rows[col] += 1
        JSON.parse({op: "set_graph_node_position", layer: layer.name, state: state.name, position: pos}.to_json)
      end
    end

    # Projects *layer* of *anim_graph* into a fresh `UIGraph::Graph`.
    def self.build(anim_graph : A::AnimationGraph, layer_name : String, reg : UG::Registry = registry) : UG::Graph
      layer = anim_graph.layers.find(&.name.==(layer_name)) || anim_graph.layers.first
      nodes = {} of String => JSON::Any
      edges = [] of JSON::Any
      seen_edges = Set(Tuple(String, String)).new

      nodes[ENTRY_ID] = node_json(NODE_ENTRY, ENTRY_POS, "Entry", nil)
      nodes[ANY_ID] = node_json(NODE_ANY, ANY_POS, "Any State", nil)

      state_ids = {} of String => String
      layer.states.each_with_index do |state, idx|
        id = state_node_id(state.name, state_ids)
        state_ids[state.name] = id
        pos = state.position || default_position(idx)
        type_id = motion_node_type(state.motion)
        nodes[id] = node_json(type_id, pos, state.name, state.name)
      end

      if initial_id = state_ids[layer.initial_state]?
        add_unique_edge(edges, seen_edges, ENTRY_ID, initial_id)
      end

      layer.transitions.each do |transition|
        from_id = transition.from ? state_ids[transition.from]? : ANY_ID
        to_id = state_ids[transition.to]?
        next unless from_id && to_id
        add_unique_edge(edges, seen_edges, from_id, to_id)
      end

      tree = JSON::Any.new({
        "nodes" => JSON::Any.new(nodes),
        "edges" => JSON::Any.new(edges),
      })
      UG::Graph.parse(reg, tree)
    end

    # Returns the `StateNode#name` represented by *node_id*, or `nil` for Entry/Any.
    def self.state_name(graph : UG::Graph, node_id : String) : String?
      return if node_id == ENTRY_ID || node_id == ANY_ID
      node = graph.node?(node_id) || return
      node.properties["state"]?.try(&.as_s?) || node.title
    end

    # Returns the node id representing *state_name* in *graph*, or `nil`.
    def self.node_id_for_state(graph : UG::Graph, state_name : String) : String?
      graph.nodes.find { |node| node.properties["state"]?.try(&.as_s?) == state_name }.try(&.id)
    end

    # Returns the `(from_state_or_nil, to_state)` pair for a canvas *edge*, or `nil`
    # when *edge* is the Entry → Initial State link.
    def self.edge_endpoints(graph : UG::Graph, edge : UG::Edge) : Tuple(String?, String)?
      return if edge.from.node == ENTRY_ID
      to_state = state_name(graph, edge.to.node) || return
      from_state = edge.from.node == ANY_ID ? nil : (state_name(graph, edge.from.node) || return)
      {from_state, to_state}
    end

    # Translates a batch of `UIGraph::Operation`s produced by `GraphEditor#on_edit`
    # into `SceneData::AnimGraphDocument` JSON operations targeting *layer_name*.
    def self.translate_operations(
      anim_graph : A::AnimationGraph,
      layer_name : String,
      canvas_graph : UG::Graph,
      operations : Array(UG::Operation),
      *,
      default_clip : String = "idle",
    ) : Array(JSON::Any)
      layer = anim_graph.layers.find(&.name.==(layer_name)) || return [] of JSON::Any
      result = [] of JSON::Any
      added_nodes = {} of String => String
      existing_names = layer.states.map(&.name).to_set
      existing_params = anim_graph.parameters.to_h { |param| {param.name, param.kind.float?} }

      operations.each do |operation|
        case operation
        when UG::AddNode
          translate_add_node(layer_name, operation, existing_names, existing_params, added_nodes, default_clip, result)
        when UG::RemoveNode
          translate_remove_node(layer, canvas_graph, operation, result)
        when UG::MoveNodes
          translate_move_nodes(layer, canvas_graph, operation, result)
        when UG::Connect
          translate_connect(layer, canvas_graph, added_nodes, operation, result)
        when UG::Disconnect
          translate_disconnect(layer, canvas_graph, operation, result)
        when UG::SetTitle
          translate_set_title(layer_name, canvas_graph, operation, result)
        end
      end
      result
    end

    private def self.translate_add_node(
      layer_name : String,
      operation : UG::AddNode,
      existing_names : Set(String),
      existing_params : Hash(String, Bool),
      added_nodes : Hash(String, String),
      default_clip : String,
      out_ops : Array(JSON::Any),
    ) : Nil
      return if operation.type == NODE_ENTRY || operation.type == NODE_ANY
      base_name = operation.title.try(&.strip).presence || default_state_base(operation.type)
      name = unique_name(base_name, existing_names)
      existing_names << name
      added_nodes[operation.id] = name

      motion = build_motion_for_type(operation.type, default_clip, existing_params, out_ops)
      out_ops << JSON::Any.new({
        "op"       => JSON::Any.new("set_state"),
        "layer"    => JSON::Any.new(layer_name),
        "name"     => JSON::Any.new(name),
        "motion"   => motion,
        "position" => JSON::Any.new([JSON::Any.new(operation.x.round(1)), JSON::Any.new(operation.y.round(1))]),
      })
    end

    private def self.build_motion_for_type(
      type_id : String,
      default_clip : String,
      existing_params : Hash(String, Bool),
      out_ops : Array(JSON::Any),
    ) : JSON::Any
      case type_id
      when NODE_BLEND1D
        param = ensure_float_param("blend", existing_params, out_ops)
        A::StateMotion.blend_1d(A::BlendSpace1D.new(param, [A::BlendSample1D.new(default_clip, 0.0)])).to_json_any
      when NODE_BLEND2D
        px = ensure_float_param("move_x", existing_params, out_ops)
        py = ensure_float_param("move_y", existing_params, out_ops)
        A::StateMotion.blend_2d(A::BlendSpace2D.new(px, py, [A::BlendSample2D.new(default_clip, 0.0, 0.0)])).to_json_any
      else
        A::StateMotion.clip(default_clip).to_json_any
      end
    end

    private def self.ensure_float_param(preferred : String, existing : Hash(String, Bool), out_ops : Array(JSON::Any)) : String
      return preferred if existing[preferred]?
      preferred = unique_name(preferred, existing.keys.to_set)
      existing[preferred] = true
      out_ops << JSON::Any.new({
        "op"      => JSON::Any.new("set_parameter"),
        "name"    => JSON::Any.new(preferred),
        "kind"    => JSON::Any.new("float"),
        "default" => JSON::Any.new(0.0),
      })
      preferred
    end

    private def self.translate_remove_node(
      layer : A::GraphLayer,
      canvas_graph : UG::Graph,
      operation : UG::RemoveNode,
      out_ops : Array(JSON::Any),
    ) : Nil
      name = state_name(canvas_graph, operation.id) || return
      return if layer.states.size <= 1
      if layer.initial_state == name
        fallback = layer.states.find { |candidate| candidate.name != name } || return
        out_ops << JSON::Any.new({
          "op"    => JSON::Any.new("set_initial_state"),
          "layer" => JSON::Any.new(layer.name),
          "state" => JSON::Any.new(fallback.name),
        })
      end
      out_ops << JSON::Any.new({
        "op"    => JSON::Any.new("remove_state"),
        "layer" => JSON::Any.new(layer.name),
        "name"  => JSON::Any.new(name),
      })
    end

    private def self.translate_move_nodes(
      layer : A::GraphLayer,
      canvas_graph : UG::Graph,
      operation : UG::MoveNodes,
      out_ops : Array(JSON::Any),
    ) : Nil
      operation.nodes.each do |node_id|
        name = state_name(canvas_graph, node_id) || next
        node = canvas_graph.node?(node_id) || next
        nx = (node.x + operation.dx).round(1)
        ny = (node.y + operation.dy).round(1)
        out_ops << JSON::Any.new({
          "op"       => JSON::Any.new("set_graph_node_position"),
          "layer"    => JSON::Any.new(layer.name),
          "state"    => JSON::Any.new(name),
          "position" => JSON::Any.new([JSON::Any.new(nx), JSON::Any.new(ny)]),
        })
      end
    end

    private def self.translate_connect(
      layer : A::GraphLayer,
      canvas_graph : UG::Graph,
      added_nodes : Hash(String, String),
      operation : UG::Connect,
      out_ops : Array(JSON::Any),
    ) : Nil
      to_state = added_nodes[operation.to.node]? || state_name(canvas_graph, operation.to.node) || return
      if operation.from.node == ENTRY_ID
        out_ops << JSON::Any.new({
          "op"    => JSON::Any.new("set_initial_state"),
          "layer" => JSON::Any.new(layer.name),
          "state" => JSON::Any.new(to_state),
        })
        return
      end

      from_state = if operation.from.node == ANY_ID
                     nil
                   else
                     added_nodes[operation.from.node]? || state_name(canvas_graph, operation.from.node) || return
                   end

      fields = {
        "op"            => JSON::Any.new("add_transition"),
        "layer"         => JSON::Any.new(layer.name),
        "to"            => JSON::Any.new(to_state),
        "duration"      => JSON::Any.new(0.2),
        "conditions"    => JSON::Any.new([] of JSON::Any),
        "has_exit_time" => JSON::Any.new(!from_state.nil?),
        "exit_time"     => JSON::Any.new(from_state.nil? ? 0.0 : 0.9),
      }
      fields["from"] = JSON::Any.new(from_state) if from_state
      out_ops << JSON::Any.new(fields)
    end

    private def self.translate_disconnect(
      layer : A::GraphLayer,
      canvas_graph : UG::Graph,
      operation : UG::Disconnect,
      out_ops : Array(JSON::Any),
    ) : Nil
      from_ref = operation.from
      to_ref = operation.to
      return if from_ref.try(&.node) == ENTRY_ID

      filter_to = to_ref ? (state_name(canvas_graph, to_ref.node) || return) : nil
      from_filter = resolve_disconnect_from(canvas_graph, from_ref)
      return unless from_filter

      has_from, filter_from = from_filter
      indices = matching_transition_indices(layer, has_from, filter_from, filter_to)
      if indices.size > 1
        raise ArgumentError.new("This connection represents several transitions. Select the arrow and remove individual rules in the Inspector.")
      end
      indices.reverse_each do |idx|
        out_ops << JSON::Any.new({
          "op"    => JSON::Any.new("remove_transition"),
          "layer" => JSON::Any.new(layer.name),
          "index" => JSON::Any.new(idx.to_i64),
        })
      end
    end

    private def self.resolve_disconnect_from(canvas_graph : UG::Graph, from_ref : UG::PortRef?) : Tuple(Bool, String?)?
      return {false, nil} unless from_ref
      return {true, nil} if from_ref.node == ANY_ID
      name = state_name(canvas_graph, from_ref.node) || return
      {true, name}
    end

    private def self.matching_transition_indices(
      layer : A::GraphLayer,
      has_from : Bool,
      filter_from : String?,
      filter_to : String?,
    ) : Array(Int32)
      indices = [] of Int32
      layer.transitions.each_with_index do |transition, idx|
        from_ok = !has_from || transition.from == filter_from
        to_ok = filter_to.nil? || transition.to == filter_to
        indices << idx if from_ok && to_ok
      end
      indices
    end

    private def self.translate_set_title(
      layer_name : String,
      canvas_graph : UG::Graph,
      operation : UG::SetTitle,
      out_ops : Array(JSON::Any),
    ) : Nil
      old_name = state_name(canvas_graph, operation.node) || return
      new_name = operation.title.try(&.strip) || return
      return if new_name.empty? || new_name == old_name
      out_ops << JSON::Any.new({
        "op"    => JSON::Any.new("rename_state"),
        "layer" => JSON::Any.new(layer_name),
        "name"  => JSON::Any.new(old_name),
        "to"    => JSON::Any.new(new_name),
      })
    end

    private def self.state_node_id(name : String, existing : Hash(String, String)) : String
      slug = String.build do |io|
        io << "state:"
        name.each_char do |char|
          io << ((char.ascii_alphanumeric? || char.in?('_', '-', ':')) ? char : '_')
        end
      end
      candidate = slug
      counter = 2
      while existing.has_value?(candidate)
        candidate = "#{slug}_#{counter}"
        counter += 1
      end
      candidate
    end

    private def self.motion_node_type(motion : A::StateMotion) : String
      if motion.blend2d
        NODE_BLEND2D
      elsif motion.blend1d
        NODE_BLEND1D
      else
        NODE_CLIP
      end
    end

    private def self.default_position(index : Int32) : Tuple(Float64, Float64)
      col = index % 3
      row = index // 3
      {40.0 + col * 240.0, 40.0 + row * 140.0}
    end

    private def self.default_state_base(type_id : String) : String
      case type_id
      when NODE_BLEND1D then "blend_1d"
      when NODE_BLEND2D then "blend_2d"
      else                   "state"
      end
    end

    private def self.unique_name(base : String, existing : Set(String)) : String
      return base unless existing.includes?(base)
      counter = 2
      while existing.includes?("#{base}_#{counter}")
        counter += 1
      end
      "#{base}_#{counter}"
    end

    private def self.node_json(type_id : String, pos : Tuple(Float64, Float64), title : String, state : String?) : JSON::Any
      fields = {
        "type"     => JSON::Any.new(type_id),
        "position" => JSON::Any.new([JSON::Any.new(pos[0]), JSON::Any.new(pos[1])]),
        "title"    => JSON::Any.new(title),
      }
      if state
        fields["properties"] = JSON::Any.new({"state" => JSON::Any.new(state)})
      end
      JSON::Any.new(fields)
    end

    private def self.add_unique_edge(
      edges : Array(JSON::Any),
      seen : Set(Tuple(String, String)),
      from_id : String,
      to_id : String,
    ) : Nil
      pair = {from_id, to_id}
      return unless seen.add?(pair)
      edges << JSON::Any.new({
        "from" => JSON::Any.new([JSON::Any.new(from_id), JSON::Any.new(PORT_OUT)]),
        "to"   => JSON::Any.new([JSON::Any.new(to_id), JSON::Any.new(PORT_IN)]),
      })
    end
  end
end
