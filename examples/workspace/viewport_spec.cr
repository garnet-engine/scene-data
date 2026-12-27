require "spec"
require "garnet-scene-data/editor/viewport"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "./workspace"
require "garnet-scene-data/standard_2d"

module ViewportFixture
  alias E = Garnet::Editor
  alias D = Garnet::SceneData
  alias S = Garnet::Scene::Components
  alias G = Garnet::Graphics
  alias M = Garnet::Math::Mat4
  alias V = Garnet::Math::Vec3

  struct Tuning < Garnet::Component
    getter strength : Float64

    def initialize(@strength)
    end
  end

  SOURCE = %({"version":1,"root":{"id":"root","children":[
    {"id":"parent","components":[{"type":"garnet.transform3d","version":1,"values":{"ry":90,"sx":2,"sy":2,"sz":2}}],
      "children":[{"id":"child","factory":"plane","components":[{"type":"garnet.transform3d","version":1,"values":{"x":1}}]}]},
    {"id":"front","factory":"plane","components":[{"type":"garnet.transform3d","version":1,"values":{"z":2}}]},
    {"id":"back","factory":"plane","components":[{"type":"garnet.transform3d","version":1,"values":{}}]},
    {"id":"outside","factory":"plane","components":[{"type":"garnet.transform3d","version":1,"values":{"z":10}}]}
  ]}})

  def self.document
    registry = D::Registry.new
    E::Transform.register(registry)
    registry.factory("plane") { |entity| entity << S::MeshDrawable3D.new(G::Mesh3D::PLANE) }
    doc = D::Document.new(registry, SOURCE)
    world = Garnet::World.new
    world.adopt(doc.preview.root)
    doc
  end

  def self.projection(camera = S::Camera3D.perspective(1_f32), width = 640_f32, height = 320_f32)
    G::ViewportProjection.new(Garnet::Math::Rect.new(0_f32, 0_f32, width, height), G::RenderTarget.new(width.to_i, height.to_i),
      camera.projection(width / height) * M.identity.translate(0_f32, 0_f32, -8_f32))
  end

  def self.draws(doc, candidates, settings = S::Camera3D.perspective(1_f32), width = 640_f32, height = 320_f32)
    camera = Garnet::Entity.new
    doc.preview.root.world.not_nil!.adopt(camera)
    camera << settings
    camera << S::Transform3D.new(M.identity.translate(0_f32, 0_f32, 8_f32))
    owners = candidates.to_h.invert
    draws = [] of Tuple(String, G::Draw3D)
    Garnet::Scene.new.extract_3d(doc.preview.root, camera, G::RenderTarget.new(width.to_i, height.to_i)) do |owner, draw|
      if id = owners[owner]?
        draws << {id, draw}
      end
    end
    draws
  end

  def self.font
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end
end

it "attaches a component, edits its typed field, and removes it with undo" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  editor.select_node("crate")
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  click = ->(id : String) do
    router.present(frame)
    matches = frame.find(test_id: id)
    matches.size.should eq(1)
    router.activate(matches.first).should be_true
    frame = editor.frame(1260_f32, 820_f32)
  end

  click.call("add-component")
  frame.find(test_id: "attach:workshop.mesh").should be_empty
  click.call("attach:workshop.visibility")
  crate = editor.document.preview["crate"]
  crate[ViewportFixture::S::Visibility].visible?.should be_true
  click.call("field:workshop.visibility:visible")
  click.call("set:workshop.visibility:visible")
  editor.document.preview["crate"].same?(crate).should be_true
  crate[ViewportFixture::S::Visibility].visible?.should be_false

  click.call("remove:workshop.visibility")
  editor.document.preview["crate"][ViewportFixture::S::Visibility]?.should be_nil
  click.call("undo")
  editor.document.preview["crate"][ViewportFixture::S::Visibility].visible?.should be_false

  editor.select_node("signal/lamp")
  inherited = editor.frame(1260_f32, 820_f32)
  # Components of a placed scene are added and removed as instance overrides.
  inherited.find(test_id: "add-component").size.should eq(1)
  inherited.find(test_id: "remove:workshop.mesh").size.should eq(1)
  inherited.find(test_id: "field:workshop.mesh:r").size.should eq(1)
ensure
  router.try &.close
  editor.try &.close
end

it "extends the hierarchy selection with the modifiers a row click carries" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  router = Garnet::UI::Router.new
  click = ->(id : String, modifiers : Garnet::Input::Modifiers) do
    frame = editor.frame(1260_f32, 820_f32)
    router.present(frame)
    router.modifiers = modifiers
    router.activate(frame.find(test_id: "node:#{id}").first).should be_true
    router.modifiers = Garnet::Input::Modifiers::None
    # Several selected nodes show the shared (batch) fields.
    !editor.frame(1260_f32, 820_f32).find(test_id: "field:batch:garnet.transform3d:x").empty?
  end
  click.call("rotor", Garnet::Input::Modifiers::None).should be_false
  click.call("crate", Garnet::UI.primary_modifier).should be_true
  click.call("crate", Garnet::UI.primary_modifier).should be_false
  click.call("crate", Garnet::Input::Modifiers::Shift).should be_true
  click.call("crate", Garnet::Input::Modifiers::None).should be_false
ensure
  router.try &.close
  editor.try &.close
end

it "applies a shared component field to several entities in one undoable edit" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  editor.select_nodes(%w(rotor crate))
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  router.present(frame)
  edit = frame.find(test_id: "field:batch:garnet.transform3d:x").first
  edit[Garnet::UI::Editable].field.buffer.replace_all("2")
  router.activate(frame.find(test_id: "batch:garnet.transform3d:x").first).should be_true
  doc = editor.document
  %w(rotor crate).each do |id|
    doc.configuration(id, Garnet::Editor::Transform::BINDING).position.x.should eq(2_f32)
  end
  doc.undo.should be_true
  doc.configuration("rotor", Garnet::Editor::Transform::BINDING).position.x.should eq(-0.45_f32)
  doc.configuration("crate", Garnet::Editor::Transform::BINDING).position.x.should eq(1.75_f32)
  doc.undo.should be_false
ensure
  router.try &.close
  editor.try &.close
end

it "opens a project-supplied tool as a real dock tab" do
  extensions = Garnet::Editor::Extensions.new
  extensions.dock_panel(:review, "Review") do |document|
    font = ViewportFixture.font
    Garnet::UI::Widgets.label(Garnet::UI::Label.new("Review #{document.nodes.first.id}", font, 13_f32))
  end
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json", extensions: extensions)
  editor.docks.select(:review).should be_true
  frame = editor.frame(1260_f32, 820_f32)
  frame.accessibility.any? { |node| node.role.tab? && node.label == "Review" }.should be_true
