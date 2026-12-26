require "spec"
require "../src/garnet-scene-data/standard_3d"

module MaterialAssetsSpec
  alias SD = Garnet::SceneData

  WOOD = <<-JSON
    {"version": 1, "schema": "garnet.material_asset", "schema_version": 1,
     "value": {"tint": [0.5, 0.3, 0.1, 1], "double_sided": false, "alpha": "cutout", "cutoff": 0.4}}
    JSON

  DARK_WOOD = <<-JSON
    {"version": 1, "schema": "garnet.material_asset", "schema_version": 1,
     "value": {"base": "wood", "tint": [0.2, 0.1, 0.05, 1]}}
    JSON

  LIGHTMAPPED = <<-JSON
    {"version": 1, "schema": "garnet.material_asset", "schema_version": 1,
     "value": {"uv_set": 1}}
    JSON

  LIGHTMAPPED_CHILD = <<-JSON
    {"version": 1, "schema": "garnet.material_asset", "schema_version": 1,
     "value": {"base": "lightmapped", "tint": [1, 0, 0, 1]}}
    JSON

  GLOSSY = <<-JSON
    {"version": 1, "schema": "garnet.material_asset.stylized_lit", "schema_version": 1, "value": {}}
    JSON

  def self.registry : SD::Registry
    registry = SD::Registry.new
    SD::Standard3D.register(registry)
    registry
  end
end

