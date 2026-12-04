require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "./workspace"

module HierarchyFixture
  alias D = Garnet::SceneData
  alias S = Garnet::Scene::Components
  alias V = Garnet::Math::Vec3

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.editor(layout : String? = nil) : WorkshopEditor
    WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, "workshop-unused.json", layout)
  end

  def self.click(editor, router, test_id : String, modifiers = Garnet::Input::Modifiers::None) : Garnet::UI::Frame
    frame = editor.frame(1260_f32, 820_f32)
    router.present(frame)
    found = frame.find(test_id: test_id)
    raise "No #{test_id} in the editor" if found.empty?
    router.modifiers = modifiers
    router.activate(found.first).should be_true
    router.modifiers = Garnet::Input::Modifiers::None
    editor.frame(1260_f32, 820_f32)
  end

  def self.names(editor) : Array(String)
    editor.document.nodes.map(&.id)
  end
end

describe "the Scenes hierarchy" do
  it "keeps only the visible rows as entities for a scene of thousands of nodes" do
    editor = HierarchyFixture.editor
    operations = (0...3000).map { |index| HierarchyFixture::D::Operation.add_node("workshop", "bulk-#{index}") }
    editor.document.apply(operations)
    # The list adds slots once it knows its height, after the first layout.
    editor.frame(1260_f32, 820_f32)
    frame = editor.frame(1260_f32, 820_f32)
    tree = editor.hierarchy_tree
    tree.rows.size.should be > 3000
    slots = tree.entity[Garnet::UI::LiveRows].slots.size
    slots.should be < 60
    frame.find(test_id: "node:bulk-0").size.should eq(1)
    frame.find(test_id: "node:bulk-2999").should be_empty

    editor.select_node("bulk-2999")
    tree.reveal("bulk-2999")
    frame = editor.frame(1260_f32, 820_f32)
    frame.find(test_id: "node:bulk-2999").size.should eq(1)
    frame.find(test_id: "node:bulk-0").should be_empty
    tree.entity[Garnet::UI::LiveRows].slots.size.should eq(slots)
    # The selection survives the rebuild an edit causes.
    editor.document.apply(HierarchyFixture::D::Operation.rename("bulk-5", "Fifth"))
    editor.frame(1260_f32, 820_f32)
    editor.selection.should eq("bulk-2999")
  ensure
    editor.try &.close
  end

  it "renames a node in place on a double-click, as one undoable edit" do
    editor = HierarchyFixture.editor
    router = Garnet::UI::Router.new
    HierarchyFixture.click(editor, router, "node:crate")
    frame = HierarchyFixture.click(editor, router, "node:crate")
    field = frame.find(test_id: "rename:crate")
    field.size.should eq(1)
    router.present(frame)
    editor.frame(1260_f32, 820_f32)
    field.first[Garnet::UI::Interactive].state.focused?.should be_true
    field.first[Garnet::UI::Editable].field.buffer.replace_all("Spare crate")
    router.activate(field.first).should be_true
    frame = editor.frame(1260_f32, 820_f32)
    editor.document.nodes.find!(&.id.==("crate")).name.should eq("Spare crate")
    frame.find(test_id: "rename:crate").should be_empty
    frame.find(test_id: "node:crate").first[Garnet::UI::Semantics].label.should eq("Spare crate")
    editor.document.undo.should be_true
    editor.document.nodes.find!(&.id.==("crate")).name.should_not eq("Spare crate")

    # F2 renames the current node too.
    editor.select_node("rotor")
    editor.run_command("scene.rename").should be_true
    editor.hierarchy_tree.renaming.should eq("rotor")
    editor.frame(1260_f32, 820_f32).find(test_id: "rename:rotor").size.should eq(1)
  ensure
    router.try &.close
    editor.try &.close
  end

  it "extends a range from the last plain click" do
    editor = HierarchyFixture.editor
    router = Garnet::UI::Router.new
    rows = editor.hierarchy_tree.rows.map(&.key)
    HierarchyFixture.click(editor, router, "node:floor")
    HierarchyFixture.click(editor, router, "node:crate", Garnet::UI.primary_modifier)
    HierarchyFixture.click(editor, router, "node:rotor", Garnet::Input::Modifiers::Shift)
    first, last = rows.index!("floor"), rows.index!("rotor")
    editor.selection.should eq("rotor")
    expected = rows[{first, last}.min..{first, last}.max]
    editor.hierarchy_tree.rows.count { |row| editor.hierarchy_tree.source.selected?(row) }.should eq(expected.size)
  ensure
    router.try &.close
    editor.try &.close
  end

  it "copies, cuts, pastes, duplicates and deletes the selection, each as one undo" do
    editor = HierarchyFixture.editor
    before = HierarchyFixture.names(editor)
    editor.select_nodes(%w[crate floor])
    editor.run_command("scene.copy").should be_true
    editor.run_command("scene.paste").should be_true
    pasted = HierarchyFixture.names(editor) - before
    pasted.sort.should eq(%w[crate-2 floor-2])
    editor.selection.should_not be_nil
    pasted.should contain(editor.selection || fail "Nothing selected after the paste")
    editor.document.undo.should be_true
    HierarchyFixture.names(editor).should eq(before)

    editor.select_nodes(%w[crate floor])
    editor.run_command("scene.duplicate").should be_true
    (HierarchyFixture.names(editor) - before).size.should eq(2)
    editor.document.undo.should be_true

    editor.select_nodes(%w[crate floor])
    editor.run_command("scene.cut").should be_true
    HierarchyFixture.names(editor).should_not contain("crate")
    HierarchyFixture.names(editor).should_not contain("floor")
    editor.select_node(nil)
    editor.run_command("scene.paste").should be_true
    # The cut IDs are free again, so the paste keeps them.
    HierarchyFixture.names(editor).should contain("crate")
    HierarchyFixture.names(editor).should contain("floor")

    editor.select_nodes(%w[crate floor])
    editor.run_command("scene.delete").should be_true
    HierarchyFixture.names(editor).should_not contain("crate")
    editor.document.undo.should be_true
    HierarchyFixture.names(editor).should contain("crate")
    HierarchyFixture.names(editor).should contain("floor")

    editor.run_command("scene.select_all").should be_true
    editor.selected_ids.size.should eq(before.size - 1)
  ensure
    editor.try &.close
  end

  it "hides and locks nodes in the scene view only, and keeps them with the layout" do
    path = File.join(Dir.tempdir, "garnet-hierarchy-#{Random::Secure.hex(6)}.json")
    editor = HierarchyFixture.editor(path)
    router = Garnet::UI::Router.new
    saved = editor.document.to_json
    HierarchyFixture.click(editor, router, "hide:rotor")
    editor.visibility.hidden?("rotor").should be_true
    presented = editor.prepare_frame(1260_f32, 820_f32)
    (presented.scene || fail "No scene view").draws.any? { |(id, _)| id == "rotor" }.should be_false
    # Hiding is editor state: the document, its preview and history are untouched.
    editor.document.to_json.should eq(saved)
    editor.document.can_undo?.should be_false
    editor.document.preview["rotor"][HierarchyFixture::S::Visibility]?.try(&.visible?).should_not be_false

    editor.select_node("crate")
    editor.run_command("scene.lock").should be_true
    editor.visibility.locked?("crate").should be_true
    frame = editor.frame(1260_f32, 820_f32)
    frame.find(test_id: "lock:crate").first[Garnet::UI::Semantics].label.should eq("Unlock Supply crate")

    # A click on the locked crate in the scene view goes through it.
    editor.set_tool(:select)
    editor.select_node(nil)
    presented = editor.prepare_frame(1260_f32, 820_f32)
    editor.viewport.present(presented)
    router.present(presented.frame)
    crate = editor.document.preview["crate"]
    world = Garnet::Scene.new.world_transform_3d(crate)
    projection = editor.viewport.projection || fail "No scene projection"
    x, y = projection.project(HierarchyFixture::V.new(world[0, 3], world[1, 3], world[2, 3])) || fail "The crate is off screen"
    bounds = editor.viewport.scene_bounds || fail "No scene bounds"
    router.move(bounds.x + x, bounds.y + y)
    router.down
    router.up
    editor.selection.should_not eq("crate")
    editor.close

    restored = HierarchyFixture.editor(path)
    restored.visibility.hidden?("rotor").should be_true
    restored.visibility.locked?("crate").should be_true
    restored.run_command("scene.show_all").should be_true
    restored.visibility.empty?.should be_true
    restored.close
  ensure
    router.try &.close
    path.try { |file| File.delete?(file) }
  end

  it "filters by component type and keeps the matches' ancestors" do
    editor = HierarchyFixture.editor
    editor.hierarchy_search("t:actions")
    shown = editor.frame(1260_f32, 820_f32)
    shown.find(test_id: "node:spin").size.should eq(1)
    shown.find(test_id: "node:hud").size.should eq(1)
    shown.find(test_id: "node:crate").should be_empty
    editor.hierarchy_search("t:mesh -crate")
    shown = editor.frame(1260_f32, 820_f32)
    shown.find(test_id: "node:floor").size.should eq(1)
    shown.find(test_id: "node:crate").should be_empty
  ensure
    editor.try &.close
  end

  it "reparents every selected node onto the row it is dragged to" do
    editor = HierarchyFixture.editor
    router = Garnet::UI::Router.new
    editor.select_nodes(%w[crate floor])
    frame = editor.frame(1260_f32, 820_f32)
    router.present(frame)
    from = frame.accessibility.find!(&.test_id.==("node:crate")).bounds
    to = frame.accessibility.find!(&.test_id.==("node:assembly")).bounds
    router.move(from.x + 10, from.y + from.height / 2)
    router.down
    router.move(to.x + 10, to.y + to.height / 2)
    router.up
    editor.frame(1260_f32, 820_f32)
    parents = editor.document.nodes.to_h { |node| {node.id, node.parent} }
    parents["crate"].should eq("assembly")
    parents["floor"].should eq("assembly")
    editor.document.undo.should be_true
    editor.document.nodes.find!(&.id.==("crate")).parent.should_not eq("assembly")
  ensure
    router.try &.close
    editor.try &.close
  end

  it "places dragged nodes before or after the row's edge, keeping their order" do
    editor = HierarchyFixture.editor
    router = Garnet::UI::Router.new
    siblings = ->(parent : String) { editor.document.nodes.select(&.parent.==(parent)).map(&.id) }
    before = siblings.call("workshop")
    editor.select_nodes(%w[floor crate])
    frame = editor.frame(1260_f32, 820_f32)
    router.present(frame)
    from = frame.accessibility.find!(&.test_id.==("node:crate")).bounds
    to = frame.accessibility.find!(&.test_id.==("node:camera")).bounds
    slot = editor.hierarchy_tree.drop_target(to.x + 4, to.y + 2) || fail "No row under the pointer"
    slot[1].should eq(Garnet::Editor::DropPlace::Before)
    router.move(from.x + 10, from.y + from.height / 2)
    router.down
    # The bottom edge of the camera's row: after it.
    router.move(to.x + 10, to.y + Garnet::Editor::HierarchyTree::ROW_HEIGHT - 2)
    router.up
    editor.frame(1260_f32, 820_f32)
    after = siblings.call("workshop")
    after.index!("floor").should eq(after.index!("camera") + 1)
    after.index!("crate").should eq(after.index!("floor") + 1)
    editor.document.nodes.find!(&.id.==("floor")).parent.should eq("workshop")
    editor.document.undo.should be_true
    siblings.call("workshop").should eq(before)
  ensure
    router.try &.close
    editor.try &.close
  end
end
