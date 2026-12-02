require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "file_utils"
require "./workspace"

module SessionFixture
  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  # The workshop project copied into a fresh temporary directory.
  def self.project : String
    root = File.join(Dir.tempdir, "garnet-session-#{Random::Secure.hex(6)}")
    source = File.expand_path(".", __DIR__)
    Dir.mkdir_p(File.join(root, "scenes"))
    {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
    Dir.each_child(File.join(source, "scenes")) { |name| File.copy(File.join(source, "scenes", name), File.join(root, "scenes", name)) }
    root
  end

  def self.editor(root : String, font : Garnet::Text::FontFamily) : Garnet::Editor::Workspace
    factory = ->(_project : Garnet::Editor::Project) { WorkshopProject.registry(font, embedded_assets: false) }
    session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(File.join(root, "garnet.project.json")), factory)
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, File.join(root, ".garnet", "workspace.json"),
      project_session: session)
    editor.frame(1260_f32, 820_f32)
    editor
  end
end

describe "the editor across restarts" do
  it "restores its open scenes, active scene, selection, mode and code files" do
    root = SessionFixture.project
    font = SessionFixture.font
    editor = SessionFixture.editor(root, font)
    begin
      editor.open_scene("workshop.beacon")
      editor.select_node("lamp")
      editor.code_pane.open_file(File.join(root, "game.cr"))
      editor.set_mode("code")
      editor.frame(1260_f32, 820_f32)
    ensure
      editor.close
    end
    saved = JSON.parse(File.read(File.join(root, ".garnet", "workspace.json")))["session"]
    saved["active"].should eq("workshop.beacon")
    saved["scenes"].as_a.map(&.as_s).sort!.should eq(%w[workshop.beacon workshop.main])

    restored = SessionFixture.editor(root, font)
    begin
      restored.session.try(&.active_id).should eq("workshop.main")
      restored.restore_session
      restored.session.try(&.active_id).should eq("workshop.beacon")
      restored.selection.get.should eq("lamp")
      restored.code_pane.open_paths.should contain(File.join(root, "game.cr"))
      restored.mode.should eq("code")
    ensure
      restored.close
    end

    # A scene named on the command line stays active.
    named = SessionFixture.editor(root, font)
    begin
      named.restore_session(activate: false)
      named.session.try(&.scene_ids.sort!).should eq(%w[workshop.beacon workshop.main])
      named.session.try(&.active_id).should eq("workshop.main")
    ensure
      named.close
      FileUtils.rm_rf(root)
    end
  end

  it "saves and asks to be rebuilt, and shows why the last good build is running" do
    root = SessionFixture.project
    editor = SessionFixture.editor(root, SessionFixture.font)
    begin
      editor.document.apply(Garnet::SceneData::Operation.rename("crate", "Big crate"))
      editor.restart_requested?.should be_false
      editor.run_command("editor.rebuild").should be_true
      editor.restart_requested?.should be_true
      editor.session.try(&.active.dirty?).should be_false

      log = File.join(root, ".garnet", "editor-build-errors.log")
      File.write(log, "In plugins/broken.cr:3:5\n\nError: undefined method 'nope'\n")
      editor.show_build_errors(log)
      messages = editor.log_buffer.entries.map(&.message)
      messages.should contain("In plugins/broken.cr:3:5")
      messages.should contain("Error: undefined method 'nope'")
      messages.any?(&.includes?("last good build")).should be_true
    ensure
      editor.close
      FileUtils.rm_rf(root)
    end
  end
end
