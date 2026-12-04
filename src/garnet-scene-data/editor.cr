require "../garnet-scene-data"
require "garnet-ui"

module Garnet::Editor
  # Edits a component property against the document revision captured at construction.
  #
  # Require `garnet-scene-data/editor` and install `garnet-ui` to use this editor adapter.
  class Property
    getter component : String, key : String
    getter revision : UInt64

    def initialize(@document : SceneData::Document, @entity : String, @component, @key, *,
                   @instance : String? = nil, @source_node : String? = nil)
      unless @instance.nil? == @source_node.nil?
        raise ArgumentError.new("An override needs both an instance and its source node")
      end
      if !@instance && (origin = @document.override_origin(@entity))
        @instance, @source_node = origin
      end
      @revision = @document.revision
    end

    def value : JSON::Any?
      @document.property?(@entity, component, key, local_references: true)
    end

    def submit(value : JSON::Any) : Nil
      @document.edit_component(component, expected_revision: revision) { |draft| assign(draft, value) }
    end

    def reset : Nil
      @document.edit_component(component, expected_revision: revision) { |draft| draft.apply(reset_operation) }
    end

    # Writes *value* into a caller-owned transaction, so several properties
    # can change in one undoable edit.
    def assign(draft : SceneData::Draft, value : JSON::Any) : Nil
      draft.apply(operation(value))
    end

    # Returns the serializable edit that sets this property (an override on instance nodes).
    def operation(value : JSON::Any) : SceneData::Operation
      if instance = @instance
        SceneData::Operation.set_override(instance, @source_node.not_nil!, component, key, value)
      else
        SceneData::Operation.set(@entity, component, key, value)
      end
    end

    # Returns the serializable edit that resets this property to its default or inherited value.
    def reset_operation : SceneData::Operation
      if instance = @instance
        SceneData::Operation.reset_override(instance, @source_node.not_nil!, component, key)
      else
        SceneData::Operation.unset(@entity, component, key)
      end
    end
  end

  # One field of one component across several nodes, as a multi-object
  # inspector edits it: the values (`#mixed?` when they differ) and edits
  # that change every node as one undoable edit.
  class PropertySet
    getter component : String, key : String
    getter properties : Array(Property)

    def initialize(@document : SceneData::Document, ids : Enumerable(String), @component, @key)
      @properties = ids.map { |id| Property.new(@document, id, component, key) }
      raise ArgumentError.new("A property set needs at least one node") if @properties.empty?
    end

    # Each node's value, in order.
    def values : Array(JSON::Any?)
      @properties.map(&.value)
    end

    # Whether the nodes' values differ.
    def mixed? : Bool
      values.uniq!.size > 1
    end

    # The value every node has, or nil when they differ.
    def common : JSON::Any?
      list = values.uniq!
      list.size == 1 ? list.first : nil
    end

    # Sets *value* on every node as one undoable edit.
    def submit(value : JSON::Any) : Nil
      edit { |draft| @properties.each(&.assign(draft, value)) }
    end

    # Sets each node's value to what the block returns for its current one,
    # as one undoable edit; nil leaves that node as it is.
    def update(& : JSON::Any? -> JSON::Any?) : Nil
      edit do |draft|
        @properties.each do |property|
          (yield property.value).try { |value| property.assign(draft, value) }
        end
      end
    end

    # The value every node has on each of a vector's *count* components
    # (nil where they differ), as a multi-object inspector shows a vector
    # whose nodes differ on some axes only.
    def common_components(count : Int32) : Array(JSON::Any?)
      list = values
      Array.new(count) do |index|
        items = list.map(&.try(&.as_a?).try(&.[index]?)).uniq!
        items.size == 1 ? items.first : nil
      end
    end

    # Resets every node's value to the field's default (an inherited value
    # on a node of a placed scene), as one undoable edit.
    def reset : Nil
      edit { |draft| @properties.each { |property| draft.apply(property.reset_operation) } }
    end

    private def edit(& : SceneData::Draft ->) : Nil
      @document.edit_component(component, expected_revision: @properties.first.revision) { |draft| yield draft }
    end
  end

  # Describes a prop, building, foliage piece, actor, light, trigger, or scene
  # prefab that can be dragged or brush-stamped onto 3D surfaces from the Palette.
  record Placeable,
    id : String,
    name : String,
    category : String,
    place : Proc(SceneData::Draft, String, Garnet::Math::Vec3, Float32, Float32, Nil),
    preview : Garnet::Graphics::Texture? = nil,
    accent : Garnet::Color? = nil,
    description : String? = nil

  # Project code registers editor-only UI and commands against the shared document.
  class Extensions
    # A project-owned dock panel. Workspace rebuilds its content with `build`
    # whenever the active document changes.
    record Dock, id : Symbol, title : String, build : Proc(SceneData::Document, Entity)

    private alias Control = Proc(JSON::Any, Proc(JSON::Any, Nil), Entity)
    @inspectors = {} of Tuple(String, String) => Control
    @panels = {} of String => Proc(SceneData::Document, Entity)
    @commands = {} of String => Proc(SceneData::Document, Nil)
    @docks = {} of Symbol => Dock
    @placeables = [] of Placeable

    def placeable(id : String, name : String, category : String, *,
                  preview : Garnet::Graphics::Texture? = nil,
                  accent : Garnet::Color? = nil,
                  description : String? = nil,
                  &place : SceneData::Draft, String, Garnet::Math::Vec3, Float32, Float32 -> Nil) : Nil
      raise ArgumentError.new("Invalid or duplicate placeable #{id}") if id.empty? || @placeables.any?(&.id.==(id))
      @placeables << Placeable.new(id, name, category, place, preview: preview, accent: accent, description: description)
    end

    def placeables : Array(Placeable)
      @placeables.dup
    end

    def inspector(component : String, field : String, *, read : Proc(JSON::Any, T), write : Proc(T, JSON::Any),
                  &build : T, Proc(T, Nil) -> Entity) : Nil forall T
      key = {component, field}
      raise ArgumentError.new("Duplicate inspector for #{component}.#{field}") if @inspectors.has_key?(key)
      @inspectors[key] = ->(value : JSON::Any, submit : Proc(JSON::Any, Nil)) do
        build.call(read.call(value), ->(updated : T) { submit.call(write.call(updated)) })
      end
    end

    def control(property : Property) : Entity?
      control(property) { |value| property.submit(value) }
    end

    def control(property : Property, &submit : JSON::Any -> Nil) : Entity?
      if (build = @inspectors[{property.component, property.key}]?) && (value = property.value)
        build.call(value, submit)
      end
    end

    def panel(id : String, &build : SceneData::Document -> Entity) : Nil
      raise ArgumentError.new("Invalid or duplicate editor panel #{id}") if id.empty? || @panels.has_key?(id)
      @panels[id] = build
    end

    def panels(document : SceneData::Document) : Array(Entity)
      @panels.values.map(&.call(document))
    end

    # Registers a dock panel with a persistent *id*, saved in the dock layout.
    def dock_panel(id : Symbol, title : String, &build : SceneData::Document -> Entity) : Nil
      raise ArgumentError.new("Invalid or duplicate editor dock #{id}") if title.empty? || @docks.has_key?(id)
      @docks[id] = Dock.new(id, title, build)
    end

    def dock_panels : Array(Dock)
      @docks.values
    end

    def command(id : String, &run : SceneData::Document -> Nil) : Nil
      raise ArgumentError.new("Invalid or duplicate editor command #{id}") if id.empty? || @commands.has_key?(id)
      @commands[id] = run
    end

    def commands : Array(String)
      @commands.keys
    end

    def run(id : String, document : SceneData::Document) : Nil
      @commands[id].call(document)
    end
  end
end
