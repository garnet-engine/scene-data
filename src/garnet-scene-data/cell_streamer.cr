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

      def initialize(@coord : CellCoord)
      end
    end

    getter registry : Registry
    getter cell_size : Float32
    getter load_radius : Int32
    getter unload_radius : Int32
    getter max_entities_per_frame : Int32
    getter? async : Bool

    private alias Factory = Proc(CellCoord, Instance)
    private alias Source = String | CompiledScene | Factory
    private record Grid, lower : CellCoord, upper : CellCoord, build : Factory

    @sources = {} of CellCoord => Source
    @grid : Grid?
    # Only resident and in-flight entries participate in frame updates.
    @cells = {} of CellCoord => CellEntry
    @priority = [] of CellEntry
    @last_focus : CellCoord?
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
      @parent : Garnet::Entity? = nil,
      @on_loaded : Proc(CellCoord, Nil)? = nil,
      @on_unloaded : Proc(CellCoord, Nil)? = nil,
    )
      raise ArgumentError.new("cell_size must be positive") unless @cell_size > 0_f32
      raise ArgumentError.new("max_entities_per_frame must be positive") if @max_entities_per_frame < 1
      @unload_radius = unload_radius || (@load_radius + 1)
      validate_radii(@load_radius, @unload_radius)
    end

    # Change the view distance without rebuilding the cells that remain in
    # range. The next update applies both radii even at a stationary focus.
    def set_radii(load_radius : Int32, unload_radius : Int32 = load_radius + 1) : Nil
      return if @load_radius == load_radius && @unload_radius == unload_radius
      validate_radii(load_radius, unload_radius)
      @load_radius, @unload_radius = load_radius, unload_radius
      @last_focus = nil
    end

    private def validate_radii(load_radius, unload_radius)
      raise ArgumentError.new("load_radius must be nonnegative") if load_radius < 0
      raise ArgumentError.new("unload_radius must be >= load_radius") if unload_radius < load_radius
    end

    # Registers a scene source (authored JSON or `CompiledScene`) at *coord*.
    def register_cell(coord : CellCoord, source : String | CompiledScene) : self
      @sources[coord] = source
      @last_focus = nil
      self
    end

    # Read or generate a fresh detached instance only when *coord* comes
    # within range. With async loading the block runs on Jobs, so it must
    # not access the World, and can finish after the cell left range.
    def register_cell(coord : CellCoord, &build : -> Instance) : self
      @sources[coord] = ->(_coord : CellCoord) { build.call }
      @last_focus = nil
      self
    end

    # Sets the procedural grid's inclusive bounds. A single factory serves
    # the entire range, even for worlds too large to enumerate. Explicit
    # cell registrations override the factory. As with register_cell, changes
    # affect the next load and leave existing instances intact.
    def register_grid(lower : CellCoord, upper : CellCoord, &build : CellCoord -> Instance) : self
      if lower.x > upper.x || lower.y > upper.y || lower.z > upper.z
        raise ArgumentError.new("Invalid cell grid bounds")
      end
      @grid = Grid.new(lower, upper, build)
      @last_focus = nil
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
      return unload_all(world) if @parent.try(&.dead?)
      focus = coord_for(focus_x, focus_y, focus_z)
      if @last_focus != focus
        unload_distant(world, focus)
        schedule_nearby(world, focus)
        @priority = @cells.values.sort_by!(&.coord.chebyshev_distance(focus))
        @last_focus = focus
      end
      poll_loading
      mount_budgeted(world)
    end

    # Unloads every loaded or in-flight cell from *world*.
    def unload_all(world : Garnet::World) : Nil
      @cells.each_value { |entry| unload_entry(world, entry) unless entry.state.unloaded? }
      @cells.clear
      @priority.clear
      @last_focus = nil
    end

    private def unload_distant(world : Garnet::World, focus : CellCoord) : Nil
      @cells.reject! do |coord, entry|
        next false if coord.chebyshev_distance(focus) <= @unload_radius
        unload_entry(world, entry)
        true
      end
    end

    private def schedule_nearby(world : Garnet::World, focus : CellCoord) : Nil
      # Probe the bounded neighborhood for large maps. For sparse worlds
      # with a large radius it's cheaper to filter the registered keys.
      nearby = [] of CellCoord
      r = @load_radius
      if (2.0 * r + 1) ** 3 < @sources.size
        (-r..r).each do |x|
          (-r..r).each do |y|
            (-r..r).each do |offset_z|
              coord = CellCoord.new(focus.x + x, focus.y + y, focus.z + offset_z)
              nearby << coord if @sources.has_key?(coord)
            end
          end
        end
      else
        @sources.each_key { |coord| nearby << coord if coord.chebyshev_distance(focus) <= r }
      end
      grid = @grid
      if grid
        lo, hi = grid.lower, grid.upper
        {lo.x, focus.x - r}.max.upto({hi.x, focus.x + r}.min) do |x|
          {lo.y, focus.y - r}.max.upto({hi.y, focus.y + r}.min) do |y|
            {lo.z, focus.z - r}.max.upto({hi.z, focus.z + r}.min) do |depth|
              coord = CellCoord.new(x, y, depth)
              nearby << coord unless @sources.has_key?(coord)
            end
          end
        end
      end
      nearby.sort_by!(&.chebyshev_distance(focus))
      nearby.each do |coord|
        next if @cells.has_key?(coord)
        source = @sources[coord]? || grid.try(&.build) || next
        entry = @cells[coord] = CellEntry.new(coord)
        start_load(world, entry, source)
      end
    end

    private def start_load(world : Garnet::World, entry : CellEntry, source : Source) : Nil
      registry = @registry
      coord = entry.coord
      if @async
        entry.state = CellState::Loading
        entry.future = world.jobs.submit { instantiate_source(registry, source, coord) }
      else
        if instance = instantiate_source(registry, source, coord)
          prepare_mounting(entry, instance)
        end
      end
    end

    private def instantiate_source(registry : Registry, source : Source, coord : CellCoord) : Instance?
      case source
      when Factory
        source.call(coord)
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
      entry.state = CellState::Mounting
    end

    private def mount_budgeted(world : Garnet::World) : Nil
      budget = @max_entities_per_frame
      @priority.each do |entry|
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
          world.adopt(entity, @parent)
          entry.container = entity
        end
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
      end
      entry.container = nil
      entry.state = CellState::Unloaded
      @on_unloaded.try(&.call(entry.coord)) if was_loaded
    end
  end
end
