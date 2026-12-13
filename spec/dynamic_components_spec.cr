require "spec"
require "../src/garnet-scene-data"

private def make_dynamic_health_v1 : Garnet::Reflect::TypeInfo
  Garnet::Reflect::TypeInfo.new(
    "game.health",
    "Game::Health",
    [
      Garnet::Reflect::FieldInfo.new(
        0, "hp", "hp", Garnet::Reflect::FieldKind::Float, "Float32",
        default: JSON::Any.new(100.0),
        label: "HP",
        constraints: [Garnet::Reflect::Constraint.range(0.0, 100.0)],
      ),
    ],
    role: Garnet::Reflect::TypeRole::Component,
    label: "Health",
    category: "Gameplay",
  )
end

private def make_dynamic_health_v2 : Garnet::Reflect::TypeInfo
  Garnet::Reflect::TypeInfo.new(
    "game.health",
    "Game::Health",
    [
      Garnet::Reflect::FieldInfo.new(
        0, "hp", "hp", Garnet::Reflect::FieldKind::Float, "Float32",
        default: JSON::Any.new(100.0),
        label: "HP",
        constraints: [Garnet::Reflect::Constraint.range(0.0, 50.0)],
      ),
      Garnet::Reflect::FieldInfo.new(
        1, "shield", "shield", Garnet::Reflect::FieldKind::Float, "Float32",
        default: JSON::Any.new(25.0),
        label: "Shield",
        constraints: [Garnet::Reflect::Constraint.range(0.0, 100.0)],
      ),
    ],
    role: Garnet::Reflect::TypeRole::Component,
    label: "Health",
    category: "Gameplay",
  )
end

private def make_dynamic_stamina : Garnet::Reflect::TypeInfo
  Garnet::Reflect::TypeInfo.new(
    "game.stamina",
    "Game::Stamina",
    [
      Garnet::Reflect::FieldInfo.new(
        0, "max", "max", Garnet::Reflect::FieldKind::Float, "Float32",
        default: JSON::Any.new(50.0),
        label: "Max Stamina",
      ),
    ],
    role: Garnet::Reflect::TypeRole::Component,
    label: "Stamina",
    category: "Gameplay",
  )
end

describe "Garnet::SceneData dynamic components" do
  it "registers, attaches multiple dynamic components on one entity, and live-updates them" do
    registry = Garnet::SceneData::Registry.new
    registry.register_dynamic(make_dynamic_health_v1)
    registry.register_dynamic(make_dynamic_stamina)

    source = {
      version: 1,
      root:    {
        id:         "player",
        components: [
          {type: "game.health", version: 1, values: {hp: 80.0}},
          {type: "game.stamina", version: 1, values: {max: 60.0}},
        ],
        children: [] of JSON::Any,
      },
    }.to_json

    doc = Garnet::SceneData::Document.new(registry, source)
    world = Garnet::World.new
    world.adopt(doc.preview.root)

    entity = doc.preview["player"]
    dyn = entity[Garnet::SceneData::DynamicComponents]
    dyn.has?("game.health").should be_true
    dyn.has?("game.stamina").should be_true
    (dyn.get?("game.health") || fail "Missing component with hp")["hp"].as_f.should eq(80.0)
    (dyn.get?("game.stamina") || fail "Missing component with max")["max"].as_f.should eq(60.0)

    # Live edit updates only the targeted dynamic component without clobbering siblings.
    doc.apply(Garnet::SceneData::Operation.set("player", "game.health", "hp", JSON::Any.new(45.0)))
    updated = doc.preview["player"][Garnet::SceneData::DynamicComponents]
    (updated.get?("game.health") || fail "Missing component with hp")["hp"].as_f.should eq(45.0)
    (updated.get?("game.stamina") || fail "Missing component with max")["max"].as_f.should eq(60.0)

    # Live read-back via Registry#live_values works identically to compiled components.
    (registry.live_values(doc.preview["player"], "game.health") || fail "Missing component with hp")["hp"].as_f.should eq(45.0)

    # Removing one dynamic component leaves the other intact.
    doc.apply(Garnet::SceneData::Operation.remove_component("player", "game.stamina"))
    after_remove = doc.preview["player"][Garnet::SceneData::DynamicComponents]
    after_remove.has?("game.health").should be_true
    after_remove.has?("game.stamina").should be_false
  end

  it "syncs dynamic schemas, reflects new defaults, and reports non-destructive diagnostics on edits and removals" do
    registry = Garnet::SceneData::Registry.new
    registry.lenient_dynamic = true

    # Opening a scene referencing an unknown component in lenient mode succeeds via tombstone.
    source = {
      version: 1,
      root:    {
        id:         "hero",
        components: [
          {type: "game.health", version: 1, values: {hp: 80.0, legacy_armor: 10.0}},
        ],
        children: [] of JSON::Any,
      },
    }.to_json

    doc = Garnet::SceneData::Document.new(registry, source)
    registry.removed_dynamic?("game.health").should be_true
    registry.schemas.map(&.id).should_not contain("game.health")

    # Syncing v1 activates game.health and surfaces unknown_property for legacy_armor without failing!
    res1 = registry.sync_dynamic_schemas([make_dynamic_health_v1])
    res1.added.should eq(["game.health"])
    registry.removed_dynamic?("game.health").should be_false
    doc.refresh_dynamic_schemas.should be_true

    diags1 = registry.dynamic_diagnostics(doc)
    diags1.size.should eq(1)
    diags1[0].code.should eq("unknown_property")
    diags1[0].field.should eq("legacy_armor")

    # Syncing v2 adds `shield` (default 25.0) and lowers `hp` max to 50.0 (existing 80.0 -> out_of_range diagnostic).
    res2 = registry.sync_dynamic_schemas([make_dynamic_health_v2, make_dynamic_stamina])
    res2.added.should eq(["game.stamina"])
    res2.updated.should eq(["game.health"])
    res2.removed.should be_empty
    doc.refresh_dynamic_schemas.should be_true

    # Existing node immediately sees the newly added field's default!
    doc.property?("hero", "game.health", "shield").should eq(JSON::Any.new(25.0))
    (doc.preview["hero"][Garnet::SceneData::DynamicComponents].get?("game.health") || fail "Missing component with shield")["shield"].as_f.should eq(25.0)

    diags2 = registry.dynamic_diagnostics(doc)
    diags2.map(&.code).sort!.should eq(["out_of_range", "unknown_property"])

    # Removing game.health in code tombstones it: hidden from picker, preserved on node, reported in diagnostics.
    res3 = registry.sync_dynamic_schemas([make_dynamic_stamina])
    res3.removed.should eq(["game.health"])
    registry.removed_dynamic?("game.health").should be_true
    registry.schemas.map(&.id).should eq(["game.stamina"])
    doc.refresh_dynamic_schemas.should be_true

    diags3 = registry.dynamic_diagnostics(doc)
    diags3.size.should eq(1)
    diags3[0].code.should eq("removed_component")
    diags3[0].component_id.should eq("game.health")
    # Authored values stay preserved non-destructively!
    (doc.raw_component_values("hero", "game.health") || fail "Missing component with hp")["hp"].as_f.should eq(80.0)
  end
end