describe Garnet::SceneData::MaterialAssets do
  it "keeps a valid mesh material when a canvas texture disappears" do
    registry = MaterialAssetsSpec.registry
    schema = "garnet.material_asset.stylized_lit"
    program, _ = registry.material_programs[schema]
    registry.material_canvases[schema] = Garnet::Graphics::Fragment2D.custom("glossCanvas", spirv: program.spirv, parameter_size: program.parameter_size + 16)
    meshes = Garnet::Scene::MaterialLibrary3D.new
    canvas = Garnet::Scene::MaterialLibrary2D.new
    sources = {"glossy" => MaterialAssetsSpec::GLOSSY}
    Garnet::SceneData::MaterialAssets.publish(registry, sources, meshes, canvas).should be_empty
    canvas.ids.should contain("glossy")
    registry.material_samplers[schema] = [Garnet::SceneData::MaterialGraphCompiler::ReflectedTexture.new("detail", 0, "missing")]
    failures = Garnet::SceneData::MaterialAssets.publish(registry, sources, meshes, canvas)
    failures["glossy"].message.should match(/Missing canvas texture detail/)
    canvas.ids.should be_empty
    meshes.ids.should contain("glossy")
  end

  it "resolves materials and instances that override their base" do
    registry = MaterialAssetsSpec.registry
    library = Garnet::Scene::MaterialLibrary3D.new
    sources = {"wood" => MaterialAssetsSpec::WOOD, "dark_wood" => MaterialAssetsSpec::DARK_WOOD, "glossy" => MaterialAssetsSpec::GLOSSY}
    Garnet::SceneData::MaterialAssets.publish(registry, sources, library).should be_empty
    wood = library["wood"]? || fail "No wood"
    wood.tint.should eq(Garnet::Color.new(0.5_f32, 0.3_f32, 0.1_f32, 1_f32))
    wood.alpha.should eq(Garnet::Graphics::Alpha3D::Cutout)
    wood.cutoff.should eq(0.4_f32)
    wood.double_sided?.should be_false
    dark = library["dark_wood"]? || fail "No dark wood"
    dark.tint.should eq(Garnet::Color.new(0.2_f32, 0.1_f32, 0.05_f32, 1_f32))
    dark.alpha.should eq(Garnet::Graphics::Alpha3D::Cutout) # inherited
    dark.double_sided?.should be_false
    glossy = library["glossy"]? || fail "No glossy"
    glossy.program.should eq(Garnet::Graphics::Materials3D::STYLIZED_LIT_PROGRAM)
    glossy.parameters.should_not be_nil

    edited = MaterialAssetsSpec::WOOD.sub("\"cutout\"", "\"opaque\"")
    Garnet::SceneData::MaterialAssets.publish(registry, sources.merge({"wood" => edited}), library)
    library["dark_wood"]?.try(&.alpha).should eq(Garnet::Graphics::Alpha3D::Opaque)
  end

  it "picks the UV set a material's texture samples" do
    registry = MaterialAssetsSpec.registry
    library = Garnet::Scene::MaterialLibrary3D.new
    sources = {"wood" => MaterialAssetsSpec::WOOD, "lightmapped" => MaterialAssetsSpec::LIGHTMAPPED,
               "child" => MaterialAssetsSpec::LIGHTMAPPED_CHILD,
               "rounded" => MaterialAssetsSpec::LIGHTMAPPED.sub("1}}", "2.4}}"),
               "outside" => MaterialAssetsSpec::LIGHTMAPPED.sub("1}}", "7}}")}
    errors = Garnet::SceneData::MaterialAssets.publish(registry, sources, library)
    errors.keys.should eq(["outside"]) # beyond the four sets meshes carry
    library["wood"]?.should_not(be_nil).uv_set.should eq(0)
    library["lightmapped"]?.should_not(be_nil).uv_set.should eq(1)
    library["child"]?.should_not(be_nil).uv_set.should eq(1) # inherited
    library["rounded"]?.should_not(be_nil).uv_set.should eq(2)
    field = Garnet::SceneData::MaterialAssets.common_fields.find! { |entry| entry.key == "uv_set" }
    {field.minimum, field.maximum, field.step}.should eq({0.0, 3.0, 1.0})
    registry.data_schema(Garnet::SceneData::MaterialAssets::PREFIX + "stylized_lit").fields.map(&.key).should contain("uv_set")
  end

  it "filters invalid parents and flattens nested authoring without changing the original chain" do
    sources = {
      "wood"   => MaterialAssetsSpec::WOOD,
      "dark"   => MaterialAssetsSpec::DARK_WOOD,
      "leaf"   => MaterialAssetsSpec::LIGHTMAPPED_CHILD.sub("lightmapped", "dark"),
      "glossy" => MaterialAssetsSpec::GLOSSY,
      "broken" => MaterialAssetsSpec::DARK_WOOD.sub("wood", "missing"),
    }
    resolver = Garnet::SceneData::MaterialAssets::Resolver.new(MaterialAssetsSpec.registry, sources)
    resolver.valid_base?("leaf", "wood").should be_true
    %w[wood dark leaf glossy broken].each do |id|
      resolver.valid_base?("wood", id).should be_false
    end
    explicit = resolver.independent_values("leaf")
    explicit.keys.sort!.should eq(%w[alpha cutoff double_sided tint])
    explicit["tint"].as_a.first.as_i.should eq(1)
    explicit["double_sided"].as_bool.should be_false
    resolver.inheritance_chain("leaf").should eq(%w[leaf dark wood])
  end

  it "reports cycles, mixed schemas and unknown bases without publishing them" do
    registry = MaterialAssetsSpec.registry
    library = Garnet::Scene::MaterialLibrary3D.new
    loop_source = MaterialAssetsSpec::DARK_WOOD.sub("\"wood\"", "\"dark_wood\"")
    mixed = MaterialAssetsSpec::GLOSSY.sub("{}", %({"base": "wood"}))
    sources = {"wood" => MaterialAssetsSpec::WOOD, "dark_wood" => loop_source, "glossy" => mixed,
               "orphan" => MaterialAssetsSpec::DARK_WOOD.sub("\"wood\"", "\"missing\"")}
    failures = Garnet::SceneData::MaterialAssets.publish(registry, sources, library)
    failures.keys.sort!.should eq(%w[dark_wood glossy orphan])
    failures["dark_wood"].message.to_s.should contain("its own base")
    failures["glossy"].message.to_s.should contain("can't be based on")
    library.ids.should eq(["wood"])
  end

  it "imports material assets with a thumbnail and builds the material component" do
    registry = MaterialAssetsSpec.registry
    importer = Garnet::SceneData::MaterialImporter.new(registry)
    importer.kind.should eq("material")
    source = Garnet::Content::MemorySource.new(MaterialAssetsSpec::WOOD.to_slice)
    output = IO::Memory.new
    importer.import(source, JSON::Any.new({} of String => JSON::Any), output)
    output.to_s.should eq(MaterialAssetsSpec::WOOD)
    bytes = importer.thumbnail(source, JSON::Any.new({} of String => JSON::Any)) || fail "No thumbnail"
    image = Garnet::Graphics::Thumbnail.decode(bytes) || fail "Bad thumbnail"
    image.bytes.each_slice(4).any? { |pixel| pixel[3] > 0 }.should be_true

    scene = registry.build(JSON.parse(<<-JSON))
      {"version": 1, "root": {"id": "crate", "components": [
        {"type": "garnet.material3d", "version": 1, "values": {"slots": ["", "brass"]}}]}}
      JSON
    ref = scene.root[Garnet::Scene::Components::MaterialRef3D]
    ref.material_for(1).should eq("brass")
    ref.material_for(0).should be_nil
  end
end
