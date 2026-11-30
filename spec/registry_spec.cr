require "spec"
require "../src/garnet-scene-data"

module SceneDataSpec
  alias Data = Garnet::SceneData

  struct Position < Garnet::Component
    getter x : Float64

    def initialize(@x)
    end
  end

  struct Target < Garnet::Component
    getter entity : Garnet::Entity

    def initialize(@entity)
    end
  end

  def self.registry
    registry = Data::Registry.new
    registry.register(Data::Schema.new("position", 2, [Data::Field.new("x", :number, minimum: 0.0)]), Position) do |fields|
      Position.new(fields.number("x"))
    end
    registry.migrate("position", from: 1) do |values|
      {"x" => values["offset"]}
    end
    registry.register(Data::Schema.new("target", 1, [Data::Field.new("to", :entity)]), Target) do |fields|
      Target.new(fields.entity("to"))
    end
    registry.factory("platform") { |entity| entity << Position.new(5.0) }
    registry
  end

  DOCUMENT = <<-JSON
  {"version":1,"root":{
    "id":"root","factory":"platform",
    "components":[{"type":"target","version":1,"values":{"to":"child"}}],
    "children":[{"id":"child","components":[{"type":"position","version":1,"values":{"offset":12}}]}]
  }}
  JSON
end

describe Garnet::SceneData::Registry do
  it "creates the same typed World subtree as code, including forward references and migration" do
    registry = SceneDataSpec.registry
    loaded = registry.build(SceneDataSpec::DOCUMENT)
    world = Garnet::World.new
    world.adopt(loaded.root)

    code_root = world.create
    code_root << SceneDataSpec::Position.new(5.0)
    code_child = world.create(code_root)
    code_child << SceneDataSpec::Position.new(12.0)
    code_root << SceneDataSpec::Target.new(code_child)

    loaded.root[SceneDataSpec::Position].should eq(code_root[SceneDataSpec::Position])
    loaded["child"][SceneDataSpec::Position].should eq(code_child[SceneDataSpec::Position])
    loaded.root[SceneDataSpec::Target].entity.handle.should eq(loaded["child"].handle)
    loaded["child"].parent.should eq(loaded.root)
    registry.schema("position").version.should eq(2)
  end

  it "validates the complete structure before invoking entity factories" do
    registry = SceneDataSpec.registry
    started = false
    registry.factory("probe") { |_| started = true }
    source = SceneDataSpec::DOCUMENT.sub("platform", "probe")
    expect_raises(Garnet::SceneData::Error, "Unknown entity ID") { registry.build(source.sub(%q{"to":"child"}, %q{"to":"missing"})) }
    started.should be_false
    expect_raises(Garnet::SceneData::Error, "Duplicate entity ID") { registry.build(source.sub(%q{"id":"child"}, %q{"id":"root"})) }
    started.should be_false
    expect_raises(Garnet::SceneData::Error, "minimum") { registry.build(source.sub(%q{"offset":12}, %q{"offset":-1})) }
    started.should be_false
  end
end
