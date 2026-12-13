require "spec"
require "file_utils"
require "uuid"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/standard_3d"
require "../src/garnet-scene-data/editor/workspace"

private module LayoutPersistenceFixture
  alias D = Garnet::SceneData
  alias E = Garnet::Editor
  alias U = Garnet::UI

  struct MockModel < Garnet::Component
    getter asset : String

    def initialize(@asset : String)
    end
  end

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.registry_with_components : D::Registry
    registry = D::Registry.new
    D::Standard3D.register(registry)
    schema = D::Schema.new(
      "test.model", 1,
      [
        D::Field.new("asset", :asset, label: "Model Asset", reference_type: "model"),
        D::Field.new("material", :asset, label: "Material", reference_type: "material"),
        D::Field.new("shape", :enum, default: JSON::Any.new("box"), label: "Shape",
          options: %w[box sphere capsule cylinder cone convex_hull triangle_mesh]),
        D::Field.new("cast_shadow", :boolean, default: JSON::Any.new(true), label: "Cast Shadow"),
      ],
      description: "Renders a static or skinned 3D glTF model asset with PBR materials and automatic LOD support across wide viewports.",
    )
    registry.register(schema, MockModel) { |fields| MockModel.new(fields.text("asset")) }
    registry.asset("meshes/arch_med_townhouse_plaza_highres.glb", "model")
    7.times { |i| registry.asset("meshes/prop_variant_#{i}.glb", "model") }
    registry.asset("tideweave.materials.sun_bleached_wood", "material")
    registry.asset("tideweave.materials.weathered_wood", "material")
    registry.asset("tideweave.materials.coastal_limestone", "material")
    registry
  end

  def self.setup_project : String
    root = File.join(Dir.tempdir, "garnet-layout-persist-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(root, "assets", "scenes"))
    Dir.mkdir_p(File.join(root, "assets", "textures"))
    File.write(File.join(root, "garnet.project.json"), <<-JSON)
      {
        "schema": 1,
        "name": "Layout Persistence Test",
        "app_id": "org.example.layoutpersist",
        "executable": "LayoutPersistTest",
        "entry": "game.cr",
        "assets": {"roots": ["assets"]},
        "scenes": {"paths": ["assets/scenes/main.json"], "start": "main"},
        "targets": {"desktop": {"platform": "desktop", "backend": "gl"}}
      }
      JSON
    File.write(File.join(root, "game.cr"), %q(puts "ok"))
    File.write(File.join(root, "assets", "scenes", "main.json"), <<-JSON)
      {
        "version": 1,
        "root": {
          "id": "main",
          "name": "Main",
          "children": [
            {
              "id": "bench_beach",
              "name": "Bench Beach",
              "components": [
                {"type": "#{E::Transform::TYPE}", "version": 1, "values": {"x": 1.0, "y": 2.0, "z": 3.0}},
                {"type": "test.model", "version": 1, "values": {"asset": "meshes/arch_med_townhouse_plaza_highres.glb", "material": "tideweave.materials.weathered_wood", "shape": "cylinder", "cast_shadow": true}}
              ]
            }
          ]
        }
      }
      JSON
    File.write(File.join(root, "assets", "scenes", "main.json.garnet.json"),
      {guid: UUID.random.to_s, kind: "scene", id: "main", settings: {} of String => String}.to_json)
    File.write(File.join(root, "assets", "textures", "crate.png"), Bytes.new(64, 0x7f_u8))
    File.write(File.join(root, "assets", "textures", "crate.png.garnet.json"),
      {guid: UUID.random.to_s, kind: "texture", id: "tex.crate", settings: {} of String => String}.to_json)
    root
  end

  def self.find_named_in(node : Garnet::Entity, target : String) : Garnet::Entity?
    return node if node[Garnet::Name]?.try(&.value) == target
    node.children.each do |child|
      if found = find_named_in(child, target)
        return found
      end
    end
    nil
  end

  def self.panel_box(editor : E::Workspace, frame : U::Frame, id : Symbol)
    anchor = U::DockLayout.panel_anchor(id)
    found = find_named_in(editor.docks.entity, anchor) || raise "Missing dock panel #{id}"
    frame.box(found)
  end

  def self.open_workspace(root : String, layout_path : String) : Tuple(E::Workspace, E::PluginSet)
    project = E::Project.open(root)
    plugins = E::PluginSet.discover
    factory = ->(_p : E::Project) { registry_with_components }
    session = E::ProjectSession.new(project, factory, documents: plugins.document_registry)
    editor = E::Workspace.new(session.active.document.to_json, font, session.active.path,
      layout_path: layout_path, project_session: session, plugins: plugins)
    {editor, plugins}
  end
end

describe "Garnet::Editor::Workspace layout persistence and Yoga sidebar constraints" do
  it "persists pixel sizes and collapsed state for surrounding panels across all modes" do
    root = LayoutPersistenceFixture.setup_project
    layout_path = File.join(root, ".garnet", "workspace.json")
    begin
      editor, plugins = LayoutPersistenceFixture.open_workspace(root, layout_path)
      editor.frame(1440_f32, 900_f32)

      # 1. Scenes mode: customize Hierarchy (left), Inspector (right), and bottom drawer extents + collapse.
      editor.docks.restore(Garnet::UI::DockSplitState.new(
        Garnet::UI::DockStackState.new([:hierarchy], :hierarchy, collapsed: true),
        Garnet::UI::DockSplitState.new(
          Garnet::UI::DockSplitState.new(
            Garnet::UI::DockStackState.new([:scene, :game], :scene),
            Garnet::UI::DockStackState.new([:palette, :project, :console, :runtime, :diagnostics], :console, collapsed: true),
            vertical: true, priority: :first, extent: 275_f32,
          ),
          Garnet::UI::DockStackState.new([:inspector], :inspector),
          priority: :first, extent: 380_f32,
        ),
        priority: :second, extent: 250_f32,
      ))

      # 2. Code mode: customize left & right sidebars + collapse states.
      editor.code_workspace << Garnet::UI::SplitExtent.new(280_f32)
      editor.code_body << Garnet::UI::SplitExtent.new(360_f32)
      editor.file_navigator.entity << Garnet::UI::Collapsed.new
      editor.code_pane.set_side_panel_open(true)

      # 3. Assets mode: customize folders & inspector extents + collapsed state.
      assets_mode = plugins.mode("assets").mode.as(Garnet::Editor::AssetsMode)
      assets_mode.restore_layout_state(JSON.parse(<<-JSON))
        {
          "first": {"panels": ["folders"], "active": "folders", "collapsed": true},
          "second": {
            "first": {"panels": ["browser"], "active": "browser", "collapsed": false},
            "second": {"panels": ["inspector"], "active": "inspector", "collapsed": false},
            "vertical": false,
            "priority": "first",
            "extent": 350.0
          },
          "vertical": false,
          "priority": "second",
          "extent": 240.0
        }
        JSON

      # 4. Profiler mode: customize left sidebar & bottom detail extents + collapsed state.
      profiler_mode = plugins.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
      profiler_mode.restore_layout_state(JSON.parse(<<-JSON))
        {
          "sidebar_extent": 295.0,
          "sidebar_collapsed": true,
          "detail_extent": 310.0
        }
        JSON

      editor.frame(1440_f32, 900_f32)
      editor.close

      File.exists?(layout_path).should be_true
      saved = JSON.parse(File.read(layout_path))
      saved["docks"]["extent"].as_f.should be_close(250.0, 0.5)
      saved["docks"]["first"]["collapsed"].as_bool.should be_true
      saved["docks"]["second"]["extent"].as_f.should be_close(380.0, 0.5)
      saved["docks"]["second"]["first"]["extent"].as_f.should be_close(275.0, 0.5)
      saved["docks"]["second"]["first"]["second"]["collapsed"].as_bool.should be_true
      saved["code_layout"]["left_extent"].as_f.should be_close(280.0, 0.5)
      saved["code_layout"]["right_extent"].as_f.should be_close(360.0, 0.5)
      saved["code_layout"]["left_collapsed"].as_bool.should be_true
      saved["code_layout"]["right_collapsed"].as_bool.should be_false
      saved["modes_layout"]["assets"]["extent"].as_f.should be_close(240.0, 0.5)
      saved["modes_layout"]["assets"]["first"]["collapsed"].as_bool.should be_true
      saved["modes_layout"]["assets"]["second"]["extent"].as_f.should be_close(350.0, 0.5)
      saved["modes_layout"]["profiler"]["sidebar_extent"].as_f.should be_close(295.0, 0.5)
      saved["modes_layout"]["profiler"]["sidebar_collapsed"].as_bool.should be_true
      saved["modes_layout"]["profiler"]["detail_extent"].as_f.should be_close(310.0, 0.5)

      # Reopen workspace from the persisted layout and verify every panel restores its size & collapsed state.
      reopened, plugins2 = LayoutPersistenceFixture.open_workspace(root, layout_path)
      begin
        reopened.frame(1440_f32, 900_f32)

        reopened.docks.collapsed?(:hierarchy).should be_true
        reopened.docks.collapsed?(:console).should be_true
        reopened.docks.collapsed?(:inspector).should be_false
        snap = reopened.docks.snapshot.as(Garnet::UI::DockSplitState)
        (snap.extent || -1_f32).should be_close(250_f32, 0.5_f32)
        inner = snap.second.as(Garnet::UI::DockSplitState)
        (inner.extent || -1_f32).should be_close(380_f32, 0.5_f32)
        middle = inner.first.as(Garnet::UI::DockSplitState)
        (middle.extent || -1_f32).should be_close(275_f32, 0.5_f32)

        # Expand bottom panel & check resizing gives 100% of extra space to Scene viewport.
        reopened.docks.collapse(:console, false).should be_true
        frame1 = reopened.frame(1440_f32, 900_f32)
        insp_w1 = LayoutPersistenceFixture.panel_box(reopened, frame1, :inspector).width
        console_h1 = LayoutPersistenceFixture.panel_box(reopened, frame1, :console).height
        scene_box1 = LayoutPersistenceFixture.panel_box(reopened, frame1, :scene)
        insp_w1.should be_close(380_f32, 2_f32)

        frame2 = reopened.frame(1840_f32, 1100_f32)
        insp_w2 = LayoutPersistenceFixture.panel_box(reopened, frame2, :inspector).width
        console_h2 = LayoutPersistenceFixture.panel_box(reopened, frame2, :console).height
        scene_box2 = LayoutPersistenceFixture.panel_box(reopened, frame2, :scene)
        insp_w2.should be_close(insp_w1, 1_f32)
        console_h2.should be_close(console_h1, 1_f32)
        (scene_box2.width - scene_box1.width).should be_close(400_f32, 2_f32)
        (scene_box2.height - scene_box1.height).should be_close(200_f32, 2_f32)

        # Code mode restored.
        reopened.code_workspace[Garnet::UI::SplitExtent].value.should be_close(280_f32, 0.5_f32)
        reopened.code_body[Garnet::UI::SplitExtent].value.should be_close(360_f32, 0.5_f32)
        reopened.file_navigator.entity[Garnet::UI::Collapsed]?.should_not be_nil
        reopened.code_side_panel.entity[Garnet::UI::Collapsed]?.should be_nil

        # Assets & Profiler modes restored.
        assets2 = plugins2.mode("assets").mode.as(Garnet::Editor::AssetsMode)
        assets_state = assets2.layout_state || raise "Expected saved assets layout state"
        assets_state["extent"].as_f.should be_close(240.0, 0.5)
        assets_state["first"]["collapsed"].as_bool.should be_true
        assets_state["second"]["extent"].as_f.should be_close(350.0, 0.5)

        profiler2 = plugins2.mode("profiler").mode.as(Garnet::Editor::ProfilerMode)
        profiler2.sidebar_collapsed?.should be_true
        prof_state = profiler2.layout_state || raise "Expected saved profiler layout state"
        prof_state["sidebar_extent"].as_f.should be_close(295.0, 0.5)
        prof_state["detail_extent"].as_f.should be_close(310.0, 0.5)
      ensure
        reopened.close
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "clamps the Inspector sidebar to its Yoga content minimum width so controls never clip off-screen" do
    root = LayoutPersistenceFixture.setup_project
    layout_path = File.join(root, ".garnet", "workspace.json")
    begin
      editor, _plugins = LayoutPersistenceFixture.open_workspace(root, layout_path)
      begin
        # Attempt to set an impossibly narrow persisted width (120px) for the Inspector.
        editor.docks.restore(Garnet::UI::DockSplitState.new(
          Garnet::UI::DockStackState.new([:hierarchy], :hierarchy),
          Garnet::UI::DockSplitState.new(
            Garnet::UI::DockSplitState.new(
              Garnet::UI::DockStackState.new([:scene, :game], :scene),
              Garnet::UI::DockStackState.new([:palette, :project, :console, :runtime, :diagnostics], :project),
              vertical: true, priority: :first, extent: 200_f32,
            ),
            Garnet::UI::DockStackState.new([:inspector], :inspector),
            priority: :first, extent: 120_f32,
          ),
          priority: :second, extent: 180_f32,
        ))
        editor.select_node("bench_beach")
        frame = editor.frame(1440_f32, 900_f32)

        inspector_box = LayoutPersistenceFixture.panel_box(editor, frame, :inspector)
        inspector_box.width.should be > 180_f32
        # Wrapping descriptions, material lists, and enum choice rows should wrap instead of inflating the Inspector.
        inspector_box.width.should be < 360_f32

        # Material quick-pick buttons wrap onto separate lines rather than stretching horizontally.
        mat1 = frame.box(frame.find(role: :button, label: "tideweave.materials.sun_bleached_wood").first)
        mat2 = frame.box(frame.find(role: :button, label: "tideweave.materials.weathered_wood").first)
        mat2.y.should be > mat1.y

        # Enum shape pills also wrap across lines.
        shape_first = frame.box(frame.find(test_id: "field:test.model:shape:box").first)
        shape_last = frame.box(frame.find(test_id: "field:test.model:shape:triangle_mesh").first)
        shape_last.y.should be > shape_first.y

        # Every Inspector component action button must fit cleanly inside the Inspector & window.
        ["copy:#{Garnet::Editor::Transform::TYPE}", "reset:#{Garnet::Editor::Transform::TYPE}",
         "remove:#{Garnet::Editor::Transform::TYPE}", "remove:test.model"].each do |tid|
          box = frame.box(frame.find(test_id: tid).first)
          (box.x + box.width).should be <= inspector_box.x + inspector_box.width + 0.5_f32
          (box.x + box.width).should be <= 1440_f32
        end

        # Repeated idle frames with an entity selected must NOT churn world.structure_revision
        # (Highlight3D stays attached persistently rather than being added/deleted each frame).
        world = editor.document.preview.root.world || raise "Expected preview world"
        rev_after_first = world.structure_revision
        editor.frame(1440_f32, 900_f32)
        world.structure_revision.should eq(rev_after_first)
        key1 = editor.idle_state_key
        editor.poll_idle
        editor.idle_state_key.should eq(key1)
      ensure
        editor.close
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