ensure
  editor.try &.close
end

it "keeps ancestors visible when filtering the scene hierarchy" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  frame = editor.frame(1260_f32, 820_f32)
  search = frame.find(role: :text_field, label: "Search scene").first[Garnet::UI::Editable].field
  search.buffer.replace_all("Rotor index")
  frame = editor.frame(1260_f32, 820_f32)
  %w(workshop assembly rotor rotor-index).each { |id| frame.find(test_id: "node:#{id}").size.should eq(1) }
  frame.find(test_id: "node:crate").should be_empty
ensure
  editor.try &.close
end

it "places transform axes in one row and commits a field with Return" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  entries = %w(x y z).map { |axis| frame.accessibility.find!(&.test_id.==("field:garnet.transform3d:#{axis}")) }
  entries.map(&.bounds.y).uniq.size.should eq(1)
  field = entries.first.entity
  field[Garnet::UI::Editable].field.buffer.replace_all("2.5")
  router.present(frame)
  router.activate(field).should be_true
  document = editor.document
  document.configuration("rotor", Garnet::Editor::Transform::BINDING).position.x.should eq(2.5_f32)
  document.undo.should be_true
  document.configuration("rotor", Garnet::Editor::Transform::BINDING).position.x.should eq(-0.45_f32)
ensure
  router.try &.close
  editor.try &.close
end

it "keeps project actions separate from the active viewport tools" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  project = frame.accessibility.find! { |node| node.role.toolbar? && node.label == "Project commands" }
  scene = frame.accessibility.find! { |node| node.role.toolbar? && node.label == "Scene tools" }
  save = frame.accessibility.find!(&.test_id.==("save"))
  move = frame.accessibility.find!(&.test_id.==("tool:move"))
  preview = frame.accessibility.find!(&.test_id.==("play"))
  project.bounds.y.should be < scene.bounds.y
  save.bounds.y.should be < scene.bounds.y
  move.bounds.y.should be >= scene.bounds.y
  preview.bounds.y.should be >= scene.bounds.y
  router.present(frame)
  router.activate(frame.find(test_id: "scene-projection").first).should be_true
  frame = editor.frame(1260_f32, 820_f32)
  router.present(frame)
  router.activate(frame.find(role: :menu_item, label: "Front Orthographic").first).should be_true
  editor.viewport.planar?.should be_true
  frame = editor.frame(1260_f32, 820_f32)
  router.present(frame)
  router.activate(frame.find(test_id: "play").first).should be_true
  frame = editor.frame(1260_f32, 820_f32)
  frame.find(test_id: "tool:move").should be_empty
  menu = frame.find(test_id: "preview-aspect").first
  router.present(frame)
  router.activate(menu).should be_true
  frame = editor.frame(1260_f32, 820_f32)
  router.present(frame)
  router.activate(frame.find(role: :menu_item, label: "Portrait").first).should be_true
  editor.viewport.game_resolution.should eq({360, 640})
ensure
  router.try &.close
  editor.try &.close
end

it "collapses each workspace edge from its own header and restores the viewport size" do
  layout_path = File.join(Dir.tempdir, "garnet-workshop-layout-#{Random::Secure.hex(8)}.json")
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json", layout_path)
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  project_bar = frame.accessibility.find! { |node| node.role.toolbar? && node.label == "Project commands" }.bounds
  before = editor.viewport.scene_bounds.not_nil!
  collapse_positions = {} of Symbol => Tuple(Float32, Float32)
  sides = {:hierarchy => "Hierarchy", :inspector => "Inspector", :project => "Project"}
  sides.each do |id, title|
    router.present(frame)
    toggle = frame.accessibility.find! { |node| node.role.button? && node.label == "Collapse #{title}" }.bounds
    # Toggle lives in the app view header bar below the top project bar
    toggle.y.should be >= project_bar.y + project_bar.height - 1_f32
    collapse_positions[id] = {toggle.x, toggle.y}
    router.move(toggle.x + toggle.width / 2, toggle.y + toggle.height / 2)
    router.down
    router.up
    editor.docks.collapsed?(id).should be_true
    frame = editor.frame(1260_f32, 820_f32)
  end
  enlarged = editor.viewport.scene_bounds.not_nil!
  enlarged.x.should be <= 1_f32
  enlarged.width.should be >= 1258_f32
  enlarged.height.should be > before.height
  editor.close
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json", layout_path)
  frame = editor.frame(1260_f32, 820_f32)
  sides.each do |id, title|
    router.present(frame)
    toggle = frame.accessibility.find! { |node| node.role.button? && node.label == "Expand #{title}" }.bounds
    # Left/right sidebar restore buttons stay pinned at the same top-edge coordinates
    if id == :hierarchy || id == :inspector
      (toggle.x - collapse_positions[id][0]).abs.should be <= 1_f32
      (toggle.y - collapse_positions[id][1]).abs.should be <= 1_f32
    end
    router.move(toggle.x + toggle.width / 2, toggle.y + toggle.height / 2)
    router.down
    router.up
    editor.docks.collapsed?(id).should be_false
    frame = editor.frame(1260_f32, 820_f32)
  end
  editor.viewport.scene_bounds.should eq(before)
ensure
  router.try &.close
  editor.try &.close
  File.delete?(layout_path) if layout_path
end

