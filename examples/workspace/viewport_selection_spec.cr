require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "./workspace"

module SelectionFixture
  alias E = Garnet::Editor
  alias D = Garnet::SceneData
  alias S = Garnet::Scene::Components
  alias G = Garnet::Graphics
  alias M = Garnet::Math::Mat4
  alias V = Garnet::Math::Vec3
  alias Modifiers = Garnet::Input::Modifiers

  SOURCE = <<-JSON
    {"version":1,"root":{"id":"root","children":[
    {"id":"parent","components":[{"type":"garnet.transform3d","version":1,"values":{"ry":90}}],
    "children":[{"id":"child","factory":"plane","components":[{"type":"garnet.transform3d","version":1,"values":{"x":1}}]}]},
    {"id":"front","factory":"plane","components":[{"type":"garnet.transform3d","version":1,"values":{"z":2}}]},
    {"id":"back","factory":"plane","components":[{"type":"garnet.transform3d","version":1,"values":{}}]}
    ]}}
    JSON

  def self.document : D::Document
    registry = D::Registry.new
    E::Transform.register(registry)
    registry.factory("plane") { |entity| entity << S::MeshDrawable3D.new(G::Mesh3D::PLANE) }
    doc = D::Document.new(registry, SOURCE)
    Garnet::World.new.adopt(doc.preview.root)
    doc
  end

  # A camera at z = 8 looking down -Z: window x follows world x and
  # window y world -y.
  def self.projection : G::ViewportProjection
    G::ViewportProjection.new(Garnet::Math::Rect.new(0_f32, 0_f32, 640_f32, 320_f32), G::RenderTarget.new(640, 320),
      S::Camera3D.perspective(1_f32).projection(2_f32) * M.identity.translate(0_f32, 0_f32, -8_f32))
  end

  def self.editor(layout : String? = nil) : WorkshopEditor
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
    WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, "workshop-unused.json", layout)
  end

  def self.x(doc, id : String) : Float64
    doc.property?(id, "garnet.transform3d", "x").try(&.as_f) || 0.0
  end

  # Presents a Scene view frame and returns where node *id*'s origin is in
  # the window.
  def self.scene_point(editor, router, id : String) : Tuple(Float32, Float32)
    presented = editor.prepare_frame(1260_f32, 820_f32)
    editor.viewport.present(presented)
    router.present(presented.frame)
    entity = editor.document.preview[id]
    world = Garnet::Scene.new.world_transform_3d(entity)
    projection = editor.viewport.projection || fail "No scene projection"
    x, y = projection.project(V.new(world[0, 3], world[1, 3], world[2, 3])) || fail "#{id} is off screen"
    bounds = editor.viewport.scene_bounds || fail "No scene bounds"
    {bounds.x + x, bounds.y + y}
  end

  def self.press(router, point : Tuple(Float32, Float32), modifiers = Modifiers::None, to : Tuple(Float32, Float32)? = nil) : Nil
    router.modifiers = modifiers
    router.move(*point)
    router.down
    to.try { |finish| router.move(*finish) }
    router.up
    router.modifiers = Modifiers::None
  end
end

