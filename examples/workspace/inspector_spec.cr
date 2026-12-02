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

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.editor : WorkshopEditor
    font = self.font
    registry = WorkshopProject.registry(font)
    registry.register(Patrol)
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
