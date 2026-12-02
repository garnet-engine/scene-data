require "spec"
require "http/client"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "file_utils"
require "./workspace"

module DataFixture
  @[Garnet::SceneData::Data(id: "workshop.item", label: "Item", description: "Something the workshop sells")]
  struct Item
    include Garnet::SceneData::Authored

    @[Garnet::SceneData::Property(label: "Name")]
    getter name : String

    @[Garnet::SceneData::Property(min: 0, label: "Price")]
    getter price : Int32 = 10

    @[Garnet::SceneData::Property]
    getter? stackable : Bool = false

    def initialize(@name, @price = 10, @stackable = false)
    end
  end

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
      raise "The import did not finish" if Time.instant > deadline
      editor.frame(1260_f32, 820_f32)
      sleep 5.milliseconds
    end
  end
end

# The workshop project copied into a temporary directory, with the item schema registered.
private def with_data_project(&)
  root = File.join(Dir.tempdir, "garnet-data-#{Random::Secure.hex(6)}")
  source = File.expand_path(".", __DIR__)
  Dir.mkdir_p(File.join(root, "scenes"))
  {"garnet.project.json", "game.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
  Dir.each_child(File.join(source, "scenes")) { |name| File.copy(File.join(source, "scenes", name), File.join(root, "scenes", name)) }
  font = DataFixture.font
  factory = ->(_project : Garnet::Editor::Project) do
    WorkshopProject.registry(font, embedded_assets: false).tap(&.register_data(DataFixture::Item))
  end
  session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(File.join(root, "garnet.project.json")), factory)
  editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
  editor.frame(1260_f32, 820_f32)
  yield editor, editor.start_mcp, root, session
ensure
  editor.try &.close
  FileUtils.rm_rf(root) if root
end

describe "data assets in the editor" do
  it "creates and edits an item table through MCP, saves it and loads it at runtime" do
    with_data_project do |editor, url, _root, session|
      schemas = DataFixture.call(editor, url, "data_schemas")["structuredContent"]["result"].as_a
      schemas.map(&.["id"].as_s).should contain("workshop.item")

      created = DataFixture.call(editor, url, "create_data", {"id" => JSON::Any.new("items"), "path" => JSON::Any.new("data/items.json"),
                                                              "schema" => JSON::Any.new("workshop.item")})
      created["isError"].as_bool.should be_false
      DataFixture.wait_for_import(editor, 1)
      listed = DataFixture.call(editor, url, "list_assets", {"kind" => JSON::Any.new("data")})["structuredContent"]["result"].as_a
      listed.map(&.["id"].as_s).should eq(["items"])

      operations = JSON.parse(<<-JSON)
        [{"op": "add_row", "row": "sword", "value": {"name": "Sword", "price": 120}},
         {"op": "add_row", "row": "apple", "value": {"name": "Apple", "stackable": true}}]
        JSON
      applied = DataFixture.call(editor, url, "apply_operations", {"document" => JSON::Any.new("items"), "operations" => operations})
      applied["structuredContent"]["rows"].should eq(JSON.parse(%(["sword","apple"])))
      applied["structuredContent"]["dirty"].as_bool.should be_true

      bad = DataFixture.call(editor, url, "apply_operations", {"document"   => JSON::Any.new("items"),
                                                               "operations" => JSON.parse(%([{"op": "set", "row": "sword", "key": "price", "value": -5}]))})
      bad["isError"].as_bool.should be_true
      bad["structuredContent"]["code"].should eq("out_of_range")
      bad["structuredContent"]["path"].should eq("rows.sword.price")

      imported = DataFixture.call(editor, url, "import_csv", {"document" => JSON::Any.new("items"),
                                                              "csv"      => JSON::Any.new("id,Name,price\npotion,Potion,25\nsword,Sword,150\n")})
      imported["structuredContent"]["rows_read"].should eq(2)
      imported["structuredContent"]["rows"].should eq(JSON.parse(%(["sword","apple","potion"])))

      document = DataFixture.call(editor, url, "get_data", {"document" => JSON::Any.new("items")})["structuredContent"]
      document["value"]["rows"][0]["values"]["price"].should eq(150)
      DataFixture.call(editor, url, "export_csv", {"document" => JSON::Any.new("items")})["structuredContent"]["csv"].as_s.lines.first.should eq("id,name,price,stackable")
      schema = DataFixture.call(editor, url, "get_schema", {"kind" => JSON::Any.new("data"), "schema" => JSON::Any.new("workshop.item")})["structuredContent"]
      schema["title"].should eq("Item")
      DataFixture.call(editor, url, "get_schema", {"kind" => JSON::Any.new("data_operations")})["structuredContent"]["title"].should eq("Garnet data operations")

      DataFixture.call(editor, url, "run_command", {"id" => JSON::Any.new("data.save")})["isError"].as_bool.should be_false
      session.data("items").dirty?.should be_false
      items = session.registry.load_table(File.read(File.join(session.database.root, "data", "items.json")), DataFixture::Item)
      items.ids.should eq(%w[sword apple potion])
      items["sword"].price.should eq(150)
      items["apple"].stackable?.should be_true
      items["potion"].price.should eq(25)
    end
  end

  it "edits rows in the Data mode's grid and row editor with undo" do
    with_data_project do |editor, url, _root, session|
      DataFixture.call(editor, url, "create_data", {"id" => JSON::Any.new("items"), "path" => JSON::Any.new("data/items.json"),
                                                    "schema" => JSON::Any.new("workshop.item")})
      DataFixture.wait_for_import(editor, 1)
      router = Garnet::UI::Router.new
      editor.set_mode("data")
      frame = editor.frame(1260_f32, 820_f32)
      router.present(frame)
      router.activate(frame.find(test_id: "data:items").first).should be_true
      frame = editor.frame(1260_f32, 820_f32)
      editor.data_open.should eq("items")

      frame.find(role: :text_field, label: "New row ID").first[Garnet::UI::Editable].field.buffer.replace_all("lamp")
      router.present(frame)
      router.activate(frame.find(test_id: "data-add-row").first).should be_true
      frame = editor.frame(1260_f32, 820_f32)
      frame.find(test_id: "data-row:lamp").size.should eq(1)
      editor.data_row.should eq("lamp")
      file = session.data("items")
      file.document.values("lamp").should eq({"name" => JSON::Any.new("")})

      name = frame.find(role: :text_field, label: "Name").first
      name[Garnet::UI::Editable].field.buffer.replace_all("Lamp")
      router.present(frame)
      router.activate(frame.find(test_id: "data-set:name").first).should be_true
      frame = editor.frame(1260_f32, 820_f32)
      file.document.values("lamp")["name"].should eq(JSON::Any.new("Lamp"))
      frame.find(label: "Lamp").should_not be_empty

      router.present(frame)
      router.activate(frame.find(test_id: "undo").first).should be_true
      editor.frame(1260_f32, 820_f32)
      file.document.values("lamp")["name"].should eq(JSON::Any.new(""))
      editor.document.can_undo?.should be_false

      router.present(editor.frame(1260_f32, 820_f32))
      frame = editor.frame(1260_f32, 820_f32)
      router.present(frame)
      router.activate(frame.find(test_id: "data-row-remove").first).should be_true
      editor.frame(1260_f32, 820_f32)
      file.document.row_ids.should be_empty
      router.close
    end
  end
end