it "switches between Scenes and dedicated Code workspace mode from the top bar" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  editor.mode.should eq("scenes")
  frame.find(test_id: "mode:scenes").size.should eq(1)
  frame.find(test_id: "mode:code").size.should eq(1)
  frame.find(role: :tab, label: "Hierarchy").size.should eq(1)
  frame.find(role: :tab, label: "Inspector").size.should eq(1)
  frame.find(test_id: "file-nav-filter").should be_empty

  # Switch to Code mode via the top-bar switcher
  router.present(frame)
  router.activate(frame.find(test_id: "mode:code").first).should be_true
  editor.mode.should eq("code")

  # Dedicated Code UI: FileNavigator + CodePane only (no Inspector, no bottom Palette, no Scene dock)
  frame = editor.frame(1260_f32, 820_f32)
  frame.find(test_id: "file-nav-filter").size.should eq(1)
  frame.find(test_id: "code-editor-surface").size.should eq(1)
  frame.find(role: :tab, label: "Inspector").should be_empty
  frame.find(role: :tab, label: "Palette").should be_empty
  frame.find(test_id: "toggle:inspector").should be_empty
  frame.find(test_id: "toggle:files").size.should eq(1)

  # Collapsing Files from its app-view header expands CodePane to full window width,
  # leaving the expand button pinned in the exact same top-left header position.
  project_bar = frame.accessibility.find! { |node| node.role.toolbar? && node.label == "Project commands" }.bounds
  collapse_files = frame.accessibility.find! { |node| node.role.button? && node.label == "Collapse Files" }.bounds
  collapse_files.y.should be >= project_bar.y + project_bar.height - 1_f32
  router.present(frame)
  router.activate(frame.find(test_id: "toggle:files").first).should be_true
  frame = editor.frame(1260_f32, 820_f32)
  frame.find(test_id: "file-nav-filter").should be_empty
  frame.box(editor.code_pane.entity).width.should be >= 1258_f32
  expand_files = frame.accessibility.find! { |node| node.role.button? && node.label == "Expand Files" }.bounds
  (expand_files.x - collapse_files.x).abs.should be <= 1_f32
  (expand_files.y - collapse_files.y).abs.should be <= 1_f32

  # Expanding Files restores the file navigator
  router.present(frame)
  router.activate(frame.find(test_id: "toggle:files").first).should be_true
  frame = editor.frame(1260_f32, 820_f32)
  frame.find(test_id: "file-nav-filter").size.should eq(1)

  # Switch back to Scenes mode
  router.present(frame)
  router.activate(frame.find(test_id: "mode:scenes").first).should be_true
  editor.mode.should eq("scenes")
  frame = editor.frame(1260_f32, 820_f32)
  frame.find(role: :tab, label: "Hierarchy").size.should eq(1)
  frame.find(role: :tab, label: "Inspector").size.should eq(1)
  frame.find(test_id: "file-nav-filter").should be_empty
ensure
  router.try &.close
  editor.try &.close
end

it "fits a device preview and maps its letterboxed pointer coordinates" do
  view = Garnet::Editor::WorkshopViewport::GameView.fit(800_f32, 600_f32, {320, 180})
  view.rect.width.should eq(800_f32)
  view.rect.height.should eq(450_f32)
  view.rect.y.should eq(75_f32)
  view.pointer(400_f32, 300_f32).should eq({160_f32, 90_f32})
  view.pointer(400_f32, 25_f32).should be_nil
end

it "presents a 2D game preview without requiring a 3D camera entity" do
  source = %({"version":1,"root":{"id":"level"}})
  editor = Garnet::Editor::Workspace.new(source, ViewportFixture.font, "workshop-unused.json")
  editor.play
  presentation = editor.prepare_frame(1260_f32, 820_f32)
  presentation.game_view.should_not be_nil
  presentation.game.not_nil!["level"].should_not be_nil
ensure
  editor.try &.close
end

it "binds multiple typed action arguments from an inspector form" do
  font = ViewportFixture.font
  registry = WorkshopProject.registry(font)
  # Register an action with two required arguments to exercise the generic form.
  schema = Garnet::SceneData::Schema.new("workshop.annotate", 1, [
    Garnet::SceneData::Field.new("weight", :number, minimum: 0.0),
    Garnet::SceneData::Field.new("label", :text),
  ])
  binding = Garnet::SceneData::Binding(Tuple(Float64, String)).new(schema,
    read: ->(props : Garnet::SceneData::Properties) { {props.number("weight"), props.text("label")} },
    write: ->(args : Tuple(Float64, String)) { {"weight" => JSON::Any.new(args[0]), "label" => JSON::Any.new(args[1])} })
  registry.action(Garnet::SceneData::UIActions::CLICK, binding) { |_event, _args| }
  source = %({"version":1,"root":{"id":"button","components":[{"type":"garnet.ui.actions","version":1,"values":{}}]}})
  editor = Garnet::Editor::Workspace.new(source, font, "workshop-unused.json", registry: registry, selected: "button")
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  router.present(frame)
  router.activate(frame.find(test_id: "configure-action:on_click:workshop.annotate").first).should be_true
  frame = editor.frame(1260_f32, 820_f32)
  router.present(frame)
  weight = frame.find(test_id: "field:action:on_click:workshop.annotate:weight").first
  text = frame.find(test_id: "field:action:on_click:workshop.annotate:label").first
  weight[Garnet::UI::Editable].field.buffer.replace_all("3.5")
  text[Garnet::UI::Editable].field.buffer.replace_all("Review")
  router.activate(frame.find(test_id: "bind-action:on_click:workshop.annotate").first).should be_true
  link = editor.document.property?("button", "garnet.ui.actions", "on_click").not_nil!
  link["values"]["weight"].as_f.should eq(3.5)
  link["values"]["label"].as_s.should eq("Review")
ensure
  router.try &.close
  editor.try &.close
end

it "configures and edits a registered project component that requires a fresh scene" do
  font = ViewportFixture.font
  registry = WorkshopProject.registry(font)
  schema = Garnet::SceneData::Schema.new("project.tuning", 1, [
    Garnet::SceneData::Field.new("strength", :number, minimum: 1.0),
  ])
  registry.register(schema, ViewportFixture::Tuning) do |properties|
    ViewportFixture::Tuning.new(properties.number("strength"))
  end
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, "workshop-unused.json", registry: registry)
  editor.select_node("crate")
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  click = ->(id : String) do
    router.present(frame)
    router.activate(frame.find(test_id: id).first).should be_true
    frame = editor.frame(1260_f32, 820_f32)
  end

  click.call("add-component")
  click.call("attach:project.tuning")
  frame.find(test_id: "field:new:project.tuning:strength").first[Garnet::UI::Editable].field.buffer.replace_all("0")
  click.call("confirm:project.tuning")
  editor.document.revision.should eq(0_u64)
  frame.find(test_id: "field:new:project.tuning:strength").first[Garnet::UI::Editable].field.buffer.replace_all("3.5")
  click.call("confirm:project.tuning")
  crate = editor.document.preview["crate"]
  crate[ViewportFixture::Tuning].strength.should eq(3.5)

  frame.find(test_id: "field:project.tuning:strength").first[Garnet::UI::Editable].field.buffer.replace_all("6")
  click.call("set:project.tuning:strength")
  crate.dead?.should be_true
  editor.document.preview["crate"][ViewportFixture::Tuning].strength.should eq(6.0)
  registry.build(editor.document.to_json)["crate"][ViewportFixture::Tuning].strength.should eq(6.0)
ensure
  router.try &.close
  editor.try &.close
end

