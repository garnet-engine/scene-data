require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "file_utils"
require "./workspace"

module MultiSceneFixture
  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end
end

# The workshop project copied into a temporary directory, with two scenes open.
private def with_two_scenes(&)
  root = File.join(Dir.tempdir, "garnet-multi-#{Random::Secure.hex(6)}")
  source = File.expand_path(".", __DIR__)
  Dir.mkdir_p(File.join(root, "scenes"))
  {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
  Dir.each_child(File.join(source, "scenes")) { |name| File.copy(File.join(source, "scenes", name), File.join(root, "scenes", name)) }
  font = MultiSceneFixture.font
  factory = ->(_project : Garnet::Editor::Project) { WorkshopProject.registry(font, embedded_assets: false) }
  session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(File.join(root, "garnet.project.json")), factory)
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
  editor.open_scene("workshop.beacon")
  editor.open_scene("workshop.main")
  editor.frame(1260_f32, 820_f32)
  yield editor, session
ensure
  editor.try &.close
  FileUtils.rm_rf(root) if root
end

describe "several open scenes in one hierarchy" do
  it "lists every open scene and edits a node of another scene from it" do
    with_two_scenes do |editor, session|
      router = Garnet::UI::Router.new
      frame = editor.frame(1260_f32, 820_f32)
      frame.find(test_id: "scene-section:workshop.main").size.should eq(1)
      frame.find(test_id: "scene-section:workshop.beacon").size.should eq(1)
      frame.find(test_id: "scene-node:workshop.beacon:lamp").size.should eq(1)

      router.present(frame)
      router.activate(frame.find(test_id: "scene-node:workshop.beacon:lamp").first).should be_true
      editor.frame(1260_f32, 820_f32)
      session.active_id.should eq("workshop.beacon")
      editor.selection.should eq("lamp")
      editor.document.apply(Garnet::SceneData::Operation.rename("lamp", "Bright lamp"))
      frame = editor.frame(1260_f32, 820_f32)
      frame.find(test_id: "scene-node:workshop.main:crate").size.should eq(1)

      router.present(frame)
      router.activate(frame.find(test_id: "scene-node:workshop.main:crate").first).should be_true
      editor.frame(1260_f32, 820_f32)
      session.active_id.should eq("workshop.main")
      editor.selection.should eq("crate")
      editor.document.apply(Garnet::SceneData::Operation.rename("crate", "Big crate"))
      session["workshop.beacon"].dirty?.should be_true
      session["workshop.main"].dirty?.should be_true
      frame = editor.frame(1260_f32, 820_f32)
      frame.find(label: "workshop.beacon *").should_not be_empty

      router.present(frame)
      router.activate(frame.find(test_id: "scene-section:workshop.beacon").first).should be_true
      editor.frame(1260_f32, 820_f32).find(test_id: "scene-node:workshop.beacon:lamp").should be_empty
      editor.run_command("workspace.save_all").should be_true
      session["workshop.beacon"].dirty?.should be_false
      router.close
    end
  end
end

describe "multi-document transactions in the editor" do
  it "undoes a transaction across scenes from either scene's Undo, and falls back once one changes" do
    with_two_scenes do |editor, session|
      parts = [
        Garnet::Editor::TransactionPart.new("workshop.main", [JSON.parse(Garnet::SceneData::Operation.rename("crate", "Beacon crate").to_json)]),
        Garnet::Editor::TransactionPart.new("workshop.beacon", [JSON.parse(Garnet::SceneData::Operation.rename("lamp", "Crate lamp").to_json)]),
      ]
      name = ->(scene : String, id : String) { session.scene(scene).document.nodes.find!(&.id.==(id)).name }
      editor.transact("Link crate and lamp", parts)
      {name.call("workshop.main", "crate"), name.call("workshop.beacon", "lamp")}.should eq({"Beacon crate", "Crate lamp"})
      editor.history_target.should eq("workshop.main")
      editor.console_messages.last.should contain("Link crate and lamp")

      editor.run_command("workspace.undo").should be_true
      name.call("workshop.main", "crate").should_not eq("Beacon crate")
      name.call("workshop.beacon", "lamp").should_not eq("Crate lamp")
      editor.run_command("workspace.redo").should be_true
      {name.call("workshop.main", "crate"), name.call("workshop.beacon", "lamp")}.should eq({"Beacon crate", "Crate lamp"})

      # An edit of its own in the beacon scene: Undo there acts on that edit.
      # The scene is then back where the transaction left it, so the
      # transaction still undoes as a whole.
      editor.open_scene("workshop.beacon")
      editor.document.apply(Garnet::SceneData::Operation.rename("lamp", "Lone lamp"))
      editor.run_command("workspace.undo").should be_true
      name.call("workshop.beacon", "lamp").should eq("Crate lamp")
      name.call("workshop.main", "crate").should eq("Beacon crate")
      editor.commands["transaction.undo"].enabled?.should be_true
      editor.undo_transaction.try(&.label).should eq("Link crate and lamp")
      name.call("workshop.main", "crate").should_not eq("Beacon crate")
      name.call("workshop.beacon", "lamp").should_not eq("Crate lamp")
      editor.redo_transaction.try(&.label).should eq("Link crate and lamp")

      # An edit that stays: the transaction can no longer be undone as a whole.
      editor.document.apply(Garnet::SceneData::Operation.rename("lamp", "Lone lamp"))
      expect_raises(Garnet::SceneData::Error, /changed since/) { editor.undo_transaction }
      editor.commands["transaction.undo"].enabled?.should be_false
    end
  end
  it "undoes and redoes older transactions in order from the editor's Undo" do
    with_two_scenes do |editor, session|
      name = ->(scene : String, id : String) { session.scene(scene).document.nodes.find!(&.id.==(id)).name }
      rename = ->(scene : String, id : String, value : String) do
        Garnet::Editor::TransactionPart.new(scene, [JSON.parse(Garnet::SceneData::Operation.rename(id, value).to_json)])
      end
      before = {name.call("workshop.main", "crate"), name.call("workshop.beacon", "lamp")}
      editor.transact("Link", [rename.call("workshop.main", "crate", "Linked crate"), rename.call("workshop.beacon", "lamp", "Linked lamp")])
      editor.transact("Relabel", [rename.call("workshop.main", "crate", "Labelled crate"), rename.call("workshop.beacon", "lamp", "Labelled lamp")])
      editor.history_target.should eq("workshop.main")

      editor.run_command("workspace.undo").should be_true
      {name.call("workshop.main", "crate"), name.call("workshop.beacon", "lamp")}.should eq({"Linked crate", "Linked lamp"})
      editor.run_command("workspace.undo").should be_true
      {name.call("workshop.main", "crate"), name.call("workshop.beacon", "lamp")}.should eq(before)
      session.transactions.last_undo.should be_nil

      editor.run_command("workspace.redo").should be_true
      editor.run_command("workspace.redo").should be_true
      {name.call("workshop.main", "crate"), name.call("workshop.beacon", "lamp")}.should eq({"Labelled crate", "Labelled lamp"})
      session.transactions.last_redo.should be_nil
    end
  end
end
