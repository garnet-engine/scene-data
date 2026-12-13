require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-ui/testing"
require "../src/garnet-scene-data/editor/hierarchy_tree"

# A plain list source, as another mode would write one.
private class ListSource < Garnet::Editor::TreeSource
  getter revision : UInt64 = 1_u64
  getter selection_revision : UInt64 = 1_u64
  getter names : Array(String)
  getter selected = [] of String
  getter events = [] of String

  def initialize(count : Int32)
    @names = (0...count).map { |index| "item #{index}" }
  end

  def rows : Array(Garnet::Editor::TreeRow)
    @names.map_with_index do |name, index|
      Garnet::Editor::TreeRow.new("k#{index}", name, "row:#{index}", depth: index % 3, expandable: index % 3 == 0,
        expanded: true, hidden: false, locked: index == 1, renamable: true)
    end
  end

  def selected?(row : Garnet::Editor::TreeRow) : Bool
    @selected.includes?(row.key)
  end

  def activate(row : Garnet::Editor::TreeRow, range : Bool, toggle : Bool) : Nil
    @selected = [row.key]
    @selection_revision += 1
  end

  def toggle_hidden(row : Garnet::Editor::TreeRow) : Nil
    @events << "hide #{row.key}"
  end

  def rename(row : Garnet::Editor::TreeRow, name : String) : Nil
    @names[row.key.lchop("k").to_i] = name
    @revision += 1
  end

  def drop_kinds : Array(String)
    ["things"]
  end

  def accepts_drop?(row : Garnet::Editor::TreeRow, payload : Garnet::UI::DragPayload) : Bool
    row.key != "k1"
  end

  def drop_payload(row : Garnet::Editor::TreeRow, payload : Garnet::UI::DragPayload) : Nil
    @events << "drop #{payload.items.join(",")} on #{row.key}"
  end
end

private def drag_between(driver : Garnet::UI::TestDriver, from : String, to : String) : Nil
  frame = driver.refresh
  start = (frame.accessibility.find(&.test_id.==(from)) || raise "No #{from}").bounds
  finish = (frame.accessibility.find(&.test_id.==(to)) || raise "No #{to}").bounds
  x, y = start.x + start.width / 2, start.y + start.height / 2
  tx, ty = finish.x + finish.width / 2, finish.y + finish.height / 2
  driver.router.move(x, y)
  driver.router.down
  1.upto(8) { |step| driver.router.move(x + (tx - x) * step / 8, y + (ty - y) * step / 8) }
  driver.router.up
  driver.refresh
end

describe Garnet::Editor::HierarchyTree do
  it "shows any source's rows virtually, selects, toggles and renames in place" do
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
    source = ListSource.new(500)
    tree = Garnet::Editor::HierarchyTree.new(source, font, Garnet::UI::Theme.dark)
    root = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(layout: Garnet::Layout::Style.new(grow: 1_f32)))
    root << tree.entity
    driver = Garnet::UI::TestDriver.new(root, 300_f32, 200_f32)
    driver.refresh
    frame = driver.refresh
    frame.find(test_id: "row:0").size.should eq(1)
    frame.find(test_id: "row:400").should be_empty
    frame.find(test_id: "disclosure:k0").size.should eq(1)
    frame.find(test_id: "disclosure:k1").should be_empty
    frame.find(test_id: "lock:k1").first[Garnet::UI::Semantics].label.should eq("Unlock item 1")

    driver.click(test_id: "row:2")
    source.selected.should eq(["k2"])
    driver.click(test_id: "hide:k2")
    source.events.should eq(["hide k2"])

    tree.begin_rename("k2").should be_true
    frame = driver.refresh
    field = frame.find(test_id: "rename:k2").first
    driver.refresh
    field[Garnet::UI::Interactive].state.focused?.should be_true
    field[Garnet::UI::Editable].field.buffer.replace_all("renamed")
    driver.router.activate(field).should be_true
    driver.refresh.find(test_id: "row:2").first[Garnet::UI::Semantics].label.should eq("renamed")
    tree.renaming.should be_nil

    tree.begin_rename("k450").should be_true
    driver.refresh.find(test_id: "rename:k450").size.should eq(1)
  ensure
    driver.try &.close
  end
end

describe Garnet::Editor::TreeSource do
  it "lets rows take drags from other panels that the source accepts" do
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
    source = ListSource.new(5)
    tree = Garnet::Editor::HierarchyTree.new(source, font, Garnet::UI::Theme.dark)
    root = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(layout: Garnet::Layout::Style.new(grow: 1_f32)))
    tile = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(layout: Garnet::Layout::Style.new(height: Garnet::Layout::Length.points(30_f32))))
    tile << Garnet::UI::Interactive.new
    tile << Garnet::UI::Semantics.new(:button, "Thing", test_id: "thing")
    tile << Garnet::UI::Draggable.new(-> { Garnet::UI::DragPayload.new("things", ["a", "b"], "2 things").as(Garnet::UI::DragPayload?) })
    root << tile
    root << tree.entity
    driver = Garnet::UI::TestDriver.new(root, 300_f32, 200_f32)
    driver.refresh

    drag_between(driver, "thing", "row:2")
    source.events.should eq(["drop a,b on k2"])
    # A row the source refuses takes nothing.
    drag_between(driver, "thing", "row:1")
    source.events.should eq(["drop a,b on k2"])
  ensure
    driver.try &.close
  end
end