it "routes a click on the Game HUD across presented frames" do
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, "workshop-unused.json")
  router = Garnet::UI::Router.new
  layout = -> { editor.frame(1260_f32, 820_f32, {2_f32, 2_f32}, 16.milliseconds) }
  frame = layout.call
  router.present(frame)
  play = frame.accessibility.find!(&.test_id.==("play")).bounds
  router.move(play.x + play.width / 2, play.y + play.height / 2)
  router.down
  router.present(layout.call)
  router.up
  router.present(layout.call)
  game = editor.viewport.game.not_nil!
  rotor = game["rotor"]
  original = rotor[ViewportFixture::S::Transform3D].matrix
  bounds = editor.viewport.game_panel[Garnet::UI::Bounds].rect.not_nil!
  router.move(bounds.x + 58_f32, bounds.y + 28_f32)
  router.down
  router.present(layout.call)
  router.up
  router.present(layout.call)
  rotor[ViewportFixture::S::Transform3D].matrix.should_not eq(original)
  editor.document.preview["rotor"][ViewportFixture::S::Transform3D].matrix.should eq(original)
ensure
  router.try &.close
  editor.try &.close
end

it "routes scene picks against the presented geometry while a resized frame is prepared" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  editor.set_tool(:select)
  editor.select_node(nil)
  rotor = editor.document.preview["rotor"]
  mesh = rotor[ViewportFixture::S::MeshDrawable3D].mesh
  rotor.delete(ViewportFixture::S::MeshDrawable3D)
  rotor << ViewportFixture::S::Drawables3D.new([ViewportFixture::G::Draw3D.new(mesh)])
  router = Garnet::UI::Router.new
  presented = editor.prepare_frame(1260_f32, 820_f32, {2_f32, 2_f32})
  editor.viewport.present(presented)
  router.present(presented.frame)
  camera = editor.viewport.projection.not_nil!
  world = Garnet::Scene.new.world_transform_3d(rotor)
  x, y = camera.project(ViewportFixture::V.new(world[0, 3], world[1, 3], world[2, 3])).not_nil!
  bounds = editor.viewport.scene_bounds.not_nil!

  rotor << ViewportFixture::S::Visibility.new(false)
  resized = editor.prepare_frame(1010_f32, 710_f32)
  editor.viewport.projection.should be(camera)
  router.move(bounds.x + x, bounds.y + y)
  router.down
  router.up
  editor.selection.should eq("rotor")
  editor.viewport.present(resized)
  router.present(resized.frame)
  editor.viewport.projection.not_nil!.target.width.should_not eq(camera.target.width)
  resized.scene.not_nil!.draws.any? { |(id, _)| id == "rotor" }.should be_false
ensure
  router.try &.close
  editor.try &.close
end

it "shows a disclosure icon for branches and toggles their children without changing selection" do
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, "workshop-unused.json")
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  router.present(frame)

  frame.find(test_id: "disclosure:floor").should be_empty
  frame.find(test_id: "disclosure:assembly").size.should eq(1)
  expanded = frame.accessibility.find!(&.test_id.==("disclosure:assembly"))
  expanded.label.should eq("Collapse Pump assembly")
  down_icon = expanded.entity[Garnet::UI::Icon].path
  assembly = frame.accessibility.find!(&.test_id.==("node:assembly"))
  floor = frame.accessibility.find!(&.test_id.==("node:floor"))
  assembly.bounds.x.should eq(floor.bounds.x)

  bounds = expanded.bounds
  router.move(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2)
  router.down
  router.up
  frame = editor.frame(1260_f32, 820_f32)
  router.present(frame)
  frame.find(test_id: "node:rotor").should be_empty
  editor.selection.should eq("rotor")
  collapsed = frame.accessibility.find!(&.test_id.==("disclosure:assembly"))
  collapsed.label.should eq("Expand Pump assembly")
  collapsed.entity[Garnet::UI::Icon].path.same?(down_icon).should be_false

  router.down
  router.up
  editor.frame(1260_f32, 820_f32).find(test_id: "node:rotor").size.should eq(1)
ensure
  router.try &.close
  editor.try &.close
end

it "tracks structural commands and retains earlier property undo with a rebuilt preview" do
  doc = ViewportFixture.document
  doc.edit_live { |draft| draft.set("front", "garnet.transform3d", "x", JSON::Any.new(3.0)) }
  doc.edit(record_undo: true) do |draft|
    draft.duplicate("parent", "copy")
    draft.reorder("copy", -1)
  end
  doc.nodes.any? { |node| node.id == "copy-child" && node.parent == "copy" }.should be_true
  doc.undo.should be_true
  doc.nodes.none? { |node| node.id == "copy" }.should be_true
  doc.undo.should be_true
  doc.property?("front", "garnet.transform3d", "x").not_nil!.as_f.should eq(0.0)
  doc.redo.should be_true
  doc.redo.should be_true
  doc.nodes.any?(&.id.==("copy")).should be_true
end

describe Garnet::Editor::ViewportProjection do
  it "picks a transformed model draw ahead of an overlapping mesh and respects hidden parents" do
    doc = ViewportFixture.document
    front = doc.preview["front"]
    front.delete(ViewportFixture::S::MeshDrawable3D)
    matrix = ViewportFixture::M.identity.translate(0.5_f32, 0_f32, 1_f32).scale(2_f32, 1_f32, 3_f32)
    draw = ViewportFixture::G::Draw3D.new(ViewportFixture::G::Mesh3D::PLANE, matrix)
    front << ViewportFixture::S::Drawables3D.new([draw])
    view = ViewportFixture.projection
    point = view.project(ViewportFixture::V.new(0.6_f32, -0.3_f32, 3_f32)).not_nil!
    candidates = %w(front back).map { |id| {id, doc.preview[id]} }
    view.pick(ViewportFixture.draws(doc, candidates), *point).should eq("front")
    outside_model = view.project(ViewportFixture::V.new(0.25_f32, -0.3_f32, 3_f32)).not_nil!
    view.pick(ViewportFixture.draws(doc, candidates), *outside_model).should eq("back")
    front << ViewportFixture::S::Visibility.new(false)
    view.pick(ViewportFixture.draws(doc, candidates), *point).should eq("back")
    doc.preview.root << ViewportFixture::S::Visibility.new(false)
    view.pick(ViewportFixture.draws(doc, candidates), *point).should be_nil
  end

  it "picks the nearest visible geometry at different viewport dimensions and projections" do
    doc = ViewportFixture.document
    candidates = %w(back front outside).map { |id| {id, doc.preview[id]} }
    cameras = [ViewportFixture::S::Camera3D.perspective(1_f32), ViewportFixture::S::Camera3D.orthographic(8_f32)]
    cameras.each do |camera|
      [{640_f32, 320_f32}, {319_f32, 511_f32}].each do |(width, height)|
        viewport = ViewportFixture.projection(camera, width, height)
        x, y = viewport.project(ViewportFixture::V.new(0.3_f32, -0.3_f32, 2_f32)).not_nil!
        draws = ViewportFixture.draws(doc, candidates, camera, width, height)
        viewport.pick(draws, x, y).should eq("front")
        viewport.pick(draws, -1_f32, y).should be_nil
      end
    end
    viewport = ViewportFixture.projection
    x, y = viewport.project(ViewportFixture::V.new(0.3_f32, -0.3_f32, 2_f32)).not_nil!
    doc.preview["front"] << ViewportFixture::S::Visibility.new(false)
    viewport.pick(ViewportFixture.draws(doc, candidates), x, y).should eq("back")
  end
