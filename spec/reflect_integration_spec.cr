require "spec"
require "../src/garnet-scene-data"

@[Flags]
enum SceneReflectFlags : UInt32
  Solid
  Trigger
  Flammable
end

@[Garnet::Reflect::Type(id: "spec.circle_hit")]
@[Garnet::Reflect::Tag(name: "circle")]
struct SceneSpecCircleHit
  include Garnet::Reflect::Object

  @[Garnet::Reflect::Field(min: 0)]
  getter radius : Float32 = 1_f32

  def initialize(@radius : Float32 = 1_f32)
  end
end

@[Garnet::Reflect::Type(id: "spec.box_hit")]
@[Garnet::Reflect::Tag(name: "box")]
struct SceneSpecBoxHit
  include Garnet::Reflect::Object

  @[Garnet::Reflect::Field(min: 0)]
  getter width : Float32 = 2_f32

  @[Garnet::Reflect::Field(min: 0)]
  getter height : Float32 = 2_f32

  def initialize(@width : Float32 = 2_f32, @height : Float32 = 2_f32)
  end
end

Garnet::Reflect.tagged_union SceneSpecHitShape, SceneSpecCircleHit, SceneSpecBoxHit, tag_field: "kind"

@[Garnet::Reflect::Type(id: "spec.reflect_enemy", version: 1, role: :component, category: "Gameplay")]
struct SceneReflectEnemy < Garnet::Component
  include Garnet::Reflect::Object

  @[Garnet::Reflect::Field(min: 0, max: 500, step: 1, units: "hp", group: "Combat", save: true)]
  getter hp : Int32 = 100

  @[Garnet::Reflect::Field(group: "Combat", visible_if: "hp < 50")]
  getter enrage_multiplier : Float32 = 1.5_f32

  @[Garnet::Reflect::Field(save: true)]
  getter flags : SceneReflectFlags = SceneReflectFlags::Solid

  @[Garnet::Reflect::Field(save: true)]
  getter resistances : Hash(String, Float32) = {"fire" => 0.5_f32}

  @[Garnet::Reflect::Field]
  getter tags : Set(String) = Set{"boss"}

  @[Garnet::Reflect::Field]
  getter cooldown : Time::Span = 1.5.seconds

  @[Garnet::Reflect::Field]
  getter tile : Garnet::Math::IVec2 = Garnet::Math::IVec2.new(3, 4)

  @[Garnet::Reflect::Field]
  getter shape : SceneSpecHitShape = SceneSpecHitShape.new(SceneSpecCircleHit.new(2.5_f32))

  @[Garnet::Reflect::Field]
  getter ally : Garnet::SceneData::PersistentRef? = nil

  def initialize(
    @hp : Int32 = 100,
    @enrage_multiplier : Float32 = 1.5_f32,
    @flags : SceneReflectFlags = SceneReflectFlags::Solid,
    @resistances : Hash(String, Float32) = {"fire" => 0.5_f32},
    @tags : Set(String) = Set{"boss"},
    @cooldown : Time::Span = 1.5.seconds,
    @tile : Garnet::Math::IVec2 = Garnet::Math::IVec2.new(3, 4),
    @shape : SceneSpecHitShape = SceneSpecHitShape.new(SceneSpecCircleHit.new(2.5_f32)),
    @ally : Garnet::SceneData::PersistentRef? = nil,
  )
  end
end

@[Garnet::Reflect::Type(id: "spec.reflect_director", role: :resource)]
class SceneReflectDirector
  include Garnet::Reflect::Object

  @[Garnet::Reflect::Field(save: true)]
  property wave : Int32 = 1

  @[Garnet::Reflect::Field(save: true)]
  property difficulty : Float64 = 1.0

  def initialize(@wave : Int32 = 1, @difficulty : Float64 = 1.0)
  end
end

struct SceneRefTargetComp < Garnet::Component
  getter name : String

  def initialize(@name : String = "target")
  end
end

@[Garnet::SceneData::State(id: "spec.target_link_state", version: 1)]
struct SceneTargetLinkState < Garnet::Component
  include Garnet::SceneData::Authored

  @[Garnet::SceneData::Property]
  getter target : Garnet::SceneData::EntityReference(SceneRefTargetComp)

  def initialize(@target : Garnet::SceneData::EntityReference(SceneRefTargetComp))
  end
