require "base64"
require "garnet-content"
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
      active = stage_key(result)
      alternate = result.alternate || return active
      second = stage_key(alternate)
      low, high = result.quality == "low" ? {active, second} : {second, active}
      pair_key(low, high, result.mobile_quality)
    end

    private def self.pair_key(low, high, mobile)
      Content.sha256({low, high, mobile}.to_json)
    end

    def self.stage_key(result : MaterialGraphCompiler::CompileResult) : String
      source = result.slang.gsub("\r\n", "\n").rstrip
      inputs = {result.id, result.domain, result.entry_point, source, result.uniforms, result.texture_fields}
      if result.reads_scene_color? || result.reads_scene_depth?
        return Content.sha256({inputs, result.render_defaults, result.canvas_slang.try(&.gsub("\r\n", "\n").rstrip),
                               result.reads_scene_color?, result.reads_scene_depth?}.to_json)
      end
      if canvas = result.canvas_slang
        return Content.sha256({inputs, result.render_defaults, canvas.gsub("\r\n", "\n").rstrip}.to_json)
      end
      # Keep the existing key for hand-written shaders.
      Content.sha256(result.render_defaults ? {inputs, result.render_defaults}.to_json : inputs.to_json)
    end

    # Bake the same metadata used to register the live program.
    def self.dump(result : MaterialGraphCompiler::CompileResult, registry : Registry, *, alternate : Registry? = nil) : String
      other = result.alternate || return dump_stage(result, registry)
      second = alternate || raise ArgumentError.new("Missing second quality tier for #{result.id}")
      active = JSON.parse(dump_stage(result, registry))
      opposite = JSON.parse(dump_stage(other, second))
      low, high = result.quality == "low" ? {active, opposite} : {opposite, active}
      bundle = {version: 3, id: result.id, source_key: source_key(result), mobile_quality: result.mobile_quality, low: low, high: high}
      # Reject incompatible programs before the editor replaces a working bake.
      content = bundle.to_json
      decode_tiers(JSON.parse(content))
      content
    end

    private def self.dump_stage(result, registry) : String
      schema = MaterialAssets::PREFIX + result.id
      program, defaults = registry.material_programs[schema]
      dump_stage(result, program, defaults, canvas: registry.material_canvases[schema]?, vertex: registry.material_vertices[schema]?)
    end

    def self.dump(result : MaterialGraphCompiler::CompileResult, program : G::Fragment3D, defaults : G::ShaderParameters?,
                  *, canvas : G::Fragment2D? = nil, vertex : G::Vertex3D? = nil) : String
      raise ArgumentError.new("Both quality tiers are required for #{result.id}") if result.alternate
      dump_stage(result, program, defaults, canvas: canvas, vertex: vertex)
    end

    private def self.dump_stage(result, program, defaults, *, canvas, vertex)
      raise ArgumentError.new("Mismatched vertex program for #{result.id}") unless vertex.try(&.name) == result.vertex_entry
      raise ArgumentError.new("Missing canvas program for #{result.id}") if result.canvas_slang && !canvas
      dump(result.id, program, defaults, result.textures, inactive_textures: result.inactive_textures, canvas: canvas, vertex: vertex, animated: result.canvas_animated?,
        source_key: stage_key(result), render_defaults: result.render_defaults)
    end

    private def self.encode(stage)
      {name: stage.name, spirv: Base64.strict_encode(stage.spirv),
       metal: stage.metal, metal_ios: stage.metal_ios, metal_function: stage.metal_function,
       glsl: stage.glsl, essl: stage.essl, hlsl: stage.hlsl}
    end

    def self.dump(id : String, program : G::Fragment3D, defaults : G::ShaderParameters?, textures = [] of MaterialGraphCompiler::ReflectedTexture,
                  *, inactive_textures = [] of MaterialGraphCompiler::ReflectedTexture, source_key : String? = nil, render_defaults : MaterialRenderDefaults? = nil, canvas : G::Fragment2D? = nil, vertex : G::Vertex3D? = nil, animated : Bool = true) : String
      if vertex && (vertex.parameter_size != program.parameter_size || vertex.parameter_fields != program.parameter_fields)
        raise ArgumentError.new("Vertex and fragment parameters disagree for #{id}")
      end
      fields = program.parameter_fields.map do |field|
        {name: field.name, type: field.type, offset: field.offset, count: field.count, attributes: field.attributes}
      end
      encode(program).merge({version: vertex ? 2 : 1, vertex: vertex.try { |stage| encode(stage) }, id: id, source_key: source_key, render_defaults: render_defaults,
                             reads_scene_color: program.reads_scene_color?, reads_scene_depth: program.reads_scene_depth?,
                             canvas: canvas.try { |fragment| encode(fragment).merge({animated: animated}) }, size: program.parameter_size,
                             textures: textures, inactive_textures: inactive_textures, fields: fields, defaults: Base64.strict_encode(defaults.try(&.bytes) || Bytes.empty)}).to_json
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

    record Variant, id : String, program : G::Fragment3D, defaults : G::ShaderParameters?,
      textures : Array(MaterialGraphCompiler::ReflectedTexture), inactive_textures : Array(MaterialGraphCompiler::ReflectedTexture), render : MaterialRenderDefaults?,
      canvas : G::Fragment2D?, vertex : G::Vertex3D?, animated : Bool, key : String? do
      def texture_fields
        textures + inactive_textures
      end

      def install(registry, schema)
        registry.material_samplers[schema] = textures
        registry.install_material_program(schema, {program, defaults}, canvas, vertex: vertex, animated: animated)
      end
    end

    record Tiers, low : Variant, high : Variant, mobile : String do
      def select(quality)
        quality == "low" || (quality == "mobile" && mobile == "low") ? low : high
      end
    end

    private def self.decode_tiers(data)
      low = decode_variant(data["low"])
      high = decode_variant(data["high"])
      mobile = data["mobile_quality"].as_s
      unless low.id == high.id && low.id == data["id"].as_s && mobile.in?("low", "high") &&
             low.key && high.key && pair_key(low.key, high.key, mobile) == data["source_key"].as_s
        raise ArgumentError.new("Invalid material quality bundle")
      end
      unless low.render == high.render && low.defaults.try(&.bytes) == high.defaults.try(&.bytes) &&
             low.program.parameter_fields == high.program.parameter_fields &&
             low.program.parameter_size == high.program.parameter_size && low.canvas.nil? == high.canvas.nil?
        raise ArgumentError.new("Material quality layouts disagree for #{high.id}")
      end
      Tiers.new(low, high, mobile)
    end

    def self.load(source : String, registry : Registry) : String
      data = JSON.parse(source)
      if data["version"].as_i == 3
        tiers = decode_tiers(data)
        active = tiers.select(registry.material_quality)
        textures = (tiers.high.texture_fields + tiers.low.texture_fields).uniq(&.name)
      else
        active = decode_variant(data)
        textures = active.texture_fields
      end
      schema = MaterialAssets::PREFIX + active.id
      params = ShaderMaterials.schema(schema, active.program, defaults: active.defaults).fields
      # The trailing per-draw field is reflected for the renderer. Keep it
      # out of reloaded instance schemas, just as in the live graph.
      if (tail = active.program.parameter_fields.last?) && draw_input?(tail)
        params.pop
      end
      MaterialAssets.register_graph_schema(registry, active.id, params + textures.map(&.to_field), render_defaults: active.render)
      if tiers
        registry.material_tiers[schema] = tiers
      else
        registry.material_tiers.delete(schema)
      end
      active.install(registry, schema)
      registry.material_bakes[active.id] = data["source_key"]?.try(&.as_s?)
      schema
    end

    private def self.draw_input?(field)
      return false if field.attributes.has_key?("Group") || field.type != "float4"
      case field.name
      when Garnet::Scene::Components::SkyMaterial3D::FIELD                                        then field.count == 3
      when Garnet::Scene::TerrainSurface::FIELD, Garnet::Scene::MaterialLibrary3D::PARTICLE_FIELD then field.count.nil?
      when Garnet::Scene::MaterialLibrary3D::PROJECTOR_FIELD                                      then field.count == Garnet::Scene::MaterialLibrary3D::PROJECTOR_VECTORS
      else                                                                                             false
      end
    end

    private def self.decode_textures(entries, *, inactive = false)
      entries.map do |tex|
        binding = tex["binding"].as_i
        valid = inactive ? binding == -1 : MaterialAssets::SAMPLERS.has_key?(binding)
        raise ArgumentError.new("Unsupported sampler #{binding}") unless valid
        MaterialGraphCompiler::ReflectedTexture.new(tex["name"].as_s, binding, tex["default_asset"].as_s,
          tex["label"].as_s, tex["group"]?.try(&.as_s?) || "General", tex["linear"]?.try(&.as_bool))
      end
    end

    private def self.decode_fragment(data, stage, size, fields)
      G::Fragment3D.new(stage, size, fields, metal: nil, metal_ios: nil, glsl: nil, essl: nil, hlsl: nil,
        reads_scene_color: data["reads_scene_color"]?.try(&.as_bool) || false,
        reads_scene_depth: data["reads_scene_depth"]?.try(&.as_bool) || false)
    end

    private def self.active_textures(data, program, id)
      textures = decode_textures(data["textures"].as_a)
      if program.reads_scene_color? && textures.any?(&.binding.==(6))
        raise ArgumentError.new("Scene Color conflicts with texture binding 6 in #{id}")
      end
      textures
    end

    private def self.decode_variant(data) : Variant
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
      program = decode_fragment(data, stage, size, fields)
      defaults = G::ShaderParameters.new(Block.new(bytes)) if size > 0
      textures = active_textures(data, program, id)
      inactive = decode_textures(data["inactive_textures"]?.try(&.as_a) || [] of JSON::Any, inactive: true)
      if raw = data["render_defaults"]?
        render = MaterialRenderDefaults.from_json(raw.to_json) unless raw.raw.nil?
      end
      if raw = data["canvas"]?.try { |value| value.raw.nil? ? nil : value.as_h }
        # Pre-metadata bakes may use Time. Keep them moving.
        animated = raw["animated"]?.try(&.as_bool)
        raise ArgumentError.new("Invalid canvas sampler count") if textures.size > 1
        canvas = G::Fragment2D.new(decode(raw), size + 16, fields, metal: nil, metal_ios: nil, glsl: nil, essl: nil, hlsl: nil)
      end
      Variant.new(id, program, defaults, textures, inactive, render, canvas, vertex, animated != false, data["source_key"]?.try(&.as_s?))
    end
  end

  class Registry
    getter material_tiers = {} of String => MaterialProgram::Tiers
    getter material_quality : String = {% if flag?(:ios) || flag?(:android) %} "mobile" {% else %} "desktop" {% end %}

    def material_quality=(quality : String)
      raise ArgumentError.new("Unknown material quality #{quality}") unless quality.in?("desktop", "mobile", "low", "high")
      @material_quality = quality
      @material_tiers.each { |schema, tiers| tiers.select(quality).install(self, schema) }
    end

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
