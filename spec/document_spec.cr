require "./registry_spec"

describe Garnet::SceneData::Document do
  it "publishes property and hierarchy edits through registered component factories" do
    registry = SceneDataSpec.registry
    document = Garnet::SceneData::Document.new(registry, SceneDataSpec::DOCUMENT)
    original = document.preview
    document.edit do |draft|
      draft.append("root", "extra", factory: "platform")
      draft.reparent("child", "extra")
      draft.set("child", "position", "x", JSON::Any.new(33.0))
    end
    world = Garnet::World.new
    world.adopt(document.preview.root)
    document.preview["child"].parent.should eq(document.preview["extra"])
    document.preview["child"][SceneDataSpec::Position].x.should eq(33.0)
    original["child"][SceneDataSpec::Position].x.should eq(12.0)
    document.nodes.map(&.id).should eq(["root", "extra", "child"])
  end

  it "keeps the document and preview when edits fail validation" do
    document = Garnet::SceneData::Document.new(SceneDataSpec.registry, SceneDataSpec::DOCUMENT)
    source = document.to_json
    original = document.preview
    expect_raises(Garnet::SceneData::Error, "Unknown entity ID") do
      document.edit { |draft| draft.remove("child") }
    end
    document.to_json.should eq(source)
    document.preview.should be(original)
    expect_raises(Garnet::SceneData::Error, "descendant") do
      document.edit { |draft| draft.reparent("root", "child") }
    end
  end
end
