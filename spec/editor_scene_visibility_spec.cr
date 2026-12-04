require "spec"
require "../src/garnet-scene-data/editor/scene_visibility"
require "./registry_spec"

private VISIBILITY_DOCUMENT = <<-JSON
  {"version":1,"root":{"id":"root","children":[
    {"id":"rig","children":[{"id":"arm"}]},
    {"id":"spare"}
  ]}}
  JSON

describe Garnet::Editor::SceneVisibility do
  it "hides and locks subtrees, toggles groups and counts revisions" do
    document = Garnet::SceneData::Document.new(SceneDataSpec.registry, VISIBILITY_DOCUMENT)
    visibility = Garnet::Editor::SceneVisibility.new
    revision = visibility.revision
    visibility.hide(["rig"])
    visibility.revision.should_not eq(revision)
    visibility.hidden_in(document).should eq(Set{"rig", "arm"})
    visibility.hidden?("arm").should be_false

    visibility.toggle_locked(["rig", "spare"])
    visibility.locked_in(document).should eq(Set{"rig", "arm", "spare"})
    # All of them are locked, so the toggle unlocks them all.
    visibility.toggle_locked(["rig", "spare"])
    visibility.locked_in(document).should be_empty

    revision = visibility.revision
    visibility.hide(["rig"])
    visibility.revision.should eq(revision)
  end

  it "round-trips through JSON and forgets nodes the document dropped" do
    document = Garnet::SceneData::Document.new(SceneDataSpec.registry, VISIBILITY_DOCUMENT)
    visibility = Garnet::Editor::SceneVisibility.new
    visibility.hide(["spare", "gone"])
    visibility.lock(["arm"])
    restored = Garnet::Editor::SceneVisibility.from(JSON.parse(visibility.to_json))
    restored.hidden.should eq(Set{"spare", "gone"})
    restored.locked.should eq(Set{"arm"})
    restored.prune(document)
    restored.hidden.should eq(Set{"spare"})
    Garnet::Editor::SceneVisibility.from(nil).empty?.should be_true
    restored.clear
    restored.empty?.should be_true
  end
end
