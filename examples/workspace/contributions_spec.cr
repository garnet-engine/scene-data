require "spec"
require "file_utils"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "./workspace"

private alias E = Garnet::Editor
private alias D = Garnet::SceneData

module ContribFixture
  class_property pings = 0
  class_property marked : String? = nil
  class_property status : String? = "Ready"
  class_property? overlay_fails = false
  class_getter overlays = [] of String?
  class_getter opened = [] of String

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  SETTINGS = D::Schema.new("fixture.settings", 1,
    [D::Field.new("speed", :number, minimum: 0.0, maximum: 10.0, default: JSON::Any.new(2.0))],
    label: "Fixture", description: "Fixture tool settings")
end

@[E::Plugin(id: "fixture.contribution_commands")]
class ContribCommands < E::CommandPlugin
  def register(commands : E::Commands, context : E::Context) : Nil
    commands.register("fixture.ping", "Ping", category: "Fixture") { ContribFixture.pings += 1 }
    commands.register("fixture.mark", "Mark Entity", category: "Fixture") { ContribFixture.marked = context.selection.last? }
  end
end

@[E::Plugin(id: "fixture.workbench")]
class ContribWorkbench < E::WorkbenchPlugin
  def contribute(context : E::Context) : Nil
    contributions = context.contributions
    contributions.menu_item(:workspace, "fixture.ping", "Ping the fixture")
    contributions.menu_item(:entity, "fixture.mark")
    contributions.toolbar_item("fixture.ping", "Ping", mode: "scenes")
    contributions.status("fixture") { ContribFixture.status }
    contributions.overlay("fixture") { |overlay| ContribFixture.overlays << overlay.selected; nil }
    contributions.overlay("broken") { |_overlay| raise "boom" if ContribFixture.overlay_fails?; nil }
    contributions.open_with("scene", "Fixture Viewer") { |reference| ContribFixture.opened << reference; nil }
    contributions.settings_page("fixture", "Fixture", ContribFixture::SETTINGS)
    # A dial above the node: dragging it away sets the mesh's red channel.
    contributions.gizmo("fixture.dial", "workshop.mesh",
      draw: ->(gizmo : E::GizmoContext) {
        gizmo.handle("dial", gizmo.center + Garnet::Math::Vec3.new(0_f32, 1_f32, 0_f32) * gizmo.scale, 10_f32)
        nil
      },
      drag: ->(gizmo : E::GizmoContext, _handle : String, _start : Tuple(Float32, Float32)) {
        E::FieldDrag.new(gizmo.document, gizmo.id, "workshop.mesh", "r") do |point|
          gizmo.plane_point(point).try { |hit| ((hit - gizmo.center).length / (gizmo.scale * 4)).to_f64 }
        end.as(E::GizmoDrag?)
      })
  end
end

# A linked `.note` format with a setting and a thumbnail, for the asset browser.
module NoteFixture
  class_getter imports = [] of String
  IMPORTER = Garnet::Content::LoaderImporter(String).new("note", [".note"],
    settings_fields: [Garnet::Content::SettingField.new("loud", :boolean, JSON::Any.new(false), label: "Loud")],
    thumbnail: ->(_source : Garnet::Content::Source, _settings : JSON::Any) {
      Garnet::Graphics::Thumbnail.encode(Garnet::Graphics::Image.new(2, 2, Bytes.new(16, 200_u8))).as(Bytes?)
    }) do |source, _settings|
    text = source.open(&.gets_to_end)
    imports << text
    text
  end
end

Garnet::Content::Importer.register(NoteFixture::IMPORTER)

# A component with a field naming a note asset.
@[D::Component(id: "fixture.memo", version: 1, label: "Memo")]
struct MemoFixture < Garnet::Component
  include D::Authored

  @[D::Property(asset: "note")]
  getter note : String? = nil

  def initialize(@note = nil)
  end
end

private def frame(editor : E::Workspace) : Garnet::UI::Frame
  editor.frame(1260_f32, 820_f32)
end

# Clicks the single element with *test_id* (or *label* in *role*).
private def click(editor : E::Workspace, router : Garnet::UI::Router, *, test_id : String? = nil,
                  role : Garnet::UI::Role? = nil, label : String? = nil) : Garnet::UI::Frame
  shown = frame(editor)
  router.present(shown)
  matches = test_id ? shown.find(test_id: test_id) : shown.find(role: role, label: label)
  matches.size.should eq(1)
  router.activate(matches.first).should be_true
  frame(editor)
end

