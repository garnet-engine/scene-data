require "./live_edit_spec"

module SceneActionSpec
  alias Data = Garnet::SceneData
  alias Motor = LiveSceneSpec::Motor
  record Arguments, target : Data::EntityReference(Motor), label : String

  struct Trigger < Garnet::Component
    getter callback : Proc(String, Nil)

    def initialize(@callback)
    end
  end

  SIGNAL = Data::EventSlot(String).new("spec.signal")
  OTHER  = Data::EventSlot(String).new("spec.other")
  ACTION = Data::Binding(Arguments).new(
    Data::Schema.new("spec.record", 1, [
      Data::Field.entity("target", Motor),
      Data::Field.new("label", :text, default: JSON::Any.new("speed")),
    ]),
    read: ->(p : Data::Properties) { Arguments.new(p.entity("target", Motor), p.text("label")) },
    write: ->(a : Arguments) { {"target" => JSON::Any.new(a.target.id), "label" => JSON::Any.new(a.label)} },
  )
  TRIGGER = Data::Binding(Data::ActionLink(String)).new(
    Data::Schema.new("spec.trigger", 1, [Data::Field.action("on_signal", SIGNAL)]),
    read: ->(p : Data::Properties) { p.action("on_signal", SIGNAL) },
    write: ->(link : Data::ActionLink(String)) { {"on_signal" => link.to_value} },
  )

  ASSET = %({"version":1,"root":{"id":"trigger","components":[{"type":"spec.trigger","version":1,
    "values":{"on_signal":{"id":"spec.record","version":1,"values":{"target":"motor"}}}}],
    "children":[{"id":"motor","components":[{"type":"spec.motor","version":2,"values":{"speed":8}}]}]
  }})
  DOCUMENT = %({"version":1,"root":{"id":"root","children":[
    {"id":"left","instance":"spec.mechanism"},{"id":"right","instance":"spec.mechanism"}
  ]}})

  def self.registry(records : Array(Tuple(String, Float64?)), slot = SIGNAL)
    registry = Data::Registry.new
    registry.register(LiveSceneSpec::BINDING, Motor) { |c| Motor.new(c.speed) }
    registry.register(TRIGGER, Trigger) { |link| Trigger.new(->(event : String) { link.call(event) }) }
    registry.action(slot, ACTION) { |event, args| records << {event + args.label, args.target.component?.try(&.speed)} }
    registry.scene_asset("spec.mechanism", ASSET)
    registry
  end
end

describe "compiled scene action links" do
  it "links typed arguments and resolves action targets within each instance" do
    records = [] of Tuple(String, Float64?)
    registry = SceneActionSpec.registry(records)
    registry.actions(SceneActionSpec::SIGNAL.id).map(&.id).should eq(["spec.record"])
    registry.actions(SceneActionSpec::OTHER.id).should be_empty
    document = Garnet::SceneData::Document.new(registry, SceneActionSpec::DOCUMENT)
    preview = document.preview
    world = Garnet::World.new
    world.adopt(preview.root)
    document.edit_live do |draft|
      draft.set_override("left", "motor", "spec.motor", "speed", JSON::Any.new(10.0))
    end
    preview["left"][SceneActionSpec::Trigger].callback.call("left ")
    preview["right"][SceneActionSpec::Trigger].callback.call("right ")
    preview["left/motor"].kill!
    preview["left"][SceneActionSpec::Trigger].callback.call("missing ")
    records.should eq([{"left speed", 10.0}, {"right speed", 8.0}, {"missing speed", nil}])
  end

  it "rejects an incompatible event signature and a reference to the wrong component type" do
    records = [] of Tuple(String, Float64?)
    wrong_slot = SceneActionSpec.registry(records, slot: SceneActionSpec::OTHER)
    expect_raises(Garnet::SceneData::Error, "incompatible") { wrong_slot.build(SceneActionSpec::DOCUMENT) }
    registry = SceneActionSpec.registry(records)
    source = SceneActionSpec::ASSET.gsub(%("target":"motor"), %("target":"trigger"))
    expect_raises(Garnet::SceneData::Error, "requires component") { registry.build(source) }
    records.should be_empty
  end
end
