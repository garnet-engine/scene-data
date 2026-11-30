require "spec"
require "./project"
require "./inspector_plugin"

it "presents inherited action links with source-local IDs so the inspector can resubmit them" do
  registry = GateProject.registry(File.read("#{__DIR__}/gate.json"))
  doc = Garnet::SceneData::Document.new(registry, File.read("#{__DIR__}/main.json"))
  property = Garnet::Editor::Property.new(doc, "west/button", "garnet.ui.actions", "on_click")
  value = property.value.not_nil!
  value["values"]["target"].as_s.should eq("gate")
  property.submit(value)
  doc.overridden?("west/button", "garnet.ui.actions", "on_click").should be_true
end

it "dispatches serialized click actions in the live UI and observes rebindings" do
  assets = __DIR__
  registry = GateProject.registry(File.read("#{assets}/gate.json"))
  doc = Garnet::SceneData::Document.new(registry, File.read("#{assets}/main.json"))
  scene = doc.preview
  world = Garnet::World.new
  world.adopt(scene.root)
  view = Garnet::UI::Root.new(scene.root)
  router = Garnet::UI::Router.new
  router.present(view.layout(480_f32, 200_f32))
  west, east = scene["west/gate"], scene["east/gate"]
  router.activate(scene["west/button"]).should be_true
  west[GateProject::GateState].activations.should eq(1)
  east[GateProject::GateState].activations.should eq(0)

  invalid = registry.action_link(Garnet::SceneData::UIActions::CLICK, GateProject::TOGGLE,
    GateProject::ToggleArguments.new(Garnet::SceneData::EntityReference(GateProject::Gate).new("button")))
  expect_raises(Garnet::SceneData::Error, "requires component") do
    doc.edit_live { |draft| draft.set_override("west", "button", "garnet.ui.actions", "on_click", invalid.to_value) }
  end
  router.activate(scene["west/button"]).should be_true
  west[GateProject::GateState].activations.should eq(2)
  east[GateProject::GateState].activations.should eq(0)

  doc.edit_live do |draft|
    draft.set_override("west", "button", "garnet.ui.actions", "on_click", JSON::Any.new(nil))
  end
  router.activate(scene["west/button"]).should be_true
  west[GateProject::GateState].activations.should eq(2)
  doc.undo.should be_true
  router.activate(scene["west/button"]).should be_true
  west[GateProject::GateState].activations.should eq(3)
  router.activate(scene["east/button"]).should be_true
  east[GateProject::GateState].activations.should eq(1)
ensure
  router.try &.close
  view.try &.close
end

it "routes a typed plugin inspector through the same asset edit and undo path as a stock control" do
  registry = GateProject.registry(File.read("#{__DIR__}/gate.json"))
  doc = Garnet::SceneData::Document.new(registry, File.read("#{__DIR__}/main.json"))
  world = Garnet::World.new
  world.adopt(doc.preview.root)
  gate = doc.preview["west/gate"]
  gate << GateProject::GateState.new(3)
  handle = gate.handle
  property = Garnet::Editor::Property.new(doc, "west/gate", "example.gate", "width",
    instance: "west", source_node: "gate")
  property.submit(JSON::Any.new(78.0))
  gate[GateProject::Gate].width.should eq(78.0)
  expect_raises(Garnet::SceneData::Error, "revision") { property.submit(JSON::Any.new(50.0)) }

  extensions = Garnet::Editor::Extensions.new
  GateInspectorPlugin.register(extensions)
  extensions.command("undo-width") { |document| document.undo }
  updated = Garnet::Editor::Property.new(doc, "west/gate", "example.gate", "width",
    instance: "west", source_node: "gate")
  panel = extensions.control(updated).not_nil!
  view = Garnet::UI::Root.new(panel)
  router = Garnet::UI::Router.new
  router.present(view.layout(100_f32, 100_f32))
  router.activate(panel).should be_true
  gate[GateProject::Gate].width.should eq(90.0)
  extensions.run("undo-width", doc)
  gate[GateProject::Gate].width.should eq(78.0)
  gate[GateProject::GateState].activations.should eq(3)
  world.resolve?(handle).should be(gate)
  doc.preview["east/gate"][GateProject::Gate].width.should eq(108.0)
ensure
  router.try &.close
  view.try &.close
end

it "loads scene assets from the asset database and indexes the scenes that place them" do
  registry, database = GateProject.open
  database.kind?("example.gate_scene").should eq("scene")
  database.entry("gate.json").guid.should eq("5d7c1b9e-2f0a-4c41-9d1e-6b3f8a2c4e10")
  database.dependents("example.gate_scene").should eq(["example.main"])
  database.dependencies("example.main").should eq([database.entry("example.gate_scene").guid])
  manifest = database.manifest
  manifest.ids("scene").sort.should eq(["example.gate_scene", "example.main"])
  manifest["example.main"]?.not_nil!.dependencies.should eq(["example.gate_scene"])

  doc = Garnet::SceneData::Document.new(registry, database.source("example.main").open(&.gets_to_end))
  doc.preview["east/gate"][GateProject::Gate].width.should eq(108.0)
  north = registry.instantiate("example.gate_scene", node: "north",
    overrides: [Garnet::SceneData::Override.new("gate", GateProject::GATE, GateProject::Gate.new(30.0))])
  north["north/gate"][GateProject::Gate].width.should eq(30.0)
end

it "restores gate activations from a runtime snapshot after a relaunch" do
  registry = GateProject.registry(File.read("#{__DIR__}/gate.json"))
  source = File.read("#{__DIR__}/main.json")
  first = registry.build(source)
  world = Garnet::World.new
  world.adopt(first.root)
  first["west/gate"] << GateProject::GateState.new(5)
  snapshot = registry.snapshot(world)

  relaunched = GateProject.registry(File.read("#{__DIR__}/gate.json")).build(source)
  relaunched["west/gate"][GateProject::GateState].activations.should eq(0)
  registry.restore(relaunched, snapshot).should be_empty
  relaunched["west/gate"][GateProject::GateState].activations.should eq(5)
  relaunched["east/gate"][GateProject::GateState].activations.should eq(0)
end
