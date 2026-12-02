module Garnet::SceneData
  class Registry
    # Brings a running *instance*, built from an earlier version of
    # *document* (such as the scene running in the editor's Preview), up to
    # date with the document without rebuilding it.
    #
    # Only fields whose authored value changed since the instance last
    # synced are written, through each component's live update, onto the
    # values the running component holds now, so values game code changed
    # and runtime state survive. Structural changes (added, removed or moved
    # nodes and components) and changes to components that can't update
    # live are patched in place like a structural live edit (see
    # `Document`). Returns `false`, leaving the structure as it was, when
    # the change needs a rebuild: the root itself changed, or the World isn't
    # at a mutation boundary.
    def sync_live(instance : Instance, document : Document) : Bool
      authored = document.preview
      rebuild = authored.shape != instance.shape || authored.values.keys.to_set != instance.values.keys.to_set
      authored.values.each do |key, values|
        previous = instance.values[key]? || next
        next if previous == values
        if live_editable?(key[1]) && (entity = instance[key[0]]?) && !entity.dead?
          current = live_values(entity, key[1]) || previous.dup
          values.each { |field, value| current[field] = value unless previous[field]? == value }
          write_live(instance, key[0], key[1], current)
          instance.values[key] = values.dup
        else
          rebuild = true
        end
      end
      return true unless rebuild
      patch(instance, document.tree)
    end
  end
end
