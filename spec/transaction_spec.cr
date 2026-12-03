require "spec"
require "file_utils"
require "uuid"
require "../src/garnet-scene-data/editor/headless"

module TransactionSpec
  alias E = Garnet::Editor
  alias Data = Garnet::SceneData

  @[Data::Data(id: "spec.tx_item", version: 1, label: "Item")]
  struct Item
    include Data::Authored

    @[Data::Property(label: "Price", min: 0.0)]
    getter price : Int32 = 10

    def initialize(@price = 10)
    end
  end

  @[Data::Data(id: "spec.tx_offer", version: 1, label: "Offer")]
  struct Offer
    include Data::Authored

    @[Data::Property(label: "Item")]
    getter item : String = ""

    def initialize(@item = "")
    end
  end

  def self.registry : Data::Registry
    registry = Data::Registry.new
    registry.register_data(Item)
    registry.register_data(Offer)
    registry
  end

  FACTORY = ->(_project : E::Project) { TransactionSpec.registry }

  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-transactions-#{Random::Secure.hex(8)}")
    assets = File.join(root, "assets")
    Dir.mkdir_p(assets)
    File.write(File.join(root, "garnet.project.json"), <<-JSON)
      {"schema":1,"name":"Transactions","app_id":"org.example.transactions","executable":"Transactions","entry":"game.cr",
       "assets":{"roots":["assets"]},"scenes":{"paths":[],"start":"level"},
       "targets":{"desktop":{"platform":"desktop","backend":"gl"}}}
      JSON
    File.write(File.join(root, "game.cr"), %q(puts "ok"))
    File.write(File.join(assets, "level.json"), %({"version":1,"root":{"id":"level","children":[{"id":"stall","name":"Potion stall"}]}}))
    items = Data::DataDocument.blank(registry, "spec.tx_item", table: true)
    items.apply(Data::DataOperation.add_row("potion", {"price" => JSON::Any.new(25_i64)}))
    File.write(File.join(assets, "items.json"), items.to_json)
    offers = Data::DataDocument.blank(registry, "spec.tx_offer", table: true)
    offers.apply(Data::DataOperation.add_row("morning", {"item" => JSON::Any.new("potion")}))
    File.write(File.join(assets, "offers.json"), offers.to_json)
    {"level.json" => {"level", "scene"}, "items.json" => {"items", "data"}, "offers.json" => {"offers", "data"}}.each do |file, (id, kind)|
      File.write(File.join(assets, file + Garnet::Content::AssetDatabase::SIDECAR),
        {guid: UUID.random.to_s, kind: kind, id: id, settings: {} of String => String}.to_json)
    end
    yield root
  ensure
    FileUtils.rm_rf(root) if root
  end

  def self.session(root : String) : E::ProjectSession
    E::ProjectSession.new(E::Project.open(File.join(root, "garnet.project.json")), FACTORY)
  end

  # Renames item potion to tonic in the items table, the offer that uses
  # it, and the scene node named after it.
  def self.rename_parts(*, items_revision : UInt64? = nil) : Array(E::TransactionPart)
    [
      E::TransactionPart.new("items", [JSON.parse(%({"op":"rename_row","row":"potion","id":"tonic"}))], items_revision),
      E::TransactionPart.new("offers", [JSON.parse(%({"op":"set","row":"morning","key":"item","value":"tonic"}))]),
      E::TransactionPart.new("level", [JSON.parse(%({"op":"rename","node":"stall","name":"Tonic stall"}))]),
    ]
  end

  def self.state(session : E::ProjectSession) : {Array(String), String, String?}
    {session.data("items").document.row_ids, session.data("offers").document.values("morning")["item"].as_s,
     session.scene("level").document.tree["root"]["children"][0]["name"].as_s?}
  end

  def self.error(& : ->) : Data::Error
    yield
    raise "Expected a scene data error"
  rescue error : Data::Error
    error
  end
end

