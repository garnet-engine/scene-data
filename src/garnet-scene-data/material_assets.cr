require "garnet-scene"
require "./shader_materials"

module Garnet::SceneData
  # Material assets: shared `Graphics::Material3D`s stored as data assets
  # (see `DataDocument`) of kind `"material"`, used through the
  # `garnet.material3d` component (`Scene::Components::MaterialRef3D`).
  #
  # A material is one record of a material schema:
  # - `garnet.material_asset` is the standard material (tint, texture and
  #   the UV set it samples, alpha, cutoff, unlit, double sided, casts
  #   shadows);
  # - `garnet.material_asset.<program>` adds the parameters a fragment
  #   program reflects from Slang (see `ShaderMaterials`), registered with
  #   `MaterialAssets.register_program`.
  #
  # ```json
  # {"version": 1, "schema": "garnet.material_asset", "schema_version": 1,
  #  "value": {"tint": [0.55, 0.36, 0.2, 1], "double_sided": false}}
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
    # The prefix of program material schemas.
    PREFIX = "garnet.material_asset."
    # Alpha modes by their stored names.
    ALPHA = {"opaque" => G::Alpha3D::Opaque, "cutout" => G::Alpha3D::Cutout,
             "blend" => G::Alpha3D::Blend, "additive" => G::Alpha3D::Additive}

    # The settings every material schema has.
    def self.common_fields : Array(Field)
      [
        Field.asset("base", KIND, required: false, label: "Base material"),
        Field.color("tint", required: false, default: JSON.parse("[1, 1, 1, 1]"), label: "Tint"),
        Field.asset("texture", "texture", required: false, label: "Texture"),
        Field.new("uv_set", :number, false, 0.0, (G::Mesh3D::MAX_UV_SETS - 1).to_f64, default: JSON::Any.new(0_i64),
          label: "Texture UV set").describe(step: 1,
          doc: "The mesh UV set the texture samples: 0 for the primary UVs, 1-3 for TEXCOORD_1-3. Meshes without it use set 0."),
        Field.choice("alpha", ALPHA.keys, required: false, default: JSON::Any.new("opaque"), label: "Alpha"),
        Field.new("cutoff", :number, false, 0.0, 1.0, default: JSON::Any.new(0.5), label: "Alpha cutoff"),
        Field.new("unlit", :boolean, false, default: JSON::Any.new(false), label: "Unlit"),
        Field.new("double_sided", :boolean, false, default: JSON::Any.new(true), label: "Double sided"),
        Field.new("casts_shadow", :boolean, false, default: JSON::Any.new(true), label: "Casts shadows"),
      ]
    end

    # Registers the standard material schema and the material component.
    # *texture_resolver* loads the textures materials name.
    def self.register(registry : Registry, *, texture_resolver : Proc(String, G::Texture?)? = nil) : Nil
      registry.material_textures = texture_resolver if texture_resolver
      unless registry.data_schema?(STANDARD)
        registry.register_data(Schema.new(STANDARD, 1, common_fields, label: "Material", category: "Materials",
          description: "A shared 3D material: tint, texture, alpha and lighting"))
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
    # returned with their errors.
    def self.publish(registry : Registry, sources : Hash(String, String), library : Garnet::Scene::MaterialLibrary3D) : Hash(String, Error)
      # Bases are checked as material assets; know every published one.
      sources.each_key { |id| registry.asset(id, KIND) unless registry.asset_kind?(id) }
      resolver = Resolver.new(registry, sources)
      failures = {} of String => Error
      library.ids.each { |id| library.delete(id) unless sources.has_key?(id) }
      sources.each_key do |id|
        library[id] = resolver.material(id)
      rescue error : Error
        library.delete(id)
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
        schema, values = values(id, Set(String).new)
        MaterialAssets.build(@registry, schema, @registry.data_values(schema, values, id))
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
        @registry.data_schema(schema).fields.each do |field|
          origins[field.key] ||= "default"
        end
        {schema, resolved, origins}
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

    # The material of schema *schema* with resolved *values*.
    def self.build(registry : Registry, schema : String, values : Registry::Values) : G::Material3D
      tint = tint(values["tint"]?)
      texture = values["texture"]?.try(&.as_s?).try { |id| registry.material_textures.try(&.call(id)) unless id.empty? }
      alpha = ALPHA[values["alpha"]?.try(&.as_s?) || "opaque"]? || G::Alpha3D::Opaque
      program, parameters = program_parameters(registry, schema, values)
      G::Material3D.new(tint, texture, alpha: alpha, cutoff: values["cutoff"]?.try(&.as_f?) || 0.5,
        unlit: values["unlit"]?.try(&.as_bool?) || false, double_sided: values["double_sided"]?.try(&.as_bool?) != false,
        casts_shadow: values["casts_shadow"]?.try(&.as_bool?) != false, program: program, parameters: parameters,
        uv_set: uv_set(values["uv_set"]?))
    end

    # The stored UV set, rounded and clamped to the sets meshes can carry.
    private def self.uv_set(value : JSON::Any?) : Int32
      number = value.try { |stored| stored.as_f? || stored.as_i64?.try(&.to_f64) } || 0.0
      return 0 unless number.finite?
      number.round.to_i.clamp(0, G::Mesh3D::MAX_UV_SETS - 1)
    end

    private def self.tint(value : JSON::Any?) : Garnet::Color
      color = value.try(&.as_a?).try(&.map { |item| (item.as_f? || item.as_i64?.try(&.to_f64) || 1.0).to_f32 }) || [] of Float32
      Garnet::Color.new(color[0]? || 1_f32, color[1]? || 1_f32, color[2]? || 1_f32, color[3]? || 1_f32)
    end

    private def self.program_parameters(registry : Registry, schema : String, values : Registry::Values) : Tuple(G::Fragment3D?, G::ShaderParameters?)
      program, defaults = registry.material_programs[schema]? || return {nil, nil}
      parameters = defaults.try { |base| ShaderMaterials.decode(program, base, Properties.new(values, {} of String => Garnet::Entity, registry, schema)) }
      {program, parameters}
    end

    # A small preview of *material*: a lit sphere in its tint.
    def self.thumbnail(material : G::Material3D) : Bytes
      G::Thumbnail.render([G::Draw3D.new(sphere, material: material)])
    end

    # Renders a live lit preview image of *material* on a `:sphere` or `:quad`.
    def self.preview(material : G::Material3D, *, shape : Symbol = :sphere, size : Int32 = 160) : G::Image
      mesh = shape == :quad ? quad : sphere
      bytes = G::Thumbnail.render([G::Draw3D.new(mesh, material: material)], size: size)
      G::Thumbnail.decode(bytes) || G::Image.new(size, size, Bytes.new(size * size * 4, 0_u8))
    end

    @@sphere : G::Mesh3D?
    @@quad : G::Mesh3D?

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
      )
    end

    private def self.sphere : G::Mesh3D
      @@sphere ||= begin
        positions = [] of Float32
        indices = [] of UInt32
        rings, segments = 12, 18
        (0..rings).each do |ring|
          theta = ::Math::PI * ring / rings
          (0..segments).each do |segment|
            phi = 2 * ::Math::PI * segment / segments
            positions << (::Math.sin(theta) * ::Math.cos(phi)).to_f32 << ::Math.cos(theta).to_f32 << (::Math.sin(theta) * ::Math.sin(phi)).to_f32
          end
        end
        rings.times do |ring|
          segments.times do |segment|
            a = (ring * (segments + 1) + segment).to_u32
            b = a + segments.to_u32 + 1
            indices << a << b << a + 1 << b << b + 1 << a + 1
          end
        end
        G::Mesh3D.new(G::Stream(Float32).new(positions), G::Stream(UInt32).new(indices), normals: G::Stream(Float32).new(positions))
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
    getter material_programs = {} of String => Tuple(Graphics::Fragment3D, Graphics::ShaderParameters?)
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
