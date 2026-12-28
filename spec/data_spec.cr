require "spec"
require "../src/garnet-scene-data"

module DataSpec
  alias SD = Garnet::SceneData

  enum Rarity
    Common
    Rare
    Legendary
  end

  @[SD::Data(id: "spec.item", version: 2, label: "Item", description: "Something to carry")]
  struct Item
    include SD::Authored

    @[SD::Property(label: "Name")]
    getter name : String

    @[SD::Property(min: 0, label: "Price")]
    getter price : Int32 = 10

    @[SD::Property]
    getter rarity : Rarity = Rarity::Common

    @[SD::Property]
    getter? stackable : Bool = false

    @[SD::Property]
    getter tags : Array(String) = [] of String

    @[SD::Property(asset: "texture")]
    getter icon : String? = nil

    def initialize(@name, @price = 10, @rarity = Rarity::Common, @stackable = false, @tags = [] of String, @icon = nil)
    end
  end

  @[SD::Data(id: "spec.settings")]
  struct Settings
    include SD::Authored

    @[SD::Property(min: 0.0, max: 1.0)]
    getter volume : Float64 = 0.8

    @[SD::Property]
    getter title : String = "Untitled"

    def initialize(@volume = 0.8, @title = "Untitled")
    end
  end

  struct Spot < Garnet::Component
    def initialize
    end
  end

  TABLE = <<-JSON
    {"version": 1, "schema": "spec.item", "schema_version": 2, "rows": [
      {"id": "sword", "values": {"name": "Sword", "price": 120, "rarity": "rare", "tags": ["blade"]}},
      {"id": "apple", "values": {"name": "Apple", "stackable": true}}
    ]}
    JSON

  def self.registry : SD::Registry
    registry = SD::Registry.new
    registry.register_data(Item)
    registry.register_data(Settings)
    registry.asset("icons/sword", "texture")
    registry
  end
end

describe Garnet::SceneData::DataTable do
  it "loads typed rows with defaults, by ID and by position" do
    items = DataSpec.registry.load_table(DataSpec::TABLE, DataSpec::Item)
    items.ids.should eq(%w[sword apple])
    items.size.should eq(2)
    items["sword"].price.should eq(120)
    items["sword"].rarity.should eq(DataSpec::Rarity::Rare)
    items["sword"].tags.should eq(["blade"])
    items["apple"].price.should eq(10)
    items[1].stackable?.should be_true
    items["pear"]?.should be_nil
    expect_raises(KeyError, /pear/) { items["pear"] }
    items.sum(&.price).should eq(130)
    seen = [] of String
    items.each_with_id { |item, id| seen << "#{id}=#{item.name}" }
    seen.should eq(["sword=Sword", "apple=Apple"])
  end

  it "registers the data schema on first load" do
    registry = Garnet::SceneData::Registry.new
    registry.load_table(DataSpec::TABLE, DataSpec::Item).size.should eq(2)
    registry.data_schema("spec.item").label.should eq("Item")
  end

  it "loads one record and rejects the wrong shape or schema" do
    registry = DataSpec.registry
    settings = registry.load_data(%({"version": 1, "schema": "spec.settings", "value": {"title": "Tideweave"}}), DataSpec::Settings)
    settings.title.should eq("Tideweave")
    settings.volume.should eq(0.8)
    expect_raises(Garnet::SceneData::Error, /table/) { registry.load_data(DataSpec::TABLE, DataSpec::Item) }
    expect_raises(Garnet::SceneData::Error, /Expected spec.settings data/) { registry.load_table(DataSpec::TABLE, DataSpec::Settings) }
  end

  it "reports invalid values with their path" do
    bad = %({"version": 1, "schema": "spec.item", "schema_version": 2, "rows": [{"id": "x", "values": {"name": "X", "price": -1}}]})
    error = expect_raises(Garnet::SceneData::Error) { DataSpec.registry.load_table(bad, DataSpec::Item) }
    error.path.should eq("rows.x.price")
    error.code.should eq("out_of_range")
    missing = %({"version": 1, "schema": "spec.item", "schema_version": 2, "rows": [{"id": "x"}]})
    expect_raises(Garnet::SceneData::Error, /Missing property rows.x.name/) { DataSpec.registry.load_table(missing, DataSpec::Item) }
    duplicate = %({"version": 1, "schema": "spec.item", "rows": [{"id": "x", "values": {"name": "X"}}, {"id": "x", "values": {"name": "Y"}}]})
    expect_raises(Garnet::SceneData::Error, /Duplicate row x/) { DataSpec.registry.load_table(duplicate, DataSpec::Item) }
  end

  it "upgrades old versions with data migrations" do
    registry = DataSpec.registry
    registry.migrate_data("spec.item", from: 1) do |values|
      values = values.dup
      values["price"] = JSON::Any.new(values.delete("cost").try(&.as_i64) || 10_i64)
      values
    end
    old = %({"version": 1, "schema": "spec.item", "schema_version": 1, "rows": [{"id": "gem", "values": {"name": "Gem", "cost": 999}}]})
    registry.load_table(old, DataSpec::Item)["gem"].price.should eq(999)
    expect_raises(ArgumentError, /duplicate/) { registry.migrate_data("spec.item", from: 1) { |values| values } }
  end
