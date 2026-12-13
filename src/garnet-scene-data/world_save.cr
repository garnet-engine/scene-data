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
    @[JSON::Field(ignore: true)]
    getter reflected_binary : Hash(String, Bytes) = {} of String => Bytes

    def initialize(@guid : String, @scene_node_id : String? = nil, @prefab : String? = nil,
                   @dynamic : Bool = false, @states : Array(JSON::Any) = [] of JSON::Any,
                   @reflected : Hash(String, JSON::Any) = {} of String => JSON::Any,
                   @reflected_binary : Hash(String, Bytes) = {} of String => Bytes)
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

    SCHEMA          = "garnet-world-save-v1"
    BINARY_MAGIC    = 0x47575331_u32 # "GWS1" (legacy JSON envelope)
    BINARY_MAGIC_V2 = 0x47575332_u32 # "GWS2" (native Reflect::Binary payload)

    getter schema : String
    getter version : Int32
    getter scene : String
    getter entities : Array(SavedEntity)
    getter destroyed : Array(String)
    getter resources : Hash(String, JSON::Any) = {} of String => JSON::Any
    @[JSON::Field(ignore: true)]
    getter resources_binary : Hash(String, Bytes) = {} of String => Bytes
    getter metadata : Hash(String, JSON::Any)

    def initialize(@scene : String = "",
                   @entities : Array(SavedEntity) = [] of SavedEntity,
                   @destroyed : Array(String) = [] of String,
                   @metadata : Hash(String, JSON::Any) = {} of String => JSON::Any,
                   @schema : String = SCHEMA,
                   @version : Int32 = 1,
                   @resources : Hash(String, JSON::Any) = {} of String => JSON::Any,
                   @resources_binary : Hash(String, Bytes) = {} of String => Bytes)
    end

    # Encodes this save payload directly into a `GWS2` binary stream with an
    # interned string table and typed binary values (no JSON serialization).
    def to_binary : Bytes
      strings = [] of String
      string_index = {} of String => Int32
      intern = CompiledScene.build_interner(strings, string_index)
      body = Garnet::Reflect::BinaryWriter.new

      CompiledScene.write_interned(body, @schema, intern)
      CompiledScene.write_interned(body, @scene, intern)
      write_string_array(body, @destroyed, intern)
      CompiledScene.write_hash(body, @metadata, intern)
      CompiledScene.write_hash(body, @resources, intern)
      write_binary_map(body, @resources_binary, intern)
      write_entities(body, intern)

      body_bytes = body.to_slice.dup
      writer = Garnet::Reflect::BinaryWriter.new
      writer.write_u32(BINARY_MAGIC_V2)
      writer.write_varuint(@version.to_u64)
      CompiledScene.write_string_table(writer, strings)
      writer.io.write(body_bytes)
      writer.to_slice.dup
    end

    # Decodes a `WorldSaveData` payload produced by `#to_binary` (supporting
    # both native `GWS2` binary and legacy `GWS1` payloads).
    def self.from_binary(bytes : Bytes) : self
      reader = Garnet::Reflect::BinaryReader.new(bytes)
      magic = reader.read_u32
      if magic == BINARY_MAGIC
        _version = reader.read_varuint
        return from_json(reader.read_string)
      end
      raise Error.new("Invalid binary world save header", code: "invalid_value") unless magic == BINARY_MAGIC_V2
      version = reader.read_varuint.to_i32
      strings = CompiledScene.read_string_table(reader)
      read_v2_body(reader, strings, version)
    end

    private def write_string_array(writer : Garnet::Reflect::BinaryWriter, items : Array(String),
                                   intern : Proc(String, Int32)) : Nil
      writer.write_varuint(items.size.to_u64)
      items.each { |item| CompiledScene.write_interned(writer, item, intern) }
    end

    private def write_binary_map(writer : Garnet::Reflect::BinaryWriter, map : Hash(String, Bytes),
                                 intern : Proc(String, Int32)) : Nil
      writer.write_varuint(map.size.to_u64)
      map.each do |key, payload|
        CompiledScene.write_interned(writer, key, intern)
        writer.write_bytes(payload)
      end
    end

    private def write_entities(writer : Garnet::Reflect::BinaryWriter, intern : Proc(String, Int32)) : Nil
      writer.write_varuint(@entities.size.to_u64)
      @entities.each do |entity|
        flags = 0_u8
        flags |= 1_u8 if entity.dynamic?
        flags |= 2_u8 if entity.scene_node_id
        flags |= 4_u8 if entity.prefab
        writer.write_u8(flags)
        CompiledScene.write_interned(writer, entity.guid, intern)
        if node_id = entity.scene_node_id
          CompiledScene.write_interned(writer, node_id, intern)
        end
        if prefab = entity.prefab
          CompiledScene.write_interned(writer, prefab, intern)
        end
        CompiledScene.write_value_array(writer, entity.states, intern)
        CompiledScene.write_hash(writer, entity.reflected, intern)
        write_binary_map(writer, entity.reflected_binary, intern)
      end
    end

    private def self.read_v2_body(reader : Garnet::Reflect::BinaryReader, strings : Array(String),
                                  version : Int32) : self
      schema = CompiledScene.read_interned(reader, strings)
      scene = CompiledScene.read_interned(reader, strings)
      destroyed_count = reader.read_varuint.to_i32
      destroyed = Array(String).new(destroyed_count) { CompiledScene.read_interned(reader, strings) }
      metadata = CompiledScene.read_hash(reader, strings)
      resources = CompiledScene.read_hash(reader, strings)
      resources_binary = read_binary_map(reader, strings)
      entity_count = reader.read_varuint.to_i32
      entities = Array(SavedEntity).new(entity_count) { read_entity(reader, strings) }
      new(
        scene: scene,
        entities: entities,
        destroyed: destroyed,
        metadata: metadata,
        schema: schema,
        version: version,
        resources: resources,
        resources_binary: resources_binary
      )
    end

    private def self.read_binary_map(reader : Garnet::Reflect::BinaryReader,
                                     strings : Array(String)) : Hash(String, Bytes)
      count = reader.read_varuint.to_i32
      map = Hash(String, Bytes).new(initial_capacity: count)
      count.times do
        key = CompiledScene.read_interned(reader, strings)
        map[key] = reader.read_bytes.dup
      end
      map
    end

    private def self.read_entity(reader : Garnet::Reflect::BinaryReader, strings : Array(String)) : SavedEntity
      flags = reader.read_u8
      dynamic = (flags & 1_u8) != 0_u8
      guid = CompiledScene.read_interned(reader, strings)
      scene_node_id = (flags & 2_u8) != 0_u8 ? CompiledScene.read_interned(reader, strings) : nil
      prefab = (flags & 4_u8) != 0_u8 ? CompiledScene.read_interned(reader, strings) : nil
      states = CompiledScene.read_value_array(reader, strings)
      reflected = CompiledScene.read_hash(reader, strings)
      reflected_binary = read_binary_map(reader, strings)
      SavedEntity.new(guid, scene_node_id, prefab, dynamic, states, reflected, reflected_binary)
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
                   metadata : Hash(String, JSON::Any) = {} of String => JSON::Any,
                   binary_reflected : Bool = false) : WorldSaveData
      live_ids = Set(String).new
      entities = [] of SavedEntity

      world.query(PersistentId) do |entity, pid|
        next if entity.dead?
        raise Error.new("Duplicate PersistentId #{pid.guid}", code: "duplicate") unless live_ids.add?(pid.guid)
        node_id = entity[SceneNode]?.try(&.id)
        live_ids << node_id if node_id
        entities << build_saved_entity(world, entity, pid.guid, node_id, pid.prefab, !pid.scene_authored?, binary_reflected)
      end

      world.query(SceneNode) do |entity, link|
        next if entity.dead? || entity[PersistentId]?
        raise Error.new("Duplicate scene node ID #{link.id}", code: "duplicate") unless live_ids.add?(link.id)
        entities << build_saved_entity(world, entity, link.id, link.id, nil, false, binary_reflected)
      end

      resources, resources_bin = capture_world_resources(world, binary_reflected)
      destroyed = authored_ids.reject { |id| live_ids.includes?(id) }.to_a.sort!
      WorldSaveData.new(scene: scene, entities: entities, destroyed: destroyed,
        metadata: metadata.dup, resources: resources, resources_binary: resources_bin)
    end

    private def build_saved_entity(world : Garnet::World, entity : Garnet::Entity, guid : String,
                                   node_id : String?, prefab : String?, dynamic : Bool,
                                   binary_reflected : Bool) : SavedEntity
      states = capture_node_array(entity)
      if binary_reflected
        SavedEntity.new(guid, node_id, prefab, dynamic, states,
          reflected_binary: capture_reflected_components_binary(world, entity))
      else
        SavedEntity.new(guid, node_id, prefab, dynamic, states,
          reflected: capture_reflected_components(world, entity))
      end
    end

    private def capture_world_resources(world : Garnet::World, binary_reflected : Bool)
      if binary_reflected
        { {} of String => JSON::Any, capture_reflected_resources_binary(world) }
      else
        {capture_reflected_resources(world), {} of String => Bytes}
      end
    end

    # Captures a persistent world save directly to `GWS2` binary bytes, using
    # `Reflect::BinaryWriter` for reflected components and resources with zero
    # JSON serialization.
    def save_world_binary(world : Garnet::World, *, scene : String = "",
                          authored_ids : Enumerable(String) = [] of String,
                          metadata : Hash(String, JSON::Any) = {} of String => JSON::Any) : Bytes
      save_world(world, scene: scene, authored_ids: authored_ids, metadata: metadata, binary_reflected: true).to_binary
    end

    # Decodes a binary world save payload (`GWS2` or legacy `GWS1`) and restores
    # it onto *world*.
    def load_world_binary(world : Garnet::World, bytes : Bytes, *,
                          spawner : Proc(String?, String, Garnet::Entity)? = nil) : WorldRestoreReport
      load_world(world, WorldSaveData.from_binary(bytes), spawner: spawner)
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
        restore_reflected_components_binary(world, entity, saved.reflected_binary, skipped)
      end

      writes.each(&.call)
      resources_restored = restore_reflected_resources(world, data.resources, skipped)
      resources_restored += restore_reflected_resources_binary(world, data.resources_binary, skipped)
      WorldRestoreReport.new(restored_count, spawned_count, destroyed_count, skipped, resources_restored)
    end

    private def capture_reflected_components_binary(world : Garnet::World, entity : Garnet::Entity) : Hash(String, Bytes)
      saved = {} of String => Bytes
      world.each_reflected_component(entity) do |store|
        info = store.reflect_type_info? || next
        next unless info.fields.any?(&.save?)
        writer = Garnet::Reflect::BinaryWriter.new
        if store.reflect_write_binary(entity.handle.slot, writer, saved_only: true)
          saved[info.id] = writer.to_slice.dup
        end
      end
      saved
    end

    private def capture_reflected_resources_binary(world : Garnet::World) : Hash(String, Bytes)
      saved = {} of String => Bytes
      world.each_resource do |slot|
        info = slot.reflect_type_info? || next
        next unless info.fields.any?(&.save?)
        writer = Garnet::Reflect::BinaryWriter.new
        if slot.reflect_write_binary(writer, saved_only: true)
          saved[info.id] = writer.to_slice.dup
        end
      end
      saved
    end

    private def restore_reflected_components_binary(world : Garnet::World, entity : Garnet::Entity,
                                                    reflected : Hash(String, Bytes),
                                                    skipped : Array(String)) : Nil
      reflected.each do |reflect_id, payload|
        store = world.store_by_reflect_id?(reflect_id)
        if store && store.has?(entity.handle.slot)
          store.reflect_apply_binary(entity.handle.slot, Garnet::Reflect::BinaryReader.new(payload), world.revision + 1_u64)
        else
          skipped << "reflected:#{reflect_id}"
        end
      end
    end

    private def restore_reflected_resources_binary(world : Garnet::World,
                                                   resources : Hash(String, Bytes),
                                                   skipped : Array(String)) : Int32
      count = 0
      resources.each do |reflect_id, payload|
        if slot = world.resource_slot?(reflect_id)
          if slot.reflect_apply_binary(Garnet::Reflect::BinaryReader.new(payload))
            count += 1
          end
        else
          skipped << "resource:#{reflect_id}"
        end
      end
      count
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
