module Garnet::SceneData
  # Compact binary representation of a validated scene document.
  #
  # Compiles authored JSON scene trees into a length-prefixed binary payload
  # (`GSC1`) with an interned string table and typed binary value tags so
  # runtime loading skips JSON lexing/parsing while remaining 100% compatible
  # with every registered `SceneData::Registry` component binding.
  class CompiledScene
    MAGIC   = 0x47534331_u32 # "GSC1"
    VERSION =          1_u16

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

    # Validates *source* against *registry* and compiles it to a `CompiledScene`.
    def self.compile(registry : Registry, source : String) : self
      tree = begin
        JSON.parse(source)
      rescue ex : JSON::ParseException
        raise Error.new("Invalid scene JSON: #{ex.message}", code: "invalid_json")
      end
      registry.build(tree)
      compile_tree(tree)
    end

    # Compiles an existing validated `Document` to a `CompiledScene`.
    def self.compile(document : Document) : self
      compile(document.registry, document.to_json)
    end

    # Compiles an already-parsed scene `JSON::Any` tree into compact binary.
    def self.compile_tree(tree : JSON::Any) : self
      strings = [] of String
      string_index = {} of String => Int32
      intern = ->(text : String) do
        if existing = string_index[text]?
          existing
        else
          idx = strings.size
          strings << text
          string_index[text] = idx
          idx
        end
      end

      node_count = count_nodes(tree)
      body_writer = Garnet::Reflect::BinaryWriter.new
      write_value(body_writer, tree, intern)
      body_bytes = body_writer.to_slice.dup

      writer = Garnet::Reflect::BinaryWriter.new
      writer.write_u32(MAGIC)
      writer.write_u16(VERSION)
      writer.write_varuint(node_count.to_u64)
      writer.write_varuint(strings.size.to_u64)
      strings.each { |text| writer.write_string(text) }
      writer.io.write(body_bytes)

      new(writer.to_slice.dup, strings.size, node_count)
    end

    # Validates and wraps a previously serialized `CompiledScene` byte buffer.
    def self.from_bytes(bytes : Bytes) : self
      reader = Garnet::Reflect::BinaryReader.new(bytes)
      magic = reader.read_u32
      raise Error.new("Invalid compiled scene magic", code: "invalid") unless magic == MAGIC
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

    # Decodes the compiled binary back into a `JSON::Any` scene tree without
    # JSON text parsing.
    def decode_tree : JSON::Any
      reader = Garnet::Reflect::BinaryReader.new(@bytes)
      magic = reader.read_u32
      raise Error.new("Invalid compiled scene magic", code: "invalid") unless magic == MAGIC
      version = reader.read_u16
      raise Error.new("Unsupported compiled scene version #{version}", code: "invalid") unless version == VERSION
      _node_count = reader.read_varuint
      string_count = reader.read_varuint.to_i32
      strings = Array(String).new(string_count) { reader.read_string }
      CompiledScene.read_value(reader, strings)
    end

    # Instantiates this compiled scene through *registry* into a detached
    # `Instance` ready for `world.adopt(instance.root)`.
    def instantiate(registry : Registry) : Instance
      registry.build(decode_tree)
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

    private def self.write_value(writer : Garnet::Reflect::BinaryWriter, value : JSON::Any, intern : Proc(String, Int32)) : Nil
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
        writer.write_varuint(intern.call(raw).to_u64)
      when Array(JSON::Any)
        writer.write_u8(TAG_ARRAY)
        writer.write_varuint(raw.size.to_u64)
        raw.each { |elem| write_value(writer, elem, intern) }
      when Hash(String, JSON::Any)
        writer.write_u8(TAG_OBJECT)
        writer.write_varuint(raw.size.to_u64)
        raw.each do |key, val|
          writer.write_varuint(intern.call(key).to_u64)
          write_value(writer, val, intern)
        end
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
      when TAG_ARRAY  then read_array(reader, strings)
      when TAG_OBJECT then read_object(reader, strings)
      else
        raise Error.new("Unknown compiled scene value tag #{tag}", code: "invalid")
      end
    end

    private def self.read_interned(reader : Garnet::Reflect::BinaryReader, strings : Array(String)) : String
      idx = reader.read_varuint.to_i32
      strings[idx]? || raise Error.new("Compiled scene string index #{idx} out of range", code: "invalid")
    end

    private def self.read_array(reader : Garnet::Reflect::BinaryReader, strings : Array(String)) : JSON::Any
      count = reader.read_varuint.to_i32
      items = Array(JSON::Any).new(count) { read_value(reader, strings) }
      JSON::Any.new(items)
    end

    private def self.read_object(reader : Garnet::Reflect::BinaryReader, strings : Array(String)) : JSON::Any
      count = reader.read_varuint.to_i32
      hash = Hash(String, JSON::Any).new(initial_capacity: count)
      count.times do
        key = read_interned(reader, strings)
        hash[key] = read_value(reader, strings)
      end
      JSON::Any.new(hash)
    end
  end
end
