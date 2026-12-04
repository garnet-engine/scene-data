require "spec"
require "file_utils"
require "http/client"
require "uuid"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-ui/testing"
require "../src/garnet-scene-data/editor/workspace"

module SpreadsheetSpec
  alias SD = Garnet::SceneData
  alias E = Garnet::Editor
  alias U = Garnet::UI

  enum Rarity
    Common
    Rare
    Epic
  end

  @[SD::Data(id: "ss.damage_type", label: "Damage Type", category: "Enums")]
  struct DamageType
    include SD::Authored

    @[SD::Property(label: "Label")]
    getter label : String

    def initialize(@label)
    end
  end

  @[SD::Data(id: "ss.tier", label: "Tier", category: "Balance")]
  struct Tier
    include SD::Authored

    @[SD::Property(min: 0.0)]
    getter multiplier : Float64 = 1.0

    @[SD::Property]
    getter title : String = ""

    def initialize(@multiplier = 1.0, @title = "")
    end
  end

  struct StatBonus
    include SD::Authored

    @[SD::Property]
    getter stat : String = "atk"

    @[SD::Property]
    getter amount : Int32 = 1

    def initialize(@stat = "atk", @amount = 1)
    end
  end

  @[SD::Data(id: "ss.item", label: "Item", category: "Gameplay")]
  struct Item
    include SD::Authored

    @[SD::Property(label: "Name")]
    getter name : String

    @[SD::Property(min: 0, label: "Price", step: 10)]
    getter price : Int32 = 10

    @[SD::Property(min: 1, max: 10, label: "Tier")]
    getter tier : Int32 = 1

    @[SD::Property(min: 0, label: "Sell Price")]
    getter sell_price : Int32 = 0

    @[SD::Property(label: "Margin")]
    getter margin : Int32 = 0

    @[SD::Property(label: "Rarity")]
    getter rarity : Rarity = Rarity::Common

    @[SD::Property(enum_table: "damage_types", label: "Damage")]
    getter damage : String = ""

    @[SD::Property(label: "Stackable")]
    getter? stackable : Bool = false

    @[SD::Property(label: "Tags")]
    getter tags : Array(String) = [] of String

    @[SD::Property(label: "Bonus")]
    getter bonus : StatBonus = StatBonus.new

    def initialize(@name, @price = 10, @tier = 1, @sell_price = 0, @margin = 0,
                   @rarity = Rarity::Common, @damage = "", @stackable = false,
                   @tags = [] of String, @bonus = StatBonus.new)
    end
  end

  @[SD::Data(id: "ss.shop", label: "Shop Offer", category: "Gameplay")]
  struct ShopOffer
    include SD::Authored

    @[SD::Property(label: "Item")]
    getter item : SD::DataReference(Item)

    @[SD::Property(min: 1)]
    getter stock : Int32 = 1

    @[SD::Property(min: 0)]
    getter total_value : Float64 = 0.0

    def initialize(@item, @stock = 1, @total_value = 0.0)
    end
  end

  @[SD::Component(id: "ss.vendor", version: 1)]
  struct Vendor < Garnet::Component
    include SD::Authored

    @[SD::Property]
    getter featured : SD::DataReference(Item)

    @[SD::Property]
    getter inventory : Array(SD::DataReference(Item)) = [] of SD::DataReference(Item)

    def initialize(@featured, @inventory = [] of SD::DataReference(Item))
    end
  end

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.registry : SD::Registry
    reg = SD::Registry.new
    reg.register_data(DamageType)
    reg.register_data(Tier)
    reg.register_data(Item)
    reg.register_data(ShopOffer)
    reg.register(Vendor)
    reg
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
      editor.frame(1400_f32, 900_f32)
      select
      when payload = done.receive
        return payload["result"]
      else
        raise "MCP call #{tool} timed out" if Time.instant > deadline
        sleep 2.milliseconds
      end
    end
  end

  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-data-ss-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(root, "assets", "data"))
    File.write(File.join(root, "garnet.project.json"), <<-JSON)
      {
        "schema": 1,
        "name": "Spreadsheet Test",
        "app_id": "org.example.spreadsheet",
        "executable": "SpreadsheetTest",
        "entry": "game.cr",
        "assets": {"roots": ["assets"]},
        "scenes": {"paths": [], "start": "town"},
        "targets": {"desktop": {"platform": "desktop", "backend": "gl"}}
      }
      JSON
    File.write(File.join(root, "game.cr"), %q(puts "ok"))

    damage_json = <<-JSON
      {"version": 1, "schema": "ss.damage_type", "schema_version": 1, "rows": [
        {"id": "slash", "values": {"label": "Slashing"}},
        {"id": "fire", "values": {"label": "Fire"}}
      ]}
      JSON
    tiers_json = <<-JSON
      {"version": 1, "schema": "ss.tier", "schema_version": 1, "rows": [
        {"id": "t1", "values": {"multiplier": 1.0, "title": "Starter"}},
        {"id": "t2", "values": {"multiplier": 1.5, "title": "Veteran"}}
      ]}
      JSON
    items_json = <<-JSON
      {"version": 1, "schema": "ss.item", "schema_version": 1, "rows": [
        {"id": "dagger", "values": {"name": "Dagger", "price": 50, "tier": 1, "rarity": "common", "damage": "slash"}},
        {"id": "sword", "values": {"name": "Iron Sword", "price": 150, "tier": 2, "rarity": "rare", "damage": "slash"}},
        {"id": "flame_axe", "values": {"name": "Flame Axe", "price": 400, "tier": 3, "rarity": "epic", "damage": "fire"}},
        {"id": "relic", "values": {"name": "Ancient Relic", "price": 800, "tier": 4, "rarity": "epic", "damage": "fire"}}
      ],
      "computed": {
        "sell_price": "round(price * 0.4)",
        "margin": "price - sell_price"
      },
      "views": [
        {"name": "Mid Tier", "filter": "tier >= 2 && price < 500", "sort": ["-price", "id"], "columns": ["id", "name", "price", "sell_price", "tier"]}
      ],
      "notes": {
        "designer": {"sword": "Core weapon"}
      }}
      JSON
    shops_json = <<-JSON
      {"version": 1, "schema": "ss.shop", "schema_version": 1, "rows": [
        {"id": "blacksmith_1", "values": {"item": {"table": "items", "row": "sword"}, "stock": 3}},
        {"id": "blacksmith_2", "values": {"item": {"table": "items", "row": "flame_axe"}, "stock": 1}}
      ],
      "computed": {
        "total_value": "lookup(item.table, item.row, \\"price\\") * stock"
      }}
      JSON
    town_scene = <<-JSON
      {"version": 1, "root": {"id": "town", "children": [
        {"id": "merchant", "components": [
          {"type": "ss.vendor", "version": 1, "values": {
            "featured": {"table": "items", "row": "sword"},
            "inventory": [{"table": "items", "row": "sword"}, {"table": "items", "row": "dagger"}]
          }}
        ]}
      ]}}
      JSON

    {
      "assets/data/damage_types.json" => {"damage_types", "data", damage_json},
      "assets/data/tiers.json"        => {"tiers", "data", tiers_json},
      "assets/data/items.json"        => {"items", "data", items_json},
      "assets/data/shops.json"        => {"shops", "data", shops_json},
      "assets/town.json"              => {"town", "scene", town_scene},
    }.each do |rel, (id, kind, content)|
      full = File.join(root, rel)
      File.write(full, content)
      File.write(full + Garnet::Content::AssetDatabase::SIDECAR,
        {guid: UUID.random.to_s, kind: kind, id: id, settings: {} of String => String}.to_json)
    end

    factory = ->(_project : E::Project) { SpreadsheetSpec.registry }
    yield root, factory
  ensure
    FileUtils.rm_rf(root) if root
  end
