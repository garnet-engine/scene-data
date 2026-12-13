require "spec"
require "garnet-ui/testing"
require "../src/garnet-scene-data/standard_3d"
require "../src/garnet-scene-data/world_3d"
require "../src/garnet-scene-data/editor/sandbox_input"

module EditorSandboxInputSpec
  alias U = Garnet::UI
  alias L = Garnet::Layout

  CRATE = <<-JSON
    {"version":1,"root":{"id":"crate","components":[
      {"type":"garnet.transform3d","version":1,"values":{"y":0.5}}]}}
    JSON

  def self.stage : Garnet::Editor::SandboxStage
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    Garnet::SceneData::World3D.register(registry)
    registry.scene_asset("props.crate", CRATE)
    Garnet::Editor::SandboxStage.new(registry)
  end

  # A 300×200 sandbox view filling the driver, plus a button beside it to
  # take focus away.
  def self.driver(input : Garnet::Editor::SandboxInput) : U::TestDriver
    root = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(400), height: L::Length.points(200), direction: :row)))
    view = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(300), height: L::Length.points(200))))
    root << input.attach(view)
    root << U::Widgets.button(style: U::Style.new(layout: L::Style.new(width: L::Length.points(100), height: L::Length.points(200))))
    U::TestDriver.new(root, 400, 200)
  end

  def self.drag(driver : U::TestDriver, from : {Float32, Float32}, to : {Float32, Float32},
                modifiers = Garnet::Input::Modifiers::None, button = Garnet::Input::MouseButton::Left) : Nil
    driver.router.modifiers = modifiers
    driver.router.move(*from)
    driver.router.down(button: button)
    driver.router.move(*to)
    driver.router.up(button: button)
    driver.router.modifiers = Garnet::Input::Modifiers::None
  end

  def self.close?(a : Float32, b : Float32) : Bool
    (a - b).abs < 0.001
  end
end

