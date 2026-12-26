module Garnet::SceneData
  # Scene schemas for shader programs, derived from the parameter fields
  # `garnet shaders build` reflects from Slang, so material parameters are
  # edited in the inspector, saved in scene documents and validated without
  # hand-written schemas.
  #
  # Field kinds follow the Slang types and attributes:
  #
  # | Slang                              | Field                         |
  # |------------------------------------|-------------------------------|
  # | `bool`                             | `Boolean`                     |
  # | `float`, `int`, `uint`             | `Number` (`[Range]` bounds)   |
  # | `[Toggle] float`                   | `Boolean` (stored as 0 or 1)  |
  # | `float2`                           | `Vector2`                     |
  # | `float3`                           | `Vector3`                     |
  # | `[Color] float3`, `[Color] float4` | `Color`                       |
  # | other vectors, matrices, arrays    | `Array` of numbers (or items) |
  #
  # `[Label("…")]` names the field in the inspector.
  #
  # ```
  # ShaderMaterials.register(registry, "game.material.glow", GLOW_PROGRAM, label: "Glow")
  # ```
  module ShaderMaterials
    alias S = Garnet::Scene::Components
    alias G = Garnet::Graphics

    # The schema of *program*'s parameters under *id*, with *defaults* (the
    # program's zeroed parameters when nil) as each field's default.
    def self.schema(id : String, program : G::Fragment3D, *, defaults : G::ShaderParameters? = nil,
                    label : String? = nil, version : Int32 = 1) : Schema
      values = defaults || program.default_parameters
      fields = program.parameter_fields.map do |field|
        field(field, values.try { |parameters| encode(field, parameters) }).describe(group: attribute(field, "Group", 0).as?(String))
      end
      Schema.new(id, version, fields, label: label, category: "Materials",
        description: "Parameters of the #{program.name} fragment program")
    end

    # The schema and codec for a `Scene::Components::ShaderMaterial3D` drawing with *program*.
    def self.binding(id : String, program : G::Fragment3D, *, defaults : G::ShaderParameters? = nil,
                     label : String? = nil, version : Int32 = 1) : Binding(S::ShaderMaterial3D)
      base = defaults || program.default_parameters
      Binding(S::ShaderMaterial3D).new(schema(id, program, defaults: base, label: label, version: version),
        read: ->(properties : Properties) { S::ShaderMaterial3D.new(program, base.try { |values| decode(program, values, properties) }) },
        write: ->(component : S::ShaderMaterial3D) do
          values = {} of String => JSON::Any
          component.parameters.try do |parameters|
            component.program.parameter_fields.each { |field| values[field.name] = encode(field, parameters) }
          end
          values
        end)
    end

    # Registers *program* as the live-editable scene component *id*.
    def self.register(registry : Registry, id : String, program : G::Fragment3D, *,
                      defaults : G::ShaderParameters? = nil, label : String? = nil, version : Int32 = 1) : Nil
      registry.register_variant(binding(id, program, defaults: defaults, label: label, version: version), S::ShaderMaterial3D,
        owns: ->(component : S::ShaderMaterial3D) { component.program.same?(program) })
    end

    # Registers the engine's `Graphics::Materials3D` programs as `garnet.material.<name>`.
    def self.register_builtin(registry : Registry) : Nil
      builtins.each do |name, label, program, defaults|
        id = "garnet.material.#{name}"
        register(registry, id, program, defaults: defaults, label: "#{label} Material") unless registry.schema?(id)
      end
    end

    # The built-in fragment programs: name, label, program and default parameters.
    def self.builtins : Array(Tuple(String, String, G::Fragment3D, G::ShaderParameters?))
      materials = G::Materials3D
      # Terrain splat maps are data and must be linear; any texture gives the factory's default parameters.
      linear = G::Texture.new(G::Image.new(1, 1, Bytes[255, 255, 255, 255], color_space: :linear))
      [
        {"stylized_lit", "Stylized Lit", G::Materials3D::STYLIZED_LIT_PROGRAM, materials.stylized_lit.parameters},
        {"lit_sprite", "Lit Sprite", G::Materials3D::LIT_SPRITE_PROGRAM, materials.lit_sprite.parameters},
        {"terrain_splat", "Terrain Splat", G::Materials3D::TERRAIN_SPLAT_PROGRAM,
         materials.terrain_splat(G::Drawing.white, linear).parameters},
        {"stylized_water", "Stylized Water", G::Materials3D::STYLIZED_WATER_PROGRAM, materials.stylized_water.parameters},
        {"foliage_wind", "Foliage Wind", G::Materials3D::FOLIAGE_WIND_PROGRAM, materials.foliage_wind(G::Drawing.white).parameters},
        {"fire_particle", "Fire Particle", G::Materials3D::FIRE_PARTICLE_PROGRAM, materials.fire_particle.parameters},
        {"light_shaft", "Light Shaft", G::Materials3D::LIGHT_SHAFT_PROGRAM, materials.light_shaft.parameters},
      ] of Tuple(String, String, G::Fragment3D, G::ShaderParameters?)
    end

    private def self.field(field : G::ShaderField, default : JSON::Any?) : Field
      label = attribute(field, "Label", 0).as?(String) || humanize(field.name)
      kind = kind(field)
      return Field.array(field.name, Field.new("item", :number), default: default, label: label) if kind.array?
      if kind.number? || kind.vector2? || kind.vector3?
        minimum, maximum = attribute(field, "Range", 0).as?(Float64), attribute(field, "Range", 1).as?(Float64)
      end
      Field.new(field.name, kind, true, minimum, maximum, default: default, label: label)
    end

    private def self.attribute(field : G::ShaderField, name : String, index : Int32) : Float64 | String?
      field.attributes[name]?.try(&.[index]?)
    end

    private def self.kind(field : G::ShaderField) : FieldKind
      return FieldKind::Array if field.count || field.matrix_columns
      field.rows == 1 ? scalar_kind(field) : vector_kind(field)
    end

    private def self.scalar_kind(field : G::ShaderField) : FieldKind
      case field.scalar
      when "bool"  then FieldKind::Boolean
      when "float" then field.attributes.has_key?("Toggle") ? FieldKind::Boolean : FieldKind::Number
      else              FieldKind::Number
      end
    end

    private def self.vector_kind(field : G::ShaderField) : FieldKind
      return FieldKind::Array unless field.scalar == "float"
      color = field.attributes.has_key?("Color")
      case field.rows
      when 2 then FieldKind::Vector2
      when 3 then color ? FieldKind::Color : FieldKind::Vector3
      else        color ? FieldKind::Color : FieldKind::Array
      end
    end

    # *field*'s value in *parameters* as its schema's JSON form.
    def self.encode(field : G::ShaderField, parameters : G::ShaderParameters) : JSON::Any
      values = parameters.values(field)
      case kind(field)
      when .boolean?
        first = values.first
        JSON::Any.new(first.is_a?(Bool) ? first : first != 0)
      when .number?
        JSON::Any.new(number(values.first))
      else
        JSON::Any.new(values.map { |value| JSON::Any.new(number(value)) })
      end
    end

    private def self.number(value : G::ShaderParameters::Value) : Float64
      value.is_a?(Bool) ? (value ? 1.0 : 0.0) : value.to_f64
    end

    # *base* with every field *properties* holds.
    def self.decode(program : G::Fragment3D, base : G::ShaderParameters, properties : Properties) : G::ShaderParameters
      program.parameter_fields.reduce(base) do |parameters, field|
        next parameters unless properties.has?(field.name)
        parameters.with(field, values(field, properties.raw(field.name)))
      end
    end

    private def self.values(field : G::ShaderField, json : JSON::Any) : Array(G::ShaderParameters::Value)
      count = field.elements * field.components
      numbers = numbers(field, json)
      # A three-number colour fills a float4 with alpha 1.
      numbers << 1.0 if field.attributes.has_key?("Color") && field.rows == 4 && numbers.size == 3
      raise Error.new("#{field.name} takes #{count} values, not #{numbers.size}") unless numbers.size == count
      numbers.map { |item| scalar(field, item) }
    end

    # A boolean, a number or a list of numbers as numbers.
    private def self.numbers(field : G::ShaderField, json : JSON::Any) : Array(Float64)
      flag = json.as_bool?
      return [flag ? 1.0 : 0.0] unless flag.nil?
      if single = json.as_f? || json.as_i64?.try(&.to_f64)
        return [single]
      end
      list = json.as_a? || raise Error.new("#{field.name} must be a number or a list of numbers")
      list.map { |item| item.as_f? || item.as_i64?.try(&.to_f64) || raise Error.new("#{field.name} must hold numbers") }
    end

    private def self.scalar(field : G::ShaderField, number : Float64) : G::ShaderParameters::Value
      case field.scalar
      when "bool" then number != 0
      when "int"  then number.round.to_i32
      when "uint"
        raise Error.new("#{field.name} must not be negative") if number < 0
        number.round.to_u32
      else
        number.to_f32
      end
    end

    private def self.humanize(name : String) : String
      # Without regular expressions, which iOS builds cannot link.
      String.build do |io|
        name.each_char_with_index do |char, index|
          previous = index > 0 ? name[index - 1] : nil
          io << ' ' if char.uppercase? && previous && (previous.lowercase? || previous.ascii_number?)
          io << char
        end
      end.capitalize
    end
  end
end