end

describe Garnet::Editor::TransformGesture do
  it "converts a world drag to parent-local axes and records one undo on release" do
    doc = ViewportFixture.document
    entity = doc.preview["child"]
    handle = entity.handle
    viewport = ViewportFixture.projection
    world = Garnet::Scene.new.world_transform_3d(entity)
    pivot = ViewportFixture::V.new(world[0, 3], world[1, 3], world[2, 3])
    origin = viewport.project(pivot).not_nil!
    finish = viewport.project(pivot + ViewportFixture::V.new(2_f32, 0_f32, 0_f32)).not_nil!
    gesture = Garnet::Editor::TransformGesture.new(doc, "child", viewport, origin)
    gesture.move(finish)
    doc.revision.should eq(0_u64)
    entity[ViewportFixture::S::Transform3D].matrix[2, 3].should be_close(1_f32, 0.001)
    gesture.commit
    doc.revision.should eq(1_u64)
    doc.preview["child"].handle.should eq(handle)
    doc.property?("child", "garnet.transform3d", "z").not_nil!.as_f.should be_close(1.0, 0.001)
    doc.undo.should be_true
    entity[ViewportFixture::S::Transform3D].matrix[2, 3].should eq(0_f32)
    doc.undo.should be_false
  end

  it "restores the frame on cancel and leaves authored history empty" do
    doc = ViewportFixture.document
    viewport = ViewportFixture.projection
    begin_at = viewport.project(ViewportFixture::V.new(0_f32, 0_f32, 2_f32)).not_nil!
    gesture = Garnet::Editor::TransformGesture.new(doc, "front", viewport, begin_at)
    gesture.move({begin_at[0] + 30, begin_at[1]})
    gesture.cancel
    doc.preview["front"][ViewportFixture::S::Transform3D].matrix[0, 3].should eq(0_f32)
    doc.undo.should be_false
  end
end

describe "transform gizmo settings" do
  it "snaps a free move to the move step" do
    doc = ViewportFixture.document
    viewport = ViewportFixture.projection
    pivot = ViewportFixture::V.new(0_f32, 0_f32, 2_f32)
    start = viewport.project(pivot).not_nil!
    finish = viewport.project(pivot + ViewportFixture::V.new(1.3_f32, 0_f32, 0_f32)).not_nil!
    snap = Garnet::Editor::SnapSettings.new(enabled: true, move_step: 1_f32)
    gesture = Garnet::Editor::TransformGesture.new(doc, "front", viewport, start, snap: snap)
    gesture.move(finish)
    gesture.value.position.x.should be_close(1_f32, 0.0001)
    gesture.value.position.z.should be_close(2_f32, 0.0001)
  end

  it "moves along the node's own axis in local space" do
    doc = ViewportFixture.document
    viewport = ViewportFixture.projection
    origin = ViewportFixture::V.new
    # "parent" turns 90° about Y, so its own Z axis points along world +X.
    local_z = ViewportFixture::V.new(1_f32, 0_f32, 0_f32)
    start = viewport.project(origin + local_z * 0.5_f32).not_nil!
    finish = viewport.project(origin + local_z * 2.5_f32).not_nil!
    gesture = Garnet::Editor::TransformGesture.new(doc, "parent", viewport, start, axis: 2, space: :local)
    gesture.move(finish)
    gesture.value.position.x.should be_close(2_f32, 0.01)
    gesture.value.position.z.should be_close(0_f32, 0.01)
    gesture.cancel
    # In world space the same handle drags along world Z, which faces the camera.
    world = Garnet::Editor::TransformGesture.new(doc, "parent", viewport, start, axis: 2)
    world.move(finish)
    world.value.position.x.should be_close(0_f32, 0.01)
  end

  it "snaps rotation to the angle step" do
    doc = ViewportFixture.document
    viewport = ViewportFixture.projection
    center = viewport.project(ViewportFixture::V.new(0_f32, 0_f32, 2_f32)).not_nil!
    snap = Garnet::Editor::SnapSettings.new(enabled: true, angle_step: 15_f32)
    gesture = Garnet::Editor::TransformGesture.new(doc, "front", viewport, {center[0] + 60_f32, center[1]},
      tool: :rotate, axis: 2, snap: snap)
    gesture.move({center[0] + 42_f32, center[1] - 42_f32})
    degrees = gesture.value.rotation.z
    degrees.abs.should be_close(45_f32, 0.01)
    gesture.value.position.z.should be_close(2_f32, 0.0001)
  end

  it "rotates and scales about the bounds center when the pivot is the center" do
    doc = ViewportFixture.document
    viewport = ViewportFixture.projection
    center = ViewportFixture::V.new
    snap = Garnet::Editor::SnapSettings.new(enabled: true, angle_step: 90_f32)
    screen = viewport.project(center).not_nil!
    gesture = Garnet::Editor::TransformGesture.new(doc, "front", viewport, {screen[0] + 80_f32, screen[1]},
      tool: :rotate, axis: 1, center: center, snap: snap)
    gesture.move({screen[0], screen[1] - 80_f32})
    turned = gesture.value
    turned.rotation.y.abs.should be_close(90_f32, 0.01)
    sine = ::Math.sin(turned.rotation.y * Garnet::Editor::Transform::DEGREES).to_f32
    turned.position.x.should be_close(2_f32 * sine, 0.01)
    turned.position.z.should be_close(0_f32, 0.01)
    gesture.cancel

    scaling = Garnet::Editor::TransformGesture.new(doc, "front", viewport, screen, tool: :scale, center: center)
    scaling.move({screen[0] + 60_f32, screen[1]})
    factor = scaling.value.scale.x
    factor.should be > 1
    scaling.value.position.z.should be_close(2_f32 * factor, 0.01)
    scaling.cancel
  end
