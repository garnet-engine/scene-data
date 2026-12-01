require "spec"
require "../src/garnet-scene-data/standard_3d"

private alias SD = Garnet::SceneData
private alias SC = Garnet::Scene::Components
private alias G = Garnet::Graphics

private def field(program : G::Fragment3D, name : String) : G::ShaderField
  program.parameter_field?(name) || raise "#{program.name} has no field #{name}"
end

private def present(parameters : G::ShaderParameters?) : G::ShaderParameters
  parameters || raise "Expected shader parameters"
end

private record FakeField, name : String, type : String, offset : Int32, count : Int32?,
  attributes : Hash(String, Array(Float64 | String))

# A parameter struct with every field kind, shaped like a generated one.
private struct EveryKindParameters
  SIZE   = 160
  COLOR  = {"Color" => [] of Float64 | String}
  NONE   = {} of String => Array(Float64 | String)
  FIELDS = [
    FakeField.new("glow", "float3", 0, nil, COLOR),
    FakeField.new("fade", "float4", 16, nil, COLOR),
    FakeField.new("offset", "float2", 32, nil, NONE),
    FakeField.new("axis", "float3", 48, nil, NONE),
    FakeField.new("on", "float", 60, nil, {"Toggle" => [] of Float64 | String}),
    FakeField.new("mode", "int", 64, nil, NONE),
    FakeField.new("weights", "float", 80, 2, NONE),
    FakeField.new("pose", "float4x4", 96, nil, NONE),
  ]
end

private def material_document(values : Hash(String, JSON::Any)) : String
  {
    "version" => 1,
    "root"    => {
      "id"       => "world",
      "children" => [
        {
          "id"         => "rock",
          "components" => [
            {"type" => "garnet.transform3d", "version" => 1, "values" => {"x" => 0.0}},
            {"type" => "garnet.material.stylized_lit", "version" => 1, "values" => values},
          ],
        },
      ],
    },
  }.to_json
end

