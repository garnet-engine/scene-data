require "spec"
require "../src/garnet-scene-data"

module LiveSceneSpec
  alias Data = Garnet::SceneData
  record MotorConfig, speed : Float64

  struct Motor < Garnet::Component
    getter speed : Float64

    def initialize(@speed)
    end
  end

  struct Velocity < Garnet::Component
    getter x : Float64

    def initialize(@x)
    end
  end

  struct StatefulMotor < Garnet::Component
    getter speed : Float64, velocity : Float64

    def initialize(@speed, @velocity)
    end
  end

  BINDING = Data::Binding(MotorConfig).new(
    Data::Schema.new("spec.motor", 2, [Data::Field.new("speed", :number, minimum: 0.0)]),
    read: ->(p : Data::Properties) { MotorConfig.new(p.number("speed")) },
    write: ->(c : MotorConfig) { {"speed" => JSON::Any.new(c.speed)} },
  )

  SOURCE = %({"version":1,"root":{"id":"root","children":[
    {"id":"left","components":[{"type":"spec.motor","version":1,"values":{"pace":2}}]},
    {"id":"right","components":[{"type":"spec.motor","version":2,"values":{"speed":4}}]}
  ]}})

  def self.document
    registry = Data::Registry.new
    registry.register(BINDING, Motor) { |c| Motor.new(c.speed) }
    registry.migrate("spec.motor", from: 1) { |values| {"speed" => values["pace"]} }
    Data::Document.new(registry, SOURCE)
  end
end

describe "typed scene edits" do
  it "lets a typed live update retain runtime fields on the same component" do
    registry = Garnet::SceneData::Registry.new
    registry.register(LiveSceneSpec::BINDING, LiveSceneSpec::StatefulMotor,
      update: ->(old : LiveSceneSpec::StatefulMotor, config : LiveSceneSpec::MotorConfig) {
        LiveSceneSpec::StatefulMotor.new(config.speed, old.velocity)
      }) do |config|
      LiveSceneSpec::StatefulMotor.new(config.speed, 0.0)
    end
    registry.migrate("spec.motor", from: 1) { |values| {"speed" => values["pace"]} }
    doc = Garnet::SceneData::Document.new(registry, LiveSceneSpec::SOURCE)
    world = Garnet::World.new
    world.adopt(doc.preview.root)
    target = doc.preview["left"]
    target << LiveSceneSpec::StatefulMotor.new(2.0, 13.0)
    doc.edit_live { |draft| draft.set("left", "spec.motor", "speed", JSON::Any.new(9.0)) }
    target[LiveSceneSpec::StatefulMotor].speed.should eq(9.0)
    target[LiveSceneSpec::StatefulMotor].velocity.should eq(13.0)
  end

  it "updates and undoes authored values without rebuilding the World instance" do
    document = LiveSceneSpec.document
    instance = document.preview
    world = Garnet::World.new
    world.adopt(instance.root)
    left, right = instance["left"], instance["right"]
    left_handle = left.handle
    left << LiveSceneSpec::Velocity.new(17.0)
    right_revision = world.revision?(right, LiveSceneSpec::Motor)

    document.edit_live do |draft|
      draft.set_configuration("left", LiveSceneSpec::BINDING, LiveSceneSpec::MotorConfig.new(6.0))
    end
    document.preview.should be(instance)
    world.resolve?(left_handle).should be(left)
    left[LiveSceneSpec::Motor].speed.should eq(6.0)
    left[LiveSceneSpec::Velocity].x.should eq(17.0)
    world.revision?(right, LiveSceneSpec::Motor).should eq(right_revision)
    document.undo.should be_true
    left[LiveSceneSpec::Motor].speed.should eq(2.0)
    left[LiveSceneSpec::Velocity].x.should eq(17.0)
    document.redo.should be_true
    left[LiveSceneSpec::Motor].speed.should eq(6.0)
  end

  it "rejects invalid values and stale edits before publishing any changes" do
    document = LiveSceneSpec.document
    original = document.to_json
    world = Garnet::World.new
    world.adopt(document.preview.root)
    initial_revision = document.revision
    expect_raises(Garnet::SceneData::Error, "below its minimum") do
      document.edit_live do |draft|
        draft.set("left", "spec.motor", "speed", JSON::Any.new(9.0))
        draft.set("right", "spec.motor", "speed", JSON::Any.new(-3.0))
      end
    end
    document.to_json.should eq(original)
    document.preview["left"][LiveSceneSpec::Motor].speed.should eq(2.0)
    document.undo.should be_false

    document.edit_live do |draft|
      draft.set("left", "spec.motor", "speed", JSON::Any.new(5.0))
    end
    expect_raises(Garnet::SceneData::Error, "revision") do
      document.edit_live(expected_revision: initial_revision) do |draft|
        draft.set("left", "spec.motor", "speed", JSON::Any.new(10.0))
      end
    end
    document.preview["left"][LiveSceneSpec::Motor].speed.should eq(5.0)
  end

  it "ignores empty edits and allows editing a surviving sibling during play" do
    document = LiveSceneSpec.document
    source = document.to_json
    document.edit_live { |_draft| }
    document.to_json.should eq(source)
    document.revision.should eq(0_u64)
    document.undo.should be_false

    world = Garnet::World.new
    world.adopt(document.preview.root)
    document.preview["left"].kill!
    document.edit_live { |draft| draft.set("right", "spec.motor", "speed", JSON::Any.new(10.0)) }
    document.preview["right"][LiveSceneSpec::Motor].speed.should eq(10.0)
    document.preview["left"].dead?.should be_true
    expect_raises(Garnet::SceneData::Error, "no longer active") do
      document.edit_live { |draft| draft.set("left", "spec.motor", "speed", JSON::Any.new(11.0)) }
    end
  end
end
