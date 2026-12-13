require "garnet-ui"

module Garnet::Editor
  # One open document in a `DocumentTabs` strip.
  record DocumentTab, id : String, title : String, dirty : Bool = false, active : Bool = false

  # What a `DocumentTabs` strip shows and does: the open documents and
  # what activating or closing one means. The strip pulls `#tabs` again
  # only when `#revision` changes.
  abstract class DocumentTabSource
    abstract def revision : UInt64
    abstract def tabs : Array(DocumentTab)
    abstract def activate(id : String) : Nil
    abstract def close(id : String) : Nil

    # Whether tab *id* shows a close button.
    def closable?(id : String) : Bool
      tabs.size > 1
    end
  end

  # A strip of tabs for the open documents of an editor mode, such as the
  # Scenes mode's open scenes: one tab per document, the active one marked
  # and a `•` on each with unsaved changes. Clicking a tab activates its
  # document and its × closes it.
  #
  # Tabs are retained entities kept by `ListOf`, keyed by document ID, so
  # a document's tab survives edits, saves and reordering.
  class DocumentTabs
    private alias U = Garnet::UI

    getter entity : Entity = Entity.new
    getter source : DocumentTabSource

    def initialize(@source : DocumentTabSource, @font : Garnet::Text::FontFamily, @theme : U::Theme = U::Theme.dark, *,
                   label : String = "Open documents")
      source = @source
      tabs = self
      @entity = U.build(@font, text_size: 12) do |gui|
        gui.list_of(-> { source.tabs }, U::Semantics.new(:toolbar, label),
          key: ->(tab : DocumentTab) { tab.id }, revision: -> { source.revision },
          direction: :row, gap: 2, shrink: 0, padding: 2) do |item, inner, _scope|
          tabs.tab(inner, item)
        end
      end
    end

    # :nodoc:
    def tab(gui : U::Builder, item : U::ListItem(DocumentTab)) : Entity
      id = item.value.id
      source = @source
      gui.row(align: :center, gap: 2, padding: 2, shrink: 0) do
        title = gui.button(item.value.title, U::CursorHint.new(:hand), padding: 4) do |event|
          event.defer { source.activate(id) }
        end
        close = gui.button("×", U::CursorHint.new(:hand), width: 18, padding: 0) do |event|
          event.defer { source.close(id) }
        end
        close << U::Bind.apply(-> { {item.value, source.closable?(id)} }, -> { item.revision &+ source.revision }) do |entity, (tab, closable)|
          show(title, entity, tab, closable)
        end
      end
    end

    private def show(title : Entity, close : Entity, tab : DocumentTab, closable : Bool) : Nil
      if row = title.parent
        row << U::BoxStyle.new(fill: tab.active ? :accent : nil, corners: {3_f32, 3_f32, 0_f32, 0_f32},
          bottom: tab.active ? U::Border.new(2_f32, :primary) : nil)
      end
      text = tab.dirty ? "#{tab.title} •" : tab.title
      color = @theme.color(tab.active ? :foreground : :muted)
      title << U::Caption.new(U::Label.new(text, @font, 12_f32, color))
      title << U::Semantics.new(:tab, tab.dirty ? "#{tab.title} (unsaved)" : tab.title, test_id: "document-tab:#{tab.id}")
      close << close[U::Style].with_display(closable)
      close << U::Semantics.new(:button, "Close #{tab.title}", test_id: "close-tab:#{tab.id}")
    end
  end
end
