require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "./workspace"

module PreviewFixture
  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.position(entity : Garnet::Entity) : Garnet::Math::Vec3
    Garnet::SceneData::Transform3D.from(entity[Garnet::Scene::Components::Transform3D]).position
  end

  # Game code moving *entity* to *x*, as a system in Preview would.
  def self.move(entity : Garnet::Entity, x : Float32) : Nil
    (entity.world || raise "#{entity} isn't running").query(Garnet::Mut(Garnet::Scene::Components::Transform3D)) do |found, live|
      if found.same?(entity)
        current = Garnet::SceneData::Transform3D.from(live.value)
        live.value = Garnet::SceneData::Transform3D.new(Garnet::Math::Vec3.new(x, current.position.y, current.position.z)).component
      end
    end
  end
end

private def with_preview(&)
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, PreviewFixture.font, "workshop-unused.json")
  editor.frame(1260_f32, 820_f32)
  editor.play
  editor.frame(1260_f32, 820_f32)
  yield editor, editor.viewport.game || raise("Preview isn't running")
ensure
  editor.try &.close
end

describe "the scene running in Preview" do
  it "exposes the active project registry before plugins can create an empty one" do
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, PreviewFixture.font, "workshop-unused.json")
    registry = editor.registry
    registry.scene_asset("harbor", %({"version":1,"root":{"id":"pier"}}))
    editor.preview_world_setup = ->(world : Garnet::World, _scene : Garnet::SceneData::Instance) do
      live = world.resource(Garnet::SceneData::Registry) { Garnet::SceneData::Registry.new }
      live.same?(registry).should be_true
      live.scene_asset_source?("harbor").should_not be_nil
      nil
    end
    editor.play
    game = editor.viewport.game || fail "Preview did not start"
    game.root.world.try(&.resource?(Garnet::SceneData::Registry)).should be(registry)
  ensure
    editor.try &.close
  end

  it "takes edits without restarting and keeps values game code set" do
    with_preview do |editor, game|
      type = Garnet::Editor::Transform::TYPE
      rotor = game["rotor"]
      PreviewFixture.move(rotor, 7_f32)

      editor.document.apply(Garnet::SceneData::Operation.set("rotor", type, "y", JSON::Any.new(3.0)))
      editor.frame(1260_f32, 820_f32)
      editor.viewport.game.should be(game)
      game["rotor"].should be(rotor)
      PreviewFixture.position(rotor).x.should eq(7_f32)
      PreviewFixture.position(rotor).y.should eq(3_f32)

      editor.document.apply([Garnet::SceneData::Operation.add_node(editor.document.nodes.first.id, "marker"),
                             Garnet::SceneData::Operation.add_component("marker", type, {"x" => JSON::Any.new(1.0)})])
      editor.frame(1260_f32, 820_f32)
      editor.viewport.game.should be(game)
      PreviewFixture.position(game["marker"]).x.should eq(1_f32)
      PreviewFixture.position(rotor).x.should eq(7_f32)

      editor.document.undo
      editor.frame(1260_f32, 820_f32)
      game["marker"]?.should be_nil
    end
  end

  it "keeps a value game code changed with one command, undoably" do
    with_preview do |editor, game|
      type = Garnet::Editor::Transform::TYPE
      PreviewFixture.move(game["rotor"], 4.5_f32)
      authored = editor.document.property?("rotor", type, "x")
      editor.select_node("rotor")
      editor.run_command("preview.keep_runtime_values").should be_true
      editor.document.property?("rotor", type, "x").should eq(JSON::Any.new(4.5))
      editor.keep_runtime_values("rotor").should eq(0)
      editor.document.undo
      editor.document.property?("rotor", type, "x").should eq(authored)

      frame = editor.frame(1260_f32, 820_f32)
      frame.find(test_id: "keep:#{type}").size.should eq(1)
      editor.stop
      editor.frame(1260_f32, 820_f32).find(test_id: "keep:#{type}").should be_empty
    end
  end

  it "lists the running world's entities and systems and switches systems off" do
    with_preview do |editor, game|
      world = game.root.world || raise "Preview has no world"
      ticks = 0
      world.schedule.add(:update, name: "spec.ticker") { |_, _| ticks += 1 }
      runtime = Garnet::Entity.new
      runtime << Garnet::Name.new("spark")
      world.adopt(runtime)
      editor.docks.select(:runtime)
      frame = editor.frame(1260_f32, 820_f32, delta: 16.milliseconds)
      frame.find(test_id: "runtime-entity:workshop").size.should eq(1)
      ticks.should be > 0

      router = Garnet::UI::Router.new
      router.present(frame)
      router.activate(frame.find(test_id: "runtime-system:spec.ticker").first).should be_true
      editor.frame(1260_f32, 820_f32)
      counted = ticks
      editor.frame(1260_f32, 820_f32, delta: 16.milliseconds)
      ticks.should eq(counted)
      state = editor.preview_state
      state["systems"].as_a.find!(&.["name"].==("spec.ticker"))["enabled"].as_bool.should be_false
      state["entities"].as_a.find!(&.["node"]?.==("rotor"))["components"].as_a.map(&.as_s).should contain("Transform3D")
      state["entities"].as_a.map(&.["label"].as_s).should contain("spark")

      frame = editor.frame(1260_f32, 820_f32)
      router.present(frame)
      router.activate(frame.find(test_id: "runtime-entity:workshop").first).should be_true
      editor.selection.should eq("workshop")
      router.close
    end
  end
end

describe "Preview animation inspection" do
  it "reads the running entity's own evaluator and releases its trace" do
    with_preview do |editor, game|
      graph = Garnet::Animation::AnimationGraph.new([] of Garnet::Animation::ParameterDef, [
        Garnet::Animation::GraphLayer.new("base", "idle", [
          Garnet::Animation::StateNode.new("idle", Garnet::Animation::StateMotion.clip("rest")),
        ]),
      ])
      animator = Garnet::SceneData::Animator.new(graph: "live")
      evaluator = Garnet::Animation::GraphEvaluator.new(graph, {"rest" => 1.0})
      animator.state.evaluator = evaluator
      game["rotor"] << animator
      editor.inspect_animator("rotor", 3)["frames"].should eq(0)
      evaluator.advance(0.25.seconds)
      evaluator.advance(0.25.seconds)
      first = editor.inspect_animator("rotor", index: 0)
      first["trace"]["clocks"]["base"]["elapsed"].should eq(0.25)
      first["trace"]["poses"][0]["state"].should eq("idle")
      evaluator.state_time("base").should eq(0.5)
      expect_raises(ArgumentError) { editor.inspect_animator("rotor", 601) }
      editor.inspect_animator("rotor", 0)["frames"].should eq(0)
    end
  end
end
