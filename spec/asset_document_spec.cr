require "spec"
require "file_utils"
require "uuid"
require "../src/garnet-scene-data/editor/headless"

# A tiny custom editable asset document kind (`.palette.json`) exercising
# `AssetDocument`, `DocumentType`, `DocumentPlugin`, `ProjectSession`, and
# `Editor::Headless` (`asset kinds|apply|validate|schema`) without touching
# `scene-data`'s internals.
class PaletteDocument < Garnet::SceneData::AssetDocument
  getter revision : UInt64 = 0_u64
  @name : String
  @swatches : Hash(String, String)
  @undo = [] of {String, Hash(String, String)}
  @redo = [] of {String, Hash(String, String)}

  def initialize(source : String | JSON::Any)
    parsed = PaletteDocument.parse_source(source)
    obj = parsed.as_h? || raise Garnet::SceneData::Error.new("Palette must be a JSON object", code: "invalid_json")
    @name = obj["name"]?.try(&.as_s?) || raise Garnet::SceneData::Error.new("Palette needs a name", code: "missing_property", path: "name")
    raw_swatches = obj["swatches"]?.try(&.as_h?) || {} of String => JSON::Any
    @swatches = {} of String => String
    raw_swatches.each do |key, value|
      hex = value.as_s? || raise Garnet::SceneData::Error.new("Swatch #{key} must be a hex color string",
        code: "invalid_value", path: "swatches.#{key}", expected: "#RRGGBB", actual: value.to_json)
      @swatches[key] = hex
    end
    validate
  end

  protected def self.parse_source(source : String | JSON::Any) : JSON::Any
    source.is_a?(String) ? JSON.parse(source) : source
  rescue ex : JSON::ParseException
    raise Garnet::SceneData::Error.new("Invalid palette JSON: #{ex.message}", code: "invalid_json")
  end

  def kind : String
    "palette"
  end

  def tree : JSON::Any
    JSON::Any.new({
      "name"     => JSON::Any.new(@name),
      "swatches" => JSON::Any.new(@swatches.transform_values { |hex| JSON::Any.new(hex) }),
    })
  end

  def to_json : String
    tree.to_pretty_json + "\n"
  end

  def validate : Nil
    if @name.strip.empty?
      raise Garnet::SceneData::Error.new("Palette name cannot be empty", code: "invalid_value", path: "name")
    end
    @swatches.each do |key, hex|
      unless hex.matches?(/\A#[0-9a-fA-F]{6}\z/)
        raise Garnet::SceneData::Error.new("Swatch #{key} must be #RRGGBB", code: "invalid_value",
          path: "swatches.#{key}", expected: "#RRGGBB", actual: hex)
      end
    end
  end

  def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
    if expected_revision && expected_revision != @revision
      raise Garnet::SceneData::Error.new("Palette revision conflict", code: "revision_conflict",
        expected: expected_revision.to_s, actual: @revision.to_s)
    end
    next_name = @name
    next_swatches = @swatches.dup
    inverse = [] of JSON::Any

    operations.each do |item|
      next_name = apply_one(item, next_name, next_swatches, inverse)
    end

    # Validate candidate before committing.
    candidate_tree = JSON::Any.new({
      "name"     => JSON::Any.new(next_name),
      "swatches" => JSON::Any.new(next_swatches.transform_values { |hex| JSON::Any.new(hex) }),
    })
    PaletteDocument.new(candidate_tree)

    @undo << {@name, @swatches.dup}
    @redo.clear
    @name = next_name
    @swatches = next_swatches
    @revision += 1
    inverse
  end

  private def require_string(obj : Hash(String, JSON::Any), key : String, op : String) : String
    obj[key]?.try(&.as_s?) || raise Garnet::SceneData::Error.new("#{op} needs #{key}", code: "missing_property", path: key)
  end

  private def apply_one(item : JSON::Any, current_name : String, swatches : Hash(String, String),
                        inverse : Array(JSON::Any)) : String
    obj = item.as_h? || raise Garnet::SceneData::Error.new("Operation must be an object", code: "invalid_json")
    op = require_string(obj, "op", "operation")
    case op
    when "rename"
      value = require_string(obj, "name", op)
      inverse.unshift(JSON::Any.new({"op" => JSON::Any.new("rename"), "name" => JSON::Any.new(current_name)}))
      value
    when "set_swatch"
      key, color = require_string(obj, "key", op), require_string(obj, "color", op)
      inv = if prev = swatches[key]?
              {"op" => JSON::Any.new("set_swatch"), "key" => JSON::Any.new(key), "color" => JSON::Any.new(prev)}
            else
              {"op" => JSON::Any.new("remove_swatch"), "key" => JSON::Any.new(key)}
            end
      inverse.unshift(JSON::Any.new(inv))
      swatches[key] = color
      current_name
    when "remove_swatch"
      key = require_string(obj, "key", op)
      prev = swatches.delete(key) || raise Garnet::SceneData::Error.new("Unknown swatch #{key}", code: "unknown_property", path: "swatches.#{key}")
      inverse.unshift(JSON::Any.new({"op" => JSON::Any.new("set_swatch"), "key" => JSON::Any.new(key), "color" => JSON::Any.new(prev)}))
      current_name
    else
      raise Garnet::SceneData::Error.new("Unknown palette op #{op}", code: "invalid_value", path: "op", actual: op)
    end
  end

  def undo : Bool
    return false if @undo.empty?
    @redo << {@name, @swatches.dup}
    @name, @swatches = @undo.pop
    @revision += 1
    true
  end

  def redo : Bool
    return false if @redo.empty?
    @undo << {@name, @swatches.dup}
    @name, @swatches = @redo.pop
    @revision += 1
    true
  end

  def can_undo? : Bool
    !@undo.empty?
  end

  def can_redo? : Bool
    !@redo.empty?
  end

  def metadata : Hash(String, JSON::Any)
    {"swatch_count" => JSON::Any.new(@swatches.size.to_i64)}
  end
end

class PaletteDocumentType < Garnet::SceneData::DocumentType
  def kind : String
    "palette"
  end

  def extensions : Array(String)
    [".palette.json"]
  end

  def open(registry : Garnet::SceneData::Registry, source : String | JSON::Any) : Garnet::SceneData::AssetDocument
    PaletteDocument.new(source)
  end

  def document_schema(registry : Garnet::SceneData::Registry, subschema : String? = nil) : JSON::Any
    JSON.parse(<<-JSON)
      {
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "title": "Palette document",
        "type": "object",
        "required": ["name", "swatches"],
        "properties": {
          "name": {"type": "string"},
          "swatches": {"type": "object", "additionalProperties": {"type": "string", "pattern": "^#[0-9a-fA-F]{6}$"}}
        }
      }
      JSON
  end

  def operations_schema(registry : Garnet::SceneData::Registry) : JSON::Any
    JSON.parse(<<-JSON)
      {
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "title": "Palette operations",
        "type": "array",
        "items": {
          "type": "object",
          "required": ["op"],
          "properties": {"op": {"enum": ["rename", "set_swatch", "remove_swatch"]}}
        }
      }
      JSON
  end

  def create_blank(registry : Garnet::SceneData::Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : Garnet::SceneData::AssetDocument
    name = options["name"]?.try(&.as_s?) || "Untitled"
    PaletteDocument.new(JSON::Any.new({"name" => JSON::Any.new(name), "swatches" => JSON::Any.new({} of String => JSON::Any)}))
  end

  def importer(registry : Garnet::SceneData::Registry) : Garnet::Content::Importer?
    Garnet::Content::LoaderImporter(String).new("palette", [".palette.json"]) do |source, _|
      text = source.open(&.gets_to_end)
      PaletteDocument.new(text)
      text
    end
  end
end

@[Garnet::Editor::Plugin(id: "spec.palette_documents")]
class AssetDocumentSpecPalettePlugin < Garnet::Editor::DocumentPlugin
  def register(documents : Garnet::SceneData::DocumentRegistry) : Nil
    documents.register(PaletteDocumentType.new)
  end
end

@[Garnet::SceneData::Data(id: "spec.asset_doc_item", version: 1, label: "Item")]
struct AssetDocumentSpecItem
  include Garnet::SceneData::Authored

  @[Garnet::SceneData::Property(label: "Price", min: 0.0)]
  getter price : Int32 = 10

  def initialize(@price = 10)
  end
end

private def with_document_project(&)
  root = File.join(Dir.tempdir, "garnet-asset-doc-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(File.join(root, "assets"))
  File.write(File.join(root, "garnet.project.json"), <<-JSON)
    {"schema":1,"name":"AssetDoc Test","app_id":"org.example.assetdoc","executable":"AssetDocTest","entry":"game.cr",
     "assets":{"roots":["assets"]},"scenes":{"paths":[],"start":"level"},
     "targets":{"desktop":{"platform":"desktop","backend":"gl"}}}
    JSON
  File.write(File.join(root, "game.cr"), %q(puts "ok"))
  File.write(File.join(root, "assets", "level.json"), %({"version":1,"root":{"id":"level"}}))
  File.write(File.join(root, "assets", "level.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
    {guid: UUID.random.to_s, kind: "scene", id: "level", settings: {} of String => String}.to_json)

  # A data table asset.
  registry = Garnet::SceneData::Registry.new
  registry.register_data(AssetDocumentSpecItem)
  items_doc = Garnet::SceneData::DataDocument.blank(registry, "spec.asset_doc_item", table: true)
  items_doc.apply(Garnet::SceneData::DataOperation.add_row("potion", {"price" => JSON::Any.new(25_i64)}))
  File.write(File.join(root, "assets", "items.json"), items_doc.to_json)
  File.write(File.join(root, "assets", "items.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
    {guid: UUID.random.to_s, kind: "data", id: "items", settings: {} of String => String}.to_json)

  # A custom plugin asset document (.palette.json).
  File.write(File.join(root, "assets", "dawn.palette.json"), %({"name":"Dawn","swatches":{"sky":"#88aaff"}}\n))
  File.write(File.join(root, "assets", "dawn.palette.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
    {guid: UUID.random.to_s, kind: "palette", id: "dawn", settings: {} of String => String}.to_json)

  factory = ->(_project : Garnet::Editor::Project) do
    reg = Garnet::SceneData::Registry.new
    reg.register_data(AssetDocumentSpecItem)
    reg
  end
  yield root, factory
ensure
  FileUtils.rm_rf(root) if root
end

describe Garnet::SceneData::DocumentRegistry do
  it "includes the built-in data, material and animation kinds and discovers DocumentPlugins" do
    defaults = Garnet::SceneData::DocumentRegistry.default
    defaults.kinds.should eq(["anim", "animgraph", "budget", "data", "material", "material_function", "material_graph", "shader"])
    expect_raises(Garnet::SceneData::Error, /Unknown asset document kind/) { defaults["unknown"] }

    discovered = Garnet::Editor::PluginSet.discover.document_registry
    discovered.kinds.should contain("data")
    discovered.kinds.should contain("material")
    discovered.kinds.should contain("palette")
  end

  it "edits DataDocument through the generic AssetDocument contract" do
    registry = Garnet::SceneData::Registry.new
    registry.register_data(AssetDocumentSpecItem)
    type = Garnet::SceneData::DocumentRegistry.default["data"]
    doc = type.create_blank(registry, {"schema" => JSON::Any.new("spec.asset_doc_item"), "table" => JSON::Any.new(true)})
    doc.kind.should eq("data")
    doc.revision.should eq(0_u64)

    ops = [JSON.parse(%({"op":"add_row","row":"sword","value":{"price":120}}))]
    inverse = doc.apply_json(ops, expected_revision: 0_u64)
    doc.revision.should eq(1_u64)
    doc.metadata["rows"].as_a.map(&.as_s).should eq(["sword"])
    inverse.size.should eq(1)

    ex = expect_raises(Garnet::SceneData::Error) { doc.apply_json(ops, expected_revision: 0_u64) }
    ex.code.should eq("revision_conflict")

    doc.apply_json(inverse)
    doc.metadata["rows"].as_a.should be_empty
    doc.undo.should be_true
    doc.metadata["rows"].as_a.map(&.as_s).should eq(["sword"])
  end
end

private def expect_json(result : JSON::Any?) : JSON::Any
  result || fail "Expected JSON output"
end

describe "Garnet::Editor::Headless generalized asset document commands" do
  it "lists kinds, exports schemas, validates, and applies operations to data and plugin documents" do
    with_document_project do |root, factory|
      run = ->(args : Array(String)) do
        out_io, err_io = IO::Memory.new, IO::Memory.new
        status = Garnet::Editor::Headless.run(args, root, factory, out_io, err_io)
        {status, out_io.to_s.presence.try { |text| JSON.parse(text) }, err_io.to_s}
      end

      status, result, _ = run.call(["asset", "kinds"])
      status.should eq(0)
      kinds = expect_json(result).as_a.map(&.as_s)
      kinds.should contain("palette")
      kinds.should contain("data")

      status, schema, _ = run.call(["asset", "schema", "palette"])
      status.should eq(0)
      expect_json(schema)["title"].should eq("Palette document")

      status, op_schema, _ = run.call(["asset", "schema", "palette", "--operations"])
      status.should eq(0)
      expect_json(op_schema)["title"].should eq("Palette operations")

      status, data_schema, _ = run.call(["asset", "schema", "data", "--schema", "spec.asset_doc_item"])
      status.should eq(0)
      expect_json(data_schema)["type"].should eq("object")

      status, validated, _ = run.call(["asset", "validate"])
      status.should eq(0)
      validated_json = expect_json(validated)
      validated_json["status"].should eq("valid")
      ids = validated_json["validated"].as_a.map(&.["id"].as_s).sort!
      ids.should eq(["dawn", "items"])

      # Apply to custom plugin document with --dry-run, then for real, then undo via inverse.
      ops_file = File.join(root, "palette_ops.json")
      File.write(ops_file, %([{"op":"rename","name":"Sunrise"},{"op":"set_swatch","key":"sun","color":"#ffcc44"}]))
      palette_path = File.join(root, "assets", "dawn.palette.json")
      before = File.read(palette_path)

      status, dry, _ = run.call(["asset", "apply", "dawn", ops_file, "--dry-run", "--revision", "0"])
      status.should eq(0)
      dry_json = expect_json(dry)
      dry_json["dry_run"].as_bool.should be_true
      dry_json["document"]["name"].should eq("Sunrise")
      dry_json["swatch_count"].should eq(2)
      File.read(palette_path).should eq(before)

      status, applied, _ = run.call(["asset", "apply", "dawn", ops_file, "--revision", "0"])
      status.should eq(0)
      applied_json = expect_json(applied)
      applied_json["kind"].should eq("palette")
      applied_json["revision"].should eq(1)
      File.read(palette_path).should contain("Sunrise")
      File.read(palette_path).should contain("#ffcc44")

      # Apply the returned inverse operations to restore the original contents.
      inverse_file = File.join(root, "palette_inverse.json")
      File.write(inverse_file, applied_json["inverse"].to_json)
      status, restored, _ = run.call(["asset", "apply", "dawn", inverse_file])
      status.should eq(0)
      restored_json = expect_json(restored)
      restored_json["document"]["name"].should eq("Dawn")
      restored_json["document"]["swatches"].as_h.has_key?("sun").should be_false

      # Validation error returns structured error code and leaves file untouched.
      bad_ops = File.join(root, "bad_ops.json")
      File.write(bad_ops, %([{"op":"set_swatch","key":"sun","color":"not-a-hex"}]))
      status, _, err = run.call(["asset", "apply", "dawn", bad_ops])
      status.should eq(1)
      err_json = JSON.parse(err)
      err_json["code"].should eq("invalid_value")
      err_json["path"].should eq("swatches.sun")

      # Revision conflict returns structured error code.
      status, _, err = run.call(["asset", "apply", "dawn", ops_file, "--revision", "99"])
      status.should eq(1)
      JSON.parse(err)["code"].should eq("revision_conflict")

      # Apply also works on built-in data assets.
      data_ops = File.join(root, "data_ops.json")
      File.write(data_ops, %([{"op":"set","row":"potion","key":"price","value":40}]))
      status, data_applied, _ = run.call(["asset", "apply", "items", data_ops])
      status.should eq(0)
      expect_json(data_applied)["kind"].should eq("data")
      File.read(File.join(root, "assets", "items.json")).should contain("40")
    end
  end

  it "shares live DataFile instances between ProjectSession#data and #document and creates plugin documents" do
    with_document_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      documents = Garnet::Editor::PluginSet.discover.document_registry
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: documents)
      begin
        data_file = session.data("items")
        doc_file = session.document("items")
        doc_file.should be(data_file)

        palette = session.document("dawn")
        palette.kind.should eq("palette")
        palette.dirty?.should be_false
        palette.asset_document.apply_json([JSON.parse(%({"op":"rename","name":"Dusk"}))])
        palette.dirty?.should be_true
        session.save_document("dawn")
        palette.dirty?.should be_false
        File.read(File.join(root, "assets", "dawn.palette.json")).should contain("Dusk")

        session.create_document("twilight", "palette", "twilight.palette.json", {"name" => JSON::Any.new("Twilight")})
        deadline = Time.instant + 5.seconds
        until session.poll
          raise "Import did not finish" if Time.instant > deadline
          sleep 5.milliseconds
        end
        session.editable_assets("palette").map(&.reference).sort!.should eq(["dawn", "twilight"])
        session.document("twilight").asset_document.tree["name"].should eq("Twilight")
      ensure
        session.close
      end
    end
  end
end
