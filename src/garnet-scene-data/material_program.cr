require "base64"
require "digest/sha256"
require "./material_assets"

module Garnet::SceneData
  # A portable material program. The player only needs the compiled stages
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
      if canvas = result.canvas_slang
        return Digest::SHA256.hexdigest({inputs, result.render_defaults, canvas.gsub("\r\n", "\n").rstrip}.to_json)
      end
      # Keep the existing key for hand-written shaders.
      Digest::SHA256.hexdigest(result.render_defaults ? {inputs, result.render_defaults}.to_json : inputs.to_json)
    end

    # Bake the same metadata used to register the live program.
    def self.dump(result : MaterialGraphCompiler::CompileResult, registry : Registry) : String
      schema = MaterialAssets::PREFIX + result.id
      program, defaults = registry.material_programs[schema]
      dump(result, program, defaults, canvas: registry.material_canvases[schema]?, vertex: registry.material_vertices[schema]?)
    end

    def self.dump(result : MaterialGraphCompiler::CompileResult, program : G::Fragment3D, defaults : G::ShaderParameters?,
                  *, canvas : G::Fragment2D? = nil, vertex : G::Vertex3D? = nil) : String
      raise ArgumentError.new("Mismatched vertex program for #{result.id}") unless vertex.try(&.name) == result.vertex_entry
      raise ArgumentError.new("Missing canvas program for #{result.id}") if result.canvas_slang && !canvas
      dump(result.id, program, defaults, result.textures, canvas: canvas, vertex: vertex, animated: result.canvas_animated?,
        source_key: source_key(result), render_defaults: result.render_defaults)
    end

    private def self.encode(stage)
      {name: stage.name, spirv: Base64.strict_encode(stage.spirv),
       metal: stage.metal, metal_ios: stage.metal_ios, metal_function: stage.metal_function,
       glsl: stage.glsl, essl: stage.essl, hlsl: stage.hlsl}
    end

    def self.dump(id : String, program : G::Fragment3D, defaults : G::ShaderParameters?, textures = [] of MaterialGraphCompiler::ReflectedTexture,
                  *, source_key : String? = nil, render_defaults : MaterialRenderDefaults? = nil, canvas : G::Fragment2D? = nil, vertex : G::Vertex3D? = nil, animated : Bool = true) : String
      if vertex && (vertex.parameter_size != program.parameter_size || vertex.parameter_fields != program.parameter_fields)
        raise ArgumentError.new("Vertex and fragment parameters disagree for #{id}")
      end
      fields = program.parameter_fields.map do |field|
        {name: field.name, type: field.type, offset: field.offset, count: field.count, attributes: field.attributes}
      end
      encode(program).merge({version: vertex ? 2 : 1, vertex: vertex.try { |stage| encode(stage) }, id: id, source_key: source_key, render_defaults: render_defaults,
                             canvas: canvas.try { |fragment| encode(fragment).merge({animated: animated}) }, size: program.parameter_size,
                             textures: textures, fields: fields, defaults: Base64.strict_encode(defaults.try(&.bytes) || Bytes.empty)}).to_json
    end

    private def self.decode(data, kind = :fragment)
      Stage.new(data["name"].as_s, kind, Base64.decode(data["spirv"].as_s),
        data["metal"].as_s, data["metal_ios"].as_s, data["metal_function"].as_s,
        data["glsl"].as_s, data["essl"].as_s, data["hlsl"].as_s)
    end

    private def self.decode_fields(data, id, size)
      data["fields"].as_a.map do |item|
        count = item["count"].as_i?
        field = G::ShaderField.new(item["name"].as_s, item["type"].as_s, item["offset"].as_i, count,
          G::ShaderField::Attributes.from_json(item["attributes"].to_json))
        if field.elements > 4096 || field.offset > size || field.size > size - field.offset
          raise ArgumentError.new("Parameter #{field.name} falls outside the block in #{id}")
        end
        field
      end
    end

    private def self.decode_vertex(data, id, size, fields, version)
      return if version == 1
      raw = data["vertex"]?.try(&.as_h?) || raise ArgumentError.new("Missing vertex program for #{id}")
      G::Vertex3D.new(decode(raw, :vertex), size, fields, metal: nil, metal_ios: nil, glsl: nil, essl: nil, hlsl: nil)
    end

    def self.load(source : String, registry : Registry) : String
      data = JSON.parse(source)
      version = data["version"].as_i
      raise ArgumentError.new("Unsupported material program version") unless version.in?(1, 2)
      id = data["id"].as_s
      size = data["size"].as_i
      bytes = Base64.decode(data["defaults"].as_s)
      unless size == bytes.size && size <= 65536
        raise ArgumentError.new("Invalid parameter block size in #{id}")
      end
      stage = decode(data)
      fields = decode_fields(data, id, size)
      vertex = decode_vertex(data, id, size, fields, version)
      program = G::Fragment3D.new(stage, size, fields, metal: nil, metal_ios: nil, glsl: nil, essl: nil, hlsl: nil)
      defaults = G::ShaderParameters.new(Block.new(bytes)) if size > 0
      schema = MaterialAssets::PREFIX + id
      params = ShaderMaterials.schema(schema, program, defaults: defaults).fields
      textures = data["textures"].as_a.map do |tex|
        binding = tex["binding"].as_i
        raise ArgumentError.new("Unsupported sampler #{binding}") unless MaterialAssets::SAMPLERS.has_key?(binding)
        MaterialGraphCompiler::ReflectedTexture.new(tex["name"].as_s, binding, tex["default_asset"].as_s, tex["label"].as_s, tex["group"]?.try(&.as_s?) || "General")
      end
      if raw = data["render_defaults"]?
        render = MaterialRenderDefaults.from_json(raw.to_json) unless raw.raw.nil?
      end
      if raw = data["canvas"]?.try { |value| value.raw.nil? ? nil : value.as_h }
        # Pre-metadata bakes may use Time. Keep them moving.
        animated = raw["animated"]?.try(&.as_bool)
        raise ArgumentError.new("Invalid canvas sampler count") if textures.size > 1
        canvas = G::Fragment2D.new(decode(raw), size + 16, fields, metal: nil, metal_ios: nil, glsl: nil, essl: nil, hlsl: nil)
      end
      MaterialAssets.register_graph_schema(registry, id, params + textures.map(&.to_field), render_defaults: render)
      registry.material_samplers[schema] = textures
      registry.install_material_program(schema, {program, defaults}, canvas, vertex: vertex, animated: animated != false)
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
