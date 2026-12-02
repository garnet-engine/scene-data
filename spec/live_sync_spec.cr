require "spec"
require "../src/garnet-scene-data"

module LiveSyncSpec
  alias SD = Garnet::SceneData

  @[SD::Component(id: "sync.motor")]
  struct Motor < Garnet::Component
    include SD::Authored

    @[SD::Property]
    getter speed : Float64 = 1.0

    @[SD::Property]
    getter gear : Int32 = 1

    # Runtime-owned: never authored.
    getter velocity : Float64 = 0.0

    def initialize(@speed = 1.0, @gear = 1, @velocity = 0.0)
    end
  end

  @[SD::Component(id: "sync.sign", live: false)]
  struct Sign < Garnet::Component
    include SD::Authored

    @[SD::Property]
    getter text : String = ""

    def initialize(@text = "")
    end
  end

  SOURCE = <<-JSON
    {"version": 1, "root": {"id": "root", "children": [
      {"id": "cart", "components": [{"type": "sync.motor", "version": 1, "values": {"speed": 2}}]},
      {"id": "sign", "components": [{"type": "sync.sign", "version": 1, "values": {"text": "Open"}}]}
    ]}}
    JSON

  def self.running : {SD::Registry, SD::Document, SD::Instance}
    registry = SD::Registry.new
    registry.register(Motor, Sign)
    document = SD::Document.new(registry, SOURCE)
    game = registry.build(document.to_json)
    Garnet::World.new.adopt(game.root)
    {registry, document, game}
  end
end

describe "Registry#sync_live" do
  it "writes only the authored fields that changed, keeping values game code set" do
    registry, document, game = LiveSyncSpec.running
    cart = game["cart"]
    cart << LiveSyncSpec::Motor.new(2.0, gear: 5, velocity: 9.0) # game code shifted gear and moved
    document.apply(Garnet::SceneData::Operation.set("cart", "sync.motor", "speed", JSON::Any.new(3)))
    registry.sync_live(game, document).should be_true
    game["cart"].same?(cart).should be_true
    motor = cart[LiveSyncSpec::Motor]
    motor.speed.should eq(3.0)
    motor.gear.should eq(5)
    motor.velocity.should eq(9.0)
    registry.sync_live(game, document).should be_true
    cart[LiveSyncSpec::Motor].gear.should eq(5)
  end

  it "patches added and removed nodes and rebuilds components that can't update live" do
    registry, document, game = LiveSyncSpec.running
    cart = game["cart"]
    cart << LiveSyncSpec::Motor.new(2.0, gear: 4)
    document.apply([
      Garnet::SceneData::Operation.add_node("root", "lamp"),
      Garnet::SceneData::Operation.add_component("lamp", "sync.motor", {"speed" => JSON::Any.new(7)}),
      Garnet::SceneData::Operation.set("sign", "sync.sign", "text", JSON::Any.new("Closed")),
    ])
    registry.sync_live(game, document).should be_true
    game["lamp"][LiveSyncSpec::Motor].speed.should eq(7.0)
    game["sign"][LiveSyncSpec::Sign].text.should eq("Closed")
    game["cart"].same?(cart).should be_true
    cart[LiveSyncSpec::Motor].gear.should eq(4)

    document.apply(Garnet::SceneData::Operation.remove_node("lamp"))
    registry.sync_live(game, document).should be_true
    game["lamp"]?.should be_nil
  end

  it "reports an edit that needs a rebuild, leaving the running scene alone" do
    registry, document, game = LiveSyncSpec.running
    replaced = JSON.parse(%({"version": 1, "root": {"id": "other"}}))
    document.apply(Garnet::SceneData::Operation.replace_document(replaced))
    registry.sync_live(game, document).should be_false
    game["cart"].dead?.should be_false
  end

  it "saves a running scene's live values and restores them into a rebuilt one" do
    registry, _document, game = LiveSyncSpec.running
    game["cart"] << LiveSyncSpec::Motor.new(2.0, gear: 5, velocity: 9.0)
    saved = registry.preview_snapshot(game)
    saved["live"]["cart"]["sync.motor"]["gear"].should eq(5)
    saved["live"]["sign"]?.should be_nil # live: false components can't be restored, so aren't saved

    rebuilt = registry.build(LiveSyncSpec::SOURCE)
    Garnet::World.new.adopt(rebuilt.root)
    registry.restore_preview(rebuilt, saved).should be_empty
    rebuilt["cart"][LiveSyncSpec::Motor].gear.should eq(5)
    rebuilt["cart"][LiveSyncSpec::Motor].speed.should eq(2.0)

    gone = JSON.parse(%({"version": 1, "state": {"version": 1, "nodes": {}}, "live": {"lamp": {"sync.motor": {"speed": 1}}}}))
    registry.restore_preview(rebuilt, gone).should eq(["lamp.sync.motor"])
  end
end
