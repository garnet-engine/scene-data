require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "./workspace"

private alias D = Garnet::SceneData

module InspectorFixture
  enum Motion
    Loop
    PingPong
  end

  struct Stop
    include D::Authored

    @[D::Property(doc: "Where the patrol stops")]
    getter name : String = "stop"
    @[D::Property(units: "s")]
    getter wait : Float64 = 1.0

    def initialize(@name = "stop", @wait = 1.0)
    end
  end

  @[D::Component(id: "spec.patrol", version: 1, label: "Patrol")]
  struct Patrol < Garnet::Component
    include D::Authored

    @[D::Property(doc: "How fast the patrol moves", group: "Motion", units: "m/s", step: 0.5, min: 0, max: 10)]
    getter speed : Float64 = 2.0
    @[D::Property(group: "Motion")]
    getter motion : Motion = Motion::Loop
    @[D::Property(visible_if: {"motion", "ping_pong"})]
    getter pause : Float64 = 0.0
    @[D::Property(read_only: true)]
    getter baked : Float64 = 3.0
    @[D::Property]
    getter stops : Array(Stop) = [] of Stop

    def initialize(@speed = 2.0, @motion = Motion::Loop, @pause = 0.0, @baked = 3.0, @stops = [] of Stop)
    end
  end

  @[D::Component(id: "spec.aim", version: 1, label: "Aim")]
  struct Aim < Garnet::Component
    include D::Authored

    @[D::Property]
    getter target : D::EntityReference(Garnet::Scene::Components::Transform3D)? = nil
    @[D::Property]
    getter range : Float64 = 5.0
    @[D::Property]
    getter offset : Garnet::Math::Vec3 = Garnet::Math::Vec3.new(0_f32, 0_f32, 0_f32)

    def initialize(@target = nil, @range = 5.0, @offset = Garnet::Math::Vec3.new(0_f32, 0_f32, 0_f32))
    end
  end

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.editor : WorkshopEditor
    font = self.font
    registry = WorkshopProject.registry(font)
    registry.register(Patrol, Aim)
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, "workshop-unused.json", registry: registry)
    editor.document.apply([D::Operation.add_component("rotor", "spec.patrol", {} of String => JSON::Any)])
    editor.select_node("rotor")
    editor
  end
end

# Tall enough to show the whole inspector without scrolling.
private def frame(editor) : Garnet::UI::Frame
  editor.frame(1260_f32, 2400_f32)
end

private def press(editor, router : Garnet::UI::Router, test_id : String) : Garnet::UI::Frame
  shown = frame(editor)
  router.present(shown)
  matches = shown.find(test_id: test_id)
  matches.size.should eq(1)
  router.activate(matches.first).should be_true
  frame(editor)
end

private def stops(editor) : Array(JSON::Any)
  editor.document.property?("rotor", "spec.patrol", "stops").try(&.as_a?) || [] of JSON::Any
end