end

describe Garnet::Editor::FieldDrag do
  it "previews a dragged field and commits it as one undoable edit, clamped to its range" do
    doc = ViewportFixture.document
    drag = Garnet::Editor::FieldDrag.new(doc, "front", "garnet.transform3d", "sy") { |point| point[0].to_f64 }
    drag.move({3_f32, 0_f32})
    doc.preview["front"][ViewportFixture::S::Transform3D].scale.y.should be_close(3_f32, 0.001)
    drag.move({5000_f32, 0_f32})
    drag.commit
    doc.property?("front", "garnet.transform3d", "sy").should eq(JSON::Any.new(1000.0))
    doc.undo.should be_true
    doc.property?("front", "garnet.transform3d", "sy").should eq(JSON::Any.new(1.0))
    doc.undo.should be_false
  end

  it "leaves the document untouched when cancelled" do
    doc = ViewportFixture.document
    drag = Garnet::Editor::FieldDrag.new(doc, "front", "garnet.transform3d", "sx") { |point| point[0].to_f64 }
    drag.move({4_f32, 0_f32})
    drag.cancel
    doc.property?("front", "garnet.transform3d", "sx").should eq(JSON::Any.new(1.0))
    doc.undo.should be_false
  end
end

it "saves snap, space and pivot settings with the layout" do
  path = File.join(Dir.tempdir, "garnet-layout-#{Random::Secure.hex(6)}.json")
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json", path)
  editor.update_snap do |snap|
    snap.move_step = 0.5_f32
    snap.angle_step = 45_f32
    snap.vertex = true
    snap.enabled = true
  end
  editor.run_command("scene.space.toggle").should be_true
  editor.run_command("scene.pivot.toggle").should be_true
  editor.close
  saved = JSON.parse(File.read(path))
  saved["snap"]["move_step"].should eq(0.5)
  saved["space"].should eq("local")

  restored = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json", path)
  settings = restored.viewport.snap_settings
  settings.move_step.should eq(0.5_f32)
  settings.angle_step.should eq(45_f32)
  settings.vertex?.should be_true
  settings.enabled?.should be_true
  restored.viewport.space.local?.should be_true
  restored.viewport.pivot.center?.should be_true
  restored.close

  # A layout saved before snap settings holds only the docks.
  File.write(path, saved["docks"].to_json)
  older = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json", path)
  older.viewport.snap_settings.enabled?.should be_false
  older.log_buffer.entries.map(&.message).none?(&.includes?("default dock layout")).should be_true
  older.close
ensure
  path.try { |file| File.delete?(file) }
end

it "toggles snapping and adjusts the active tool's step from commands" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  editor.run_command("scene.snap.toggle").should be_true
  editor.viewport.snap?.should be_true
  editor.run_command("scene.snap.coarser")
  editor.viewport.snap_settings.move_step.should eq(0.5_f32)
  editor.set_tool(:rotate)
  editor.run_command("scene.snap.finer")
  editor.viewport.snap_settings.angle_step.should eq(7.5_f32)
  editor.run_command("scene.snap.surface")
  editor.viewport.snap_settings.surface?.should be_true
  expect_raises(ArgumentError) { Garnet::Editor::SnapSettings.new(move_step: 0_f32) }
ensure
  editor.try &.close
end

it "edits enum and color fields of an annotated component through the generic inspector" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  editor.select_node("crate")
  router = Garnet::UI::Router.new
  frame = editor.frame(1260_f32, 820_f32)
  click = ->(id : String) do
    router.present(frame)
    matches = frame.find(test_id: id)
    matches.size.should eq(1)
    router.activate(matches.first).should be_true
    frame = editor.frame(1260_f32, 820_f32)
  end
  crate = editor.document.preview["crate"]
  crate[ViewportFixture::S::MeshDrawable3D].material.physical.not_nil!.roughness.should eq(0.75_f32)
  click.call("field:workshop.mesh:finish:gloss")
  click.call("set:workshop.mesh:finish")
  editor.document.preview["crate"].should be(crate)
  crate[ViewportFixture::S::MeshDrawable3D].material.physical.not_nil!.roughness.should eq(0.2_f32)
  editor.document.property?("crate", "workshop.mesh", "finish").should eq(JSON::Any.new("gloss"))

  emission = frame.find(test_id: "field:workshop.mesh:emission:1")
  emission.size.should eq(1)
  editor.document.apply(Garnet::SceneData::Operation.set("crate", "workshop.mesh", "emission", JSON.parse("[0.5,0.25,0,1]")))
  crate[ViewportFixture::S::MeshDrawable3D].material.physical.not_nil!.emission.green.should eq(0.25_f32)
  editor.document.undo.should be_true
  crate[ViewportFixture::S::MeshDrawable3D].material.physical.not_nil!.emission.should eq(Garnet::Color::BLACK)
ensure
  router.try &.close
  editor.try &.close
end

it "registers workshop scenes from the asset database" do
  registry, database = WorkshopProject.open(ViewportFixture.font)
  database.kind?(WorkshopProject::BEACON_ID).should eq("scene")
  database.dependents(WorkshopProject::BEACON_ID).should eq(["workshop.main"])
  registry.asset_ids("mesh").should eq(%w(Block Cylinder))
  beacon = registry.instantiate(WorkshopProject::BEACON_ID, node: "spare")
  beacon["spare/lamp"][ViewportFixture::S::MeshDrawable3D]?.should_not be_nil
end

module View2DFixture
  SOURCE = %({"version":1,"root":{"id":"stage","children":[
    {"id":"board","components":[
      {"type":"garnet.transform2d","version":1,"values":{}},
      {"type":"garnet.sprite2d","version":1,"values":{"width":16,"height":22,"anchor_x":0,"anchor_y":0}}],
     "children":[{"id":"light","components":[
      {"type":"garnet.transform2d","version":1,"values":{"x":8.5,"y":11.5}},
      {"type":"garnet.sprite2d","version":1,"values":{"width":0.7,"height":0.7}}]}]},
    {"id":"camera","components":[{"type":"garnet.camera2d","version":1,"values":{"fit_x":-1,"fit_y":-1,"fit_width":18,"fit_height":24}}]}
  ]}})

  def self.registry : Garnet::SceneData::Registry
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard2D.register(registry)
    registry
  end

  def self.editor : WorkshopEditor
    WorkshopEditor.new(SOURCE, ViewportFixture.font, "workshop-unused.json", registry: registry)
  end

  def self.x(editor, id) : Float64
    editor.document.property?(id, "garnet.transform2d", "x").try(&.as_f) || 0.0
  end
