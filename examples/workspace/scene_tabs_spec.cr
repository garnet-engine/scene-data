require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "file_utils"
require "./workspace"

module SceneTabsFixture
  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.click(editor, router, test_id : String) : Garnet::UI::Frame
    frame = editor.frame(1260_f32, 820_f32)
    router.present(frame)
    found = frame.find(test_id: test_id)
    raise "No #{test_id} in the editor" if found.empty?
    router.activate(found.first).should be_true
    editor.frame(1260_f32, 820_f32)
  end

  # The workshop project copied into a temporary directory and opened.
  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-tabs-#{Random::Secure.hex(6)}")
    source = File.expand_path(".", __DIR__)
    Dir.mkdir_p(File.join(root, "scenes"))
    {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
    Dir.each_child(File.join(source, "scenes")) { |name| File.copy(File.join(source, "scenes", name), File.join(root, "scenes", name)) }
    font = self.font
    factory = ->(_project : Garnet::Editor::Project) { WorkshopProject.registry(font, embedded_assets: false) }
    session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(File.join(root, "garnet.project.json")), factory)
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
    yield editor, session
  ensure
    editor.try &.close
    FileUtils.rm_rf(root) if root
  end
end

describe "scene tabs" do
  it "shows open scenes as tabs with unsaved markers, switches, saves all and closes" do
    SceneTabsFixture.with_project do |editor, session|
      router = Garnet::UI::Router.new
      frame = editor.frame(1260_f32, 820_f32)
      frame.find(test_id: "document-tab:workshop.main").size.should eq(1)
      # A lone scene can't be closed.
      frame.find(test_id: "close-tab:workshop.main").should be_empty
      editor.run_command("scene.close").should be_false

      editor.open_scene("workshop.beacon")
      editor.document.apply(Garnet::SceneData::Operation.rename("lamp", "Bright lamp"))
      frame = editor.frame(1260_f32, 820_f32)
      frame.find(test_id: "document-tab:workshop.beacon").first[Garnet::UI::Semantics].label.should eq("workshop.beacon (unsaved)")
      frame.find(test_id: "document-tab:workshop.main").first[Garnet::UI::Semantics].label.should eq("workshop.main")

      SceneTabsFixture.click(editor, router, "document-tab:workshop.main")
      session.active_id.should eq("workshop.main")
      editor.run_command("scene.next_tab").should be_true
      session.active_id.should eq("workshop.beacon")

      # Closing a scene with unsaved changes keeps it open and says why.
      SceneTabsFixture.click(editor, router, "close-tab:workshop.beacon")
      session.scene_ids.should contain("workshop.beacon")
      editor.log_buffer.entries.last.message.should contain("Save workshop.beacon")

      editor.run_command("workspace.save_all").should be_true
      session["workshop.beacon"].dirty?.should be_false
      frame = editor.frame(1260_f32, 820_f32)
      frame.find(test_id: "document-tab:workshop.beacon").first[Garnet::UI::Semantics].label.should eq("workshop.beacon")
      SceneTabsFixture.click(editor, router, "close-tab:workshop.beacon")
      session.scene_ids.should eq(["workshop.main"])
      session.active_id.should eq("workshop.main")
      editor.document.nodes.map(&.id).should contain("signal")
      editor.frame(1260_f32, 820_f32).find(test_id: "document-tab:workshop.beacon").should be_empty
      router.close
    end
  end
end
