require "spec"
require "../src/garnet-scene-data/standard_3d"

private alias SD = Garnet::SceneData
private alias S3 = Garnet::SceneData::Standard3D
private alias SC = Garnet::Scene::Components
private alias V3 = Garnet::Math::Vec3

@[SD::Component(id: "test.mood_action", version: 1, label: "Set Mood", category: "Scripting")]
private struct TestMoodArgs
  include SD::Authored

  @[SD::Property(label: "Mood")]
  getter mood : String = "dusk"

  def initialize(@mood = "dusk")
  end
end

describe "Garnet::SceneData::Standard3D and Triggers" do
  it "serializes, builds, and live-patches full 3D environment, shadows, SSAO, post-process, and lights" do
    registry = SD::Registry.new
    S3.register(registry)

    source = {
      "version" => 1,
      "root"    => {
        "id"         => "world",
        "name"       => "Baloa Scene",
        "components" => [
          {"type" => "garnet.environment3d", "version" => 1, "values" => {
            "ambient"            => [0.28, 0.34, 0.42, 1.0],
            "fog_enabled"        => true,
            "fog_density"        => 0.014,
            "ground_fog_enabled" => true,
            "ground_fog_density" => 0.022,
            "ground_fog_height"  => 0.6,
          }},
          {"type" => "garnet.shadows3d", "version" => 1, "values" => {
            "resolution" => 1024, "cascades" => 3, "max_distance" => 50.0,
          }},
          {"type" => "garnet.ssao3d", "version" => 1, "values" => {
            "radius" => 0.9, "intensity" => 0.6, "samples" => 8,
          }},
          {"type" => "garnet.planar_reflection3d", "version" => 1, "values" => {
            "water_y" => 0.0, "width" => 512, "height" => 288,
          }},
        ],
        "children" => [
          {
            "id"         => "sun",
            "name"       => "Morning Sun",
            "components" => [
              {"type" => "garnet.transform3d", "version" => 1, "values" => {"y" => 10.0}},
              {"type" => "garnet.light3d", "version" => 1, "values" => {
                "kind" => "directional", "intensity" => 1.35, "direction" => [0.5, 0.8, 0.3],
              }},
            ],
          },
          {
            "id"         => "lantern",
            "name"       => "Pier Lantern",
            "components" => [
              {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 3.0, "y" => 2.2, "z" => -1.5}},
              {"type" => "garnet.light3d", "version" => 1, "values" => {
                "kind" => "point", "intensity" => 1.8, "range" => 9.0,
              }},
            ],
          },
          {
            "id"         => "camera",
            "name"       => "Main Camera",
            "components" => [
              {"type" => "garnet.transform3d", "version" => 1, "values" => {"y" => 8.0, "z" => 14.0, "rx" => -25.0}},
              {"type" => "garnet.camera3d", "version" => 1, "values" => {"fov_degrees" => 40.0, "far" => 180.0}},
              {"type" => "garnet.post_process3d", "version" => 1, "values" => {
                "bloom_enabled" => true, "bloom_intensity" => 0.45,
                "dof_enabled" => true, "dof_focus_distance" => 15.0,
                "exposure" => 1.05,
              }},
            ],
          },
          {
            "id"         => "minimap_camera",
            "name"       => "Minimap RTT Camera",
            "components" => [
              {"type" => "garnet.transform3d", "version" => 1, "values" => {"y" => 40.0, "rx" => -90.0}},
              {"type" => "garnet.camera3d", "version" => 1, "values" => {"fov_degrees" => 50.0, "far" => 180.0}},
            ],
          },
        ],
      },
    }.to_json

    doc = SD::Document.new(registry, source)
    world = Garnet::World.new
    world.adopt(doc.preview.root)

    scene = Garnet::Scene.new
    frame = scene.extract_3d(doc.preview.root, doc.preview["camera"], Garnet::Graphics::RenderTarget.new(640, 360))
    frame.environment.lights.size.should eq(2)
    frame.environment.fog.should_not be_nil
    frame.environment.ground_fog.should_not be_nil
    frame.shadow.should_not be_nil
    frame.shadow.not_nil!.cascaded?.should be_true
    frame.shadow.not_nil!.cascade_count.should eq(3)
    frame.ssao.should_not be_nil
    frame.ssao.not_nil!.radius.should be_close(0.9_f32, 0.001_f32)
    doc.preview["camera"][SC::PostProcess3D].bloom.should_not be_nil
    doc.preview["camera"][SC::PostProcess3D].depth_of_field.should_not be_nil
    doc.preview["minimap_camera"][SC::PostProcess3D]?.should be_nil
    doc.preview.root[SC::PlanarReflection3D].plane.offset.should eq(0.0_f32)

    # Live edit SSAO intensity and light range without full rebuild
    before_root = doc.preview.root
    doc.edit_live do |draft|
      draft.set("world", "garnet.ssao3d", "intensity", JSON::Any.new(0.95))
      draft.set("lantern", "garnet.light3d", "range", JSON::Any.new(14.0))
    end
    doc.preview.root.should eq(before_root)
    doc.preview.root[SC::SSAO3D].settings.intensity.should be_close(0.95_f32, 0.001_f32)
    doc.preview["lantern"][SC::Light3D].light.range.should be_close(14.0_f32, 0.001_f32)

    # Verify schema metadata is populated for editor categorization
    registry.schema("garnet.ssao3d").category.should eq("Effects")
    registry.schema("garnet.light3d").label.should eq("Light 3D")
  end

  it "dispatches typed Crystal actions from TriggerZone on enter, interact, and exit" do
    registry = SD::Registry.new
    S3.register(registry)
    log = [] of String

    registry.action(SD::Triggers::EVENT, TestMoodArgs) do |event, args|
      suffix = event.phase.enter? ? ":#{event.tag}" : ""
      log << "#{event.phase.to_s.downcase}:#{event.zone_id}:#{args.mood}#{suffix}"
    end

    source = {
      "version" => 1,
      "root"    => {
        "id"       => "root",
        "children" => [
          {
            "id"         => "campfire_zone",
            "name"       => "Campfire Dusk Zone",
            "components" => [
              {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 4.0, "y" => 0.0, "z" => 2.0}},
              {"type" => "garnet.trigger_zone", "version" => 1, "values" => {
                "shape"       => "cylinder",
                "radius"      => 2.5,
                "tag"         => "campfire",
                "on_enter"    => {"id" => "test.mood_action", "version" => 1, "values" => {"mood" => "dusk"}},
                "on_exit"     => {"id" => "test.mood_action", "version" => 1, "values" => {"mood" => "morning"}},
                "on_interact" => {"id" => "test.mood_action", "version" => 1, "values" => {"mood" => "hearth"}},
              }},
            ],
          },
        ],
      },
    }.to_json

    instance = registry.build(source)
    world = Garnet::World.new
    world.adopt(instance.root)
    runtime = SD::TriggerRuntime.new

    runtime.update(instance, V3.new(0_f32, 0_f32, 0_f32))
    log.should be_empty

    runtime.update(instance, V3.new(4.5_f32, 0_f32, 2.0_f32))
    log.should eq(["enter:campfire_zone:dusk:campfire"])
    runtime.inside?("campfire_zone").should be_true

    # Staying inside does not re-fire enter
    runtime.update(instance, V3.new(4.2_f32, 0_f32, 2.1_f32))
    log.size.should eq(1)

    # Interact fires nearest active zone
    runtime.interact(instance, V3.new(4.2_f32, 0_f32, 2.1_f32)).should eq("campfire_zone")
    log.should eq(["enter:campfire_zone:dusk:campfire", "interact:campfire_zone:hearth"])

    # Leaving fires exit
    runtime.update(instance, V3.new(12.0_f32, 0_f32, 2.0_f32))
    log.should eq(["enter:campfire_zone:dusk:campfire", "interact:campfire_zone:hearth", "exit:campfire_zone:morning"])
    runtime.inside?("campfire_zone").should be_false
  end

  it "returns exact 3D surface hit coordinates from ViewportProjection#pick_hit" do
    mesh = Garnet::Graphics::Mesh3D::PLANE
    draw = Garnet::Graphics::Draw3D.new(mesh,
      Garnet::Math::Mat4.identity.translate(0_f32, 2.5_f32, 0_f32).rotate_x((-::Math::PI / 2).to_f32).scale(10_f32, 10_f32, 1_f32))
    view = Garnet::Math::Mat4.look_at(V3.new(0_f32, 8_f32, 10_f32), V3.new(0_f32, 2.5_f32, 0_f32), V3.new(0_f32, 1_f32, 0_f32))
    proj = Garnet::Math::Mat4.perspective(0.8_f32, 16_f32 / 9_f32, 0.1_f32, 100_f32) * view
    vp = Garnet::Graphics::ViewportProjection.new(
      Garnet::Math::Rect.new(0_f32, 0_f32, 640_f32, 360_f32),
      Garnet::Graphics::RenderTarget.new(640, 360),
      proj)
    hit = vp.pick_hit([{"ground", draw}], 320_f32, 180_f32)
    hit.should_not be_nil
    hit.not_nil!.owner.should eq("ground")
    hit.not_nil!.point.y.should be_close(2.5_f32, 0.05_f32)
  end
end