end

private def present_2d(editor, router)
  presented = editor.prepare_frame(1260_f32, 820_f32)
  editor.viewport.present(presented)
  router.present(presented.frame)
  presented
end

private def screen_2d(editor, x : Float32, y : Float32) : Tuple(Float32, Float32)
  camera = editor.viewport.projection || fail "No scene projection"
  bounds = editor.viewport.scene_bounds || fail "No scene bounds"
  point = camera.project(ViewportFixture::V.new(x, y, 0_f32)) || fail "Point off screen"
  {bounds.x + point[0], bounds.y + point[1]}
end

describe "the 2D scene view" do
  it "opens a 2D scene in the 2D view and remembers a switch to 3D" do
    editor = View2DFixture.editor
    Garnet::Editor::Workspace.two_d_scene?(editor.document).should be_true
    editor.viewport.view2d?.should be_true
    router = Garnet::UI::Router.new
    present_2d(editor, router).frame.find(label: "2D View").size.should be >= 1
    editor.run_command("scene.toggle_grid")
    present_2d(editor, router)
    WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json").tap do |workshop|
      workshop.viewport.view2d?.should be_false
      workshop.close
    end
  ensure
    router.try &.close
    editor.try &.close
  end

  it "pans the camera on right- and middle-drags routed as UI events, with no context menu" do
    editor = View2DFixture.editor
    editor.viewport.set_camera_2d(8_f32, 11_f32, 20_f32)
    router = Garnet::UI::Router.new
    present_2d(editor, router)
    x, y = screen_2d(editor, 8.5_f32, 11.5_f32)
    {Garnet::Input::MouseButton::Right, Garnet::Input::MouseButton::Middle}.each do |button|
      before = editor.viewport.center2d
      router.move(x, y)
      router.down(button: button)
      editor.viewport.camera_dragging?.should be_true
      router.move(x + 40_f32, y)
      router.up(button: button)
      editor.viewport.camera_dragging?.should be_false
      center = editor.viewport.center2d
      # Dragging right moves the view's center left by 40 px at 20 px per unit.
      center[0].should be_close(before[0] - 2_f32, 0.01)
      center[1].should be_close(before[1], 0.01)
      present_2d(editor, router)
    end
    editor.document.can_undo?.should be_false

    # Losing focus mid-drag ends it.
    router.move(x, y)
    router.down(button: :right)
    router.blur
    editor.viewport.camera_dragging?.should be_false
  ensure
    router.try &.close
    editor.try &.close
  end

  it "picks the topmost node and drags it with the move tool as one undoable edit" do
    editor = View2DFixture.editor
    editor.viewport.set_camera_2d(8_f32, 11_f32, 20_f32)
    editor.set_tool(:move)
    router = Garnet::UI::Router.new
    present_2d(editor, router)
    x, y = screen_2d(editor, 8.5_f32, 11.5_f32)
    router.move(x, y)
    router.down
    router.move(x + 40_f32, y)
    router.up
    editor.selection.should eq("light")
    View2DFixture.x(editor, "light").should be_close(10.5, 0.001)
    editor.document.undo.should be_true
    View2DFixture.x(editor, "light").should be_close(8.5, 0.001)

    # The board under the light is picked away from it.
    x, y = screen_2d(editor, 2_f32, 3_f32)
    router.move(x, y)
    router.down
    router.up
    editor.selection.should eq("board")
  ensure
    router.try &.close
    editor.try &.close
  end

  it "snaps a 2D move along an axis handle and rotates about the node" do
    editor = View2DFixture.editor
    editor.viewport.set_camera_2d(8_f32, 11_f32, 20_f32)
    editor.select_node("light")
    editor.set_tool(:move)
    editor.update_snap { |snap| snap.enabled = true; snap.move_step = 1_f32 }
    router = Garnet::UI::Router.new
    presented = present_2d(editor, router)
    scene = presented.scene || fail "No scene view"
    handle = scene.handles.find { |item| item.gizmo == "transform2d" && item.id == "x" } || fail "No x handle"
    bounds = editor.viewport.scene_bounds || fail "No bounds"
    hx, hy = bounds.x + handle.point[0], bounds.y + handle.point[1]
    router.move(hx, hy)
    router.down
    router.move(hx + 33_f32, hy + 15_f32)
    router.up
    View2DFixture.x(editor, "light").should be_close(10.5, 0.001)
    editor.document.property?("light", "garnet.transform2d", "y").try(&.as_f).should eq(11.5)

    editor.set_tool(:rotate)
    editor.update_snap(&.angle_step=(90_f32))
    presented = present_2d(editor, router)
    scene = presented.scene || fail "No scene view"
    handle = scene.handles.find { |item| item.gizmo == "transform2d" } || fail "No rotate handle"
    cx, cy = screen_2d(editor, 10.5_f32, 11.5_f32)
    router.move(bounds.x + handle.point[0], bounds.y + handle.point[1])
    router.down
    # A quarter turn clockwise on screen (y grows downwards).
    router.move(cx, cy + 60_f32)
    router.up
    (editor.document.property?("light", "garnet.transform2d", "angle").try(&.as_f) || 0.0).should be_close(90.0, 0.001)
  ensure
    router.try &.close
    editor.try &.close
  end

  it "selects every node a box drag over empty space touches" do
    editor = View2DFixture.editor
    editor.viewport.set_camera_2d(8_f32, 11_f32, 10_f32)
    editor.set_tool(:move)
    router = Garnet::UI::Router.new
    present_2d(editor, router)
    sx, sy = screen_2d(editor, -4_f32, -4_f32)
    ex, ey = screen_2d(editor, 9_f32, 12_f32)
    router.move(sx, sy)
    router.down
    router.move(ex, ey)
    present_2d(editor, router)
    router.up
    editor.selected_ids.sort.should eq(["board", "camera", "light"])
    View2DFixture.x(editor, "light").should eq(8.5)
  ensure
    router.try &.close
    editor.try &.close
  end

  it "zooms about the pointer and frames the selection" do
    editor = View2DFixture.editor
    editor.viewport.set_camera_2d(0_f32, 0_f32, 10_f32)
    router = Garnet::UI::Router.new
    present_2d(editor, router)
    x, y = screen_2d(editor, 5_f32, 5_f32)
    editor.viewport.scroll(x, y, -200_f32)
    editor.viewport.zoom2d.should be > 10_f32
    present_2d(editor, router)
    after = screen_2d(editor, 5_f32, 5_f32)
    after[0].should be_close(x, 0.5)
    after[1].should be_close(y, 0.5)
    editor.select_node("light")
    editor.viewport.frame_selection
    editor.viewport.center2d.should eq({8.5_f32, 11.5_f32})
    expect_raises(ArgumentError) { editor.viewport.set_camera_2d(0_f32, 0_f32, 0_f32) }
  ensure
    router.try &.close
    editor.try &.close
  end
