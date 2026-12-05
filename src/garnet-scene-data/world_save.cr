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
    getter reflected : Hash(String, JSON::Any) = {} of String => JSON::Any

    def initialize(@guid : String, @scene_node_id : String? = nil, @prefab : String? = nil,
                   @dynamic : Bool = false, @states : Array(JSON::Any) = [] of JSON::Any,
                   @reflected : Hash(String, JSON::Any) = {} of String => JSON::Any)
    end
  end

  # Full persistent world save payload compatible with `Garnet::Storage::Saves(WorldSaveData)`.
  #
  # Captures:
  # - `entities`: every live persistent entity's GUID, optional `SceneNode` ID,
  #   optional `prefab` tag, dynamic flag, versioned `@[SceneData::State]` entries,
  #   and reflected component fields marked `save: true`;
  # - `resources`: reflected ECS `World` resources marked `save: true`, keyed by
  #   `Reflect::TypeInfo#id`;
  # - `destroyed`: GUIDs or scene node IDs of authored scene entities that were
  #   destroyed before saving, so reloading the scene kills them on restore;
  # - `metadata`: arbitrary game metadata (play time, chapter, etc.).
  class WorldSaveData
    include JSON::Serializable

    SCHEMA       = "garnet-world-save-v1"
    BINARY_MAGIC = 0x47575331_u32 # "GWS1"

    getter schema : String
    getter version : Int32
    getter scene : String
    getter entities : Array(SavedEntity)
    getter destroyed : Array(String)
    getter resources : Hash(String, JSON::Any) = {} of String => JSON::Any
    getter metadata : Hash(String, JSON::Any)

    def initialize(@scene : String = "",
                   @entities : Array(SavedEntity) = [] of SavedEntity,
                   @destroyed : Array(String) = [] of String,
                   @metadata : Hash(String, JSON::Any) = {} of String => JSON::Any,
                   @schema : String = SCHEMA,
                   @version : Int32 = 1,
                   @resources : Hash(String, JSON::Any) = {} of String => JSON::Any)
    end

    # Encodes this save payload in a compact length-prefixed binary envelope.
    def to_binary : Bytes
      writer = Garnet::Reflect::BinaryWriter.new
      writer.write_u32(BINARY_MAGIC)
      writer.write_varuint(@version.to_u64)
      writer.write_string(to_json)
      writer.to_slice.dup
    end

    # Decodes a `WorldSaveData` payload produced by `#to_binary`.
    def self.from_binary(bytes : Bytes) : self
      reader = Garnet::Reflect::BinaryReader.new(bytes)
      magic = reader.read_u32
      raise Error.new("Invalid binary world save header", code: "invalid_value") unless magic == BINARY_MAGIC
      _version = reader.read_varuint
      from_json(reader.read_string)
    end
  end

  # Summary returned by `Registry#load_world`.
  record WorldRestoreReport,
    restored : Int32,
    spawned : Int32,
    destroyed : Int32,
    skipped : Array(String),
    resources_restored : Int32 = 0

  class Registry
    # Captures a persistent world save from *world*.
    #
    # Collects every live entity with a `PersistentId` or `SceneNode` (assigning
    # a deterministic `PersistentId` equal to `SceneNode#id` when a scene entity
    # has not explicitly attached one), plus every reflected ECS resource with
    # `save: true` fields. Any ID in *authored_ids* not currently alive in
    # *world* is recorded in `destroyed` so reloading the scene replays those
    # deletions.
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
        reflected = capture_reflected_components(world, entity)
        entities << SavedEntity.new(pid.guid, node_id, pid.prefab, !pid.scene_authored?, states, reflected)
      end

      world.query(SceneNode) do |entity, link|
        next if entity.dead? || entity[PersistentId]?
        raise Error.new("Duplicate scene node ID #{link.id}", code: "duplicate") unless live_ids.add?(link.id)
        states = capture_node_array(entity)
        reflected = capture_reflected_components(world, entity)
        entities << SavedEntity.new(link.id, link.id, nil, false, states, reflected)
      end

      resources = capture_reflected_resources(world)
      destroyed = authored_ids.reject { |id| live_ids.includes?(id) }.to_a.sort!
      WorldSaveData.new(scene: scene, entities: entities, destroyed: destroyed,
        metadata: metadata.dup, resources: resources)
    end

    # Restores a `WorldSaveData` onto *world*:
    # 1. Kills any live entity whose `PersistentId#guid` or `SceneNode#id` is in `data.destroyed`.
    # 2. Matches existing live entities by `PersistentId#guid` or `SceneNode#id`.
    # 3. Spawns missing `dynamic` entities via *spawner* (or directly in *world* with `PersistentId`).
    # 4. Restores every saved `@[State]` component (resolving entity references
    #    against the live persistent entity index), every reflected component's
    #    `save: true` fields, and every reflected ECS resource.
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
      resolved_entities = [] of {Garnet::Entity, SavedEntity}

      data.entities.each do |saved|
        entity = resolve_saved_entity(world, saved, index, spawner)
        if entity.nil?
          skipped << saved.guid
          next
        end
        spawned_count += 1 if entity[1]
        restored_count += 1
        resolved_entities << {entity[0], saved}
      end

      component_types = index_entity_components(world, index)
      resolved_entities.each do |entity, saved|
        collect_state_writes(entity, saved.guid, saved.states, index, component_types, writes, skipped)
        restore_reflected_components(world, entity, saved.reflected, skipped)
      end

      writes.each(&.call)
      resources_restored = restore_reflected_resources(world, data.resources, skipped)
      WorldRestoreReport.new(restored_count, spawned_count, destroyed_count, skipped, resources_restored)
    end

    private def capture_reflected_components(world : Garnet::World, entity : Garnet::Entity) : Hash(String, JSON::Any)
      saved = {} of String => JSON::Any
      world.each_reflected_component(entity) do |store|
        info = store.reflect_type_info? || next
        next unless info.fields.any?(&.save?)
        json = JSON.build { |builder| store.reflect_write_json(entity.handle.slot, builder, saved_only: true) }
        parsed = JSON.parse(json)
        saved[info.id] = parsed unless parsed.as_h?.try(&.empty?)
      end
      saved
    end

    private def capture_reflected_resources(world : Garnet::World) : Hash(String, JSON::Any)
      saved = {} of String => JSON::Any
      world.each_resource do |slot|
        info = slot.reflect_type_info? || next
        next unless info.fields.any?(&.save?)
        json = JSON.build { |builder| slot.reflect_write_json(builder, saved_only: true) }
        parsed = JSON.parse(json)
        saved[info.id] = parsed unless parsed.as_h?.try(&.empty?)
      end
      saved
    end

    private def restore_reflected_components(world : Garnet::World, entity : Garnet::Entity,
                                             reflected : Hash(String, JSON::Any),
                                             skipped : Array(String)) : Nil
      reflected.each do |reflect_id, payload|
        store = world.store_by_reflect_id?(reflect_id)
        if store && store.has?(entity.handle.slot)
          store.reflect_apply_json(entity.handle.slot, JSON::PullParser.new(payload.to_json), world.revision + 1_u64)
        else
          skipped << "reflected:#{reflect_id}"
        end
      end
    end

    private def restore_reflected_resources(world : Garnet::World,
                                            resources : Hash(String, JSON::Any),
                                            skipped : Array(String)) : Int32
      count = 0
      resources.each do |reflect_id, payload|
        if slot = world.resource_slot?(reflect_id)
          if slot.reflect_apply_json(JSON::PullParser.new(payload.to_json))
            count += 1
          end
        else
          skipped << "resource:#{reflect_id}"
        end
      end
      count
    end

    private def index_entity_components(world : Garnet::World,
                                        index : Hash(String, Garnet::Entity)) : Hash(String, Set(String))
      types = {} of String => Set(String)
      index.each do |id, entity|
        next if entity.dead?
        present = Set(String).new
        slot = entity.handle.slot
        world.each_store do |store|
          present << store.name if store.has?(slot)
        end
        types[id] = present
      end
      types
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
                                     index : Hash(String, Garnet::Entity),
                                     component_types : Hash(String, Set(String)),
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
        validate_fields(state.schema.fields, values, location, component_types, nil, nil)
        properties = Properties.new(values, index, self, location)
        writes << state.restore.call(entity, properties)
      end
    end
  end
end
