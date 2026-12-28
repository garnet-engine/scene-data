require "spec"
require "file_utils"
require "../src/garnet-scene-data/runtime"

describe Garnet::SceneData::LoaderPlugin do
  it "loads a baked canvas material and its inherited instance from the packaged catalog" do
    root = File.join(Dir.tempdir, "garnet-canvas-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard2D.register(registry)
    Garnet::SceneData::Standard3D.register(registry)
    program, defaults = registry.material_programs["garnet.material_asset.stylized_lit"]
    canvas = Garnet::Graphics::Fragment2D.custom("leafCanvas", spirv: program.spirv, parameter_size: program.parameter_size + 16)
    packed = Garnet::SceneData::MaterialProgram.dump("leaf", program, defaults, canvas: canvas)
    File.write(File.join(root, "leaf.matprog.json"), packed)
    File.write(File.join(root, "parent.json"), %({"version":1,"schema":"garnet.material_asset.leaf","schema_version":1,"value":{"tint":[1,0.25,0,1]}}))
    File.write(File.join(root, "child.json"), %({"version":1,"schema":"garnet.material_asset.leaf","schema_version":1,"value":{"base":"parent","alpha":"additive"}}))
    File.write(File.join(root, "scene.json"), <<-JSON)
      {"version":1,"root":{"id":"group","components":[
        {"type":"garnet.post_process2d","version":1,"values":{"material":"parent"}}],
        "children":[{"id":"cam","components":[
          {"type":"garnet.camera3d","version":1,"values":{}},
          {"type":"garnet.camera_material3d","version":1,"values":{"material":"child"}}]},
          {"id":"leaf","components":[
          {"type":"garnet.sprite2d","version":1,"values":{"width":8,"height":8}},
          {"type":"garnet.material2d","version":1,"values":{"material":"child"}}]}]}}
      JSON
    manifest = Garnet::Content::Manifest.new([
      Garnet::Content::Asset.new("stage", "scene.json", kind: "scene"),
      Garnet::Content::Asset.new("program", "leaf.matprog.json", kind: "material_program"),
      Garnet::Content::Asset.new("parent", "parent.json", kind: "material"),
      Garnet::Content::Asset.new("child", "child.json", kind: "material"),
    ])
    world = Garnet::World.new
    world.add_resource(Garnet::SceneData::RuntimeCatalog.new(root, manifest))
    manager = Garnet::SceneData::SceneManager.new(world, registry)
    instance = manager.load("stage")
    scene = Garnet::Scene.new
    library = world.resource(Garnet::Scene::MaterialLibrary2D)
    library.advance(0.75)
    camera = instance["cam"]
    camera[Garnet::Scene::Components::PostProcessRef3D].resolve(camera).should be((library["child"]? || fail "Missing child").pass)
    effect = scene.extract(instance.root)[0].as(Garnet::Graphics::EffectsOp)
    effect.chain.effects.first.should be((library["parent"]? || fail "Missing parent").pass)
    effect.content[0].as(Garnet::Graphics::PrimitiveOp).primitive.each_draw do |draw|
      draw.material.tint.should eq(Garnet::Color.new(1, 0.25, 0, 1))
      draw.blend.additive?.should be_true
      pass = draw.material.effect.as(Garnet::Graphics::CanvasShaderPass)
      pass.fragment.name.should eq("leafCanvas")
      IO::ByteFormat::SystemEndian.decode(Float32, pass.parameter_bytes[-16, 4]).should eq(0.75_f32)
    end
    # Removing the last asset also removes its animated sampler.
    sources = {} of String => String
    Garnet::SceneData::MaterialAssets.publish(registry, sources, world.resource(Garnet::Scene::MaterialLibrary3D), library)
    library.ids.should be_empty
    scene.extract(instance.root)[0].should be_a(Garnet::Graphics::PrimitiveOp)
  ensure
    world.try &.close
    FileUtils.rm_rf(root) if root
  end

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

  it "publishes clips and state machines by ID and path when the player uses a manifest" do
    root = File.join(Dir.tempdir, "garnet-animation-catalog-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    clip = Garnet::SceneData::AnimClipDocument.blank("heave", 4.4)
    graph = Garnet::SceneData::AnimGraphDocument.blank("anim.heave")
    File.write(File.join(root, "heave.anim.json"), clip.clip.to_json_any.to_json)
    File.write(File.join(root, "boat.animgraph.json"), graph.graph.to_json_any.to_json)
    manifest = Garnet::Content::Manifest.new([
      Garnet::Content::Asset.new("anim.heave", "heave.anim.json", kind: "anim"),
      Garnet::Content::Asset.new("animgraph.boat", "boat.animgraph.json", kind: "animgraph"),
      Garnet::Content::Asset.new("far", "unloaded.json", kind: "scene"),
    ])
    world = Garnet::World.new
    world.add_resource(Garnet::SceneData::RuntimeCatalog.new(root, manifest))
    world.add_resource(Garnet::SceneData::AnimationLibrary.new)
    manager = Garnet::SceneData::SceneManager.new(world, Garnet::SceneData::Registry.new)
    manager.prepare_project
    manager.database.should be_nil
    library = world.resource(Garnet::SceneData::AnimationLibrary)
    library.clip?("anim.heave").try(&.duration).should eq(4.4)
    library.clip?("heave.anim.json").should eq(library.clip?("anim.heave"))
    library.graph?("animgraph.boat").should_not be_nil
    library.graph?("boat.animgraph.json").should eq(library.graph?("animgraph.boat"))
    revision = library.revision
    manager.prepare_project
    library.revision.should eq(revision)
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

describe Garnet::SceneData::SceneManager do
  it "updates inherited canvas passes when switching packaged quality and rejects invalid replacements" do
    root = File.join(Dir.tempdir, "garnet-quality-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(root)
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::MaterialAssets.register(registry)
    program, defaults = registry.material_programs["garnet.material_asset.stylized_lit"]
    doc = Garnet::SceneData::MaterialGraphDocument.blank("sprite")
    doc.apply_json(JSON.parse(<<-JSON).as_a)
      [{"op":"set_domain","quality_mode":"both"},
       {"op":"add_node","type":"quality_branch","id":"detail","inputs":{"low":[1,0,0,1],"high":[0,1,0,1]}},
       {"op":"connect","from":["detail","out"],"to":["out","color"]}]
      JSON
    result = Garnet::SceneData::MaterialGraphCompiler.compile(doc, id: "leaf")
    schema = "garnet.material_asset.leaf"
    high, low = %w[high low].map do |name|
      stage = Garnet::Graphics::Fragment2D.custom(name, spirv: program.spirv, parameter_size: program.parameter_size + 16)
      scratch = Garnet::SceneData::Registry.new
      scratch.install_material_program(schema, {program, defaults}, stage)
      scratch
    end
    packed = Garnet::SceneData::MaterialProgram.dump(result, high, alternate: low)
    File.write(File.join(root, "leaf.matprog.json"), packed)
    File.write(File.join(root, "parent.json"), %({"version":1,"schema":"#{schema}","schema_version":1,"value":{}}))
    File.write(File.join(root, "child.json"), %({"version":1,"schema":"#{schema}","schema_version":1,"value":{"base":"parent"}}))
    manifest = Garnet::Content::Manifest.new([
      Garnet::Content::Asset.new("program", "leaf.matprog.json", kind: "material_program"),
      Garnet::Content::Asset.new("parent", "parent.json", kind: "material"),
      Garnet::Content::Asset.new("child", "child.json", kind: "material"),
    ])
    world = Garnet::World.new
    world.add_resource(Garnet::SceneData::RuntimeCatalog.new(root, manifest))
    manager = Garnet::SceneData::SceneManager.new(world, registry)
    manager.material_quality = "mobile"
    manager.prepare_project
    library = world.resource(Garnet::Scene::MaterialLibrary2D)
    (library["child"]? || fail "Missing inherited pass").pass.fragment.name.should eq("low")
    manager.material_quality = "desktop"
    (library["child"]? || fail "Missing inherited pass").pass.fragment.name.should eq("high")
    expect_raises(ArgumentError) { manager.material_quality = "bogus" }
    broken = JSON.parse(packed)
    broken["low"].as_h["defaults"] = JSON::Any.new(Base64.strict_encode(Bytes.new(program.parameter_size, 1_u8)))
    expect_raises(ArgumentError, /layouts disagree/) { Garnet::SceneData::MaterialProgram.load(broken.to_json, registry) }
    registry.material_quality.should eq("desktop")
    registry.material_canvases[schema].name.should eq("high")
    fixed = Garnet::SceneData::MaterialProgram.dump("leaf", program, defaults, canvas: high.material_canvases[schema])
    Garnet::SceneData::MaterialProgram.load(fixed, registry)
    manager.material_quality = "low"
    (library["child"]? || fail "Missing inherited pass").pass.fragment.name.should eq("high")
  ensure
    world.try &.close
    FileUtils.rm_rf(root) if root
  end
end
