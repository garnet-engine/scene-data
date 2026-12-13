require "spec"
require "file_utils"
require "../src/garnet-scene-data/runtime"

describe Garnet::SceneData::LoaderPlugin do
  it "leaves unrelated scenes and media unopened when a player supplies a runtime catalog" do
    root = File.join(Dir.tempdir, "garnet-catalog-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    File.write(File.join(root, "jetty.json"), %({"version":1,"root":{"id":"mooring"}}))
    assets = Garnet::Content::Manifest.new([
      Garnet::Content::Asset.new("harbor", "jetty.json", kind: "scene"),
      Garnet::Content::Asset.new("inland", "town.json", kind: "scene", guid: "town-guid"),
      Garnet::Content::Asset.new("apple", "apple.glb", kind: "model"),
    ])
    world = Garnet::World.new
    world.add_resource(Garnet::SceneData::RuntimeCatalog.new(root, assets))
    registry = Garnet::SceneData::Registry.new
    manager = Garnet::SceneData::SceneManager.new(world, registry)
    manager.load("harbor")["mooring"].dead?.should be_false
    registry.asset_kind?("apple").should eq("model")
    registry.scene_assets.should contain("inland")
    manager.database.should be_nil
    # The far scene did not exist at startup. Its nested prefab is read
    # when the scene is requested, even when using the GUID or path.
    File.write(File.join(root, "town.json"), %({"version":1,"root":{"id":"town","children":[{"id":"pier","instance":"harbor"}]}}))
    load = manager.load_async("town-guid")
    deadline = Time.instant + 5.seconds
    until load.done?
      manager.poll
      fail "Timed out loading town" if Time.instant > deadline
      Fiber.yield
    end
    load.state.loaded?.should be_true
    (load.scene || fail "Missing town").instance["pier"].dead?.should be_false
    manager.load("town.json")["town"].dead?.should be_false
    registry.replace_scene_asset("inland", %({"version":1,"root":{"id":"lighthouse"}}))
    manager.load("inland")["lighthouse"].dead?.should be_false
  ensure
    world.try &.close
    FileUtils.rm_rf(root) if root
  end

  it "rejects a scene alias that could load two different scenes" do
    assets = Garnet::Content::Manifest.new([
      Garnet::Content::Asset.new("port", "harbor.json", kind: "scene"),
      Garnet::Content::Asset.new("harbor.json", "village.json", kind: "scene"),
    ])
    expect_raises(ArgumentError, "Ambiguous scene reference harbor.json") do
      Garnet::SceneData::RuntimeCatalog.new(Dir.current, assets)
    end
  end

  it "starts with the plugin's scene, then GARNET_SCENE, then the scene a build profile compiled in" do
    plugin = Garnet::SceneData::LoaderPlugin
    plugin.startup_scene("menu", "debug_room", "title").should eq "menu"
    plugin.startup_scene(nil, "debug_room", "title").should eq "debug_room"
    plugin.startup_scene(nil, "", "title").should eq "title"
    plugin.startup_scene(nil, nil, "title").should eq "title"
    plugin.startup_scene(nil, nil, "").should be_nil
  end

  it "finds the project of a macOS bundle and of a Windows or Linux package beside the executable" do
    root = File.join(Dir.tempdir, "garnet-startup-#{Random::Secure.hex(6)}")
    begin
      package = File.join(root, "Kite")
      Dir.mkdir_p(package)
      File.write(File.join(package, Garnet::CLI::Project::FILENAME), "{}")
      bundle = File.join(root, "Kite.app", "Contents")
      Dir.mkdir_p(File.join(bundle, "MacOS"))
      Dir.mkdir_p(File.join(bundle, "Resources"))
      File.write(File.join(bundle, "Resources", Garnet::CLI::Project::FILENAME), "{}")
      bare = File.join(root, "bare")
      Dir.mkdir_p(bare)
      plugin = Garnet::SceneData::LoaderPlugin
      plugin.resolve_project_dir(nil, File.join(package, "kite.exe")).should eq package
      plugin.resolve_project_dir(nil, File.join(bundle, "MacOS", "Kite")).should eq File.join(bundle, "Resources")
      plugin.resolve_project_dir("somewhere", File.join(package, "kite.exe")).should eq File.expand_path("somewhere")
      Dir.cd(bare) { plugin.resolve_project_dir(nil, File.join(bare, "kite")) }.should eq Garnet::CLI::Project.find(bare)
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
