require "garnet-ui-graph"
require "./sound_patch_preset"

module Garnet::Editor
  # Store the normal graph directly in the asset. The game only needs
  # nodes and edges, while the editor keeps positions, comments and groups.
  module PatchGraph
    extend self
    alias G = Garnet::UIGraph

    ROUTERS = {"trigger_branch" => "Branch", "trigger_sequence" => "Sequence", "trigger_shuffle" => "Shuffle"}

    def starter
      JSON.parse(<<-JSON)
        {"format":"garnet-sound-patch-v1","version":1,"duration":1.0,"bus":"sfx",
         "nodes":{
           "pitch":{"type":"parameter","title":"Pitch (Hz)","position":[0,0],"properties":{"minimum":60,"maximum":1200,"value":440}},
           "strike":{"type":"trigger","title":"Strike","position":[0,150],"properties":{"on_play":1}},
           "tone":{"type":"sine","position":[240,0]},
           "shape":{"type":"envelope","position":[240,150],"properties":{"attack":0.02,"decay":0.9}},
           "amp":{"type":"multiply","position":[465,55]},
           "output":{"type":"output","position":[690,55],"properties":{"gain":0.2}}},
         "edges":[
           {"from":["pitch","out"],"to":["tone","frequency"]},
           {"from":["strike","out"],"to":["shape","trigger"]},
           {"from":["tone","out"],"to":["amp","a"]},
           {"from":["shape","out"],"to":["amp","b"]},
           {"from":["amp","out"],"to":["output","signal"]}]}
        JSON
    end

    def node_title(op)
      case op
      when .adsr?       then "ADSR"
      when .lfo?        then "LFO"
      when .db_to_gain? then "dB to gain"
      else                   op.to_s.underscore.tr("_", " ").capitalize
      end
    end

    def registry(tree)
      registry = G::Registry.new("soundpatch", reroute: false)
      Audio::PatchOp.each do |op|
        next if op.subpatch?
        name = op.to_s.underscore
        ports = op.pins.select(&.connect).map { |pin| G::PortSpec.input(pin.name, pin.port_type, label: pin.name.tr("_", " ").capitalize) }
        op.output_ports.each do |port, type|
          label = op.event? ? "Trigger" : port.capitalize
          ports << G::PortSpec.output(port, type, label: label)
        end
        title = node_title(op)
        registry.register(G::NodeType.new(name, title, ports, width: op.adsr? ? 208.0 : 184.0, category: op.category))
      end
      if definitions = tree["subpatches"]?
        definitions.as_h.each do |name, definition|
          patch = Audio::SoundPatch.from_json(definition["patch"])
          ports = patch.ports.map { |pin| G::PortSpec.input(pin.name, pin.port_type, label: pin.name) }
          ports << G::PortSpec.output("out", "signal", label: "Out")
          registry.register(G::NodeType.new("patch:#{name}", name, ports, category: "Subpatch", width: 200.0))
        end
      end
      registry
    end

    def graph(tree)
      G::Graph.parse(registry(tree), tree)
    end

    def check(tree, previous = nil)
      patch = Audio::SoundPatch.from_json(tree)
      if presets = tree["render_presets"]?.try(&.as_h)
        raise ArgumentError.new("Too many render presets") if presets.size > PatchRenderPreset::MAX_PRESETS
        presets.each do |name, data|
          next if previous.try(&.["render_presets"]?).try(&.[name]?) == data
          raise ArgumentError.new("Invalid render preset name") if name.empty? || name.strip != name || name.size > 64
          preset = PatchRenderPreset.parse(data)
          preset.check(patch) if previous
        end
      end
      graph(tree).validate!
    rescue error : G::Error
      raise ArgumentError.new(error.message)
    end

    def apply(tree, op)
      case op["op"].as_s
      when "add_render_preset", "update_render_preset", "remove_render_preset"
        edit_preset(tree, op)
      when "convert_to_adsr"
        convert_to_adsr(tree, op)
      when "expose_input", "map_input", "insert_router"
        edit_input(tree, op)
      when "reset_subpatch_input"
        reset_subpatch_input(tree, op)
      when "set_subpatch", "remove_subpatch"
        edit_subpatch(tree, op)
      when "set_duration" then tree.as_h["duration"] = op["seconds"]
      when "set_bus"      then tree.as_h["bus"] = op["bus"]
      else
        graph = graph(tree)
        graph.apply([G::Operation.from_json(op)])
        JSON.parse(graph.to_json).as_h.each { |key, value| tree.as_h[key] = value }
      end
    rescue error : G::Error
      raise ArgumentError.new(error.message)
    end

    private def edit_subpatch(tree, op)
      if op["op"] == "set_subpatch"
        definitions = tree.as_h["subpatches"] ||= JSON.parse("{}")
        definitions.as_h[op["name"].as_s] = op["value"]
      else
        tree["subpatches"].as_h.delete(op["name"].as_s) || raise ArgumentError.new("Unknown subpatch")
      end
    end

    private def edit_input(tree, op)
      case op["op"].as_s
      when "insert_router" then insert_router(tree, op)
      when "expose_input"  then expose_input(tree, op)
      when "map_input"     then map_input(tree, op)
      end
    end

    # Split just the selected edge. Its producer may feed other consumers
    # and may be a named event on a clip, envelope or another router.
    private def insert_router(tree, op)
      type = op["type"].as_s
      raise ArgumentError.new("Select a trigger router") unless ROUTERS.has_key?(type)
      graph = graph(tree)
      target = graph.node(op["node"].as_s)
      destination = G::PortRef.new(target.id, op["name"].as_s)
      source = graph.edges_into(destination).first?.try(&.from)
      index = graph.node_type?(target).try(&.inputs.index { |pin| pin.name == destination.port && pin.data_type == "trigger" })
      raise ArgumentError.new("Select a connected trigger input") unless source && index
      id = op["id"].as_s
      branch = type == "trigger_branch"
      x, y = control_position(graph, target, index, branch ? 3 : Audio::PATCH_ROUTE_STEPS.size + 2)
      settings = branch ? {condition: 1} : {steps: 2}
      edges = [G::Edge.new(source, G::PortRef.new(id, "trigger")),
               G::Edge.new(G::PortRef.new(id, branch ? "yes" : "a"), destination)]
      router = G::AddNode.new(id, type, x, y, properties: JSON.parse(settings.to_json).as_h, edges: edges)
      graph.apply([G::Disconnect.new(destination, source), router] of G::Operation)
      JSON.parse(graph.to_json).as_h.each { |key, value| tree.as_h[key] = value }
    end

    private def reset_subpatch_input(tree, op)
      node = tree["nodes"][op["node"].as_s]
      raise ArgumentError.new("Select a subpatch") unless node["type"].as_s.starts_with?("patch:")
      node["properties"]?.try(&.as_h.delete(op["name"].as_s))
    end

    # Wiring a trigger replaces implicit starts, including the saved on-play
    # flag on a child patch's public trigger. Preserve the first audition.
    def starts_on_play?(patch, node, name)
      if key = node.definition
        trigger = patch.subpatches[key].nodes.find! { |child| child.id == name }
        return trigger.values.first >= 0.5
      end
      case node.op
      when .clip?, .envelope?, .adsr? then name == "trigger"
      when .trigger_repeat?           then name == "start"
      else                                 false
      end
    end

    private def free_input(patch, op)
      target = op["node"].as_s
      name = op["name"].as_s
      node = patch.nodes.find { |item| item.id == target } || raise ArgumentError.new("Unknown patch node #{target}")
      pins = patch.pins(target)
      index = pins.index { |pin| pin.name == name && pin.connect }
      raise ArgumentError.new("Select an unwired input on #{target}") unless index && node.inputs[index] < 0
      {node, pins[index], index}
    end

    private def expose_input(tree, op)
      id = op["id"].as_s
      patch = Audio::SoundPatch.from_json(tree)
      node, pin, index = free_input(patch, op)
      target, name = node.id, pin.name
      properties = if pin.trigger
                     {on_play: starts_on_play?(patch, node, name) ? 1 : 0}
                   else
                     {minimum: pin.min, maximum: pin.max, value: node.values[index]}
                   end
      graph = graph(tree)
      x, y = control_position(graph, graph.node(target), index)
      edge = G::Edge.new(G::PortRef.new(id, "out"), G::PortRef.new(target, name))
      control = G::AddNode.new(id, pin.trigger ? "trigger" : "parameter", x, y,
        title: id.tr("_", " ").capitalize, properties: JSON.parse(properties.to_json).as_h, edges: [edge])
      graph.apply([control])
      redirect_presets(tree, patch, "#{target}.#{name}", id) if node.definition
      JSON.parse(graph.to_json).as_h.each { |key, value| tree.as_h[key] = value }
    end

    private def map_input(tree, op)
      patch = Audio::SoundPatch.from_json(tree)
      node, pin, index = free_input(patch, op)
      raise ArgumentError.new("Choose a numeric input") if pin.trigger
      source = patch.nodes.find { |item| item.id == op["source"].as_s && item.live_parameter? }
      raise ArgumentError.new("Choose a parameter in this graph") unless source
      check_mapped_presets(tree, "#{node.id}.#{pin.name}") if node.definition
      id = op["id"].as_s
      properties = {input_min: source.values[1], input_max: source.values[2],
                    output_min: mapped_endpoint(op["output_min"], pin), output_max: mapped_endpoint(op["output_max"], pin),
                    curve: op.as_h.fetch("curve") { JSON::Any.new(1.0) }}
      graph = graph(tree)
      x, y = control_position(graph, graph.node(node.id), index, Audio::PatchOp::MapRange.pins.size)
      edges = [G::Edge.new(G::PortRef.new(source.id, "out"), G::PortRef.new(id, "signal")),
               G::Edge.new(G::PortRef.new(id, "out"), G::PortRef.new(node.id, pin.name))]
      graph.apply([G::AddNode.new(id, "map_range", x, y, title: "Map #{pin.name.tr("_", " ")}",
        properties: JSON.parse(properties.to_json).as_h, edges: edges)])
      JSON.parse(graph.to_json).as_h.each { |key, value| tree.as_h[key] = value }
    end

    private def mapped_endpoint(raw, pin)
      value = raw.as_f? || raw.as_i64.to_f64
      raise ArgumentError.new("Set both endpoints within #{pin.min} to #{pin.max}") unless (pin.min..pin.max).includes?(value)
      value
    end

    # A shared control can already drive other branches. Moving child
    # automation onto it would silently change those branches too.
    private def check_mapped_presets(tree, lane)
      presets = tree["render_presets"]? || return
      presets.as_h.each do |name, data|
        if %w[parameters curves].any? { |key| data[key].as_h.has_key?(lane) }
          raise ArgumentError.new("Preset #{name} controls #{lane}. Remove that lane or expose it separately.")
        end
      end
    end

    # The parent wire takes over the child's live lane. Move saved automation
    # with it, leaving already incompatible presets available for repair.
    private def redirect_presets(tree, patch, previous, id)
      presets = tree["render_presets"]? || return
      presets.as_h.each_value do |data|
        next unless %w[parameters curves hits].any? { |key| data[key].as_h.has_key?(previous) }
        begin
          PatchRenderPreset.parse(data).check(patch)
        rescue ArgumentError
          next
        end
        %w[parameters curves hits].each do |key|
          lanes = data[key].as_h
          if values = lanes.delete(previous)
            lanes[id] = values
          end
        end
      end
    end

    # Start beside the input and move down past occupied rows in this column.
    private def control_position(graph, target, index, control_rows = 1)
      style = G::EditorStyle.new
      x = target.x - 240.0
      y = target.y + index * style.row_height
      base = style.header_height + style.footer
      height = base + control_rows * style.row_height
      graph.nodes.sort_by(&.y).each do |other|
        type = graph.node_type?(other) || next
        next if other.x + type.width + 16 <= x || x + 200 <= other.x
        rows = {type.inputs.size, type.outputs.size, 1}.max
        bottom = other.y + base + rows * style.row_height + 16
        y = bottom if y < bottom && y + height + 16 > other.y
      end
      {x, y}
    end

    private def convert_to_adsr(tree, op)
      node = tree["nodes"][op["node"].as_s]
      raise ArgumentError.new("Select a one-shot Envelope") unless node["type"].as_s == "envelope"
      # A bare Envelope has a longer default decay than a new ADSR.
      props = node.as_h["properties"] ||= JSON.parse("{}")
      Audio::PatchOp::Envelope.pins.each do |pin|
        props.as_h[pin.name] ||= JSON::Any.new(pin.default) unless pin.trigger
      end
      node.as_h["type"] = JSON::Any.new("adsr")
    end

    private def edit_preset(tree, op)
      name = op["name"].as_s
      presets = (tree.as_h["render_presets"] ||= JSON.parse("{}")).as_h
      case op["op"].as_s
      when "add_render_preset"
        raise ArgumentError.new("Preset already exists") if presets.has_key?(name)
        presets[name] = op["value"]
      when "update_render_preset"
        raise ArgumentError.new("Unknown render preset") unless presets.has_key?(name)
        presets[name] = op["value"]
      when "remove_render_preset"
        presets.delete(name) || raise ArgumentError.new("Unknown render preset")
        tree.as_h.delete("render_presets") if presets.empty?
      end
    end

    def schema
      ops = Audio::PatchOp.values.reject(&.subpatch?)
      types = ops.map(&.to_s.underscore)
      pins = ops.to_h do |op|
        {op.to_s.underscore, op.pins.map { |pin| {name: pin.name, type: pin.port_type, default: pin.trigger ? nil : pin.default, min: pin.min, max: pin.max, connect: pin.connect} }}
      end
      output_ports = ops.reject(&.output?).to_h { |op| {op.to_s.underscore, op.output_ports} }
      outputs = output_ports.transform_values(&.["out"])
      JSON.parse({type: "object", required: %w[format version nodes edges], properties: {
        format: {const: Audio::SoundPatch::FORMAT}, version: {const: 1}, duration: {type: "number", minimum: 0, maximum: 600},
        bus: {type: "string"}, nodes: {type: "object", additionalProperties: {type: "object", required: ["type"], properties: {type: {oneOf: [{enum: types}, {pattern: "^patch:[a-zA-Z0-9_:-]{1,96}$"}]}}}},
        render_presets: {type: "object", maxProperties: PatchRenderPreset::MAX_PRESETS, additionalProperties: PatchRenderPreset.schema},
        subpatches: {type: "object", description: "patch:NAME instances share a local definition. Active top-level parameter and trigger IDs are input ports. The output is a signal.", additionalProperties: {type: "object", required: ["patch"], properties: {source: {type: "string"}, patch: {type: "object"}}}},
        edges: {type: "array", description: "Each edge links [source, port] to [destination, input] of the same type. See output_ports for each node type. Trigger pins accept wires only."},
      }, pins: pins, outputs: outputs, output_ports: output_ports}.to_json)
    end

    def operations
      {"expose_input" => %w[node name id], "map_input" => %w[node name id source output_min output_max],
       "insert_router" => %w[node name id type],
       "convert_to_adsr" => %w[node], "reset_subpatch_input" => %w[node name], "set_subpatch" => %w[name value], "remove_subpatch" => %w[name],
       "add_render_preset" => %w[name value], "update_render_preset" => %w[name value], "remove_render_preset" => %w[name],
       "add_node" => %w[id type position], "remove_node" => %w[id], "move_nodes" => %w[nodes delta],
       "connect" => %w[from to], "disconnect" => %w[to], "set_property" => %w[node name value],
       "set_title" => %w[node title], "set_duration" => %w[seconds], "set_bus" => %w[bus],
       "group" => %w[id nodes title], "ungroup" => %w[id], "update_group" => %w[id],
       "add_comment" => %w[id text rect], "remove_comment" => %w[id], "update_comment" => %w[id]}
    end
  end
end
