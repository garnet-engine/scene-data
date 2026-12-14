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
      restored.selection.should eq("lamp")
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

  it "offers Rebuild Editor when game code changes and resumes Preview after the restart" do
    root = SessionFixture.project
    font = SessionFixture.font
    editor = SessionFixture.editor(root, font)
    begin
      editor.check_game_sources.should be_false
      File.touch(File.join(root, "game.cr"), Time.utc + 5.seconds)
      editor.check_game_sources.should be_true
      editor.frame(1260_f32, 820_f32).find(test_id: "rebuild-editor").size.should eq(1)

      editor.play
      editor.frame(1260_f32, 820_f32)
      game = editor.viewport.game || fail "Preview isn't running"
      type = Garnet::Editor::Transform::TYPE
      moved = editor.registry.live_values(game["rotor"], type) || fail "Rotor has no live transform"
      moved["x"] = JSON::Any.new(6.5)
      editor.registry.write_live(game, "rotor", type, moved)
      editor.run_command("editor.rebuild").should be_true
      File.file?(File.join(root, ".garnet", "preview-resume.json")).should be_true
    ensure
      editor.close
    end

    restarted = SessionFixture.editor(root, font)
    begin
      restarted.resume_preview.should be_true
      game = restarted.viewport.game || fail "Preview didn't resume"
      restarted.registry.live_values(game["rotor"], Garnet::Editor::Transform::TYPE).try(&.["x"]?).should eq(JSON::Any.new(6.5))
      File.file?(File.join(root, ".garnet", "preview-resume.json")).should be_false
      restarted.resume_preview.should be_false
    ensure
      restarted.close
      FileUtils.rm_rf(root)
    end
  end

  it "keeps every Transform input visible in a proportional Inspector next to the workbench sidebar" do
    root = SessionFixture.project
    editor = SessionFixture.editor(root, SessionFixture.font)
    editor.select_node("crate")
    # Keep plugin panels registered by the full Workshop composition.
    layout = editor.docks.snapshot.as(Garnet::UI::DockSplitState)
    main = layout.second.as(Garnet::UI::DockSplitState)
    editor.docks.restore(Garnet::UI::DockSplitState.new(layout.first,
      Garnet::UI::DockSplitState.new(main.first, main.second, 0.775_f32), 0.114_f32))
    editor.install_sidebar(Garnet::UI::Widgets.panel, poll: -> { nil }, close: -> { nil })
    editor.frame(1800_f32, 880_f32)
    editor.show_sidebar(true)
    [1400_f32, 1200_f32, 1080_f32, 1800_f32].each do |width|
      frame = editor.frame(width, 880_f32)
      %w[x y z].each do |axis|
        id = "field:#{Garnet::Editor::Transform::TYPE}:#{axis}"
        node = frame.accessibility.find { |item| item.test_id == id } || fail("Missing #{axis} input at #{width}")
        node.bounds.width.should be_close(frame.box(node.entity).width, 0.1)
        node.bounds.width.should be >= 44_f32
      end
    end
  ensure
    editor.try &.close
    FileUtils.rm_rf(root) if root
  end

  it "sizes sidebars to Yoga minimum required width, prioritizes the viewport, and round trips workspace.json" do
    root = SessionFixture.project
    font = SessionFixture.font
    editor = SessionFixture.editor(root, font)
    begin
      editor.select_node("crate")
      narrow = editor.frame(1260_f32, 820_f32)
      hierarchy_narrow = narrow.elements.find! { |e| e[1] == Garnet::UI::DockLayout.panel_anchor(:hierarchy) }[3].width
      inspector_narrow = narrow.elements.find! { |e| e[1] == Garnet::UI::DockLayout.panel_anchor(:inspector) }[3].width
      scene_narrow = narrow.elements.find! { |e| e[1] == Garnet::UI::DockLayout.panel_anchor(:scene) }[3].width

      # Both sidebars take only what Yoga computes they need (non-zero, well below half width).
      hierarchy_narrow.should be > 100_f32
      inspector_narrow.should be > 150_f32
      scene_narrow.should be > hierarchy_narrow + inspector_narrow

      # Widening the window by 600px gives all 600px to the priority viewport; sidebars stay fixed at their Yoga width.
      wide = editor.frame(1860_f32, 820_f32)
      hierarchy_wide = wide.elements.find! { |e| e[1] == Garnet::UI::DockLayout.panel_anchor(:hierarchy) }[3].width
      inspector_wide = wide.elements.find! { |e| e[1] == Garnet::UI::DockLayout.panel_anchor(:inspector) }[3].width
      scene_wide = wide.elements.find! { |e| e[1] == Garnet::UI::DockLayout.panel_anchor(:scene) }[3].width

      hierarchy_wide.should be_close(hierarchy_narrow, 1_f32)
      inspector_wide.should be_close(inspector_narrow, 1_f32)
      scene_wide.should be_close(scene_narrow + 600_f32, 1_f32)
    ensure
      editor.close
    end

    # Restarting restores priority auto-sizing from workspace.json without locking to fixed ratios.
    restarted = SessionFixture.editor(root, font)
    begin
      snap = restarted.docks.snapshot.as(Garnet::UI::DockSplitState)
      snap.priority.should eq(Garnet::UI::SplitPriority::Second)
      snap.ratio.should be_nil
      inner = snap.second.as(Garnet::UI::DockSplitState)
      inner.priority.should eq(Garnet::UI::SplitPriority::First)
      inner.ratio.should be_nil
    ensure
      restarted.close
      FileUtils.rm_rf(root)
    end
  end
end