describe "the inspector" do
  it "groups fields, follows conditions, and shows read-only values, units and tooltips" do
    editor = InspectorFixture.editor
    router = Garnet::UI::Router.new
    shown = frame(editor)
    shown.find(test_id: "group:spec.patrol:Motion").size.should eq(1)
    shown.find(test_id: "field:spec.patrol:speed").size.should eq(1)
    shown.find(label: "m/s").size.should eq(1)
    shown.find(test_id: "field:spec.patrol:pause").should be_empty # motion isn't ping_pong
    shown.find(test_id: "field:spec.patrol:baked").should be_empty # read-only: shown, not edited
    shown.find(label: "3.0").size.should eq(1)

    editor.document.apply([D::Operation.set("rotor", "spec.patrol", "motion", JSON::Any.new("ping_pong"))])
    frame(editor).find(test_id: "field:spec.patrol:pause").size.should eq(1)

    press(editor, router, "group:spec.patrol:Motion").find(test_id: "field:spec.patrol:speed").should be_empty
    shown = press(editor, router, "group:spec.patrol:Motion")

    # Hovering a documented label shows its doc.
    name = shown.accessibility.find! { |node| node.label == "Speed" }
    router.present(shown)
    router.move(name.bounds.x + 2, name.bounds.y + 2)
    frame(editor)
    frame(editor).find(label: "How fast the patrol moves").size.should eq(1)
    router.move(-10_f32, -10_f32)
    frame(editor)
    frame(editor).find(label: "How fast the patrol moves").should be_empty
  ensure
    router.try &.close
    editor.try &.close
  end

  it "edits arrays of records without JSON, one undo step per change" do
    editor = InspectorFixture.editor
    router = Garnet::UI::Router.new
    press(editor, router, "array-add:spec.patrol.stops")
    press(editor, router, "array-add:spec.patrol.stops")
    stops(editor).map(&.["name"].as_s).should eq(["stop", "stop"])

    shown = frame(editor)
    router.present(shown)
    entry = shown.find(test_id: "field:spec.patrol.stops[1].item:name")
    entry.size.should eq(1)
    entry.first[Garnet::UI::Editable].field.buffer.replace_all("dock")
    router.activate(entry.first).should be_true
    frame(editor)
    stops(editor).map(&.["name"].as_s).should eq(["stop", "dock"])

    press(editor, router, "array-up:spec.patrol.stops:1")
    stops(editor).map(&.["name"].as_s).should eq(["dock", "stop"])
    press(editor, router, "array-remove:spec.patrol.stops:1")
    stops(editor).map(&.["name"].as_s).should eq(["dock"])

    editor.run_command("workspace.undo")
    stops(editor).map(&.["name"].as_s).should eq(["dock", "stop"])
    editor.run_command("workspace.undo")
    stops(editor).map(&.["name"].as_s).should eq(["stop", "dock"])
  ensure
    router.try &.close
    editor.try &.close
  end
end

describe "turning entities off" do
  it "toggles a node from the inspector and by command, greying it in the hierarchy" do
    editor = InspectorFixture.editor
    router = Garnet::UI::Router.new
    rotor = editor.document.preview["rotor"]
    press(editor, router, "entity-active")
    editor.document.nodes.find!(&.id.==("rotor")).active.should be_false
    rotor.enabled?.should be_false
    frame(editor).find(test_id: "entity-active").first[Garnet::UI::Caption].label.text.should eq("Inactive")

    editor.run_command("scene.toggle_active").should be_true
    editor.document.nodes.find!(&.id.==("rotor")).active.should be_true
    editor.run_command("workspace.undo")
    editor.document.nodes.find!(&.id.==("rotor")).active.should be_false
  ensure
    router.try &.close
    editor.try &.close
  end
end

private def type_into(editor, test_id : String, text : String) : Garnet::UI::Frame
  field = frame(editor).find(test_id: test_id)
  field.size.should eq(1)
  field.first[Garnet::UI::Editable].field.buffer.replace_all(text)
  frame(editor)
end

private def aims(editor) : Array(String?)
  %w[rotor crate].map { |id| editor.document.property?(id, "spec.aim", "target").try(&.as_s?) }
end

