module Garnet::SceneData
  # Compact binary representation of a validated scene document.
  #
  # `CompiledScene.compile(registry, source)` validates and plans the scene once
  # (resolving defaults and migrations) and emits a `GSC2` binary stream with an
  # interned string table. Reflected components are serialized directly through
  # `Reflect::BinaryWriter` so `#instantiate` constructs them with
  # `Reflect::BinaryReader` and zero `JSON::Any` DOM reconstruction; legacy
  # bindings encode compact typed binary value maps without JSON parsing.
  #
  # `CompiledScene.compile_tree` / `#decode_tree` retain the `GSC1` tree format
  # for registry-free serialization and backwards compatibility.
  class CompiledScene
    MAGIC    = 0x47534331_u32 # "GSC1"
    MAGIC_V2 = 0x47534332_u32 # "GSC2"
    VERSION  =          1_u16

    # :nodoc:
    COMP_VALUES = 0_u8
    # :nodoc:
    COMP_REFLECT_BINARY = 1_u8

    private TAG_NIL    = 0_u8
    private TAG_FALSE  = 1_u8
    private TAG_TRUE   = 2_u8
    private TAG_INT64  = 3_u8
    private TAG_FLOAT  = 4_u8
    private TAG_STRING = 5_u8
    private TAG_ARRAY  = 6_u8
    private TAG_OBJECT = 7_u8

    getter bytes : Bytes
    getter string_count : Int32
    getter node_count : Int32

    protected def initialize(@bytes : Bytes, @string_count : Int32, @node_count : Int32)
    end

    # Validates *source* against *registry* and compiles it to a `GSC2` `CompiledScene`.
    def self.compile(registry : Registry, source : String) : self
      tree = begin
        JSON.parse(source)
      rescue ex : JSON::ParseException
        raise Error.new("Invalid scene JSON: #{ex.message}", code: "invalid_json")
      end
      registry.compile_binary_scene(tree)
    end

    # Compiles an existing validated `Document` to a `CompiledScene`.
    def self.compile(document : Document) : self
      compile(document.registry, document.to_json)
    end

    # Compiles an already-parsed scene `JSON::Any` tree into compact `GSC1` binary.
    def self.compile_tree(tree : JSON::Any) : self
      strings = [] of String
      string_index = {} of String => Int32
      intern = build_interner(strings, string_index)

      node_count = count_nodes(tree)
      body_writer = Garnet::Reflect::BinaryWriter.new
      write_value(body_writer, tree, intern)
      body_bytes = body_writer.to_slice.dup

      writer = Garnet::Reflect::BinaryWriter.new
      writer.write_u32(MAGIC)
      writer.write_u16(VERSION)
      writer.write_varuint(node_count.to_u64)
      write_string_table(writer, strings)
      writer.io.write(body_bytes)

      new(writer.to_slice.dup, strings.size, node_count)
    end

    # Validates and wraps a previously serialized `CompiledScene` byte buffer.
    def self.from_bytes(bytes : Bytes) : self
      reader = Garnet::Reflect::BinaryReader.new(bytes)
      magic = reader.read_u32
      unless magic == MAGIC || magic == MAGIC_V2
        raise Error.new("Invalid compiled scene magic", code: "invalid")
      end
      version = reader.read_u16
      raise Error.new("Unsupported compiled scene version #{version}", code: "invalid") unless version == VERSION
      node_count = reader.read_varuint.to_i32
      string_count = reader.read_varuint.to_i32
      new(bytes.dup, string_count, node_count)
    end

    # Returns the serialized binary bytes.
    def to_bytes : Bytes
      @bytes
    end

    # Reports whether this compiled payload uses the direct `GSC2` planned binary format.
    def planned_binary? : Bool
      return false if @bytes.size < 4
      Garnet::Reflect::BinaryReader.new(@bytes).read_u32 == MAGIC_V2
    end

    # Decodes a `GSC1` compiled binary back into a `JSON::Any` scene tree without
    # JSON text parsing.
    def decode_tree : JSON::Any
      reader = Garnet::Reflect::BinaryReader.new(@bytes)
      magic = reader.read_u32
      raise Error.new("Invalid compiled scene magic", code: "invalid") unless magic == MAGIC
      version = reader.read_u16
      raise Error.new("Unsupported compiled scene version #{version}", code: "invalid") unless version == VERSION
      _node_count = reader.read_varuint
      strings = CompiledScene.read_string_table(reader)
      CompiledScene.read_value(reader, strings)
    end

    # Instantiates this compiled scene through *registry* into a detached
    # `Instance` ready for `world.adopt(instance.root)`.
    def instantiate(registry : Registry) : Instance
      if planned_binary?
        registry.instantiate_binary_scene(@bytes)
      else
        registry.build(decode_tree)
      end
    end

    protected def self.build_interner(strings : Array(String), string_index : Hash(String, Int32)) : Proc(String, Int32)
      ->(text : String) do
        if existing = string_index[text]?
          existing
        else
          idx = strings.size
          strings << text
          string_index[text] = idx
          idx
        end
      end
    end

    protected def self.write_string_table(writer : Garnet::Reflect::BinaryWriter, strings : Array(String)) : Nil
      writer.write_varuint(strings.size.to_u64)
      strings.each { |text| writer.write_string(text) }
    end

    protected def self.read_string_table(reader : Garnet::Reflect::BinaryReader) : Array(String)
      string_count = reader.read_varuint.to_i32
      Array(String).new(string_count) { reader.read_string }
    end

    protected def self.write_interned(writer : Garnet::Reflect::BinaryWriter, text : String,
                                      intern : Proc(String, Int32)) : Nil
      writer.write_varuint(intern.call(text).to_u64)
    end

    protected def self.read_interned(reader : Garnet::Reflect::BinaryReader, strings : Array(String)) : String
      idx = reader.read_varuint.to_i32
      strings[idx]? || raise Error.new("Compiled binary string index #{idx} out of range", code: "invalid")
    end

    protected def self.write_hash(writer : Garnet::Reflect::BinaryWriter, hash : Hash(String, JSON::Any),
                                  intern : Proc(String, Int32)) : Nil
      writer.write_varuint(hash.size.to_u64)
      hash.each do |key, val|
        write_interned(writer, key, intern)
        write_value(writer, val, intern)
      end
    end

    protected def self.read_hash(reader : Garnet::Reflect::BinaryReader,
                                 strings : Array(String)) : Hash(String, JSON::Any)
      count = reader.read_varuint.to_i32
      hash = Hash(String, JSON::Any).new(initial_capacity: count)
      count.times do
        key = read_interned(reader, strings)
        hash[key] = read_value(reader, strings)
      end
      hash
    end

    protected def self.write_value_array(writer : Garnet::Reflect::BinaryWriter, items : Array(JSON::Any),
                                         intern : Proc(String, Int32)) : Nil
      writer.write_varuint(items.size.to_u64)
      items.each { |elem| write_value(writer, elem, intern) }
    end

    protected def self.read_value_array(reader : Garnet::Reflect::BinaryReader,
                                        strings : Array(String)) : Array(JSON::Any)
      count = reader.read_varuint.to_i32
      Array(JSON::Any).new(count) { read_value(reader, strings) }
    end

    protected def self.write_value(writer : Garnet::Reflect::BinaryWriter, value : JSON::Any,
                                   intern : Proc(String, Int32)) : Nil
      raw = value.raw
      case raw
      when Nil
        writer.write_u8(TAG_NIL)
      when Bool
        writer.write_u8(raw ? TAG_TRUE : TAG_FALSE)
      when Int64
        writer.write_u8(TAG_INT64)
        writer.write_varint(raw)
      when Float64
        writer.write_u8(TAG_FLOAT)
        writer.write_f64(raw)
      when String
        writer.write_u8(TAG_STRING)
        write_interned(writer, raw, intern)
      when Array(JSON::Any)
        writer.write_u8(TAG_ARRAY)
        write_value_array(writer, raw, intern)
      when Hash(String, JSON::Any)
        writer.write_u8(TAG_OBJECT)
        write_hash(writer, raw, intern)
      end
    end

    protected def self.read_value(reader : Garnet::Reflect::BinaryReader, strings : Array(String)) : JSON::Any
      tag = reader.read_u8
      case tag
      when TAG_NIL    then JSON::Any.new(nil)
      when TAG_FALSE  then JSON::Any.new(false)
      when TAG_TRUE   then JSON::Any.new(true)
      when TAG_INT64  then JSON::Any.new(reader.read_varint)
      when TAG_FLOAT  then JSON::Any.new(reader.read_f64)
      when TAG_STRING then JSON::Any.new(read_interned(reader, strings))
      when TAG_ARRAY  then JSON::Any.new(read_value_array(reader, strings))
      when TAG_OBJECT then JSON::Any.new(read_hash(reader, strings))
      else
        raise Error.new("Unknown compiled scene value tag #{tag}", code: "invalid")
      end
    end

    private def self.count_nodes(tree : JSON::Any) : Int32
      root = tree.as_h? || return 0
      if entities = root["entities"]?.try(&.as_a?)
        entities.size
      elsif root.has_key?("root")
        count_tree_node(root["root"])
      else
        1
      end
    end

    private def self.count_tree_node(node : JSON::Any) : Int32
      obj = node.as_h? || return 0
      total = 1
      if children = obj["children"]?.try(&.as_a?)
        children.each { |child| total += count_tree_node(child) }
      end
      total
    end
  end

  class Registry
    # Plans *tree* once and compiles every node and component directly into a
    # `GSC2` `CompiledScene`, using `Reflect::BinaryWriter` for reflected
    # components and compact binary values for legacy bindings.
    protected def compile_binary_scene(tree : JSON::Any) : CompiledScene
      candidate = plan(tree)
      strings = [] of String
      string_index = {} of String => Int32
      intern = CompiledScene.build_interner(strings, string_index)
      body_writer = Garnet::Reflect::BinaryWriter.new
      body_writer.write_varuint(candidate.drafts.size.to_u64)

      candidate.drafts.each do |draft|
        write_planned_node(body_writer, draft, candidate.entities, intern)
      end

      body_bytes = body_writer.to_slice.dup
      writer = Garnet::Reflect::BinaryWriter.new
      writer.write_u32(CompiledScene::MAGIC_V2)
      writer.write_u16(CompiledScene::VERSION)
      writer.write_varuint(candidate.drafts.size.to_u64)
      CompiledScene.write_string_table(writer, strings)
      writer.io.write(body_bytes)
      CompiledScene.new(writer.to_slice.dup, strings.size, candidate.drafts.size)
    end

    # Instantiates a `GSC2` compiled scene binary directly into a detached
    # `Instance` without JSON parsing or intermediate scene DOM construction.
    protected def instantiate_binary_scene(bytes : Bytes) : Instance
      reader = Garnet::Reflect::BinaryReader.new(bytes)
      magic = reader.read_u32
      raise Error.new("Invalid compiled scene magic", code: "invalid") unless magic == CompiledScene::MAGIC_V2
      version = reader.read_u16
      raise Error.new("Unsupported compiled scene version #{version}", code: "invalid") unless version == CompiledScene::VERSION
      _header_nodes = reader.read_varuint
      strings = CompiledScene.read_string_table(reader)
      node_count = reader.read_varuint.to_i32
      raise Error.new("Compiled scene contains no nodes", code: "invalid") if node_count <= 0

      serial = Instance.next_serial
      entities = Hash(String, Garnet::Entity).new(initial_capacity: node_count)
      shapes = Array(NodeShape).new(node_count)
      values = ComponentValues.new
      pending_nodes = Array(Tuple(Garnet::Entity, NodeShape, Bool, Array(Tuple(String, UInt8, Bytes?, Values?)))).new(node_count)

      node_count.times do
        node_tuple = read_planned_node(reader, strings)
        entity = Garnet::Entity.new
        id = node_tuple[0]
        entities[id] = entity
        shape = {id, node_tuple[1], node_tuple[2]}
        shapes << shape
        pending_nodes << {entity, shape, node_tuple[3], node_tuple[4]}
      end

      link_and_populate_binary_nodes(pending_nodes, entities, values, serial)
      Instance.new(pending_nodes.first[0], entities, shapes, values, serial)
    end

    private def write_planned_node(writer : Garnet::Reflect::BinaryWriter, draft : NodePlan,
                                   entities : Hash(String, Garnet::Entity),
                                   intern : Proc(String, Int32)) : Nil
      id, parent_id, factory_name = draft.shape
      flags = 0_u8
      flags |= 1_u8 if draft.active
      flags |= 2_u8 if parent_id
      flags |= 4_u8 if factory_name
      writer.write_u8(flags)
      CompiledScene.write_interned(writer, id, intern)
      CompiledScene.write_interned(writer, parent_id, intern) if parent_id
      CompiledScene.write_interned(writer, factory_name, intern) if factory_name

      writer.write_varuint(draft.initializers.size.to_u64)
      draft.initializers.each do |entry|
        write_planned_component(writer, entry, entities, intern)
      end
    end

    private def write_planned_component(writer : Garnet::Reflect::BinaryWriter, entry : Initialization,
                                        entities : Hash(String, Garnet::Entity),
                                        intern : Proc(String, Int32)) : Nil
      CompiledScene.write_interned(writer, entry.registration.schema.id, intern)
      if (binary_encoder = entry.registration.write_binary) && entry.references.empty?
        comp_writer = Garnet::Reflect::BinaryWriter.new
        props = Properties.new(entry.values, entities, self, entry.location)
        binary_encoder.call(props, comp_writer)
        writer.write_u8(CompiledScene::COMP_REFLECT_BINARY)
        writer.write_bytes(comp_writer.to_slice)
      else
        writer.write_u8(CompiledScene::COMP_VALUES)
        CompiledScene.write_hash(writer, entry.values, intern)
      end
    end

    private def read_planned_node(reader : Garnet::Reflect::BinaryReader, strings : Array(String))
      flags = reader.read_u8
      active = (flags & 1_u8) != 0_u8
      id = CompiledScene.read_interned(reader, strings)
      parent_id = (flags & 2_u8) != 0_u8 ? CompiledScene.read_interned(reader, strings) : nil
      factory_name = (flags & 4_u8) != 0_u8 ? CompiledScene.read_interned(reader, strings) : nil
      comp_count = reader.read_varuint.to_i32
      comps = Array(Tuple(String, UInt8, Bytes?, Values?)).new(comp_count) do
        type_id = CompiledScene.read_interned(reader, strings)
        mode = reader.read_u8
        if mode == CompiledScene::COMP_REFLECT_BINARY
          {type_id, mode, reader.read_bytes.dup, nil}
        elsif mode == CompiledScene::COMP_VALUES
          {type_id, mode, nil, CompiledScene.read_hash(reader, strings)}
        else
          raise Error.new("Unknown compiled component mode #{mode}", code: "invalid")
        end
      end
      {id, parent_id, factory_name, active, comps}
    end

    private def link_and_populate_binary_nodes(
      nodes : Array(Tuple(Garnet::Entity, NodeShape, Bool, Array(Tuple(String, UInt8, Bytes?, Values?)))),
      entities : Hash(String, Garnet::Entity),
      values : ComponentValues,
      serial : UInt64,
    ) : Nil
      nodes.each do |entity, shape, _, _|
        if parent_id = shape[1]
          entities[parent_id] << entity
        end
        entity << SceneNode.new(shape[0], serial)
      end
      nodes.each do |entity, shape, _, _|
        if factory_name = shape[2]
          factory = @factories[factory_name]? ||
                    raise Error.new("Unknown scene factory #{factory_name}", code: "unknown_factory")
          factory.call(entity)
        end
      end
      nodes.each do |entity, shape, active, comps|
        attach_binary_components(entity, shape[0], comps, entities, values)
        entity << Garnet::Disabled.new unless active
      end
    end

    private def attach_binary_components(
      entity : Garnet::Entity,
      node_id : String,
      comps : Array(Tuple(String, UInt8, Bytes?, Values?)),
      entities : Hash(String, Garnet::Entity),
      values : ComponentValues,
    ) : Nil
      comps.each do |type_id, mode, raw_bytes, raw_values|
        reg = @components[type_id]? ||
              raise Error.new("Unknown component #{type_id} in compiled scene", code: "unknown_component")
        if mode == CompiledScene::COMP_REFLECT_BINARY && raw_bytes && (decoder = reg.make_binary)
          entity << decoder.call(Garnet::Reflect::BinaryReader.new(raw_bytes))
        elsif raw_values
          values[{node_id, type_id}] = raw_values
          entity << reg.make.call(Properties.new(raw_values, entities, self, "#{node_id}.#{type_id}"))
        else
          raise Error.new("Missing binary decoder for reflected component #{type_id}", code: "invalid")
        end
      end
    end
  end
end
