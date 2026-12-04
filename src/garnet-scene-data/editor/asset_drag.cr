require "garnet-ui"
require "garnet-content"

module Garnet::Editor
  # Assets dragged between panels (see `UI::Draggable`): one router routes
  # the whole editor window, so a drag starts in one panel (the Assets
  # grid, a folder) and drops on any other that accepts it (the Scenes
  # viewport and hierarchy, a reference field, a folder). Hovering a mode's
  # tab in the top bar during a drag switches to that mode, so a drag can
  # cross modes.
  #
  # ```
  # tile << UI::Draggable.new(-> { AssetDrag.payload(database, selection).as(UI::DragPayload?) })
  # field << UI::Droppable.new([AssetDrag::ASSETS], AssetDrag.accepts(-> { session.database }, ["material"], single: true))
  # ```
  module AssetDrag
    # The payload kind of dragged assets; the items are GUIDs.
    ASSETS = "assets"
    # The payload kind of a dragged asset folder; the item is its asset path.
    FOLDER = "asset_folder"

    # A payload dragging the assets with *guids* from *database*, labelled
    # with the file name of one or the count of several.
    def self.payload(database : Content::AssetDatabase, guids : Array(String)) : UI::DragPayload
      label = if guids.size == 1
                database.entry?(guids.first).try { |entry| File.basename(entry.path) } || "1 asset"
              else
                "#{guids.size} assets"
              end
      UI::DragPayload.new(ASSETS, guids, label)
    end

    # The assets *payload* drags, when it drags assets that all exist.
    def self.entries(database : Content::AssetDatabase?, payload : UI::DragPayload) : Array(Content::AssetDatabase::Entry)
      return [] of Content::AssetDatabase::Entry unless database && payload.kind == ASSETS
      found = payload.items.compact_map { |guid| database.entry?(guid) }
      found.size == payload.items.size ? found : [] of Content::AssetDatabase::Entry
    end

    # A `UI::Droppable` refinement accepting dragged assets whose kinds are
    # all among *kinds* (any kind when nil), and with *single* only one.
    def self.accepts(database : Proc(Content::AssetDatabase?), kinds : Enumerable(String)? = nil, *,
                     single : Bool = false) : Proc(UI::DragPayload, Bool)
      allowed = kinds.try(&.to_set)
      ->(payload : UI::DragPayload) { accepted?(entries(database.call, payload), allowed, single) }
    end

    private def self.accepted?(found : Array(Content::AssetDatabase::Entry), allowed : Set(String)?, single : Bool) : Bool
      return false if found.empty? || (single && found.size > 1)
      allowed.nil? || found.all? { |entry| allowed.includes?(entry.kind) }
    end
  end
end
