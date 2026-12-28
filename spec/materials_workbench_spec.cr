require "spec"
require "file_utils"
require "http/client"
require "uuid"
require "base64"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-ui/testing"
require "garnet-ui-graph/testing"
require "../src/garnet-scene-data/standard_3d"
require "../src/garnet-scene-data/world_3d"
require "../src/garnet-scene-data/editor/workspace"
require "../src/garnet-scene-data/editor/headless"

module MaterialsWorkbenchFixture
  alias E = Garnet::Editor
  alias SD = Garnet::SceneData
  alias G = Garnet::Graphics

  @[Garnet::Editor::Plugin(id: "spec.materials.custom_node")]
  class CustomMaterialNode < E::MaterialNode
    def nodes : Array(SD::MaterialGraphNodes::NodeSpec)
      [
        SD::MaterialGraphNodes::NodeSpec.new(
          "custom_rim", "Custom Rim", "Custom Pack",
          inputs: [Garnet::UIGraph::PortSpec.input("power", "Float")],
          outputs: [Garnet::UIGraph::PortSpec.output("out", "Float")],
          defaults: {"power" => JSON::Any.new(2.0)},
          slang_template: "float $id_out = pow(1.0 - saturate(dot(worldN, viewDir)), 2.0);",
          alu_cost: 6
        ),
      ]
    end
  end

  @[Garnet::Editor::Plugin(id: "spec.materials.custom_domain")]
  class CustomMaterialDomain < E::MaterialDomain
    def domains : Array(SD::MaterialGraphNodes::DomainSpec)
      [
        SD::MaterialGraphNodes::DomainSpec.new(
          "water_surface", "Water Surface", "surface_output", "GarnetWaterSurface",
          ["garnet.lighting"], "Water3D", "Custom water domain"
        ),
      ]
    end
  end

  @[Garnet::Editor::Plugin(id: "spec.materials.custom_shape")]
  class CustomPreviewShape < E::PreviewShape
    def shapes : Array(Entry)
      [Entry.new(:diamond, "Diamond", SD::MaterialAssets.preview_mesh(:cube))]
    end
  end

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.call_mcp(editor : E::Workspace, url : String, tool : String,
                    arguments = {} of String => JSON::Any) : JSON::Any
    token = editor.mcp.try(&.token) || raise "MCP not started"
    body = {
      "jsonrpc" => "2.0",
      "id"      => 1,
      "method"  => "tools/call",
      "params"  => {"name" => tool, "arguments" => arguments},
    }.to_json
    done = Channel(JSON::Any).new(1)
    spawn do
      response = HTTP::Client.post(url,
        headers: HTTP::Headers{"Content-Type" => "application/json", "Authorization" => "Bearer #{token}"},
        body: body)
      done.send(JSON.parse(response.body))
    end
    deadline = Time.instant + 10.seconds
    loop do
      editor.frame(1280_f32, 840_f32)
      select
      when payload = done.receive
        return payload["result"]
      else
        raise "MCP call #{tool} timed out" if Time.instant > deadline
        sleep 2.milliseconds
      end
    end
  end

  def self.preview_op(frame, id = "materials-preview")
    picture = frame.accessibility.find! { |item| item.test_id == id }.entity
    paint = picture[Garnet::UI::ContentPaint]
    G::Drawing.record { |canvas| paint.draw.call(canvas, 192_f32, 192_f32) }.first
  end

  def self.canvas_time(op)
    seconds = nil
    op.as(G::PrimitiveOp).primitive.each_draw do |draw|
      pass = draw.material.effect.as(G::CanvasShaderPass)
      seconds = IO::ByteFormat::SystemEndian.decode(Float32, pass.parameter_bytes[-16, 4])
    end
    seconds || fail "Missing preview canvas draw"
  end

  def self.wait_import(editor : E::Workspace, session : E::ProjectSession) : Nil
    deadline = Time.instant + 10.seconds
    while session.refreshing?
      raise "import timed out" if Time.instant > deadline
      editor.frame(1280_f32, 840_f32)
      sleep 2.milliseconds
    end
    editor.frame(1280_f32, 840_f32)
  end

  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-matwb-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(root, "assets", "materials", "fn"))
    Dir.mkdir_p(File.join(root, "assets", "materials", "shaders"))
    File.write(File.join(root, "garnet.project.json"), <<-JSON)
      {
        "schema": 1,
        "name": "Materials Workbench Test",
        "app_id": "org.example.matwb",
        "executable": "MatWB",
        "entry": "game.cr",
        "assets": {"roots": ["assets"]},
        "scenes": {"paths": [], "start": "level"},
        "targets": {"desktop": {"platform": "desktop", "backend": "gl"}}
      }
      JSON
    File.write(File.join(root, "game.cr"), %q(puts "ok"))
    File.write(File.join(root, "assets", "level.json"), <<-JSON)
      {"version": 1, "root": {"id": "level", "children": [
        {"id": "box", "components": [{"type": "garnet.material3d", "version": 1, "values": {"material": "mat.wood"}}]}
      ]}}
      JSON
    File.write(File.join(root, "assets", "level.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "scene", id: "level", settings: {} of String => String}.to_json)

    wood = %({"version":1,"schema":"garnet.material_asset","schema_version":1,"value":{"tint":[0.55,0.36,0.2,1],"roughness":0.8,"metallic":0.0}})
    wood_child = %({"version":1,"schema":"garnet.material_asset","schema_version":1,"value":{"base":"mat.wood","roughness":0.6}})
    File.write(File.join(root, "assets", "materials", "wood.material.json"), wood)
    File.write(File.join(root, "assets", "materials", "wood.material.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "material", id: "mat.wood", settings: {} of String => String}.to_json)
    File.write(File.join(root, "assets", "materials", "wood_dark.material.json"), wood_child)
    File.write(File.join(root, "assets", "materials", "wood_dark.material.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "material", id: "mat.wood_dark", settings: {} of String => String}.to_json)

    graph = SD::MaterialGraphDocument.blank("surface")
    graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op": "add_node", "id": "col", "type": "color", "position": [80, 120], "inputs": {"value": [0.2, 0.7, 0.4, 1.0]}},
        {"op": "add_node", "id": "n", "type": "noise_value", "position": [80, 260], "inputs": {"scale": 4.0}},
        {"op": "connect", "from": ["col", "rgb"], "to": ["out", "base_color"]},
        {"op": "connect", "from": ["n", "out"], "to": ["out", "roughness"]},
        {"op": "expose_parameter", "node": "n", "port": "scale", "name": "moss_scale", "range": [0.5, 16.0], "group": "Moss"}
      ]
      JSON
    File.write(File.join(root, "assets", "materials", "moss.matgraph.json"), graph.to_json)
    File.write(File.join(root, "assets", "materials", "moss.matgraph.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "material_graph", id: "matgraph.moss", settings: {} of String => String}.to_json)

    fn_doc = SD::MaterialFunctionDocument.stock("wind_sway")
    File.write(File.join(root, "assets", "materials", "fn", "wind.matfn.json"), fn_doc.to_json)
    File.write(File.join(root, "assets", "materials", "fn", "wind.matfn.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "material_function", id: "matfn.wind", settings: {} of String => String}.to_json)

    File.write(File.join(root, "assets", "materials", "shaders", "glow.slang"), SD::ShaderDocument::DEFAULT_SOURCE)
    File.write(File.join(root, "assets", "materials", "shaders", "glow.slang#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "shader", id: "shader.glow", settings: {} of String => String}.to_json)

    factory = ->(_project : E::Project) do
      registry = SD::Registry.new
      SD::MaterialAssets.register(registry)
      registry
    end
    yield root, factory
  ensure
    FileUtils.rm_rf(root) if root
  end
end

describe "Materials & Shaders Workbench Mode" do
  it "renders inherited graph values from drafts in the MCP preview without changing the selection" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      begin
        frame = -> { editor.frame(1280_f32, 840_f32) }
        frame.call
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("matgraph.moss")
        frame.call
        parent = mode.create_instance("matgraph.moss") || fail "Missing instance"
        MaterialsWorkbenchFixture.wait_import(editor, session)
        child = mode.create_instance(parent) || fail "Missing child"
        MaterialsWorkbenchFixture.wait_import(editor, session)
        mode.open_asset("mat.wood")
        frame.call
        render = ->(asset : String) { editor.render_material_preview_asset(asset, shape: :quad, debug_view: :roughness, size: 48)[0] }
        original = render.call("matgraph.moss")
        render.call(child).should eq(original)
        doc = session.data(parent).document
        doc.apply(Garnet::SceneData::DataOperation.set(nil, "moss_scale", JSON::Any.new(12.0)))
        revision = doc.revision
        updated = render.call(child)
        updated.should_not eq(original)
        updated.should eq(render.call(parent))
        render.call("matgraph.moss").should eq(original)
        doc.revision.should eq(revision)
        mode.open_reference.should eq("mat.wood")
      ensure
        editor.close
      end
    end
  end

  it "assigns materials to a stopped particle emitter and terrain before their meshes exist" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      make_registry = ->(proj : Garnet::Editor::Project) {
        registry = factory.call(proj)
        Garnet::SceneData::Standard3D.register(registry)
        Garnet::SceneData::World3D.register(registry)
        registry
      }
      session = Garnet::Editor::ProjectSession.new(project, make_registry, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        editor.run_command("materials.new_sky")
        MaterialsWorkbenchFixture.wait_import(editor, session)
        sky = session.document("matgraph.sky").asset_document.as(Garnet::SceneData::MaterialGraphDocument)
        sky.parameters.map(&.name).should eq(%w[falloff horizon zenith])
        Garnet::SceneData::MaterialGraphCompiler.compile(sky).canvas_slang.should_not be_nil
        editor.run_command("materials.new_fog_volume")
        MaterialsWorkbenchFixture.wait_import(editor, session)
        fog = session.document("matgraph.fog_volume").asset_document.as(Garnet::SceneData::MaterialGraphDocument)
        fog.settings.domain.should eq("volume")
        fog.parameters.map(&.name).should eq(%w[fog_color fog_density fog_emission])
        Garnet::SceneData::MaterialGraphCompiler.compile(fog).ok?.should be_true
        doc = editor.document
        doc.apply(Garnet::SceneData::Operation.add_component("box", "garnet.unit_box3d", {} of String => JSON::Any))
        doc.preview["box"][Garnet::Scene::Components::MeshDrawable3D].mesh.should eq(Garnet::Graphics::Mesh3D::UNIT_BOX)
        editor.assign_material("box", "mat.wood_dark")
        doc.preview["box"][Garnet::Scene::Components::MaterialRef3D].material.should eq("mat.wood_dark")
        doc.undo.should be_true
        doc.undo.should be_true
        doc.preview["box"][Garnet::Scene::Components::MeshDrawable3D]?.should be_nil
        editor.run_command("materials.new_soft_particle")
        MaterialsWorkbenchFixture.wait_import(editor, session)
        effect = session.document("matgraph.soft_particle").asset_document.as(Garnet::SceneData::MaterialGraphDocument)
        effect.settings.blend.should eq("blend")
        effect.settings.casts_shadow?.should be_false
        effect.parameters.map(&.name).should eq(%w[particle_color radius softness])
        Garnet::SceneData::MaterialGraphCompiler.compile(effect).ok?.should be_true
        doc = editor.document
        doc.apply(Garnet::SceneData::Operation.add_component("box", "garnet.particle_emitter3d", {"emitting" => JSON::Any.new(false)}))
        editor.assign_material("box", "mat.wood_dark")
        doc.preview["box"][Garnet::Scene::Components::MaterialRef3D].material.should eq("mat.wood_dark")
        doc.undo.should be_true
        doc.undo.should be_true
        editor.run_command("materials.new_terrain_blend")
        MaterialsWorkbenchFixture.wait_import(editor, session)
        graph = session.document("matgraph.terrain_blend").asset_document.as(Garnet::SceneData::MaterialGraphDocument)
        graph.settings.domain.should eq("terrain_layer")
        graph.parameters.count(&.color?).should eq(4)
        graph.edges.map(&.to_port).should contain("roughness")
        Garnet::SceneData::MaterialGraphCompiler.compile(graph).ok?.should be_true
        doc = editor.document
        doc.apply(Garnet::SceneData::Operation.add_component("box", "garnet.terrain3d", {} of String => JSON::Any))
        doc.preview["box"][Garnet::Scene::Components::Drawables3D]?.should be_nil
        editor.assign_material("box", "mat.wood_dark")
        doc.preview["box"][Garnet::Scene::Components::MaterialRef3D].material.should eq("mat.wood_dark")
        doc.undo.should be_true
        doc.preview["box"][Garnet::Scene::Components::MaterialRef3D].material.should eq("mat.wood")
      ensure
        editor.close
      end
    end
  end

  it "applies a compatible material to a selected projector and restores the original on undo" do
    MaterialsWorkbenchFixture.with_project do |root, _|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      factory = ->(_project : Garnet::Editor::Project) {
        registry = Garnet::SceneData::Registry.new
        Garnet::SceneData::Standard3D.register(registry)
        registry
      }
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      begin
        doc = editor.document
        doc.apply(Garnet::SceneData::Operation.add_component("box", "garnet.decal3d", {} of String => JSON::Any))
        editor.frame(1280_f32, 840_f32)
        editor.select_node("box")
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("mat.wood_dark")
        view = editor.frame(1280_f32, 840_f32)
        router = Garnet::UI::Router.new
        router.present(view)
        router.activate(view.accessibility.find! { |item| item.test_id == "materials-assign" }.entity).should be_true
        editor.frame(1280_f32, 840_f32)
        current = -> { doc.preview["box"][Garnet::Scene::Components::MaterialRef3D].material }
        current.call.should eq("mat.wood_dark")
        doc.undo.should be_true
        current.call.should eq("mat.wood")
        editor.material_library["mat.wood_dark"] = Garnet::Graphics::Material3D.new(program: Garnet::Graphics::Materials3D::STYLIZED_LIT_PROGRAM)
        expect_raises(ArgumentError, /Decal/) { editor.assign_material("box", "mat.wood_dark") }
        current.call.should eq("mat.wood")
      ensure
        editor.close
      end
    end
  end

  it "checks inherited instances without graph sources and reports incompatible prefab additions" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      registry = factory.call(project)
      database = project.database(registry)
      database.scan
      database.entries.select(&.kind.in?("material_graph", "shader")).each do |entry|
        path = project.local_asset_path(entry.path)
        File.delete(path + Garnet::Content::AssetDatabase::SIDECAR)
        File.delete(path)
      end
      database.scan
      child = project.local_asset_path("materials/wood_dark.material.json")
      saved = File.read(child)
      File.write(child, saved.sub("mat.wood", "mat.missing"))
      error = expect_raises(Garnet::SceneData::Error) { project.validate_material_bakes(database) }
      error.domain_code.should eq("invalid_instance")
      error.message.to_s.should contain("mat.missing")
      File.write(child, saved)
      project.validate_material_bakes(database)
      path = project.local_asset_path("level.json")
      File.write(path, <<-JSON)
        {"version":1,"root":{"id":"level","children":[{"id":"hut","instance":"prefab",
          "added_components":[{"node":"lamp","type":"garnet.material2d","version":1,"values":{"material":"mat.wood_dark"}}]}]}}
        JSON
      error = expect_raises(Garnet::SceneData::Error) { project.validate_material_bakes(database) }
      error.path.should eq("level.json")
      error.message.to_s.should contain("lamp")
      error.domain_code.should eq("missing_canvas")
      File.write(path, File.read(path).sub("garnet.material2d", "garnet.sky_material3d"))
      error = expect_raises(Garnet::SceneData::Error) { project.validate_material_bakes(database) }
      error.domain_code.should eq("missing_canvas")
      File.write(path, File.read(path).sub("garnet.sky_material3d", "garnet.camera_material3d"))
      error = expect_raises(Garnet::SceneData::Error) { project.validate_material_bakes(database) }
      error.domain_code.should eq("missing_canvas")
      error.message.to_s.should contain("lamp")
    end
  end

  it "checks packaged material dependencies in isolation from the open project" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      bundle = File.join(root, "shipping")
      Dir.mkdir_p(bundle)
      manifest = File.join(bundle, "manifest.json")
      assets = [
        Garnet::Content::Asset.new("stage", "stage.json", kind: "scene"),
        Garnet::Content::Asset.new("mat.wood_dark", "dark.json", kind: "material"),
      ]
      File.write(File.join(bundle, "stage.json"), <<-JSON)
        {"version":1,"root":{"id":"door","components":[{"type":"garnet.material3d","version":1,"values":{"slots":["mat.wood_dark"]}}]}}
        JSON
      File.write(File.join(bundle, "dark.json"), %({"version":1,"schema":"garnet.material_asset","schema_version":1,"value":{"base":"mat.wood"}}))
      check = ->(expected : String?) do
        File.write(manifest, Garnet::Content::Manifest.new(assets).to_json)
        output, error = IO::Memory.new, IO::Memory.new
        status = Garnet::Editor::Headless.run(["validate", "--materials-manifest", "shipping/manifest.json"], root, factory, output, error)
        if expected
          status.should eq(1)
          JSON.parse(error.to_s)["domain_code"].as_s.should eq(expected)
        else
          status.should eq(0)
          JSON.parse(output.to_s)["status"].as_s.should eq("valid")
        end
      end
      check.call("invalid_instance")
      assets << Garnet::Content::Asset.new("mat.wood", "wood.json", kind: "material")
      File.write(File.join(bundle, "wood.json"), %({"version":1,"schema":"garnet.material_asset","schema_version":1,"value":{"texture":"grain"}}))
      check.call("invalid_instance")
      assets << Garnet::Content::Asset.new("grain", "grain.png", kind: "texture")
      check.call("missing_dependency")
      File.write(File.join(bundle, "grain.png"), "packed")
      check.call(nil)
      assets << Garnet::Content::Asset.new("mist", "mist.vfx.json", kind: "vfx")
      effect = File.join(bundle, "mist.vfx.json")
      File.write(effect, %({"emitters":[{"name":"smoke","material":"mat.wood_dark"}]}))
      check.call(nil)
      File.write(effect, %({"emitters":[{"name":"smoke","material":"mat.lost"}]}))
      check.call("missing_material")
      File.write(effect, %({"emitters":[{"name":"smoke","sprite_material":"mat.wood_dark"}]}))
      check.call("missing_canvas")
      File.write(effect, %({"emitters":[{"name":"smoke","sprite_material":"  "}]}))
      check.call("invalid_vfx")
      File.write(effect, %({"emitters":[{"name":"smoke","material":12}]}))
      check.call("invalid_vfx")
      File.write(effect, %({"emitters":[]}))
      File.write(File.join(bundle, "stage.json"), File.read(File.join(bundle, "stage.json")).sub("mat.wood_dark", "mat.lost"))
      check.call("missing_material")
    end
  end

  it "requires packaged program identity and rejects stale or ambiguous bakes" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      registry = factory.call(project)
      database = project.database(registry)
      program, defaults = registry.material_programs["garnet.material_asset.stylized_lit"]
      saved = Garnet::SceneData::MaterialProgram.dump("leaf", program, defaults, source_key: "current")
      File.write(project.local_asset_path("leaf.matprog.json"), saved)
      database.scan
      manifest = File.join(root, "bundle.json")
      File.write(File.join(root, "instance.json"), %({"version":1,"schema":"garnet.material_asset.leaf","value":{}}))
      assets = [Garnet::Content::Asset.new("leaf_instance", "instance.json", kind: "material")]
      validate = -> do
        File.write(manifest, Garnet::Content::Manifest.new(assets).to_json)
        project.validate_material_bakes(database, registry, manifest: manifest)
      end
      error = expect_raises(Garnet::SceneData::Error) { validate.call }
      error.domain_code.should eq("missing_program")
      assets << Garnet::Content::Asset.new("program", "leaf.json", kind: "material_program")
      File.write(File.join(root, "leaf.json"), saved.sub("current", "previous"))
      error = expect_raises(Garnet::SceneData::Error) { validate.call }
      error.domain_code.should eq("stale_package")
      File.write(File.join(root, "leaf.json"), saved)
      validate.call
      assets << Garnet::Content::Asset.new("second", "duplicate.json", kind: "material_program")
      File.write(File.join(root, "duplicate.json"), saved)
      error = expect_raises(Garnet::SceneData::Error) { validate.call }
      error.domain_code.should eq("duplicate_program")
    end
  end

  it "checks the saved shader before a headless build and permits unused drafts" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      registry = factory.call(project)
      database = project.database(registry)
      database.scan
      project.validate_material_bakes(database)

      shader = "shader.glow"
      path = project.local_asset_path(database.entry(shader).path)
      source = File.read(path)
      result = Garnet::SceneData::MaterialGraphCompiler.compile_slang(source, id: shader)
      key = Garnet::SceneData::MaterialProgram.source_key(result)
      program, defaults = registry.material_programs["garnet.material_asset.stylized_lit"]
      File.write(path + ".matprog.json", Garnet::SceneData::MaterialProgram.dump(shader, program, defaults, source_key: key))
      database.scan
      database.entries("material_program").size.should eq(1)
      File.write(path, source.gsub("\n", "\r\n") + "\r\n")
      project.validate_material_bakes(database)

      File.write(path, source.sub("0.6", "0.4"))
      error = IO::Memory.new
      Garnet::Editor::Headless.run(["build", "desktop"], root, factory, IO::Memory.new, error).should eq(1)
      issue = JSON.parse(error.to_s)
      issue["domain_code"].as_s.should eq("stale_bake")
      issue["path"].as_s.should eq(database.entry(shader).path)
      issue["message"].as_s.should contain("Bake for game")
    end
  end

  it "resolves nested material destinations inside the asset root only" do
    MaterialsWorkbenchFixture.with_project do |root, _factory|
      project = Garnet::Editor::Project.open(root)
      name = "materials/variants/moss.material.json"
      target = File.join(project.asset_root, "materials", "variants", "moss.material.json")
      project.local_asset_path(name).should eq(target)
      project.local_asset_path(File.join("materials", "variants", "moss.material.json")).should eq(target)
      ["../escape", "materials/../../escape", "/escape", "C:/escape", "..\\escape", "C:escape"].each do |path|
        expect_raises(ArgumentError) { project.local_asset_path(path) }
      end
      {% unless flag?(:win32) %}
        File.symlink(root, File.join(project.asset_root, "linked"))
        expect_raises(IO::Error, /symlink/) { project.local_asset_path("linked/moss.material.json") }
      {% end %}
    end
  end

  it "leaves standalone shader stages untouched and imports opted-in material sources" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      database = project.database(factory.call(project))
      compute = File.join(root, "assets", "ocean.slang")
      File.write(compute, "[shader(\"compute\")] void simulate() {}")
      File.write(File.join(root, "assets", "wood.material.slang"), Garnet::SceneData::ShaderDocument::DEFAULT_SOURCE)
      database.scan
      File.exists?(compute + Garnet::Content::AssetDatabase::SIDECAR).should be_false
      database.entry?("ocean.slang").should be_nil
      database.entry("wood.material.slang").kind.should eq("shader")
      database.entry("shader.glow").kind.should eq("shader")
    end
  end

  it "edits, searches and restores groups and notes on the graph canvas" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("matgraph.moss")
        frame = -> { editor.frame(1280_f32, 840_f32) }
        click = ->(id : String) do
          view = frame.call
          router.present(view)
          router.activate(view.accessibility.find! { |item| item.test_id == id }.entity).should be_true
          frame.call
        end
        frame.call
        canvas = mode.graph_editor || fail "Missing graph canvas"
        canvas.select_items(["n", "col"])
        click.call("materials-group")
        group = canvas.selection.groups.first
        (canvas.graph.group?(group) || fail "Missing annotation").nodes.sort.should eq(["col", "n"])
        field = frame.call.accessibility.find! { |item| item.test_id == "materials-annotation-text" }.entity
        field[Garnet::UI::Editable].field.buffer.replace_all("Pebbles")
        click.call("materials-annotation-apply")
        click.call("materials-color:Blue")
        (canvas.graph.group?(group) || fail "Missing annotation").color.should eq("#63BFFF38")
        canvas.select_items(["out"], groups: [group])
        click.call("materials-members:Add")
        (canvas.graph.group?(group) || fail "Missing group").nodes.should contain("out")
        canvas.select_items(["out"], groups: [group])
        click.call("materials-members:Remove")
        (canvas.graph.group?(group) || fail "Missing group").nodes.should_not contain("out")
        old = canvas.graph.node("n").x
        canvas.nudge(16.0, 0.0).should be_true
        canvas.graph.node("n").x.should eq(old + 16)
        before = canvas.graph.tree
        click.call("materials-arrange")
        rect = (canvas.graph.group?(group) || fail "Missing group").rect
        {"col", "n"}.each do |member|
          box = canvas.boxes[member].rect
          rect.contains?(box.x, box.y).should be_true
          rect.contains?(box.x + box.width, box.y + box.height).should be_true
        end
        mode.history(true)
        canvas.graph.tree.should eq(before)
        click.call("materials-note")
        note = canvas.selection.comments.first
        field = frame.call.accessibility.find! { |item| item.test_id == "materials-annotation-text" }.entity
        field[Garnet::UI::Editable].field.buffer.replace_all("Dry sand")
        click.call("materials-annotation-apply")
        canvas.clear_selection
        mode.find_graph_node("dry sand").should eq(note)
        canvas.selection.comments.should eq(Set{note})
        canvas.duplicate_selection.should be_true
        canvas.graph.comments.size.should eq(2)
        mode.history(true)
        canvas.graph.comments.size.should eq(1)
        mode.find_graph_node("pebbles").should eq(group)
        click.call("materials-select-members")
        canvas.selection.nodes.should eq(Set{"col", "n"})
        mode.find_graph_node("pebbles")
        click.call("materials-ungroup")
        canvas.graph.groups.should be_empty
        canvas.graph.node?("n").should_not be_nil
        mode.history(true)
        (canvas.graph.group?(group) || fail "Missing annotation").title.should eq("Pebbles")
      ensure
        router.close
        editor.close
      end
    end
  end

  it "adds typed ports in one undo step and previews a third output on the caller" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("matgraph.moss")
        frame = -> { editor.frame(1280_f32, 840_f32) }
        click = ->(id : String) do
          view = frame.call
          router.present(view)
          item = view.accessibility.find { |entry| entry.test_id == id } || fail "Missing #{id}"
          router.activate(item.entity).should be_true
          frame.call
        end
        frame.call
        click.call("materials-palette-toggle")
        click.call("materials-call:matfn.wind")
        caller = (mode.graph_editor || fail "Missing graph").selection.nodes.first
        click.call("materials-open-function")
        fn = session.document("matfn.wind").asset_document.as(Garnet::SceneData::MaterialFunctionDocument)
        canvas = mode.graph_editor || fail "Missing function"
        click.call("materials-add:function_input")
        click.call("materials-port:Bool")
        added = canvas.selection.nodes.first
        fn.inputs.last.default.as_bool.should be_false
        fn.nodes[added].inputs.has_key?("default").should be_false
        canvas.boxes[added].outputs.first.data_type.should eq("Bool")
        mode.history(true)
        frame.call
        fn.inputs.size.should eq(2)
        fn.nodes.has_key?(added).should be_false
        mode.history(false)
        frame.call
        fn.inputs.size.should eq(3)
        %w[Vec2 Color].each do |type|
          click.call("materials-add:function_input")
          click.call("materials-port:#{type}")
        end
        source = canvas.selection.nodes.first
        fn.inputs.last.name.should eq("input_5")
        %w[Float Color].each do |type|
          click.call("materials-add:function_output")
          click.call("materials-port:#{type}")
        end
        target = canvas.selection.nodes.first
        canvas.boxes[target].inputs.first.data_type.should eq("Color")
        mode.apply_graph_ops([JSON.parse({op: "remove_node", id: target}.to_json)])
        click.call("materials-restore:function_output:output_3")
        fn.outputs.size.should eq(3)
        restored = canvas.selection.nodes.first
        mode.apply_graph_ops([JSON.parse({op: "connect", from: [source, "value"], to: [restored, "value"]}.to_json)])
        click.call("materials-back")
        box = (mode.graph_editor || fail "Missing caller").boxes[caller]
        box.inputs.size.should eq(5)
        box.outputs.size.should eq(3)
        box.inputs.last.data_type.should eq("Color")
        click.call("materials-preview-output:#{caller}:out_2")
        click.call("materials-channel:G")
        mode.preview_channel.should eq(1)
        mode.preview_output.should eq({caller, "out_2"})
      ensure
        router.close
        editor.close
      end
    end
  end

  it "edits named function arguments and inherits live defaults without changing call slots" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("matgraph.moss")
        frame = -> { editor.frame(1280_f32, 840_f32) }
        click = ->(id : String) do
          view = frame.call
          router.present(view)
          router.activate(view.accessibility.find! { |item| item.test_id == id }.entity).should be_true
          frame.call
        end
        frame.call
        input = ->(id : String) do
          field = frame.call.accessibility.find! { |item| item.test_id == id }.entity
          field[Garnet::UI::Editable].field.buffer
        end
        click.call("materials-palette-toggle")
        click.call("materials-call:matfn.wind")
        canvas = mode.graph_editor || fail "Missing graph canvas"
        id = canvas.selection.nodes.first
        canvas.boxes[id].inputs.map(&.label).should eq(%w[amplitude frequency])
        canvas.boxes[id].outputs.map(&.label).should eq(["offset"])
        key = "materials-input:#{id}:in_0"
        input.call(key).text.should eq("0.15")
        input.call(key).replace_all("0.75")
        click.call(key)
        canvas.graph.node(id).properties["in_0"].as_f.should eq(0.75)
        click.call("materials-open-function")
        click.call("materials-function_input:amplitude")
        input.call("materials-input:in_amp:default").text.should eq("0.15")
        input.call("materials-input:in_amp:default").replace_all("0.25")
        click.call("materials-input:in_amp:default")
        input.call("materials-input:in_amp:name").replace_all("strength")
        click.call("materials-input:in_amp:name")
        click.call("materials-back")
        canvas = mode.graph_editor || fail "Missing graph canvas"
        canvas.boxes[id].inputs.first.label.should eq("strength")
        input.call(key).text.should eq("0.75")
        click.call("materials-reset:#{id}:in_0")
        input.call(key).text.should eq("0.25")
        canvas.graph.node(id).properties.has_key?("in_0").should be_false
        click.call("materials-expose:#{id}:in_0")
        graph = session.document("matgraph.moss").asset_document.as(Garnet::SceneData::MaterialGraphDocument)
        param = graph.parameters.find!(&.node.==(id))
        param.default.as_f.should eq(0.25)
        param.data_type.should eq("Float")
        param.label.should eq("strength")
        input.call("materials-param-name:#{param.name}").text.should eq(param.name)
        input.call(key).replace_all("0.6")
        click.call(key)
        graph.parameters.find!(&.node.==(id)).default.as_f.should eq(0.6)
        mode.history(true)
        mode.history(true)
        input.call(key).text.should eq("0.25")
        graph.parameters.any?(&.node.==(id)).should be_false
        mode.history(true)
        input.call(key).text.should eq("0.75")
        input.call(key).replace_all("[1,2]")
        click.call(key)
        frame.call.accessibility.compact_map(&.test_id).should contain("materials-field-error:#{id}:in_0")
        canvas.graph.node(id).properties["in_0"].as_f.should eq(0.75)
        mode.apply_graph_ops([JSON.parse({op: "connect", from: ["n", "out"], to: [id, "in_0"]}.to_json)])
        frame.call.accessibility.compact_map(&.test_id).should_not contain(key)
        mode.apply_graph_ops([JSON.parse({op: "set_input", node: id, port: "in_3", value: 1.0}.to_json)])
        invalid = frame.call
        mode.selected_node_id.should eq(id)
        canvas.graph.node(id).properties.has_key?("in_3").should be_true
        invalid.accessibility.compact_map(&.test_id).should contain("materials-clear-input:#{id}:in_3")
        click.call("materials-clear-input:#{id}:in_3")
        canvas.graph.node(id).properties.has_key?("in_3").should be_false
        click.call("materials-source:#{id}:in_0")
        mode.selected_node_id.should eq("n")
      ensure
        router.close
        editor.close
      end
    end
  end

  it "preserves the canvas across edits and function visits and traces connections" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("matgraph.moss")
        frame = -> { editor.frame(1280_f32, 840_f32) }
        click = ->(id : String) do
          view = frame.call
          router.present(view)
          control = view.accessibility.find { |item| item.test_id == id } || fail "Missing #{id}"
          router.activate(control.entity).should be_true
          frame.call
        end
        frame.call
        mode.find_graph_node("MoSS_SCALE").should eq("n")
        mode.find_graph_node("no such node").should be_nil
        click.call("materials-downstream")
        canvas = mode.graph_editor || fail "Missing graph canvas"
        canvas.selection.nodes.should eq(Set{"n", "out"})
        mode.find_graph_node("surface output").should eq("out")
        click.call("materials-upstream")
        canvas.selection.nodes.should eq(Set{"col", "n", "out"})
        canvas.set_view(90.0, -160.0, 0.8)
        click.call("materials-palette-toggle")
        canvas = mode.graph_editor || fail "Missing graph canvas"
        canvas.selection.nodes.should eq(Set{"col", "n", "out"})
        {canvas.origin_x, canvas.origin_y, canvas.zoom}.should eq({90.0, -160.0, 0.8})
        click.call("materials-call:matfn.wind")
        id = canvas.selection.nodes.first
        canvas.graph.node(id).type.should eq("function_call")
        rect = canvas.boxes[id].rect
        canvas.boxes.each { |key, box| rect.intersects?(box.rect).should be_false unless key == id }
        canvas.set_view(-85.0, 230.0, 0.65)
        click.call("materials-open-function")
        mode.open_reference.should eq("matfn.wind")
        frame.call.accessibility.compact_map(&.test_id).should_not contain("materials-preview")
        MaterialsWorkbenchFixture.preview_op(frame.call, "materials-function-preview").should_not be_nil
        click.call("materials-function_input:amplitude")
        mode.graph_editor.try(&.selection.nodes).should eq(Set{"in_amp"})
        click.call("materials-function_output:offset")
        mode.graph_editor.try(&.selection.nodes).should eq(Set{"out_0"})
        click.call("materials-back")
        frame.call.accessibility.compact_map(&.test_id).should contain("materials-preview")
        mode.open_reference.should eq("matgraph.moss")
        canvas = mode.graph_editor || fail "Missing graph canvas"
        canvas.selection.nodes.should eq(Set{id})
        {canvas.origin_x, canvas.origin_y, canvas.zoom}.should eq({-85.0, 230.0, 0.65})

        graph = session.document("matgraph.moss").asset_document
        before = graph.to_json
        click.call("materials-arrange")
        canvas.selection.nodes.should eq(Set{id})
        canvas.graph.node("n").x.should be < canvas.graph.node("out").x
        canvas.graph.node("col").y.should be < canvas.graph.node("n").y
        graph.to_json.should_not eq(before)
        revision = graph.revision
        mode.arrange_graph
        graph.revision.should eq(revision)
        mode.history(true)
        graph.to_json.should eq(before)
        canvas.selection.nodes.should eq(Set{id})
        canvas.delete_selection
        frame.call
        canvas.graph.node?(id).should be_nil
        canvas.selection.nodes.should be_empty

        click.call("materials-add-node:static_switch")
        switch = canvas.selection.nodes.first
        click.call("materials-branch:#{switch}:true_val")
        document = graph.as(Garnet::SceneData::MaterialGraphDocument)
        document.switches.first.default.should be_true
        mode.history(true)
        document.switches.first.default.should be_false
        mode.history(false)
        document.switches.first.default.should be_true
        budget = frame.call.accessibility.find { |item| item.test_id == "materials-variant-budget" } || fail "Missing variant budget"
        field = budget.entity
        field[Garnet::UI::Editable].field.buffer.replace_all("8")
        click.call("materials-variant-budget")
        document.settings.variant_budget.should eq(8)
        mode.palette_query = "quality"
        click.call("materials-add-node:quality_branch")
        quality = (mode.graph_editor || fail "Missing graph canvas").selection.nodes.first
        click.call("materials-branch:#{quality}:low")
        document.nodes[quality].branch_port.should eq("low")
        click.call("materials-branch:#{quality}:high")
        document.nodes[quality].branch_port.should eq("high")
        click.call("materials-quality-mode:both")
        click.call("materials-quality-preview:low")
        click.call("materials-quality-mobile:high")
        document.tree["settings"]["mobile_quality"].as_s.should eq("high")
        document.tree["settings"]["preview_quality"].as_s.should eq("low")
        mode.history(true)
        document.tree["settings"]["mobile_quality"].as_s.should eq("low")
        click.call("materials-quality-mode:fixed")
        mode.apply_graph_ops([JSON.parse(%({"op":"add_node","type":"texture_sample","id":"grain","inputs":{"texture":"wood"}}))])
        frame.call.accessibility.find! { |item| item.test_id == "materials-mesh-samplers" }.label.to_s.should contain("1 / 5")
        click.call("materials-sampler:tex_grain")
        (mode.graph_editor || fail "Missing graph canvas").selection.nodes.should eq(Set{"grain"})
        mode.history(true)

        mode.palette_query = "interpolator"
        click.call("materials-add-node:vertex_interpolator")
        frame.call.accessibility.find! { |item| item.test_id == "materials-interpolators" }.label.to_s.should contain("1 / 4")
        frame.call.accessibility.find! { |item| item.test_id == "materials-stage-cost" }.label.to_s.should contain("Vertex")
        link = (mode.graph_editor || fail "Missing canvas").selection.nodes.first
        # Keep the slot on screen while another node is selected.
        mode.find_graph_node("color").should eq("col")
        click.call("materials-interpolator:0")
        (mode.graph_editor || fail "Missing canvas").selection.nodes.should eq(Set{link})
        click.call("materials-branch:#{link}:pixel")
        frame.call.accessibility.compact_map(&.test_id).should_not contain("materials-interpolators")
        mode.history(true)
        frame.call.accessibility.compact_map(&.test_id).should contain("materials-interpolators")
        mode.history(true)
        frame.call.accessibility.compact_map(&.test_id).should_not contain("materials-interpolators")

        mode.palette_query = "swizzle"
        click.call("materials-add-node:swizzle")
        pack = (mode.graph_editor || fail "Missing graph canvas").selection.nodes.first
        click.call("materials-swizzle:#{pack}:0:z")
        click.call("materials-swizzle:#{pack}:3:x")
        document.nodes[pack].inputs["mask"].as_s.should eq("zyzx")
        mode.history(true)
        document.nodes[pack].inputs["mask"].as_s.should eq("zyzw")
        mode.history(false)
        document.nodes[pack].inputs["mask"].as_s.should eq("zyzx")

        mode.palette_query = "transform"
        click.call("materials-add-node:transform_dir")
        direction = (mode.graph_editor || fail "Missing graph canvas").selection.nodes.first
        click.call("materials-branch:#{direction}:world_to_tangent")
        document.nodes[direction].inputs["space"].as_s.should eq("world_to_tangent")
        click.call("materials-branch:#{direction}:tangent_to_world")
        document.nodes[direction].inputs["space"].as_s.should eq("tangent_to_world")
        mode.history(true)
        document.nodes[direction].inputs["space"].as_s.should eq("world_to_tangent")

        mode.palette_query = "parallax"
        click.call("materials-add-node:parallax_occlusion")
        relief = (mode.graph_editor || fail "Missing graph canvas").selection.nodes.first
        click.call("materials-branch:#{relief}:a")
        click.call("materials-branch:#{relief}:high")
        document.nodes[relief].height_channel.should eq(3)
        document.nodes[relief].occlusion_steps.should eq(32)
        mode.history(true)
        document.nodes[relief].occlusion_steps.should eq(16)
        document.nodes[relief].height_channel.should eq(3)

        mode.palette_query = "perlin"
        click.call("materials-add-node:noise_perlin")
        grain = (mode.graph_editor || fail "Missing graph canvas").selection.nodes.first
        click.call("materials-branch:#{grain}:tile")
        click.call("materials-branch:#{grain}:4")
        document.nodes[grain].noise_pattern.should eq("tile")
        document.nodes[grain].noise_octaves.should eq(4)
        frame.call.accessibility.compact_map(&.test_id).should contain("materials-input:#{grain}:gain")
        mode.history(true)
        document.nodes[grain].noise_octaves.should eq(1)
        document.nodes[grain].noise_pattern.should eq("tile")

        mode.palette_query = "ramp"
        click.call("materials-add-node:color_ramp")
        palette = (mode.graph_editor || fail "Missing graph").selection.nodes.first
        click.call("materials-branch:#{palette}:smooth")
        click.call("materials-ramp-add")
        stops = -> { Garnet::SceneData::MaterialColorRamp.new(document.nodes[palette].inputs).stops }
        stops.call.map(&.position).should eq([0.0, 0.5, 1.0])
        view = frame.call
        router.present(view)
        bounds = view.accessibility.find! { |item| item.test_id == "materials-ramp-strip" }.bounds
        mid = bounds.y + bounds.height / 2
        router.move(bounds.x + bounds.width * 0.5_f32, mid)
        router.down
        router.move(bounds.x + bounds.width * 0.6_f32, mid)
        router.move(bounds.x + bounds.width * 0.75_f32, mid)
        router.up
        frame.call
        stops.call[1].position.should be_close(0.75, 0.005)
        mode.history(true)
        stops.call[1].position.should eq(0.5)
        mode.history(false)
        click.call("materials-ramp-reverse")
        stops.call[1].position.should be_close(0.25, 0.005)
        click.call("materials-ramp-remove")
        stops.call.size.should eq(2)
      ensure
        router.close
        editor.close
      end
    end
  end

  it "arranges a large branched graph with space for thumbnails even when they are hidden" do
    doc = Garnet::SceneData::MaterialGraphDocument.blank
    ops = [] of JSON::Any
    150.times do |i|
      ops << JSON.parse({op: "add_node", id: "source_#{i}", type: "float"}.to_json)
      ops << JSON.parse({op: "add_node", id: "math_#{i}", type: "add"}.to_json)
      ops << JSON.parse({op: "connect", from: ["source_#{i}", "value"], to: ["math_#{i}", "a"]}.to_json)
    end
    doc.apply_json(ops)
    editor = Garnet::UIGraph::GraphEditor.new(doc.to_ui_graph, MaterialsWorkbenchFixture.font)
    editor.node_preview = ->(_node : Garnet::UIGraph::Node) { nil.as(Garnet::Graphics::Drawing?) }
    positions = Garnet::Editor::MaterialGraphLayout.positions(editor)
    positions.size.should eq(301)
    positions.values.min_of(&.[0]).should eq(40.0)
    positions.values.min_of(&.[1]).should eq(40.0)
    editor.preview_height = Garnet::Editor::MaterialsMode::NODE_PREVIEW_H
    positions.should eq(Garnet::Editor::MaterialGraphLayout.positions(editor))
    boxes = editor.boxes.map do |id, box|
      x, y = positions[id]
      Garnet::UIGraph::Rect.new(x, y, box.rect.width, box.rect.height)
    end
    boxes.each_combination(2) { |pair| fail "overlapping nodes" if pair[0].intersects?(pair[1]) }
  end

  it "picks and clears a texture through Assets with undo and cancellation" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      path = File.join(root, "assets", "grain.png")
      image = Garnet::Graphics::Image.new(1, 1, Bytes[123, 45, 67, 255])
      File.write(path, Garnet::SceneData::MaterialAssets.encode_png(image))
      File.write(path + Garnet::Content::AssetDatabase::SIDECAR,
        {guid: UUID.random.to_s, kind: "texture", id: "grain", settings: {} of String => String}.to_json)
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("matgraph.moss")
        frame = -> { editor.frame(1280_f32, 840_f32) }
        click = ->(id : String) do
          view = frame.call
          router.present(view)
          item = view.accessibility.find { |entry| entry.test_id == id } || fail "Missing #{id} in #{editor.mode} on #{mode.open_reference}"
          router.activate(item.entity).should be_true
          frame.call
        end
        frame.call
        click.call("materials-palette-toggle")
        mode.palette_query = "Sample Texture 2D"
        click.call("materials-add-node:texture_sample")
        id = (mode.graph_editor || fail "Missing graph").selection.nodes.first
        graph = session.document("matgraph.moss").asset_document.as(Garnet::SceneData::MaterialGraphDocument)
        revision = graph.revision
        click.call("materials-texture:#{id}")
        editor.mode.should eq("assets")
        mode.context.asset_picker.pending.try(&.kinds).should eq(["texture"])
        mode.context.cancel_asset_pick
        frame.call
        mode.open_reference.should eq("matgraph.moss")
        mode.selected_node_id.should eq(id)
        graph.revision.should eq(revision)
        click.call("materials-texture:#{id}")
        mode.context.choose_asset("grain").should be_true
        frame.call
        editor.mode.should eq("materials")
        graph.nodes[id].inputs["texture"].as_s.should eq("grain")
        click.call("materials-clear-texture:#{id}")
        graph.nodes[id].inputs["texture"].as_s.should eq("")
        mode.history(true)
        graph.nodes[id].inputs["texture"].as_s.should eq("grain")
      ensure
        router.close
        editor.close
      end
    end
  end

  it "scrubs and loops material time without recompiling or editing the graph, and stops offscreen" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.clock = -> { Time::Span.zero }
        mode.open_asset("matgraph.moss")
        frame = -> { editor.frame(1280_f32, 840_f32) }
        click = ->(id : String) do
          view = frame.call
          router.present(view)
          item = view.accessibility.find { |entry| entry.test_id == id } || fail "Missing #{id}"
          router.activate(item.entity).should be_true
          frame.call
        end
        frame.call
        graph = session.document("matgraph.moss").asset_document.as(Garnet::SceneData::MaterialGraphDocument)
        frame.call.accessibility.compact_map(&.test_id).should_not contain("materials-play")
        mode.apply_graph_ops(JSON.parse(<<-JSON).as_a)
          [
            {"op":"add_node","type":"time","id":"clock"},
            {"op":"connect","from":["clock","time"],"to":["out","roughness"]}
          ]
          JSON
        frame.call
        revision = graph.revision
        compiled = mode.last_compile || fail "No graph analysis"
        pixels = -> { (mode.preview_image || fail "No preview").bytes }
        original = pixels.call
        advance = ->(delta : Time::Span) { editor.frame(1280_f32, 840_f32, delta: delta) }
        click.call("materials-play")
        mode.preview_playing?.should be_true
        editor.view.needs_frame?.should be_true
        advance.call(500.milliseconds)
        mode.preview_time.should be_close(0.5, 0.001)
        pixels.call.size.should be < original.size
        mode.last_compile.should be(compiled)
        click.call("materials-play")
        mode.preview_playing?.should be_false
        pixels.call.size.should eq(original.size)
        (pixels.call == original).should be_false
        advance.call(1.second)
        mode.preview_time.should be_close(0.5, 0.001)
        mode.seek_preview(9.75_f32)
        click.call("materials-play")
        advance.call(500.milliseconds)
        mode.preview_time.should be_close(0.25, 0.001)
        click.call("materials-rewind")
        mode.preview_playing?.should be_false
        mode.preview_time.should eq(0_f32)
        (pixels.call == original).should be_true
        graph.revision.should eq(revision)
        click.call("materials-play")
        editor.run_command("workspace.mode.assets")
        advance.call(1.second)
        mode.preview_playing?.should be_false
        editor.run_command("workspace.mode.materials")
        frame.call
        mode.open_reference.should eq("matgraph.moss")
        mode.preview_time.should eq(0_f32)
        graph.revision.should eq(revision)
      ensure
        router.close
        editor.close
      end
    end
  end

  it "edits a surface stack from the graph inspector" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("matgraph.moss")
        frame = -> { editor.frame(1280_f32, 840_f32) }
        click = ->(id : String) do
          view = frame.call
          router.present(view)
          item = view.accessibility.find { |entry| entry.test_id == id } || fail "Missing #{id}"
          router.activate(item.entity).should be_true
          frame.call
        end
        frame.call
        graph = session.document("matgraph.moss").asset_document.as(Garnet::SceneData::MaterialGraphDocument)
        original = graph.to_json
        click.call("materials-precision:tier")
        graph.settings.precision.should eq("tier")
        frame.call.accessibility.compact_map(&.test_id).should contain("materials-quality-mode:both")
        mode.history(true)
        graph.to_json.should eq(original)
        mode.find_graph_node("surface output").should eq("out")
        click.call("materials-toon")
        canvas = mode.graph_editor || fail "Missing canvas"
        canvas.selection.nodes.should eq(Set{"step1"})
        click.call("materials-branch:step1:half")
        graph.nodes["step1"].inputs["precision"].as_s.should eq("half")
        info = frame.call.accessibility.find! { |item| item.test_id == "materials-precision-info" }
        info.label.to_s.should contain("1 node requests Half")
        mode.history(true)
        graph.nodes["step1"].inputs.has_key?("precision").should be_false
        sum = canvas.boxes["sum_lights1"].rect
        (sum.x + sum.width).should be < canvas.boxes["out"].rect.x
        frame.call.accessibility.compact_map(&.test_id).should contain("materials-light-cost")
        graph.edges.any? { |edge| edge.to_node == "out" && edge.to_port == "diffuse_light" }.should be_true
        graph.nodes.values.map(&.type).should contain("scene_light")
        graph.nodes.values.map(&.type).should contain("step")
        graph.nodes.values.map(&.type).should contain("sum_lights")
        Garnet::SceneData::MaterialGraphCompiler.compile(graph).ok?.should be_true
        mode.find_graph_node("surface output").should eq("out")
        custom_ids = frame.call.accessibility.compact_map(&.test_id)
        custom_ids.should_not contain("materials-pbr-controls")
        custom_ids.should_not contain("materials-expose:out:coat")
        click.call("materials-physical")
        click.call("materials-pbr-controls")
        pbr_ids = frame.call.accessibility.compact_map(&.test_id)
        %w[receive_shadow coat coat_roughness coat_normal].each do |port|
          pbr_ids.should contain("materials-expose:out:#{port}")
        end
        click.call("materials-pbr-controls")
        frame.call.accessibility.compact_map(&.test_id).should_not contain("materials-expose:out:coat")
        graph.edges.any? { |edge| edge.to_port == "diffuse_light" }.should be_false
        editor.run_command("workspace.undo")
        graph.edges.any? { |edge| edge.to_port == "diffuse_light" }.should be_true
        editor.run_command("workspace.undo")
        graph.to_json.should eq(original)
        click.call("materials-layer-add")
        click.call("materials-layer-add")
        ids = frame.call.accessibility.compact_map(&.test_id)
        ids.should contain("materials-expose:layer2:mask")
        ids.should contain("materials-expose:layer2:normal_b")
        ids.should_not contain("materials-expose:layer2:base_color_a")
        click.call("materials-layer-up:layer1")
        graph.edges.any? { |edge| edge.from_node == "layer1" && edge.to_node == "out" }.should be_true
        click.call("materials-layer-remove:layer2")
        graph.nodes.has_key?("layer2").should be_false
        editor.run_command("workspace.undo")
        graph.nodes.has_key?("layer2").should be_true
        click.call("materials-layer-instances")
        graph.settings.instance_layers?.should be_true
        click.call("materials-layer:layer1")
        click.call("materials-layer-source:layer1:values")
        graph.nodes["layer1"].inputs["layer_source"].as_s.should eq("values")
        mode.save.should be_true
        base = mode.create_instance("matgraph.moss") || fail "No material created"
        MaterialsWorkbenchFixture.wait_import(editor, session)
        mode.open_asset(base)
        click.call("materials-choose:mgLayerAsset_layer1")
        click.call("materials-pick:mat.wood_dark")
        click.call("materials-visible:layer1")
        mode.save.should be_true
        child = mode.create_instance(base) || fail "No child created"
        MaterialsWorkbenchFixture.wait_import(editor, session)
        mode.open_asset(child)
        doc = session.data(child).document
        frame.call.accessibility.find! { |item| item.test_id == "materials-visible:layer1" }.label.should eq("Show Layer 1")
        inherited = editor.mode_snapshot["instance_layers"][0]
        inherited["visibility_origin"].as_s.should eq("inherited:#{base}")
        inherited["visible"].as_bool.should be_false
        inherited["asset_key"].as_s.should eq("mgLayerAsset_layer1")
        inherited["asset"].as_s.should eq("mat.wood_dark")
        inherited["asset_origin"].as_s.should eq("inherited:#{base}")
        click.call("materials-use-graph:layer1")
        doc.values["mgLayerAsset_layer1"].raw.should be_nil
        editor.mode_snapshot["instance_layers"][0]["asset"].raw.should be_nil
        click.call("materials-reset:mgLayerAsset_layer1")
        editor.mode_snapshot["instance_layers"][0]["asset"].as_s.should eq("mat.wood_dark")
        click.call("materials-visible:layer1")
        doc.values["mgLayerEnabled_layer1"].as_bool.should be_true
        click.call("materials-instance-up:layer2")
        editor.mode_snapshot["instance_layers"][0]["order_key"].as_s.should eq("mgLayerOrder_layer2")
        doc.values["mgLayerOrder_layer2"].as_f.should eq(1.0)
        doc.values["mgLayerOrder_layer1"].as_f.should eq(0.0)
        editor.run_command("workspace.undo")
        doc.values.keys.sort!.should eq(%w[base mgLayerEnabled_layer1])
        editor.run_command("workspace.redo")
        click.call("materials-reset-order")
        doc.values.keys.sort!.should eq(%w[base mgLayerEnabled_layer1])
        click.call("materials-reset:mgLayerEnabled_layer1")
        doc.values.keys.should eq(["base"])
        doc.values["base"].as_s.should eq(base)
        frame.call.accessibility.find! { |item| item.test_id == "materials-visible:layer1" }.label.should eq("Show Layer 1")
      ensure
        router.close
        editor.close
      end
    end
  end

  it "previews scoped batch edits and applies only checked materials in one undo step" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("mat.wood")
        frame = -> { editor.frame(1280_f32, 840_f32) }
        click = ->(id : String) do
          view = frame.call
          router.present(view)
          item = view.accessibility.find { |entry| entry.test_id == id } || fail "Missing #{id}"
          router.activate(item.entity).should be_true
          frame.call
        end
        frame.call
        base = session.data("mat.wood").document
        child = session.data("mat.wood_dark").document
        editor.run_command("materials.batch_edit")
        frame.call
        base.values["roughness"].as_f.should eq(0.8)
        child.values["roughness"].as_f.should eq(0.6)
        click.call("materials-batch-op:scale")
        field = frame.call.accessibility.find! { |item| item.test_id == "materials-batch-value" }.entity
        field[Garnet::UI::Editable].field.buffer.replace_all("0.5")
        click.call("materials-batch-value")
        click.call("materials-batch-target:mat.wood")
        click.call("materials-batch-apply")
        base.values["roughness"].as_f.should eq(0.8)
        child.values["roughness"].as_f.should eq(0.3)
        editor.run_command("workspace.undo")
        child.values["roughness"].as_f.should eq(0.6)
        click.call("materials-batch")
        click.call("materials-batch-property:metallic")
        click.call("materials-batch-cancel")
        child.values.has_key?("metallic").should be_false
        mode.open_asset("mat.wood")
        frame.call
        click.call("materials-batch")
        click.call("materials-batch-property:metallic")
        click.call("materials-batch-apply")
        base.values["metallic"].as_f.should eq(0.5)
        # The child gets the same result through inheritance without freezing a local override.
        child.values.has_key?("metallic").should be_false
        editor.run_command("workspace.undo")
        base.values["metallic"].as_f.should eq(0.0)
        click.call("materials-batch")
        click.call("materials-batch-property:emission_strength")
        click.call("materials-batch-op:add")
        click.call("materials-batch-apply")
        base.values["emission_strength"].as_f.should eq(1.5)
        child.values.has_key?("emission_strength").should be_false
        editor.run_command("workspace.save_all")
        session.data("mat.wood").dirty?.should be_false
      ensure
        router.close
        editor.close
      end
    end
  end

  it "fits compact thumbnails into stock functions without overlapping nodes" do
    Garnet::SceneData::MaterialFunctionDocument::STOCK_TEMPLATES.each do |name|
      doc = Garnet::SceneData::MaterialFunctionDocument.stock(name)
      canvas = Garnet::UIGraph::GraphEditor.new(doc.to_ui_graph, MaterialsWorkbenchFixture.font)
      canvas.node_preview = ->(_node : Garnet::UIGraph::Node) { nil.as(Garnet::Graphics::Drawing?) }
      canvas.preview_height = Garnet::Editor::MaterialsMode::NODE_PREVIEW_H
      canvas.boxes.values.each_combination(2) do |pair|
        first, second = pair
        first.rect.intersects?(second.rect).should be_false, "#{name} has overlapping thumbnails"
      end
    end
  end

  it "fits compact previews, graph bounds and RGBA controls while preserving manual navigation" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        frame = -> { editor.frame(960_f32, 630_f32) }
        frame.call
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("mat.wood_dark")
        3.times { frame.call }
        view = frame.call
        item = ->(id : String) { view.accessibility.find! { |entry| entry.test_id == id }.entity }
        rect = ->(id : String) { item.call(id)[Garnet::UI::Box].rect }
        preview = rect.call("materials-preview")
        preview.height.should be >= 90
        panel = rect.call("materials-preview-panel")
        (preview.y + preview.height).should be <= (panel.y + panel.height)
        controls = rect.call("materials-value:tint")
        alpha = rect.call("materials-channel:tint:3")
        (alpha.x + alpha.width).should be <= (controls.x + controls.width + 1)
        router.present(view)
        router.activate(item.call("materials-lighting-menu")).should be_true
        menu = frame.call
        router.present(menu)
        sun = menu.find(role: :menu_item, label: "Sun").first
        router.activate(sun).should be_true
        frame.call
        mode.preview_lighting.should eq(:outdoor_sun)
        view = frame.call
        router.present(view)
        router.activate(item.call("materials-lighting-menu")).should be_true
        menu = frame.call
        router.present(menu)
        router.activate(menu.find(role: :menu_item, label: "Split light").first).should be_true
        frame.call
        mode.preview_shadow.should eq(:split)
        mode.preview_lighting.should eq(:outdoor_sun)
        mode.preview_lighting = :unlit
        mode.preview_shadow.should eq(:off)

        mode.open_asset("matgraph.moss")
        3.times { frame.call }
        canvas = mode.graph_editor || fail "Expected a graph"
        bounds = canvas.content_bounds || fail "Expected node bounds"
        x, y = canvas.to_screen(bounds.x, bounds.y)
        x.should be >= 0
        y.should be >= 0
        (x + bounds.width * canvas.zoom).should be <= canvas.viewport_width
        (y + bounds.height * canvas.zoom).should be <= canvas.viewport_height
        compact_zoom = canvas.zoom
        3.times { editor.frame(1420_f32, 980_f32) }
        canvas.zoom.should be > compact_zoom
        canvas.set_view(35.0, -22.0, 0.7)
        3.times { frame.call }
        {canvas.origin_x, canvas.origin_y, canvas.zoom}.should eq({35.0, -22.0, 0.7})
        canvas.minimap?.should be_true
        editor.run_command("materials.frame_all")
        frame.call
        canvas.zoom.should be_close(compact_zoom, 0.001)
        canvas.minimap?.should be_false
        mode.open_asset("mat.wood_dark")
        frame.call
        mode.open_asset("matgraph.moss")
        3.times { editor.frame(1420_f32, 980_f32) }
        (mode.graph_editor || fail "Expected restored graph").zoom.should be > compact_zoom
      ensure
        router.close
        editor.close
      end
    end
  end

  it "resizes and restores the material workspace without rebuilding the graph or leaking panels" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("matgraph.moss")
        frame = -> { editor.frame(1280_f32, 840_f32) }
        item = ->(id : String) { frame.call.accessibility.find! { |entry| entry.test_id == id }.entity }
        width = -> { item.call("graph-canvas")[Garnet::UI::Box].rect.width }
        height = -> { item.call("materials-preview")[Garnet::UI::Box].rect.height }
        initial = width.call
        canvas = mode.graph_editor || fail "Missing graph"
        dividers = frame.call.find(role: :separator).compact_map { |entity| entity[Garnet::UI::SplitDivider]? }
        horizontal = dividers.reject(&.vertical?)
        horizontal.size.should eq(2)
        horizontal.first.set(0.26_f32)
        width.call.should be < initial - 30
        horizontal.last.set(0.56_f32)
        narrow = width.call
        preview = height.call
        dividers.find!(&.vertical?).set(0.60_f32)
        height.call.should be > preview + 30
        saved = mode.layout_state || fail "Layout not saved"
        signature = mode.layout_signature
        editor.run_command("materials.stack_panels")
        width.call.should be > initial + 200
        mode.layout_signature.should_not eq(signature)
        ids = frame.call.accessibility.compact_map(&.test_id)
        ids.should_not contain("materials-search")
        ids.should_not contain("materials-preview")
        editor.run_command("materials.show_preview")
        height.call.should be > preview
        editor.run_command("materials.previous_layout")
        width.call.should be_close(narrow, 2)
        editor.run_command("materials.reset_layout")
        width.call.should be_close(initial, 2)
        mode.restore_layout_state(saved)
        width.call.should be_close(narrow, 2)
        editor.run_command("materials.reset_layout")
        mode.graph_editor.should be(canvas)
        editor.frame(940_f32, 620_f32)
        compact = editor.frame(940_f32, 620_f32)
        compact.accessibility.find! { |entry| entry.test_id == "graph-canvas" }.entity[Garnet::UI::Box].rect.width.should be > 250
        mode.open_asset("mat.wood")
        frame.call.accessibility.compact_map(&.test_id).should_not contain("materials-side-by-side")
      ensure
        editor.close
      end
    end
  end

  it "compares live bases, isolates overrides and makes instances independent without baking defaults" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("mat.wood_dark")
        frame = -> { editor.frame(1280_f32, 840_f32) }
        click = ->(id : String) do
          view = frame.call
          router.present(view)
          item = view.accessibility.find { |entry| entry.test_id == id } || fail "Missing #{id}"
          router.activate(item.entity).should be_true
          frame.call
        end
        frame.call
        child = session.data("mat.wood_dark").document
        original = child.values.dup
        revision = child.revision
        pixels = -> { (mode.preview_image || fail "Missing material preview").pixels.to_a }
        instance = pixels.call
        (mode.status_summary || fail "Missing summary").should contain("1 override")
        pair = click.call("materials-side-by-side")
        render = ->(view : Garnet::UI::Frame, id : String) { MaterialsWorkbenchFixture.preview_op(view, id).as(Garnet::Graphics::View3DOp).frame }
        left = render.call(pair, "materials-base-stage")
        right = render.call(pair, "materials-stage")
        (left.draws.first.material.physical || fail "Missing base PBR").roughness.should be_close(0.8, 0.001)
        (right.draws.first.material.physical || fail "Missing instance PBR").roughness.should be_close(0.6, 0.001)
        mode.orbit(0.4_f32, 0.1_f32)
        moved = frame.call
        eye = render.call(moved, "materials-stage").eye
        eye.should_not eq(right.eye)
        render.call(moved, "materials-base-stage").eye.should eq(eye)
        {:roughness => :roughness, :metallic => :metallic, :uvs => :uvs, :occlusion => :occlusion, :emission => :emission, :complexity => :shader_complexity}.each do |channel, expected|
          editor.run_command("materials.preview_view_#{channel}").should be_true
          inspected = frame.call
          %w[materials-stage materials-base-stage materials-preview].each do |id|
            render.call(inspected, id).debug_view.to_s.downcase.should eq(expected.to_s.delete('_'))
          end
          editor.mode_snapshot["material_preview"]["debug_view"].as_s.should eq(channel.to_s)
        end
        editor.run_command("materials.preview_view_lit")
        frame.call
        click.call("materials-camera-reset")
        session.data("mat.wood").document.apply(Garnet::SceneData::DataOperation.set(nil, "roughness", JSON::Any.new(0.42)))
        changed = frame.call
        updated = render.call(changed, "materials-base-stage").draws.first.material.physical
        (updated || fail "Missing updated base").roughness.should be_close(0.42, 0.001)
        render.call(changed, "materials-stage").draws.first.material.physical.should eq(right.draws.first.material.physical)
        editor.mode_snapshot["comparison"].as_s.should eq("side_by_side")
        editor.run_command("materials.compare_side_by_side")
        frame.call.accessibility.compact_map(&.test_id).should_not contain("materials-base-stage")
        child.revision.should eq(revision)
        click.call("materials-compare").accessibility.compact_map(&.test_id).should contain("materials-comparing")
        parent = pixels.call
        (parent == instance).should be_false
        session.data("mat.wood").document.apply(Garnet::SceneData::DataOperation.set(nil, "roughness", JSON::Any.new(0.22)))
        frame.call
        (pixels.call == parent).should be_false
        click.call("materials-compare")
        (pixels.call == instance).should be_true
        ids = click.call("materials-overrides").accessibility.compact_map(&.test_id)
        ids.should contain("materials-row:roughness")
        ids.should_not contain("materials-row:tint")
        ids.should_not contain("materials-row:base")
        child.revision.should eq(revision)

        mode.set_property("alpha", JSON::Any.new("blend"))
        frame.call.accessibility.compact_map(&.test_id).should contain("materials-row:alpha")
        click.call("materials-reset-all")
        child.values.should eq({"base" => JSON::Any.new("mat.wood")})
        mode.history(true)
        frame.call
        child.values["alpha"].as_s.should eq("blend")
        child.values["roughness"].as_f.should eq(0.6)
        mode.history(true)
        frame.call
        child.values.should eq(original)

        ids = click.call("materials-detach").accessibility.compact_map(&.test_id)
        ids.should_not contain("materials-compare")
        child.values.keys.sort!.should eq(%w[metallic roughness tint])
        child.values["roughness"].as_f.should eq(0.6)
        (pixels.call == instance).should be_true
        mode.history(true)
        frame.call
        child.values.should eq(original)
        mode.last_chain.should eq(%w[mat.wood_dark mat.wood])
        click.call("materials-choose:base").accessibility.compact_map(&.test_id).should contain("materials-pick:mat.wood")
        mode.open_asset("mat.wood")
        click.call("materials-choose:base").accessibility.compact_map(&.test_id).should_not contain("materials-pick:mat.wood_dark")
      ensure
        router.close
        editor.close
      end
    end
  end

  it "browses categorized library with Used-by counts, edits graphs interactively via UI, creates instances, and edits .slang" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover

      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      router = Garnet::UI::Router.new
      begin
        editor.frame(1280_f32, 840_f32)
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        frame = editor.frame(1280_f32, 840_f32)
        router.present(frame)

        # Plugin registries were loaded into MaterialsMode.
        mode.node_registry.node?("custom_rim").should_not be_nil
        mode.node_registry.domain?("water_surface").should_not be_nil
        mode.plugin_shapes.map(&.id).should contain(:diamond)

        # Left library lists all 4 categories + Used-by counts.
        ids = frame.accessibility.compact_map(&.test_id)
        %w[materials-search materials-new:material materials-new:material_graph
          materials-new:material_function materials-new:shader
          materials-asset:mat.wood materials-asset:matgraph.moss
          materials-asset:matfn.wind materials-asset:shader.glow
          materials-used-by:mat.wood].each do |tid|
          ids.should contain(tid)
        end
        used_label = frame.accessibility.find! { |item| item.test_id == "materials-used-by:mat.wood" }.label
        used_label.should eq("Used by 1")

        mode.open_asset("mat.wood_dark")
        frame = editor.frame(1280_f32, 840_f32)
        router.present(frame)
        controls = frame.accessibility.compact_map(&.test_id)
        %w[materials-stage materials-assign materials-value:tint materials-channel:tint:3 materials-choose:texture materials-choice:alpha:blend].each do |tid|
          controls.should contain(tid)
        end
        router.activate(frame.accessibility.find! { |item| item.test_id == "materials-choice:alpha:blend" }.entity).should be_true
        editor.frame(1280_f32, 840_f32)
        session.data("mat.wood_dark").document.values["alpha"].as_s.should eq("blend")
        mode.history(true).should be_true
        session.data("mat.wood_dark").document.values.has_key?("alpha").should be_false

        # Search filters the library.
        mode.search_query = "moss"
        filtered_ids = editor.frame(1280_f32, 840_f32).accessibility.compact_map(&.test_id)
        filtered_ids.should contain("materials-asset:matgraph.moss")
        filtered_ids.should_not contain("materials-asset:shader.glow")
        mode.search_query = ""
        editor.frame(1280_f32, 840_f32)

        # Open Material Graph -> interactive UIGraph::GraphEditor canvas + 4-backend status + stats + generated Slang.
        mode.open_asset("matgraph.moss")
        frame = editor.frame(1280_f32, 840_f32)
        router.present(frame)
        mode.graph_editor.should_not be_nil
        mode.last_compile.should_not(be_nil).ok?.should be_true
        gids = frame.accessibility.compact_map(&.test_id)
        %w[graph-canvas materials-palette-toggle materials-node-previews materials-collapse-fn
          materials-create-instance materials-compile materials-stats materials-toggle-generated
          materials-backend:SPIR-V materials-backend:MSL materials-backend:GLSL materials-backend:HLSL
          materials-param:moss_scale].each do |tid|
          gids.should contain(tid)
        end

        router.activate(frame.accessibility.find! { |item| item.test_id == "materials-param:moss_scale" }.entity).should be_true
        frame = editor.frame(1280_f32, 840_f32)
        router.present(frame)
        frame.accessibility.compact_map(&.test_id).should contain("materials-input:n:scale")
        frame.accessibility.compact_map(&.test_id).should_not contain("materials-expose:n:scale")

        input = frame.accessibility.find! { |item| item.test_id == "materials-param-name:moss_scale" }.entity
        set_field = ->(key : String, value : String) do
          entity = frame.accessibility.find! { |item| item.test_id == "materials-param-#{key}:moss_scale" }.entity
          entity[Garnet::UI::Editable].field.buffer.replace_all(value)
        end
        set_field.call("group", "Vegetation")
        set_field.call("min", "1")
        set_field.call("max", "0")
        router.activate(input).should be_true
        frame = editor.frame(1280_f32, 840_f32)
        frame.accessibility.compact_map(&.test_id).should contain("materials-rename-error:moss_scale")
        frame.accessibility.compact_map(&.test_id).should contain("materials-group:Moss")
        router.present(frame)
        set_field.call("max", "12")
        input[Garnet::UI::Editable].field.buffer.replace_all("bad name")
        router.activate(input).should be_true
        frame = editor.frame(1280_f32, 840_f32)
        frame.accessibility.compact_map(&.test_id).should contain("materials-rename-error:moss_scale")
        router.present(frame)
        input[Garnet::UI::Editable].field.buffer.replace_all("patch_size")
        router.activate(frame.accessibility.find! { |item| item.test_id == "materials-rename:moss_scale" }.entity).should be_true
        frame = editor.frame(1280_f32, 840_f32)
        frame.accessibility.find! { |item| item.test_id == "materials-binding:patch_size" }.label.should eq("Saved key · moss_scale")
        frame.accessibility.compact_map(&.test_id).should contain("materials-group:Vegetation")
        changed = session.document("matgraph.moss").asset_document.as(Garnet::SceneData::MaterialGraphDocument).parameters.first
        changed.minimum.should eq(1.0)
        changed.maximum.should eq(12.0)
        mode.find_graph_node("Vegetation").should eq("n")
        mode.find_graph_node("moss_scale").should eq("n")
        mode.find_graph_node("patch_size").should eq("n")
        mode.history(true)
        frame = editor.frame(1280_f32, 840_f32)
        router.present(frame)
        frame.accessibility.compact_map(&.test_id).should contain("materials-param:moss_scale")

        # Click "+ Add Node" palette via UI router, filter palette, and add a `fresnel` node interactively.
        router.activate(frame.accessibility.find! { |item| item.test_id == "materials-palette-toggle" }.entity).should be_true
        mode.palette_query = "fresnel"
        frame = editor.frame(1280_f32, 840_f32)
        router.present(frame)
        mode.show_palette?.should be_true
        add_btn = frame.accessibility.find! { |item| item.test_id == "materials-add-node:fresnel" }
        router.activate(add_btn.entity).should be_true
        mode.palette_query = ""
        editor.frame(1280_f32, 840_f32)
        graph_doc = session.document("matgraph.moss").asset_document.as(Garnet::SceneData::MaterialGraphDocument)
        graph_doc.nodes.values.any?(&.type.==("fresnel")).should be_true

        # Also test interactive UI::TestDriver pointer selection & port wiring on UIGraph::GraphEditor.
        standalone_ed = Garnet::UIGraph::GraphEditor.new(graph_doc.to_ui_graph, MaterialsWorkbenchFixture.font)
        standalone_ed.on_edit = ->(ops : Array(Garnet::UIGraph::Operation)) do
          mode.apply_graph_ops(Garnet::SceneData::MaterialGraphOps.ui_operations_to_json(ops))
          standalone_ed.graph = graph_doc.to_ui_graph
          nil
        end
        gdriver = Garnet::UIGraph::GraphTestDriver.new(standalone_ed, 700, 480)
        gdriver.find("graph-node:col").should_not be_nil
        gdriver.find("graph-port:col:rgb").should_not be_nil
        gdriver.click("graph-node:col")
        standalone_ed.selection.nodes.should contain("col")
        gdriver.drag("graph-port:n:out", "graph-port:out:metallic")
        graph_doc.edges.any? { |e| e.from_node == "n" && e.to_node == "out" && e.to_port == "metallic" }.should be_true

        mode.reveal_reference(["matgraph.moss", "col"]).should be_true
        mode.attachment_sources.first.capture.text.should contain("fresnel")
        snapshot = mode.attachment_sources.last.capture
        snapshot.target.should eq("garnet://materials/matgraph.moss/col")
        JSON.parse(snapshot.text)["nodes"][0]["type"].as_s.should eq("color")
        mode.reveal_reference(["matgraph.moss", "deleted"]).should be_false

        # Toggle Generated Slang strip via command palette.
        editor.run_command("materials.show_generated")
        frame = editor.frame(1280_f32, 840_f32)
        mode.show_generated?.should be_true
        slang_node = frame.accessibility.find! { |item| item.test_id == "materials-generated-slang" }
        slang_node.label.to_s.should contain("import garnet.lighting;")

        mode.apply_graph_ops(JSON.parse(%([{"op":"set_domain","blend":"blend","casts_shadow":false}])).as_a)
        # Save dirty graph so create_instance can import a new material asset.
        mode.save.should be_true
        inst_id = mode.create_instance("matgraph.moss") || fail "No instance created"
        MaterialsWorkbenchFixture.wait_import(editor, session)
        File.file?(File.join(project.asset_root, session.asset_path(inst_id))).should be_true
        missing = expect_raises(Garnet::SceneData::Error) { project.validate_material_bakes(session.database) }
        missing.domain_code.should eq("missing_bake")
        missing.path.should eq("materials/moss.matgraph.json")
        mode.open_asset("shader.glow")
        editor.run_command("materials.check_bakes")
        mode.open_reference.should eq("matgraph.moss")
        inst_doc = session.data(inst_id).document
        inst_doc.schema.id.should eq("garnet.material_asset.matgraph.moss")
        inst_doc.schema.field?("moss_scale").should_not be_nil
        inst_doc.values.should be_empty
        mode.open_asset(inst_id)
        2.times do |step|
          frame = editor.frame(1280_f32, 840_f32)
          router.present(frame)
          ids = frame.accessibility.compact_map(&.test_id)
          ids.includes?("materials-slider:moss_scale").should eq(step == 0)
          router.activate(frame.accessibility.find! { |item| item.test_id == "materials-group:Moss" }.entity).should be_true
        end
        editor.frame(1280_f32, 840_f32).accessibility.compact_map(&.test_id).should contain("materials-slider:moss_scale")
        mode.set_property("moss_scale", JSON::Any.new(14.0))
        mode.open_asset("matgraph.moss")
        frame = editor.frame(1280_f32, 840_f32)
        router.present(frame)
        router.activate(frame.accessibility.find! { |item| item.test_id == "materials-param:moss_scale" }.entity).should be_true
        frame = editor.frame(1280_f32, 840_f32)
        router.present(frame)
        limit = frame.accessibility.find! { |item| item.test_id == "materials-param-max:moss_scale" }.entity
        limit[Garnet::UI::Editable].field.buffer.replace_all("12")
        router.activate(limit).should be_true
        frame = editor.frame(1280_f32, 840_f32)
        frame.accessibility.find! { |item| item.test_id == "materials-rename-error:moss_scale" }.label.to_s.should contain(inst_id)
        inst_doc.resolved["moss_scale"].as_f.should eq(14.0)
        mode.open_asset(inst_id)
        mode.reset_override("moss_scale")
        mode.open_asset("matgraph.moss")
        editor.frame(1280_f32, 840_f32)
        inst_doc.resolved["alpha"].as_s.should eq("blend")
        inst_doc.resolved["casts_shadow"].as_bool.should be_false
        mode.apply_graph_ops(JSON.parse(%([{"op":"set_domain","blend":"additive","casts_shadow":true}])).as_a)
        editor.frame(1280_f32, 840_f32)
        inst_doc.resolved["alpha"].as_s.should eq("additive")
        inst_doc.resolved["casts_shadow"].as_bool.should be_true
        mode.history(true)
        editor.frame(1280_f32, 840_f32)
        inst_doc.resolved["alpha"].as_s.should eq("blend")

        # Open Material Function and verify inspector.
        mode.open_asset("matfn.wind")
        frame = editor.frame(1280_f32, 840_f32)
        frame.accessibility.compact_map(&.test_id).should contain("materials-stock-fn:parallax_pom")

        # Open .slang Shader -> CodePane + live reflection.
        mode.open_asset("shader.glow")
        frame = editor.frame(1280_f32, 840_f32)
        shader = mode.shader_code_pane.try(&.active_buffer) || fail "Missing shader buffer"
        shader.language.try(&.id).should eq("slang")
        shader.select(4, 0)
        selected = editor.mode_snapshot["selection"]
        selected["text"].as_s.should eq(shader.text.byte_slice(0, 4))
        shader.select(0, 0)
        editor.mode_snapshot["selection"].raw.should be_nil
        editor.reveal_reference(selected["target"].as_s.sub("/B0-4-", "/B0-5-")).should be_false
        editor.reveal_reference(selected["target"].as_s).should be_true
        shader.selected_text.should eq(selected["text"].as_s)
        sids = frame.accessibility.compact_map(&.test_id)
        sids.should contain("code-editor-surface")
        sids.should contain("materials-reflected:tint")
        sids.should contain("materials-reflected:roughness")
        sids.should contain("materials-reflected:doubleBright")

        # Multi-shape commands, lighting rig, debug view, and drag-to-orbit.
        editor.run_command("materials.preview_cube")
        mode.preview_shape.should eq(:cube)
        editor.run_command("materials.preview_cylinder")
        mode.preview_shape.should eq(:cylinder)
        editor.run_command("materials.preview_plane")
        mode.preview_shape.should eq(:plane)
        mode.preview_lighting = :dusk
        mode.preview_debug_view = :normals
        before_yaw = mode.preview_yaw
        mode.orbit(0.4_f32, -0.1_f32)
        mode.preview_yaw.should be_close(before_yaw + 0.4_f32, 0.001_f32)

        # Batch edit scales roughness across mat.wood and its child mat.wood_dark in 1 undoable transaction.
        count = mode.batch_edit("mat.wood", "roughness", scale: 0.9)
        count.should eq(2)
        session.data("mat.wood").document.values["roughness"].as_f.should be_close(0.72, 0.001)
        session.data("mat.wood_dark").document.values["roughness"].as_f.should be_close(0.54, 0.001)
        session.transactions.undo.should_not be_nil
        session.data("mat.wood").document.values["roughness"].as_f.should be_close(0.8, 0.001)
      ensure
        router.close
        editor.close
      end
    end
  end

  it "exposes compile_material and render_material_preview over MCP" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      begin
        editor.frame(1280_f32, 840_f32)
        url = editor.start_mcp

        active = editor.mode
        read = MaterialsWorkbenchFixture.call_mcp(editor, url, "get_mode_context", {"mode" => JSON::Any.new("materials")})
        read["structuredContent"]["mode"].as_s.should eq("materials")
        read["structuredContent"]["material_preview"].raw.should be_nil
        editor.mode.should eq(active)
        focus = MaterialsWorkbenchFixture.call_mcp(editor, url, "reveal_reference", {"target" => JSON::Any.new("garnet://materials/matgraph.moss/col")})
        focus["structuredContent"]["ids"].as_a.map(&.as_s).should eq(["col"])
        state = MaterialsWorkbenchFixture.call_mcp(editor, url, "get_state")["structuredContent"]["active_context"]
        state["document"].as_s.should eq("matgraph.moss")
        state.as_h.has_key?("selection").should be_false
        current = MaterialsWorkbenchFixture.call_mcp(editor, url, "get_mode_context")["structuredContent"]
        current["selection"]["target"].as_s.should eq("garnet://materials/matgraph.moss/col")
        current["material_preview"]["measuring"].as_bool.should be_false
        current["material_preview"]["unavailable"].as_s.should eq("GPU timestamps unavailable")
        JSON.parse(current["selection"]["text"].as_s)["nodes"][0]["type"].as_s.should eq("color")

        compiled = MaterialsWorkbenchFixture.call_mcp(editor, url, "compile_material", {
          "asset" => JSON::Any.new("matgraph.moss"),
        })
        compiled["isError"].as_bool.should be_false
        body = compiled["structuredContent"]
        fail body["diagnostics"].to_json unless body["ok"].as_bool
        body["domain"].as_s.should eq("surface")
        body["slang"].as_s.should contain("import garnet.lighting;")
        body["backends"].as_a.map(&.["backend"].as_s).should eq(%w[SPIR-V MSL GLSL HLSL])
        body["backends"].as_a.all? { |backend| backend["ok"].raw != false }.should be_true
        body["stats"]["alu_estimate"].as_i.should be > 10
        {% if flag?(:material_native) %}
          body["compiled_stages"][0]["spirv"]["metal"]["instructions"].as_i.should be > 0
        {% end %}
        body["uniforms"].as_a.map(&.["name"].as_s).should eq(["moss_scale"])

        slang_res = MaterialsWorkbenchFixture.call_mcp(editor, url, "compile_material", {
          "asset" => JSON::Any.new("shader.glow"),
        })["structuredContent"]
        fail slang_res["diagnostics"].to_json unless slang_res["ok"].as_bool
        slang_res["uniforms"].as_a.map(&.["name"].as_s).should contain("doubleBright")

        preview = MaterialsWorkbenchFixture.call_mcp(editor, url, "render_material_preview", {
          "asset"      => JSON::Any.new("matgraph.moss"),
          "shape"      => JSON::Any.new("cube"),
          "lighting"   => JSON::Any.new("outdoor_sun"),
          "debug_view" => JSON::Any.new("lit"),
          "size"       => JSON::Any.new(64_i64),
        })
        preview["isError"].as_bool.should be_false
        meta = preview["structuredContent"]
        meta["width"].as_i.should eq(64)
        meta["height"].as_i.should eq(64)
        meta["shape"].as_s.should eq("cube")
        meta["lighting"].as_s.should eq("outdoor_sun")
        %w[occlusion emission].each do |channel|
          response = MaterialsWorkbenchFixture.call_mcp(editor, url, "render_material_preview", {
            "asset" => JSON::Any.new("matgraph.moss"), "debug_view" => JSON::Any.new(channel),
          })
          response["structuredContent"]["debug_view"].as_s.should eq(channel)
        end
        image_item = preview["content"][0]
        image_item["type"].as_s.should eq("image")
        image_item["mimeType"].as_s.should eq("image/png")
        png_bytes = Base64.decode(image_item["data"].as_s)
        png_bytes[0, 8].should eq(Bytes[137, 80, 78, 71, 13, 10, 26, 10])
      ensure
        editor.close
      end
    end
  end
end

{% if flag?(:material_native) %}
  describe "Materials native workflow" do
    it "bakes both quality programs and catches stale inactive branches" do
      MaterialsWorkbenchFixture.with_project do |root, factory|
        graph = Garnet::SceneData::MaterialGraphDocument.blank("unlit")
        graph.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_node","id":"q","type":"quality_branch","inputs":{"high":[1,0,0,1],"low":[0,0,1,1]}},
           {"op":"connect","from":["q","out"],"to":["out","color"]},
           {"op":"set_domain","quality_mode":"both","preview_quality":"low"}]
          JSON
        source = File.join(root, "assets", "materials", "moss.matgraph.json")
        File.write(source, graph.to_json)
        project = Garnet::Editor::Project.open(root)
        plugins = Garnet::Editor::PluginSet.discover
        session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
        editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
          session.active.path, project_session: session, plugins: plugins)
        begin
          editor.frame(1280_f32, 840_f32)
          editor.run_command("workspace.mode.materials")
          mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
          mode.open_asset("matgraph.moss")
          mode.bake_current.should eq("program.matgraph.moss")
          MaterialsWorkbenchFixture.wait_import(editor, session)
          baked = JSON.parse(File.read(source + ".matprog.json"))
          baked["version"].as_i.should eq(3)
          baked["high"]["glsl"].should_not eq(baked["low"]["glsl"])
          project.validate_material_bakes(session.database)
          graph.apply_json([JSON.parse(%({"op":"set_input","node":"q","port":"high","value":[0,1,0,1]}))])
          File.write(source, graph.to_json)
          expect_raises(Garnet::SceneData::Error, /out of date/) { project.validate_material_bakes(session.database) }
        ensure
          editor.close
        end
      end
    end

    it "assigns a canvas instance to a sprite, a camera and a subtree as independent undo steps" do
      MaterialsWorkbenchFixture.with_project do |root, factory|
        graph = Garnet::SceneData::MaterialGraphDocument.blank("sprite")
        source = File.join(root, "assets", "materials", "moss.matgraph.json")
        File.write(source, graph.to_json)
        result = Garnet::SceneData::MaterialGraphCompiler.compile(graph, id: "matgraph.moss")
        live = Garnet::SceneData::Registry.new
        Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
        File.write(source + ".matprog.json", Garnet::SceneData::MaterialProgram.dump(result, live))
        File.write(File.join(root, "assets", "materials", "wood_dark.material.json"),
          %({"version":1,"schema":"garnet.material_asset.matgraph.moss","schema_version":1,"value":{}}))
        template = {"template" => JSON::Any.new("sky")}
        sky = Garnet::SceneData::MaterialGraphDocumentType.new.create_blank(live, template).as(Garnet::SceneData::MaterialGraphDocument)
        sky_source = File.join(root, "assets", "materials", "sky.matgraph.json")
        File.write(sky_source, sky.to_json)
        File.write(sky_source + Garnet::Content::AssetDatabase::SIDECAR,
          {guid: UUID.random.to_s, kind: "material_graph", id: "matgraph.sky", settings: {} of String => String}.to_json)
        File.write(File.join(root, "assets", "materials", "sky.material.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
          {guid: UUID.random.to_s, kind: "material", id: "mat.sky", settings: {} of String => String}.to_json)
        sky_result = Garnet::SceneData::MaterialGraphCompiler.compile(sky, id: "matgraph.sky")
        Garnet::Editor::MaterialBuild.compile(sky_result, live, ENV["GARNET_HOME"])
        File.write(sky_source + ".matprog.json", Garnet::SceneData::MaterialProgram.dump(sky_result, live))
        File.write(File.join(root, "assets", "materials", "sky.material.json"),
          %({"version":1,"schema":"garnet.material_asset.matgraph.sky","schema_version":1,"value":{}}))
        File.write(File.join(root, "assets", "level.json"), <<-JSON)
          {"version":1,"root":{"id":"level","children":[
            {"id":"cam","components":[{"type":"garnet.camera3d","version":1,"values":{}},
              {"type":"garnet.post_process3d","version":1,"values":{}}]},
            {"id":"hero","components":[
            {"type":"garnet.transform2d","version":1,"values":{}},
            {"type":"garnet.sprite2d","version":1,"values":{"width":16,"height":16}}]}]}}
          JSON
        project = Garnet::Editor::Project.open(root)
        plugins = Garnet::Editor::PluginSet.discover
        make_registry = ->(proj : Garnet::Editor::Project) {
          registry = factory.call(proj)
          Garnet::SceneData::Standard2D.register(registry)
          Garnet::SceneData::Standard3D.register(registry)
          registry
        }
        session = Garnet::Editor::ProjectSession.new(project, make_registry, documents: plugins.document_registry)
        editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
          session.active.path, project_session: session, plugins: plugins)
        begin
          frame = -> { editor.frame(1280_f32, 840_f32) }
          frame.call
          editor.select_node("hero")
          editor.set_view_2d
          editor.viewport.set_camera_2d(0_f32, 0_f32, 4_f32)
          frame.call
          bounds = editor.viewport.scene_bounds || fail "No scene viewport"
          x = bounds.x + bounds.width / 2
          y = bounds.y + bounds.height / 2
          editor.viewport.material_target(x, y).should eq("hero")
          editor.toggle_locked
          editor.viewport.material_target(x, y).should be_nil
          editor.toggle_locked
          expect_raises(ArgumentError, /compiled Sprite/) { editor.assign_material("hero", "mat.wood") }
          editor.run_command("workspace.mode.materials")
          mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
          mode.open_asset("mat.wood_dark")
          router = Garnet::UI::Router.new
          click = ->(id : String) do
            view = frame.call
            router.present(view)
            router.activate(view.accessibility.find! { |item| item.test_id == id }.entity).should be_true
            frame.call
          end
          click.call("materials-assign")
          doc = editor.document
          doc.preview["hero"][Garnet::Scene::Components::MaterialRef2D].material.should eq("mat.wood_dark")
          original = editor.canvas_library["mat.wood_dark"]?.not_nil!.pass
          editor.canvas_library.advance(1)
          editor.canvas_library["mat.wood_dark"]?.not_nil!.pass.should be(original)
          editor.select_node("cam")
          expect_raises(ArgumentError, /compiled Sprite/) { editor.assign_material("cam", "mat.wood") }
          click.call("materials-assign")
          mode.open_asset("mat.sky")
          frame.call.accessibility.find! { |item| item.test_id == "materials-assign" }.label.should eq("Apply as sky")
          click.call("materials-assign")
          mode.open_asset("mat.wood_dark")
          doc.preview["cam"][Garnet::Scene::Components::SkyMaterial3D].material.should eq("mat.sky")
          doc.preview["cam"][Garnet::Scene::Components::PostProcessRef3D].material.should eq("mat.wood_dark")
          doc.undo.should be_true
          doc.component_types("cam").should_not contain("garnet.sky_material3d")
          frame.call.accessibility.compact_map(&.test_id).should_not contain("materials-assign-post")
          editor.run_command("workspace.mode.scenes")
          frame.call
          # The full built-in lens inspector precedes the camera material.
          camera_choices = editor.frame(1280_f32, 4000_f32).accessibility.compact_map(&.test_id)
          camera_choices.should contain("asset-option:cam:garnet.camera_material3d:material:mat.wood_dark")
          camera_choices.should_not contain("asset-option:cam:garnet.camera_material3d:material:mat.wood")
          doc.undo.should be_true
          doc.component_types("cam").should_not contain("garnet.camera_material3d")
          doc.component_types("cam").should contain("garnet.post_process3d")
          editor.run_command("workspace.mode.materials")
          editor.select_node("level")
          click.call("materials-assign-post")
          doc.preview["level"][Garnet::Scene::Components::PostProcessRef2D].material.should eq("mat.wood_dark")
          editor.run_command("workspace.mode.scenes")
          frame.call
          choices = frame.call.accessibility.compact_map(&.test_id)
          choices.should contain("asset-option:level:garnet.post_process2d:material:mat.wood_dark")
          choices.should_not contain("asset-option:level:garnet.post_process2d:material:mat.wood")
          editor.viewport.play(session.registry)
          frame.call
          times = [] of Float32
          editor.canvas_library.animate("clock") do |time|
            times << time
            Garnet::Scene::Material2D.new(original)
          end
          editor.viewport.advance(20.milliseconds)
          editor.canvas_library["clock"]?
          editor.viewport.paused = true
          editor.viewport.advance(20.milliseconds)
          editor.canvas_library["clock"]?
          times.size.should eq(1)
          editor.viewport.step
          editor.canvas_library["clock"]?
          times[1].should be > times[0]
          editor.viewport.stop
          doc.undo.should be_true
          doc.component_types("level").should_not contain("garnet.post_process2d")
          doc.component_types("hero").should contain("garnet.material2d")
          doc.undo.should be_true
          doc.component_types("hero").should_not contain("garnet.material2d")

          editor.run_command("workspace.mode.materials")
          child = mode.create_instance("mat.wood_dark") || fail "Missing canvas instance"
          MaterialsWorkbenchFixture.wait_import(editor, session)
          mode.open_asset(child)
          click.call("materials-side-by-side")
          mode.seek_preview(1.75_f32)
          pair = frame.call
          %w[materials-base-stage materials-stage].each do |stage|
            draw = MaterialsWorkbenchFixture.preview_op(pair, stage)
            MaterialsWorkbenchFixture.canvas_time(draw).should eq(1.75_f32)
          end
          mesh = click.call("materials-shape:sphere")
          original_program = MaterialsWorkbenchFixture.preview_op(mesh, "materials-base-stage").as(Garnet::Graphics::View3DOp).frame.draws.first.material.program
          now = Time::Span.zero
          mode.clock = -> { now }
          editor.run_command("materials.preview_view_emission").should be_true
          frame.call
          now += 1.second
          frame.call
          editor.job_runner.wait.should be_true
          pair = frame.call
          inspected = %w[materials-base-stage materials-stage].map do |stage|
            MaterialsWorkbenchFixture.preview_op(pair, stage).as(Garnet::Graphics::View3DOp).frame.draws.first.material.program
          end
          inspected.first.should_not be_nil
          inspected.first.should eq(inspected.last)
          inspected.first.should_not eq(original_program)
          canvas = click.call("materials-shape:canvas")
          MaterialsWorkbenchFixture.preview_op(canvas, "materials-stage").should be_a(Garnet::Graphics::PrimitiveOp)
        ensure
          editor.close
        end
      end
    end

    it "previews screen readers against a shared opaque grid" do
      MaterialsWorkbenchFixture.with_project do |root, factory|
        path = File.join(root, "assets", "materials", "moss.matgraph.json")
        graph = Garnet::SceneData::MaterialGraphDocument.blank("unlit")
        graph.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_node","type":"scene_color","id":"grab"},
           {"op":"connect","from":["grab","rgb"],"to":["out","color"]}]
          JSON
        File.write(path, graph.to_json)
        project = Garnet::Editor::Project.open(root)
        plugins = Garnet::Editor::PluginSet.discover
        session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
        editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
          session.active.path, project_session: session, plugins: plugins)
        begin
          frame = -> { editor.frame(1280_f32, 840_f32) }
          frame.call
          editor.run_command("workspace.mode.materials")
          mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
          now = Time::Span.zero
          mode.clock = -> { now }
          mode.open_asset("matgraph.moss")
          frame.call
          now += 1.second
          frame.call
          editor.job_runner.wait.should be_true
          preview = frame.call
          preview.accessibility.compact_map(&.test_id).should contain("materials-scene-color")
          preview.accessibility.find! { |item| item.test_id == "materials-mesh-samplers" }.label.to_s.should contain("0 / 4")
          view = MaterialsWorkbenchFixture.preview_op(preview).as(Garnet::Graphics::View3DOp).frame
          view.draws.size.should eq(2)
          status = editor.mode_snapshot["material_preview"]
          status["reads_scene_color"].as_bool.should be_true
          status["reads_scene_depth"].as_bool.should be_false
          view.shadow.should be_nil
          editor.run_command("materials.preview_shadow_split")
          split = MaterialsWorkbenchFixture.preview_op(frame.call).as(Garnet::Graphics::View3DOp).frame
          split.draws.size.should eq(view.draws.size)
          split.shadow.not_nil!.frames.first.draws.size.should eq(1)
          editor.mode_snapshot["material_preview"]["shadows"].as_s.should eq("split")
          router = Garnet::UI::Router.new
          controls = frame.call
          router.present(controls)
          router.activate(controls.accessibility.find! { |item| item.test_id == "materials-shadows-menu" }.entity).should be_true
          menu = frame.call
          router.present(menu)
          router.activate(menu.find(role: :menu_item, label: "Ground shadow").first).should be_true
          ground = MaterialsWorkbenchFixture.preview_op(frame.call).as(Garnet::Graphics::View3DOp).frame
          ground.draws.size.should eq(view.draws.size + 1)
          ground.draws[1].material.casts_shadow?.should be_false
          editor.run_command("materials.preview_shadow_off")
          MaterialsWorkbenchFixture.preview_op(frame.call).as(Garnet::Graphics::View3DOp).frame.shadow.should be_nil
          view.environment.fog.should be_nil
          editor.run_command("materials.preview_fog")
          fog_frame = frame.call
          fogged = MaterialsWorkbenchFixture.preview_op(fog_frame).as(Garnet::Graphics::View3DOp).frame
          fogged.environment.fog.should_not be_nil
          fogged.environment.ground_fog.should_not be_nil
          editor.mode_snapshot["material_preview"]["fog"].as_bool.should be_true
          router = Garnet::UI::Router.new
          router.present(fog_frame)
          router.activate(fog_frame.accessibility.find! { |item| item.test_id == "materials-preview-fog" }.entity).should be_true
          MaterialsWorkbenchFixture.preview_op(frame.call).as(Garnet::Graphics::View3DOp).frame.environment.fog.should be_nil
          session.document("matgraph.moss").dirty?.should be_false
          source = view.scene_color_source || fail "Missing preview background"
          source.draws.size.should eq(1)
          grid = source.draws.first.material
          grid.unlit?.should be_true
          grid.casts_shadow?.should be_false
          grid.texture.should_not be_nil
        ensure
          editor.close
        end
      end
    end

    it "publishes the canvas preview after the worker finishes and switches back to mesh lighting" do
      MaterialsWorkbenchFixture.with_project do |root, factory|
        path = File.join(root, "assets", "materials", "moss.matgraph.json")
        File.write(path, Garnet::SceneData::MaterialGraphDocument.blank("sprite").to_json)
        project = Garnet::Editor::Project.open(root)
        plugins = Garnet::Editor::PluginSet.discover
        session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
        editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
          session.active.path, project_session: session, plugins: plugins)
        begin
          frame = -> { editor.frame(1280_f32, 840_f32) }
          frame.call
          editor.run_command("workspace.mode.materials")
          mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
          now = Time::Span.zero
          mode.clock = -> { now }
          mode.open_asset("matgraph.moss")
          frame.call
          now += 1.second
          frame.call
          editor.job_runner.wait.should be_true
          view = frame.call
          view.accessibility.compact_map(&.test_id).should contain("materials-sprite")
          view.accessibility.compact_map(&.test_id).should_not contain("materials-lighting:studio")
          first = MaterialsWorkbenchFixture.preview_op(view)
          mode.seek_preview(2.25_f32)
          MaterialsWorkbenchFixture.canvas_time(MaterialsWorkbenchFixture.preview_op(frame.call)).should eq(2.25_f32)
          MaterialsWorkbenchFixture.canvas_time(first).should eq(0_f32)
          mode.toggle_generated
          source = frame.call.accessibility.find! { |item| item.test_id == "materials-generated-slang" }
          source.label.not_nil!.should contain("import garnet.draw2d;")
          rich = source.entity.children.first[Garnet::UI::RichCaption].label
          rich.spans.any? { |span| span.text == "import" }.should be_true
          mode.preview_shape = :sphere
          view = frame.call
          view.accessibility.find! { |item| item.test_id == "materials-generated-slang" }.label.not_nil!.should contain("import garnet.lighting;")
          view.accessibility.compact_map(&.test_id).should contain("materials-lighting:studio")
          mesh_frame = MaterialsWorkbenchFixture.preview_op(view).as(Garnet::Graphics::View3DOp).frame
          mesh_frame.draws.size.should eq(1)
          mesh_frame.environment.time.should eq(2.25_f32)
          mode.seek_preview(3.5_f32)
          MaterialsWorkbenchFixture.preview_op(frame.call).as(Garnet::Graphics::View3DOp).frame.environment.time.should eq(3.5_f32)
          mesh_frame.environment.time.should eq(2.25_f32)
          router = Garnet::UI::Router.new
          router.present(view)
          router.activate(view.accessibility.find! { |item| item.test_id == "materials-shape:canvas" }.entity).should be_true
          frame.call.accessibility.compact_map(&.test_id).should contain("materials-chart")
          mode.bake_current.should eq("program.matgraph.moss")
          MaterialsWorkbenchFixture.wait_import(editor, session)
          project.validate_material_bakes(session.database)
        ensure
          editor.close
        end
      end
    end

    it "pins a socket across selection and edits without publishing the preview program" do
      MaterialsWorkbenchFixture.with_project do |root, factory|
        project = Garnet::Editor::Project.open(root)
        plugins = Garnet::Editor::PluginSet.discover
        session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
        editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
          session.active.path, project_session: session, plugins: plugins)
        router = Garnet::UI::Router.new
        begin
          frame = -> { editor.frame(1280_f32, 840_f32) }
          click = ->(id : String) do
            view = frame.call
            router.present(view)
            router.activate(view.accessibility.find! { |item| item.test_id == id }.entity).should be_true
            frame.call
          end
          frame.call
          editor.run_command("workspace.mode.materials")
          mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
          now = Time::Span.zero
          mode.clock = -> { now }
          mode.open_asset("matgraph.moss")
          frame.call
          now += 1.second
          frame.call
          editor.job_runner.wait.should be_true
          frame.call
          source = session.document("matgraph.moss").asset_document
          revision = source.revision
          programs = session.registry.material_programs.dup
          click.call("materials-debug:roughness")
          now += 1.second
          frame.call
          editor.run_command("materials.preview_view_emission")
          frame.call
          editor.job_runner.wait.should be_true
          now += 1.second
          frame.call
          editor.job_runner.wait.should be_true
          channel = MaterialsWorkbenchFixture.preview_op(frame.call).as(Garnet::Graphics::View3DOp).frame
          channel.debug_view.lit?.should be_true
          channel.draws.first.material.program.should_not be_nil
          editor.mode_snapshot["material_preview"]["debug_view"].as_s.should eq("emission")
          session.registry.material_programs.should eq(programs)
          click.call("materials-debug:lit")
          original = MaterialsWorkbenchFixture.preview_op(frame.call).as(Garnet::Graphics::View3DOp).frame
          original.draws.first.material.program.should_not eq(channel.draws.first.material.program)
          mode.find_graph_node("col").should eq("col")
          click.call("materials-preview-output:col:rgb")
          now += 1.second
          frame.call
          click.call("materials-preview-output:col:rgba")
          click.call("materials-channel:A")
          mode.preview_channel.should eq(3)
          editor.job_runner.wait.should be_true
          mode.preview_output.should eq({"col", "rgba"})
          mode.find_graph_node("moss_scale").should eq("n")
          now += 1.second
          frame.call
          editor.job_runner.wait.should be_true
          view = frame.call
          view.accessibility.find! { |item| item.test_id == "materials-preview-status" }.label.should eq("Unlit · 0 texture samples")
          click.call("materials-preview-focus")
          mode.selected_node_id.should eq("col")
          source.revision.should eq(revision)
          mode.last_compile.try(&.domain).should eq("surface")
          session.registry.material_programs.should eq(programs)
          mode.apply_graph_ops([JSON.parse(%({"op":"set_input","node":"col","port":"value","value":[0,1,0,0]}))])
          frame.call.accessibility.find! { |item| item.test_id == "materials-preview-status" }.label.should eq("Compiling…")
          click.call("materials-preview-final")
          mode.preview_output.should be_nil
          click.call("materials-preview-output:col:rgb")
          mode.apply_graph_ops([JSON.parse(%({"op":"remove_node","id":"col"}))])
          frame.call
          mode.preview_output.should be_nil
        ensure
          router.close
          editor.close
        end
      end
    end

    it "compares compiled stages across edits and clears the pin when switching assets" do
      MaterialsWorkbenchFixture.with_project do |root, factory|
        project = Garnet::Editor::Project.open(root)
        plugins = Garnet::Editor::PluginSet.discover
        session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
        editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
          session.active.path, project_session: session, plugins: plugins)
        router = Garnet::UI::Router.new
        begin
          frame = -> { editor.frame(1280_f32, 840_f32) }
          click = ->(id : String) do
            view = frame.call
            router.present(view)
            router.activate(view.accessibility.find! { |item| item.test_id == id }.entity).should be_true
            frame.call
          end
          frame.call
          editor.run_command("workspace.mode.materials")
          mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
          mode.clock = -> { Time::Span.zero }
          mode.open_asset("matgraph.moss")
          frame.call
          mode.compile_current
          view = click.call("materials-toggle-counts")
          view.accessibility.find! { |item| item.test_id == "materials-counts:metal:instructions" }.label.should_not be_nil
          view.accessibility.find! { |item| item.test_id == "materials-sample-cost" }.label.to_s.should contain("RGBA8")
          view = click.call("materials-source:hlsl")
          view.accessibility.find! { |item| item.test_id == "materials-target-source" }.label.to_s.should contain("SV_Target")
          click.call("materials-source:hlsl")
          click.call("materials-pin-counts")
          mode.arrange_graph
          view = frame.call
          view.accessibility.find! { |item| item.test_id == "materials-counts-baseline" }.label.to_s.should contain("Unchanged")
          view.accessibility.any? { |item| item.test_id == "materials-source:hlsl" }.should be_true
          mode.apply_graph_ops([JSON.parse(%({"op":"disconnect","to":["out","roughness"]}))])
          frame.call
          mode.compile_current
          view = frame.call
          view.accessibility.find! { |item| item.test_id == "materials-counts:metal:instructions" }.label.to_s.should contain("(-")
          mode.apply_graph_ops([JSON.parse(%({"op":"set_input","node":"out","port":"world_offset","value":[0,1,0]}))])
          frame.call
          mode.last_compile.not_nil!.compiled_stages.should be_empty
          mode.compile_current
          view = click.call("materials-counts-stage:surface:vertex")
          view.accessibility.find! { |item| item.test_id == "materials-counts:metal:instructions" }.label.to_s.should_not contain("(")
          mode.open_asset("shader.glow")
          frame.call
          mode.compile_current
          view = frame.call
          view.accessibility.find! { |item| item.test_id == "materials-pin-counts" }.label.should eq("Pin counts")
        ensure
          router.close
          editor.close
        end
      end
    end

    it "builds after idle, bakes the graph and opens the result outside the editor" do
      MaterialsWorkbenchFixture.with_project do |root, factory|
        project = Garnet::Editor::Project.open(root)
        plugins = Garnet::Editor::PluginSet.discover
        session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
        editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
          session.active.path, project_session: session, plugins: plugins)
        begin
          editor.frame(1280_f32, 840_f32)
          editor.run_command("workspace.mode.materials")
          mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
          now = Time::Span.zero
          mode.clock = -> { now }
          mode.open_asset("matgraph.moss")
          editor.frame(1280_f32, 840_f32)
          now += 1.second
          editor.frame(1280_f32, 840_f32)
          editor.job_runner.wait.should be_true
          editor.frame(1280_f32, 840_f32)
          mode.last_compile.not_nil!.backends.all?(&.ok).should be_true
          mode.arrange_graph
          editor.frame(1280_f32, 840_f32)
          mode.last_compile.not_nil!.backends.all?(&.ok).should be_true
          mode.save.should be_true
          mode.bake_current.should eq("program.matgraph.moss")
          MaterialsWorkbenchFixture.wait_import(editor, session)
          project.validate_material_bakes(session.database)
          frame = editor.frame(1280_f32, 840_f32)
          frame.accessibility.find! { |item| item.test_id == "materials-bake-status" }.label.should eq("Bake current")
          graph = session.document("matgraph.moss").asset_document.as(Garnet::SceneData::MaterialGraphDocument)
          graph.apply_json(JSON.parse(%([{"op":"set_domain","blend":"cutout","casts_shadow":false,"double_sided":true}])).as_a)
          graph.apply_json(JSON.parse(%([{"op":"rename_parameter","name":"moss_scale","to":"patch_size"}])).as_a)
          frame = editor.frame(1280_f32, 840_f32)
          frame.accessibility.find! { |item| item.test_id == "materials-bake-status" }.label.should eq("Rebake required")
          graph.apply_json(JSON.parse(%([{"op":"set_input","node":"n","port":"scale","value":6.0}])).as_a)
          frame = editor.frame(1280_f32, 840_f32)
          frame.accessibility.find! { |item| item.test_id == "materials-bake-status" }.label.should eq("Rebake required")
          mode.save.should be_true
          expect_raises(Garnet::SceneData::Error, /out of date/) { project.validate_material_bakes(session.database) }
          mode.bake_current.should eq("program.matgraph.moss")
          MaterialsWorkbenchFixture.wait_import(editor, session)
          project.validate_material_bakes(session.database)
          registry = factory.call(project)
          database = project.database(registry)
          project.prepare(database, registry)
          surface = Garnet::SceneData::MaterialAssets.build(registry, "garnet.material_asset.matgraph.moss",
            {"moss_scale" => JSON::Any.new(3.0)})
          surface.alpha.cutout?.should be_true
          surface.double_sided?.should be_true
          surface.casts_shadow?.should be_false
          schema = registry.data_schema("garnet.material_asset.matgraph.moss")
          (schema.field?("moss_scale") || fail "Missing saved binding").label.should eq("Patch size")
          field = surface.program.not_nil!.parameter_field?("moss_scale").not_nil!
          inherited = Garnet::SceneData::MaterialAssets.build(registry, "garnet.material_asset.matgraph.moss",
            Garnet::SceneData::Registry::Values.new)
          Garnet::SceneData::ShaderMaterials.encode(field, inherited.parameters.not_nil!).as_f.should be_close(6.0, 0.001)
          Garnet::SceneData::ShaderMaterials.encode(field, surface.parameters.not_nil!).as_f.should be_close(3.0, 0.001)
        ensure
          editor.close
        end
      end
    end
  end
{% end %}

describe "Material preview GPU measurements" do
  it "counts resolved preview frames once, sums split phases and excludes late and invalid samples" do
    timer = Garnet::Graphics::GPUTimings.new
    run = Garnet::Editor::MaterialGPUCapture.new(timer, Time::Span.zero)
    pass = Garnet::Graphics::GPUPassTiming
    timer.publish([pass.new("scene", 5.0), pass.new("material.preview.old", 42.0)])
    run.poll
    timer.publish([pass.new(run.label, Float64::NAN)])
    run.poll
    timer.publish([pass.new(run.label, 0.0)])
    run.poll
    run.count.should eq(0)
    4.times do
      timer.publish([pass.new(run.label, 100.0)])
      run.poll
      run.poll
    end
    30.times do |i|
      timer.publish([pass.new("editor.ui", 90.0), pass.new(run.label, i.to_f64 + 0.75, 0.1, 0.2),
                     pass.new(run.label, 0.25, 0.05, 0.1)])
      run.poll
      run.poll
    end
    stats = run.result.should_not be_nil
    stats.median.should eq(15.5)
    stats.p95.should eq(29.0)
    stats.vertex.should_not(be_nil).should be_close(0.15, 1e-6)
    stats.fragment.should_not(be_nil).should be_close(0.3, 1e-6)
  end

  it "measures the live stage on demand, compares like views and stops on changes or a timeout" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      begin
        now = Time::Span.zero
        tick = -> { editor.frame(1280_f32, 840_f32) }
        tick.call
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.clock = -> { now }
        mode.open_asset("mat.wood")
        tick.call
        editor.run_command("materials.measure_gpu")
        mode.gpu_capture.should be_nil
        timer = Garnet::Graphics::GPUTimings.new
        editor.gpu_timings = timer
        tick.call
        2.times do |round|
          editor.run_command("materials.measure_gpu").should be_true
          tick.call
          run = mode.gpu_capture.should_not be_nil
          timer.enabled?.should be_true
          34.times do
            timer.publish([Garnet::Graphics::GPUPassTiming.new(run.label, 0.5 + round)])
            tick.call
          end
          mode.gpu_capture.should be_nil
          tick.call
          timer.enabled?.should be_false
          result = mode.gpu_result.should_not be_nil
          result.stats.median.should eq(0.5 + round)
          result.stats.vertex.should be_nil
          if round == 0
            editor.run_command("materials.pin_gpu")
            mode.set_property("roughness", JSON::Any.new(0.4))
            tick.call
            mode.gpu_result.should be_nil
          else
            mode.gpu_delta.should eq(200.0)
            dump = editor.frame_dump_json["material_preview"]
            dump["result"]["asset"].as_s.should eq("mat.wood")
            dump["result"]["median_ms"].as_f.should eq(1.5)
            dump["baseline"]["median_ms"].as_f.should eq(0.5)
            dump["median_change_percent"].as_f.should eq(200.0)
          end
        end
        mode.preview_shape = :cube
        tick.call
        editor.run_command("materials.measure_gpu")
        tick.call
        run = mode.gpu_capture.should_not be_nil
        34.times do
          timer.publish([Garnet::Graphics::GPUPassTiming.new(run.label, 0.6)])
          tick.call
        end
        mode.gpu_result.should_not be_nil
        mode.gpu_delta.should be_nil
        editor.run_command("materials.measure_gpu")
        mode.orbit(0.02_f32, 0_f32)
        tick.call
        mode.gpu_capture.should be_nil
        mode.gpu_delta.should be_nil
        editor.run_command("materials.measure_gpu")
        now += 15.seconds
        tick.call
        mode.gpu_capture.should be_nil
        editor.run_command("materials.measure_gpu")
        cancel = tick.call.accessibility.find! { |item| item.test_id == "materials-gpu-cancel" }.entity
        editor.run_command("workspace.mode.scenes")
        tick.call
        cancel.dead?.should be_true
        mode.gpu_capture.should be_nil
        timer.enabled?.should be_false
      ensure
        editor.close
      end
    end
  end
end

{% if flag?(:material_slangd) %}
  private def wait_for_shader_reply(editor, message, &)
    deadline = Time.instant + 10.seconds
    until yield
      raise "Timed out waiting for #{message}" if Time.instant > deadline
      editor.poll_idle
      sleep 5.milliseconds
    end
  end

  describe "Slang language server in Materials" do
    it "resolves draft fields and engine imports without replacing or saving the shader" do
      MaterialsWorkbenchFixture.with_project do |root, factory|
        project = Garnet::Editor::Project.open(root)
        plugins = Garnet::Editor::PluginSet.discover
        session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
        editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
          session.active.path, project_session: session, plugins: plugins)
        begin
          editor.frame(1280_f32, 840_f32)
          editor.run_command("workspace.mode.materials")
          mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
          mode.open_asset("shader.glow")
          editor.frame(1280_f32, 840_f32)
          pane = mode.shader_code_pane || fail "No source pane"
          buf = pane.active_buffer || fail "No shader buffer"
          original = buf.text
          wait_for_shader_reply(editor, "slangd") { mode.shader_client.try(&.ready?) }
          client = mode.shader_client || fail "No shader client"
          buf.replace_contents("// 海\n" + original.gsub("tint", "oceanTint"))
          usage = buf.text.byte_index("parameters.oceanTint").not_nil! + "parameters.".bytesize
          buf.set_cursor(usage)
          editor.run_command("materials.go_to_definition").should be_true
          wait_for_shader_reply(editor, "local definition") { buf.selected_text == "oceanTint" }
          buf.selection.begin.should eq(buf.text.byte_index("oceanTint"))
          x, y = pane.editor.point_for_byte(buf.selection.begin + 1).not_nil!
          pane.editor.hover_at(x + 1, y + 4, Time.instant - 1.second)
          wait_for_shader_reply(editor, "field hover") { pane.editor.hover_text.try(&.includes?("oceanTint")) }
          buf.set_cursor(usage)
          pane.editor.trigger_completion
          wait_for_shader_reply(editor, "slangd member completion") do
            pane.editor.completion_items.any? { |item| item.label == "oceanTint" && item.detail == "lsp" }
          end
          pane.editor.dismiss_completion
          buf.set_cursor(buf.text.byte_index("garnetIndirect").not_nil! + 2)
          editor.run_command("materials.go_to_definition").should be_true
          wait_for_shader_reply(editor, "engine definition") { editor.mode == "code" }
          editor.code_pane.active_buffer.try(&.selected_text).should eq("garnetIndirect")
          pane.active_buffer.should be(buf)
          buf.dirty?.should be_true
          File.read(buf.path.not_nil!).should eq(original)
          mode.shader_client.should be_nil
          wait_for_shader_reply(editor, "slangd shutdown") { client.rpc.connection.exited? }
        ensure
          editor.close
        end
      end
    end
  end
{% end %}
describe "material viewport capture" do
  it "returns the requested live view once without switching assets or substituting software" do
    MaterialsWorkbenchFixture.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
        session.active.path, project_session: session, plugins: plugins)
      begin
        tick = -> { editor.frame(1280_f32, 840_f32) }
        tick.call
        editor.run_command("workspace.mode.materials")
        mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
        mode.open_asset("mat.wood")
        mode.preview_debug_view = :roughness
        tick.call
        tool = editor.mcp_tools.find! { |item| item.name == "render_material_preview" }
        replies = [] of Garnet::Editor::MCP::Reply
        deliver = ->(result : Garnet::Editor::MCP::Reply) { replies << result; nil }
        args = JSON.parse(%({"asset":"mat.wood","source":"viewport","size":48})).as_h
        expect_raises(ArgumentError, /window/) { tool.run.call(args, deliver) }
        editor.screenshot_provider = ->(_reply : Proc(Bytes, Nil)) { nil }
        expect_raises(ArgumentError, /open asset/) { tool.run.call(args.merge({"asset" => JSON::Any.new("matgraph.moss")}), deliver) }
        expect_raises(ArgumentError, /shape/) { tool.run.call(args.merge({"shape" => JSON::Any.new("sphere")}), deliver) }
        mode.set_property("roughness", JSON::Any.new(0.2))
        expect_raises(ArgumentError, /refresh/) { tool.run.call(args, deliver) }
        tick.call
        tool.run.call(args, deliver)
        replies.should be_empty
        job = editor.take_ui_capture || fail "Missing capture"
        job.width.should eq(48)
        job.drawing.first.as(Garnet::Graphics::View3DOp).frame.debug_view.roughness?.should be_true
        expect_raises(ArgumentError, /in progress/) { tool.run.call(args, deliver) }
        mode.open_asset("mat.wood_dark")
        image = Garnet::Graphics::Image.new(48, 48, Bytes.new(48 * 48 * 4) { |i| {64_u8, 0_u8, 128_u8, 128_u8}[i % 4] },
          color_space: Garnet::Graphics::ColorSpace::Linear, alpha_mode: Garnet::Graphics::AlphaMode::Premultiplied)
        expected = Garnet::Graphics::Image.new(48, 48, Bytes.new(48 * 48 * 4) { |i| {188_u8, 0_u8, 255_u8, 128_u8}[i % 4] })
        job.finish(image)
        tick.call
        tick.call
        replies.size.should eq(1)
        result = replies.first
        result.error.should be_false
        meta = result.structured.should_not be_nil
        meta["asset"].as_s.should eq("mat.wood")
        meta["source"].as_s.should eq("viewport")
        meta["debug_view"].as_s.should eq("roughness")
        Base64.decode(result.content.first["data"].as_s).should eq(Garnet::SceneData::MaterialAssets.encode_png(expected))
        mode.open_reference.should eq("mat.wood_dark")
        args["asset"] = JSON::Any.new("mat.wood_dark")
        tool.run.call(args, deliver)
        editor.take_ui_capture.should_not(be_nil).finish("Readback failed")
        tick.call
        replies.last.error.should be_true
        replies.last.content.first["text"].as_s.should contain("Readback failed")
        editor.run_command("materials.save_preview").should be_true
        save = editor.take_ui_capture || fail "Missing export"
        save.finish(Garnet::Graphics::Image.new(save.width, save.height, Bytes.new(save.width * save.height * 4, 255_u8)))
        tick.call
        # A glob would interpret Windows separators and brackets in the project path.
        folder = File.join(root, ".garnet", "material-previews")
        files = Dir.children(folder).select(&.ends_with?(".png"))
        files.size.should eq(1)
        File.read(File.join(folder, files.first)).to_slice[0, 8].should eq(Bytes[137, 80, 78, 71, 13, 10, 26, 10])
        # Let the channel reset to Lit, but keep the idle compiler paused.
        mode.clock = -> { Time::Span.zero }
        mode.open_asset("shader.glow")
        2.times { tick.call }
        args["asset"] = JSON::Any.new("shader.glow")
        expect_raises(ArgumentError, /Compile/) { tool.run.call(args, deliver) }
        editor.take_ui_capture.should be_nil
      ensure
        editor.close
      end
    end
  end
end

{% if flag?(:material_gpu) && flag?(:darwin) %}
  require "garnet-renderer-metal"
  require "garnet-renderer-gl"
  require "garnet-platform-glfw"

  describe "material viewport capture" do
    it "reads the compiled Slang stage back on OpenGL and Metal" do
      MaterialsWorkbenchFixture.with_project do |root, factory|
        source = Garnet::SceneData::ShaderDocument::DEFAULT_SOURCE.sub("float4(lit, parameters.tint.a)", "float4(lit * 0.00001 + float3(0.25, 0.0, 1.0), 1.0)")
        File.write(File.join(root, "assets/materials/shaders/glow.slang"), source)
        project = Garnet::Editor::Project.open(root)
        plugins = Garnet::Editor::PluginSet.discover
        session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
        editor = Garnet::Editor::Workspace.new(session.active.document.to_json, MaterialsWorkbenchFixture.font,
          session.active.path, project_session: session, plugins: plugins)
        begin
          editor.screenshot_provider = ->(_reply : Proc(Bytes, Nil)) { nil }
          tick = -> { editor.frame(1280_f32, 840_f32) }
          tick.call
          editor.run_command("workspace.mode.materials")
          mode = plugins.mode("materials").mode.as(Garnet::Editor::MaterialsMode)
          mode.open_asset("shader.glow")
          tick.call
          mode.compile_current.should_not(be_nil).ok?.should be_true
          tick.call
          Garnet::Platform::GLFWHost.open(32, 32, "Capture", visible: false) do |_host|
            gl = Garnet::OpenGL::Renderer.new
            metal = Garnet::Metal::Renderer.new
            begin
              {gl, metal}.each do |renderer|
                output = [] of Bytes
                mode.capture_preview("shader.glow", 64) do |value, _|
                  fail value if value.is_a?(String)
                  output << value
                end
                job = editor.take_ui_capture.should_not be_nil
                job.render(renderer)
                tick.call
                image = job.result.as(Garnet::Graphics::Image)
                bytes = image.bytes[32 * image.row_stride + 32 * 4, 4]
                bytes[0].should be_close(64, 1)
                bytes[1].should eq(0)
                bytes[2].should eq(255)
                output.size.should eq(1)
              end
            ensure
              metal.close
              gl.close
            end
          end
        ensure
          editor.close
        end
      end
    end
  end
{% end %}
