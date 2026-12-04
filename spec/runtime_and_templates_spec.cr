require "spec"
require "file_utils"
require "../src/garnet-scene-data/runtime"

module Phase2Spec
  class Recorder
    class_property events = [] of String
  end

  @[Garnet::SceneData::Component(id: "phase2.marker", version: 1)]
  struct Marker < Garnet::Component
    include Garnet::SceneData::Authored

    @[Garnet::SceneData::Property]
    getter label : String = "default"

    @[Garnet::SceneData::Property]
    getter target : Garnet::SceneData::EntityReference(Marker)? = nil

    def initialize(@label = "default", @target = nil)
    end
  end

  @[Garnet::SceneData::Action(slot: Garnet::SceneData::Triggers::EVENT, id: "phase2.ping", version: 1)]
  struct PingAction
    include Garnet::SceneData::Authored

    @[Garnet::SceneData::Property]
    getter message : String = "ping"

    def initialize(@message = "ping")
    end

    def call(event : Garnet::SceneData::TriggerEvent) : Nil
      Recorder.events << "#{event.phase}:#{event.zone_id}:#{message}:world=#{!event.world.nil?}"
    end
  end
end

describe "Phase 2 SceneData runtime, @[Action], prop templates, and trigger actions" do
  it "leaves colliders to the physics schemas" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::World3D.register(registry)
    registry.schema?("garnet.walk_surface3d").should_not be_nil
    registry.schema?("garnet.collider3d").should be_nil
  end

  it "authors a character controller's height" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::World3D.register(registry)
    instance = registry.build({"version" => 1, "root" => {"id" => "hero", "components" => [
      {"type" => "garnet.character_controller3d", "version" => 1, "values" => {"height" => 1.2}},
    ]}}.to_json)
    instance.root[Garnet::Scene::Components::CharacterController3D].height.should eq(1.2_f32)
    Garnet::SceneData::World3D::CharacterController3D.new.component.height.should eq(1.8_f32)
  end

  it "register_all skips annotated types the editor's standard sets already registered" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    Garnet::SceneData::World3D.register(registry)
    Garnet::SceneData::UIActions.register(registry)
    Garnet::SceneData::RuntimeActions.register(registry)
    trigger_schema = registry.schema("garnet.trigger_actor")

    registry.register_all

    registry.schema("garnet.trigger_actor").should be(trigger_schema)
    registry.schema?("phase2.marker").should_not be_nil
    registry.action_schema?("phase2.ping").should_not be_nil
    registry.register_all
    # Registering one type explicitly still refuses a duplicate.
    expect_raises(ArgumentError, /Already registered scene component phase2.marker/) do
      registry.register(Phase2Spec::Marker)
    end
  end

  it "auto-registers @[Action] handlers via register_all(Namespace)" do
    Phase2Spec::Recorder.events.clear
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    registry.register_all(Phase2Spec)

    registry.schema?("phase2.marker").should_not be_nil
    registry.action_schema?("phase2.ping").should_not be_nil

    source = {
      "version" => 1,
      "root"    => {
        "id"       => "world",
        "children" => [
          {
            "id"         => "door_zone",
            "components" => [
              {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 0.0, "y" => 0.0, "z" => 0.0}},
              {
                "type"    => "garnet.trigger_zone",
                "version" => 1,
                "values"  => {
                  "radius"      => 2.0,
                  "on_enter"    => {"id" => "phase2.ping", "version" => 1, "values" => {"message" => "entered"}},
                  "on_exit"     => {"id" => "phase2.ping", "version" => 1, "values" => {"message" => "exited"}},
                  "on_interact" => {"id" => "phase2.ping", "version" => 1, "values" => {"message" => "used"}},
                },
              },
            ],
          },
          {
            "id"         => "hero",
            "components" => [
              {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 5.0, "y" => 0.0, "z" => 0.0}},
              {"type" => "garnet.trigger_actor", "version" => 1, "values" => {"tag" => "player", "interact_key" => "e"}},
            ],
          },
        ],
      },
    }.to_json

    world = Garnet::World.new
    instance = registry.build(source)
    world.adopt(instance.root)

    # The physics trigger plugin (garnet-physics3d-scene) fires these links;
    # here they're called the way it calls them.
    door = instance["door_zone"]
    zone = door[Garnet::SceneData::TriggerZone]
    [{zone.on_enter, Garnet::SceneData::TriggerPhase::Enter},
     {zone.on_interact, Garnet::SceneData::TriggerPhase::Interact},
     {zone.on_exit, Garnet::SceneData::TriggerPhase::Exit}].each do |(link, phase)|
      (link || raise "unbound #{phase}").call(Garnet::SceneData::TriggerEvent.new(phase, door, "door_zone",
        Garnet::Math::Vec3.new(0_f32, 0_f32, 0_f32), actor: instance["hero"], instance: instance, world: world))
    end
    Phase2Spec::Recorder.events.should eq([
      "Enter:door_zone:entered:world=true",
      "Interact:door_zone:used:world=true",
      "Exit:door_zone:exited:world=true",
    ])
  end

  it "supports prop template cloning, unpacking instances, and extracting derived templates" do
    registry = Garnet::SceneData::Registry.new
    registry.register_all(Phase2Spec)

    prop_template = {
      "version" => 1,
      "root"    => {
        "id"         => "lamp",
        "components" => [
          {"type" => "phase2.marker", "version" => 1, "values" => {"label" => "lamp_base", "target" => "bulb"}},
        ],
        "children" => [
          {
            "id"         => "bulb",
            "components" => [
              {"type" => "phase2.marker", "version" => 1, "values" => {"label" => "warm_bulb"}},
            ],
          },
        ],
      },
    }.to_json
    registry.scene_asset("props.lamp", prop_template)

    scene_json = {
      "version" => 1,
      "root"    => {
        "id"       => "level",
        "children" => [
          {
            "id"        => "lamp_linked",
            "instance"  => "props.lamp",
            "overrides" => [
              {"node" => "bulb", "component" => "phase2.marker", "version" => 1, "values" => {"label" => "blue_bulb"}},
            ],
          },
        ],
      },
    }.to_json

    doc = Garnet::SceneData::Document.new(registry, scene_json)

    # 1. Clone asset as detached editable subtree with an override
    doc.edit(record_undo: true) do |draft|
      draft.clone_asset("level", "lamp_clone", "props.lamp",
        overrides: [Garnet::SceneData::Override.new("bulb", Phase2Spec::Marker.scene_binding, Phase2Spec::Marker.new("green_bulb"))])
    end

    doc.instance_asset("lamp_clone").should be_nil
    doc.preview["lamp_clone"][Phase2Spec::Marker].target.not_nil!.id.should eq("lamp_clone-bulb")
    doc.preview["lamp_clone-bulb"][Phase2Spec::Marker].label.should eq("green_bulb")

    # Cloned node can freely add new children (impossible on linked instances)
    doc.edit(record_undo: true) do |draft|
      draft.append("lamp_clone", "lamp_clone-shade")
      draft.add_component("lamp_clone-shade", Phase2Spec::Marker.scene_binding, Phase2Spec::Marker.new("silk"))
    end
    doc.preview["lamp_clone-shade"][Phase2Spec::Marker].label.should eq("silk")

    # 2. Extract derived template from the customized clone and register it
    derived = doc.extract_template("lamp_clone", root_id: "fancy_lamp")
    registry.scene_asset("props.fancy_lamp", derived.to_json)

    fancy = registry.instantiate("props.fancy_lamp", node: "porch")
    fancy["porch"][Phase2Spec::Marker].target.not_nil!.id.should eq("porch/bulb")
    fancy["porch/bulb"][Phase2Spec::Marker].label.should eq("green_bulb")
    fancy["porch/shade"][Phase2Spec::Marker].label.should eq("silk")

    # 3. Unpack linked instance in-place preserving overrides, and undo restores instance
    doc.instance_asset("lamp_linked").should eq("props.lamp")
    doc.unpack_instance("lamp_linked")
    doc.instance_asset("lamp_linked").should be_nil
    doc.preview["lamp_linked-bulb"][Phase2Spec::Marker].label.should eq("blue_bulb")
    doc.preview["lamp_linked"][Phase2Spec::Marker].target.not_nil!.id.should eq("lamp_linked-bulb")

    doc.undo.should be_true
    doc.instance_asset("lamp_linked").should eq("props.lamp")
    doc.preview["lamp_linked/bulb"][Phase2Spec::Marker].label.should eq("blue_bulb")
  end

  it "loads a project via SchemaPlugin + LoaderPlugin and transitions scenes via built-in garnet.load_scene" do
    tmp = File.join(Dir.tempdir, "garnet-phase2-proj-#{Process.pid}-#{Random.rand(100_000)}")
    FileUtils.mkdir_p(File.join(tmp, "assets", "scenes"))
    begin
      start_scene = {
        "version" => 1,
        "root"    => {
          "id"       => "cove",
          "children" => [
            {
              "id"         => "cam",
              "components" => [
                {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 0.0, "y" => 4.0, "z" => 8.0}},
                {"type" => "garnet.camera3d", "version" => 1, "values" => {} of String => JSON::Any},
              ],
            },
            {
              "id"         => "ferry_zone",
              "components" => [
                {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 0.0, "y" => 0.0, "z" => 0.0}},
                {
                  "type"    => "garnet.trigger_zone",
                  "version" => 1,
                  "values"  => {
                    "radius"   => 2.5,
                    "on_enter" => {"id" => "garnet.load_scene", "version" => 1, "values" => {"scene" => "scenes/harbor.scene.json", "spawn" => "dock"}},
                  },
                },
              ],
            },
            {
              "id"         => "player",
              "components" => [
                {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 6.0, "y" => 0.0, "z" => 0.0}},
                {"type" => "garnet.trigger_actor", "version" => 1, "values" => {"tag" => "player"}},
              ],
            },
          ],
        },
      }
      harbor_scene = {
        "version" => 1,
        "root"    => {
          "id"       => "harbor",
          "children" => [
            {
              "id"         => "harbor_cam",
              "components" => [
                {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 0.0, "y" => 5.0, "z" => 10.0}},
                {"type" => "garnet.camera3d", "version" => 1, "values" => {} of String => JSON::Any},
              ],
            },
          ],
        },
      }
      File.write(File.join(tmp, "assets", "scenes", "cove.scene.json"), start_scene.to_json)
      File.write(File.join(tmp, "assets", "scenes", "harbor.scene.json"), harbor_scene.to_json)
      File.write(File.join(tmp, "garnet.project.json"), {
        "schema"  => 1,
        "name"    => "Phase2Test",
        "app_id"  => "org.garnet.phase2test",
        "assets"  => {"roots" => ["assets"]},
        "scenes"  => {"start" => "scenes/cove.scene.json"},
        "targets" => {"desktop" => {"platform" => "desktop", "backend" => "gl"}},
      }.to_json)

      loaded_ids = [] of String
      world = Garnet::World.new
      world.add_plugin(Garnet::Input::Plugin.new)
      world.add_plugin(Garnet::SceneData::SchemaPlugin.new)
      world.add_plugin(Garnet::SceneData::LoaderPlugin.new(project_dir: tmp))

      manager = world.resource(Garnet::SceneData::SceneManager)
      manager.on_load { |_inst, _doc, id| loaded_ids << id }

      # Frame 1 runs Phase::Startup and loads cove.scene.json
      world.frame(0.016_f32)
      manager.active_id.should eq("scenes/cove.scene.json")
      cove = manager.instance.not_nil!
      cove.root.has_component?(Garnet::Scene::Components::Scene3DRoot).should be_true
      cove["cam"].has_component?(Garnet::Scene::Components::ScreenCamera3D).should be_true

      # ferry_zone's garnet.load_scene, fired as the physics trigger plugin
      # fires it when the player walks in, swaps to the harbor.
      ferry = cove["ferry_zone"]
      (ferry[Garnet::SceneData::TriggerZone].on_enter || raise "unbound").call(Garnet::SceneData::TriggerEvent.new(
        :enter, ferry, "ferry_zone", Garnet::Math::Vec3.new(0_f32, 0_f32, 0_f32), actor: cove["player"], instance: cove, world: world))
      world.frame(0.016_f32)

      manager.active_id.should eq("scenes/harbor.scene.json")
      manager.active_spawn.should eq("dock")
      cove.root.dead?.should be_true
      manager.instance.not_nil!["harbor_cam"].has_component?(Garnet::Scene::Components::ScreenCamera3D).should be_true
      loaded_ids.should eq(["scenes/cove.scene.json", "scenes/harbor.scene.json"])
    ensure
      FileUtils.rm_rf(tmp)
    end
  end
end
