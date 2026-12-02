module Garnet::SceneData
  # Describes a node in the resolved scene tree for navigation and inspection.
  record DocumentNode, id : String, depth : Int32, parent : String?, name : String? = nil, active : Bool = true

  # Owns authored scene data, its validated preview, and an edit history.
  #
  # Every edit is a list of `Operation`s applied to a cached document tree.
  # The document then validates the whole candidate and publishes it to
  # `#preview`. For a preview attached to a World, structural and value
  # changes patch the live entities (see `Registry`); a detached preview is
  # rebuilt for structural changes. On failure the tree, preview and history
  # are left unchanged. Undo history stores inverse operations.
  #
  # Keep a fresh `#revision` with pending editor controls.
  class Document
    # Returns the current resolved instance. Structural edits on a detached preview replace it.
    getter preview : Instance
    # Returns the revision token advanced on each successful publication.
    getter revision = 0_u64
    @undo = [] of Array(Operation)
    @redo = [] of Array(Operation)
    @editing = false
    @gesture : EditGesture?
    @in_gesture = false
    @source : String?
    @draft : Draft

    # Validates the authored JSON *source* with *registry* and builds the initial preview.
    def initialize(@registry : Registry, source : String)
      tree = begin
        JSON.parse(source)
      rescue ex : JSON::ParseException
        raise Error.new("Invalid scene JSON: #{ex.message}", code: "invalid_json")
      end
      @preview = @registry.build(tree)
      @draft = Draft.new(@registry, tree)
      @source = source
    end

    # Returns the registry that validates this document.
    def registry : Registry
      @registry
    end

    # Yields the document's `Draft` and publishes its accumulated operations.
    #
    # A stale *expected_revision* raises before yielding. With *record_undo*,
    # a changed draft adds an undo entry. The default clears the current history.
    def edit(*, record_undo = false, expected_revision : UInt64 = revision, & : Draft ->) : Nil
      transact(record_undo, expected_revision) { |draft| yield draft }
    end

    # Edits an existing component and records the change for undo.
    #
    # Live-editable components update in place. Others are rebuilt with their node.
    def edit_component(type : String, *, expected_revision : UInt64 = revision, & : Draft ->) : Nil
      transact(true, expected_revision) { |draft| yield draft }
    end

    # Applies a draft to the current preview and records changes for undo.
    #
    # For an attached preview, apply the edit at its owning world's mutation boundary.
    def edit_live(*, expected_revision : UInt64 = revision, & : Draft ->) : Nil
      transact(true, expected_revision) { |draft| yield draft }
    end

    # Starts grouping live edits, such as the steps of a drag, into one undo
    # entry (see `EditGesture`). Other edits, undo and redo raise until the
    # gesture commits or cancels.
    def begin_gesture : EditGesture
      raise Error.new("An edit gesture is already open") if @gesture
      raise Error.new("A scene edit is already in progress") if @editing
      EditGesture.new(self).tap { |gesture| @gesture = gesture }
    end

    # Whether an `EditGesture` is open.
    def gesture? : Bool
      !@gesture.nil?
    end

    protected def gesture_edit(gesture : EditGesture, & : Draft ->) : Array(Operation)
      check_gesture(gesture)
      inverses = [] of Operation
      @in_gesture = true
      begin
        transact(false, revision, keep_history: true) do |draft|
          yield draft
          inverses = draft.journal
        end
      ensure
        @in_gesture = false
      end
      inverses
    end

    protected def finish_gesture(gesture : EditGesture, entries : Array(Array(Operation)), keep : Bool) : Nil
      check_gesture(gesture)
      @gesture = nil
      return if entries.empty?
      # Each entry holds one edit's inverses, oldest first; undoing applies
      # them newest edit first, each edit's inverses newest first.
      inverses = entries.reverse.flat_map(&.reverse)
      if keep
        remember(inverses)
      else
        with_edit do
          @draft.open
          begin
            inverses.each { |operation| @draft.apply(operation) }
            publish
          rescue ex
            @draft.rollback
            @draft.close
            raise ex
          end
          @draft.close
        end
      end
    end

    private def check_gesture(gesture : EditGesture) : Nil
      raise Error.new("This edit gesture is no longer open") unless @gesture.same?(gesture)
    end

    # Applies *operations* as one undoable transaction and returns the inverse operations.
    #
    # Each operation's `revision`, when present, must equal `#revision`.
    def apply(operations : Enumerable(Operation), *, record_undo = true) : Array(Operation)
      inverses = [] of Operation
      transact(record_undo, revision) do |draft|
        operations.each do |operation|
          if (expected = operation.revision) && expected != revision
            raise Error.new("Scene document revision has changed", code: "revision_conflict", expected: expected.to_s, actual: revision.to_s)
          end
          draft.apply(operation)
        end
        inverses = draft.journal.reverse
      end
      inverses
    end

    # :ditto:
    def apply(operation : Operation, *, record_undo = true) : Array(Operation)
      apply([operation], record_undo: record_undo)
    end

    # Restores the last recorded edit and returns whether any history was available.
    def undo : Bool
      replay(@undo, @redo)
    end

    # Reapplies the last undone edit and returns whether any history was available.
    def redo : Bool
      replay(@redo, @undo)
    end

    # Reports whether `#undo` has an entry.
    def can_undo? : Bool
      !@undo.empty?
    end

    # Reports whether `#redo` has an entry.
    def can_redo? : Bool
      !@redo.empty?
    end

    # Replaces the authored document with *source* as one undoable edit.
    #
    # Raises `Error` for invalid JSON or a document the registry rejects, leaving
    # the current document unchanged.
    def replace(source : String, *, expected_revision : UInt64 = revision) : Nil
      tree = begin
        JSON.parse(source)
      rescue ex : JSON::ParseException
        raise Error.new("Invalid scene JSON: #{ex.message}", code: "invalid_json")
      end
      edit(record_undo: true, expected_revision: expected_revision) do |draft|
        draft.apply(Operation.replace_document(tree)) unless tree == @draft.document
      end
    end

    # Lists the resolved nodes in tree order, including expanded scene instances.
    def nodes : Array(DocumentNode)
      @draft.nodes
    end

    # Lists registered component IDs authored on the resolved node *id*.
    def component_types(id : String) : Array(String)
      @draft.component_types(id)
    end

    # Reads property *key* for component *type* on node *id*, including schema defaults.
    #
    # With *local_references*, rewrites resolved references for editing an instance
    # override. An absent value and default yield `nil`. Invalid nodes or component IDs raise.
    def property?(id : String, type : String, key : String, *, local_references = false) : JSON::Any?
      value = @draft.property?(id, type, key) || @registry.schema(type).field?(key).try(&.default)
      if local_references && value && (origin = @draft.override_origin(id))
        instance = origin[0]
        root = @draft.override_origin(instance).not_nil![1]
        value = @registry.local_property(type, key, value, instance, root)
      end
      # Arrays and records are copied so callers cannot mutate the cached tree.
      value && (value.as_h? || value.as_a?) ? value.clone : value
    end

    # Decodes the published configuration of node *id* using *binding*.
    def configuration(id : String, binding : Binding(T)) : T forall T
      component = @preview.values[{id, binding.schema.id}]? || raise Error.new("No #{binding.schema.id} on #{id}")
      binding.read(Properties.new(component, @preview.entities, @registry, "#{id}.#{binding.schema.id}"))
    end

    # Returns the published, validated field values of component *type* on node *id*, or `nil`.
    def values?(id : String, type : String) : Hash(String, JSON::Any)?
      @preview.values[{id, type}]?.try(&.dup)
    end

    # Returns the instance placement ID and source node ID for resolved node *id*.
    #
    # Returns `nil` for a node with no instance origin.
    def override_origin(id : String) : Tuple(String, String)?
      @draft.override_origin(id)
    end

    # Returns the scene asset ID placed by the authored instance node *id*, or `nil`.
    def instance_asset(id : String) : String?
      @draft.instance_asset(id)
    end

    # Detaches the placed scene instance *id* in-place into standalone editable
    # nodes, preserving its overrides and sibling position. Recorded for undo.
    def unpack_instance(id : String, *, expected_revision : UInt64 = revision) : Nil
      edit(record_undo: true, expected_revision: expected_revision) do |draft|
        draft.unpack_instance(id)
      end
    end

    # Exports the subtree rooted at *id* as a standalone version 1 reusable
    # scene/prop template document with local node IDs and remapped internal
    # entity references.
    def extract_template(id : String, *, root_id : String? = nil) : JSON::Any
      @draft.extract_template(id, root_id: root_id)
    end

    # Reports whether an instance override supplies property *key* rather than inheriting it.
    def overridden?(id : String, type : String, key : String) : Bool
      @draft.overridden?(id, type, key)
    end

    # Returns committed authored JSON, including instance placements and sparse overrides.
    def to_json : String
      @source ||= @draft.to_json
    end

    # Returns a deep copy of the committed authored document tree.
    def tree : JSON::Any
      @draft.document.clone
    end

    private def transact(record_undo : Bool, expected_revision : UInt64, *, keep_history = false, & : Draft ->) : Nil
      raise Error.new("An edit gesture is open; commit or cancel it first") if @gesture && !@in_gesture
      with_edit do
        unless expected_revision == revision
          raise Error.new("Scene document revision has changed", code: "revision_conflict", expected: expected_revision.to_s, actual: revision.to_s)
        end
        @draft.open
        begin
          yield @draft
          publish unless @draft.journal.empty?
        rescue ex
          @draft.rollback
          @draft.close
          raise ex
        end
        inverses = @draft.close
        if record_undo
          remember(inverses.reverse) unless inverses.empty?
        elsif !keep_history
          @undo.clear
          @redo.clear
        end
      end
    end

    private def with_edit(&)
      raise Error.new("A scene edit is already in progress") if @editing
      @editing = true
      begin
        yield
      ensure
        @editing = false
      end
    end

    private def remember(inverses : Array(Operation)) : Nil
      @undo << inverses
      @undo.shift if @undo.size > 128
      @redo.clear
    end

    private def replay(from : Array(Array(Operation)), to : Array(Array(Operation))) : Bool
      raise Error.new("An edit gesture is open; commit or cancel it first") if @gesture
      with_edit do
        if entry = from.last?
          @draft.open
          begin
            entry.each { |operation| @draft.apply(operation) }
            publish
          rescue ex
            @draft.rollback
            @draft.close
            raise ex
          end
          inverses = @draft.close
          from.pop
          to << inverses.reverse
          true
        else
          false
        end
      end
    end

    # Rebuilds the live preview instance from the committed authored tree when
    # the previous preview has been destroyed (for example when switching back
    # to a previously open scene in a multi-scene editor session).
    def rebuild_preview : Instance
      @preview = @registry.build(@draft.document)
    end

    private def publish : Nil
      tree = @draft.document
      if @preview.root.dead? || !@registry.patch(@preview, tree)
        @preview = @registry.build(tree)
      end
      @source = nil
      @revision += 1
    end
  end

  # Live edits grouped into one undo entry: each `#edit` publishes at once
  # (so the preview follows a drag), `#commit` records them all as a single
  # undoable edit and `#cancel` reverts them. Start one with
  # `Document#begin_gesture`.
  #
  # ```
  # gesture = document.begin_gesture
  # gesture.edit { |draft| draft.set("lamp", "light", "range", JSON::Any.new(4.0)) }
  # gesture.edit { |draft| draft.set("lamp", "light", "range", JSON::Any.new(6.0)) }
  # gesture.commit # one undo entry restores the original range
  # ```
  class EditGesture
    getter document : Document
    @entries = [] of Array(Operation)
    @open = true

    protected def initialize(@document : Document)
    end

    # Whether the gesture still accepts edits.
    def open? : Bool
      @open
    end

    # Applies the edits the block makes to the draft and publishes them.
    def edit(& : Draft ->) : Nil
      raise Error.new("This edit gesture is no longer open") unless @open
      inverses = @document.gesture_edit(self) { |draft| yield draft }
      @entries << inverses unless inverses.empty?
    end

    # Records every edit as one undo entry. Returns whether anything changed.
    def commit : Bool
      finish(true)
    end

    # Reverts every edit, leaving the history as it was.
    def cancel : Nil
      finish(false)
    end

    private def finish(keep : Bool) : Bool
      return false unless @open
      @open = false
      changed = !@entries.empty?
      @document.finish_gesture(self, @entries, keep)
      changed
    end
  end

  # Edits the authored document tree during a `Document` edit.
  #
  # Each mutator records an `Operation` and its inverse. Edits become visible
  # when the document validates and publishes them. Edit original nodes by
  # ID; `#set` and `#unset` on instance nodes write sparse overrides.
  class Draft
    # Maps a component's serialized field names to their JSON values.
    alias Values = Registry::Values
    private record Location, data : Values, siblings : Array(JSON::Any)?, parent : String?

    @journal = [] of Operation
    @open = false
    @authored : Hash(String, Location)?
    @expanded : JSON::Any?
    @resolved : Hash(String, Values)?
    @nodes : Array(DocumentNode)?

    protected def initialize(@registry : Registry, @document : JSON::Any)
    end

    # Returns the inverse operations recorded by the current edit, oldest first.
    def journal : Array(Operation)
      @journal.dup
    end

    # Applies *operation* to this draft and records its inverse.
    #
    # Returns the inverse, or `nil` when the operation changed nothing.
    def apply(operation : Operation) : Operation?
      raise Error.new("This draft belongs to a finished scene edit") unless @open
      inverse = perform(operation)
      @journal << inverse if inverse
      inverse
    end

    # Sets *key* to *value* on component *type* of node *id*.
    def set(id : String, type : String, key : String, value : JSON::Any) : Nil
      apply(Operation.set(id, type, key, value))
    end

    # Removes the explicit value for *key* so the schema can supply its default.
    def unset(id : String, type : String, key : String) : Nil
      apply(Operation.unset(id, type, key))
    end

    # Replaces the existing authored configuration on *id* with the encoded *value*.
    def set_configuration(id : String, binding : Binding(T), value : T) : Nil forall T
      apply(Operation.set_component(id, binding.schema.id, binding.write(value)))
    end

    # Adds a component on *id*, encoding *value* through *binding*.
    def add_component(id : String, binding : Binding(T), value : T) : Nil forall T
      add_component(id, binding.schema.id, binding.write(value))
    end

    # Overrides a property for source *node* in one placed *instance*.
    #
    # The scene asset remains unchanged. References in *value* use the source scene's IDs.
    def set_override(instance : String, node : String, type : String, key : String, value : JSON::Any) : Nil
      apply(Operation.set_override(instance, node, type, key, value))
    end

    # Removes a single override so *instance* inherits the property's value again.
    def reset_override(instance : String, node : String, type : String, key : String) : Nil
      apply(Operation.reset_override(instance, node, type, key))
    end

    # Adds a component with *values* using the current schema version of *type*.
    #
    # Raises for duplicates and for attempts to change an instance's component set.
    def add_component(id : String, type : String, values : Values) : Nil
      apply(Operation.add_component(id, type, values))
    end

    # Turns node *id* and its subtree on or off.
    def set_active(id : String, active : Bool) : Nil
      apply(Operation.set_active(id, active))
    end

    # Removes an authored component of *type* from *id*, raising if it is absent.
    def remove_component(id : String, type : String) : Nil
      apply(Operation.remove_component(id, type))
    end

    # Appends a new child *id* under *parent*, optionally invoking a registered *factory* when built.
    def append(parent : String, id : String, factory : String? = nil) : Nil
      apply(Operation.add_node(parent, id, factory: factory))
    end

    # Places the registered scene *asset* under *parent* with the placement ID *id*.
    def instantiate(parent : String, id : String, asset : String) : Nil
      apply(Operation.instantiate(parent, id, asset))
    end

    # Clones registered scene *asset* under *parent* as a detached, fully editable
    # node subtree with root ID *id* (preserving any *overrides* and *name*).
    def clone_asset(parent : String, id : String, asset : String, *, name : String? = nil,
                    overrides : Enumerable(Override) = [] of Override, index : Int32? = nil) : Nil
      cloned = @registry.clone_asset(asset, node: id, name: name, overrides: overrides, existing_ids: authored.keys.to_set)
      apply(Operation.insert_node(parent, cloned, index))
    end

    # Detaches the placed scene instance *id* in-place into standalone editable
    # nodes, keeping its current overrides, display name, and sibling position.
    def unpack_instance(id : String) : Nil
      location = locate(id)
      unless location.data.has_key?("instance")
        raise Error.new("Node #{id} is not a placed scene instance")
      end
      used = authored.keys.to_set
      used.delete(id)
      detached = @registry.expand_instance_standalone(location.data, existing_ids: used)
      if siblings = location.siblings
        parent = location.parent.not_nil!
        index = siblings.index! { |n| n.as_h.same?(location.data) }
        apply(Operation.remove_node(id))
        apply(Operation.insert_node(parent, detached, index))
      else
        apply(Operation.replace_document(JSON::Any.new({
          "version" => JSON::Any.new(1_i64),
          "root"    => detached,
        })))
      end
    end

    # Exports the subtree rooted at *id* as a standalone version 1 reusable
    # scene/prop template document with local node IDs and remapped internal
    # entity references.
    def extract_template(id : String, *, root_id : String? = nil) : JSON::Any
      authored_data = authored[id]?.try(&.data)
      source = (authored_data && !authored_data.has_key?("instance")) ? authored_data : resolved(id)
      copy = source.clone
      old_root = copy["id"].as_s
      new_root = (root_id || old_root.split('/').last).tr("/", "-")
      raise Error.new("Template root ID must be nonempty") if new_root.empty?

      nodes = [copy]
      mapping = {old_root => new_root}
      used = Set{new_root}
      dash_prefix = "#{old_root}-"
      slash_prefix = "#{old_root}/"

      index = 0
      while index < nodes.size
        list(nodes[index], "children").each do |child|
          child_data = child.as_h
          old_id = child_data["id"].as_s
          local = if old_id.starts_with?(dash_prefix)
                    old_id.lchop(dash_prefix)
                  elsif old_id.starts_with?(slash_prefix)
                    old_id.lchop(slash_prefix)
                  else
                    old_id
                  end
          base = local.tr("/", "-")
          base = "node" if base.empty?
          candidate = base
          counter = 2
          while used.includes?(candidate)
            candidate = "#{base}-#{counter}"
            counter += 1
          end
          used << candidate
          mapping[old_id] = candidate
          nodes << child_data
        end
        index += 1
      end

      nodes.each { |n| @registry.remap_duplicate(n, mapping) }
      JSON::Any.new({"version" => JSON::Any.new(1_i64), "root" => JSON::Any.new(copy)})
    end

    # Duplicates the nonroot subtree *id* as a sibling with a new root ID *copy_id*.
    #
    # Generates descendant IDs and remaps references within the copy.
    def duplicate(id : String, copy_id : String) : Nil
      apply(Operation.duplicate(id, copy_id))
    end

    # Moves nonroot node *id* by a signed sibling *offset*, clamped to the sibling list.
    def reorder(id : String, offset : Int32) : Nil
      apply(Operation.reorder(id, offset))
    end

    # Removes nonroot node *id* and its authored subtree.
    def remove(id : String) : Nil
      apply(Operation.remove_node(id))
    end

    # Moves nonroot node *id* to the end of *parent*'s children.
    #
    # Raises if the requested parent is the node itself or one of its descendants.
    def reparent(id : String, parent : String) : Nil
      apply(Operation.move_node(id, parent))
    end

    # Sets or clears the display name of node *id*.
    def rename(id : String, name : String?) : Nil
      apply(Operation.rename(id, name))
    end

    # Lists authored component IDs for *id* after expanding scene instances.
    def component_types(id : String) : Array(String)
      list(resolved(id), "components").map { |component| component["type"].as_s }
    end

    # Returns the resolved authored value of *key*, or `nil` when the field is absent.
    def property?(id : String, type : String, key : String) : JSON::Any?
      item = list(resolved(id), "components").find { |value| value["type"].as_s == type }
      data = item.try(&.as_h) || raise Error.new("No component #{type} on #{id}")
      current_values(data, id, type)[key]?
    end

    # Lists resolved node descriptors for the draft's current contents.
    def nodes : Array(DocumentNode)
      @nodes ||= begin
        result = [] of DocumentNode
        collect(effective_root, result, 0, nil)
        result
      end
      @nodes.not_nil!.dup
    end

    # Returns the placement and source node IDs for *id* if it belongs to an instance.
    def override_origin(id : String) : Tuple(String, String)?
      if source = authored[id]?
        return unless asset = source.data["instance"]?.try(&.as_s?)
        return {id, @registry.asset_root_id(asset)}
      end
      split = id.index('/')
      return unless split
      placement = id[0, split]
      location = authored[placement]?
      return unless location && location.data["instance"]?.try(&.as_s?)
      {placement, id[split + 1..]}
    end

    # Reports whether the draft stores a sparse override for this instance property.
    def overridden?(id : String, type : String, key : String) : Bool
      return false unless location = override_origin(id)
      instance, node = location
      entries = instance_node(instance)["overrides"]?.try(&.as_a)
      return false unless entries && (entry = override_state(entries, node, type))
      override_values(entry, instance, node, type).has_key?(key)
    end

    # Returns the scene asset ID placed by the authored instance node *id*, or `nil`.
    def instance_asset(id : String) : String?
      authored[id]?.try(&.data["instance"]?).try(&.as_s?)
    end

    # Serializes this draft's authored JSON without applying it to the document.
    def to_json : String
      @document.to_json
    end

    protected def document : JSON::Any
      @document
    end

    protected def open : Nil
      @journal.clear
      @open = true
    end

    protected def close : Array(Operation)
      @open = false
      journal, @journal = @journal, [] of Operation
      journal
    end

    protected def rollback : Nil
      @journal.reverse_each { |inverse| perform(inverse) }
      @journal.clear
    end

    private def perform(operation : Operation) : Operation?
      case operation.op
      in .set?, .unset?
        node = operation.need(operation.node, "node")
        type = operation.need(operation.component, "component")
        key = operation.need(operation.key, "key")
        if (origin = override_origin(node)) && (!authored[node]? || authored[node].data.has_key?("instance"))
          instance, source = origin
          if operation.op.set?
            local(instance) { set_override_values(instance, source, type, key, operation.value || JSON::Any.new(nil)) }
          else
            local(instance) { reset_override_values(instance, source, type, key) }
          end
        else
          local(node) do
            state = component(node, type)
            values = current_values(state, node, type)
            if operation.op.set?
              values[key] = operation.value || JSON::Any.new(nil)
            else
              values.delete(key)
            end
            state["version"] = JSON::Any.new(@registry.schema(type).version.to_i64)
            state["values"] = JSON::Any.new(values)
          end
        end
      in .set_override?
        instance = operation.need(operation.node, "node")
        local(instance) do
          set_override_values(instance, operation.need(operation.source, "source"), operation.need(operation.component, "component"),
            operation.need(operation.key, "key"), operation.value || JSON::Any.new(nil))
        end
      in .reset_override?
        instance = operation.need(operation.node, "node")
        local(instance) do
          reset_override_values(instance, operation.need(operation.source, "source"), operation.need(operation.component, "component"),
            operation.need(operation.key, "key"))
        end
      in .add_component?
        id = operation.need(operation.node, "node")
        type = operation.need(operation.component, "component")
        values = operation.value.try(&.as_h?) || Values.new
        local(id) do
          node = locate(id).data
          raise Error.new("Edit the source scene to change the components on #{id}") if node.has_key?("instance")
          items = (node["components"] ||= JSON::Any.new([] of JSON::Any)).as_a
          if items.any? { |item| item["type"].as_s == type }
            raise Error.new("Duplicate component #{type} at #{id}", code: "duplicate", path: "#{id}.#{type}")
          end
          items << component_entry(type, values)
        end
      in .set_component?
        id = operation.need(operation.node, "node")
        type = operation.need(operation.component, "component")
        values = operation.need(operation.value, "value").as_h? || raise Error.new("set_component requires field values")
        local(id) do
          state = component(id, type)
          state["version"] = JSON::Any.new(@registry.schema(type).version.to_i64)
          state["values"] = JSON::Any.new(values.dup)
        end
      in .remove_component?
        id = operation.need(operation.node, "node")
        type = operation.need(operation.component, "component")
        local(id) do
          node = locate(id).data
          items = list(node, "components")
          index = items.index { |item| item["type"].as_s == type } || raise Error.new("No authored component #{type} on #{id}")
          items.delete_at(index)
          node.delete("components") if items.empty?
        end
      in .rename?
        id = operation.need(operation.node, "node")
        local(id) do
          node = locate(id).data
          if name = operation.name
            node["name"] = JSON::Any.new(name)
          else
            node.delete("name")
          end
        end
      in .set_active?
        id = operation.need(operation.node, "node")
        active = operation.need(operation.value, "value").as_bool? || false
        local(id) do
          node = locate(id).data
          if active
            node.delete("active")
          else
            node["active"] = JSON::Any.new(false)
          end
        end
      in .restore_node?
        id = operation.need(operation.node, "node")
        saved = operation.need(operation.value, "value").as_h? || raise Error.new("restore_node requires node data")
        local(id) do
          node = locate(id).data
          node.keys.each { |key| node.delete(key) unless key == "children" }
          saved.each { |key, value| node[key] = value.clone unless key == "children" }
        end
      in .add_node?
        parent = operation.need(operation.parent, "parent")
        id = operation.need(operation.node, "node")
        values = {"id" => JSON::Any.new(id)}
        operation.factory.try { |factory| values["factory"] = JSON::Any.new(factory) }
        operation.name.try { |name| values["name"] = JSON::Any.new(name) }
        insert_node(parent, id, values, operation.index)
      in .instantiate?
        parent = operation.need(operation.parent, "parent")
        id = operation.need(operation.node, "node")
        values = {"id" => JSON::Any.new(id), "instance" => JSON::Any.new(operation.need(operation.asset, "asset"))}
        operation.name.try { |name| values["name"] = JSON::Any.new(name) }
        insert_node(parent, id, values, operation.index)
      in .insert_node?
        parent = operation.need(operation.parent, "parent")
        data = operation.need(operation.value, "value").clone.as_h? || raise Error.new("insert_node requires node data")
        id = data["id"]?.try(&.as_s?) || raise Error.new("insert_node requires a node ID")
        each_id(data) do |item|
          check_new_id(item)
        end
        insert_node(parent, id, data, operation.index)
      in .remove_node?
        id = operation.need(operation.node, "node")
        location = locate(id)
        siblings = location.siblings || raise Error.new("Cannot remove the document root")
        index = siblings.index! { |node| node.as_h.same?(location.data) }
        parent = location.parent.not_nil!
        siblings.delete_at(index)
        prune_children(authored[parent].data)
        changed_structure
        @authored = nil
        Operation.insert_node(parent, JSON::Any.new(location.data), index)
      in .move_node?, .reparent?
        id = operation.need(operation.node, "node")
        move(id, operation.need(operation.parent, "parent"), operation.op.move_node? ? operation.index : nil)
      in .reorder?
        id = operation.need(operation.node, "node")
        location = locate(id)
        siblings = location.siblings || raise Error.new("Cannot reorder the document root")
        from = siblings.index! { |node| node.as_h.same?(location.data) }
        to = (from.to_i64 + operation.need(operation.offset, "offset")).clamp(0_i64, siblings.size.to_i64 - 1).to_i
        return nil if to == from
        move(id, location.parent.not_nil!, to)
      in .duplicate?
        duplicate_node(operation.need(operation.node, "node"), operation.need(operation.copy, "copy"))
      in .replace_document?
        tree = operation.need(operation.value, "value")
        unless tree["version"]?.try(&.as_i?) == 1 && tree["root"]?.try(&.as_h?.try(&.["id"]?.try(&.as_s?)))
          raise Error.new("replace_document requires a version 1 document with a root ID")
        end
        previous = @document
        @document = tree.clone
        changed_structure
        Operation.replace_document(previous)
      end
    end

    # Runs a change confined to the local data of node *id* and returns its inverse.
    private def local(id : String, &) : Operation?
      data = locate(id).data
      before = local_data(data)
      yield
      after = local_data(data)
      changed_values
      before == after ? nil : Operation.restore_node(id, before)
    end

    private def local_data(data : Values) : JSON::Any
      copy = Values.new
      data.each { |key, value| copy[key] = value.clone unless key == "children" }
      JSON::Any.new(copy)
    end

    private def check_new_id(id : String) : Nil
      raise Error.new("Expected a nonempty entity ID", code: "invalid_value", path: id, expected: "a nonempty ID", actual: %("")) if id.empty?
      raise Error.new("Entity ID #{id} already exists", code: "duplicate", path: id, expected: "a new ID", actual: id) if authored.has_key?(id)
    end

    private def insert_node(parent : String, id : String, values : Values, index : Int32?) : Operation
      check_new_id(id)
      siblings = children(locate(parent).data)
      position = index.try(&.clamp(0, siblings.size)) || siblings.size
      siblings.insert(position, JSON::Any.new(values))
      changed_structure
      Operation.remove_node(id)
    end

    private def move(id : String, parent : String, index : Int32?) : Operation?
      from = locate(id)
      to = locate(parent)
      if find(from.data, parent)
        raise Error.new("Cannot move an entity into itself or a descendant")
      end
      siblings = from.siblings || raise Error.new("Cannot move the document root")
      old_parent = from.parent.not_nil!
      old_index = siblings.index! { |node| node.as_h.same?(from.data) }
      siblings.delete_at(old_index)
      target = children(to.data)
      position = index.try(&.clamp(0, target.size)) || target.size
      target.insert(position, JSON::Any.new(from.data))
      prune_children(authored[old_parent].data)
      changed_structure
      return nil if old_parent == parent && old_index == position
      Operation.move_node(id, old_parent, old_index)
    end

    private def duplicate_node(id : String, copy_id : String) : Operation
      location = locate(id)
      siblings = location.siblings || raise Error.new("Cannot duplicate the document root")
      check_new_id(copy_id)
      copy = location.data.clone
      nodes = [copy]
      mapping = {id => copy_id}
      index = 0
      while index < nodes.size
        list(nodes[index], "children").each do |child|
          child_data = child.as_h
          old_id = child_data["id"].as_s
          new_id = "#{copy_id}-#{old_id}"
          raise Error.new("Duplicate ID #{new_id}", code: "duplicate", path: new_id) if authored.has_key?(new_id)
          mapping[old_id] = new_id
          nodes << child_data
        end
        index += 1
      end
      nodes.each { |node| @registry.remap_duplicate(node, mapping) }
      siblings << JSON::Any.new(copy)
      changed_structure
      Operation.remove_node(copy_id)
    end

    private def set_override_values(instance : String, node : String, type : String, key : String, value : JSON::Any) : Nil
      entries = override_entries(instance)
      state = override_state(entries, node, type) || begin
        data = {"node" => JSON::Any.new(node), "component" => JSON::Any.new(type),
                "version" => JSON::Any.new(@registry.schema(type).version.to_i64),
                "values" => JSON::Any.new(Values.new)}
        entries << JSON::Any.new(data)
        data
      end
      values = override_values(state, instance, node, type)
      values[key] = value
      state["version"] = JSON::Any.new(@registry.schema(type).version.to_i64)
      state["values"] = JSON::Any.new(values)
    end

    private def reset_override_values(instance : String, node : String, type : String, key : String) : Nil
      placement = instance_node(instance)
      return unless entries = placement["overrides"]?.try(&.as_a)
      return unless state = override_state(entries, node, type)
      values = override_values(state, instance, node, type)
      values.delete(key)
      if values.empty?
        entries.reject! { |entry| entry.as_h.same?(state) }
        placement.delete("overrides") if entries.empty?
      else
        state["version"] = JSON::Any.new(@registry.schema(type).version.to_i64)
        state["values"] = JSON::Any.new(values)
      end
    end

    private def component_entry(type : String, values : Values) : JSON::Any
      JSON::Any.new({
        "type"    => JSON::Any.new(type),
        "version" => JSON::Any.new(@registry.schema(type).version.to_i64),
        "values"  => JSON::Any.new(values.dup),
      })
    end

    private def changed_values : Nil
      @expanded = nil
      @resolved = nil
      @nodes = nil
    end

    private def changed_structure : Nil
      changed_values
      @authored = nil
    end

    private def collect(node : Values, result : Array(DocumentNode), depth : Int32, parent : String?)
      id = node["id"].as_s
      result << DocumentNode.new(id, depth, parent, node["name"]?.try(&.as_s?), node["active"]?.try(&.as_bool?) != false)
      list(node, "children").each { |child| collect(child.as_h, result, depth + 1, id) }
    end

    private def root : Values
      @document["root"].as_h
    end

    private def effective_root : Values
      (@expanded ||= @registry.expanded(@document))["root"].as_h
    end

    private def resolved(id : String) : Values
      index = @resolved ||= begin
        nodes = {} of String => Values
        pending = [effective_root]
        until pending.empty?
          node = pending.pop
          nodes[node["id"].as_s] = node
          list(node, "children").each { |child| pending << child.as_h }
        end
        nodes
      end
      index[id]? || raise Error.new("Unknown entity ID #{id}", code: "unknown_entity", path: id, actual: id)
    end

    private def authored : Hash(String, Location)
      @authored ||= begin
        index = {} of String => Location
        index_node(root, nil, nil, index)
        index
      end
    end

    private def index_node(node : Values, siblings : Array(JSON::Any)?, parent : String?, index : Hash(String, Location)) : Nil
      id = node["id"].as_s
      index[id] = Location.new(node, siblings, parent)
      items = list(node, "children")
      items.each { |child| index_node(child.as_h, items, id, index) }
    end

    private def each_id(node : Values, &block : String ->) : Nil
      block.call(node["id"]?.try(&.as_s?) || "")
      list(node, "children").each { |child| each_id(child.as_h, &block) }
    end

    private def locate(id : String) : Location
      authored[id]? || raise Error.new("Unknown entity ID #{id}", code: "unknown_entity", path: id, actual: id)
    end

    private def find(node : Values, id : String) : Values?
      return node if node["id"].as_s == id
      list(node, "children").each do |child|
        found = find(child.as_h, id)
        return found if found
      end
      nil
    end

    private def children(node : Values) : Array(JSON::Any)
      (node["children"] ||= JSON::Any.new([] of JSON::Any)).as_a
    end

    private def prune_children(node : Values) : Nil
      node.delete("children") if node["children"]?.try(&.as_a?.try(&.empty?))
    end

    private def list(node : Values, key : String) : Array(JSON::Any)
      node[key]?.try(&.as_a) || [] of JSON::Any
    end

    private def component(id : String, type : String) : Values
      item = list(locate(id).data, "components").find { |value| value["type"].as_s == type }
      item.try(&.as_h) || raise Error.new("No component #{type} on #{id}")
    end

    private def current_values(component : Values, id : String, type : String) : Values
      @registry.upgrade(type, component["version"].as_i, component["values"].as_h, "#{id}.#{type}")
    end

    private def override_entries(id : String) : Array(JSON::Any)
      data = instance_node(id)
      (data["overrides"] ||= JSON::Any.new([] of JSON::Any)).as_a
    end

    private def instance_node(id : String) : Values
      data = locate(id).data
      raise Error.new("#{id} is not a scene instance") unless data.has_key?("instance")
      data
    end

    private def override_state(entries : Array(JSON::Any), node : String, type : String) : Values?
      entries.find { |e| e["node"].as_s == node && e["component"].as_s == type }.try(&.as_h)
    end

    private def override_values(state : Values, instance : String, node : String, type : String) : Values
      @registry.upgrade(type, state["version"].as_i, state["values"].as_h, "#{instance}/#{node}.#{type}", override: true)
    end
  end
end