describe "multi-document transactions" do
  it "edits several documents as one step that undoes and redoes together" do
    TransactionSpec.with_project do |root|
      session = TransactionSpec.session(root)
      begin
        before = TransactionSpec.state(session)
        before.should eq({["potion"], "potion", "Potion stall"})
        transaction = session.transact("Rename potion", TransactionSpec.rename_parts)
        transaction.documents.should eq(%w[items offers level])
        TransactionSpec.state(session).should eq({["tonic"], "tonic", "Tonic stall"})
        transaction.steps.first.inverse.should_not be_empty
        JSON.parse(transaction.to_json)["documents"].as_a.map(&.["kind"].as_s).should eq(%w[data data scene])
        session.transactions.last_undo.should be(transaction)
        session.transactions.current?(transaction).should be_true

        session.transactions.undo.should be(transaction)
        TransactionSpec.state(session).should eq(before)
        session.transactions.last_undo.should be_nil
        session.transactions.last_redo.should be(transaction)

        session.transactions.redo.should be(transaction)
        TransactionSpec.state(session).should eq({["tonic"], "tonic", "Tonic stall"})
        session.transactions.undo
        session.transactions.undo.should be_nil
      ensure
        session.close
      end
    end
  end

  it "changes nothing when any part fails, a guard is stale or a document repeats" do
    TransactionSpec.with_project do |root|
      session = TransactionSpec.session(root)
      begin
        before = TransactionSpec.state(session)
        broken = TransactionSpec.rename_parts
        broken[1] = Garnet::Editor::TransactionPart.new("offers", [JSON.parse(%({"op":"set","row":"evening","key":"item","value":"tonic"}))])
        error = TransactionSpec.error { session.transact("Rename potion", broken) }
        error.code.should eq("unknown_row")
        error.path.should eq("offers:rows.evening")
        TransactionSpec.state(session).should eq(before)
        session.data("items").document.can_undo?.should be_false

        revision = session.data("items").document.revision
        error = TransactionSpec.error { session.transact("Rename potion", TransactionSpec.rename_parts(items_revision: revision + 1)) }
        {error.code, error.path, error.expected, error.actual}.should eq({"revision_conflict", "items", (revision + 1).to_s, revision.to_s})
        TransactionSpec.error { session.transact("Twice", TransactionSpec.rename_parts + TransactionSpec.rename_parts[0, 1]) }.code.should eq("duplicate")
        TransactionSpec.error { session.transact("Nothing", [] of Garnet::Editor::TransactionPart) }.code.should eq("missing_property")
        TransactionSpec.state(session).should eq(before)
        session.transactions.last_undo.should be_nil

        trees = session.check_transaction(TransactionSpec.rename_parts(items_revision: revision))
        trees[0]["rows"].to_json.should contain("tonic")
        TransactionSpec.state(session).should eq(before)
      ensure
        session.close
      end
    end
  end

  it "stops undoing as a whole once a document changes on its own" do
    TransactionSpec.with_project do |root|
      session = TransactionSpec.session(root)
      begin
        transaction = session.transact("Rename potion", TransactionSpec.rename_parts)
        offers = session.data("offers").document
        offers.undo.should be_true # the offer's own history holds its part
        session.transactions.current?(transaction).should be_false
        error = TransactionSpec.error { session.transactions.undo }
        {error.code, error.path}.should eq({"revision_conflict", "offers"})
        session.transactions.last_undo.should be_nil
        TransactionSpec.state(session).should eq({["tonic"], "potion", "Tonic stall"})

        # A closed document can't take part in an undo either.
        second = session.transact("Reprice", [Garnet::Editor::TransactionPart.new("items", [JSON.parse(%({"op":"set","row":"tonic","key":"price","value":30}))])])
        session.save_document("items")
        session.close_document("items")
        session.transactions.current?(second).should be_false
        TransactionSpec.error { session.transactions.undo }.message.to_s.should contain("closed or reloaded")
      ensure
        session.close
      end
    end
  end

  it "parses transaction files" do
    label, parts = Garnet::Editor::TransactionPart.parse_batch(JSON.parse(
      %({"label":"Rename","documents":[{"document":"items","operations":[{"op":"rename_row","row":"a","id":"b"}],"revision":3}]})))
    label.should eq("Rename")
    parts.map { |part| {part.document, part.operations.size, part.revision} }.should eq([{"items", 1, 3_u64}])
    Garnet::Editor::TransactionPart.parse_batch(JSON.parse(%([{"document":"x","operations":[]}])))[0].should be_nil
    TransactionSpec.error { Garnet::Editor::TransactionPart.parse_batch(JSON.parse(%({"documents":[{"operations":[]}]}))) }.path.should eq("documents.0.document")
    TransactionSpec.error { Garnet::Editor::TransactionPart.parse_batch(JSON.parse(%([{"document":"x","operations":[],"revision":-1}]))) }.code.should eq("invalid_value")
    TransactionSpec.error { Garnet::Editor::TransactionPart.parse_batch(JSON.parse(%("nope"))) }.code.should eq("invalid_json")
  end

  it "applies a batch file from garnet asset apply --batch" do
    TransactionSpec.with_project do |root|
      batch = File.join(root, "rename.json")
      parts = TransactionSpec.rename_parts.map { |part| {"document" => part.document, "operations" => part.operations} }
      File.write(batch, {"label" => "Rename potion", "documents" => parts}.to_json)
      run = ->(args : Array(String)) do
        output, error = IO::Memory.new, IO::Memory.new
        status = Garnet::Editor::Headless.run(args, root, TransactionSpec::FACTORY, output, error)
        {status, output.to_s.presence.try { |text| JSON.parse(text) }, error.to_s.presence.try { |text| JSON.parse(text) }}
      end
      items_file = File.join(root, "assets", "items.json")

      status, result, _ = run.call(["asset", "apply", "--batch", batch, "--dry-run"])
      status.should eq(0)
      (result || fail "no result")["documents"].as_a.map(&.["id"].as_s).should eq(%w[items offers level])
      File.read(items_file).should contain("potion")

      status, result, _ = run.call(["asset", "apply", "--batch", batch])
      status.should eq(0)
      (result || fail "no result")["label"].should eq("Rename potion")
      File.read(items_file).should contain("tonic")
      File.read(File.join(root, "assets", "offers.json")).should contain("tonic")
      File.read(File.join(root, "assets", "level.json")).should contain("Tonic stall")

      # Already renamed: the batch fails as a whole and reports which document.
      File.write(batch, <<-JSON)
        {"documents":[{"document":"offers","operations":[{"op":"set","row":"morning","key":"item","value":"elixir"}]},
                      {"document":"items","operations":[{"op":"rename_row","row":"potion","id":"elixir"}]}]}
        JSON
      status, _, error = run.call(["asset", "apply", "--batch", batch])
      status.should eq(1)
      (error || fail "no error")["path"].as_s.should start_with("items")
      File.read(File.join(root, "assets", "offers.json")).should_not contain("elixir")

      status, _, error = run.call(["asset", "apply", "--batch", batch, "--revision", "2"])
      status.should eq(1)
      (error || fail "no error")["code"].should eq("usage")
    end
  end
end