private def with_project(&)
  root = File.join(Dir.tempdir, "garnet-contrib-#{Random::Secure.hex(6)}")
  source = File.expand_path(".", __DIR__)
  Dir.mkdir_p(File.join(root, "scenes", "notes"))
  File.write(File.join(root, "scenes", "notes", "hello.note"), "hello")
  {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
  Dir.each_child(File.join(source, "scenes")) { |name| File.copy(File.join(source, "scenes", name), File.join(root, "scenes", name)) }
  font = ContribFixture.font
  factory = ->(_project : E::Project) do
    registry = WorkshopProject.registry(font, embedded_assets: false)
    registry.register(MemoFixture)
    registry
  end
  session = E::ProjectSession.new(E::Project.open(File.join(root, "garnet.project.json")), factory)
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
  yield editor, root
ensure
  editor.try &.close
  FileUtils.rm_rf(root) if root
end

describe Garnet::Editor::Context do
  it "reaches the editor's document, project, registry and selection" do
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ContribFixture.font, "workshop-unused.json")
    context = editor.mode_context
    context.workbench?.should be_true
    context.document.should be(editor.document)
    context.registry.schema?(E::Transform::TYPE).should_not be_nil
    context.session.should be_nil
    context.assets.should be_nil
    context.select(["rotor"])
    context.selection.should eq(["rotor"])
    editor.selection.should eq("rotor")
    context.setting("fixture", "speed").should eq(JSON::Any.new(2.0))

    headless = E::Context.new(E::Commands.new, E::PluginSet.new, E::Extensions.new, ContribFixture.font)
    headless.workbench?.should be_false
    expect_raises(Exception, /no workbench/) { headless.document }
  ensure
    editor.try &.close
  end
end

