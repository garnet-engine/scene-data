require "garnet-scene-data/ui_actions"

module GateProject
  alias Data = Garnet::SceneData
  alias UI = Garnet::UI
  alias Layout = Garnet::Layout

  # Authored configuration: the annotations generate the schema, codec and live-edit binding.
  @[Data::Component(id: "example.gate", version: 2)]
  struct Gate < Garnet::Component
    include Data::Authored

    @[Data::Property(min: 24, max: 144, default: 64)]
    getter width : Float64

    def initialize(@width)
    end
  end

  # Runtime state: never authored, but captured by snapshots so a relaunched game can restore it.
  @[Data::State(id: "example.gate_state", version: 1)]
  struct GateState < Garnet::Component
    include Data::Authored

    @[Data::Property(min: 0)]
    getter activations : Int32

    def initialize(@activations = 0)
    end
  end

  @[Data::Component(id: "example.toggle_gate", version: 1)]
  struct ToggleArguments
    include Data::Authored

    @[Data::Property]
    getter target : Data::EntityReference(Gate)

    def initialize(@target)
    end
  end

  GATE   = Gate.scene_binding
  TOGGLE = ToggleArguments.scene_binding

  # Builds the registry with the reusable gate scene supplied as JSON.
  def self.registry(gate_scene : String) : Data::Registry
    registry = base_registry
    registry.scene_asset("example.gate_scene", gate_scene)
    registry
  end

  # Opens the example's asset database and registers its scene assets from it.
  #
  # `gate.json` and `main.json` carry sidecars with stable GUIDs, the kind
  # `scene` and the logical IDs `example.gate_scene` and `example.main`.
  def self.open(directory : String = __DIR__) : Tuple(Data::Registry, Garnet::Content::AssetDatabase)
    registry = base_registry
    database = Garnet::Content::AssetDatabase.new(directory)
    database.register(Data::SceneImporter.new(registry))
    database.scan
    registry.asset_database = database
    registry.scene_assets(database)
    {registry, database}
  end

  private def self.base_registry : Data::Registry
    registry = Data::Registry.new
    Data::UIActions.register(registry)
    registry.register_all(GateProject)
    registry.migrate("example.gate", from: 1) { |values| migrate_width(values) }
    registry.migrate_override("example.gate", from: 1) { |values| migrate_width(values) }
    registry.action(Data::UIActions::CLICK, ToggleArguments) { |_event, args| toggle(args.target) }
    registry.factory("example.board") do |entity|
      entity << UI::Style.new(layout: Layout::Style.new(direction: :row, padding: 12_f32, gap: 16_f32))
    end
    registry.factory("example.room") do |entity|
      entity << UI::Style.new(layout: Layout::Style.new(width: Layout::Length.points(170), padding: 12_f32, gap: 12_f32),
        background: Garnet::Color.new(0.095_f32, 0.13_f32, 0.18_f32, 1_f32))
    end
    registry.factory("example.gate") do |entity|
      entity << GateState.new
      entity << gate_style(64_f32, false)
    end
    registry.factory("example.button") do |entity|
      entity << UI::Style.new(layout: Layout::Style.new(height: Layout::Length.points(36), padding: 6_f32),
        background: Garnet::Color.new(0.19_f32, 0.31_f32, 0.51_f32, 1_f32))
      entity << UI::Interactive.new
      entity << UI::Semantics.new(:button, "Toggle gate")
      Data::UIActions.connect(entity)
    end
    registry
  end

  def self.toggle(target : Data::EntityReference(Gate)) : Nil
    if entity = target.entity?
      entity << GateState.new(entity[GateState].activations + 1)
    end
  end

  def self.refresh(world : Garnet::World) : Nil
    world.query(Gate, GateState) do |entity, gate, state|
      style = gate_style(gate.width.to_f32, state.activations.odd?)
      entity << style unless entity[UI::Style] == style
    end
  end

  private def self.gate_style(width : Float32, open : Bool) : UI::Style
    color = open ? Garnet::Color.new(0.21_f32, 0.65_f32, 0.47_f32, 1_f32) : Garnet::Color.new(0.75_f32, 0.55_f32, 0.24_f32, 1_f32)
    UI::Style.new(layout: Layout::Style.new(width: Layout::Length.points(width), height: Layout::Length.points(68)),
      background: color)
  end

  private def self.migrate_width(values : Data::Registry::Values) : Data::Registry::Values
    if extent = values.delete("extent")
      values["width"] = extent
    end
    values
  end
end
