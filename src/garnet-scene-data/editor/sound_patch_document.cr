require "garnet-ui-graph"
require "./sound_patch_preset"

module Garnet::Editor
  # Store the normal graph directly in the asset. The game only needs
  # nodes and edges, while the editor keeps positions, comments and groups.
  module PatchGraph
    extend self
    alias G = Garnet::UIGraph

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
        title = op.adsr? ? "ADSR" : name.tr("_", " ").capitalize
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
      when "reset_subpatch_input"
        node = tree["nodes"][op["node"].as_s]
        raise ArgumentError.new("Select a subpatch") unless node["type"].as_s.starts_with?("patch:")
        node["properties"]?.try(&.as_h.delete(op["name"].as_s))
      when "set_subpatch"
        definitions = tree.as_h["subpatches"] ||= JSON.parse("{}")
        definitions.as_h[op["name"].as_s] = op["value"]
      when "remove_subpatch"
        tree["subpatches"].as_h.delete(op["name"].as_s) || raise ArgumentError.new("Unknown subpatch")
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
      {"convert_to_adsr" => %w[node], "reset_subpatch_input" => %w[node name], "set_subpatch" => %w[name value], "remove_subpatch" => %w[name],
       "add_render_preset" => %w[name value], "update_render_preset" => %w[name value], "remove_render_preset" => %w[name],
       "add_node" => %w[id type position], "remove_node" => %w[id], "move_nodes" => %w[nodes delta],
       "connect" => %w[from to], "disconnect" => %w[to], "set_property" => %w[node name value],
       "set_title" => %w[node title], "set_duration" => %w[seconds], "set_bus" => %w[bus],
       "group" => %w[id nodes title], "ungroup" => %w[id], "update_group" => %w[id],
       "add_comment" => %w[id text rect], "remove_comment" => %w[id], "update_comment" => %w[id]}
    end
  end
end