describe Garnet::SceneData::ShaderMaterials do
  it "derives inspector fields from a program's reflected parameters" do
    registry = SD::Registry.new
    SD::Standard3D.register(registry)
    schema = registry.schema("garnet.material.stylized_lit")
    schema.label.should eq("Stylized Lit Material")
    schema.category.should eq("Materials")
    fields = schema.fields.to_h { |field| {field.key, field} }
    fields.keys.should eq(%w[waterY wetLine specularStrength worldVariation])
    fields["wetLine"].kind.should eq(SD::FieldKind::Boolean)
    strength = fields["specularStrength"]
    {strength.kind, strength.minimum, strength.maximum, strength.label}.should eq({SD::FieldKind::Number, 0.0, 2.0, "Specular strength"})
    # Defaults come from the Materials3D factory, not zeros.
    (strength.default || raise "Expected a default").as_f.should be_close(0.35, 1e-6)
    (fields["worldVariation"].default || raise "Expected a default").as_f.should be_close(0.08, 1e-6)
    %w[lit_sprite terrain_splat stylized_water foliage_wind fire_particle light_shaft].each do |name|
      registry.schema("garnet.material.#{name}").fields.should_not be_empty
    end
    registry.live_editable?("garnet.material.stylized_lit").should be_true
  end

  it "maps colours, vectors, toggles, integers and arrays" do
    program = G::Fragment3D.new(G::Shaders::Mesh3D::MESH3D_FRAGMENT, EveryKindParameters)
    schema = SD::ShaderMaterials.schema("test.every_kind", program)
    schema.fields.map { |field| {field.key, field.kind} }.should eq([
      {"glow", SD::FieldKind::Color}, {"fade", SD::FieldKind::Color}, {"offset", SD::FieldKind::Vector2},
      {"axis", SD::FieldKind::Vector3}, {"on", SD::FieldKind::Boolean}, {"mode", SD::FieldKind::Number},
      {"weights", SD::FieldKind::Array}, {"pose", SD::FieldKind::Array},
    ])
    schema.field?("offset").try(&.label).should eq("Offset")
    values = {
      "glow"    => JSON::Any.new([0.5, 0.25, 1.0].map { |value| JSON::Any.new(value) }),
      "fade"    => JSON::Any.new([1.0, 0.0, 0.0].map { |value| JSON::Any.new(value) }),
      "on"      => JSON::Any.new(true),
      "mode"    => JSON::Any.new(2.0),
      "weights" => JSON::Any.new([0.1, 0.9].map { |value| JSON::Any.new(value) }),
    }
    binding = SD::ShaderMaterials.binding("test.every_kind", program)
    component = binding.read(SD::Properties.new(values, {} of String => Garnet::Entity))
    parameters = present(component.parameters)
    field = ->(name : String) { field(program, name) }
    parameters.values(field.call("glow")).should eq([0.5_f32, 0.25_f32, 1_f32])
    parameters.values(field.call("fade")).should eq([1_f32, 0_f32, 0_f32, 1_f32])
    parameters.values(field.call("on")).should eq([1_f32])
    parameters.values(field.call("mode")).should eq([2])
    parameters.values(field.call("weights")).should eq([0.1_f32, 0.9_f32])
    written = binding.write(component)
    written["on"].as_bool.should be_true
    written["mode"].as_f.should eq(2.0)
    written["pose"].as_a.size.should eq(16)
    expect_raises(SD::Error, /weights takes 2 values, not 3/) do
      binding.read(SD::Properties.new({"weights" => JSON::Any.new([1.0, 2.0, 3.0].map { |value| JSON::Any.new(value) })}, {} of String => Garnet::Entity))
    end
  end

  it "builds, live-edits and draws a mesh with the program's parameters" do
    registry = SD::Registry.new
    SD::Standard3D.register(registry)
    doc = SD::Document.new(registry, material_document({"specularStrength" => JSON::Any.new(1.25), "wetLine" => JSON::Any.new(true)}))
    rock = doc.preview["rock"]
    component = rock[SC::ShaderMaterial3D]
    program = G::Materials3D::STYLIZED_LIT_PROGRAM
    component.program.should be(program)
    values = present(component.parameters)
    values.values(field(program, "specularStrength")).should eq([1.25_f32])
    values.values(field(program, "wetLine")).should eq([true])
    values.values(field(program, "worldVariation")).first.as(Float32).should be_close(0.08_f32, 1e-6_f32)

    doc.edit_live { |draft| draft.set("rock", "garnet.material.stylized_lit", "specularStrength", JSON::Any.new(0.5)) }
    edited = present(doc.preview["rock"][SC::ShaderMaterial3D].parameters)
    edited.values(field(program, "specularStrength")).should eq([0.5_f32])

    rock << SC::MeshDrawable3D.new(G::Mesh3D::PLANE, G::Material3D.new(tint: Garnet::Color.new(1_f32, 0_f32, 0_f32, 1_f32)))
    material = doc.preview["rock"][SC::ShaderMaterial3D].apply(rock[SC::MeshDrawable3D].material)
    material.program.should be(program)
    material.parameters.should eq(edited)
    material.tint.red.should eq(1_f32)

    type, encoded = registry.encode?(doc.preview["rock"][SC::ShaderMaterial3D]) || raise "Expected an encodable material"
    type.should eq("garnet.material.stylized_lit")
    encoded["specularStrength"].as_f.should eq(0.5)
  end

  it "rejects values that do not fit a field" do
    registry = SD::Registry.new
    SD::Standard3D.register(registry)
    expect_raises(Exception, /specularStrength/) do
      SD::Document.new(registry, material_document({"specularStrength" => JSON::Any.new("bright")}))
    end
  end

  it "checks a component's parameters against its program" do
    expect_raises(ArgumentError, /takes 16 bytes of parameters, not 32/) do
      SC::ShaderMaterial3D.new(G::Materials3D::STYLIZED_LIT_PROGRAM, G::ShaderParameters.zeroed(32))
    end
    plain = G::Fragment3D.new(G::Shaders::Mesh3D::MESH3D_FRAGMENT)
    SC::ShaderMaterial3D.new(plain).parameters.should be_nil
    expect_raises(ArgumentError, /declares no parameters/) { SC::ShaderMaterial3D.new(plain, G::ShaderParameters.zeroed(16)) }
  end

  it "keeps variant schemas apart from single registrations of the same type" do
    registry = SD::Registry.new
    program = G::Materials3D::FIRE_PARTICLE_PROGRAM
    registry.register(SD::ShaderMaterials.binding("test.single", program), SC::ShaderMaterial3D) { |component| component }
    expect_raises(ArgumentError, /already registered as a single scene component/) do
      SD::ShaderMaterials.register(registry, "test.variant", program)
    end
    variants = SD::Registry.new
    SD::ShaderMaterials.register(variants, "test.fire", program)
    expect_raises(ArgumentError, /Already registered scene component test.fire/) do
      SD::ShaderMaterials.register(variants, "test.fire", program)
    end
    SD::ShaderMaterials.register(variants, "test.shaft", G::Materials3D::LIGHT_SHAFT_PROGRAM)
    variants.schema_id?(SC::ShaderMaterial3D.new(G::Materials3D::LIGHT_SHAFT_PROGRAM)).should eq("test.shaft")
    variants.schema_id?(SC::ShaderMaterial3D.new(program)).should eq("test.fire")
    variants.schema_id?(SC::ShaderMaterial3D.new(G::Materials3D::STYLIZED_LIT_PROGRAM)).should be_nil
  end
end
