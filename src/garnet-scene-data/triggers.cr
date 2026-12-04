require "../garnet-scene-data"
require "garnet-scene"
require "garnet-input"

module Garnet::SceneData
  # Shape of a spatial `TriggerZone` volume in local 3D coordinates.
  enum TriggerShape
    Cylinder
    Sphere
    Box
  end

  # Which lifecycle phase fired a `TriggerEvent`.
  enum TriggerPhase
    Enter
    Exit
    Interact
  end

  # Event payload delivered to compiled Crystal actions bound to a `TriggerZone`.
  struct TriggerEvent
    getter phase : TriggerPhase
    getter zone : Entity
    getter zone_id : String
    getter actor : Entity?
    getter position : Garnet::Math::Vec3
    getter instance : Instance?
    getter tag : String
    getter world : Garnet::World?

    def initialize(@phase, @zone, @zone_id, @position, *, @actor = nil, @instance = nil, @tag = "",
                   @world = nil)
    end
  end

  # Typed event slot for spatial gameplay triggers bound to compiled Crystal actions.
  # Any action registered on `Triggers::EVENT` can be wired to `on_enter`, `on_exit`,
  # or `on_interact` on any `TriggerZone`.
  module Triggers
    EVENT = EventSlot(TriggerEvent).new("garnet.trigger.event")

    def self.register(registry : Registry) : Nil
      registry.register(TriggerZone, TriggerActor)
    end
  end

  # Pure authored data component marking an entity that activates `TriggerZone`
  # volumes and can trigger `on_interact` with its `interact_key`.
  #
  # Zones are evaluated by physics sensors: install
  # `Garnet::Physics3D::Scene::TriggersPlugin` (garnet-physics3d-scene, part of
  # the engine's `DefaultPlugins`). The schemas here stay physics-free so the
  # editor and data tools can read and author them.
  @[Component(id: "garnet.trigger_actor", version: 1, label: "Trigger Actor", category: "Scripting",
    description: "Entity that enters, exits, and interacts with TriggerZone volumes")]
  struct TriggerActor < Garnet::Component
    include Authored

    TYPE = "garnet.trigger_actor"

    @[Property(label: "Tag")]
    getter tag : String = "player"

    @[Property(label: "Interact Key")]
    getter interact_key : String = "e"

    def initialize(@tag = "player", @interact_key = "e")
    end
  end

  # Spatial trigger volume that fires typed Crystal actions when an actor
  # enters, exits, or interacts within its bounds. The physics trigger plugin
  # (see `TriggerActor`) turns it into a sensor of its shape.
  @[Component(id: "garnet.trigger_zone", version: 1, label: "Trigger Zone", category: "Scripting",
    description: "Spatial volume that invokes Crystal actions on enter, exit, or interact")]
  struct TriggerZone < Garnet::Component
    include Authored

    TYPE = "garnet.trigger_zone"

    @[Property(label: "Shape")]
    getter shape : TriggerShape = TriggerShape::Cylinder

    @[Property(min: 0.2, max: 100.0, label: "Radius")]
    getter radius : Float32 = 2.0_f32

    @[Property(min: 0.2, max: 100.0, label: "Box Size")]
    getter size : Garnet::Math::Vec3 = Garnet::Math::Vec3.new(3.0_f32, 2.5_f32, 3.0_f32)

    @[Property(label: "Enabled")]
    getter? enabled : Bool = true

    @[Property(label: "Fire Once")]
    getter? once : Bool = false

    @[Property(label: "Tag")]
    getter tag : String = ""

    @[Property(label: "Actor Tag")]
    getter actor_tag : String = ""

    @[Property(slot: Triggers::EVENT, label: "On Enter")]
    getter on_enter : ActionLink(TriggerEvent)?

    @[Property(slot: Triggers::EVENT, label: "On Exit")]
    getter on_exit : ActionLink(TriggerEvent)?

    @[Property(slot: Triggers::EVENT, label: "On Interact")]
    getter on_interact : ActionLink(TriggerEvent)?

    def initialize(@shape = TriggerShape::Cylinder, @radius = 2.0_f32,
                   @size = Garnet::Math::Vec3.new(3.0_f32, 2.5_f32, 3.0_f32),
                   @enabled = true, @once = false, @tag = "", @actor_tag = "",
                   @on_enter = nil, @on_exit = nil, @on_interact = nil)
    end

    # Reports whether this zone accepts an actor with *tag*.
    def matches_actor?(tag : String) : Bool
      actor_tag.empty? || actor_tag == tag
    end
  end

  # Lightweight resource exposing the currently active `SceneData::Instance`
  # and `Document` to runtime plugins without coupling them to `SceneManager`.
  class ActiveScene
    property instance : Instance?
    property document : Document?

    def initialize(@instance : Instance? = nil, @document : Document? = nil)
    end
  end
end
