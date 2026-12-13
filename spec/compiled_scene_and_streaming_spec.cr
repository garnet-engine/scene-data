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

describe Garnet::SceneData::CellStreamer do
  it "spends a small mount budget at the focus before the neighboring cell registered first" do
    registry = CompiledSceneSpec.registry
    world = Garnet::World.new
    streamer = Garnet::SceneData::CellStreamer.new(registry, max_entities_per_frame: 2, async: false)
    neighbor = Garnet::SceneData::CellCoord.new(-1, 0)
    near = Garnet::SceneData::CellCoord.new(0, 0)
    streamer.register_cell(neighbor, CompiledSceneSpec.sample_scene("neighbor", 4))
    streamer.register_cell(near, CompiledSceneSpec.sample_scene("near", 1))
    streamer.update(world, 0_f32, 0_f32)
    streamer.loaded_cells.should eq([near])
    streamer.state(neighbor).mounting?.should be_true
    streamer.unload_all(world)
    world.count(CompiledSceneSpec::Marker).should eq(0)
    world.close
  end
end

describe Garnet::SceneData::CellStreamer do
  it "builds cells on demand under the scene root and releases a partial mount on departure" do
    registry = CompiledSceneSpec.registry
    world = Garnet::World.new
    parent = world.spawn
    coord = Garnet::SceneData::CellCoord.new(-2, 0, 3)
    streamer = Garnet::SceneData::CellStreamer.new(registry, parent: parent,
      load_radius: 0, unload_radius: 1, max_entities_per_frame: 2, async: false)
    built = 0
    streamer.register_cell(coord) do
      built += 1
      registry.build(JSON.parse(CompiledSceneSpec.sample_scene("cliffs", 3)))
    end

    streamer.update(world, 0_f32, 0_f32)
    built.should eq(0)
    streamer.update(world, -65_f32, 0_f32, 193_f32)
    built.should eq(1)
    parent.children.size.should eq(1)
    first = parent.children.first
    first.children.size.should eq(1)
    streamer.update(world, 0_f32, 0_f32)
    first.dead?.should be_true
    world.count(CompiledSceneSpec::Marker).should eq(0)
    streamer.pending_count.should eq(0)

    4.times { streamer.update(world, -65_f32, 0_f32, 193_f32) }
    built.should eq(2)
    streamer.loaded_cells.should eq([coord])
    parent.children.first.children.size.should eq(3)
    streamer.unload_all(world)
    parent.children.size.should eq(0)
    streamer.update(world, -65_f32, 0_f32, 193_f32)
    built.should eq(3)
    world.destroy(parent)
    streamer.update(world, -65_f32, 0_f32, 193_f32)
    streamer.pending_count.should eq(0)
    world.count(CompiledSceneSpec::Marker).should eq(0)
    world.close
  end
end

describe Garnet::SceneData::CellStreamer do
  it "forgets stale background loads and admits newly registered cells without moving the focus" do
    registry = CompiledSceneSpec.registry
    world = Garnet::World.new
    parent = world.spawn
    streamer = Garnet::SceneData::CellStreamer.new(registry, parent: parent, load_radius: 1)
    # More sources than the number of coordinates covered by the load radius.
    60.times do |i|
      streamer.register_cell(Garnet::SceneData::CellCoord.new(i + 20, 0)) { raise "remote cell loaded" }
    end
    streamer.update(world, 0_f32, 0_f32)
    here = Garnet::SceneData::CellCoord.new(0, 0)
    streamer.register_cell(here) { registry.build(JSON.parse(CompiledSceneSpec.sample_scene("pier", 1))) }
    streamer.update(world, 0_f32, 0_f32)
    streamer.state(here).unloaded?.should be_false
    streamer.update(world, -512_f32, 0_f32)
    streamer.pending_count.should eq(0)
    parent.children.size.should eq(0)
    deadline = Time.instant + 5.seconds
    until streamer.state(here).loaded?
      raise "cell timed out" if Time.instant >= deadline
      streamer.update(world, 0_f32, 0_f32)
      Fiber.yield
    end
    parent.children.size.should eq(1)
    world.count(CompiledSceneSpec::Marker).should eq(1)
    world.close
  end
end

describe Garnet::SceneData::CellStreamer do
  it "changes view distance in place, preserving the focus even when stationary" do
    registry = CompiledSceneSpec.registry
    world = Garnet::World.new
    parent = world.spawn
    streamer = Garnet::SceneData::CellStreamer.new(registry, parent: parent, load_radius: 0, async: false)
    5.times do |i|
      streamer.register_cell(Garnet::SceneData::CellCoord.new(i, 0), CompiledSceneSpec.sample_scene("cell_#{i}", 1))
    end
    streamer.update(world, 0_f32, 0_f32)
    focus = parent.children.first
    streamer.set_radii(4)
    streamer.update(world, 0_f32, 0_f32)
    streamer.loaded_cells.size.should eq(5)
    streamer.set_radii(1, 2)
    streamer.update(world, 0_f32, 0_f32)
    streamer.loaded_cells.size.should eq(3)
    focus.dead?.should be_false
    parent.children.first.should be(focus)
    expect_raises(ArgumentError) { streamer.set_radii(-1) }
    expect_raises(ArgumentError) { streamer.set_radii(4, 3) }
    streamer.load_radius.should eq(1)
    streamer.unload_radius.should eq(2)
  ensure
    world.try &.close
  end
end

describe Garnet::SceneData::CellStreamer do
  it "visits only the intersection with a large procedural grid, with explicit scene overrides" do
    registry = CompiledSceneSpec.registry
    world = Garnet::World.new
    built = [] of Garnet::SceneData::CellCoord
    streamer = Garnet::SceneData::CellStreamer.new(registry, cell_size: 1_f32, load_radius: 2, unload_radius: 2, async: false)
    lower = Garnet::SceneData::CellCoord.new(-500_000, 0, -500_000)
    upper = Garnet::SceneData::CellCoord.new(499_999, 0, 499_999)
    streamer.register_grid(lower, upper) do |coord|
      built << coord
      Garnet::SceneData::Instance.new(Garnet::Entity.new, {} of String => Garnet::Entity)
    end
    origin = Garnet::SceneData::CellCoord.new(0, 0)
    streamer.register_cell(origin, CompiledSceneSpec.sample_scene("port", 1))
    streamer.update(world, 0_f32, 0_f32)
    streamer.loaded_cells.size.should eq(25)
    built.size.should eq(24)
    built.should_not contain(origin)
    world.count(CompiledSceneSpec::Marker).should eq(1)
    streamer.update(world, -500_000_f32, 0_f32, -500_000_f32)
    built.size.should eq(33)
    built[24].should eq(lower)
    streamer.loaded_cells.size.should eq(9)
    world.count(CompiledSceneSpec::Marker).should eq(0)
    streamer.update(world, -500_000_f32, 4_f32, -500_000_f32)
    streamer.loaded_cells.should be_empty
    expect_raises(ArgumentError) { streamer.register_grid(upper, lower) { raise "invalid grid" } }
  ensure
    world.try &.close
  end
end
