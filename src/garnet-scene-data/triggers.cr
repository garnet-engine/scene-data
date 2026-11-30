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
  # volumes and can trigger `on_interact` via keyboard input when `TriggersPlugin`
  # is installed.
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
  # enters, exits, or interacts within its bounds.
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

    # Tests whether world-space *point* falls inside this zone centered at *origin*.
    def contains?(origin : Garnet::Math::Vec3, point : Garnet::Math::Vec3) : Bool
      return false unless enabled?
      dx = point.x - origin.x
      dy = point.y - origin.y
      dz = point.z - origin.z
      case shape
      in .cylinder?
        dx * dx + dz * dz <= radius * radius && dy.abs <= size.y * 0.5_f32 + 1.5_f32
      in .sphere?
        dx * dx + dy * dy + dz * dz <= radius * radius
      in .box?
        dx.abs <= size.x * 0.5_f32 && dy.abs <= size.y * 0.5_f32 && dz.abs <= size.z * 0.5_f32
      end
    end
  end

  # Evaluates `TriggerZone` volumes in a live `SceneData::Instance` or `Garnet::World`
  # and dispatches bound Crystal `ActionLink(TriggerEvent)` handlers.
  class TriggerRuntime
    @inside = Set(String).new
    @actor_inside = Hash(UInt64, Set(String)).new { |h, k| h[k] = Set(String).new }
    @fired_once = Set(String).new
    @scene = Garnet::Scene.new

    def reset : Nil
      @inside.clear
      @actor_inside.clear
      @fired_once.clear
    end

    def inside?(zone_id : String, *, actor : Entity? = nil) : Bool
      if a = actor
        @actor_inside[a.object_id]?.try(&.includes?(zone_id)) || false
      else
        @inside.includes?(zone_id) || @actor_inside.values.any?(&.includes?(zone_id))
      end
    end

    # Updates enter/exit state for *position* across all `TriggerZone` entities
    # in *instance* and fires `on_enter` / `on_exit` handlers.
    def update(instance : Instance, position : Garnet::Math::Vec3, *, actor : Entity? = nil,
               actor_tag : String = "", world : Garnet::World? = nil) : Nil
      seen = Set(String).new
      resolved_world = world || instance.root.world
      each_zone(instance.root, instance) do |entity, zone_id, zone|
        seen << zone_id
        next unless zone.matches_actor?(actor_tag)
        origin = @scene.world_position_3d(entity)
        now_inside = zone.contains?(origin, position)
        was_inside = @inside.includes?(zone_id)
        if now_inside && !was_inside
          @inside << zone_id
          next if zone.once? && @fired_once.includes?(zone_id)
          if link = zone.on_enter
            @fired_once << zone_id if zone.once?
            link.call(TriggerEvent.new(:enter, entity, zone_id, position, actor: actor, instance: instance, tag: zone.tag, world: resolved_world))
          end
        elsif !now_inside && was_inside
          @inside.delete(zone_id)
          if link = zone.on_exit
            link.call(TriggerEvent.new(:exit, entity, zone_id, position, actor: actor, instance: instance, tag: zone.tag, world: resolved_world))
          end
        end
      end
      @inside.reject! { |id| !seen.includes?(id) }
    end

    # Updates enter/exit state across all `TriggerZone` entities currently live in *world*.
    def update_world(world : Garnet::World, position : Garnet::Math::Vec3, *, actor : Entity? = nil,
                     actor_tag : String = "", instance : Instance? = nil) : Nil
      inside_set = actor ? @actor_inside[actor.object_id] : @inside
      seen = Set(String).new
      world.query(TriggerZone) do |entity, zone|
        next if entity.dead?
        zone_id = zone_id_for(entity, instance)
        seen << zone_id
        next unless zone.matches_actor?(actor_tag)
        origin = @scene.world_position_3d(entity)
        now_inside = zone.contains?(origin, position)
        was_inside = inside_set.includes?(zone_id)
        if now_inside && !was_inside
          inside_set << zone_id
          next if zone.once? && @fired_once.includes?(zone_id)
          if link = zone.on_enter
            @fired_once << zone_id if zone.once?
            link.call(TriggerEvent.new(:enter, entity, zone_id, position, actor: actor, instance: instance, tag: zone.tag, world: world))
          end
        elsif !now_inside && was_inside
          inside_set.delete(zone_id)
          if link = zone.on_exit
            link.call(TriggerEvent.new(:exit, entity, zone_id, position, actor: actor, instance: instance, tag: zone.tag, world: world))
          end
        end
      end
      inside_set.reject! { |id| !seen.includes?(id) }
    end

    # Invokes `on_interact` on the nearest active `TriggerZone` containing *position*.
    # Returns the triggered zone ID, or `nil` if none matched.
    def interact(instance : Instance, position : Garnet::Math::Vec3, *, actor : Entity? = nil,
                 actor_tag : String = "", world : Garnet::World? = nil) : String?
      best_id = nil.as(String?)
      best_entity = nil.as(Entity?)
      best_zone = nil.as(TriggerZone?)
      best_dist = Float32::INFINITY
      resolved_world = world || instance.root.world
      each_zone(instance.root, instance) do |entity, zone_id, zone|
        next unless zone.on_interact
        next unless zone.matches_actor?(actor_tag)
        next if zone.once? && @fired_once.includes?(zone_id)
        origin = @scene.world_position_3d(entity)
        next unless zone.contains?(origin, position)
        dx = position.x - origin.x
        dy = position.y - origin.y
        dz = position.z - origin.z
        d2 = dx * dx + dy * dy + dz * dz
        if d2 < best_dist
          best_dist = d2
          best_id = zone_id
          best_entity = entity
          best_zone = zone
        end
      end
      if (id = best_id) && (entity = best_entity) && (zone = best_zone) && (link = zone.on_interact)
        @fired_once << id if zone.once?
        link.call(TriggerEvent.new(:interact, entity, id, position, actor: actor, instance: instance, tag: zone.tag, world: resolved_world))
        return id
      end
      nil
    end

    # Invokes `on_interact` on the nearest active `TriggerZone` in *world* containing *position*.
    def interact_world(world : Garnet::World, position : Garnet::Math::Vec3, *, actor : Entity? = nil,
                       actor_tag : String = "", instance : Instance? = nil) : String?
      best_id = nil.as(String?)
      best_entity = nil.as(Entity?)
      best_zone = nil.as(TriggerZone?)
      best_dist = Float32::INFINITY
      world.query(TriggerZone) do |entity, zone|
        next if entity.dead?
        next unless zone.on_interact
        next unless zone.matches_actor?(actor_tag)
        zone_id = zone_id_for(entity, instance)
        next if zone.once? && @fired_once.includes?(zone_id)
        origin = @scene.world_position_3d(entity)
        next unless zone.contains?(origin, position)
        dx = position.x - origin.x
        dy = position.y - origin.y
        dz = position.z - origin.z
        d2 = dx * dx + dy * dy + dz * dz
        if d2 < best_dist
          best_dist = d2
          best_id = zone_id
          best_entity = entity
          best_zone = zone
        end
      end
      if (id = best_id) && (entity = best_entity) && (zone = best_zone) && (link = zone.on_interact)
        @fired_once << id if zone.once?
        link.call(TriggerEvent.new(:interact, entity, id, position, actor: actor, instance: instance, tag: zone.tag, world: world))
        return id
      end
      nil
    end

    private def zone_id_for(entity : Entity, instance : Instance?) : String
      if inst = instance
        if id = inst.node_id?(entity)
          return id
        end
      end
      entity[SceneNode]?.try(&.id) || entity.object_id.to_s
    end

    private def each_zone(entity : Entity, instance : Instance, &block : Entity, String, TriggerZone ->) : Nil
      return if entity.dead?
      if (zone = entity[TriggerZone]?) && (id = instance.node_id?(entity))
        yield entity, id, zone
      end
      entity.children.each { |child| each_zone(child, instance, &block) }
    end
  end

  # Swappable ECS behavior plugin that evaluates `TriggerZone` volumes against
  # live entities carrying `TriggerActor` + `Scene::Components::Transform3D`.
  #
  # Disabling or replacing this plugin in `DefaultPlugins` keeps the
  # `garnet.trigger_zone` and `garnet.trigger_actor` data schemas intact while
  # letting games supply custom trigger evaluation or interaction rules.
  class TriggersPlugin
    include Garnet::Plugin

    getter runtime : TriggerRuntime
    @scene = Garnet::Scene.new

    def initialize(@runtime : TriggerRuntime = TriggerRuntime.new)
    end

    def build(world : Garnet::World) : Nil
      runtime = world.resource(TriggerRuntime) { @runtime }
      scene = @scene
      world.schedule.add(:update, name: "garnet.triggers.update") do |w, _|
        devices = w.resource?(Garnet::Input::Devices)
        instance = w.resource?(ActiveScene).try(&.instance)
        actors = [] of Tuple(Garnet::Entity, TriggerActor, Garnet::Math::Vec3)
        w.query(TriggerActor, Garnet::Scene::Components::Transform3D) do |entity, actor, _|
          next if entity.dead?
          actors << {entity, actor, scene.world_position_3d(entity)}
        end
        actors.each do |(entity, actor, pos)|
          runtime.update_world(w, pos, actor: entity, actor_tag: actor.tag, instance: instance)
          if devices && !actor.interact_key.empty?
            if key = Garnet::Input::Key.parse?(actor.interact_key)
              if devices.keyboard.pressed?(key)
                runtime.interact_world(w, pos, actor: entity, actor_tag: actor.tag, instance: instance)
              end
            end
          end
        end
      end
    end

    def close(world : Garnet::World) : Nil
      @runtime.reset
      world.remove_resource(TriggerRuntime) if world.resource?(TriggerRuntime).same?(@runtime)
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