describe Garnet::Editor::SandboxInput do
  it "orbits on a drag, pans on a Shift-drag and dollies on a primary-modifier drag" do
    stage = EditorSandboxInputSpec.stage
    input = Garnet::Editor::SandboxInput.new(stage)
    driver = EditorSandboxInputSpec.driver(input)
    yaw, pitch, distance, focus = stage.yaw, stage.pitch, stage.distance, stage.focus

    EditorSandboxInputSpec.drag(driver, {150_f32, 100_f32}, {160_f32, 90_f32})
    EditorSandboxInputSpec.close?(stage.yaw, yaw - 10 * Garnet::Editor::SandboxInput::ORBIT_PER_PIXEL).should be_true
    EditorSandboxInputSpec.close?(stage.pitch, pitch - 10 * Garnet::Editor::SandboxInput::ORBIT_PER_PIXEL).should be_true
    stage.focus.should eq(focus)
    input.dragging?.should be_false

    input.view_height = 200_f32
    EditorSandboxInputSpec.drag(driver, {150_f32, 100_f32}, {150_f32, 120_f32}, Garnet::Input::Modifiers::Shift)
    # Dragging down by a tenth of the view moves the focus up by a tenth of
    # the view's height at the focus distance.
    EditorSandboxInputSpec.close?(stage.focus.y - focus.y, distance * Garnet::Editor::SandboxInput::VIEW_HEIGHT * 0.1_f32).should be_true
    stage.distance.should eq(distance)

    EditorSandboxInputSpec.drag(driver, {150_f32, 100_f32}, {150_f32, 80_f32}, Garnet::UI.primary_modifier)
    stage.distance.should be < distance

    # The camera entity follows once the stage runs.
    stage.start
    before = stage.camera_matrix
    EditorSandboxInputSpec.drag(driver, {150_f32, 100_f32}, {170_f32, 100_f32}, Garnet::Input::Modifiers::Alt)
    stage.camera_matrix.should_not eq(before)
    camera = stage.camera || raise "The running stage has no camera"
    camera[Garnet::Scene::Components::Transform3D].matrix.should eq(stage.camera_matrix)
    stage.stop
  end

  it "orbits on a right-drag and pans on a middle-drag, with no context menu" do
    stage = EditorSandboxInputSpec.stage
    input = Garnet::Editor::SandboxInput.new(stage)
    driver = EditorSandboxInputSpec.driver(input)
    menus = 0
    driver.root.entity.children.first[Garnet::UI::Interactive].state.on(:context_menu) { |_event| menus += 1 }
    yaw, pitch, focus = stage.yaw, stage.pitch, stage.focus

    EditorSandboxInputSpec.drag(driver, {150_f32, 100_f32}, {160_f32, 90_f32}, button: Garnet::Input::MouseButton::Right)
    EditorSandboxInputSpec.close?(stage.yaw, yaw - 10 * Garnet::Editor::SandboxInput::ORBIT_PER_PIXEL).should be_true
    EditorSandboxInputSpec.close?(stage.pitch, pitch - 10 * Garnet::Editor::SandboxInput::ORBIT_PER_PIXEL).should be_true
    stage.focus.should eq(focus)
    menus.should eq(0)
    input.dragging?.should be_false

    yaw = stage.yaw
    EditorSandboxInputSpec.drag(driver, {150_f32, 100_f32}, {170_f32, 100_f32}, button: Garnet::Input::MouseButton::Middle)
    stage.yaw.should eq(yaw)
    stage.focus.should_not eq(focus)

    focus = stage.focus
    EditorSandboxInputSpec.drag(driver, {150_f32, 100_f32}, {170_f32, 100_f32}, Garnet::Input::Modifiers::Shift,
      Garnet::Input::MouseButton::Right)
    stage.yaw.should eq(yaw)
    stage.focus.should_not eq(focus)
    driver.close
  end

  it "zooms with the wheel like the scene viewport" do
    stage = EditorSandboxInputSpec.stage
    driver = EditorSandboxInputSpec.driver(Garnet::Editor::SandboxInput.new(stage))
    distance = stage.distance
    driver.router.wheel(150, 100, -36).should eq(-36)
    EditorSandboxInputSpec.close?(stage.distance, distance * Math.exp(-36 * 0.004).to_f32).should be_true
    driver.router.wheel(350, 100, 36).should eq(0)
  end

  it "takes camera keys while focused and lets other keys fall through" do
    stage = EditorSandboxInputSpec.stage
    driver = EditorSandboxInputSpec.driver(Garnet::Editor::SandboxInput.new(stage))
    # Unfocused, the view doesn't see keys.
    driver.press(Garnet::Input::Key::F).should be_false

    driver.pointer_click(150, 100)
    driver.router.key_focused?.should be_true
    crate = stage.place("props.crate", position: Garnet::Math::Vec3.new(4_f32, 0_f32, -2_f32))
    driver.press(Garnet::Input::Key::F).should be_true
    stage.focus.should eq(stage.document.configuration(crate, Garnet::SceneData::Transform3D::BINDING).position + Garnet::Math::Vec3.new(0_f32, 0.8_f32, 0_f32))

    focus, yaw, distance = stage.focus, stage.yaw, stage.distance
    driver.press(Garnet::Input::Key::Up).should be_true
    # Up moves forward along the ground, the way the camera faces.
    stage.focus.y.should eq(focus.y)
    (stage.focus - focus).length.should be > 0
    driver.press(Garnet::Input::Key::Left, Garnet::Input::Modifiers::Alt).should be_true
    EditorSandboxInputSpec.close?(stage.yaw, yaw + Garnet::Editor::SandboxInput::ORBIT_STEP).should be_true
    driver.press(Garnet::Input::Key::Equal).should be_true
    stage.distance.should be < distance

    # Shortcut chords and unused keys reach the editor.
    driver.press(Garnet::Input::Key::F, Garnet::UI.primary_modifier).should be_false
    driver.press(Garnet::Input::Key::Up, Garnet::Input::Modifiers::Control).should be_false
    driver.press(Garnet::Input::Key::Q).should be_false
  end

  it "frames the pawn, or the middle of an empty stage" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    Garnet::SceneData::World3D.register(registry)
    stage = Garnet::Editor::SandboxStage.new(registry, pawn: true)
    stage.orbit(1, 0.2)
    stage.pan(3, 0)
    stage.frame
    stage.focus.should eq(stage.document.configuration(Garnet::Editor::SandboxStage::PAWN, Garnet::SceneData::Transform3D::BINDING).position + Garnet::Math::Vec3.new(0_f32, 0.8_f32, 0_f32))
    empty = Garnet::Editor::SandboxStage.new(registry)
    empty.pan(3, 0)
    empty.frame
    empty.focus.should eq(Garnet::Math::Vec3.new(0_f32, 0.8_f32, 0_f32))
  end

  it "drags a sandbox gizmo's handle instead of the camera and commits one undoable move" do
    stage = EditorSandboxInputSpec.stage
    crate = stage.place("props.crate", id: "crate")
    stage.start
    gizmo = Garnet::Editor::SandboxGizmo.new(crate)
    input = Garnet::Editor::SandboxInput.new(stage, gizmo)
    driver = EditorSandboxInputSpec.driver(input)
    camera = stage.camera || fail "no camera"
    eye = Garnet::Scene.new.world_position_3d(camera)
    matrix = Garnet::Math::Mat4.perspective(0.73_f32, 1.5_f32, 0.1_f32, 400_f32) * Garnet::Math::Mat4.look_at(eye, stage.focus)
    projection = Garnet::Graphics::ViewportProjection.new(Garnet::Math::Rect.new(0_f32, 0_f32, 300_f32, 200_f32),
      Garnet::Graphics::RenderTarget.new(300, 200), matrix)
    gizmo.draw(Garnet::Graphics::Recorder.new, stage, projection)
    gizmo.handles.map(&.id).should contain("x")
    handle = gizmo.handles.find(&.id.==("x")) || fail "no x handle"
    yaw = stage.yaw
    revision = stage.document.revision
    EditorSandboxInputSpec.drag(driver, handle.point, {handle.point[0] + 40_f32, handle.point[1]})
    stage.yaw.should eq(yaw)
    gizmo.dragging?.should be_false
    stage.document.revision.should be > revision
    moved = stage.document.configuration(crate, Garnet::SceneData::Transform3D::BINDING).position
    moved.x.should_not eq(0_f32)
    moved.z.should eq(0_f32)
    stage.document.undo.should be_true
    stage.document.configuration(crate, Garnet::SceneData::Transform3D::BINDING).position.x.should eq(0_f32)

    # A press off the handles still orbits; no target, no gizmo.
    EditorSandboxInputSpec.drag(driver, {20_f32, 20_f32}, {30_f32, 20_f32})
    stage.yaw.should_not eq(yaw)
    gizmo.target = nil
    gizmo.draw(Garnet::Graphics::Recorder.new, stage, projection)
    gizmo.handles.should be_empty
  end
end
