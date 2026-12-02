require "spec"
require "file_utils"
require "../src/garnet-scene-data/runtime"

module StreamingSpec
  def self.scene(root : String, children : Array(Hash(String, JSON::Any)) = [] of Hash(String, JSON::Any)) : String
    nodes = [{"id" => JSON::Any.new("#{root}_cam"), "components" => JSON.parse(<<-JSON)}] + children
      [{"type": "garnet.transform3d", "version": 1, "values": {"y": 4}},
       {"type": "garnet.camera3d", "version": 1, "values": {}}]
      JSON
    {"version" => 1, "root" => {"id" => root, "children" => nodes}}.to_json
  end

  # A zone whose trigger switches to *target*.
  def self.gate(target : String) : Hash(String, JSON::Any)
    JSON.parse(<<-JSON).as_h
      {"id": "gate", "components": [
        {"type": "garnet.transform3d", "version": 1, "values": {}},
        {"type": "garnet.trigger_zone", "version": 1, "values": {"radius": 1,
          "on_enter": {"id": "garnet.load_scene", "version": 1, "values": {"scene": "#{target}", "spawn": "dock"}}}}]}
      JSON
  end

  # A project with an island scene that can switch to the harbor, and a cave.
  def self.with_world(&)
    tmp = File.join(Dir.tempdir, "garnet-streaming-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(tmp, "scenes"))
    File.write(File.join(tmp, "scenes", "island.json"), scene("island", [gate("scenes/harbor.json")]))
    File.write(File.join(tmp, "scenes", "harbor.json"), scene("harbor"))
    File.write(File.join(tmp, "scenes", "cave.json"), scene("cave"))
    File.write(File.join(tmp, "garnet.project.json"), {
      "schema" => 1, "name" => "Streaming", "app_id" => "org.garnet.streaming",
      "assets" => {"roots" => ["."]}, "scenes" => {"start" => "scenes/island.json"},
      "targets" => {"desktop" => {"platform" => "desktop", "backend" => "gl"}},
    }.to_json)
    world = Garnet::World.new
    world.add_plugin(Garnet::Input::Plugin.new)
    world.add_plugin(Garnet::SceneData::SchemaPlugin.new)
    world.add_plugin(Garnet::SceneData::LoaderPlugin.new(project_dir: tmp))
    world.add_plugin(Garnet::SceneData::TriggersPlugin.new)
    yield world, world.resource(Garnet::SceneData::SceneManager)
  ensure
    FileUtils.rm_rf(tmp) if tmp
  end
end

# Runs frames until *done* holds; builds may finish on worker threads.
private def frames_until(world : Garnet::World, &done : -> Bool) : Nil
  deadline = Time.instant + 10.seconds
  until done.call
    raise "Timed out waiting for background work" if Time.instant > deadline
    world.frame(0.016_f32)
    sleep 1.millisecond
  end
end

describe Garnet::SceneData::SceneManager do
  it "keeps several scenes loaded, each unloaded or made active separately" do
    StreamingSpec.with_world do |world, manager|
      world.frame(0.016_f32)
      island = manager.instance || fail "No active scene"
      cave = manager.load_additive("scenes/cave.json")
      manager.scenes.map(&.id).should eq(["scenes/island.json", "scenes/cave.json"])
      manager.active_id.should eq("scenes/island.json")
      cave.instance.root.world.should be(world)
      island.root.world.should be(world)

      manager.activate("scenes/cave.json")
      world.resource(Garnet::SceneData::ActiveScene).instance.should be(cave.instance)
      manager.unload("scenes/cave.json").should be_true
      cave.instance.root.dead?.should be_true
      manager.active_id.should eq("scenes/island.json")
      island.root.dead?.should be_false
      manager.unload("scenes/cave.json").should be_false

      manager.load_additive("scenes/cave.json")
      manager.load("scenes/harbor.json")
      manager.scenes.map(&.id).should eq(["scenes/harbor.json"])
      island.root.dead?.should be_true
    end
  end

  it "builds scenes in the background and adopts them at a frame boundary" do
    StreamingSpec.with_world do |world, manager|
      world.frame(0.016_f32)
      loaded = [] of String
      manager.on_load { |_instance, _document, id| loaded << id }
      load = manager.load_async("scenes/cave.json")
      load.additive?.should be_true
      load.state.loaded?.should be_false
      manager.scene?("scenes/cave.json").should be_nil
      manager.streaming?.should be_true

      frames_until(world) { load.done? }
      load.state.loaded?.should be_true
      (load.scene || fail "Not loaded").instance.root.world.should be(world)
      manager.streaming?.should be_false
      manager.active_id.should eq("scenes/island.json")
      loaded.should eq(["scenes/cave.json"])

      expect_raises(Garnet::SceneData::Error, "Unknown scene") { manager.load_async("scenes/missing.json") }
    end
  end

  it "preloads the scenes a loaded scene can switch to, so switching only adopts them" do
    StreamingSpec.with_world do |world, manager|
      world.frame(0.016_f32)
      manager.dependencies(manager.document || fail "No active scene").should eq(["scenes/harbor.json"])
      manager.preloaded?("scenes/harbor.json").should be_false

      island = manager.load_async("scenes/island.json", additive: false)
      frames_until(world) { island.done? && manager.pending.empty? }
      manager.preloaded?("scenes/harbor.json").should be_true

      manager.request_load("scenes/harbor.json", spawn: "dock")
      manager.preloaded?("scenes/harbor.json").should be_false
      manager.active_id.should eq("scenes/harbor.json")
      manager.active_spawn.should eq("dock")
      manager.scenes.size.should eq(1)
    end
  end
end
