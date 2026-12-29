require "garnet-ui-graph"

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

    def registry
      registry = G::Registry.new("soundpatch", reroute: false)
      Audio::PatchOp.each do |op|
        name = op.to_s.underscore
        ports = op.pins.select(&.connect).map { |pin| G::PortSpec.input(pin.name, pin.port_type, label: pin.name.capitalize) }
        ports << G::PortSpec.output("out", op.output_type, label: op.event? ? "Trigger" : "Out") unless op.output?
        registry.register(G::NodeType.new(name, name.tr("_", " ").capitalize, ports, width: 184.0, category: op.category))
      end
      registry
    end

    def graph(tree)
      G::Graph.parse(registry, tree)
    end

    def check(tree)
      Audio::SoundPatch.from_json(tree)
      graph(tree).validate!
    rescue error : G::Error
      raise ArgumentError.new(error.message)
    end

    def apply(tree, op)
      case op["op"].as_s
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

    def schema
      types = Audio::PatchOp.values.map(&.to_s.underscore)
      pins = Audio::PatchOp.values.to_h do |op|
        {op.to_s.underscore, op.pins.map { |pin| {name: pin.name, type: pin.port_type, default: pin.trigger ? nil : pin.default, min: pin.min, max: pin.max, connect: pin.connect} }}
      end
      outputs = Audio::PatchOp.values.reject(&.output?).to_h { |op| {op.to_s.underscore, op.output_type} }
      JSON.parse({type: "object", required: %w[format version nodes edges], properties: {
        format: {const: Audio::SoundPatch::FORMAT}, version: {const: 1}, duration: {type: "number", minimum: 0, maximum: 600},
        bus: {type: "string"}, nodes: {type: "object", additionalProperties: {type: "object", required: ["type"], properties: {type: {enum: types}}}},
        edges: {type: "array", description: "Each edge links [source, out] to [destination, input] of the same type. Trigger pins accept wires only."},
      }, pins: pins, outputs: outputs}.to_json)
    end

    def operations
      {"add_node" => %w[id type position], "remove_node" => %w[id], "move_nodes" => %w[nodes delta],
       "connect" => %w[from to], "disconnect" => %w[to], "set_property" => %w[node name value],
       "set_title" => %w[node title], "set_duration" => %w[seconds], "set_bus" => %w[bus],
       "group" => %w[id nodes title], "ungroup" => %w[id], "update_group" => %w[id],
       "add_comment" => %w[id text rect], "remove_comment" => %w[id], "update_comment" => %w[id]}
    end
  end
end