end

module ViewModeFixture
  def self.view_frames(drawing : Garnet::Graphics::Drawing, found = [] of Garnet::Graphics::Frame3D) : Array(Garnet::Graphics::Frame3D)
    drawing.each do |op|
      if op.is_a?(Garnet::Graphics::View3DOp)
        found << op.frame
      elsif op.responds_to?(:content) && (content = op.content).is_a?(Garnet::Graphics::Drawing)
        view_frames(content, found)
      end
    end
    found
  end
end

it "switches the scene view mode from the view menu and commands and renders the frame in it" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  router = Garnet::UI::Router.new
  editor.viewport.debug_view.lit?.should be_true
  editor.run_command("scene.view_mode.normals").should be_true
  editor.viewport.debug_view.normals?.should be_true
  frame = editor.frame(1260_f32, 820_f32)
  frames = ViewModeFixture.view_frames(frame.drawing)
  frames.should_not be_empty
  frames.first.debug_view.normals?.should be_true
  router.present(frame)
  router.activate(frame.find(test_id: "scene-projection").first).should be_true
  frame = editor.frame(1260_f32, 820_f32)
  frame.find(role: :menu_item, label: "View Mode: Shader Complexity").should_not be_empty
  frame.find(role: :menu_item, label: "✓ View Mode: Normals").should_not be_empty
  router.present(frame)
  router.activate(frame.find(role: :menu_item, label: "View Mode: Shadow Cascades").first).should be_true
  editor.viewport.debug_view.shadow_cascades?.should be_true
  editor.run_command("scene.view_mode.lit").should be_true
  frame = editor.frame(1260_f32, 820_f32)
  ViewModeFixture.view_frames(frame.drawing).first.debug_view.lit?.should be_true
ensure
  router.try &.close
  editor.try &.close
end

it "shows per-pass GPU timings in Diagnostics, or that the backend cannot measure them" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  editor.docks.select(:diagnostics)
  frame = editor.frame(1260_f32, 820_f32)
  frame.accessibility.any?(&.label.==("GPU pass timings: unavailable on this backend")).should be_true

  timings = Garnet::Graphics::GPUTimings.new
  timings.publish([Garnet::Graphics::GPUPassTiming.new("shadow", 0.5), Garnet::Graphics::GPUPassTiming.new("scene", 1.25)])
  editor.gpu_timings = timings
  frame = editor.frame(1260_f32, 820_f32)
  timings.enabled?.should be_true
  labels = frame.accessibility.compact_map(&.label)
  labels.should contain("GPU passes  1.75 ms total")
  labels.should contain("  shadow  0.5 ms")
  labels.should contain("  scene  1.25 ms")

  editor.docks.select(:console)
  editor.frame(1260_f32, 820_f32)
  timings.enabled?.should be_false
ensure
  editor.try &.close
end

it "inspects the displayed 3D shaders and clears the report when returning to Lit" do
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ViewportFixture.font, "workshop-unused.json")
  editor.run_command("scene.view_mode.shader_complexity").should be_true
  frame = editor.frame(1260_f32, 820_f32)
  ViewModeFixture.view_frames(frame.drawing).first.debug_view.shader_complexity?.should be_true
  report = editor.frame_dump_json["shader_complexity"]
  report["selected"].as_s.should eq("rotor")
  rotor = report["draws"].as_a.find! { |item| item["node"] == "rotor" }
  rotor["entry"].should eq("mesh3dFragment")
  rotor["instructions"].as_i.should eq(Garnet::Graphics::ShaderComplexity3D.standard)
  editor.select_node("spin")
  editor.frame(860_f32, 640_f32)
  editor.frame_dump_json["shader_complexity"]["selected"].should eq("spin")
  editor.run_command("scene.frame_largest_shader").should be_true
  editor.frame(1260_f32, 820_f32)
  editor.frame_dump_json["shader_complexity"]["selected"].should eq(report["draws"][0]["node"])
  editor.run_command("scene.view_mode.lit").should be_true
  editor.frame(1260_f32, 820_f32)
  editor.frame_dump_json["shader_complexity"].raw.should be_nil
  editor.run_command("scene.view_mode.shader_complexity")
  editor.set_view_2d
  editor.frame(1260_f32, 820_f32)
  editor.frame_dump_json["shader_complexity"].raw.should be_nil
ensure
  editor.try &.close
end

describe Garnet::Editor::ShaderInspection do
  it "ranks custom and stock draws per entry, including unknowns, without disturbing picking order" do
    mesh = Garnet::Graphics::Mesh3D::PLANE
    stock = Garnet::Graphics::Draw3D.new(mesh)
    custom = Garnet::Graphics::Draw3D.new(mesh, material: Garnet::Graphics::Materials3D.stylized_lit)
    bad = Garnet::Graphics::Shaders::Mesh3D::MESH3D_FRAGMENT.copy_with(name: "missing")
    unknown = Garnet::Graphics::Draw3D.new(mesh, material: Garnet::Graphics::Material3D.new(program: Garnet::Graphics::Fragment3D.new(bad)))
    draws = [{"a", unknown}, {"b", stock}, {"a", custom}, {"c", stock}]
    report = Garnet::Editor::ShaderInspection.new(draws, "a")
    report.selected_draws.should eq(2)
    report.selected.not_nil!.entry.should eq(custom.material.program.not_nil!.name)
    report.detail.should contain("Selection max")
    ranked = report.to_json_any["draws"].as_a
    counts = ranked.compact_map(&.["instructions"].as_i?)
    counts.should eq(counts.sort.reverse)
    ranked.last["instructions"].raw.should be_nil
    ranked.first["node"].should eq(report.largest.not_nil!.node)
    ranked.select { |row| row["entry"] == "mesh3dFragment" }.map(&.["draw_index"].as_i).should eq([1, 3])
    draws.first[1].material.program.not_nil!.name.should eq("missing")
    missing = Garnet::Editor::ShaderInspection.new([{"a", unknown}], "a")
    missing.largest.should be_nil
    missing.detail.should contain("Unknown")
    Garnet::Editor::ShaderInspection.new(draws, nil).detail.should contain("Scene max")
    Garnet::Editor::ShaderInspection.new(draws, "other").detail.should contain("no mesh draw")
  end
end
