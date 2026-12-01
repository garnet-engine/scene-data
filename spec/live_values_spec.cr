require "spec"
require "../src/garnet-scene-data/standard_3d"

private alias SD = Garnet::SceneData
private alias SC = Garnet::Scene::Components
private alias V3 = Garnet::Math::Vec3

@[SD::Component(id: "test.speed", version: 1, label: "Speed")]
struct LiveValuesSpecSpeed < Garnet::Component
  include SD::Authored

  @[SD::Property(label: "Rate")]
  getter rate : Float64 = 1.0

  def initialize(@rate = 1.0)
  end
end

private def running_scene(registry : SD::Registry) : SD::Instance
  source = {
    "version" => 1,
    "root"    => {
      "id"       => "world",
      "children" => [{
        "id"         => "rotor",
        "components" => [
          {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 1.0, "ry" => 30.0}},
          {"type" => "test.speed", "version" => 1, "values" => {"rate" => 2.0}},
        ],
      }],
    },
  }.to_json
  instance = registry.build(source)
  Garnet::World.new.adopt(instance.root)
  instance
end

describe "live values of a running scene" do
  it "reads authored transforms back from live ones" do
    [{V3.new(1, 2, 3), V3.new(10, 20, 30), V3.new(2, 1, 0.5)},
     {V3.new, V3.new(-45, 170, -90), V3.new(1, 1, 1)},
     {V3.new, V3.new(90, 25, 0), V3.new(1, 3, 1)}].each do |(position, rotation, scale)|
      authored = SD::Transform3D.new(position, rotation, scale)
      back = SD::Transform3D.from(authored.component)
      {back.position, back.scale}.should eq({position, scale})
      # Same orientation, possibly through other angles.
      expected, actual = authored.component.matrix, SD::Transform3D.new(position, back.rotation, scale).component.matrix
      4.times { |row| 4.times { |column| actual[row, column].should be_close(expected[row, column], 1e-3) } }
    end
    SD::Transform3D.from(SD::Transform3D.new(V3.new, V3.new(10, 20, 30), V3.new(1, 1, 1)).component).rotation.should eq(V3.new(10, 20, 30))
  end

  it "reads, tracks and writes the components of entities in a World" do
    registry = SD::Registry.new
    SD::Standard3D.register(registry)
    registry.register(LiveValuesSpecSpeed)
    game = running_scene(registry)
    rotor = game["rotor"]

    registry.live_readable?("garnet.transform3d").should be_true
    registry.live_readable?("test.speed").should be_true
    transform = registry.live_values(rotor, "garnet.transform3d") || raise "The transform isn't readable"
    {transform["x"], transform["ry"]}.should eq({JSON::Any.new(1.0), JSON::Any.new(30.0)})
    registry.live_values(rotor, "test.speed").try(&.["rate"]).should eq(JSON::Any.new(2.0))

    # Game code moves the rotor: the revision moves and the values follow.
    seen = registry.live_revision(rotor, "garnet.transform3d")
    (rotor.world || raise "The rotor isn't in a World").query(Garnet::Mut(SC::Transform3D)) do |_, live|
      live.value = SD::Transform3D.new(V3.new(5, 0, 0), V3.new(0, 30, 0)).component
    end
    registry.live_revision(rotor, "garnet.transform3d").should_not eq(seen)
    registry.live_values(rotor, "garnet.transform3d").try(&.["x"]).should eq(JSON::Any.new(5.0))

    # A tool writes the running scene.
    values = registry.live_values(rotor, "test.speed") || raise "The speed isn't readable"
    values["rate"] = JSON::Any.new(9.0)
    registry.write_live(game, "rotor", "test.speed", values)
    rotor[LiveValuesSpecSpeed].rate.should eq(9.0)

    values["rate"] = JSON::Any.new("fast")
    expect_raises(SD::Error) { registry.write_live(game, "rotor", "test.speed", values) }
    error = expect_raises(SD::Error) { registry.write_live(game, "ghost", "test.speed", values) }
    error.code.should eq("unknown_entity")
    expect_raises(SD::Error) { registry.write_live(game, "rotor", "test.missing", values) }
    registry.live_revision(rotor, "test.missing").should be_nil
  end
end
