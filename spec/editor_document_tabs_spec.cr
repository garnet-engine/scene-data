require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-ui/testing"
require "../src/garnet-scene-data/editor/document_tabs"

# Open documents as another mode would keep them.
private class OpenFiles < Garnet::Editor::DocumentTabSource
  getter revision : UInt64 = 1_u64
  getter ids = %w[a b c]
  getter dirty = Set(String).new
  getter active = "a"

  def tabs : Array(Garnet::Editor::DocumentTab)
    @ids.map { |id| Garnet::Editor::DocumentTab.new(id, "File #{id}", @dirty.includes?(id), id == @active) }
  end

  def activate(id : String) : Nil
    @active = id
    @revision += 1
  end

  def close(id : String) : Nil
    @ids.delete(id)
    @active = @ids.first if @active == id
    @revision += 1
  end

  def touch(id : String) : Nil
    @dirty << id
    @revision += 1
  end
end

describe Garnet::Editor::DocumentTabs do
  it "keeps one tab per document, marks unsaved ones, and activates and closes them" do
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    font = Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
    source = OpenFiles.new
    tabs = Garnet::Editor::DocumentTabs.new(source, font)
    root = Garnet::UI::Widgets.panel(Garnet::UI::Style.new(layout: Garnet::Layout::Style.new(grow: 1_f32)))
    root << tabs.entity
    driver = Garnet::UI::TestDriver.new(root, 400_f32, 60_f32)
    frame = driver.refresh
    %w[a b c].each { |id| frame.find(test_id: "document-tab:#{id}").size.should eq(1) }
    tab_b = frame.find(test_id: "document-tab:b").first

    driver.click(test_id: "document-tab:b")
    source.active.should eq("b")
    source.touch("b")
    frame = driver.refresh
    frame.find(test_id: "document-tab:b").first[Garnet::UI::Semantics].label.should eq("File b (unsaved)")
    # The same entity carries the tab through the change.
    frame.find(test_id: "document-tab:b").first.should eq(tab_b)

    driver.click(test_id: "close-tab:a")
    source.ids.should eq(%w[b c])
    frame = driver.refresh
    frame.find(test_id: "document-tab:a").should be_empty
    driver.click(test_id: "close-tab:c")
    # The last tab has no close button.
    driver.refresh.find(test_id: "close-tab:b").should be_empty
  ensure
    driver.try &.close
  end
end
