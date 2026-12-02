module Garnet::SceneData
  # One serializable scene document edit.
  #
  # Operations are plain data, so the editor, `garnet scene apply`, agents
  # and tests submit the same edits (see `JSONSchema.operations`). Apply them with `Document#apply` or inside an edit
  # block with `Draft#apply`. Each successful application yields its inverse,
  # which `Document` records for undo.
  #
  # ```json
  # {"op": "set", "node": "west/gate", "component": "example.gate", "key": "width", "value": 96, "revision": 4}
  # ```
  #
  # `set` and `unset` on a node inside a placed scene instance write a sparse
  # override (`set_override` and `reset_override`) automatically. On such a
  # node, `add_component`, `remove_component`, `add_node`, `insert_node`,
  # `instantiate` and `remove_node` are stored as the placement's
  # structural overrides, and `revert` drops them again.
  #
  # | `op`               | Fields                                  |
  # |--------------------|-----------------------------------------|
  # | `set`              | `node component key value`              |
  # | `unset`            | `node component key`                    |
  # | `set_override`     | `node` (placement) `source component key value` |
  # | `reset_override`   | `node source component key`             |
  # | `add_component`    | `node component value` (field values)   |
  # | `set_component`    | `node component value` (field values)   |
  # | `remove_component` | `node component`                        |
  # | `add_node`         | `parent node`, optional `factory name index` |
  # | `instantiate`      | `parent node asset`, optional `name index` |
  # | `insert_node`      | `parent value` (node JSON), optional `index` |
  # | `remove_node`      | `node`                                  |
  # | `move_node`        | `node parent`, optional `index`         |
  # | `reparent`         | `node parent`                           |
  # | `reorder`          | `node offset`                           |
  # | `duplicate`        | `node copy`                             |
  # | `rename`           | `node`, optional `name`                 |
  # | `restore_node`     | `node value` (node JSON without children) |
  # | `replace_document` | `value` (a whole version 1 document)    |
  # | `revert`           | `node`, optional `component key`        |
  #
  # `revision`, when present, must equal `Document#revision` when the batch starts.
  struct Operation
    include JSON::Serializable

    # Names the edit.
    enum Kind
      Set
      Unset
      SetOverride
      ResetOverride
      AddComponent
      SetComponent
      RemoveComponent
      AddNode
      Instantiate
      InsertNode
      RemoveNode
      MoveNode
      Reparent
      Reorder
      Duplicate
      Rename
      SetActive
      RestoreNode
      ReplaceDocument
      Revert
    end

    # Returns the edit kind.
    getter op : Kind
    # Returns the subject node ID (the placement for override operations).
    getter node : String?
    # Returns the component schema ID.
    getter component : String?
    # Returns the field key.
    getter key : String?
    # Returns the field value, field values or node data, depending on `op`.
    getter value : JSON::Any?
    # Returns the parent node ID.
    getter parent : String?
    # Returns the sibling index.
    getter index : Int32?
    # Returns the sibling offset of `reorder`.
    getter offset : Int32?
    # Returns the new root ID of `duplicate`.
    getter copy : String?
    # Returns the scene asset ID of `instantiate`.
    getter asset : String?
    # Returns the factory ID of `add_node`.
    getter factory : String?
    # Returns the display name.
    getter name : String?
    # Returns the source node ID inside a placed scene for override operations.
    getter source : String?
    # The document revision this operation expects, when set.
    property revision : UInt64?

    # Creates an operation. Prefer the named constructors.
    def initialize(@op : Kind, *, @node = nil, @component = nil, @key = nil, @value = nil, @parent = nil,
                   @index = nil, @offset = nil, @copy = nil, @asset = nil, @factory = nil, @name = nil,
                   @source = nil, @revision = nil)
    end

    # Parses one operation from JSON.
    def self.parse(source : String | JSON::Any) : self
      from_json(source.is_a?(String) ? source : source.to_json)
    rescue ex : JSON::ParseException | JSON::SerializableError
      raise Error.new("Invalid scene operation: #{ex.message}", code: "invalid_json")
    end

    # Returns a copy that requires `Document#revision` to equal *revision*.
    def at(revision : UInt64?) : self
      copy = dup
      copy.revision = revision
      copy
    end

    # Sets field *key* of component *component* on *node*.
    def self.set(node : String, component : String, key : String, value : JSON::Any) : self
      new(:set, node: node, component: component, key: key, value: value)
    end

    # Removes the explicit value of *key* so the schema default applies.
    def self.unset(node : String, component : String, key : String) : self
      new(:unset, node: node, component: component, key: key)
    end

    # Overrides *key* on *source* node of placed scene *instance*.
    def self.set_override(instance : String, source : String, component : String, key : String, value : JSON::Any) : self
      new(:set_override, node: instance, source: source, component: component, key: key, value: value)
    end

    # Removes an override so *instance* inherits the source value again.
    def self.reset_override(instance : String, source : String, component : String, key : String) : self
      new(:reset_override, node: instance, source: source, component: component, key: key)
    end

    # Adds component *component* to *node* with field *values*.
    def self.add_component(node : String, component : String, values : Hash(String, JSON::Any)) : self
      new(:add_component, node: node, component: component, value: JSON::Any.new(values.dup))
    end

    # Replaces all field values of *component* on *node*.
    def self.set_component(node : String, component : String, values : Hash(String, JSON::Any)) : self
      new(:set_component, node: node, component: component, value: JSON::Any.new(values.dup))
    end

    # Removes component *component* from *node*.
    def self.remove_component(node : String, component : String) : self
      new(:remove_component, node: node, component: component)
    end

    # Inserts a new child *node* under *parent* (at the end without *index*).
    def self.add_node(parent : String, node : String, *, factory : String? = nil, name : String? = nil,
                      index : Int32? = nil) : self
      new(:add_node, parent: parent, node: node, factory: factory, name: name, index: index)
    end

    # Places scene asset *asset* under *parent* as *node*.
    def self.instantiate(parent : String, node : String, asset : String, *, name : String? = nil,
                         index : Int32? = nil) : self
      new(:instantiate, parent: parent, node: node, asset: asset, name: name, index: index)
    end

    # Inserts a whole serialized node subtree under *parent*.
    def self.insert_node(parent : String, value : JSON::Any, index : Int32? = nil) : self
      new(:insert_node, parent: parent, value: value, index: index)
    end

    # Removes *node* and its subtree.
    def self.remove_node(node : String) : self
      new(:remove_node, node: node)
    end

    # Moves *node* under *parent* at *index* (at the end without it).
    def self.move_node(node : String, parent : String, index : Int32? = nil) : self
      new(:move_node, node: node, parent: parent, index: index)
    end

    # Moves *node* by *offset* among its siblings.
    def self.reorder(node : String, offset : Int32) : self
      new(:reorder, node: node, offset: offset)
    end

    # Copies *node*'s subtree as sibling *copy*.
    def self.duplicate(node : String, copy : String) : self
      new(:duplicate, node: node, copy: copy)
    end

    # Sets or clears the display name of *node*.
    def self.rename(node : String, name : String?) : self
      new(:rename, node: node, name: name)
    end

    # Turns *node* and its subtree on or off (`"active": false` in the
    # document; `Garnet::Disabled` on the built entity).
    def self.set_active(node : String, active : Bool) : self
      new(:set_active, node: node, value: JSON::Any.new(active))
    end

    # Replaces the local data (everything but children) of *node*. Used as an undo record.
    def self.restore_node(node : String, value : JSON::Any) : self
      new(:restore_node, node: node, value: value)
    end

    # Replaces the whole authored document with *value*, such as a recovered draft
    # or a document pushed to a running game. The inverse restores the previous tree.
    def self.replace_document(value : JSON::Any) : self
      new(:replace_document, value: value)
    end

    # Drops a placed scene instance's overrides of *node*: field *key* of
    # *component*, everything about *component*, or (with neither) every
    # override of the node, including its removal. Reverting a node the
    # instance added removes it; reverting the placement itself drops all of
    # its overrides.
    def self.revert(node : String, component : String? = nil, key : String? = nil) : self
      new(:revert, node: node, component: component, key: key)
    end

    # Returns the value of a required field, raising `Error` when it is missing.
    protected def need(value : T?, field : String) : T forall T
      value.nil? ? raise(Error.new("Operation #{op.to_s.underscore} requires #{field}")) : value
    end
  end
end
