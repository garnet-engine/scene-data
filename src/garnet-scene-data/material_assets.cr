require "compress/zlib"
require "digest/crc32"
require "garnet-scene"
require "./shader_materials"
require "./material_graph_preview"
require "./material_preview_maps"

module Garnet::SceneData
  # Material assets: shared `Graphics::Material3D`s stored as data assets
  # (see `DataDocument`) of kind `"material"`, used through the
  # `garnet.material3d` component (`Scene::Components::MaterialRef3D`).
  #
  # A material is one record of a material schema:
  # - `garnet.material_asset` is the standard PBR material (tint, texture,
  #   UV sets, alpha, cutoff, unlit, double sided, casts shadows, plus full
  #   `PhysicalMaterial3D` fields: metallic, roughness, emission, normal,
  #   ORM, occlusion and emissive maps);
  # - `garnet.material_asset.<program>` adds the parameters a fragment
  #   program or material graph reflects from Slang (see `ShaderMaterials`),
  #   registered with `MaterialAssets.register_program` or
  #   `MaterialAssets.register_graph_schema`.
  #
  # ```json
  # {"version": 1, "schema": "garnet.material_asset", "schema_version": 1,
  #  "value": {"tint": [0.55, 0.36, 0.2, 1], "metallic": 0.2, "roughness": 0.4}}
  # ```
  #
  # A material whose `base` names another is an instance: it stores only
  # the values it overrides, and inherits the rest from its base, which
  # must use the same schema.
  module MaterialAssets
    alias G = Garnet::Graphics

    # The asset kind of material assets.
    KIND = "material"
    # The standard material schema.
    STANDARD = "garnet.material_asset"
    # The prefix of program and material graph schemas.
    PREFIX = "garnet.material_asset."
    # Alpha modes by their stored names.
    ALPHA = {"opaque" => G::Alpha3D::Opaque, "cutout" => G::Alpha3D::Cutout,
             "blend" => G::Alpha3D::Blend, "additive" => G::Alpha3D::Additive}

    # Built-in preview shapes.
    SAMPLERS = {
      0 => {"base", "texture"}, 6 => {"emissiveMap", "emissive_map"},
      3 => {"metallicRoughnessMap", "orm_map"}, 4 => {"normalMap", "normal_map"}, 5 => {"occlusionMap", "occlusion_map"},
    }

    PREVIEW_SHAPES = {:sphere, :cube, :plane, :quad, :cylinder}

    # Built-in preview lighting rigs.
    LIGHTING_RIGS = {:studio, :outdoor_sun, :dusk, :unlit}

    # Built-in preview debug views.
    DEBUG_VIEWS = {:lit, :albedo, :normals, :roughness, :metallic, :uvs, :occlusion, :emission, :complexity}

    # Wraps an image decoder so data maps (normal, ORM, occlusion) are always
    # read in linear color space, matching `PhysicalMaterial3D` requirements.
    private class LinearColorSpaceDecoder < G::ImageDecoder
      def initialize(@inner : G::ImageDecoder)
      end

      def info(io : IO) : G::ImageInfo
        base = @inner.info(io)
        G::ImageInfo.new(base.width, base.height, base.row_stride, G::ColorSpace::Linear, base.alpha_mode, format: base.format)
      end

      def decode(io : IO) : G::Image
        img = @inner.decode(io)
        return img if img.color_space.linear?
        G::Image.new(img.width, img.height, img.bytes, img.row_stride, G::ColorSpace::Linear, img.alpha_mode)
      end
    end

    # The settings every material schema has, including full `PhysicalMaterial3D` PBR fields.
    def self.common_fields(render : MaterialRenderDefaults = MaterialRenderDefaults.new) : Array(Field)
      max_uv = (G::Mesh3D::MAX_UV_SETS - 1).to_f64
      [
        Field.asset("base", KIND, required: false, label: "Base material"),
        Field.color("tint", required: false, default: JSON.parse("[1, 1, 1, 1]"), label: "Tint"),
        Field.asset("texture", "texture", required: false, label: "Texture"),
        Field.new("uv_set", :number, false, 0.0, max_uv, default: JSON::Any.new(0_i64),
          label: "Texture UV set").describe(step: 1,
          doc: "The mesh UV set the texture samples: 0 for the primary UVs, 1-3 for TEXCOORD_1-3. Meshes without it use set 0."),
        Field.choice("alpha", ALPHA.keys, required: false, default: JSON::Any.new(render.alpha), label: "Alpha"),
        Field.new("cutoff", :number, false, 0.0, 1.0, default: JSON::Any.new(0.5), label: "Alpha cutoff"),
        Field.new("unlit", :boolean, false, default: JSON::Any.new(render.unlit), label: "Unlit"),
        Field.new("double_sided", :boolean, false, default: JSON::Any.new(render.double_sided), label: "Double sided"),
        Field.new("casts_shadow", :boolean, false, default: JSON::Any.new(render.casts_shadow), label: "Casts shadows"),
      ] + pbr_fields(max_uv)
    end

    # The `PhysicalMaterial3D` PBR fields exposed on standard and program materials.
    def self.pbr_fields(max_uv : Float64 = (G::Mesh3D::MAX_UV_SETS - 1).to_f64) : Array(Field)
      [
        Field.new("metallic", :number, false, 0.0, 1.0, default: JSON::Any.new(0.0), label: "Metallic")
          .describe(step: 0.01, doc: "Metalness factor (0 = dielectric, 1 = metal)."),
        Field.new("roughness", :number, false, 0.0, 1.0, default: JSON::Any.new(0.5), label: "Roughness")
          .describe(step: 0.01, doc: "Surface microfacet roughness (0 = mirror smooth, 1 = fully rough)."),
        Field.color("emission", required: false, default: JSON.parse("[0, 0, 0, 1]"), label: "Emission"),
        Field.new("emission_strength", :number, false, 0.0, 16.0, default: JSON::Any.new(1.0), label: "Emission strength")
          .describe(step: 0.05, doc: "HDR multiplier applied to the emission color."),
        Field.asset("normal_map", "texture", required: false, label: "Normal map"),
        Field.new("normal_scale", :number, false, 0.0, 4.0, default: JSON::Any.new(1.0), label: "Normal scale")
          .describe(step: 0.05, doc: "Tangent-space normal perturbation strength."),
        Field.new("normal_uv_set", :number, false, 0.0, max_uv, default: JSON::Any.new(0_i64),
          label: "Normal UV set").describe(step: 1),
        Field.asset("orm_map", "texture", required: false, label: "ORM map"),
        Field.new("orm_uv_set", :number, false, 0.0, max_uv, default: JSON::Any.new(0_i64),
          label: "ORM UV set").describe(step: 1),
        Field.asset("occlusion_map", "texture", required: false, label: "Occlusion map"),
        Field.new("occlusion_strength", :number, false, 0.0, 1.0, default: JSON::Any.new(1.0), label: "Occlusion strength")
          .describe(step: 0.01, doc: "Ambient occlusion strength (0..1)."),
        Field.new("occlusion_uv_set", :number, false, 0.0, max_uv, default: JSON::Any.new(0_i64),
          label: "Occlusion UV set").describe(step: 1),
        Field.asset("emissive_map", "texture", required: false, label: "Emissive map"),
        Field.new("emissive_uv_set", :number, false, 0.0, max_uv, default: JSON::Any.new(0_i64),
          label: "Emissive UV set").describe(step: 1),
      ]
    end

    # Registers the standard material schema and the material component.
    # *texture_resolver* loads the textures materials name.
    def self.register(registry : Registry, *, texture_resolver : Proc(String, G::Texture?)? = nil) : Nil
      registry.material_textures = texture_resolver if texture_resolver
      unless registry.data_schema?(STANDARD)
        registry.register_data(Schema.new(STANDARD, 1, common_fields, label: "Material", category: "Materials",
          description: "A shared 3D PBR material: tint, metallic, roughness, emission, PBR maps, alpha and lighting"))
      end
      registry.register(MaterialComponent, Garnet::Scene::Components::MaterialRef3D, live: true) { |ref| ref.component } unless registry.schema?(MaterialComponent::ID)
      ShaderMaterials.builtins.each do |name, label, program, defaults|
        register_program(registry, name, program, defaults: defaults, label: "#{label} Material")
      end
    end

    # Registers the material schema of fragment *program* as
    # `garnet.material_asset.<id>`: the common settings plus the program's
    # reflected parameters, with *defaults* (the program's own when nil).
    def self.register_program(registry : Registry, id : String, program : G::Fragment3D, *,
                              defaults : G::ShaderParameters? = nil, label : String? = nil) : Nil
      schema_id = PREFIX + id
      return if registry.data_schema?(schema_id)
      common = common_fields
      # Every parameter has a default, so instances may leave any out.
      parameters = ShaderMaterials.schema(schema_id, program, defaults: defaults).fields
      if clash = parameters.find { |field| common.any?(&.key.==(field.key)) }
        raise ArgumentError.new("#{program.name} parameter #{clash.key} clashes with a material setting")
      end
      registry.register_data(Schema.new(schema_id, 1, common + parameters, label: label || "#{program.name} Material",
        category: "Materials", description: "A shared 3D material drawn by the #{program.name} program"))
      registry.material_programs[schema_id] = {program, defaults || program.default_parameters}
    end

    # Registers (or updates) a dynamic material schema for a Material Graph or
    # `.slang` shader under `garnet.material_asset.<id>`, exposing its
    # reflected/graph parameters so `.material.json` instances inherit them
    # identically to code-registered programs.
    def self.register_graph_schema(registry : Registry, id : String, fields : Array(Field), *,
                                   render_defaults : MaterialRenderDefaults? = nil,
                                   label : String? = nil, description : String? = nil) : String
      schema_id = PREFIX + id
      if registry.data_schema?(schema_id) && !registry.graph_schemas.includes?(schema_id)
        raise ArgumentError.new("Material #{id} conflicts with a registered program")
      end
      render = render_defaults || MaterialRenderDefaults.new
      raise ArgumentError.new("Unknown material alpha mode #{render.alpha}") unless ALPHA.has_key?(render.alpha)
      common = common_fields(render)
      common.select!(&.key.in?("base", "tint")) if render.volume
      slots = MaterialLayers.slots(fields)
      unless slots.empty?
        fields = fields.reject(&.key.starts_with?(MaterialLayers::INTERNAL))
        slots.each do |slot|
          layer_label = fields.find!(&.key.==(MaterialLayers::ORDER + slot.suffix)).label
          fields << Field.asset(slot.key, KIND, required: false, label: "#{layer_label} material").describe(group: "Surface layers")
        end
      end
      common_keys = common.map(&.key).to_set
      extra = fields.reject { |field| common_keys.includes?(field.key) }
      schema = Schema.new(schema_id, 1, common + extra, label: label || "#{id} Material",
        category: "Materials", description: description || "A shared 3D material backed by graph #{id}")
      registry.register_or_replace_data(schema, ->MaterialLayers.control?(String))
      registry.material_layer_slots[schema_id] = slots
      registry.graph_schemas << schema_id
      registry.material_render_defaults[schema_id] = render
      schema_id
    end

    # Whether *schema* is a material schema.
    def self.material_schema?(schema : String) : Bool
      schema == STANDARD || schema.starts_with?(PREFIX)
    end

    # A blank standard material document, or one of program schema *schema*.
    def self.blank(registry : Registry, schema : String = STANDARD) : DataDocument
      raise ArgumentError.new("#{schema} is not a material schema") unless material_schema?(schema)
      DataDocument.blank(registry, schema, table: false)
    end

    # Fills *library* with every material in *sources* (material ID to its
    # document JSON). Materials that fail to resolve are left out and
    # returned with their errors. A missing auxiliary canvas texture only
    # disables the 2D pass. The mesh can still use its own texture.
    def self.publish(registry : Registry, sources : Hash(String, String), library : Garnet::Scene::MaterialLibrary3D,
                     canvas : Garnet::Scene::MaterialLibrary2D? = nil) : Hash(String, Error)
      # Bases are checked as material assets; know every published one.
      sources.each_key { |id| registry.asset(id, KIND) unless registry.asset_kind?(id) }
      resolver = Resolver.new(registry, sources)
      failures = {} of String => Error
      library.ids.each { |id| library.delete(id) unless sources.has_key?(id) }
      canvas.try { |target| target.ids.each { |id| target.delete(id) unless sources.has_key?(id) } }
      sources.each_key do |id|
        schema, resolved = resolver.resolve(id)
        library[id] = build(registry, schema, resolved)
        publish_canvas(registry, canvas, id, schema, resolved, failures) if canvas
      rescue error : Error
        library.delete(id)
        canvas.try(&.delete(id))
        failures[id] = error
      end
      failures
    end

    # Resolves material documents, following `base` chains, into
    # `Graphics::Material3D`s.
    class Resolver
      @envelopes = {} of String => DataEnvelope

      def initialize(@registry : Registry, @sources : Hash(String, String))
        @sources.each_key { |id| @registry.asset(id, KIND) unless @registry.asset_kind?(id) }
      end

      # The material *id*.
      def material(id : String) : G::Material3D
        schema, resolved = resolve(id)
        MaterialAssets.build(@registry, schema, resolved)
      end

      def resolve(id : String) : Tuple(String, Registry::Values)
        schema, explicit = values(id, Set(String).new)
        {schema, resolve_layers(schema, @registry.data_values(schema, explicit, id))}
      end

      private def resolve_layers(schema, resolved)
        @registry.material_layer_slots[schema]?.try &.each do |slot|
          if source = resolved[slot.key]?.try(&.as_s?)
            slot.bind(resolved, layer_values(source))
          end
        end
        resolved
      end

      private def layer_values(source)
        unless envelope(source).schema == STANDARD
          raise Error.new("Choose a standard material for a layer", code: "invalid_value", path: source)
        end
        _, explicit = values(source, Set(String).new)
        # Explicit null clears an inherited map and resets optional factors
        # to their standard defaults before packing numeric uniforms.
        @registry.data_values(STANDARD, explicit.reject { |_, value| value.raw.nil? }, source)
      end

      def valid_layer?(schema, key, source) : Bool
        slot = @registry.material_layer_slots[schema]?.try(&.find { |entry| entry.key == key }) || return false
        slot.bind(Registry::Values.new, layer_values(source))
        true
      rescue Error | JSON::ParseException
        false
      end

      # The picker and drag-and-drop must agree, including for unsaved chains.
      def valid_base?(id : String, candidate : String) : Bool
        return false if id == candidate || envelope(id).schema != envelope(candidate).schema
        return false if inheritance_chain(candidate).includes?(id)
        resolve(candidate)
        true
      rescue Error | JSON::ParseException
        false
      end

      # Flatten authored values only. Defaults stay live when the shader changes.
      def independent_values(id : String) : Registry::Values
        _, explicit = values(id, Set(String).new)
        explicit.reject("base")
      end

      # Returns `[id, parent, ...]` following `base` links from most specific to root.
      def inheritance_chain(id : String) : Array(String)
        chain = [] of String
        seen = Set(String).new
        current : String? = id
        while cid = current
          break unless seen.add?(cid)
          chain << cid
          break unless @sources.has_key?(cid)
          env = envelope(cid)
          break unless MaterialAssets.material_schema?(env.schema)
          own = @registry.upgrade_data(env.schema, env.schema_version, env.value || Registry::Values.new, cid)
          base = own["base"]?.try(&.as_s?)
          current = (base.nil? || base.empty?) ? nil : base
        end
        chain
      end

      # Resolves *id* into `{schema_id, resolved_values, origins}` where
      # `origins[key]` is `"override"`, `"inherited:<ancestor_id>"`, or `"default"`.
      def resolve_with_origins(id : String) : Tuple(String, Registry::Values, Hash(String, String))
        schema, explicit, origins = collect_origins(id, Set(String).new, is_leaf: true)
        resolved = @registry.data_values(schema, explicit, id)
        origins.reject! { |key, _| !resolved.has_key?(key) }
        @registry.data_schema(schema).fields.each do |field|
          origins[field.key] ||= "default"
        end
        {schema, resolve_layers(schema, resolved), origins}
      end

      private def collect_origins(id : String, seen : Set(String), is_leaf : Bool) : Tuple(String, Registry::Values, Hash(String, String))
        raise Error.new("Material #{id} is its own base", path: id) unless seen.add?(id)
        env = envelope(id)
        unless MaterialAssets.material_schema?(env.schema)
          raise Error.new("#{id} is a #{env.schema} data asset, not a material", path: id)
        end
        own = @registry.upgrade_data(env.schema, env.schema_version, env.value || Registry::Values.new, id)
        base = own["base"]?.try(&.as_s?)
        merged = Registry::Values.new
        origins = {} of String => String
        if base && !base.empty?
          base_schema, inherited, base_origins = collect_origins(base, seen, is_leaf: false)
          if base_schema != env.schema
            raise Error.new("Material #{id} (#{env.schema}) can't be based on #{base} (#{base_schema})", path: "#{id}.base")
          end
          merged.merge!(inherited)
          origins.merge!(base_origins)
        end
        own.each do |key, value|
          merged[key] = value
          origins[key] = is_leaf ? "override" : "inherited:#{id}"
        end
        {env.schema, merged, origins}
      end

      # The schema and explicit values of *id*, its base's beneath them.
      private def values(id : String, seen : Set(String)) : Tuple(String, Registry::Values)
        raise Error.new("Material #{id} is its own base", path: id) unless seen.add?(id)
        envelope = envelope(id)
        unless MaterialAssets.material_schema?(envelope.schema)
          raise Error.new("#{id} is a #{envelope.schema} data asset, not a material", path: id)
        end
        own = @registry.upgrade_data(envelope.schema, envelope.schema_version, envelope.value || Registry::Values.new, id)
        base = own["base"]?.try(&.as_s?)
        return {envelope.schema, own} if base.nil? || base.empty?
        base_schema, inherited = values(base, seen)
        if base_schema != envelope.schema
          raise Error.new("Material #{id} (#{envelope.schema}) can't be based on #{base} (#{base_schema})", path: "#{id}.base")
        end
        {envelope.schema, inherited.merge(own)}
      end

      private def envelope(id : String) : DataEnvelope
        @envelopes[id] ||= DataEnvelope.parse(@sources[id]? || raise Error.new("Unknown material #{id}", code: "unknown_entity", path: id))
      end
    end

    private def self.bind_samplers(registry, textures, values)
      bound = values.dup
      overrides = {} of Int32 => G::MaterialMap3D
      textures.each do |tex|
        target = SAMPLERS[tex.binding][1]
        source = values[tex.name]?.try(&.as_s?) || tex.default_asset.presence
        if tex.linear_override == false && tex.binding.in?(3, 4, 5)
          # A color image borrowed a physical data slot. Preserve the image's
          # native transfer function and keep the fallback PBR maps intact.
          if map = resolve_map(registry, source ? JSON::Any.new(source) : values[target]?, 0, linear: false)
            overrides[tex.binding] = map
          end
        elsif source
          bound[target] = JSON::Any.new(source)
        end
      end
      maps = G::ShaderMaps3D.new(slot3: overrides[3]?, slot4: overrides[4]?, slot5: overrides[5]?) unless overrides.empty?
      {bound, maps}
    end

    # The material of schema *schema* with resolved *values*.
    def self.build(registry : Registry, schema : String, values : Registry::Values) : G::Material3D
      if textures = registry.material_samplers[schema]?
        values, maps = bind_samplers(registry, textures, values)
      end
      tint = color_value(values["tint"]?, Garnet::Color::WHITE)
      texture = resolve_texture(registry, values["texture"]?)
      texture = ensure_linear(texture) if texture && textures.try(&.any? { |tex| tex.binding == 0 && tex.linear? })
      render = registry.material_render_defaults[schema]? || MaterialRenderDefaults.new
      values = values.reject("alpha", "unlit", "double_sided", "casts_shadow") if render.volume
      alpha = ALPHA[values["alpha"]?.try(&.as_s?) || render.alpha]? || G::Alpha3D::Opaque
      program, parameters = program_parameters(registry, schema, values)
      physical = build_physical(registry, values, maps, textures.try(&.any? { |tex| tex.binding == 6 && tex.linear? }) || false)
      G::Material3D.new(tint, texture, alpha: alpha, cutoff: float_value(values["cutoff"]?, 0.5),
        unlit: bool_value(values["unlit"]?, render.unlit),
        double_sided: bool_value(values["double_sided"]?, render.double_sided),
        casts_shadow: bool_value(values["casts_shadow"]?, render.casts_shadow), program: program, parameters: parameters,
        physical: physical, uv_set: uv_set(values["uv_set"]?), vertex: registry.material_vertices[schema]?)
    end

    private record CanvasBlock, bytes : Bytes

    # Resolve textures and decode instance parameters once, including for
    # animated shaders. Only the time word changes between simulation steps.
    private def self.publish_canvas(registry, library, id, schema, values, failures)
      library.delete(id)
      return unless registry.material_canvases.has_key?(schema)
      material = canvas_material(registry, schema, values)
      unless registry.animated_canvases.includes?(schema)
        library[id] = material
        return
      end
      pass = material.pass
      library.animate(id) do |seconds|
        sampled = canvas_pass_at_time(pass, seconds)
        Garnet::Scene::Material2D.new(sampled, material.tint, material.blend)
      end
    rescue error : ArgumentError
      failures[id] = Error.new(error.message || "Cannot resolve canvas material", path: id)
    end

    # Sample a generated canvas pass without resolving its textures again.
    # Copy the uniform block so a queued frame keeps its original time.
    def self.canvas_pass_at_time(pass : G::CanvasShaderPass, seconds : Float32) : G::CanvasShaderPass
      bytes = pass.parameters.try(&.bytes) || raise ArgumentError.new("Expected generated canvas parameters")
      raise ArgumentError.new("Missing canvas state") if bytes.size < 16
      IO::ByteFormat::SystemEndian.encode(seconds, bytes[bytes.size - 16, 4])
      G::CanvasShaderPass.new(pass.fragment, G::ShaderParameters.new(CanvasBlock.new(bytes)), secondary: pass.secondary, aux: pass.aux)
    end

    # Pass to an EffectChain for post-processing or use canvas_draw to also
    # apply the material instance's tint and blend mode to a sprite.
    def self.canvas_pass(registry : Registry, schema : String, values : Registry::Values, *, time : Float32 = 0_f32) : G::CanvasShaderPass
      fragment = registry.material_canvases[schema]? || raise ArgumentError.new("No canvas program for #{schema}")
      _, params = program_parameters(registry, schema, values)
      bytes = Bytes.new(fragment.parameter_size)
      params.try(&.with_bytes { |base| bytes.copy_from(base) })
      if tex = registry.material_samplers[schema]?.try(&.first?)
        source = values[tex.name]? || JSON::Any.new(tex.default_asset)
        aux = resolve_texture(registry, source) || raise ArgumentError.new("Missing canvas texture #{tex.name}")
        aux = ensure_linear(aux) if tex.linear?
      end
      alpha = canvas_alpha(registry, schema, values)
      cutoff = float_value(values["cutoff"]?, 0.5).clamp(0.0, 1.0).to_f32
      premul = aux.try(&.resource.info.alpha_mode.premultiplied?) ? 1_f32 : 0_f32
      state = StaticArray[time, alpha.value.to_f32, cutoff, premul]
      state.each_with_index do |value, index|
        IO::ByteFormat::SystemEndian.encode(value, bytes[bytes.size - 16 + index * 4, 4])
      end
      G::CanvasShaderPass.new(fragment, G::ShaderParameters.new(CanvasBlock.new(bytes)), aux: aux)
    end

    private def self.canvas_alpha(registry, schema, values)
      mode = values["alpha"]?.try(&.as_s?) || registry.material_render_defaults[schema]?.try(&.alpha) || "blend"
      ALPHA[mode]? || G::Alpha3D::Blend
    end

    def self.canvas_draw(registry : Registry, schema : String, values : Registry::Values, mesh : G::Mesh, region : G::TextureRegion,
                         *, time : Float32 = 0_f32, transform = Garnet::Math::Mat4.identity, mask : G::CoverageMask? = nil,
                         sampler = G::Sampler.new) : G::Draw
      canvas = canvas_material(registry, schema, values, time: time)
      material = G::Material.new(region, sampler, canvas.tint, mask: mask, effect: canvas.pass)
      G::Draw.new(mesh, material, transform, canvas.blend)
    end

    private def self.canvas_material(registry, schema, values, *, time = 0_f32)
      effect = canvas_pass(registry, schema, values, time: time)
      blend = canvas_alpha(registry, schema, values).additive? ? G::DirectBlend::Additive : G::DirectBlend::SourceOver
      Garnet::Scene::Material2D.new(effect, color_value(values["tint"]?, Garnet::Color::WHITE), blend)
    end

    private def self.build_physical(registry : Registry, values : Registry::Values, maps, linear_emissive) : G::PhysicalMaterial3D
      metallic = float_value(values["metallic"]?, 0.0).clamp(0.0, 1.0)
      roughness = float_value(values["roughness"]?, 0.5).clamp(0.0, 1.0)
      base_emission = color_value(values["emission"]?, Garnet::Color::BLACK)
      strength = float_value(values["emission_strength"]?, 1.0).clamp(0.0, 16.0).to_f32
      emission = Garnet::Color.new(
        (base_emission.red * strength).clamp(0_f32, 64_f32),
        (base_emission.green * strength).clamp(0_f32, 64_f32),
        (base_emission.blue * strength).clamp(0_f32, 64_f32),
        1_f32
      )
      normal_scale = float_value(values["normal_scale"]?, 1.0).clamp(0.0, 4.0)
      occlusion_strength = float_value(values["occlusion_strength"]?, 1.0).clamp(0.0, 1.0)
      normal_map = resolve_map(registry, values["normal_map"]?, uv_set(values["normal_uv_set"]?), linear: true)
      orm_map = resolve_map(registry, values["orm_map"]?, uv_set(values["orm_uv_set"]?), linear: true)
      occlusion_map = resolve_map(registry, values["occlusion_map"]?, uv_set(values["occlusion_uv_set"]?), linear: true)
      emissive_map = resolve_map(registry, values["emissive_map"]?, uv_set(values["emissive_uv_set"]?), linear: linear_emissive)
      G::PhysicalMaterial3D.new(metallic, roughness, emission,
        metallic_roughness_map: orm_map, normal_map: normal_map,
        occlusion_map: occlusion_map, emissive_map: emissive_map,
        normal_scale: normal_scale, occlusion_strength: occlusion_strength, shader_maps: maps)
    end

    private def self.resolve_texture(registry : Registry, value : JSON::Any?) : G::Texture?
      id = value.try(&.as_s?)
      return if id.nil? || id.empty?
      registry.material_textures.try(&.call(id))
    end

    private def self.resolve_map(registry : Registry, value : JSON::Any?, set : Int32, *, linear : Bool) : G::MaterialMap3D?
      texture = resolve_texture(registry, value) || return
      texture = ensure_linear(texture) if linear
      G::MaterialMap3D.new(texture, uv_set: set)
    end

    private def self.ensure_linear(texture : G::Texture) : G::Texture
      res = texture.resource
      return texture if res.info.color_space.linear?
      source = res.source
      decoder = res.decoder
      if source.is_a?(Content::Source) && decoder
        info = G::ImageInfo.new(res.info.width, res.info.height, res.info.row_stride,
          G::ColorSpace::Linear, res.info.alpha_mode, format: res.info.format)
        return G::Texture.new(G::TextureResource.new(info, source, LinearColorSpaceDecoder.new(decoder),
          mipmaps: res.mipmaps?, layout: res.layout))
      end
      texture
    end

    private def self.bool_value(value : JSON::Any?, default : Bool) : Bool
      flag = value.try(&.as_bool?)
      flag.nil? ? default : flag
    end

    private def self.float_value(value : JSON::Any?, default : Float64) : Float64
      number = value.try { |stored| stored.as_f? || stored.as_i64?.try(&.to_f64) } || default
      number.finite? ? number : default
    end

    # The stored UV set, rounded and clamped to the sets meshes can carry.
    private def self.uv_set(value : JSON::Any?) : Int32
      number = float_value(value, 0.0)
      number.round.to_i.clamp(0, G::Mesh3D::MAX_UV_SETS - 1)
    end

    private def self.color_value(value : JSON::Any?, default : Garnet::Color) : Garnet::Color
      list = value.try(&.as_a?)
      return default if list.nil? || list.empty?
      c = list.map { |item| (item.as_f? || item.as_i64?.try(&.to_f64) || 0.0).to_f32 }
      Garnet::Color.new(c[0]? || default.red, c[1]? || default.green, c[2]? || default.blue, c[3]? || default.alpha)
    end

    private def self.program_parameters(registry : Registry, schema : String, values : Registry::Values) : Tuple(G::Fragment3D?, G::ShaderParameters?)
      program, defaults = registry.material_programs[schema]? || return {nil, nil}
      parameters = defaults.try { |base| ShaderMaterials.decode(program, base, Properties.new(values, {} of String => Garnet::Entity, registry, schema)) }
      {program, parameters}
    end

    # A small preview of *material*: a lit sphere in its tint and PBR appearance.
    def self.thumbnail(material : G::Material3D) : Bytes
      G::Thumbnail.encode(preview(material, shape: :sphere, size: G::Thumbnail::SIZE))
    end

    # Renders a live preview image of *material* on `:sphere`, `:cube`,
    # `:plane` / `:quad`, `:cylinder`, or custom *mesh*, with selectable
    # *lighting* rig (`:studio`, `:outdoor_sun`, `:dusk`, `:unlit`),
    # *debug_view* (`:lit`, `:albedo`, `:normals`, `:roughness`, `:metallic`,
    # `:uvs`, `:occlusion`, `:emission`, `:complexity`), orbit angles (*yaw*, *pitch*), and optional
    # *alu_estimate* for the complexity heatmap.
    def self.preview(material : G::Material3D, *, shape : Symbol = :sphere, size : Int32 = 160,
                     lighting : Symbol = :studio, debug_view : Symbol = :lit,
                     yaw : Float32 = 0.6_f32, pitch : Float32 = 0.45_f32,
                     mesh : G::Mesh3D? = nil, alu_estimate : Int32 = 0, surface : MaterialGraphPreview::Surface? = nil) : G::Image
      target_mesh = mesh || preview_mesh(shape)
      render_pbr_preview(target_mesh, material, size: size, lighting: lighting,
        debug_view: debug_view, yaw: yaw, pitch: pitch, alu_estimate: alu_estimate, surface: surface)
    end

    # Encodes an RGBA8 `Graphics::Image` to standard PNG bytes (zlib-compressed,
    # pure Crystal stdlib — no native libpng needed).
    def self.encode_png(image : G::Image) : Bytes
      io = IO::Memory.new
      io.write(Bytes[137, 80, 78, 71, 13, 10, 26, 10])
      ihdr = IO::Memory.new
      ihdr.write_bytes(image.width.to_u32, IO::ByteFormat::BigEndian)
      ihdr.write_bytes(image.height.to_u32, IO::ByteFormat::BigEndian)
      ihdr.write_byte(8_u8) # bit depth
      ihdr.write_byte(6_u8) # RGBA
      ihdr.write_byte(0_u8) # deflate
      ihdr.write_byte(0_u8) # filter
      ihdr.write_byte(0_u8) # non-interlaced
      write_png_chunk(io, "IHDR", ihdr.to_slice)

      raw = IO::Memory.new
      bytes = image.bytes
      stride = image.row_stride
      row_bytes = image.width * 4
      image.height.times do |y|
        raw.write_byte(0_u8) # filter: None
        raw.write(bytes[y * stride, row_bytes])
      end
      compressed = IO::Memory.new
      Compress::Zlib::Writer.open(compressed, &.write(raw.to_slice))
      write_png_chunk(io, "IDAT", compressed.to_slice)
      write_png_chunk(io, "IEND", Bytes.empty)
      io.to_slice
    end

    private def self.write_png_chunk(io : IO, type : String, data : Bytes) : Nil
      io.write_bytes(data.size.to_u32, IO::ByteFormat::BigEndian)
      type_bytes = type.to_slice
      io.write(type_bytes)
      io.write(data)
      crc = Digest::CRC32.update(data, Digest::CRC32.checksum(type_bytes))
      io.write_bytes(crc, IO::ByteFormat::BigEndian)
    end

    # Returns a built-in preview mesh for *shape*.
    def self.preview_mesh(shape : Symbol) : G::Mesh3D
      case shape
      when :cube     then cube
      when :plane    then plane
      when :quad     then quad
      when :cylinder then cylinder
      else                sphere
      end
    end

    private record PreviewLight, dir : Garnet::Math::Vec3, color : Tuple(Float32, Float32, Float32)
    private record LightingRig, key : PreviewLight, fill : PreviewLight, rim : PreviewLight,
      sky : Tuple(Float32, Float32, Float32), ground : Tuple(Float32, Float32, Float32), unlit : Bool

    private def self.lighting_rig(preset : Symbol) : LightingRig
      case preset
      when :outdoor_sun
        LightingRig.new(
          PreviewLight.new(Garnet::Math::Vec3.new(0.55_f32, 0.78_f32, 0.30_f32).normalized, {1.15_f32, 1.05_f32, 0.88_f32}),
          PreviewLight.new(Garnet::Math::Vec3.new(-0.5_f32, 0.35_f32, 0.5_f32).normalized, {0.28_f32, 0.38_f32, 0.55_f32}),
          PreviewLight.new(Garnet::Math::Vec3.new(0.0_f32, 0.3_f32, -0.9_f32).normalized, {0.22_f32, 0.28_f32, 0.35_f32}),
          {0.30_f32, 0.42_f32, 0.58_f32}, {0.22_f32, 0.19_f32, 0.14_f32}, false)
      when :dusk
        LightingRig.new(
          PreviewLight.new(Garnet::Math::Vec3.new(0.85_f32, 0.25_f32, 0.45_f32).normalized, {1.10_f32, 0.52_f32, 0.26_f32}),
          PreviewLight.new(Garnet::Math::Vec3.new(-0.6_f32, 0.5_f32, 0.3_f32).normalized, {0.18_f32, 0.24_f32, 0.48_f32}),
          PreviewLight.new(Garnet::Math::Vec3.new(-0.2_f32, 0.2_f32, -0.9_f32).normalized, {0.42_f32, 0.26_f32, 0.52_f32}),
          {0.16_f32, 0.18_f32, 0.34_f32}, {0.12_f32, 0.08_f32, 0.10_f32}, false)
      when :unlit
        LightingRig.new(
          PreviewLight.new(Garnet::Math::Vec3.new(0_f32, 0_f32, 1_f32), {0_f32, 0_f32, 0_f32}),
          PreviewLight.new(Garnet::Math::Vec3.new(0_f32, 0_f32, 1_f32), {0_f32, 0_f32, 0_f32}),
          PreviewLight.new(Garnet::Math::Vec3.new(0_f32, 0_f32, 1_f32), {0_f32, 0_f32, 0_f32}),
          {1_f32, 1_f32, 1_f32}, {1_f32, 1_f32, 1_f32}, true)
      else # :studio
        LightingRig.new(
          PreviewLight.new(Garnet::Math::Vec3.new(0.42_f32, 0.78_f32, 0.48_f32).normalized, {0.95_f32, 0.94_f32, 0.92_f32}),
          PreviewLight.new(Garnet::Math::Vec3.new(-0.65_f32, 0.25_f32, 0.55_f32).normalized, {0.32_f32, 0.36_f32, 0.44_f32}),
          PreviewLight.new(Garnet::Math::Vec3.new(-0.2_f32, 0.55_f32, -0.8_f32).normalized, {0.35_f32, 0.38_f32, 0.42_f32}),
          {0.26_f32, 0.29_f32, 0.34_f32}, {0.16_f32, 0.15_f32, 0.14_f32}, false)
      end
    end

    private def self.render_pbr_preview(mesh : G::Mesh3D, material : G::Material3D, *, size : Int32,
                                        lighting : Symbol, debug_view : Symbol,
                                        yaw : Float32, pitch : Float32, alu_estimate : Int32, surface : MaterialGraphPreview::Surface?) : G::Image
      pixels = Bytes.new(size * size * 4)
      depth = Array(Float32).new(size * size, Float32::INFINITY)
      surface.try(&.prepare(size))
      sampler = surface || PreviewMaps.new(material, debug_view)
      # Stream#[] reopens its source and scans to the requested element.
      # Read each stream once before indexing triangles and vertices.
      positions = mesh.positions.to_a
      indices = mesh.indices.to_a
      normals = mesh.normals.try(&.to_a)
      uvs = mesh.uvs.try(&.to_a)
      extra = mesh.extra_uvs.map(&.to_a)
      tangents = mesh.tangents.try(&.to_a) if sampler.is_a?(PreviewMaps) && sampler.normal
      vertex_count = positions.size // 3
      return G::Image.new(size, size, pixels) if vertex_count == 0 || indices.size < 3

      cy, sy = ::Math.cos(yaw).to_f32, ::Math.sin(yaw).to_f32
      cp, sp = ::Math.cos(pitch).to_f32, ::Math.sin(pitch).to_f32
      verts = Array(ScreenVertex).new(vertex_count) do |i|
        px, py, pz = positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2]
        vx, vy, vz = rotate_vec(px, py, pz, cy, sy, cp, sp)
        nx, ny, nz = normals ? {normals[i * 3], normals[i * 3 + 1], normals[i * 3 + 2]} : {0_f32, 0_f32, 1_f32}
        rnx, rny, rnz = rotate_vec(nx, ny, nz, cy, sy, cp, sp)
        primary = uvs ? V2.new(uvs[i * 2], uvs[i * 2 + 1]) : V2.new(px * 0.5_f32 + 0.5_f32, py * 0.5_f32 + 0.5_f32)
        coords = Coordinates.new(primary)
        extra.each_with_index { |set, j| coords[j + 1] = V2.new(set[i * 2], set[i * 2 + 1]) }
        sign = 1_f32
        if tangents
          offset = 4 * i
          tangent = V3.new(*rotate_vec(tangents[offset], tangents[offset + 1], tangents[offset + 2], cy, sy, cp, sp))
          sign = tangents[offset + 3]
        end
        ScreenVertex.new(vx, vy, V3.new(vx, vy, vz), V3.new(rnx, rny, rnz), coords, tangent, sign)
      end

      min_x, max_x = verts.min_of(&.x), verts.max_of(&.x)
      min_y, max_y = verts.min_of(&.y), verts.max_of(&.y)
      extent = {max_x - min_x, max_y - min_y, 1e-6_f32}.max
      scale = (size - 6).to_f32 / extent
      cx = (max_x + min_x) * 0.5_f32
      mid_y = (max_y + min_y) * 0.5_f32
      half = size * 0.5_f32
      projected = verts.map! do |v|
        v.copy_with(x: (v.x - cx) * scale + half, y: (mid_y - v.y) * scale + half)
      end

      rig = lighting_rig(lighting)
      (indices.size // 3).times do |tri|
        a = projected[indices[tri * 3]]
        b = projected[indices[tri * 3 + 1]]
        c = projected[indices[tri * 3 + 2]]
        raster_pbr_tri(a, b, c, size, pixels, depth, material, rig, debug_view, alu_estimate, sampler)
      end
      G::Image.new(size, size, pixels)
    end

    private def self.rotate_vec(x : Float32, y : Float32, z : Float32,
                                cy : Float32, sy : Float32, cp : Float32, sp : Float32) : Tuple(Float32, Float32, Float32)
      x1 = x * cy - z * sy
      z1 = x * sy + z * cy
      y2 = y * cp - z1 * sp
      z2 = y * sp + z1 * cp
      {x1, y2, z2}
    end

    private def self.raster_pbr_tri(a : ScreenVertex, b : ScreenVertex, c : ScreenVertex,
                                    size : Int32, pixels : Bytes, depth : Array(Float32),
                                    material : G::Material3D, rig : LightingRig,
                                    debug_view : Symbol, alu_estimate : Int32, sampler) : Nil
      area = (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
      return if area.abs < 1e-6_f32
      left = {a.x, b.x, c.x}.min.floor.to_i.clamp(0, size - 1)
      right = {a.x, b.x, c.x}.max.ceil.to_i.clamp(0, size - 1)
      top = {a.y, b.y, c.y}.min.floor.to_i.clamp(0, size - 1)
      bottom = {a.y, b.y, c.y}.max.ceil.to_i.clamp(0, size - 1)
      inv_area = 1_f32 / area

      if sampler.is_a?(PreviewMaps) && (normal_map = sampler.normal)
        derived = TangentFrame.derive(a, b, c, normal_map.uv_set)
      end
      (top..bottom).each do |y|
        py = y + 0.5_f32
        (left..right).each do |x|
          px = x + 0.5_f32
          w0 = ((b.x - px) * (c.y - py) - (b.y - py) * (c.x - px)) * inv_area
          w1 = ((c.x - px) * (a.y - py) - (c.y - py) * (a.x - px)) * inv_area
          w2 = 1_f32 - w0 - w1
          next if w0 < 0_f32 || w1 < 0_f32 || w2 < 0_f32
          z = -(w0 * a.position.z + w1 * b.position.z + w2 * c.position.z)
          index = y * size + x
          next if z >= depth[index]

          normal = (a.normal * w0 + b.normal * w1 + c.normal * w2).normalized
          set = material.uv_set
          uv = a.uvs[set] * w0 + b.uvs[set] * w1 + c.uvs[set] * w2
          if sampler.is_a?(PreviewMaps)
            texel = sampler.interpolate(a, b, c, w0, w1, w2, uv, normal, derived)
          else
            texel = sampler.sample(uv.x, uv.y)
          end
          alpha = material.tint.alpha * texel.color.alpha
          next if material.alpha.cutout? && alpha < material.cutoff
          depth[index] = z
          alpha = 1_f32 unless material.alpha.translucent?
          r, g, bl = shade_pixel(material, rig, normal, uv.x, uv.y, debug_view, alu_estimate, texel)
          offset = index * 4
          pixels[offset] = (Garnet::Color.linear_to_srgb(r.clamp(0_f32, 1_f32)) * 255).round.clamp(0, 255).to_u8
          pixels[offset + 1] = (Garnet::Color.linear_to_srgb(g.clamp(0_f32, 1_f32)) * 255).round.clamp(0, 255).to_u8
          pixels[offset + 2] = (Garnet::Color.linear_to_srgb(bl.clamp(0_f32, 1_f32)) * 255).round.clamp(0, 255).to_u8
          pixels[offset + 3] = (alpha * 255).round.clamp(0, 255).to_u8
        end
      end
    end

    private def self.shade_pixel(material : G::Material3D, rig : LightingRig, normal : Garnet::Math::Vec3,
                                 u : Float32, v : Float32, debug_view : Symbol, alu_estimate : Int32, texel) : Tuple(Float32, Float32, Float32)
      tint = material.tint
      color = texel.color
      tint = Garnet::Color.new(tint.red * color.red, tint.green * color.green, tint.blue * color.blue)
      normal = texel.normal || normal
      if debug_color = shade_debug_view(debug_view, tint, normal, u, v, alu_estimate, texel)
        return debug_color
      end
      return {tint.red, tint.green, tint.blue} if material.unlit? || rig.unlit
      shade_lit(tint, texel.metallic, texel.roughness, texel.emission, rig, normal, texel.ao)
    end

    private def self.shade_debug_view(debug_view : Symbol, tint : Garnet::Color, normal : Garnet::Math::Vec3,
                                      u : Float32, v : Float32, alu_estimate : Int32, texel) : Tuple(Float32, Float32, Float32)?
      case debug_view
      when :albedo     then {tint.red, tint.green, tint.blue}
      when :normals    then {normal.x * 0.5_f32 + 0.5_f32, normal.y * 0.5_f32 + 0.5_f32, normal.z * 0.5_f32 + 0.5_f32}
      when :roughness  then {texel.roughness, texel.roughness, texel.roughness}
      when :metallic   then {texel.metallic, texel.metallic, texel.metallic}
      when :occlusion  then {texel.ao, texel.ao, texel.ao}
      when :emission   then {texel.emission.red, texel.emission.green, texel.emission.blue}
      when :uvs        then {u - u.floor, v - v.floor, 0.2_f32}
      when :complexity then complexity_color(alu_estimate)
      end
    end

    private def self.shade_lit(tint : Garnet::Color, metallic : Float32, roughness : Float32,
                               emission : Garnet::Color, rig : LightingRig,
                               normal : Garnet::Math::Vec3, ao : Float32) : Tuple(Float32, Float32, Float32)
      view_dir = Garnet::Math::Vec3.new(0_f32, 0_f32, 1_f32)
      hemi = (normal.y * 0.5_f32 + 0.5_f32).clamp(0_f32, 1_f32)
      amb_r = rig.ground[0] + (rig.sky[0] - rig.ground[0]) * hemi
      amb_g = rig.ground[1] + (rig.sky[1] - rig.ground[1]) * hemi
      amb_b = rig.ground[2] + (rig.sky[2] - rig.ground[2]) * hemi

      amb_r *= ao
      amb_g *= ao
      amb_b *= ao
      diff_scale = 1_f32 - metallic
      f0_r = 0.04_f32 + (tint.red - 0.04_f32) * metallic
      f0_g = 0.04_f32 + (tint.green - 0.04_f32) * metallic
      f0_b = 0.04_f32 + (tint.blue - 0.04_f32) * metallic
      shininess = (2_f32 / ({roughness, 0.05_f32}.max ** 2)).clamp(2_f32, 256_f32)
      spec_norm = (1_f32 - roughness * 0.7_f32) * 0.45_f32

      r = tint.red * amb_r * (0.35_f32 + 0.65_f32 * diff_scale) + f0_r * amb_r * metallic + emission.red
      g = tint.green * amb_g * (0.35_f32 + 0.65_f32 * diff_scale) + f0_g * amb_g * metallic + emission.green
      b = tint.blue * amb_b * (0.35_f32 + 0.65_f32 * diff_scale) + f0_b * amb_b * metallic + emission.blue

      {rig.key, rig.fill, rig.rim}.each do |light|
        ndotl = normal.dot(light.dir).clamp(0_f32, 1_f32)
        next if ndotl <= 0_f32
        half_v = (light.dir + view_dir).normalized? || view_dir
        ndoth = normal.dot(half_v).clamp(0_f32, 1_f32)
        spec = (ndoth ** shininess) * spec_norm * ndotl
        r += (tint.red * diff_scale * ndotl + f0_r * spec) * light.color[0]
        g += (tint.green * diff_scale * ndotl + f0_g * spec) * light.color[1]
        b += (tint.blue * diff_scale * ndotl + f0_b * spec) * light.color[2]
      end
      {r, g, b}
    end

    private def self.complexity_color(alu : Int32) : Tuple(Float32, Float32, Float32)
      t = (alu.to_f32 / 120_f32).clamp(0_f32, 1_f32)
      if t < 0.5_f32
        u = t * 2_f32
        {u, 0.75_f32, 1_f32 - u}
      else
        u = (t - 0.5_f32) * 2_f32
        {1_f32, 0.75_f32 * (1_f32 - u), 0.1_f32}
      end
    end

    @@sphere : G::Mesh3D?
    @@quad : G::Mesh3D?
    @@cube : G::Mesh3D?
    @@cylinder : G::Mesh3D?

    @@plane : G::Mesh3D?

    private def self.plane : G::Mesh3D
      @@plane ||= G::Mesh3D.new(
        G::Stream(Float32).new([-1_f32, 0_f32, 1_f32, 1_f32, 0_f32, 1_f32, 1_f32, 0_f32, -1_f32, -1_f32, 0_f32, -1_f32]),
        quad.indices, normals: G::Stream(Float32).new([0_f32, 1_f32, 0_f32] * 4), uvs: quad.uvs)
    end

    private def self.quad : G::Mesh3D
      @@quad ||= G::Mesh3D.new(
        G::Stream(Float32).new([
          -1_f32, -1_f32, 0_f32,
          1_f32, -1_f32, 0_f32,
          1_f32, 1_f32, 0_f32,
          -1_f32, 1_f32, 0_f32,
        ]),
        G::Stream(UInt32).new([0_u32, 1_u32, 2_u32, 0_u32, 2_u32, 3_u32]),
        normals: G::Stream(Float32).new([
          0_f32, 0_f32, 1_f32,
          0_f32, 0_f32, 1_f32,
          0_f32, 0_f32, 1_f32,
          0_f32, 0_f32, 1_f32,
        ]),
        uvs: G::Stream(Float32).new([
          0_f32, 0_f32,
          1_f32, 0_f32,
          1_f32, 1_f32,
          0_f32, 1_f32,
        ]),
      )
    end

    private def self.cube : G::Mesh3D
      @@cube ||= begin
        positions = [] of Float32
        normals = [] of Float32
        uvs = [] of Float32
        indices = [] of UInt32
        faces = [
          { {0_f32, 0_f32, 1_f32}, { {-1_f32, -1_f32, 1_f32}, {1_f32, -1_f32, 1_f32}, {1_f32, 1_f32, 1_f32}, {-1_f32, 1_f32, 1_f32} } },
          { {0_f32, 0_f32, -1_f32}, { {1_f32, -1_f32, -1_f32}, {-1_f32, -1_f32, -1_f32}, {-1_f32, 1_f32, -1_f32}, {1_f32, 1_f32, -1_f32} } },
          { {1_f32, 0_f32, 0_f32}, { {1_f32, -1_f32, 1_f32}, {1_f32, -1_f32, -1_f32}, {1_f32, 1_f32, -1_f32}, {1_f32, 1_f32, 1_f32} } },
          { {-1_f32, 0_f32, 0_f32}, { {-1_f32, -1_f32, -1_f32}, {-1_f32, -1_f32, 1_f32}, {-1_f32, 1_f32, 1_f32}, {-1_f32, 1_f32, -1_f32} } },
          { {0_f32, 1_f32, 0_f32}, { {-1_f32, 1_f32, 1_f32}, {1_f32, 1_f32, 1_f32}, {1_f32, 1_f32, -1_f32}, {-1_f32, 1_f32, -1_f32} } },
          { {0_f32, -1_f32, 0_f32}, { {-1_f32, -1_f32, -1_f32}, {1_f32, -1_f32, -1_f32}, {1_f32, -1_f32, 1_f32}, {-1_f32, -1_f32, 1_f32} } },
        ]
        face_uvs = { {0_f32, 0_f32}, {1_f32, 0_f32}, {1_f32, 1_f32}, {0_f32, 1_f32} }
        faces.each_with_index do |(normal, corners), face_index|
          base = (face_index * 4).to_u32
          4.times do |corner_index|
            positions << corners[corner_index][0] << corners[corner_index][1] << corners[corner_index][2]
            normals << normal[0] << normal[1] << normal[2]
            uvs << face_uvs[corner_index][0] << face_uvs[corner_index][1]
          end
          indices << base << base + 1 << base + 2 << base << base + 2 << base + 3
        end
        G::Mesh3D.new(G::Stream(Float32).new(positions), G::Stream(UInt32).new(indices),
          normals: G::Stream(Float32).new(normals), uvs: G::Stream(Float32).new(uvs))
      end
    end

    private def self.cylinder : G::Mesh3D
      @@cylinder ||= begin
        positions = [] of Float32
        normals = [] of Float32
        uvs = [] of Float32
        indices = [] of UInt32
        segments = 20
        (0..segments).each do |i|
          u = i.to_f32 / segments
          a = 2_f32 * ::Math::PI.to_f32 * u
          cx, cz = ::Math.cos(a).to_f32, ::Math.sin(a).to_f32
          positions << cx << -1_f32 << cz
          normals << cx << 0_f32 << cz
          uvs << u << 0_f32
          positions << cx << 1_f32 << cz
          normals << cx << 0_f32 << cz
          uvs << u << 1_f32
        end
        segments.times do |i|
          b = (i * 2).to_u32
          indices << b << b + 1 << b + 2 << b + 1 << b + 3 << b + 2
        end
        top_center = (positions.size // 3).to_u32
        positions << 0_f32 << 1_f32 << 0_f32
        normals << 0_f32 << 1_f32 << 0_f32
        uvs << 0.5_f32 << 0.5_f32
        segments.times do |i|
          a = 2_f32 * ::Math::PI.to_f32 * i / segments
          cx, cz = ::Math.cos(a).to_f32, ::Math.sin(a).to_f32
          positions << cx << 1_f32 << cz
          normals << 0_f32 << 1_f32 << 0_f32
          uvs << (cx * 0.5_f32 + 0.5_f32) << (cz * 0.5_f32 + 0.5_f32)
        end
        segments.times do |i|
          v1 = top_center + 1_u32 + i.to_u32
          v2 = top_center + 1_u32 + ((i + 1) % segments).to_u32
          indices << top_center << v2 << v1
        end
        G::Mesh3D.new(G::Stream(Float32).new(positions), G::Stream(UInt32).new(indices),
          normals: G::Stream(Float32).new(normals), uvs: G::Stream(Float32).new(uvs))
      end
    end

    private def self.sphere : G::Mesh3D
      @@sphere ||= begin
        positions = [] of Float32
        uvs = [] of Float32
        indices = [] of UInt32
        rings, segments = 32, 56
        (0..rings).each do |ring|
          v = ring.to_f32 / rings
          theta = ::Math::PI * ring / rings
          (0..segments).each do |segment|
            u = segment.to_f32 / segments
            phi = 2 * ::Math::PI * segment / segments
            positions << (::Math.sin(theta) * ::Math.cos(phi)).to_f32 << ::Math.cos(theta).to_f32 << (::Math.sin(theta) * ::Math.sin(phi)).to_f32
            uvs << u << v
          end
        end
        rings.times do |ring|
          segments.times do |segment|
            a = (ring * (segments + 1) + segment).to_u32
            b = a + segments.to_u32 + 1
            indices << a << a + 1 << b << b << a + 1 << b + 1
          end
        end
        G::Mesh3D.new(G::Stream(Float32).new(positions), G::Stream(UInt32).new(indices),
          normals: G::Stream(Float32).new(positions), uvs: G::Stream(Float32).new(uvs))
      end
    end

    # The `garnet.material3d` component: shared materials for an entity's
    # meshes (`Scene::Components::MaterialRef3D`).
    @[Component(id: "garnet.material3d", version: 1, label: "Material", category: "Rendering",
      description: "Draw this entity's meshes with shared material assets")]
    struct MaterialComponent
      include Authored
      ID = "garnet.material3d"

      @[Property(label: "Material", asset: "material")]
      getter material : String? = nil

      @[Property(label: "Per-draw materials")]
      getter slots : Array(String) = [] of String

      def initialize(@material = nil, @slots = [] of String)
      end

      def component : Garnet::Scene::Components::MaterialRef3D
        Garnet::Scene::Components::MaterialRef3D.new(@material, @slots)
      end
    end
  end

  class Registry
    # Loads the textures material assets name (see `MaterialAssets.register`).
    property material_textures : Proc(String, Graphics::Texture?)?
    # Fragment programs of material schemas, with their default parameters.
    getter material_samplers = {} of String => Array(MaterialGraphCompiler::ReflectedTexture)
    getter graph_schemas = Set(String).new
    getter material_layer_slots = {} of String => Array(MaterialLayers::Slot)
    getter material_render_defaults = {} of String => MaterialRenderDefaults
    getter material_programs = {} of String => Tuple(Graphics::Fragment3D, Graphics::ShaderParameters?)

    getter material_vertices = {} of String => Graphics::Vertex3D

    getter material_canvases = {} of String => Graphics::Fragment2D

    getter animated_canvases = Set(String).new

    def install_material_program(schema, program, canvas, *, vertex : Graphics::Vertex3D? = nil, animated = true) : Nil
      if vertex
        material_vertices[schema] = vertex
      else
        material_vertices.delete(schema)
      end
      animated_canvases.delete(schema)
      animated_canvases.add(schema) if canvas && animated
      material_programs[schema] = program
      if canvas
        material_canvases[schema] = canvas
      else
        material_canvases.delete(schema)
      end
    end

    # Registers or replaces a data schema (used by live Material Graphs and
    # `.slang` shaders as exposed parameters change).
    def register_or_replace_data(schema : Schema, inactive : Proc(String, Bool)? = nil) : Nil
      schema.fields.each { |field| check_data_field(field, schema.id) }
      @data[schema.id] = DataRegistration.new(schema, inactive)
    end
  end

  # Tracks material assets (kind `"material"`) and gives each a thumbnail of
  # the material on a sphere.
  class MaterialImporter < DataImporter
    def initialize(registry : Registry, extensions : Array(String) = [".material", ".material.json"])
      super(registry, MaterialAssets::KIND, extensions)
    end

    def thumbnail(source : Content::Source, settings : JSON::Any) : Bytes?
      text = source.open(&.gets_to_end)
      document = DataDocument.new(@registry, text)
      return unless MaterialAssets.material_schema?(document.schema.id)
      MaterialAssets.thumbnail(MaterialAssets.build(@registry, document.schema.id, document.resolved))
    rescue Error
      nil
    end
  end
end