describe "transforming a multi-selection" do
  it "moves every selected node by the same world delta as one undo" do
    doc = SelectionFixture.document
    viewport = SelectionFixture.projection
    start = viewport.project(SelectionFixture::V.new(0_f32, 0_f32, 2_f32)) || fail "Off screen"
    finish = viewport.project(SelectionFixture::V.new(1.5_f32, 0_f32, 2_f32)) || fail "Off screen"
    gesture = SelectionFixture::E::TransformGesture.new(doc, "front", viewport, start, followers: %w[back parent child])
    # The child follows its parent rather than moving twice.
    gesture.ids.should eq(%w[front back parent])
    gesture.move(finish)
    gesture.commit
    %w[front back parent].each { |id| SelectionFixture.x(doc, id).should be_close(1.5, 0.01) }
    SelectionFixture.x(doc, "child").should be_close(1.0, 0.0001)
    doc.undo.should be_true
    %w[front back parent].each { |id| SelectionFixture.x(doc, id).should be_close(0.0, 0.0001) }
    doc.undo.should be_false
  end

  it "turns every selected node around the shared center" do
    doc = SelectionFixture.document
    viewport = SelectionFixture.projection
    center = SelectionFixture::V.new(0_f32, 0_f32, 1_f32)
    screen = viewport.project(center) || fail "Off screen"
    snap = SelectionFixture::E::SnapSettings.new(enabled: true, angle_step: 90_f32)
    gesture = SelectionFixture::E::TransformGesture.new(doc, "front", viewport, {screen[0] + 80_f32, screen[1]},
      tool: :rotate, axis: 1, center: center, snap: snap, followers: %w[back])
    gesture.move({screen[0], screen[1] - 80_f32})
    gesture.commit
    front_turn = doc.property?("front", "garnet.transform3d", "ry").try(&.as_f) || 0.0
    back_turn = doc.property?("back", "garnet.transform3d", "ry").try(&.as_f) || 0.0
    front_turn.abs.should be_close(90.0, 0.01)
    back_turn.should be_close(front_turn, 0.01)
    # Front (one unit past the center) and back (one unit before it) swing
    # to opposite sides.
    SelectionFixture.x(doc, "front").abs.should be_close(1.0, 0.01)
    SelectionFixture.x(doc, "back").should be_close(-SelectionFixture.x(doc, "front"), 0.01)
    doc.undo.should be_true
    (doc.property?("back", "garnet.transform3d", "ry").try(&.as_f) || 0.0).should be_close(0.0, 0.0001)
  end

  it "keeps a plane move in its plane" do
    doc = SelectionFixture.document
    viewport = SelectionFixture.projection
    start = viewport.project(SelectionFixture::V.new(0_f32, 0_f32, 2_f32)) || fail "Off screen"
    finish = viewport.project(SelectionFixture::V.new(1_f32, 1_f32, 2_f32)) || fail "Off screen"
    gesture = SelectionFixture::E::TransformGesture.new(doc, "front", viewport, start, plane: 1)
    gesture.move(finish)
    gesture.value.position.x.should be_close(1_f32, 0.01)
    gesture.value.position.y.should be_close(0_f32, 0.0001)
    gesture.cancel
    expect_raises(ArgumentError) do
      SelectionFixture::E::TransformGesture.new(doc, "front", viewport, start, axis: 0, plane: 1)
    end
  end

  it "offers plane handles facing the camera and a uniform scale handle" do
    doc = SelectionFixture.document
    viewport = SelectionFixture.projection
    entity = doc.preview["front"]
    matrix = Garnet::Scene.new.world_transform_3d(entity)
    context = ->(tool : SelectionFixture::E::TransformTool) do
      SelectionFixture::E::GizmoContext.new(doc, "front", entity, viewport, tool: tool, matrix: matrix,
        ids: %w[back front]).tap { |value| value.gizmo = SelectionFixture::E::TransformGizmo::ID }
    end
    moving = context.call(SelectionFixture::E::TransformTool::Move)
    SelectionFixture::E::TransformGizmo.draw(moving)
    handles = moving.handles.map(&.id)
    # The camera looks down Z, so only the XY plane faces it.
    handles.should contain("xy")
    handles.should_not contain("xz")
    handles.should_not contain("uniform")

    scaling = context.call(SelectionFixture::E::TransformTool::Scale)
    SelectionFixture::E::TransformGizmo.draw(scaling)
    uniform = scaling.handles.find(&.id.==("uniform")) || fail "No uniform handle"
    drag = SelectionFixture::E::TransformGizmo.drag(scaling, "uniform", uniform.point) || fail "No drag"
    drag.move({uniform.point[0] + 60_f32, uniform.point[1]})
    drag.commit
    %w[sx sy sz].each do |key|
      doc.property?("front", "garnet.transform3d", key).try(&.as_f).should_not be_nil
      doc.property?("back", "garnet.transform3d", key).should eq(doc.property?("front", "garnet.transform3d", key))
    end
    SelectionFixture::E::TransformGizmo.drag(moving, "uniform", uniform.point).should be_nil
  end
end

