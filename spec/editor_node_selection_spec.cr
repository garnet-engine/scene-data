require "spec"
require "../src/garnet-scene-data/editor/workspace"

describe Garnet::Editor::NodeSelection do
  it "bumps its revision only when the ids or the current node change" do
    selection = Garnet::Editor::NodeSelection.new
    selection.revision.should eq(0)
    selection.current.should be_nil

    selection.ids = ["lamp", "crate"]
    selection.current = "crate"
    selection.revision.should eq(2)

    selection.ids = ["lamp", "crate"]
    selection.current = "crate"
    selection.revision.should eq(2)

    ids = ["rotor"]
    selection.ids = ids
    ids << "lamp"
    selection.ids.should eq(["rotor"])
    selection.current = nil
    selection.revision.should eq(4)
  end
end
