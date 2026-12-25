require "base64"
require "digest/sha256"
require "./material_assets"

module Garnet::SceneData
  # A portable fragment program. The player only needs the compiled stages
  # and reflected uniform layout, never a compiler or the source workspace.
  module MaterialProgram
    KIND      = "material_program"
    EXTENSION = ".matprog.json"
    private alias G = Garnet::Graphics
    private record Stage, name : String, stage : Symbol, spirv : Bytes, metal : String,
      metal_ios : String, metal_function : String, glsl : String, essl : String, hlsl : String
    private record Block, bytes : Bytes

    # Hash the expanded compiler inputs, including instance defaults that
    # may never appear in Slang. Node positions and driver results are irrelevant.
    def self.source_key(result : MaterialGraphCompiler::CompileResult) : String
      source = result.slang.gsub("\r\n", "\n").rstrip
      inputs = {result.id, result.domain, result.entry_point, source, result.uniforms, result.textures}
      # Keep the existing key for hand-written shaders.
      Digest::SHA256.hexdigest(result.render_defaults ? {inputs, result.render_defaults}.to_json : inputs.to_json)
    end

    # Bake the same metadata used to register the live program.
    def self.dump(result : MaterialGraphCompiler::CompileResult, program : G::Fragment3D, defaults : G::ShaderParameters?) : String
      dump(result.id, program, defaults, result.textures,
        source_key: source_key(result), render_defaults: result.render_defaults)
    end

    def self.dump(id : String, program : G::Fragment3D, defaults : G::ShaderParameters?, textures = [] of MaterialGraphCompiler::ReflectedTexture,
                  *, source_key : String? = nil, render_defaults : MaterialRenderDefaults? = nil) : String
      fields = program.parameter_fields.map do |field|
        {name: field.name, type: field.type, offset: field.offset, count: field.count, attributes: field.attributes}
      end
      {version: 1, id: id, source_key: source_key, render_defaults: render_defaults, name: program.name, spirv: Base64.strict_encode(program.spirv),
       metal: program.metal, metal_ios: program.metal_ios, metal_function: program.metal_function,
       glsl: program.glsl, essl: program.essl, hlsl: program.hlsl, size: program.parameter_size,
       textures: textures, fields: fields, defaults: Base64.strict_encode(defaults.try(&.bytes) || Bytes.empty)}.to_json
    end

    def self.load(source : String, registry : Registry) : String
      data = JSON.parse(source)
      raise ArgumentError.new("Unsupported material program version") unless data["version"].as_i == 1
      id = data["id"].as_s
      size = data["size"].as_i
      bytes = Base64.decode(data["defaults"].as_s)
      unless size == bytes.size && size <= 65536
        raise ArgumentError.new("Invalid parameter block size in #{id}")
      end
      stage = Stage.new(data["name"].as_s, :fragment, Base64.decode(data["spirv"].as_s),
        data["metal"].as_s, data["metal_ios"].as_s, data["metal_function"].as_s,
        data["glsl"].as_s, data["essl"].as_s, data["hlsl"].as_s)
      fields = data["fields"].as_a.map do |item|
        count = item["count"].as_i?
        field = G::ShaderField.new(item["name"].as_s, item["type"].as_s, item["offset"].as_i, count,
          G::ShaderField::Attributes.from_json(item["attributes"].to_json))
        if field.elements > 4096 || field.offset > size || field.size > size - field.offset
          raise ArgumentError.new("Parameter #{field.name} falls outside the block in #{id}")
        end
        field
      end
      program = G::Fragment3D.new(stage, size, fields, metal: nil, metal_ios: nil, glsl: nil, essl: nil, hlsl: nil)
      defaults = G::ShaderParameters.new(Block.new(bytes)) if size > 0
      schema = MaterialAssets::PREFIX + id
      params = ShaderMaterials.schema(schema, program, defaults: defaults).fields
      textures = data["textures"].as_a.map do |tex|
        binding = tex["binding"].as_i
        raise ArgumentError.new("Unsupported sampler #{binding}") unless MaterialAssets::SAMPLERS.has_key?(binding)
        MaterialGraphCompiler::ReflectedTexture.new(tex["name"].as_s, binding, tex["default_asset"].as_s, tex["label"].as_s)
      end
      if raw = data["render_defaults"]?
        render = MaterialRenderDefaults.from_json(raw.to_json) unless raw.raw.nil?
      end
      MaterialAssets.register_graph_schema(registry, id, params + textures.map(&.to_field), render_defaults: render)
      registry.material_samplers[schema] = textures
      registry.material_programs[schema] = {program, defaults}
      registry.material_bakes[id] = data["source_key"]?.try(&.as_s?)
      schema
    end
  end

  class Registry
    # The last disk bake is separate from the last successful live preview.
    # Older compiler-free programs can still be loaded without a source key.
    getter material_bakes = {} of String => String?
  end

  class MaterialProgramImporter < Content::Importer
    def kind : String
      MaterialProgram::KIND
    end

    def extensions : Array(String)
      [MaterialProgram::EXTENSION]
    end

    def import(source : Content::Source, settings : JSON::Any, output : IO) : Nil
      text = source.open(&.gets_to_end)
      MaterialProgram.load(text, Registry.new)
      output << text
    end
  end
end
