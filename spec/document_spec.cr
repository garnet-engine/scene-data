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

  it "groups a gesture's live edits into one undo entry" do
    document = Garnet::SceneData::Document.new(SceneDataSpec.registry, SceneDataSpec::DOCUMENT)
    document.edit(record_undo: true) { |draft| draft.set("child", "position", "x", JSON::Any.new(1.0)) }
    gesture = document.begin_gesture
    document.gesture?.should be_true
    gesture.edit { |draft| draft.set("child", "position", "x", JSON::Any.new(5.0)) }
    document.preview["child"][SceneDataSpec::Position].x.should eq(5.0)
    gesture.edit { |draft| draft.set("child", "position", "x", JSON::Any.new(9.0)) }
    gesture.commit.should be_true
    document.gesture?.should be_false
    document.property?("child", "position", "x").should eq(JSON::Any.new(9.0))
    document.undo.should be_true
    document.property?("child", "position", "x").should eq(JSON::Any.new(1.0))
    document.undo.should be_true
    document.property?("child", "position", "x").should eq(JSON::Any.new(12.0))
    document.redo.should be_true
    document.redo.should be_true
    document.property?("child", "position", "x").should eq(JSON::Any.new(9.0))
  end

  it "reverts a cancelled gesture and keeps the history" do
    document = Garnet::SceneData::Document.new(SceneDataSpec.registry, SceneDataSpec::DOCUMENT)
    document.edit(record_undo: true) { |draft| draft.set("child", "position", "x", JSON::Any.new(1.0)) }
    gesture = document.begin_gesture
    gesture.edit { |draft| draft.set("child", "position", "x", JSON::Any.new(5.0)) }
    gesture.edit { |draft| draft.set("child", "position", "x", JSON::Any.new(7.0)) }
    gesture.cancel
    document.property?("child", "position", "x").should eq(JSON::Any.new(1.0))
    document.preview["child"][SceneDataSpec::Position].x.should eq(1.0)
    document.can_redo?.should be_false
    document.undo.should be_true
    document.property?("child", "position", "x").should eq(JSON::Any.new(12.0))
    document.begin_gesture.commit.should be_false
    document.can_undo?.should be_false
  end

  it "blocks other edits, undo and a second gesture while a gesture is open" do
    document = Garnet::SceneData::Document.new(SceneDataSpec.registry, SceneDataSpec::DOCUMENT)
    gesture = document.begin_gesture
    expect_raises(Garnet::SceneData::Error, /gesture is open/) do
      document.edit(record_undo: true) { |draft| draft.set("child", "position", "x", JSON::Any.new(1.0)) }
    end
    expect_raises(Garnet::SceneData::Error, /gesture is open/) { document.undo }
    expect_raises(Garnet::SceneData::Error, /already open/) { document.begin_gesture }
    gesture.cancel
    expect_raises(Garnet::SceneData::Error, /no longer open/) do
      gesture.edit { |draft| draft.set("child", "position", "x", JSON::Any.new(1.0)) }
    end
    document.edit(record_undo: true) { |draft| draft.set("child", "position", "x", JSON::Any.new(3.0)) }
    document.property?("child", "position", "x").should eq(JSON::Any.new(3.0))
  end
end