describe Garnet::Editor::Contributions do
  it "adds menu items, toolbar buttons, status text and overlays to the editor" do
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ContribFixture.font, "workshop-unused.json")
    router = Garnet::UI::Router.new

    # A toolbar button, shown in its mode only.
    click(editor, router, test_id: "toolbar:fixture.ping")
    ContribFixture.pings.should eq(1)
    editor.set_mode("code")
    frame(editor).find(test_id: "toolbar:fixture.ping").should be_empty
    editor.set_mode("scenes")

    # The More menu.
    click(editor, router, test_id: "workspace-actions")
    click(editor, router, role: :menu_item, label: "Ping the fixture")
    ContribFixture.pings.should eq(2)

    # The inspector's Actions menu for the selected entity.
    editor.select_node("rotor")
    click(editor, router, test_id: "entity-actions")
    click(editor, router, role: :menu_item, label: "Mark Entity")
    ContribFixture.marked.should eq("rotor")

    # Status text follows its source.
    frame(editor).find(label: "Ready").size.should eq(1)
    ContribFixture.status = "Baking 3 paths"
    shown = frame(editor)
    shown.find(label: "Ready").should be_empty
    shown.find(label: "Baking 3 paths").size.should eq(1)

    # Overlays draw over the scene view with the selection; a failing one is turned off.
    ContribFixture.overlays.clear
    frame(editor)
    ContribFixture.overlays.last?.should eq("rotor")
    ContribFixture.overlay_fails = true
    frame(editor)
    frame(editor)
    editor.log_buffer.entries.map(&.message).count(&.includes?("overlay broken failed")).should eq(1)
  ensure
    router.try &.close
    editor.try &.close
  end

  it "opens assets with contributed tools and keeps settings per project" do
    with_project do |editor, root|
      router = Garnet::UI::Router.new
      editor.inspect_asset("workshop.main")
      click(editor, router, test_id: "open-with:Fixture Viewer")
      ContribFixture.opened.should eq(["workshop.main"])

      editor.show_settings
      shown = frame(editor)
      shown.find(test_id: "field:settings:fixture:speed").size.should eq(1)
      context = editor.mode_context
      context.settings["fixture", "speed"] = JSON::Any.new(7.5)
      context.setting("fixture", "speed").should eq(JSON::Any.new(7.5))
      saved = JSON.parse(File.read(File.join(root, ".garnet", "settings.json")))
      saved["fixture"]["speed"].should eq(7.5)
      E::Settings.new(File.join(root, ".garnet", "settings.json"))["fixture", "speed"].should eq(JSON::Any.new(7.5))
      router.close
    end
  end

  it "edits a field through a plugin gizmo as one undoable edit" do
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, ContribFixture.font, "workshop-unused.json")
    editor.select_node("crate")
    editor.set_tool(:select)
    router = Garnet::UI::Router.new
    presented = editor.prepare_frame(1260_f32, 820_f32)
    editor.viewport.present(presented)
    router.present(presented.frame)
    scene = presented.scene || fail "The scene view was not painted"
    handle = scene.handles.find { |item| item.id == "dial" } || fail "The plugin gizmo drew no dial handle"
    handle.gizmo.should eq("fixture.dial")
    bounds = editor.viewport.scene_bounds || fail "The scene view has no bounds"
    red = -> { editor.document.property?("crate", "workshop.mesh", "r").try(&.as_f) || fail "No red value" }
    before = red.call
    x, y = bounds.x + handle.point[0], bounds.y + handle.point[1]
    router.move(x, y)
    router.down
    router.move(x, y - 20_f32)
    router.move(x, y - 40_f32)
    router.up
    after = red.call
    after.should_not eq(before)
    (0.0..1.0).includes?(after).should be_true
    editor.selection.should eq("crate")
    editor.document.undo.should be_true
    red.call.should eq(before)
    editor.document.can_undo?.should be_false
  ensure
    router.try &.close
    editor.try &.close
  end

  it "browses assets by folder with thumbnails and reimports when an import setting changes" do
    with_project do |editor, root|
      router = Garnet::UI::Router.new
      session = editor.session || fail "No project"
      note = session.database.entries("note").first
      shown = frame(editor)
      shown.find(test_id: "asset:#{note.reference}").should be_empty
      click(editor, router, test_id: "asset-folder:notes")
      shown = frame(editor)
      shown.find(test_id: "asset:#{note.reference}").size.should eq(1)
      # The shared thumbnail cache makes it in the background; the tile
      # shows the kind's initial until then.
      deadline = Time.instant + 10.seconds
      until frame(editor).find(test_id: "thumbnail:#{note.reference}").size == 1
        raise "The thumbnail was never made" if Time.instant > deadline
        sleep 5.milliseconds
      end
      editor.mode_context.thumbnails.state(session.database, note.reference).ready?.should be_true

      # Search uses the asset library's query language.
      editor.asset_search("kind:note")
      shown = frame(editor)
      shown.find(test_id: "asset:#{note.reference}").size.should eq(1)
      shown.find(test_id: "asset:workshop.main").should be_empty
      editor.asset_search("-kind:note in:notes")
      frame(editor).find(test_id: "asset:#{note.reference}").should be_empty
      editor.asset_search("colour:red")
      frame(editor).find(test_id: "asset-search-error").first[Garnet::UI::Semantics].label.to_s.should contain("Unknown search field")
      editor.asset_search("")

      click(editor, router, test_id: "asset-view")
      frame(editor).find(test_id: "thumbnail:#{note.reference}").should be_empty
      click(editor, router, test_id: "asset-view")

      click(editor, router, test_id: "asset:#{note.reference}")
      frame(editor).find(test_id: "field:import:#{note.reference}:loud").size.should eq(1)
      NoteFixture.imports.clear
      editor.update_import_setting(note.reference, NoteFixture::IMPORTER.settings_fields.first, JSON::Any.new(true))
      deadline = Time.instant + 10.seconds
      until editor.log_buffer.entries.any?(&.message.includes?("Refreshed project assets"))
        raise "The reimport did not finish" if Time.instant > deadline
        frame(editor)
        sleep 5.milliseconds
      end
      session.database.settings(note.reference)["loud"].as_bool.should be_true
      NoteFixture.imports.should contain("hello")
      sidecar = JSON.parse(File.read(File.join(root, "scenes", "notes", "hello.note#{Garnet::Content::AssetDatabase::SIDECAR}")))
      sidecar["settings"]["loud"].as_bool.should be_true
      router.close
    end
  end

  it "sets an asset field from a dragged Project asset and shows the field's asset in the Project dock" do
    with_project do |editor, _root|
      router = Garnet::UI::Router.new
      session = editor.session || fail "No project"
      note = session.database.entries("note").first
      editor.document.apply([D::Operation.add_component("crate", "fixture.memo", {} of String => JSON::Any)])
      editor.select_node("crate")
      # Tall enough to show the crate's whole inspector.
      press = ->(test_id : String) do
        shown = editor.frame(1260_f32, 1600_f32)
        router.present(shown)
        router.activate(shown.find(test_id: test_id).first).should be_true
      end
      press.call("asset-folder:notes")
      shown = editor.frame(1260_f32, 1600_f32)
      router.present(shown)
      from = shown.accessibility.find!(&.test_id.==("asset:#{note.reference}")).bounds
      field = shown.accessibility.find! { |node| node.label == "Note" }.bounds
      router.move(from.x + 4, from.y + 4)
      router.down
      router.move(field.x + 4, field.y + field.height / 2)
      router.up
      editor.frame(1260_f32, 1600_f32)
      editor.document.property?("crate", "fixture.memo", "note").should eq(JSON::Any.new(note.reference))
      editor.selection.should eq("crate")
      # The field names the asset by its file, not its GUID.
      editor.frame(1260_f32, 1600_f32).find(label: "hello.note").size.should eq(2)

      press.call("asset-folder:")
      editor.reveal_asset("missing")
      editor.revealed_asset.should be_nil
      press.call("show-asset:fixture.memo:note")
      editor.revealed_asset.should eq(note.reference)
      editor.selection.should eq("crate")
      editor.frame(1260_f32, 1600_f32).find(test_id: "asset:#{note.reference}").size.should eq(1)
      router.close
    end
  end

  it "rejects unknown menus and duplicates" do
    contributions = E::Contributions.new
    expect_raises(ArgumentError) { contributions.menu_item(:sidebar, "x") }
    contributions.status("a") { nil }
    expect_raises(ArgumentError) { contributions.status("a") { nil } }
    contributions.overlay("o") { |_overlay| nil }
    expect_raises(ArgumentError) { contributions.overlay("o") { |_overlay| nil } }
    draw = ->(_gizmo : E::GizmoContext) { nil }
    drag = ->(_gizmo : E::GizmoContext, _handle : String, _start : Tuple(Float32, Float32)) { nil.as(E::GizmoDrag?) }
    contributions.gizmo("g", nil, draw: draw, drag: drag)
    expect_raises(ArgumentError) { contributions.gizmo("g", nil, draw: draw, drag: drag) }
    expect_raises(ArgumentError) { contributions.gizmo(E::TransformGizmo::ID, nil, draw: draw, drag: drag) }
  end
