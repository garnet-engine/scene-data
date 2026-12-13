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
    items.apply(Garnet::SceneData::DataOperation.add_row("potion", {"price" => JSON::Any.new(25_i64)}))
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

  def self.part(document : String, operation : String) : E::TransactionPart
    E::TransactionPart.new(document, [JSON.parse(operation)])
  end

  # The first item's price, the morning offer's item and the stall's name.
  def self.values(session : E::ProjectSession) : {Int64, String, String?}
    items = session.data("items").document
    {items.values(items.row_ids.first)["price"].as_i64, session.data("offers").document.values("morning")["item"].as_s,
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

  it "undoes and redoes older transactions in order, across documents" do
    TransactionSpec.with_project do |root|
      session = TransactionSpec.session(root)
      begin
        history = session.transactions
        start = TransactionSpec.state(session)
        rename = session.transact("Rename potion", TransactionSpec.rename_parts)
        renamed = TransactionSpec.state(session)
        reprice = session.transact("Reprice", [TransactionSpec.part("items", %({"op":"set","row":"tonic","key":"price","value":30}))])
        repriced = TransactionSpec.values(session)
        restock = session.transact("Restock", [
          TransactionSpec.part("offers", %({"op":"set","row":"morning","key":"item","value":"elixir"})),
          TransactionSpec.part("level", %({"op":"rename","node":"stall","name":"Elixir stall"})),
        ])
        TransactionSpec.values(session).should eq({30_i64, "elixir", "Elixir stall"})

        history.undo.should be(restock)
        TransactionSpec.values(session).should eq(repriced)
        history.current?(reprice).should be_true
        history.undo.should be(reprice)
        TransactionSpec.state(session).should eq(renamed)
        TransactionSpec.values(session)[0].should eq(25)
        history.current?(rename).should be_true
        history.undo.should be(rename)
        TransactionSpec.state(session).should eq(start)
        history.undo.should be_nil

        history.redo.should be(rename)
        history.redo.should be(reprice)
        history.current?(restock).should be_true
        history.redo.should be(restock)
        TransactionSpec.values(session).should eq({30_i64, "elixir", "Elixir stall"})
        history.redo.should be_nil

        # Back and forth in the middle of the stack.
        history.undo.should be(restock)
        history.undo.should be(reprice)
        history.redo.should be(reprice)
        history.undo.should be(reprice)
        history.undo.should be(rename)
        TransactionSpec.state(session).should eq(start)

        # A new transaction drops the undone ones; older ones still undo.
        history.redo.should be(rename)
        session.transact("Sale", [TransactionSpec.part("items", %({"op":"set","row":"tonic","key":"price","value":5}))])
        history.last_redo.should be_nil
        history.undo.try(&.label).should eq("Sale")
        history.undo.should be(rename)
        TransactionSpec.state(session).should eq(start)
        TransactionSpec.values(session)[0].should eq(25)
      ensure
        session.close
      end
    end
  end

  it "refuses older transactions once a document's own history changes under them" do
    TransactionSpec.with_project do |root|
      session = TransactionSpec.session(root)
      begin
        history = session.transactions
        items = session.data("items").document
        rename = session.transact("Rename potion", TransactionSpec.rename_parts)
        # An edit of the items table's own between two transactions.
        items.apply(Garnet::SceneData::DataOperation.set("tonic", "price", JSON::Any.new(40_i64)))
        offer = session.transact("Offer elixir", [TransactionSpec.part("offers", %({"op":"set","row":"morning","key":"item","value":"elixir"}))])
        history.undo.should be(offer)
        history.current?(rename).should be_false
        error = TransactionSpec.error { history.undo }
        {error.code, error.path}.should eq({"revision_conflict", "items"})
        history.last_undo.should be_nil
        TransactionSpec.state(session).should eq({["tonic"], "tonic", "Tonic stall"})
        # The document's own Undo still steps through its history.
        items.undo.should be_true
        TransactionSpec.values(session)[0].should eq(25)
      ensure
        session.close
      end
    end
  end

  it "interleaves with each document's own Undo and Redo" do
    TransactionSpec.with_project do |root|
      session = TransactionSpec.session(root)
      begin
        history = session.transactions
        items = session.data("items").document
        # An edit before any transaction stays below them in the history.
        items.apply(Garnet::SceneData::DataOperation.set("potion", "price", JSON::Any.new(15_i64)))
        rename = session.transact("Rename potion", TransactionSpec.rename_parts)
        reprice = session.transact("Reprice", [TransactionSpec.part("items", %({"op":"set","row":"tonic","key":"price","value":30}))])
        history.undo.should be(reprice)
        history.undo.should be(rename)
        TransactionSpec.values(session)[0].should eq(15)
        items.undo.should be_true # the edit of its own, under the transactions
        TransactionSpec.values(session)[0].should eq(25)

        # Redoing the transaction would now redo that edit instead.
        history.current?(rename).should be_false
        error = TransactionSpec.error { history.redo }
        {error.code, error.path}.should eq({"revision_conflict", "items"})
        error.message.to_s.should contain("redo its part")
        history.last_redo.should be(reprice)
        history.current?(reprice).should be_false
        TransactionSpec.error { history.redo }.path.should eq("items")
        history.last_redo.should be_nil
        TransactionSpec.state(session).should eq({["potion"], "potion", "Potion stall"})

        # The document's own Undo of a transaction's part: the rest of that
        # transaction and every older one stop undoing as a whole.
        first = session.transact("Rename potion", TransactionSpec.rename_parts)
        second = session.transact("Reprice", [TransactionSpec.part("items", %({"op":"set","row":"tonic","key":"price","value":30}))])
        items.undo.should be_true # undoes the reprice's part
        history.current?(second).should be_false
        TransactionSpec.error { history.undo }.path.should eq("items")
        history.current?(first).should be_false
        TransactionSpec.error { history.undo }.path.should eq("items")
        history.last_undo.should be_nil
      ensure
        session.close
      end
    end
  end

  it "undoes and redoes as a whole after an outside edit that was itself undone" do
    TransactionSpec.with_project do |root|
      session = TransactionSpec.session(root)
      begin
        history = session.transactions
        items = session.data("items").document
        start = TransactionSpec.state(session)
        rename = session.transact("Rename potion", TransactionSpec.rename_parts)
        renamed = TransactionSpec.state(session)
        left = items.revision
        # The items table's own edit, then its own Undo: the revision moved
        # on, but the table is back where the session left it.
        items.apply(Garnet::SceneData::DataOperation.set("tonic", "price", JSON::Any.new(40_i64)))
        items.undo.should be_true
        items.revision.should_not eq(left)
        history.current?(rename).should be_true
        history.undo.should be(rename)
        TransactionSpec.state(session).should eq(start)
        TransactionSpec.values(session)[0].should eq(25)
        items.can_redo?.should be_true

        # The same on the way back: the offers table's own Redo and Undo of
        # its part between the session's Undo and Redo.
        offers = session.data("offers").document
        offers.redo.should be_true
        offers.undo.should be_true
        history.redo.should be(rename)
        TransactionSpec.state(session).should eq(renamed)
        history.undo.should be(rename)
        history.redo.should be(rename)
        TransactionSpec.state(session).should eq(renamed)

        # A later transaction keeps the older one undoable too.
        items.apply(Garnet::SceneData::DataOperation.set("tonic", "price", JSON::Any.new(40_i64)))
        items.undo.should be_true
        reprice = session.transact("Reprice", [TransactionSpec.part("items", %({"op":"set","row":"tonic","key":"price","value":30}))])
        history.undo.should be(reprice)
        history.undo.should be(rename)
        TransactionSpec.state(session).should eq(start)
        TransactionSpec.values(session)[0].should eq(25)
      ensure
        session.close
      end
    end
  end

  it "still refuses when an outside edit was reverted by another edit, not undone" do
    TransactionSpec.with_project do |root|
      session = TransactionSpec.session(root)
      begin
        history = session.transactions
        items = session.data("items").document
        session.transact("Rename potion", TransactionSpec.rename_parts)
        renamed = TransactionSpec.values(session)
        # Two edits of the table's own that cancel out: its contents match,
        # but its own Undo would now undo the second edit, not the rename.
        items.apply(Garnet::SceneData::DataOperation.set("tonic", "price", JSON::Any.new(40_i64)))
        items.apply(Garnet::SceneData::DataOperation.set("tonic", "price", JSON::Any.new(25_i64)))
        error = TransactionSpec.error { history.undo }
        {error.code, error.path}.should eq({"revision_conflict", "items"})
        error.message.to_s.should contain("other edits in its own history")
        history.last_undo.should be_nil
        TransactionSpec.state(session).should eq({["tonic"], "tonic", "Tonic stall"})
        TransactionSpec.values(session).should eq(renamed)
        # Every document's own history is as it was.
        items.undo.should be_true
        TransactionSpec.values(session)[0].should eq(40)
        session.data("offers").document.undo.should be_true
        TransactionSpec.values(session)[1].should eq("potion")
      ensure
        session.close
      end
    end
  end

  it "refuses a redo once an outside edit replaced the document's own redo" do
    TransactionSpec.with_project do |root|
      session = TransactionSpec.session(root)
      begin
        history = session.transactions
        items = session.data("items").document
        rename = session.transact("Rename potion", TransactionSpec.rename_parts)
        history.undo.should be(rename)
        # A new edit drops the table's redo of the rename; undoing it leaves
        # the same contents, but the table's Redo now redoes that edit.
        items.apply(Garnet::SceneData::DataOperation.set("potion", "price", JSON::Any.new(40_i64)))
        items.undo.should be_true
        error = TransactionSpec.error { history.redo }
        {error.code, error.path}.should eq({"revision_conflict", "items"})
        history.last_redo.should be_nil
        TransactionSpec.state(session).should eq({["potion"], "potion", "Potion stall"})
        TransactionSpec.values(session)[0].should eq(25)
        items.redo.should be_true
        TransactionSpec.values(session)[0].should eq(40)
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