end

describe Garnet::SceneData::Registry do
  it "rejects data schemas with entity or action fields" do
    registry = Garnet::SceneData::Registry.new
    schema = Garnet::SceneData::Schema.new("spec.bad", 1, [Garnet::SceneData::Field.entity("target", DataSpec::Spot)])
    expect_raises(ArgumentError, /can't reference entities/) { registry.register_data(schema) }
    expect_raises(ArgumentError, /Already registered/) do
      registry.register_data(DataSpec::Item)
      registry.register_data(DataSpec::Item)
    end
  end

  it "registers annotated data schemas with register_all" do
    registry = Garnet::SceneData::Registry.new
    registry.register_all(DataSpec)
    registry.data_schemas.map(&.id).sort!.should eq(%w[spec.item spec.settings])
    registry.register_all(DataSpec)
  end
end

describe Garnet::SceneData::DataDocument do
  it "applies operations as undoable edits and keeps values sparse" do
    document = Garnet::SceneData::DataDocument.new(DataSpec.registry, DataSpec::TABLE)
    document.table?.should be_true
    document.revision.should eq(0)
    document.apply([
      Garnet::SceneData::DataOperation.set("sword", "price", JSON::Any.new(150)),
      Garnet::SceneData::DataOperation.add_row("shield", {"name" => JSON::Any.new("Shield")}, index: 1),
    ]).should eq(1)
    document.row_ids.should eq(%w[sword shield apple])
    document.values("shield").should eq({"name" => JSON::Any.new("Shield")})
    document.resolved("shield")["price"].should eq(JSON::Any.new(10_i64))
    document.apply(Garnet::SceneData::DataOperation.move_row("apple", 0))
    document.apply(Garnet::SceneData::DataOperation.rename_row("apple", "green_apple"))
    document.apply(Garnet::SceneData::DataOperation.unset("sword", "rarity"))
    document.apply(Garnet::SceneData::DataOperation.remove_row("shield"))
    document.row_ids.should eq(%w[green_apple sword])
    document.values("sword").has_key?("rarity").should be_false
    document.revision.should eq(5)
    document.undo.should be_true
    document.row_ids.should eq(%w[green_apple sword shield])
    4.times { document.undo }
    document.row_ids.should eq(%w[sword apple])
    document.values("sword")["price"].should eq(JSON::Any.new(120_i64))
    document.can_undo?.should be_false
    document.redo.should be_true
    document.values("sword")["price"].should eq(JSON::Any.new(150_i64))
  end

  it "rejects an invalid batch without changing the document" do
    document = Garnet::SceneData::DataDocument.new(DataSpec.registry, DataSpec::TABLE)
    before = document.to_json
    error = expect_raises(Garnet::SceneData::Error) do
      document.apply([
        Garnet::SceneData::DataOperation.set("sword", "price", JSON::Any.new(5)),
        Garnet::SceneData::DataOperation.set("apple", "rarity", JSON::Any.new("mythic")),
      ])
    end
    error.path.should eq("rows.apple.rarity")
    expect_raises(Garnet::SceneData::Error, /Unknown row pear/) { document.apply(Garnet::SceneData::DataOperation.set("pear", "price", JSON::Any.new(1))) }
    expect_raises(Garnet::SceneData::Error, /already exists/) { document.apply(Garnet::SceneData::DataOperation.add_row("apple", {"name" => JSON::Any.new("A")})) }
    expect_raises(Garnet::SceneData::Error, /Missing property rows.pear.name/) { document.apply(Garnet::SceneData::DataOperation.add_row("pear")) }
    expect_raises(Garnet::SceneData::Error, /requires an asset of type texture/) { document.apply(Garnet::SceneData::DataOperation.set("sword", "icon", JSON::Any.new("nope"))) }
    stale = Garnet::SceneData::DataOperation.set("sword", "price", JSON::Any.new(1))
    stale.revision = 7
    expect_raises(Garnet::SceneData::Error, /revision has changed/) { document.apply(stale) }
    document.to_json.should eq(before)
    document.revision.should eq(0)
    document.apply(Garnet::SceneData::DataOperation.set("sword", "icon", JSON::Any.new("icons/sword")))
    document.values("sword")["icon"].should eq(JSON::Any.new("icons/sword"))
  end

  it "distinguishes a null asset override from an omitted set value and unset" do
    document = Garnet::SceneData::DataDocument.new(DataSpec.registry, DataSpec::TABLE)
    operation = Garnet::SceneData::DataOperation.set("sword", "icon", JSON::Any.new(nil))
    document.apply_json([JSON.parse(operation.to_json)])
    document.values("sword")["icon"].raw.should be_nil
    expect_raises(Garnet::SceneData::Error, /set needs a value/) do
      document.apply_json([JSON.parse(%({"op":"set","row":"sword","key":"icon"}))])
    end
    document.apply(Garnet::SceneData::DataOperation.unset("sword", "icon"))
    document.values("sword").has_key?("icon").should be_false
  end

  it "edits a record document and parses operations from JSON" do
    document = Garnet::SceneData::DataDocument.blank(DataSpec.registry, "spec.settings", table: false)
    document.table?.should be_false
    operations = Garnet::SceneData::DataOperation.parse_all(%([{"op": "set", "key": "volume", "value": 0.5}, {"op": "set", "key": "title", "value": "Quay"}]))
    document.apply(operations)
    document.resolved.should eq({"volume" => JSON::Any.new(0.5), "title" => JSON::Any.new("Quay")})
    expect_raises(Garnet::SceneData::Error, /no rows/) { document.apply(Garnet::SceneData::DataOperation.add_row("x")) }
    expect_raises(Garnet::SceneData::Error, /Invalid data operation/) { Garnet::SceneData::DataOperation.parse(%({"op": "explode"})) }
    DataSpec.registry.load_data(document.to_json, DataSpec::Settings).title.should eq("Quay")
  end

  it "replaces the whole document with replace_document" do
    document = Garnet::SceneData::DataDocument.blank(DataSpec.registry, "spec.item")
    document.row_ids.should be_empty
    document.apply(Garnet::SceneData::DataOperation.replace_document(JSON.parse(DataSpec::TABLE)))
    document.row_ids.should eq(%w[sword apple])
    wrong = JSON.parse(%({"version": 1, "schema": "spec.settings", "value": {}}))
    expect_raises(Garnet::SceneData::Error, /Expected spec.item data/) { document.apply(Garnet::SceneData::DataOperation.replace_document(wrong)) }
  end

  it "merges CSV rows by ID and converts cells by field kind" do
    document = Garnet::SceneData::DataDocument.new(DataSpec.registry, DataSpec::TABLE)
    csv = <<-CSV
      id,Name,price,rarity,stackable,tags
      sword,Sword,200,,,
      potion,Potion,25,common,yes,"[""drink"",""heal""]"
      CSV
    document.import_csv(csv).should eq(2)
    document.row_ids.should eq(%w[sword apple potion])
    document.values("sword").should eq({"name" => JSON::Any.new("Sword"), "price" => JSON::Any.new(200_i64)})
    document.values("apple")["stackable"].should eq(JSON::Any.new(true))
    potion = document.resolved("potion")
    potion["stackable"].should eq(JSON::Any.new(true))
    potion["tags"].should eq(JSON.parse(%(["drink","heal"])))
    document.undo
    document.row_ids.should eq(%w[sword apple])
  end

  it "replaces the table from CSV and reports bad cells" do
    document = Garnet::SceneData::DataDocument.new(DataSpec.registry, DataSpec::TABLE)
    document.import_csv("id,name\nbow,Bow\n", replace: true).should eq(1)
    document.row_ids.should eq(%w[bow])
    expect_raises(Garnet::SceneData::Error, /needs an id column/) { document.import_csv("name\nBow\n") }
    expect_raises(Garnet::SceneData::Error, /Unknown CSV column weight/) { document.import_csv("id,weight\nbow,3\n") }
    expect_raises(Garnet::SceneData::Error, /bow.price must be a number/) { document.import_csv("id,price\nbow,cheap\n") }
    expect_raises(Garnet::SceneData::Error, /repeats id bow/) { document.import_csv("id,name\nbow,A\nbow,B\n") }
    document.row_ids.should eq(%w[bow])
  end

  it "exports the table as CSV that imports back unchanged" do
    document = Garnet::SceneData::DataDocument.new(DataSpec.registry, DataSpec::TABLE)
    csv = document.to_csv
    csv.lines.first.should eq("id,name,price,rarity,stackable,tags,icon")
    copy = Garnet::SceneData::DataDocument.blank(DataSpec.registry, "spec.item")
    copy.import_csv(csv)
    copy.tree.should eq(document.tree)
  end

  it "writes a version 1 document at the current schema version" do
    document = Garnet::SceneData::DataDocument.new(DataSpec.registry, %({"version": 1, "schema": "spec.item", "schema_version": 2, "rows": [{"id": "a", "values": {"name": "A"}}]}))
    JSON.parse(document.to_json).should eq(JSON.parse(%({"version": 1, "schema": "spec.item", "schema_version": 2, "rows": [{"id": "a", "values": {"name": "A"}}]})))
  end
end

describe Garnet::SceneData::DataImporter do
  it "validates data assets on import and lists their asset dependencies" do
    registry = DataSpec.registry
    importer = Garnet::SceneData::DataImporter.new(registry)
    importer.kind.should eq("data")
    table = %({"version": 1, "schema": "spec.item", "schema_version": 2, "rows": [{"id": "s", "values": {"name": "S", "icon": "icons/sword"}}]})
    output = IO::Memory.new
    importer.import(Garnet::Content::MemorySource.new(table.to_slice), JSON::Any.new(nil), output)
    output.to_s.should eq(table)
    importer.dependencies(Garnet::Content::MemorySource.new(table.to_slice), JSON::Any.new(nil)).should eq(["icons/sword"])
    bad = %({"version": 1, "schema": "spec.item", "rows": [{"id": "s"}]})
    expect_raises(Garnet::SceneData::Error) { importer.import(Garnet::Content::MemorySource.new(bad.to_slice), JSON::Any.new(nil), IO::Memory.new) }
  end
end

describe "data JSON Schemas" do
  it "describes data operations and documents of one schema" do
    operations = Garnet::SceneData::JSONSchema.data_operations
    ops = operations["items"]["oneOf"].as_a.map(&.["properties"]["op"]["const"].as_s)
    ops.should eq(%w[set unset set_row add_row remove_row move_row rename_row replace_document])
    document = Garnet::SceneData::JSONSchema.data(DataSpec.registry, "spec.item")
    document["title"].should eq("Item")
    values = document["properties"]["rows"]["items"]["properties"]["values"]
    values["required"].should eq(JSON.parse(%(["name"])))
    values["properties"]["rarity"]["enum"].should eq(JSON.parse(%(["common","rare","legendary"])))
    values["properties"]["price"]["minimum"].should eq(JSON::Any.new(0.0))
    expect_raises(Garnet::SceneData::Error, /Unknown data schema/) { Garnet::SceneData::JSONSchema.data(DataSpec.registry, "spec.nope") }
  end
end
