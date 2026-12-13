require "spec"
require "../src/garnet-scene-data"

module NodeQuerySpec
  alias SD = Garnet::SceneData

  @[SD::Component(id: "query.lamp", label: "Street light")]
  struct Lamp < Garnet::Component
    include SD::Authored

    @[SD::Property]
    getter power : Float64 = 1.0

    def initialize(@power = 1.0)
    end
  end

  @[SD::Component(id: "query.crate")]
  struct Crate < Garnet::Component
    include SD::Authored

    def initialize
    end
  end

  SCENE = <<-JSON
    {"version": 1, "root": {"id": "street", "children": [
      {"id": "north", "name": "North lamp", "components": [{"type": "query.lamp", "version": 1, "values": {}}]},
      {"id": "south", "components": [{"type": "query.lamp", "version": 1, "values": {}}, {"type": "query.crate", "version": 1, "values": {}}]},
      {"id": "box", "name": "Spare", "components": [{"type": "query.crate", "version": 1, "values": {}}]}
    ]}}
    JSON

  def self.document : SD::Document
    registry = SD::Registry.new
    registry.register(Lamp, Crate)
    SD::Document.new(registry, SCENE)
  end
end

describe Garnet::SceneData::NodeQuery do
  it "finds nodes by ID, name, component type or label, ignoring case, with negation" do
    document = NodeQuerySpec.document
    document.find_nodes("").should eq(%w[street north south box])
    document.find_nodes("LAMP").should eq(%w[north])
    document.find_nodes("spare").should eq(%w[box])
    document.find_nodes("t:lamp").should eq(%w[north south])
    document.find_nodes("type:street").should eq(%w[north south])
    document.find_nodes("t:crate -t:lamp").should eq(%w[box])
    document.find_nodes("t:lamp -north").should eq(%w[south])
    document.find_nodes("t:").should eq(%w[street north south box])
    Garnet::SceneData::NodeQuery.parse("x:y").terms.first.component.should be_false
  end
end