end

describe "Data mode formulas, views, notes, operations & importer" do
  it "evaluates arithmetic, round/min/max/clamp/if, chained formulas and cross-table lookup" do
    reg = SpreadsheetSpec.registry
    tiers = Garnet::SceneData::DataDocument.new(reg, <<-JSON)
      {"version": 1, "schema": "ss.tier", "rows": [
        {"id": "t1", "values": {"multiplier": 1.0, "title": "Base"}},
        {"id": "t2", "values": {"multiplier": 1.5, "title": "Elite"}}
      ]}
      JSON
    reg.register_data_table("tiers", tiers)

    items = Garnet::SceneData::DataDocument.new(reg, <<-JSON)
      {"version": 1, "schema": "ss.item", "rows": [
        {"id": "dagger", "values": {"name": "Dagger", "price": 50, "tier": 1}},
        {"id": "sword", "values": {"name": "Sword", "price": 150, "tier": 2}}
      ],
      "computed": {
        "sell_price": "clamp(round(if(tier >= 2, price * lookup(\\"tiers\\", \\"t2\\", \\"multiplier\\") * 0.4, price * 0.3)), 10, 500)",
        "margin": "max(0, price - sell_price)"
      }}
      JSON
    reg.register_data_table("items", items)

    dagger = items.resolved("dagger")
    dagger["sell_price"].as_i64.should eq(15) # round(50 * 0.3) = 15
    dagger["margin"].as_i64.should eq(35)

    sword = items.resolved("sword")
    sword["sell_price"].as_i64.should eq(90) # round(150 * 1.5 * 0.4) = 90
    sword["margin"].as_i64.should eq(60)
  end

  it "detects formula cycles, syntax errors, unknown variables and type mismatches" do
    reg = SpreadsheetSpec.registry
    doc = Garnet::SceneData::DataDocument.new(reg, <<-JSON)
      {"version": 1, "schema": "ss.item", "rows": [
        {"id": "sword", "values": {"name": "Sword", "price": 100, "tier": 1}}
      ]}
      JSON

    # Self-cycle
    err = expect_raises(Garnet::SceneData::Error) do
      doc.apply(Garnet::SceneData::DataOperation.set_formula("sell_price", "sell_price + 1"))
    end
    err.domain_code.should eq("cycle")

    # Mutual cycle (sell_price -> margin -> sell_price)
    doc.apply(Garnet::SceneData::DataOperation.set_formula("sell_price", "margin + 5"))
    err2 = expect_raises(Garnet::SceneData::Error) do
      doc.apply(Garnet::SceneData::DataOperation.set_formula("margin", "sell_price * 2"))
    end
    err2.domain_code.should eq("cycle")

    # Unknown variable
    err3 = expect_raises(Garnet::SceneData::Error) do
      doc.apply(Garnet::SceneData::DataOperation.set_formula("margin", "nonexistent_col + 1"))
    end
    err3.code.should eq("unknown_property")

    # Type mismatch (assigning text expression to numeric column)
    err4 = expect_raises(Garnet::SceneData::Error) do
      doc.apply(Garnet::SceneData::DataOperation.set_formula("margin", "name"))
    end
    err4.code.should eq("invalid_value")

    # Syntax error
    expect_raises(Garnet::SceneData::Error) do
      doc.apply(Garnet::SceneData::DataOperation.set_formula("margin", "price * ("))
    end

    # Runtime formula error (division by zero) surfaces in #problems and fails import
    doc.apply([
      Garnet::SceneData::DataOperation.set("sword", "price", JSON::Any.new(0)),
      Garnet::SceneData::DataOperation.clear_formula("sell_price"),
      Garnet::SceneData::DataOperation.set_formula("sell_price", "round(100 / price)"),
    ])
    probs = doc.problems
    probs.size.should eq(1)
    probs.first.row.should eq("sword")
    probs.first.key.should eq("sell_price")
    probs.first.code.should eq("division_by_zero")

    importer = Garnet::SceneData::DataImporter.new(reg)
    expect_raises(Garnet::SceneData::Error) do
      importer.import(Garnet::Content::MemorySource.new(doc.to_json.to_slice), JSON::Any.new(nil), IO::Memory.new)
    end
  end

  it "resolves computed formulas and strips computed, views, and notes on import" do
    reg = SpreadsheetSpec.registry
    doc = Garnet::SceneData::DataDocument.new(reg, <<-JSON)
      {"version": 1, "schema": "ss.item", "rows": [
        {"id": "sword", "values": {"name": "Sword", "price": 150, "tier": 2}}
      ],
      "computed": {"sell_price": "round(price * 0.4)"},
      "views": [{"name": "All", "filter": "price > 0", "sort": ["-price"]}],
      "notes": {"designer": {"sword": "Never ship this note"}}}
      JSON

    importer = Garnet::SceneData::DataImporter.new(reg)
    output = IO::Memory.new
    importer.import(Garnet::Content::MemorySource.new(doc.to_json.to_slice), JSON::Any.new(nil), output)
    artifact = JSON.parse(output.to_s)
    artifact["computed"]?.should be_nil
    artifact["views"]?.should be_nil
    artifact["notes"]?.should be_nil

    loaded = reg.load_table(output.to_s, SpreadsheetSpec::Item)
    loaded["sword"].sell_price.should eq(60)
  end

  it "supports set_many, fill down, fill series, set_formula/clear_formula, set_view/remove_view, and notes with full undo/redo" do
    reg = SpreadsheetSpec.registry
    doc = Garnet::SceneData::DataDocument.new(reg, <<-JSON)
      {"version": 1, "schema": "ss.item", "rows": [
        {"id": "dagger", "values": {"name": "Dagger", "price": 20, "tier": 1}},
        {"id": "sword", "values": {"name": "Sword", "price": 100, "tier": 1}},
        {"id": "axe", "values": {"name": "Axe", "price": 200, "tier": 1}}
      ]}
      JSON

    # set_many as one undo step
    doc.apply(Garnet::SceneData::DataOperation.set_many([
      Garnet::SceneData::DataOperation::CellEdit.new("price", JSON::Any.new(160), row: "sword"),
      Garnet::SceneData::DataOperation::CellEdit.new("price", JSON::Any.new(140), row: "axe"),
    ]))
    doc.values("sword")["price"].as_i64.should eq(160)
    doc.values("axe")["price"].as_i64.should eq(140)
    doc.undo.should be_true
    doc.values("sword")["price"].as_i64.should eq(100)
    doc.values("axe")["price"].as_i64.should eq(200)
    doc.redo.should be_true

    # fill arithmetic series
    doc.apply(Garnet::SceneData::DataOperation.fill("tier", %w[dagger sword axe],
      series: Garnet::SceneData::DataOperation::FillSeries.new(1.0, 2.0)))
    doc.values("dagger")["tier"].as_i64.should eq(1)
    doc.values("sword")["tier"].as_i64.should eq(3)
    doc.values("axe")["tier"].as_i64.should eq(5)

    # fill down from first row
    doc.apply(Garnet::SceneData::DataOperation.fill("rarity", %w[sword axe], value: JSON::Any.new("rare")))
    doc.values("sword")["rarity"].as_s.should eq("rare")
    doc.values("axe")["rarity"].as_s.should eq("rare")

    # set_formula / clear_formula
    doc.apply(Garnet::SceneData::DataOperation.set_formula("sell_price", "round(price * 0.5)"))
    doc.resolved("sword")["sell_price"].as_i64.should eq(80)
    doc.apply(Garnet::SceneData::DataOperation.clear_formula("sell_price"))
    doc.computed?("sell_price").should be_false

    # set_view / query / remove_view
    view = Garnet::SceneData::DataView.new("Tier 2+", filter: "tier >= 3 && price < 500",
      sort: ["-price", "id"], columns: %w[id name price tier])
    doc.apply(Garnet::SceneData::DataOperation.set_view(view))
    queried = doc.query(view: "Tier 2+")
    queried.map(&.[0]).should eq(%w[sword axe])
    queried.first[1].keys.should eq(%w[name price tier])
    doc.apply(Garnet::SceneData::DataOperation.remove_view("Tier 2+"))
    doc.views.should be_empty

    # editor-only notes columns + rename_row preservation
    doc.apply([
      Garnet::SceneData::DataOperation.add_note_column("qa"),
      Garnet::SceneData::DataOperation.set("sword", "notes.qa", JSON::Any.new("Needs VFX")),
    ])
    doc.note("qa", "sword").should eq("Needs VFX")
    doc.apply(Garnet::SceneData::DataOperation.rename_row("sword", "broad_sword"))
    doc.note("qa", "broad_sword").should eq("Needs VFX")
    doc.undo.should be_true
    doc.note("qa", "sword").should eq("Needs VFX")
  end

  it "round-trips CSV/TSV preserving column order, pastes TSV blocks as one undo step, and runs Find & Replace" do
    reg = SpreadsheetSpec.registry
    doc = Garnet::SceneData::DataDocument.new(reg, <<-JSON)
      {"version": 1, "schema": "ss.item", "rows": [
        {"id": "dagger", "values": {"name": "Old Dagger", "price": 40, "tier": 1}},
        {"id": "sword", "values": {"name": "Old Sword", "price": 120, "tier": 2}},
        {"id": "shield", "values": {"name": "Shield", "price": 90, "tier": 2}}
      ],
      "computed": {"sell_price": "round(price * 0.4)"}}
      JSON

    # Custom column order CSV & TSV round-trip
    cols = %w[tier name price]
    csv = doc.to_csv(cols)
    csv.lines.first.should eq("id,tier,name,price")
    tsv = doc.to_tsv(cols)
    tsv.lines.first.should eq("id\ttier\tname\tprice")

    copy = Garnet::SceneData::DataDocument.blank(reg, "ss.item")
    copy.import_tsv(tsv).should eq(3)
    copy.values("sword")["price"].as_i64.should eq(120)
    copy.values("sword")["name"].as_s.should eq("Old Sword")

    # Rectangular TSV clipboard paste (2x2 block) as one set_many undo step; skips computed column
    pasted = doc.paste_tsv("250\t3\n310\t4\n", start_row: "dagger", columns: %w[price tier sell_price], start_col_index: 0)
    pasted.should eq(4)
    doc.values("dagger")["price"].as_i64.should eq(250)
    doc.values("dagger")["tier"].as_i64.should eq(3)
    doc.values("sword")["price"].as_i64.should eq(310)
    doc.values("sword")["tier"].as_i64.should eq(4)
    doc.undo.should be_true
    doc.values("dagger")["price"].as_i64.should eq(40)
    doc.values("sword")["price"].as_i64.should eq(120)

    # Find & Replace scoped to one column as one undo step
    matches = doc.find_cells("Old", column: "name")
    matches.map(&.row).should eq(%w[dagger sword])
    replaced = doc.replace_cells("Old", "Fine", column: "name")
    replaced.should eq(2)
    doc.values("dagger")["name"].as_s.should eq("Fine Dagger")
    doc.values("sword")["name"].as_s.should eq("Fine Sword")
    doc.undo.should be_true
    doc.values("dagger")["name"].as_s.should eq("Old Dagger")
  end

  it "validates DataReference(T), enum tables, Used By, and atomic cross-document rename_row fix-ups" do
    SpreadsheetSpec.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      session = Garnet::Editor::ProjectSession.new(project, factory)

      # Enum table schema check & dynamic options without rebuild
      session.registry.data_schema("ss.damage_type").enum_table?.should be_true
      session.registry.enum_table_options("damage_types").should eq([{"slash", "Slashing"}, {"fire", "Fire"}])

      # Adding a new enum row live allows items to use it immediately!
      session.data("damage_types").document.apply(
        Garnet::SceneData::DataOperation.add_row("ice", {"label" => JSON::Any.new("Frost")})
      )
      session.data("items").document.apply(
        Garnet::SceneData::DataOperation.set("dagger", "damage", JSON::Any.new("ice"))
      )
      expect_raises(Garnet::SceneData::Error, /enum table damage_types/) do
        session.data("items").document.apply(
          Garnet::SceneData::DataOperation.set("dagger", "damage", JSON::Any.new("plasma"))
        )
      end

      # DataReference validation rejects missing rows
      expect_raises(Garnet::SceneData::Error, /unknown row missing_blade/) do
        session.data("shops").document.apply(
          Garnet::SceneData::DataOperation.set("blacksmith_1", "item",
            JSON::Any.new({"table" => JSON::Any.new("items"), "row" => JSON::Any.new("missing_blade")}))
        )
      end

      # Used By lists both shops table and town scene!
      usages = session.row_used_by("items", "sword")
      usages.map { |usage| {usage.kind, usage.document, usage.node_or_row} }.should eq([
        {"data", "shops", "blacksmith_1"},
        {"scene", "town", "merchant"},
        {"scene", "town", "merchant"},
      ])

      # Cross-table lookup in shops resolves items.sword.price (150) * stock (3) = 450
      session.data("shops").document.resolved("blacksmith_1")["total_value"].as_i64.should eq(450)

      # Atomic cross-document rename_row fixes up items, shops, AND town scene in one transaction!
      tx = session.rename_data_row("items", "sword", "steel_sword")
      tx.documents.should contain("items")
      tx.documents.should contain("shops")
      tx.documents.should contain("town")

      session.data("items").document.row_ids.should contain("steel_sword")
      session.data("shops").document.values("blacksmith_1")["item"]["row"].as_s.should eq("steel_sword")
      session.scene("town").document.property?("merchant", "ss.vendor", "featured").try(&.["row"].as_s).should eq("steel_sword")
      session.scene("town").document.property?("merchant", "ss.vendor", "inventory").try(&.[0]["row"].as_s).should eq("steel_sword")

      # Single transaction undo reverts items, shops, AND town scene together!
      session.transactions.undo.should_not be_nil
      session.data("items").document.row_ids.should contain("sword")
      session.data("shops").document.values("blacksmith_1")["item"]["row"].as_s.should eq("sword")
      session.scene("town").document.property?("merchant", "ss.vendor", "featured").try(&.["row"].as_s).should eq("sword")

      # Single transaction redo reapplies all three!
      session.transactions.redo.should_not be_nil
      session.data("shops").document.values("blacksmith_1")["item"]["row"].as_s.should eq("steel_sword")
      session.scene("town").document.property?("merchant", "ss.vendor", "featured").try(&.["row"].as_s).should eq("steel_sword")
    end
  end

  it "exposes query_table MCP tool with computed formulas resolved and supports DataFunction / DataLint plugins" do
    SpreadsheetSpec.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, SpreadsheetSpec.font, session.active.path,
        project_session: session, plugins: plugins)
      begin
        # Register a custom DataFunction and DataLint at runtime
        editor.data_plugins.register_function(
          Garnet::Expression::Function.typed("bonus_tax", [Garnet::Expression::Type::FLOAT], Garnet::Expression::Type::FLOAT,
            ->(args : Array(Garnet::Expression::Value)) { (args[0].as(Float64) * 1.1).as(Garnet::Expression::Value) })
        )
        editor.data_plugins.register_lint do |doc, _ref|
          next [] of Garnet::SceneData::DataProblem unless doc.schema_id == "ss.item"
          doc.row_ids.compact_map do |rid|
            price = doc.resolved(rid)["price"].as_i64
            if price > 500
              Garnet::SceneData::DataProblem.new("Item price #{price} exceeds 500", code: "price_cap",
                severity: :warning, source: "lint", row: rid, key: "price")
            end
          end
        end

        editor.frame(1400_f32, 900_f32)
        url = editor.start_mcp

        # Query table over MCP with filter, sort, columns & limit
        res = SpreadsheetSpec.call_mcp(editor, url, "query_table", {
          "asset"   => JSON::Any.new("items"),
          "filter"  => JSON::Any.new("tier >= 2 && price < 500"),
          "sort"    => JSON.parse(%(["-price", "id"])),
          "columns" => JSON.parse(%(["id", "name", "price", "sell_price"])),
          "limit"   => JSON::Any.new(5),
        })["structuredContent"]

        res["asset"].as_s.should eq("items")
        res["total"].as_i.should eq(2)
        rows = res["rows"].as_a
        rows.map(&.["id"].as_s).should eq(%w[flame_axe sword])
        rows[0]["values"]["sell_price"].as_i64.should eq(160) # round(400 * 0.4)
        rows[1]["values"]["sell_price"].as_i64.should eq(60)  # round(150 * 0.4)

        # Verify custom DataFunction works in formulas
        session.data("items").document.extra_functions = editor.data_plugins.all_functions(plugins)
        session.data("items").document.apply(Garnet::SceneData::DataOperation.set_formula("sell_price", "round(bonus_tax(price))"))
        session.data("items").document.resolved("sword")["sell_price"].as_i64.should eq(165)

        # Verify DataMode commands are registered
        cmd_ids = editor.commands.available("data").map(&.id)
        %w[data.save data.undo data.redo data.export_csv data.import_csv data.find_replace data.fill_down data.fill_series data.toggle_chart].each do |id|
          cmd_ids.should contain(id)
        end
      ensure
        editor.close
      end
    end
  end

  it "drives full interactive spreadsheet UI via UI::TestDriver" do
    SpreadsheetSpec.with_project do |root, factory|
      project = Garnet::Editor::Project.open(root)
      plugins = Garnet::Editor::PluginSet.discover
      session = Garnet::Editor::ProjectSession.new(project, factory, documents: plugins.document_registry)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, SpreadsheetSpec.font, session.active.path,
        project_session: session, plugins: plugins)

      # Add a lint rule so Problems drawer has a clickable cell problem
      editor.data_plugins.register_lint do |doc, _ref|
        next [] of Garnet::SceneData::DataProblem unless doc.schema_id == "ss.item"
        doc.row_ids.compact_map do |rid|
          if doc.resolved(rid)["price"].as_i64 >= 800
            Garnet::SceneData::DataProblem.new("Relic price too high", code: "price_cap",
              severity: :warning, source: "lint", row: rid, key: "price")
          end
        end
      end

      driver = Garnet::UI::TestDriver.new(editor.data_workspace, 1440_f32, 900_f32)
      sync = -> do
        editor.refresh_data_view
        driver.refresh
      end

      begin
        sync.call

        # 1. Open 'items' table from the categorized left browser
        driver.click(test_id: "data:items")
        sync.call
        editor.data_open.should eq("items")
        editor.data_row.should eq("dagger")

        # 2. Click a cell in-grid to select, click again to edit in-cell, and commit via Enter
        driver.click(test_id: "data-cell:sword:price")
        sync.call
        editor.data_active_cell.should eq({"sword", "price"})
        driver.click(test_id: "data-cell:sword:price")
        sync.call
        frame = sync.call
        edit_nodes = frame.find(test_id: "data-edit:sword:price")
        edit_nodes.size.should eq(1)
        edit_nodes.first[Garnet::UI::Editable].field.buffer.replace_all("250")
        driver.press(Garnet::Input::Key::Enter)
        sync.call
        session.data("items").document.values("sword")["price"].as_i64.should eq(250)
        session.data("items").document.resolved("sword")["sell_price"].as_i64.should eq(100) # recomputed!

        # 3. Edit a column formula via the Formula Bar
        driver.click(test_id: "data-cell:sword:sell_price")
        sync.call
        formula_field = sync.call.find(test_id: "data-formula-input").first[Garnet::UI::Editable].field
        formula_field.buffer.replace_all("= round(price * 0.5)")
        driver.click(test_id: "data-formula-apply")
        sync.call
        session.data("items").document.formula?("sell_price").should eq("round(price * 0.5)")
        session.data("items").document.resolved("sword")["sell_price"].as_i64.should eq(125)

        # 4. Multi-cell rectangular selection + Fill Series via UI popover
        editor.select_data_range(0, 2, 3, 2) # tier column across all 4 rows
        sync.call
        editor.data_selection_cells.size.should eq(4)
        driver.click(test_id: "data-fill-series")
        sync.call
        sync.call.find(test_id: "data-series-start").first[Garnet::UI::Editable].field.buffer.replace_all("1")
        sync.call.find(test_id: "data-series-step").first[Garnet::UI::Editable].field.buffer.replace_all("2")
        driver.click(test_id: "data-series-apply")
        sync.call
        session.data("items").document.values("dagger")["tier"].as_i64.should eq(1)
        session.data("items").document.values("sword")["tier"].as_i64.should eq(3)
        session.data("items").document.values("flame_axe")["tier"].as_i64.should eq(5)
        session.data("items").document.values("relic")["tier"].as_i64.should eq(7)

        # 5. Switch to saved view 'Mid Tier' and back to 'All'
        driver.click(test_id: "data-view:Mid Tier")
        sync.call
        editor.data_active_view.should eq("Mid Tier")
        sync.call.find(test_id: "data-row:dagger").should be_empty
        sync.call.find(test_id: "data-row:sword").size.should eq(1)
        driver.click(test_id: "data-view:all")
        sync.call
        sync.call.find(test_id: "data-row:dagger").size.should eq(1)

        # 6. Open Find & Replace bar, search, and Replace All
        driver.click(test_id: "data-find-toggle")
        sync.call
        editor.data_find_open?.should be_true
        sync.call.find(test_id: "data-find-query").first[Garnet::UI::Editable].field.buffer.replace_all("Flame")
        sync.call.find(test_id: "data-replace-input").first[Garnet::UI::Editable].field.buffer.replace_all("Blaze")
        sync.call
        driver.click(test_id: "data-replace-all")
        sync.call
        session.data("items").document.values("flame_axe")["name"].as_s.should eq("Blaze Axe")

        # 7. Click a Problem in the Problems drawer -> selects & focuses that exact cell!
        driver.click(test_id: "data-drawer-tab:problems")
        sync.call
        editor.data_problems.any? { |problem| problem.row == "relic" && problem.key == "price" }.should be_true
        driver.click(test_id: "data-problem:0")
        sync.call
        editor.data_active_cell.should eq({"relic", "price"})

        # 8. Open Chart Drawer and switch Bar <-> Line; verify live Graphics::Drawing rendered!
        driver.click(test_id: "data-toggle-chart")
        sync.call
        editor.data_drawer_tab.should eq(:chart)
        bar_drawing = editor.data_chart_drawing
        bar_drawing.try(&.size).should_not be_nil
        (bar_drawing.try(&.size) || 0).should be > 5
        sync.call.find(test_id: "data-chart-canvas").size.should eq(1)
        driver.click(test_id: "data-chart-mode:line")
        sync.call
        editor.data_chart_mode.should eq(Garnet::Editor::DataChart::Mode::Line)
        (editor.data_chart_drawing.try(&.size) || 0).should be > 5

        # 9. Undo, Redo, and Save
        editor.data_history(true).should be_true
        session.data("items").document.values("flame_axe")["name"].as_s.should eq("Flame Axe")
        editor.data_history(false).should be_true
        session.data("items").document.values("flame_axe")["name"].as_s.should eq("Blaze Axe")
        editor.data_save.should be_true
        session.data("items").dirty?.should be_false
        File.read(session.data("items").path).should contain("Blaze Axe")

        # 10. Scroll horizontally keeping ID column frozen, then toggle in-cell boolean,
        #     pick enum-table choice, open nested sub-grid for array, sort column,
        #     and jump via DataReference "Go to Row" + "Used By"!
        4.times do
          driver.click(test_id: "data-hscroll-right")
          sync.call
        end
        sync.call.find(test_id: "data-row:dagger").size.should eq(1) # frozen ID still visible!

        driver.click(test_id: "data-cell:dagger:stackable")
        sync.call
        session.data("items").document.values("dagger")["stackable"].as_bool.should be_true

        # Enum table in-cell choice picker
        driver.click(test_id: "data-cell:dagger:damage")
        sync.call
        driver.click(test_id: "data-cell-choice:dagger:damage:fire")
        sync.call
        session.data("items").document.values("dagger")["damage"].as_s.should eq("fire")

        # Nested sub-grid for Array field ('tags')
        driver.click(test_id: "data-cell:dagger:tags")
        sync.call
        sync.call.find(test_id: "data-subgrid:dagger:tags").size.should eq(1)
        driver.click(test_id: "array-add:subgrid.dagger.tags")
        sync.call
        session.data("items").document.values("dagger")["tags"].as_a.size.should eq(1)
        driver.click(test_id: "data-subgrid-close:dagger:tags")
        sync.call

        # Scroll back left to click price column header to sort asc/desc
        4.times do
          driver.click(test_id: "data-hscroll-left")
          sync.call
        end
        driver.click(test_id: "data-col:price")
        sync.call
        driver.click(test_id: "data-col:price")
        sync.call

        # Open 'shops' table, click DataReference cell, click "Go to Row" -> jumps to items.sword!
        driver.click(test_id: "data:shops")
        sync.call
        editor.data_open.should eq("shops")
        driver.click(test_id: "data-cell:blacksmith_1:item")
        sync.call
        driver.click(test_id: "data-goto-ref:blacksmith_1:item")
        sync.call
        editor.data_open.should eq("items")
        editor.data_row.should eq("sword")

        # Used By section shows shops.blacksmith_1 and clicking it jumps back to shops!
        sync.call.find(test_id: "data-used-by:shops:blacksmith_1").size.should eq(1)
        driver.click(test_id: "data-used-by:shops:blacksmith_1")
        sync.call
        editor.data_open.should eq("shops")
        editor.data_row.should eq("blacksmith_1")
      ensure
        driver.close
        editor.close
      end
    end
  end
end
