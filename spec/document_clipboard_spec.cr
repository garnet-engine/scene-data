require "./registry_spec"

private CLIPBOARD_DOCUMENT = <<-JSON
  {"version":1,"root":{"id":"root","children":[
    {"id":"rig","components":[{"type":"target","version":1,"values":{"to":"arm"}}],
     "children":[{"id":"arm","components":[{"type":"position","version":1,"values":{"offset":3}}]}]},
    {"id":"spare","components":[{"type":"position","version":1,"values":{"offset":8}}]}
  ]}}
  JSON

describe "copying and pasting document nodes" do
  it "pastes copied subtrees with fresh IDs and internal references, as one undo" do
    document = Garnet::SceneData::Document.new(SceneDataSpec.registry, CLIPBOARD_DOCUMENT)
    # `arm` is inside `rig`, so it is copied with it and not again.
    clipboard = document.copy_nodes(["arm", "rig", "spare"])
    clipboard["nodes"].as_a.map(&.["id"].as_s).should eq(["rig", "spare"])

    pasted = document.paste("root", clipboard)
    pasted.should eq(["rig-2", "spare-2"])
    document.nodes.map(&.id).should eq(["root", "rig", "arm", "spare", "rig-2", "arm-2", "spare-2"])
    document.property?("rig-2", "target", "to").should eq(JSON::Any.new("arm-2"))
    document.property?("rig", "target", "to").should eq(JSON::Any.new("arm"))
    document.preview["rig-2"][SceneDataSpec::Target].entity.should eq(document.preview["arm-2"])

    document.paste("spare", clipboard).should eq(["rig-3", "spare-3"])
    document.nodes.find!(&.id.==("rig-3")).parent.should eq("spare")
    document.undo.should be_true
    document.nodes.map(&.id).includes?("rig-3").should be_false
    document.undo.should be_true
    document.nodes.map(&.id).should eq(["root", "rig", "arm", "spare"])
  end

  it "pastes at an index and round-trips the clipboard through JSON" do
    document = Garnet::SceneData::Document.new(SceneDataSpec.registry, CLIPBOARD_DOCUMENT)
    clipboard = JSON.parse(document.copy_nodes(["spare"]).to_json)
    document.paste("root", clipboard, 0).should eq(["spare-2"])
    document.nodes.map(&.id).should eq(["root", "spare-2", "rig", "arm", "spare"])
    operations = document.paste_operations("root", clipboard)
    operations.map(&.op).should eq([Garnet::SceneData::Operation::Kind::InsertNode])
    operations.first.value.try(&.["id"]).should eq(JSON::Any.new("spare-3"))
  end

  it "refuses the root, unknown nodes and malformed clipboards" do
    document = Garnet::SceneData::Document.new(SceneDataSpec.registry, CLIPBOARD_DOCUMENT)
    expect_raises(Garnet::SceneData::Error, "document root") { document.copy_nodes(["root"]) }
    expect_raises(Garnet::SceneData::Error, "Unknown entity ID") { document.copy_nodes(["ghost"]) }
    expect_raises(Garnet::SceneData::Error, "nodes list") { document.paste("root", JSON.parse(%({"version":1}))) }
    revision = document.revision
    expect_raises(Garnet::SceneData::Error) { document.paste("ghost", document.copy_nodes(["spare"])) }
    document.revision.should eq(revision)
  end
end