describe "selecting in the Scene view" do
  it "adds with Shift, toggles with the primary modifier and drags the whole selection" do
    editor = SelectionFixture.editor
    router = Garnet::UI::Router.new
    editor.set_tool(:move)
    SelectionFixture.press(router, SelectionFixture.scene_point(editor, router, "crate"))
    editor.selected_ids.should eq(%w[crate])
    SelectionFixture.press(router, SelectionFixture.scene_point(editor, router, "rotor"), SelectionFixture::Modifiers::Shift)
    editor.selected_ids.sort.should eq(%w[crate rotor])
    editor.document.can_undo?.should be_false
    SelectionFixture.press(router, SelectionFixture.scene_point(editor, router, "rotor"), Garnet::UI.primary_modifier)
    editor.selected_ids.should eq(%w[crate])
    SelectionFixture.press(router, SelectionFixture.scene_point(editor, router, "rotor"), Garnet::UI.primary_modifier)
    editor.selected_ids.sort.should eq(%w[crate rotor])

    # A plain drag of one selected node moves both, as one undo.
    before = %w[crate rotor].to_h { |id| {id, Garnet::Scene.new.world_position_3d(editor.document.preview[id])} }
    from = SelectionFixture.scene_point(editor, router, "crate")
    SelectionFixture.press(router, from, to: {from[0] + 40_f32, from[1]})
    editor.selected_ids.sort.should eq(%w[crate rotor])
    editor.selection.should eq("crate")
    moved = %w[crate rotor].map do |id|
      Garnet::Scene.new.world_position_3d(editor.document.preview[id]) - before[id]
    end
    moved[0].length.should be > 0.05
    (moved[0] - moved[1]).length.should be < 0.001
    editor.document.undo.should be_true
    %w[crate rotor].each do |id|
      (Garnet::Scene.new.world_position_3d(editor.document.preview[id]) - before[id]).length.should be < 0.0001
    end
  ensure
    router.try &.close
    editor.try &.close
  end

  it "box-selects in the 3D view, adding with Shift" do
    editor = SelectionFixture.editor
    router = Garnet::UI::Router.new
    editor.set_tool(:select)
    crate = SelectionFixture.scene_point(editor, router, "crate")
    bounds = editor.viewport.scene_bounds || fail "No scene bounds"
    corner = {bounds.x + 4_f32, bounds.y + 4_f32}
    # A box from the top-left corner to just past the crate's origin.
    SelectionFixture.press(router, corner, to: {crate[0] + 2_f32, crate[1] + 2_f32})
    editor.selected_ids.should contain("crate")
    boxed = editor.selected_ids
    editor.select_node("rotor")
    SelectionFixture.press(router, corner, SelectionFixture::Modifiers::Shift, to: {crate[0] + 2_f32, crate[1] + 2_f32})
    editor.selected_ids.should eq(["rotor"] + (boxed - ["rotor"]))
  ensure
    router.try &.close
    editor.try &.close
  end

  it "frames the bounds of the whole selection" do
    editor = SelectionFixture.editor
    router = Garnet::UI::Router.new
    SelectionFixture.scene_point(editor, router, "crate")
    editor.select_node("crate")
    editor.run_command("scene.frame_selection").should be_true
    near = editor.viewport.camera_distance
    editor.select_nodes(editor.document.nodes.map(&.id).reject(&.==(editor.document.nodes.first.id)))
    editor.run_command("scene.frame_selection").should be_true
    editor.viewport.camera_distance.should be > near
  ensure
    router.try &.close
    editor.try &.close
  end

  it "keeps an adjustable grid size with the layout" do
    path = File.join(Dir.tempdir, "garnet-grid-#{Random::Secure.hex(6)}.json")
    editor = SelectionFixture.editor(path)
    editor.viewport.snap_settings.grid_size.should eq(1_f32)
    editor.run_command("scene.grid.coarser").should be_true
    editor.run_command("scene.grid.coarser").should be_true
    editor.run_command("scene.grid.finer").should be_true
    editor.viewport.snap_settings.grid_size.should eq(2_f32)
    editor.close
    restored = SelectionFixture.editor(path)
    restored.viewport.snap_settings.grid_size.should eq(2_f32)
    restored.close
    # Layouts saved before the grid size existed still load.
    Garnet::Editor::SnapSettings.from_json(%({"enabled":true,"move_step":0.5})).grid_size.should eq(1_f32)
  ensure
    path.try { |file| File.delete?(file) }
  end

  it "shows a mixed scene's 2D and 3D nodes in their own views, following the selection" do
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
    registry = WorkshopProject.registry(font)
    Garnet::SceneData::Standard2D.register(registry)
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, "workshop-unused.json", registry: registry)
    editor.document.apply([
      Garnet::SceneData::Operation.add_node(editor.document.nodes.first.id, "sign"),
      Garnet::SceneData::Operation.add_component("sign", "garnet.transform2d", {"x" => JSON::Any.new(3.0)}),
    ])
    editor.viewport.view2d?.should be_false
    editor.select_node("sign")
    editor.viewport.view2d?.should be_true
    editor.frame(1260_f32, 820_f32)
    editor.select_node("crate")
    editor.viewport.view2d?.should be_false
    # A node without a transform leaves the view alone.
    editor.set_view_2d
    editor.select_node(editor.document.nodes.first.id)
    editor.viewport.view2d?.should be_true
  ensure
    editor.try &.close
  end