end

describe "Garnet::SceneData unified reflection integration" do
  it "registers reflected components, validates rich kinds + nullable arrays, and emits rich JSON Schema" do
    registry = Garnet::SceneData::Registry.new
    registry.register_reflected(SceneReflectEnemy)

    schema = registry.schema?("spec.reflect_enemy") || raise "missing reflected schema"
    (schema.field?("hp") || raise "missing hp").kind.should eq(Garnet::SceneData::FieldKind::Integer)
    (schema.field?("flags") || raise "missing flags").kind.should eq(Garnet::SceneData::FieldKind::BitFlags)
    (schema.field?("resistances") || raise "missing res").kind.should eq(Garnet::SceneData::FieldKind::Map)
    (schema.field?("tags") || raise "missing tags").kind.should eq(Garnet::SceneData::FieldKind::Set)
    (schema.field?("cooldown") || raise "missing cd").kind.should eq(Garnet::SceneData::FieldKind::TimeSpan)
    (schema.field?("tile") || raise "missing tile").kind.should eq(Garnet::SceneData::FieldKind::IVec2)
    (schema.field?("shape") || raise "missing shape").kind.should eq(Garnet::SceneData::FieldKind::TaggedUnion)
    (schema.field?("ally") || raise "missing ally").kind.should eq(Garnet::SceneData::FieldKind::PersistentRef)

    # Expression-based visible_if evaluation.
    enrage = schema.field?("enrage_multiplier") || raise "missing enrage"
    enrage.visible?({"hp" => JSON::Any.new(80_i64)}).should be_false
    enrage.visible?({"hp" => JSON::Any.new(30_i64)}).should be_true

    # JSON Schema includes new kinds + x-garnet-* extension metadata.
    hp_field = schema.field?("hp") || raise "missing hp"
    hp_schema = Garnet::SceneData::JSONSchema.field_schema(hp_field).as_h
    hp_schema["type"].as_s.should eq("integer")
    hp_schema["x-garnet-group"].as_s.should eq("Combat")
    hp_schema["x-garnet-step"].as_f.should eq(1.0)
    hp_schema["x-garnet-units"].as_s.should eq("hp")

    enrage_schema = Garnet::SceneData::JSONSchema.field_schema(enrage).as_h
    enrage_schema["x-garnet-visible-if"].as_s.should eq("hp < 50")

    shape_field = schema.field?("shape") || raise "missing shape"
    shape_schema = Garnet::SceneData::JSONSchema.field_schema(shape_field).as_h
    shape_schema["oneOf"].as_a.size.should eq(2)

    # Instantiate a scene document containing the reflected component.
    doc_json = <<-JSON
      {
        "version": 1,
        "root": {
          "id": "root",
          "children": [
            {
              "id": "boss",
              "components": [
                {
                  "type": "spec.reflect_enemy",
                  "version": 1,
                  "values": {
                    "hp": 250,
                    "flags": ["solid", "flammable"],
                    "resistances": {"fire": 0.9},
                    "tags": ["elite", "undead"],
                    "cooldown": 2.25,
                    "tile": [7, -2],
                    "shape": {"kind": "box", "width": 4.0, "height": 5.0},
                    "ally": "npc-guid-1"
                  }
                }
              ]
            }
          ]
        }
      }
      JSON
    instance = registry.build(doc_json)
    boss = instance["boss"]
    comp = boss[SceneReflectEnemy]
    comp.hp.should eq(250)
    comp.flags.should eq(SceneReflectFlags::Solid | SceneReflectFlags::Flammable)
    comp.resistances.should eq({"fire" => 0.9_f32})
    comp.tags.should eq(Set{"elite", "undead"})
    comp.cooldown.total_seconds.should be_close(2.25, 1e-6)
    comp.tile.should eq(Garnet::Math::IVec2.new(7, -2))
    comp.shape.value.should eq(SceneSpecBoxHit.new(4_f32, 5_f32))
    comp.ally.should eq(Garnet::SceneData::PersistentRef.new("npc-guid-1"))

    # Array(T?) with null elements passes validation cleanly.
    nullable_schema = Garnet::SceneData::Schema.new("spec.nullable_list", 1, [
      Garnet::SceneData::Field.array("slots", Garnet::SceneData::Field.new("item", :text, required: false)),
    ])
    registry.register(nullable_schema, SceneRefTargetComp) { |_| SceneRefTargetComp.new }
    nullable_doc = <<-JSON
      {
        "version": 1,
        "root": {
          "id": "root",
          "components": [
            {"type": "spec.nullable_list", "version": 1, "values": {"slots": ["sword", null, "shield"]}}
          ]
        }
      }
      JSON
    registry.build(nullable_doc)

    # Array(Action) is allowed in Field.array.
    slot = Garnet::SceneData::EventSlot(Int32).new("spec.clicked")
    action_list = Garnet::SceneData::Field.array("on_click", Garnet::SceneData::Field.action("action", slot))
    action_list.kind.should eq(Garnet::SceneData::FieldKind::Array)
  end

  it "saves and restores reflected ECS resources, reflected components, EntityReferences, and binary WorldSaveData" do
    registry = Garnet::SceneData::Registry.new
    registry.state(SceneTargetLinkState)

    world = Garnet::World.new
    director = world.add_resource(SceneReflectDirector.new(wave: 7, difficulty: 2.5))
    beacon = world.spawn(
      Garnet::SceneData::PersistentId.new("beacon-1", scene_authored: true),
      SceneRefTargetComp.new("alpha")
    )
    enemy = world.spawn(
      Garnet::SceneData::PersistentId.new("enemy-1", scene_authored: true),
      SceneReflectEnemy.new(hp: 42, flags: SceneReflectFlags::Trigger, resistances: {"ice" => 0.75_f32}),
      SceneTargetLinkState.new(Garnet::SceneData::EntityReference(SceneRefTargetComp).new("beacon-1", beacon))
    )

    save = registry.save_world(world, scene: "arena")
    save.resources.has_key?("spec.reflect_director").should be_true

    # Round-trip through compact binary world save envelope.
    restored_save = Garnet::SceneData::WorldSaveData.from_binary(save.to_binary)

    # Mutate world state before restoring.
    director.wave = 1
    director.difficulty = 0.5
    world.set(enemy, SceneReflectEnemy.new(hp: 500))

    report = registry.load_world(world, restored_save)
    report.resources_restored.should eq(1)
    director.wave.should eq(7)
    director.difficulty.should eq(2.5)
    enemy[SceneReflectEnemy].hp.should eq(42)
    enemy[SceneReflectEnemy].flags.should eq(SceneReflectFlags::Trigger)
    enemy[SceneReflectEnemy].resistances.should eq({"ice" => 0.75_f32})
    enemy[SceneTargetLinkState].target.entity?.should eq(beacon)
  end

  it "evaluates expressions directly against live ECS components and resources via WorldEnvironment" do
    world = Garnet::World.new
    director = world.add_resource(SceneReflectDirector.new(wave: 3, difficulty: 2.0))
    enemy = world.spawn(SceneReflectEnemy.new(hp: 40))

    schema = Garnet::Expression::Schema.new
    env = Garnet::SceneData::WorldEnvironment.new(world, enemy)
      .bind_component(SceneReflectEnemy, "enemy", schema: schema)
      .bind_resource(SceneReflectDirector, "director", schema: schema)

    prog = Garnet::Expression.compile("enemy.hp < 50 and director.wave >= 3", schema)
    memo = Garnet::Expression::Memo.new(prog)
    memo.value(env).should be_true
    memo.value(env).should be_true
    memo.evaluations.should eq(1)

    comp_id = world.component_id_for(SceneReflectEnemy)
    hp_path = SceneReflectEnemy.reflect_resolve_path("hp") || raise "missing hp"
    world.write_reflected_scalar(enemy, comp_id, hp_path.field_index, 120.0)
    memo.value(env).should be_false
    memo.evaluations.should eq(2)

    director.wave = 1
    env.bump_resource_revision
    memo.stale?(env).should be_true
  end

  it "encodes binary saves with GWS2 Reflect::Binary without JSON and keeps GWS1 compatibility" do
    registry = Garnet::SceneData::Registry.new
    world = Garnet::World.new
    director = world.add_resource(SceneReflectDirector.new(wave: 11, difficulty: 3.25))
    enemy = world.spawn(
      Garnet::SceneData::PersistentId.new("enemy-bin-1", scene_authored: true),
      SceneReflectEnemy.new(hp: 77, flags: SceneReflectFlags::Trigger, resistances: {"fire" => 0.5_f32})
    )

    binary = registry.save_world_binary(world, scene: "crypt")
    Garnet::Reflect::BinaryReader.new(binary).read_u32.should eq(Garnet::SceneData::WorldSaveData::BINARY_MAGIC_V2)

    decoded = Garnet::SceneData::WorldSaveData.from_binary(binary)
    decoded.resources.should be_empty
    decoded.resources_binary.has_key?("spec.reflect_director").should be_true
    decoded.entities.first.reflected.should be_empty
    decoded.entities.first.reflected_binary.has_key?("spec.reflect_enemy").should be_true

    director.wave = 1
    director.difficulty = 0.25
    world.set(enemy, SceneReflectEnemy.new(hp: 999))

    report = registry.load_world_binary(world, binary)
    report.resources_restored.should eq(1)
    director.wave.should eq(11)
    director.difficulty.should eq(3.25)
    enemy[SceneReflectEnemy].hp.should eq(77)
    enemy[SceneReflectEnemy].flags.should eq(SceneReflectFlags::Trigger)
    enemy[SceneReflectEnemy].resistances.should eq({"fire" => 0.5_f32})

    # Legacy GWS1 JSON-wrapped payloads still decode cleanly.
    legacy_writer = Garnet::Reflect::BinaryWriter.new
    legacy_writer.write_u32(Garnet::SceneData::WorldSaveData::BINARY_MAGIC)
    legacy_writer.write_varuint(1_u64)
    legacy_writer.write_string(registry.save_world(world, scene: "legacy").to_json)
    legacy = Garnet::SceneData::WorldSaveData.from_binary(legacy_writer.to_slice)
    legacy.scene.should eq("legacy")
  end

  it "compiles reflected components into GSC2 Reflect::Binary scenes and instantiates without JSON" do
    registry = Garnet::SceneData::Registry.new
    registry.register_reflected(SceneReflectEnemy)
    source = %({"version":1,"root":{"id":"root","children":[{"id":"boss","components":[{"type":"spec.reflect_enemy","version":1,"values":{"hp":88,"flags":["solid","trigger"],"resistances":{"poison":0.4},"ally":"npc-9"}}]}]}})

    compiled = Garnet::SceneData::CompiledScene.compile(registry, source)
    compiled.planned_binary?.should be_true
    reloaded = Garnet::SceneData::CompiledScene.from_bytes(compiled.to_bytes)
    reloaded.planned_binary?.should be_true

    instance = reloaded.instantiate(registry)
    boss = instance["boss"]
    comp = boss[SceneReflectEnemy]
    comp.hp.should eq(88)
    comp.flags.should eq(SceneReflectFlags::Solid | SceneReflectFlags::Trigger)
    comp.resistances.should eq({"poison" => 0.4_f32})
    comp.ally.should eq(Garnet::SceneData::PersistentRef.new("npc-9"))
  end

  it "resolves PersistentRef in O(1) via PersistentIdIndex across spawns and kills" do
    world = Garnet::World.new
    first = world.spawn(Garnet::SceneData::PersistentId.new("guid-a", scene_authored: true))
    ref_a = Garnet::SceneData::PersistentRef.new("guid-a")
    ref_b = Garnet::SceneData::PersistentRef.new("guid-b")

    ref_a.resolve?(world).should eq(first)
    ref_b.resolve?(world).should be_nil
    world.resource?(Garnet::SceneData::PersistentIdIndex).should_not be_nil

    second = world.spawn(Garnet::SceneData::PersistentId.new("guid-b", scene_authored: false))
    ref_b.resolve?(world).should eq(second)

    first.kill!
    ref_a.resolve?(world).should be_nil
    ref_b.resolve?(world).should eq(second)
  end
end
