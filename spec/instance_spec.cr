require "./live_edit_spec"

module SceneInstanceSpec
  alias Data = Garnet::SceneData
  alias Motor = LiveSceneSpec::Motor

  struct Link < Garnet::Component
    getter target : Garnet::Entity

    def initialize(@target)
    end
  end

  PREFAB = %({"version":1,"root":{"id":"machine","components":[
    {"type":"spec.link","version":1,"values":{"target":"motor"}}],
    "children":[{"id":"motor","components":[{"type":"spec.motor","version":2,"values":{"speed":3}}]}]
  }})

  SOURCE = %({"version":1,"root":{"id":"root","children":[
    {"id":"left","instance":"spec.machine","overrides":[
      {"node":"motor","component":"spec.motor","version":1,"values":{"pace":2}}]},
    {"id":"right","instance":"spec.machine","overrides":[
      {"node":"motor","component":"spec.motor","version":2,"values":{"speed":5}}]}
  ]}})

  def self.registry
    registry = Data::Registry.new
    registry.register(LiveSceneSpec::BINDING, Motor) { |c| Motor.new(c.speed) }
    registry.migrate_override("spec.motor", from: 1) { |values| {"speed" => values["pace"]} }
    registry.register(Data::Schema.new("spec.link", 1, [Data::Field.new("target", :entity)]), Link) do |values|
      Link.new(values.entity("target"))
    end
    registry.scene_asset("spec.machine", PREFAB)
    registry
  end
end

describe "reusable scene assets" do
  it "creates a serialized instance from Crystal without expanding it in the saved document" do
    registry = SceneInstanceSpec.registry
    document = Garnet::SceneData::Document.new(registry, %({"version":1,"root":{"id":"board"}}))
    document.edit do |draft|
      draft.instantiate("board", "machine", "spec.machine")
      draft.set_override("machine", "motor", "spec.motor", "speed", JSON::Any.new(12.0))
    end
    document.preview["machine/motor"][SceneInstanceSpec::Motor].speed.should eq(12.0)
    item = JSON.parse(document.to_json)["root"]["children"][0]
    item["instance"].as_s.should eq("spec.machine")
    item["children"]?.should be_nil
  end

  it "instances a saved scene twice with local links and migrates sparse overrides" do
    registry = SceneInstanceSpec.registry
    document = Garnet::SceneData::Document.new(registry, SceneInstanceSpec::SOURCE)
    world = Garnet::World.new
    preview = document.preview
    world.adopt(preview.root)
    left = preview["left/motor"]
    right = preview["right/motor"]
    preview["left"][SceneInstanceSpec::Link].target.should be(left)
    preview["right"][SceneInstanceSpec::Link].target.should be(right)
    left[SceneInstanceSpec::Motor].speed.should eq(2.0)
    right[SceneInstanceSpec::Motor].speed.should eq(5.0)
    document.nodes.map(&.id).should eq(["root", "left", "left/motor", "right", "right/motor"])
    document.property?("left/motor", "spec.motor", "speed").should eq(JSON::Any.new(2_i64))

    document.edit_live do |draft|
      draft.set_override("left", "motor", "spec.motor", "speed", JSON::Any.new(7.0))
    end
    left[SceneInstanceSpec::Motor].speed.should eq(7.0)
    right[SceneInstanceSpec::Motor].speed.should eq(5.0)
    registry.build(document.to_json)["left/motor"][SceneInstanceSpec::Motor].speed.should eq(7.0)
    document.edit_live do |draft|
      draft.reset_override("left", "motor", "spec.motor", "speed")
    end
    left[SceneInstanceSpec::Motor].speed.should eq(3.0)
    document.undo.should be_true
    left[SceneInstanceSpec::Motor].speed.should eq(7.0)
  end

  it "keeps the preview and authored data when an override targets a missing field" do
    document = Garnet::SceneData::Document.new(SceneInstanceSpec.registry, SceneInstanceSpec::SOURCE)
    original = document.to_json
    expect_raises(Garnet::SceneData::Error, "Unknown property") do
      document.edit_live do |draft|
        draft.set_override("left", "motor", "spec.motor", "obsolete", JSON::Any.new(7.0))
      end
    end
    document.to_json.should eq(original)
    document.preview["left/motor"][SceneInstanceSpec::Motor].speed.should eq(2.0)
  end
end
