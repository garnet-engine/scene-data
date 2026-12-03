require "spec"
require "../src/garnet-scene-data"

module WorldSaveSpecFixture
  @[Garnet::SceneData::State(id: "r1.health", version: 2)]
  struct SaveHealth < Garnet::Component
    include Garnet::SceneData::Authored

    @[Garnet::SceneData::Property(min: 0)]
    getter hp : Int32 = 100

    @[Garnet::SceneData::Property(min: 0)]
    getter armor : Int32 = 0

    def initialize(@hp = 100, @armor = 0)
    end
  end

  @[Garnet::SceneData::State(id: "r1.position", version: 1)]
  struct SavePos < Garnet::Component
    include Garnet::SceneData::Authored

    @[Garnet::SceneData::Property]
    getter x : Float64 = 0.0

    @[Garnet::SceneData::Property]
    getter y : Float64 = 0.0

    def initialize(@x = 0.0, @y = 0.0)
    end
  end
end

describe "Garnet::SceneData persistent world save/load (R1)" do
  it "round-trips PersistentId authored entities, destroyed authored entities, dynamically spawned entities, and state migrations" do
    registry = Garnet::SceneData::Registry.new
    registry.state(WorldSaveSpecFixture::SaveHealth)
    registry.state(WorldSaveSpecFixture::SavePos)
    registry.migrate_state("r1.health", from: 1) do |values|
      upgraded = values.dup
      upgraded["armor"] = JSON::Any.new(5_i64)
      upgraded
    end

    # Session 1: build world with two authored entities (hero + crate) and spawn a dynamic loot drop
    world1 = Garnet::World.new
    hero1 = world1.spawn(
      Garnet::SceneData::SceneNode.new("hero", 1_u64),
      Garnet::SceneData::PersistentId.new("guid-hero", scene_authored: true),
      WorldSaveSpecFixture::SaveHealth.new(hp: 65, armor: 10),
      WorldSaveSpecFixture::SavePos.new(x: 12.5, y: -3.0)
    )
    crate1 = world1.spawn(
      Garnet::SceneData::SceneNode.new("crate_01", 1_u64),
      Garnet::SceneData::PersistentId.new("guid-crate-01", scene_authored: true),
      WorldSaveSpecFixture::SaveHealth.new(hp: 20, armor: 0)
    )
    # Destroy the crate and spawn a dynamic loot entity
    crate1.kill!
    loot1 = world1.spawn(
      Garnet::SceneData::PersistentId.new("guid-loot-99", prefab: "gold_pouch", scene_authored: false),
      WorldSaveSpecFixture::SavePos.new(x: 4.0, y: 7.5)
    )
    hero1.should_not be_nil
    loot1.should_not be_nil

    save = registry.save_world(
      world1,
      scene: "cavern_01",
      authored_ids: ["guid-hero", "guid-crate-01"],
      metadata: {"chapter" => JSON::Any.new(2_i64)}
    )
    save.destroyed.should eq(["guid-crate-01"])
    save.entities.size.should eq(2)

    # Serialize to JSON and reload (simulating Storage::Saves persistence)
    raw_json = save.to_json
    loaded_data = Garnet::SceneData::WorldSaveData.from_json(raw_json)
    loaded_data.scene.should eq("cavern_01")
    loaded_data.metadata["chapter"].as_i.should eq(2)

    # Session 2: freshly reload scene (hero at default 100 HP + crate alive again)
    world2 = Garnet::World.new
    hero2 = world2.spawn(
      Garnet::SceneData::SceneNode.new("hero", 2_u64),
      Garnet::SceneData::PersistentId.new("guid-hero", scene_authored: true),
      WorldSaveSpecFixture::SaveHealth.new(hp: 100, armor: 0),
      WorldSaveSpecFixture::SavePos.new(x: 0.0, y: 0.0)
    )
    crate2 = world2.spawn(
      Garnet::SceneData::SceneNode.new("crate_01", 2_u64),
      Garnet::SceneData::PersistentId.new("guid-crate-01", scene_authored: true),
      WorldSaveSpecFixture::SaveHealth.new(hp: 20, armor: 0)
    )

    spawned_prefabs = [] of String
    report = registry.load_world(world2, loaded_data, spawner: ->(prefab : String?, guid : String) {
      spawned_prefabs << (prefab || "")
      world2.spawn(Garnet::SceneData::PersistentId.new(guid, prefab: prefab, scene_authored: false))
    })

    report.destroyed.should eq(1)
    report.spawned.should eq(1)
    report.restored.should eq(2)
    report.skipped.should be_empty

    crate2.dead?.should be_true
    hero2[WorldSaveSpecFixture::SaveHealth].hp.should eq(65)
    hero2[WorldSaveSpecFixture::SaveHealth].armor.should eq(10)
    hero2[WorldSaveSpecFixture::SavePos].x.should eq(12.5)
    spawned_prefabs.should eq(["gold_pouch"])

    # Verify dynamically spawned loot entity exists with restored position
    restored_loot = nil.as(Garnet::Entity?)
    world2.query(Garnet::SceneData::PersistentId) do |entity, pid|
      restored_loot = entity if pid.guid == "guid-loot-99"
    end
    restored_loot.should_not be_nil
    if rl = restored_loot
      rl[WorldSaveSpecFixture::SavePos].x.should eq(4.0)
      rl[WorldSaveSpecFixture::SavePos].y.should eq(7.5)
    end

    # Verify v1 -> v2 state migration during load_world
    v1_save = Garnet::SceneData::WorldSaveData.from_json(<<-JSON)
      {
        "schema": "garnet-world-save-v1",
        "version": 1,
        "scene": "cavern_01",
        "entities": [
          {
            "guid": "guid-hero",
            "scene_node_id": "hero",
            "prefab": null,
            "dynamic": false,
            "states": [
              {"type": "r1.health", "version": 1, "values": {"hp": 42}}
            ]
          }
        ],
        "destroyed": [],
        "metadata": {}
      }
      JSON
    registry.load_world(world2, v1_save)
    hero2[WorldSaveSpecFixture::SaveHealth].hp.should eq(42)
    hero2[WorldSaveSpecFixture::SaveHealth].armor.should eq(5)
  end
end
