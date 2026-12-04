require "spec"
require "file_utils"
require "uuid"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/editor/workspace"

module DocumentTargetSpec
  alias E = Garnet::Editor
  alias U = Garnet::UI

  MATERIAL = <<-JSON
    {"version": 1, "schema": "garnet.material_asset", "schema_version": 1,
     "value": {"tint": [0.2, 0.4, 0.9, 1.0], "cutoff": 0.5}}
    JSON

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  # A project with one scene and one material, `mat.crate`.
  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-document-target-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(root, "assets", "materials"))
    File.write(File.join(root, "garnet.project.json"), {
      "schema" => 1, "name" => "Targets", "app_id" => "org.example.targets", "executable" => "Targets",
      "entry" => "game.cr", "assets" => {"roots" => ["assets"]}, "scenes" => {"paths" => [] of String, "start" => "level"},
      "targets" => {"desktop" => {"platform" => "desktop", "backend" => "gl"}},
    }.to_json)
    File.write(File.join(root, "game.cr"), %q(puts "ok"))
    File.write(File.join(root, "assets", "level.json"), %({"version":1,"root":{"id":"level"}}))
    File.write(File.join(root, "assets", "level.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "scene", id: "level", settings: {} of String => String}.to_json)
    File.write(File.join(root, "assets", "materials", "crate.material.json"), MATERIAL)
    File.write(File.join(root, "assets", "materials", "crate.material.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "material", id: "mat.crate", settings: {} of String => String}.to_json)
    factory = ->(_project : E::Project) do
      registry = Garnet::SceneData::Registry.new
      Garnet::SceneData::MaterialAssets.register(registry)
      registry
    end
    project = E::Project.open(root)
    plugins = E::PluginSet.discover
    session = E::ProjectSession.new(project, factory, documents: plugins.document_registry)
    yield session, plugins
  ensure
    FileUtils.rm_rf(root) if root
  end

  def self.cutoff(session : E::ProjectSession) : Float64?
    session.data("mat.crate").document.values["cutoff"]?.try(&.as_f)
  end

  def self.find(entity : Garnet::Entity, test_id : String) : Garnet::Entity?
    return entity if entity[U::Semantics]?.try(&.test_id) == test_id
    entity.children.each { |child| find(child, test_id).try { |found| return found } }
    nil
  end
end

describe Garnet::Editor::DocumentTarget do
  it "binds a widget to a document field, writing through undoable session transactions" do
    DocumentTargetSpec.with_project do |session, _|
      world = Garnet::World.new
      slider = Garnet::UI::Widgets.slider
      world.adopt(slider)
      target = Garnet::Editor::DocumentTarget.data_number(session, "mat.crate", "cutoff")
      slider << Garnet::UI::Bind.value(Garnet::UI::Amount, target)

      Garnet::UI::BindingSystem.run(world)
      slider[Garnet::UI::Amount].value.should eq(0.5_f32)
      # Nothing changed: the sync compares revisions and reads nothing.
      slider[Garnet::UI::Bind].sync(slider).should be_false

      # Widget -> document, as one transaction in the document's history.
      slider << Garnet::UI::Amount.new(0.25_f32)
      Garnet::UI::BindingSystem.run(world)
      DocumentTargetSpec.cutoff(session).should eq(0.25)
      session.transactions.undo_entries.size.should eq(1)
      session.data("mat.crate").document.can_undo?.should be_true

      # Document -> widget: undo shows in the slider.
      session.transactions.undo.should_not be_nil
      DocumentTargetSpec.cutoff(session).should eq(0.5)
      Garnet::UI::BindingSystem.run(world)
      slider[Garnet::UI::Amount].value.should eq(0.5_f32)

      # Another client's edit (an agent over MCP) shows too.
      session.transact("Agent edit", [Garnet::Editor::TransactionPart.new("mat.crate",
        [JSON.parse(%({"op": "set", "key": "cutoff", "value": 0.8}))])])
      Garnet::UI::BindingSystem.run(world)
      slider[Garnet::UI::Amount].value.should be_close(0.8_f32, 0.0001)
    end
  end

  it "collapses the writes of one gesture into one undo step" do
    DocumentTargetSpec.with_project do |session, _|
      world = Garnet::World.new
      slider = Garnet::UI::Widgets.slider
      world.adopt(slider)
      held = false
      target = Garnet::Editor::DocumentTarget.data_number(session, "mat.crate", "cutoff", gesture: -> { held })
      slider << Garnet::UI::Bind.value(Garnet::UI::Amount, target)
      Garnet::UI::BindingSystem.run(world)

      held = true
      {0.4_f32, 0.3_f32, 0.2_f32}.each do |value|
        slider << Garnet::UI::Amount.new(value)
        Garnet::UI::BindingSystem.run(world)
      end
      held = false
      # The release's last value joins the gesture too.
      slider << Garnet::UI::Amount.new(0.1_f32)
      Garnet::UI::BindingSystem.run(world)
      (DocumentTargetSpec.cutoff(session) || fail "No cutoff").should be_close(0.1, 0.0001)
      session.transactions.undo_entries.size.should eq(1)

      # A later edit is a step of its own.
      Garnet::UI::BindingSystem.run(world)
      slider << Garnet::UI::Amount.new(0.9_f32)
      Garnet::UI::BindingSystem.run(world)
      session.transactions.undo_entries.size.should eq(2)

      # One document undo step per gesture, too.
      document = session.data("mat.crate").document
      document.undo.should be_true
      (DocumentTargetSpec.cutoff(session) || fail "No cutoff").should be_close(0.1, 0.0001)
      document.undo.should be_true
      DocumentTargetSpec.cutoff(session).should eq(0.5)
      document.can_undo?.should be_false
    end
  end

  it "drives Preview's material from a Materials inspector slider, and undo moves the slider back" do
    DocumentTargetSpec.with_project do |session, plugins|
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, DocumentTargetSpec.font, session.active.path,
        project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1200_f32, 800_f32)
        editor.play
        editor.frame(1200_f32, 800_f32)
        preview = editor.viewport.game.try(&.root.world) || fail "Preview isn't running"
        library = preview.resource(Garnet::Scene::MaterialLibrary3D)
        library.should be(editor.material_library)
        library["mat.crate"]?.should_not(be_nil).cutoff.should eq(0.5_f32)

        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_material("mat.crate")
        editor.frame(1200_f32, 800_f32)
        frame = editor.frame(1200_f32, 800_f32)
        router.present(frame)
        slider = DocumentTargetSpec.find(mode.view, "materials-slider:cutoff") || fail "No cutoff slider"
        slider[Garnet::UI::Amount].value.should eq(0.5_f32)
        box = frame.accessibility.find! { |node| node.test_id == "materials-slider:cutoff" }.bounds

        # Drag the slider from 50% to 20% in steps, as a user would.
        y = box.y + box.height / 2
        router.move(box.x + box.width * 0.5_f32, y)
        router.down
        {0.4_f32, 0.3_f32, 0.2_f32}.each do |fraction|
          router.move(box.x + box.width * fraction, y)
          router.present(editor.frame(1200_f32, 800_f32))
        end
        router.up
        editor.frame(1200_f32, 800_f32)
        editor.frame(1200_f32, 800_f32)

        (DocumentTargetSpec.cutoff(session) || fail "No cutoff").should be_close(0.2, 0.01)
        session.transactions.undo_entries.size.should eq(1)
        # The edit reached the material Preview's World draws with.
        library["mat.crate"]?.should_not(be_nil).cutoff.should be_close(0.2_f32, 0.01)
        mode.last_origins["cutoff"].should eq("override")

        # Undo the drag: the document, Preview's material and the slider follow.
        session.transactions.undo.should_not be_nil
        editor.frame(1200_f32, 800_f32)
        editor.frame(1200_f32, 800_f32)
        DocumentTargetSpec.cutoff(session).should eq(0.5)
        library["mat.crate"]?.should_not(be_nil).cutoff.should eq(0.5_f32)
        same = DocumentTargetSpec.find(mode.view, "materials-slider:cutoff") || fail "No cutoff slider"
        same.should be(slider) # bound in place, not rebuilt
        slider[Garnet::UI::Amount].value.should eq(0.5_f32)
      ensure
        router.close
        editor.close
      end
    end
  end
  it "steps the Materials inspector's texture UV set through whole sets" do
    DocumentTargetSpec.with_project do |session, plugins|
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, DocumentTargetSpec.font, session.active.path,
        project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1200_f32, 800_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_material("mat.crate")
        editor.frame(1200_f32, 800_f32)
        frame = editor.frame(1200_f32, 800_f32)
        router.present(frame)
        slider = DocumentTargetSpec.find(mode.view, "materials-slider:uv_set") || fail "No UV set slider"
        slider[Garnet::UI::Amount].value.should eq(0_f32)
        box = frame.accessibility.find! { |node| node.test_id == "materials-slider:uv_set" }.bounds

        # Dragging part way lands on the nearest whole set.
        y = box.y + box.height / 2
        router.move(box.x + 2, y)
        router.down
        router.move(box.x + box.width * 0.62_f32, y)
        router.present(editor.frame(1200_f32, 800_f32))
        router.up
        editor.frame(1200_f32, 800_f32)
        editor.frame(1200_f32, 800_f32)

        stored = session.data("mat.crate").document.values["uv_set"]? || fail "No UV set"
        (stored.as_f? || stored.as_i64?.try(&.to_f64)).should eq(2.0)
        mode.last_origins["uv_set"].should eq("override")
        editor.material_library["mat.crate"]?.should_not(be_nil).uv_set.should eq(2)

        # Extracted materials keep the set they sample.
        values = Garnet::Editor::Workspace.material_values(Garnet::Graphics::Material3D.new(uv_set: 1))
        values["uv_set"]?.should eq(JSON::Any.new(1_i64))
        Garnet::Editor::Workspace.material_values(Garnet::Graphics::Material3D.new).has_key?("uv_set").should be_false
      ensure
        router.close
        editor.close
      end
    end
  end

  it "renders the Materials preview smaller and paced while a slider is held, and in full on release" do
    DocumentTargetSpec.with_project do |session, plugins|
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, DocumentTargetSpec.font, session.active.path,
        project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1200_f32, 800_f32)
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        now = 0.seconds
        mode.clock = -> { now }
        editor.run_command("workspace.mode.materials")
        mode.open_material("mat.crate")
        editor.frame(1200_f32, 800_f32)
        frame = editor.frame(1200_f32, 800_f32)
        router.present(frame)
        mode.preview_image.should_not(be_nil).width.should eq(Garnet::Editor::MaterialsMode::PREVIEW_SIZE)
        renders = mode.preview_renders
        editor.frame(1200_f32, 800_f32)
        mode.preview_renders.should eq(renders) # nothing changed, nothing rendered

        box = frame.accessibility.find! { |node| node.test_id == "materials-slider:cutoff" }.bounds
        y = box.y + box.height / 2
        router.move(box.x + box.width * 0.5_f32, y)
        router.down
        # Twelve frames of dragging, 30 ms apart: each one edits the document.
        revisions = [] of UInt64
        12.times do |step|
          now += 30.milliseconds
          router.move(box.x + box.width * (0.48_f32 - step * 0.02_f32), y)
          router.present(editor.frame(1200_f32, 800_f32))
          revisions << session.data("mat.crate").document.revision
          mode.dragging?.should be_true
        end
        revisions.uniq.size.should be >= 10
        dragged = mode.preview_renders - renders
        dragged.should be >= 2
        dragged.should be <= 4 # 360 ms at most once per 100 ms
        mode.preview_image.should_not(be_nil).width.should eq(Garnet::Editor::MaterialsMode::DRAG_PREVIEW_SIZE)

        # The release renders the final material in full, once.
        router.up
        now += 10.milliseconds
        editor.frame(1200_f32, 800_f32)
        editor.frame(1200_f32, 800_f32)
        mode.dragging?.should be_false
        mode.preview_image.should_not(be_nil).width.should eq(Garnet::Editor::MaterialsMode::PREVIEW_SIZE)
        settled = mode.preview_renders
        editor.frame(1200_f32, 800_f32)
        mode.preview_renders.should eq(settled)
        (DocumentTargetSpec.cutoff(session) || fail "No cutoff").should be_close(0.26, 0.03)
        session.transactions.undo_entries.size.should eq(1)
      ensure
        router.close
        editor.close
      end
    end
  end
end