describe "inspecting references and several nodes" do
  it "searches the nodes an entity field may point at" do
    editor = InspectorFixture.editor
    router = Garnet::UI::Router.new
    editor.document.apply([D::Operation.add_component("rotor", "spec.aim", {} of String => JSON::Any)])
    shown = frame(editor)
    router.present(shown)
    router.activate(shown.find(label: "Pick Entity").first).should be_true
    shown = type_into(editor, "pick:spec.aim:target:search", "floor")
    shown.find(test_id: "pick:spec.aim:target:floor").size.should eq(1)
    shown.find(test_id: "pick:spec.aim:target:crate").should be_empty
    press(editor, router, "pick:spec.aim:target:floor")
    editor.document.property?("rotor", "spec.aim", "target").should eq(JSON::Any.new("floor"))
    editor.document.undo.should be_true
    editor.document.property?("rotor", "spec.aim", "target").should be_nil
  ensure
    router.try &.close
    editor.try &.close
  end

  it "points an entity field at a hierarchy row dropped on it, for one node or several" do
    editor = InspectorFixture.editor
    router = Garnet::UI::Router.new
    editor.document.apply([
      D::Operation.add_component("rotor", "spec.aim", {} of String => JSON::Any),
      D::Operation.add_component("crate", "spec.aim", {} of String => JSON::Any),
    ])
    drag = ->(row : String, onto : String) do
      shown = frame(editor)
      router.present(shown)
      from = shown.accessibility.find!(&.test_id.==("node:#{row}")).bounds
      to = shown.accessibility.find! { |node| node.label == onto || node.test_id == onto }.bounds
      router.move(from.x + 10, from.y + from.height / 2)
      router.down
      router.move(to.x + to.width / 2, to.y + to.height / 2)
      router.up
      frame(editor)
    end
    drag.call("floor", "Pick Entity")
    editor.selected_ids.should eq(%w[rotor])
    aims(editor).should eq(["floor", nil])
    editor.document.undo.should be_true
    aims(editor).should eq([nil, nil])

    editor.select_nodes(%w[rotor crate])
    drag.call("base", "batch-reset:spec.aim:target")
    aims(editor).should eq(%w[base base])
    editor.document.undo.should be_true
    aims(editor).should eq([nil, nil])
  ensure
    router.try &.close
    editor.try &.close
  end

  it "shows mixed values, sets a reference on every node and resets them all, one undo each" do
    editor = InspectorFixture.editor
    router = Garnet::UI::Router.new
    editor.document.apply([
      D::Operation.add_component("rotor", "spec.aim", {"target" => JSON::Any.new("floor")}),
      D::Operation.add_component("crate", "spec.aim", {"range" => JSON::Any.new(8.0)}),
    ])
    editor.select_nodes(%w[rotor crate])
    shown = frame(editor)
    shown.find(test_id: "mixed:spec.aim:target").size.should eq(1)
    shown.find(test_id: "mixed:spec.aim:range").size.should eq(1)

    type_into(editor, "batch-pick:spec.aim:target:search", "base")
    press(editor, router, "batch-pick:spec.aim:target:base")
    aims(editor).should eq(%w[base base])
    frame(editor).find(test_id: "mixed:spec.aim:target").should be_empty
    editor.document.undo.should be_true
    aims(editor).should eq(["floor", nil])

    press(editor, router, "batch-reset:spec.aim:range")
    %w[rotor crate].each { |id| editor.document.property?(id, "spec.aim", "range").should eq(JSON::Any.new(5.0)) }
    editor.document.undo.should be_true
    editor.document.property?("crate", "spec.aim", "range").should eq(JSON::Any.new(8.0))
    press(editor, router, "batch-reset:spec.aim:target")
    aims(editor).should eq([nil, nil])

    # Nodes that differ on one axis of a vector show the shared axes, and
    # Set All keeps each node's value on an axis left blank.
    editor.document.apply([
      D::Operation.set("rotor", "spec.aim", "offset", JSON.parse("[1, 2, 3]")),
      D::Operation.set("crate", "spec.aim", "offset", JSON.parse("[1, 5, 3]")),
    ])
    shown = frame(editor)
    axes = (0..2).map { |axis| shown.find(test_id: "field:batch:spec.aim:offset:#{axis}").first[Garnet::UI::Editable].field.buffer.text }
    axes.should eq(["1.0", "", "3.0"])
    shown.find(test_id: "field:batch:spec.aim:offset:2").first[Garnet::UI::Editable].field.buffer.replace_all("7")
    press(editor, router, "batch:spec.aim:offset")
    %w[rotor crate].map { |id| editor.document.property?(id, "spec.aim", "offset") }.should eq([JSON.parse("[1.0, 2.0, 7.0]"), JSON.parse("[1.0, 5.0, 7.0]")])
    editor.document.undo.should be_true
    editor.document.property?("crate", "spec.aim", "offset").should eq(JSON.parse("[1.0, 5.0, 3.0]"))
  ensure
    router.try &.close
    editor.try &.close
  end
end
