require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-ui/testing"
require "../src/garnet-scene-data/editor/reference_picker"

describe Garnet::Editor::ReferencePicker do
  it "narrows choices to every typed word and reports the one chosen" do
    choices = [
      Garnet::Editor::ReferenceChoice.new("crate", "Supply crate", "prop"),
      Garnet::Editor::ReferenceChoice.new("crate-2", "Spare crate", "prop"),
      Garnet::Editor::ReferenceChoice.new("floor", "Floor", "ground"),
    ]
    Garnet::Editor::ReferencePicker.matches(choices, "crate", 10).map(&.id).should eq(%w[crate crate-2])
    Garnet::Editor::ReferencePicker.matches(choices, "SPARE crate", 10).map(&.id).should eq(%w[crate-2])
    Garnet::Editor::ReferencePicker.matches(choices, "ground", 10).map(&.id).should eq(%w[floor])
    Garnet::Editor::ReferencePicker.matches(choices, "", 2).size.should eq(2)

    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
    chosen = [] of String?
    current = "floor"
    picker = Garnet::Editor::ReferencePicker.new(-> { choices }, -> { current.as(String?) }, font, test_id: "pick", none: true) do |id|
      chosen << id
    end
    root = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(layout: Garnet::Layout::Style.new(grow: 1_f32)))
    root << picker.entity
    driver = Garnet::UI::TestDriver.new(root, 300_f32, 300_f32)
    frame = driver.refresh
    frame.find(test_id: "pick:crate").size.should eq(1)
    picker.query.buffer.replace_all("spare")
    frame = driver.refresh
    frame.find(test_id: "pick:crate").should be_empty
    frame.find(test_id: "pick:crate-2").first[Garnet::UI::Semantics].label.should eq("Spare crate  ·  prop")
    driver.click(test_id: "pick:crate-2")
    driver.click(test_id: "pick:none")
    chosen.should eq(["crate-2", nil])
  ensure
    driver.try &.close
  end
end
