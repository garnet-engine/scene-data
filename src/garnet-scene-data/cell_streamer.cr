module Garnet::SceneData
  # Discrete grid coordinate of a streamable open-world spatial cell.
  record CellCoord, x : Int32, y : Int32, z : Int32 = 0 do
    def chebyshev_distance(other : CellCoord) : Int32
      dx = (x - other.x).abs
      dy = (y - other.y).abs
      dz = (z - other.z).abs
      ::Math.max(::Math.max(dx, dy), dz)
    end
  end

  # Lifecycle state of a streamed world cell.
  enum CellState
    Unloaded
    Loading
    Mounting
    Loaded
  end

  # Spatial open-world cell streamer with hysteresis and time-sliced entity
  # mounting.
  #
  # Cells within `load_radius` of the streaming focus (usually the player or
  # camera) are instantiated in the background on `world.jobs` (when `async`
  # is enabled), then mounted into the live `World` within a per-frame entity
  # budget (`max_entities_per_frame`) so large world cells never cause frame
  # hitches. Cells stay resident until they move beyond `unload_radius`
  # (hysteresis prevents thrashing on cell boundaries).
  class CellStreamer
    private class CellEntry
      getter coord : CellCoord
      property state : CellState = CellState::Unloaded
      property future : Garnet::Jobs::Future(Instance?)? = nil
      property pending_children : Array(Garnet::Entity) = [] of Garnet::Entity
      property container : Garnet::Entity? = nil
      property mounted_entities : Array(Garnet::Entity) = [] of Garnet::Entity

      def initialize(@coord : CellCoord)
      end
    end

    getter registry : Registry
    getter cell_size : Float32
    getter load_radius : Int32
    getter unload_radius : Int32
    getter max_entities_per_frame : Int32
    getter? async : Bool

    @sources = {} of CellCoord => (String | CompiledScene)
    @cells = {} of CellCoord => CellEntry
    @on_loaded : Proc(CellCoord, Nil)?
    @on_unloaded : Proc(CellCoord, Nil)?

    def initialize(
      @registry : Registry,
      *,
      @cell_size : Float32 = 64_f32,
      @load_radius : Int32 = 1,
      unload_radius : Int32? = nil,
      @max_entities_per_frame : Int32 = 32,
      @async : Bool = true,
      @on_loaded : Proc(CellCoord, Nil)? = nil,
      @on_unloaded : Proc(CellCoord, Nil)? = nil,
    )
      raise ArgumentError.new("cell_size must be positive") unless @cell_size > 0_f32
      raise ArgumentError.new("load_radius must be nonnegative") if @load_radius < 0
      raise ArgumentError.new("max_entities_per_frame must be positive") if @max_entities_per_frame < 1
      @unload_radius = unload_radius || (@load_radius + 1)
      raise ArgumentError.new("unload_radius must be >= load_radius") if @unload_radius < @load_radius
    end

    # Registers a scene source (authored JSON or `CompiledScene`) at *coord*.
    def register_cell(coord : CellCoord, source : String | CompiledScene) : self
      @sources[coord] = source
      @cells[coord] ||= CellEntry.new(coord)
      self
    end

    # Converts a world position `(x, y, z)` to its `CellCoord`.
    def coord_for(x : Float32, y : Float32, z : Float32 = 0_f32) : CellCoord
      inv = 1_f32 / @cell_size
      CellCoord.new((x * inv).floor.to_i32, (y * inv).floor.to_i32, (z * inv).floor.to_i32)
    end

    # Returns the current lifecycle state of *coord*.
    def state(coord : CellCoord) : CellState
      @cells[coord]?.try(&.state) || CellState::Unloaded
    end

    # Returns all coordinates currently in `CellState::Loaded`.
    def loaded_cells : Array(CellCoord)
      @cells.values.select(&.state.loaded?).map(&.coord)
    end

    # Returns how many cells are currently loading or mounting.
    def pending_count : Int32
      @cells.values.count { |entry| entry.state.loading? || entry.state.mounting? }
    end

    # Advances streaming around focus world position `(focus_x, focus_y, focus_z)`
    # for one frame, respecting `#max_entities_per_frame`.
    def update(world : Garnet::World, focus_x : Float32, focus_y : Float32, focus_z : Float32 = 0_f32) : Nil
      focus = coord_for(focus_x, focus_y, focus_z)
      unload_distant(world, focus)
      schedule_nearby(world, focus)
      poll_loading
      mount_budgeted(world)
    end

    # Unloads every loaded or in-flight cell from *world*.
    def unload_all(world : Garnet::World) : Nil
      @cells.each_value { |entry| unload_entry(world, entry) unless entry.state.unloaded? }
    end

    private def unload_distant(world : Garnet::World, focus : CellCoord) : Nil
      @cells.each_value do |entry|
        next if entry.state.unloaded?
        next unless entry.coord.chebyshev_distance(focus) > @unload_radius
        unload_entry(world, entry)
      end
    end

    private def schedule_nearby(world : Garnet::World, focus : CellCoord) : Nil
      @cells.each do |coord, entry|
        next unless entry.state.unloaded?
        next unless coord.chebyshev_distance(focus) <= @load_radius
        source = @sources[coord]? || next
        start_load(world, entry, source)
      end
    end

    private def start_load(world : Garnet::World, entry : CellEntry, source : String | CompiledScene) : Nil
      registry = @registry
      if @async
        entry.state = CellState::Loading
        entry.future = world.jobs.submit { instantiate_source(registry, source) }
      else
        if instance = instantiate_source(registry, source)
          prepare_mounting(entry, instance)
        end
      end
    end

    private def instantiate_source(registry : Registry, source : String | CompiledScene) : Instance?
      case source
      when CompiledScene
        source.instantiate(registry)
      when String
        registry.build(JSON.parse(source))
      end
    end

    private def poll_loading : Nil
      @cells.each_value do |entry|
        next unless entry.state.loading?
        future = entry.future || next
        next unless future.done?
        entry.future = nil
        if instance = future.wait
          prepare_mounting(entry, instance)
        else
          entry.state = CellState::Unloaded
        end
      end
    end

    private def prepare_mounting(entry : CellEntry, instance : Instance) : Nil
      # Detach direct children of instance.root so we can adopt them in
      # time-sliced batches under the cell's root entity.
      root = instance.root
      children = root.children.to_a
      children.each { |child| root.delete(child) }
      entry.pending_children = [root] + children
      entry.mounted_entities.clear
      entry.state = CellState::Mounting
    end

    private def mount_budgeted(world : Garnet::World) : Nil
      budget = @max_entities_per_frame
      @cells.each_value do |entry|
        break if budget <= 0
        next unless entry.state.mounting?
        budget = mount_entry_slice(world, entry, budget)
      end
    end

    private def mount_entry_slice(world : Garnet::World, entry : CellEntry, budget : Int32) : Int32
      remaining = budget
      while remaining > 0 && !entry.pending_children.empty?
        entity = entry.pending_children.shift
        if container = entry.container
          world.adopt(entity, container)
        else
          world.adopt(entity)
          entry.container = entity
        end
        entry.mounted_entities << entity
        remaining -= 1
      end
      if entry.pending_children.empty?
        entry.state = CellState::Loaded
        @on_loaded.try(&.call(entry.coord))
      end
      remaining
    end

    private def unload_entry(world : Garnet::World, entry : CellEntry) : Nil
      was_loaded = entry.state.loaded?
      entry.future = nil
      entry.pending_children.clear
      if container = entry.container
        world.destroy(container) unless container.dead?
      else
        entry.mounted_entities.each { |entity| world.destroy(entity) unless entity.dead? }
      end
      entry.container = nil
      entry.mounted_entities.clear
      entry.state = CellState::Unloaded
      @on_unloaded.try(&.call(entry.coord)) if was_loaded
    end
  end
end
