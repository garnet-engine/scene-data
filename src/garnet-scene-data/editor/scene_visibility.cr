require "json"
require "set"
require "../document"

module Garnet::Editor
  # What the editor hides and locks in one scene document. It is editor
  # state, not part of the document: hiding a node only keeps the scene
  # view from drawing it, and locking it only keeps the scene view from
  # picking or dragging it. Neither changes the game, Preview or saved
  # scene, and neither is undoable. A node is hidden (or locked) when it
  # or one of its ancestors is.
  #
  # `#revision` increments with every change, so views pull the sets only
  # when it moves.
  class SceneVisibility
    getter revision = 0_u64
    @hidden = Set(String).new
    @locked = Set(String).new
    @effective : Tuple(UInt64, UInt64, Set(String), Set(String))? = nil
    @effective_document : SceneData::Document? = nil

    # The nodes hidden themselves (not through an ancestor).
    def hidden : Set(String)
      @hidden.dup
    end

    # The nodes locked themselves (not through an ancestor).
    def locked : Set(String)
      @locked.dup
    end

    def hidden?(id : String) : Bool
      @hidden.includes?(id)
    end

    def locked?(id : String) : Bool
      @locked.includes?(id)
    end

    def empty? : Bool
      @hidden.empty? && @locked.empty?
    end

    # Hides *ids*, or shows them when *hidden* is false.
    def hide(ids : Enumerable(String), hidden = true) : Nil
      change(@hidden, ids, hidden)
    end

    # Locks *ids*, or unlocks them when *locked* is false.
    def lock(ids : Enumerable(String), locked = true) : Nil
      change(@locked, ids, locked)
    end

    # Hides *ids*, or shows them all when every one is hidden already.
    def toggle_hidden(ids : Enumerable(String)) : Nil
      list = ids.to_a
      hide(list, !list.all? { |id| @hidden.includes?(id) })
    end

    # Locks *ids*, or unlocks them all when every one is locked already.
    def toggle_locked(ids : Enumerable(String)) : Nil
      list = ids.to_a
      lock(list, !list.all? { |id| @locked.includes?(id) })
    end

    # Shows and unlocks everything.
    def clear : Nil
      return if empty?
      @hidden.clear
      @locked.clear
      @revision &+= 1
    end

    # Every node of *document* that is hidden, itself or through an
    # ancestor. Cached by document and visibility revision.
    def hidden_in(document : SceneData::Document) : Set(String)
      effective(document)[2]
    end

    # Every node of *document* that is locked, itself or through an ancestor.
    def locked_in(document : SceneData::Document) : Set(String)
      effective(document)[3]
    end

    # Forgets nodes *document* no longer has, so a later node reusing an
    # ID starts visible.
    def prune(document : SceneData::Document) : Nil
      ids = document.nodes.map(&.id).to_set
      before = @hidden.size + @locked.size
      @hidden.select!(&.in?(ids))
      @locked.select!(&.in?(ids))
      @revision &+= 1 if @hidden.size + @locked.size != before
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field("hidden", @hidden.to_a.sort!)
        json.field("locked", @locked.to_a.sort!)
      end
    end

    # Reads the sets `#to_json` wrote; anything else reads as empty.
    def self.from(value : JSON::Any?) : self
      visibility = new
      value.try(&.["hidden"]?).try(&.as_a?).try &.each { |id| id.as_s?.try { |text| visibility.@hidden << text } }
      value.try(&.["locked"]?).try(&.as_a?).try &.each { |id| id.as_s?.try { |text| visibility.@locked << text } }
      visibility
    end

    private def change(set : Set(String), ids : Enumerable(String), add : Bool) : Nil
      changed = false
      ids.each { |id| changed = true if add ? set.add?(id) : set.delete(id) }
      @revision &+= 1 if changed
    end

    private def effective(document : SceneData::Document) : Tuple(UInt64, UInt64, Set(String), Set(String))
      if (cached = @effective) && @effective_document.same?(document) && cached[0] == document.revision &&
         cached[1] == @revision
        return cached
      end
      @effective_document = document
      hidden = Set(String).new
      locked = Set(String).new
      unless empty?
        document.nodes.each do |node|
          parent = node.parent
          hidden << node.id if @hidden.includes?(node.id) || (parent && hidden.includes?(parent))
          locked << node.id if @locked.includes?(node.id) || (parent && locked.includes?(parent))
        end
      end
      @effective = {document.revision, @revision, hidden, locked}
    end
  end
end
