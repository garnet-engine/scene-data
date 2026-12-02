require "spec"
require "../src/garnet-scene-data"

private alias SD = Garnet::SceneData

private SOURCE = {
  "version" => 1,
  "root"    => {
    "id"       => "world",
    "children" => [
      {"id" => "camp", "children" => [{"id" => "tent"}]},
      {"id" => "road", "active" => false},
    ],
  },
}.to_json

describe "active nodes" do
  it "builds inactive nodes disabled" do
    instance = SD::Registry.new.build(SOURCE)
    instance["road"][Garnet::Disabled]?.should_not be_nil
    instance["camp"][Garnet::Disabled]?.should be_nil
    error = expect_raises(SD::Error) { SD::Registry.new.build(SOURCE.sub(%("active":false), %("active":"no"))) }
    error.code.should eq("invalid_value")
  end

  it "turns nodes off and on as an undoable edit, live" do
    registry = SD::Registry.new
    document = SD::Document.new(registry, SOURCE)
    Garnet::World.new.adopt(document.preview.root)
    camp = document.preview["camp"]
    document.apply([SD::Operation.set_active("camp", false)])
    document.nodes.find!(&.id.==("camp")).active.should be_false
    document.preview["camp"].should be(camp) # patched in place
    {camp.enabled?, document.preview["tent"].enabled?}.should eq({false, false})
    JSON.parse(document.to_json)["root"]["children"][0]["active"].as_bool.should be_false

    document.undo
    document.nodes.find!(&.id.==("camp")).active.should be_true
    camp.enabled?.should be_true
    document.apply([SD::Operation.set_active("road", true)])
    document.preview["road"].enabled?.should be_true
    JSON.parse(document.to_json)["root"]["children"][1].as_h.has_key?("active").should be_false
  end

  it "is in the operation and document schemas" do
    SD::JSONSchema.operations.to_json.should contain(%("const":"set_active"))
    SD::JSONSchema.document(SD::Registry.new).to_json.should contain(%("active"))
  end
end
