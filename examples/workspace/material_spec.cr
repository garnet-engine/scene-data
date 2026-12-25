require "spec"
require "http/client"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "file_utils"
require "./workspace"

module MaterialFixture
  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.call(editor : Garnet::Editor::Workspace, url : String, tool : String, arguments = {} of String => JSON::Any) : JSON::Any
    headers = HTTP::Headers{"Content-Type" => "application/json", "Authorization" => "Bearer #{editor.mcp.try(&.token)}"}
    body = {"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => {"name" => tool, "arguments" => arguments}}.to_json
    done = Channel(HTTP::Client::Response).new(1)
    spawn { done.send(HTTP::Client.post(url, headers: headers, body: body)) }
    deadline = Time.instant + 5.seconds
    loop do
      select
      when response = done.receive
        return JSON.parse(response.body)["result"]
      else
        raise "The MCP server did not answer" if Time.instant > deadline
        editor.frame(1260_f32, 820_f32)
        Fiber.yield
      end
    end
  end

  def self.wait_for_import(editor : Garnet::Editor::Workspace, count : Int32) : Nil
    deadline = Time.instant + 10.seconds
    until editor.log_buffer.entries.count(&.message.includes?("Refreshed project assets")) >= count
      raise "The import did not finish: #{editor.log_buffer.entries.last(3).map(&.message)}" if Time.instant > deadline
      editor.frame(1260_f32, 820_f32)
      sleep 5.milliseconds
    end
  end

  # The tints the scene view draws for node *id*'s meshes.
  def self.tints(editor : Garnet::Editor::Workspace, id : String) : Array(Garnet::Color)
    preview = editor.document.preview
    entity = preview[id]
    tints = [] of Garnet::Color
    Garnet::Scene.new.extract_3d(preview.root, preview["camera"], Garnet::Graphics::RenderTarget.new(64, 64)) do |owner, draw|
      tints << draw.material.tint if owner.same?(entity)
    end
    tints
  end
end

private def with_material_project(&)
  root = File.join(Dir.tempdir, "garnet-material-#{Random::Secure.hex(6)}")
  source = File.expand_path(".", __DIR__)
  Dir.mkdir_p(File.join(root, "scenes"))
  {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
  Dir.each_child(File.join(source, "scenes")) { |name| File.copy(File.join(source, "scenes", name), File.join(root, "scenes", name)) }
  font = MaterialFixture.font
  factory = ->(_project : Garnet::Editor::Project) { WorkshopProject.registry(font, embedded_assets: false) }
  session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(File.join(root, "garnet.project.json")), factory)
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
  editor.frame(1260_f32, 820_f32)
  yield editor, editor.start_mcp, session
ensure
  editor.try &.close
  FileUtils.rm_rf(root) if root
end

describe "material assets in the editor" do
  it "shares a material across meshes and updates every user live as it's edited" do
    with_material_project do |editor, url, session|
      created = MaterialFixture.call(editor, url, "create_data", {"id"     => JSON::Any.new("workshop.paint"),
                                                                  "path"   => JSON::Any.new("materials/paint.material"),
                                                                  "schema" => JSON::Any.new("garnet.material_asset")})
      created["isError"].as_bool.should be_false
      MaterialFixture.wait_for_import(editor, 1)
      session.database.entry("workshop.paint").kind.should eq("material")

      operations = JSON.parse(<<-JSON)
        [{"op": "add_component", "node": "crate", "component": "garnet.material3d", "value": {"material": "workshop.paint"}},
         {"op": "add_component", "node": "rotor", "component": "garnet.material3d", "value": {"material": "workshop.paint"}}]
        JSON
      MaterialFixture.call(editor, url, "apply_operations", {"operations" => operations})["isError"].as_bool.should be_false
      blue = JSON.parse(%([{"op": "set", "key": "tint", "value": [0.1, 0.2, 0.9, 1]}]))
      MaterialFixture.call(editor, url, "apply_operations", {"document" => JSON::Any.new("workshop.paint"), "operations" => blue})["isError"].as_bool.should be_false
      editor.frame(1260_f32, 820_f32)
      painted = Garnet::Color.new(0.1_f32, 0.2_f32, 0.9_f32, 1_f32)
      MaterialFixture.tints(editor, "crate").should eq([painted])
      MaterialFixture.tints(editor, "rotor").should eq([painted])

      session.data("workshop.paint").document.apply([Garnet::SceneData::DataOperation.parse(%({"op": "set", "key": "tint", "value": [1, 0, 0, 1]}))])
      editor.frame(1260_f32, 820_f32)
      MaterialFixture.tints(editor, "crate").should eq([Garnet::Color.new(1_f32, 0_f32, 0_f32, 1_f32)])
      MaterialFixture.tints(editor, "rotor").should eq([Garnet::Color.new(1_f32, 0_f32, 0_f32, 1_f32)])
      session.data("workshop.paint").document.undo
      editor.frame(1260_f32, 820_f32)
      MaterialFixture.tints(editor, "crate").should eq([painted])

      editor.play
      editor.frame(1260_f32, 820_f32)
      game = editor.viewport.game || fail "Preview isn't running"
      (game.root.world.try(&.resource?(Garnet::Scene::MaterialLibrary3D))).should be(editor.material_library)
    end
  end

  it "extracts a mesh's material into an asset its node then uses" do
    with_material_project do |editor, url, session|
      crate = editor.document.preview["crate"][Garnet::Scene::Components::MeshDrawable3D].material.tint
      editor.select_node("crate")
      editor.frame(1260_f32, 820_f32).find(test_id: "extract-materials").size.should eq(1)
      extracted = MaterialFixture.call(editor, url, "extract_materials", {"node" => JSON::Any.new("crate")})
      content = extracted["structuredContent"]? || fail "extract_materials failed: #{extracted.to_json}"
      content["materials"].should eq(JSON.parse(%(["crate.1"])))
      MaterialFixture.wait_for_import(editor, 1)
      editor.frame(1260_f32, 820_f32)
      session.database.entry("crate.1").kind.should eq("material")
      editor.document.property?("crate", "garnet.material3d", "slots").should eq(JSON.parse(%(["crate.1"])))
      editor.material_library["crate.1"]?.try(&.tint).should eq(crate)
      editor.assign_material("crate", "crate.1")
      editor.document.property?("crate", "garnet.material3d", "material").should eq(JSON::Any.new("crate.1"))
      editor.document.property?("crate", "garnet.material3d", "slots").should eq(JSON.parse("[]"))
      editor.document.undo
      editor.document.property?("crate", "garnet.material3d", "slots").should eq(JSON.parse(%(["crate.1"])))
    end
  end
end
