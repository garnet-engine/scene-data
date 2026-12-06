require "spec"
require "../src/garnet-scene-data"

module CompiledSceneSpec
  @[Garnet::Reflect::Type(id: "spec.marker", role: :component)]
  struct Marker < Garnet::Component
    include Garnet::Reflect::Object

    @[Garnet::Reflect::Field]
    getter label : String

    @[Garnet::Reflect::Field]
    getter score : Int32

    def initialize(@label : String = "", @score : Int32 = 0)
    end
  end

  def self.registry : Garnet::SceneData::Registry
    reg = Garnet::SceneData::Registry.new
    reg.register_reflected(Marker)
    reg
  end

  def self.sample_scene(tag : String, count : Int32 = 3) : String
    children = (0...count).map do |i|
      %({"id": "#{tag}_#{i}", "components": [{"type": "spec.marker", "version": 1, "values": {"label": "#{tag}", "score": #{i}}}]})
    end
    %({"version": 1, "root": {"id": "#{tag}_root", "children": [#{children.join(", ")}]}})
  end
end

describe Garnet::SceneData::CompiledScene do
  it "compiles a validated scene to compact binary and instantiates identically" do
    registry = CompiledSceneSpec.registry
    source = CompiledSceneSpec.sample_scene("meadow", 5)

    compiled = Garnet::SceneData::CompiledScene.compile(registry, source)
    compiled.node_count.should eq(6)
    compiled.string_count.should be > 0
    compiled.to_bytes.size.should be < source.bytesize

    reloaded = Garnet::SceneData::CompiledScene.from_bytes(compiled.to_bytes)
    instance = reloaded.instantiate(registry)

    world = Garnet::World.new
    world.adopt(instance.root)
    world.count(CompiledSceneSpec::Marker).should eq(5)

    scores = [] of Int32
    world.query(CompiledSceneSpec::Marker) do |_, marker|
      marker.label.should eq("meadow")
      scores << marker.score
    end
    scores.sort.should eq([0, 1, 2, 3, 4])
  end

  it "rejects invalid magic bytes" do
    expect_raises(Garnet::SceneData::Error, /magic/) do
      Garnet::SceneData::CompiledScene.from_bytes(Bytes[0, 1, 2, 3, 4, 5, 6, 7])
    end
  end
end

describe Garnet::SceneData::CellStreamer do
  it "streams compiled cells with time-sliced mounting and hysteresis unloading" do
    registry = CompiledSceneSpec.registry
    loaded = [] of Garnet::SceneData::CellCoord
    unloaded = [] of Garnet::SceneData::CellCoord

    streamer = Garnet::SceneData::CellStreamer.new(
      registry,
      cell_size: 100_f32,
      load_radius: 1,
      unload_radius: 2,
      max_entities_per_frame: 2,
      async: false,
      on_loaded: ->(coord : Garnet::SceneData::CellCoord) { loaded << coord; nil },
      on_unloaded: ->(coord : Garnet::SceneData::CellCoord) { unloaded << coord; nil }
    )

    c0 = Garnet::SceneData::CellCoord.new(0, 0)
    c3 = Garnet::SceneData::CellCoord.new(3, 0)
    compiled0 = Garnet::SceneData::CompiledScene.compile(registry, CompiledSceneSpec.sample_scene("cell0", 3))
    compiled3 = Garnet::SceneData::CompiledScene.compile(registry, CompiledSceneSpec.sample_scene("cell3", 2))

    streamer.register_cell(c0, compiled0)
    streamer.register_cell(c3, compiled3)

    world = Garnet::World.new

    # Frame 1 at origin: cell (0,0) has 4 entities (root + 3 children), budget = 2 -> Mounting
    streamer.update(world, 10_f32, 10_f32)
    streamer.state(c0).should eq(Garnet::SceneData::CellState::Mounting)
    streamer.state(c3).should eq(Garnet::SceneData::CellState::Unloaded)
    world.count(CompiledSceneSpec::Marker).should eq(1)

    # Frame 2 at origin: finishes mounting remaining 2 children -> Loaded
    streamer.update(world, 10_f32, 10_f32)
    streamer.state(c0).should eq(Garnet::SceneData::CellState::Loaded)
    world.count(CompiledSceneSpec::Marker).should eq(3)
    loaded.should eq([c0])

    # Move to cell (2, 0): distance to (0,0) is 2 (<= unload_radius 2 -> hysteresis keeps it loaded!),
    # distance to (3,0) is 1 (<= load_radius 1 -> starts loading & mounting!)
    streamer.update(world, 210_f32, 10_f32)
    streamer.state(c0).should eq(Garnet::SceneData::CellState::Loaded)
    streamer.state(c3).should eq(Garnet::SceneData::CellState::Mounting)

    # Finish mounting c3
    streamer.update(world, 210_f32, 10_f32)
    streamer.state(c3).should eq(Garnet::SceneData::CellState::Loaded)
    world.count(CompiledSceneSpec::Marker).should eq(5)

    # Move to cell (3, 0): distance to (0,0) is 3 (> unload_radius 2 -> unloads c0!)
    streamer.update(world, 310_f32, 10_f32)
    streamer.state(c0).should eq(Garnet::SceneData::CellState::Unloaded)
    streamer.state(c3).should eq(Garnet::SceneData::CellState::Loaded)
    unloaded.should eq([c0])
    world.count(CompiledSceneSpec::Marker).should eq(2)
  end
end
