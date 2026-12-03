require "spec"
require "../src/garnet-scene-data"
require "../src/garnet-scene-data/standard_3d"

describe Garnet::SceneData::Standard3D::Decal3D do
  it "registers garnet.decal3d and instantiates a live Scene::Components::Decal3D" do
    albedo = Garnet::Graphics::Texture.new(Garnet::Graphics::Image.new(2, 2, Bytes.new(16, 255_u8)))
    normal = Garnet::Graphics::Texture.new(Garnet::Graphics::Image.new(2, 2, Bytes.new(16, 128_u8), color_space: Garnet::Graphics::ColorSpace::Linear))
    orm = Garnet::Graphics::Texture.new(Garnet::Graphics::Image.new(2, 2, Bytes.new(16, 200_u8), color_space: Garnet::Graphics::ColorSpace::Linear))
    textures = {"albedo" => albedo, "normal" => normal, "orm" => orm}

    registry = Garnet::SceneData::Registry.new
    registry.asset("albedo", "texture")
    registry.asset("normal", "texture")
    registry.asset("orm", "texture")
    Garnet::SceneData::Standard3D.register(registry, texture_resolver: ->(id : String) { textures[id]? })

    source = {
      "version" => 1,
      "root"    => {
        "id"         => "root",
        "name"       => "Root",
        "components" => [] of String,
        "children"   => [
          {
            "id"         => "decal",
            "name"       => "Moss",
            "components" => [
              {
                "type"    => "garnet.decal3d",
                "version" => 1,
                "values"  => {
                  "albedo"       => "albedo",
                  "normal_map"   => "normal",
                  "orm_map"      => "orm",
                  "size"         => [2.0, 2.0, 1.0],
                  "opacity"      => 0.85,
                  "roughness"    => 0.6,
                  "angle_cutoff" => 0.25,
                },
              },
            ],
          },
        ],
      },
    }.to_json

    doc = Garnet::SceneData::Document.new(registry, source)
    world = Garnet::World.new
    world.adopt(doc.preview.root)
    entity = doc.preview["decal"]
    decal = entity[Garnet::Scene::Components::Decal3D]
    decal.albedo.should eq(albedo)
    decal.normal_map.should eq(normal)
    decal.orm_map.should eq(orm)
    decal.size.should eq(Garnet::Math::Vec3.new(2_f32, 2_f32, 1_f32))
    decal.opacity.should be_close(0.85_f32, 1e-5_f32)
  end
end