end

describe Garnet::Editor::JobRunner do
  it "runs a mode's job through the context, shows it in the status bar and the Jobs popup, and cancels it" do
    with_project do |editor, _root|
      router = Garnet::UI::Router.new
      context = editor.mode_context
      context.jobs.should be(editor.job_runner)
      frame(editor).find(test_id: "status:editor.jobs").should be_empty

      results = [] of Int32
      quick = context.jobs.submit("Count crates", category: "bake") do |progress|
        progress.report(1.0, "counted")
        3
      end
      quick.on_success { |count| results << count }
      slow = context.jobs.submit("Simulate") do |progress|
        progress.report(0.5, "settling")
        until progress.cancelled?
          sleep 1.millisecond
        end
        progress.check!
      end
      editor.jobs_pending?.should be_true
      deadline = Time.instant + 5.seconds
      until quick.finished? && slow.message == "settling"
        raise "Timed out" if Time.instant > deadline
        frame(editor)
        sleep 1.millisecond
      end
      results.should eq([3])
      editor.console_messages.should contain("Finished Count crates")
      editor.jobs_status.should eq("Simulate 50% · settling")

      shown = click(editor, router, test_id: "status:editor.jobs")
      editor.jobs_popup_open?.should be_true
      shown.find(test_id: "jobs-popup").size.should eq(1)
      click(editor, router, test_id: "job-cancel:#{slow.id}")
      until slow.finished?
        raise "Timed out" if Time.instant > deadline
        frame(editor)
        sleep 1.millisecond
      end
      slow.state.cancelled?.should be_true
      editor.console_messages.should contain("Cancelled Simulate")
      frame(editor).find(test_id: "status:editor.jobs").should be_empty

      editor.run_command("jobs.clear_finished").should be_true
      editor.job_runner.jobs.reject { |job| editor.routine_job?(job) }.should be_empty
      editor.run_command("jobs.show").should be_true
      editor.jobs_popup_open?.should be_false
      editor.commands["jobs.cancel_all"].enabled?.should be_false
      router.close
    end
  end
end

describe Garnet::Editor::SandboxStage do
  it "opens a sandbox stage from the context that the editor advances every frame" do
    with_project do |editor, _root|
      context = editor.mode_context
      stage = context.open_sandbox
      editor.sandboxes.should eq([stage])
      marker = stage.place(id: "marker") { |draft, id| draft.append(id, "#{id}.tip") }
      stage.start
      stage.camera.should_not be_nil
      2.times { editor.frame(1260_f32, 820_f32, delta: 50.milliseconds) }
      stage.time.should be_close(0.1, 1e-9)
      (stage.instance || fail "not running")[marker]?.should_not be_nil
      view = context.sandbox_view(stage)
      view[Garnet::UI::Semantics].test_id.should eq("sandbox-view")

      # The user's scene is untouched.
      editor.document.nodes.map(&.id).should_not contain("marker")
      context.close_sandbox(stage)
      stage.running?.should be_false
      editor.sandboxes.should be_empty
    end
  end
end