end

module Selection2DFixture
  SOURCE = <<-JSON
    {"version": 1, "root": {"id": "stage", "children": [
      {"id": "a", "components": [{"type": "garnet.transform2d", "version": 1, "values": {"x": 1}},
        {"type": "garnet.sprite2d", "version": 1, "values": {"width": 1, "height": 1}}],
        "children": [{"id": "c", "components": [{"type": "garnet.transform2d", "version": 1, "values": {"x": 2}}]}]},
      {"id": "b", "components": [{"type": "garnet.transform2d", "version": 1, "values": {"x": 4}},
        {"type": "garnet.sprite2d", "version": 1, "values": {"width": 1, "height": 1}}]}
    ]}}
    JSON

  def self.x(doc, id : String) : Float64
    doc.property?(id, "garnet.transform2d", "x").try(&.as_f) || 0.0
  end
end

describe "transforming a 2D multi-selection" do
  it "moves every selected 2D node by the same delta as one undo" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard2D.register(registry)
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
    editor = WorkshopEditor.new(Selection2DFixture::SOURCE, font, "workshop-unused.json", registry: registry)
    editor.viewport.view2d?.should be_true
    editor.viewport.set_camera_2d(2_f32, 0_f32, 20_f32)
    editor.frame(1260_f32, 820_f32)
    doc = editor.document
    projection = editor.viewport.projection || fail "No projection"
    start = projection.project(SelectionFixture::V.new(1_f32, 0_f32, 0_f32)) || fail "Off screen"
    finish = projection.project(SelectionFixture::V.new(3_f32, 0_f32, 0_f32)) || fail "Off screen"
    gesture = Garnet::Editor::Transform2DGesture.new(doc, "a", projection, start, followers: %w[b c])
    gesture.ids.should eq(%w[a b])
    gesture.move(finish)
    gesture.commit
    Selection2DFixture.x(doc, "a").should be_close(3.0, 0.01)
    Selection2DFixture.x(doc, "b").should be_close(6.0, 0.01)
    Selection2DFixture.x(doc, "c").should be_close(2.0, 0.0001)
    doc.undo.should be_true
    Selection2DFixture.x(doc, "a").should be_close(1.0, 0.0001)
    Selection2DFixture.x(doc, "b").should be_close(4.0, 0.0001)
  ensure
    editor.try &.close
  end
end

describe "gizmo handles under the pointer" do
  it "reports the hovered handle to gizmos and forgets it off the handle" do
    editor = SelectionFixture.editor
    router = Garnet::UI::Router.new
    editor.select_node("crate")
    editor.set_tool(:move)
    SelectionFixture.scene_point(editor, router, "crate")
    presented = editor.prepare_frame(1260_f32, 820_f32)
    editor.viewport.present(presented)
    router.present(presented.frame)
    scene = presented.scene || fail "No scene view"
    handle = scene.handles.find { |item| item.gizmo == "transform" && item.id == "x" } || fail "No x handle"
    bounds = editor.viewport.scene_bounds || fail "No scene bounds"
    router.move(bounds.x + handle.point[0], bounds.y + handle.point[1])
    editor.viewport.hover_handle.should eq({"transform", "x"})
    router.move(bounds.x + 4_f32, bounds.y + 4_f32)
    editor.viewport.hover_handle.should be_nil

    context = SelectionFixture::E::GizmoContext.new(editor.document, "crate", editor.document.preview["crate"],
      editor.viewport.projection || fail("No projection"), hovered: {"transform", "x"})
    context.gizmo = "transform"
    context.hovered?("x").should be_true
    context.hovered?("y").should be_false
    context.gizmo = "light"
    context.hovered?("x").should be_false
  ensure
    router.try &.close
    editor.try &.close
  end
end
