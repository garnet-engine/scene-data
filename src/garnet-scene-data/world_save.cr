require "uuid"
require "json"

module Garnet::SceneData
  # Stable entity GUID surviving scene reloads and world save/load.
  #
  # Scene-authored entities typically carry `scene_authored: true` (and may also
  # hold a `SceneNode` ID). Dynamically spawned runtime entities set
  # `scene_authored: false` and an optional `prefab` tag so `Registry#load_world`
  # can recreate them on restore.
  struct PersistentId < Garnet::Component
    getter guid : String
    getter prefab : String?
    getter? scene_authored : Bool

    def initialize(@guid : String = UUID.random.to_s, *,
                   @prefab : String? = nil, @scene_authored : Bool = false)
      raise ArgumentError.new("PersistentId guid cannot be empty") if @guid.empty?
    end
  end

  # One serialized persistent entity inside a `WorldSaveData` snapshot.
  class SavedEntity
    include JSON::Serializable

    getter guid : String
    getter scene_node_id : String?
    getter prefab : String?
    getter? dynamic : Bool
    getter states : Array(JSON::Any)

    def initialize(@guid : String, @scene_node_id : String? = nil, @prefab : String? = nil,
                   @dynamic : Bool = false, @states : Array(JSON::Any) = [] of JSON::Any)
    end
  end

  # Full persistent world save payload compatible with `Garnet::Storage::Saves(WorldSaveData)`.
  #
  # Captures:
  # - `entities`: every live persistent entity's GUID, optional `SceneNode` ID,
  #   optional `prefab` tag, dynamic flag, and versioned `@[SceneData::State]` entries;
  # - `destroyed`: GUIDs or scene node IDs of authored scene entities that were
  #   destroyed before saving, so reloading the scene kills them on restore;
  # - `metadata`: arbitrary game metadata (play time, chapter, etc.).
  class WorldSaveData
    include JSON::Serializable

    SCHEMA = "garnet-world-save-v1"

    getter schema : String
    getter version : Int32
    getter scene : String
    getter entities : Array(SavedEntity)
    getter destroyed : Array(String)
    getter metadata : Hash(String, JSON::Any)

    def initialize(@scene : String = "",
                   @entities : Array(SavedEntity) = [] of SavedEntity,
                   @destroyed : Array(String) = [] of String,
                   @metadata : Hash(String, JSON::Any) = {} of String => JSON::Any,
                   @schema : String = SCHEMA,
                   @version : Int32 = 1)
    end
  end

  # Summary returned by `Registry#load_world`.
  record WorldRestoreReport,
    restored : Int32,
    spawned : Int32,
    destroyed : Int32,
    skipped : Array(String)

  class Registry
    # Captures a persistent world save from *world*.
    #
    # Collects every live entity with a `PersistentId` or `SceneNode` (assigning
    # a deterministic `PersistentId` equal to `SceneNode#id` when a scene entity
    # has not explicitly attached one). Any ID in *authored_ids* not currently
    # alive in *world* is recorded in `destroyed` so reloading the scene replays
    # those deletions.
    def save_world(world : Garnet::World, *, scene : String = "",
                   authored_ids : Enumerable(String) = [] of String,
                   metadata : Hash(String, JSON::Any) = {} of String => JSON::Any) : WorldSaveData
      live_ids = Set(String).new
      entities = [] of SavedEntity

      world.query(PersistentId) do |entity, pid|
        next if entity.dead?
        raise Error.new("Duplicate PersistentId #{pid.guid}", code: "duplicate") unless live_ids.add?(pid.guid)
        node_id = entity[SceneNode]?.try(&.id)
        live_ids << node_id if node_id
        states = capture_node_array(entity)
        entities << SavedEntity.new(pid.guid, node_id, pid.prefab, !pid.scene_authored?, states)
      end

      world.query(SceneNode) do |entity, link|
        next if entity.dead? || entity[PersistentId]?
        raise Error.new("Duplicate scene node ID #{link.id}", code: "duplicate") unless live_ids.add?(link.id)
        states = capture_node_array(entity)
        entities << SavedEntity.new(link.id, link.id, nil, false, states)
      end

      destroyed = authored_ids.reject { |id| live_ids.includes?(id) }.to_a.sort!
      WorldSaveData.new(scene: scene, entities: entities, destroyed: destroyed, metadata: metadata.dup)
    end

    # Restores a `WorldSaveData` onto *world*:
    # 1. Kills any live entity whose `PersistentId#guid` or `SceneNode#id` is in `data.destroyed`.
    # 2. Matches existing live entities by `PersistentId#guid` or `SceneNode#id`.
    # 3. Spawns missing `dynamic` entities via *spawner* (or directly in *world* with `PersistentId`).
    # 4. Restores every saved `@[State]` component through versioned migration and validation.
    def load_world(world : Garnet::World, data : WorldSaveData, *,
                   spawner : Proc(String?, String, Garnet::Entity)? = nil) : WorldRestoreReport
      unless data.schema == WorldSaveData::SCHEMA
        raise Error.new("Unsupported world save schema #{data.schema}", code: "invalid_value")
      end
      index = index_persistent_entities(world)
      destroyed_count = apply_destroyed(data.destroyed, index)
      restored_count = 0
      spawned_count = 0
      skipped = [] of String
      writes = [] of Proc(Nil)

      data.entities.each do |saved|
        entity = resolve_saved_entity(world, saved, index, spawner)
        if entity.nil?
          skipped << saved.guid
          next
        end
        spawned_count += 1 if entity[1]
        restored_count += 1
        collect_state_writes(entity[0], saved.guid, saved.states, writes, skipped)
      end

      writes.each(&.call)
      WorldRestoreReport.new(restored_count, spawned_count, destroyed_count, skipped)
    end

    private def capture_node_array(entity : Garnet::Entity) : Array(JSON::Any)
      capture_node(entity).try(&.as_a) || [] of JSON::Any
    end

    private def index_persistent_entities(world : Garnet::World) : Hash(String, Garnet::Entity)
      index = {} of String => Garnet::Entity
      world.query(PersistentId) do |entity, pid|
        next if entity.dead?
        index[pid.guid] = entity
      end
      world.query(SceneNode) do |entity, link|
        next if entity.dead?
        index[link.id] = entity
      end
      index
    end

    private def apply_destroyed(destroyed : Array(String), index : Hash(String, Garnet::Entity)) : Int32
      count = 0
      destroyed.each do |id|
        if entity = index.delete(id)
          next if entity.dead?
          entity.kill!
          count += 1
        end
      end
      count
    end

    private def resolve_saved_entity(world : Garnet::World, saved : SavedEntity,
                                     index : Hash(String, Garnet::Entity),
                                     spawner : Proc(String?, String, Garnet::Entity)?) : Tuple(Garnet::Entity, Bool)?
      if existing = index[saved.guid]? || saved.scene_node_id.try { |nid| index[nid]? }
        return {existing, false} unless existing.dead?
      end
      return unless saved.dynamic?
      entity = if factory = spawner
                 factory.call(saved.prefab, saved.guid)
               else
                 world.spawn
               end
      unless entity[PersistentId]?
        world.set(entity, PersistentId.new(saved.guid, prefab: saved.prefab, scene_authored: false))
      end
      index[saved.guid] = entity
      {entity, true}
    end

    private def collect_state_writes(entity : Garnet::Entity, entity_id : String,
                                     entries : Array(JSON::Any),
                                     writes : Array(Proc(Nil)),
                                     skipped : Array(String)) : Nil
      entries.each do |entry|
        data = object(entry, entity_id)
        type = string(data, "type", entity_id)
        location = "#{entity_id}.#{type}"
        unless state = @states[type]?
          skipped << location
          next
        end
        version = data["version"]?.try(&.as_i?) || raise Error.new("Expected state version at #{location}")
        raw_values = object(data["values"]? || JSON::Any.new({} of String => JSON::Any), location)
        values = upgrade_values(state.schema, state.migrations, version, raw_values, location)
        validate_fields(state.schema.fields, values, location, Hash(String, Set(String)).new, nil, nil)
        properties = Properties.new(values, Hash(String, Garnet::Entity).new, self, location)
        writes << state.restore.call(entity, properties)
      end
    end
  end
end
