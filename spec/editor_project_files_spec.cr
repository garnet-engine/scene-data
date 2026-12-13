require "spec"
require "file_utils"
require "../src/garnet-scene-data/editor/headless"

# A project folder whose path `Dir.glob` would read as pattern syntax: `[...]`
# and `{...}` here, as Windows' `\` separators are.
private def with_media_project(&)
  root = File.join(Dir.tempdir, "garnet [media] {#{Random::Secure.hex(6)}}")
  {"luts", "models", "maps", "sprites", File.join("textures", "deep")}.each { |dir| Dir.mkdir_p(File.join(root, "assets", dir)) }
  File.write(File.join(root, "garnet.project.json"), <<-JSON)
    {"schema":1,"name":"Media Test","app_id":"org.example.media","executable":"MediaTest","entry":"game.cr",
     "assets":{"roots":["assets"]},"scenes":{"paths":[],"start":"level"},
     "targets":{"desktop":{"platform":"desktop","backend":"gl"}}}
    JSON
  File.write(File.join(root, "game.cr"), "")
  {"luts/morning.png", "models/arch_wall.glb", "models/Tree_Oak.GLTF", "models/notes.txt",
   "maps/overworld.tmj", "maps/dungeon.tmx", "maps/terrain.tsj", "maps/props.tsx",
   "sprites/hero.aseprite", "sprites/slime.ase",
   "textures/deep/stone.png", "textures/deep/unsupported.webp"}.each do |path|
    File.write(File.join(root, "assets", path), "x")
  end
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

describe Garnet::Editor::Project do
  it "registers media files under assets/, in folders whose names look like glob patterns" do
    with_media_project do |root|
      project = Garnet::Editor::Project.open(root)
      registry = Garnet::SceneData::Registry.new
      database = project.database(registry)
      project.register_assets(registry, database, {} of String => Garnet::Editor::Artifact)

      registry.asset_kind?("luts/morning.png").should eq "lut"
      registry.asset_kind?("models/arch_wall.glb").should eq "model"
      registry.asset_kind?("models/Tree_Oak.GLTF").should eq "model"
      registry.asset_kind?("maps/overworld.tmj").should eq "tilemap"
      registry.asset_kind?("maps/dungeon.tmx").should eq "tilemap"
      registry.asset_kind?("maps/terrain.tsj").should eq "tileset"
      registry.asset_kind?("maps/props.tsx").should eq "tileset"
      registry.asset_kind?("sprites/hero.aseprite").should eq "spritesheet"
      registry.asset_kind?("sprites/slime.ase").should eq "spritesheet"
      registry.asset_kind?("textures/deep/stone.png").should eq "texture"
      registry.asset_kind?("textures/deep/unsupported.webp").should be_nil
      registry.asset_kind?("models/notes.txt").should be_nil
    end
  end
end
