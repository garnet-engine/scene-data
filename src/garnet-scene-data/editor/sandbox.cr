require "../../garnet-scene-data"
require "../transform3d"

module Garnet::Editor
  # A throwaway Preview World for trying out one asset: a floor, a sky and
  # a sun, an orbit camera and an optional test pawn, into which a mode
  # places assets and runs the simulation. Props, Characters, Physics,
  # Controls & Feel, VFX and Look Dev each open one instead of editing the
  # user's scene.
  #
  # The stage is a scene `SceneData::Document` that is never saved, so
  # placing, moving and removing what it shows are ordinary undoable scene
  # operations, and `#start` runs it the way Preview runs a scene: built by
  # the registry into a World of its own, advanced by `#advance`. Edits made
  # while it runs reach the World on the next `#advance`
  # (`Registry#sync_live`), or rebuild it when they can't.
  #
  # Only components the registry has are used: the floor needs
  # `garnet.terrain3d` to be seen and `garnet.collider3d` to be stood on,
  # the sky `garnet.environment3d`, the sun `garnet.light3d`, the camera
  # `garnet.camera3d`, and the pawn `garnet.character_controller3d`.
  # `Standard3D.register` and `World3D.register` provide them, except
  # `garnet.collider3d`, which `garnet-physics3d-scene/scene_data` registers.
  #
  # ```
  # stage = context.open_sandbox(pawn: true) # advanced every editor frame
  # crate = stage.place("props.crate", position: Garnet::Math::Vec3.new(0_f32, 0_f32, -3_f32))
  # stage.frame(crate)
  # stage.start
  # panel << context.sandbox_view(stage) # draws it through its camera
  # ```
  #
  # Outside the editor, call `#advance` yourself every frame.
  class SandboxStage
    alias V = Garnet::Math::Vec3
    alias M = Garnet::Math::Mat4
    alias S = Garnet::Scene::Components
    alias Transform3D = SceneData::Transform3D

    ROOT        = "sandbox"
    FLOOR       = "sandbox.floor"
    ENVIRONMENT = "sandbox.environment"
    SUN         = "sandbox.sun"
    CAMERA      = "sandbox.camera"
    PAWN        = "sandbox.pawn"
    # The ids the stage itself uses; `#place` refuses them.
    RESERVED = {ROOT, FLOOR, ENVIRONMENT, SUN, CAMERA, PAWN}
    # The longest step `#advance` takes, so a stalled frame doesn't tunnel.
    MAX_STEP = 0.1

    getter registry : SceneData::Registry
    # The stage's scene: edit it with scene operations like any document.
    getter document : SceneData::Document
    # The running stage, while `#running?`.
    getter instance : SceneData::Instance?
    getter world : Garnet::World?
    # Simulated seconds since `#start`.
    getter time = 0.0
    property? paused = false
    # The orbit camera: the point it looks at, its yaw and pitch (radians)
    # and its distance from that point.
    getter focus : V = V.new(0_f32, 0.8_f32, 0_f32)
    getter yaw : Float32 = 0.6_f32
    getter pitch : Float32 = 0.45_f32
    getter distance : Float32 = 9_f32
    @synced : UInt64 = 0_u64
    @next_subject = 0

    # *floor_size* is the floor's width and depth in meters. *pawn* adds a
    # player-controlled character (with *pawn_model* as its look);
    # *world_setup* installs the World plugins the host uses for Preview
    # (collision, terrain, model loading) on each World the stage starts.
    def initialize(@registry : SceneData::Registry, *, floor = true, lighting = true, pawn = false,
                   pawn_model : String? = nil, floor_size = 40.0,
                   @world_setup : Proc(Garnet::World, Nil)? = nil)
      unless @registry.schema?(Transform3D::TYPE)
        raise ArgumentError.new("A sandbox stage needs #{Transform3D::TYPE} in the registry (Standard3D.register)")
      end
      tree = SandboxStage.tree(@registry, floor: floor, lighting: lighting, pawn: pawn, pawn_model: pawn_model, floor_size: floor_size)
      @document = SceneData::Document.new(@registry, tree.to_json)
    end

    # The stage scene for these options, using only registered components.
    def self.tree(registry : SceneData::Registry, *, floor = true, lighting = true, pawn = false,
                  pawn_model : String? = nil, floor_size = 40.0) : JSON::Any
      children = [] of JSON::Any
      half = floor_size / 2
      if floor
        children << node(registry, FLOOR, "Floor", V.new(0_f32, 0_f32, 0_f32), {
          "garnet.terrain3d"  => {"width" => floor_size, "depth" => floor_size, "columns" => 2, "rows" => 2},
          "garnet.collider3d" => {"shape" => "box", "half_extents" => [half, 0.5, half], "offset" => [0.0, -0.5, 0.0]},
        })
      end
      if lighting
        children << node(registry, ENVIRONMENT, "Sky", nil, {
          "garnet.environment3d" => {"ambient" => [0.42, 0.46, 0.54, 1.0], "fog_color" => [0.7, 0.8, 0.9, 1.0]},
        })
        children << node(registry, SUN, "Sun", nil, {
          "garnet.light3d" => {"kind" => "directional", "direction" => [-0.5, 0.8, 0.35], "intensity" => 2.2,
                               "color" => [1.0, 0.95, 0.86, 1.0]},
        })
      end
      children << node(registry, CAMERA, "Camera", V.new(0_f32, 4_f32, 8_f32), {"garnet.camera3d" => {"far" => 400.0}})
      if pawn
        unless registry.schema?("garnet.character_controller3d")
          raise ArgumentError.new("A sandbox pawn needs garnet.character_controller3d in the registry (World3D.register)")
        end
        parts = {
          "garnet.character_controller3d" => {} of String => JSON::Any,
          "garnet.collider3d"             => {"shape" => "cylinder", "radius" => 0.4, "height" => 1.8, "offset" => [0.0, 0.9, 0.0], "tag" => "pawn"},
        }
        pawn_model.try { |model| parts = parts.merge({"garnet.model3d" => {"asset" => model}}) }
        children << node(registry, PAWN, "Test pawn", V.new(0_f32, 0_f32, 3_f32), parts)
      end
      root = {"id" => JSON::Any.new(ROOT), "name" => JSON::Any.new("Sandbox"), "children" => JSON::Any.new(children)}
      if registry.schema?("garnet.scene3d_root")
        root["components"] = JSON::Any.new([component("garnet.scene3d_root", registry, {} of String => JSON::Any)])
      end
      JSON::Any.new({"version" => JSON::Any.new(1_i64), "root" => JSON::Any.new(root)})
    end

    private def self.node(registry : SceneData::Registry, id : String, name : String, position : V?, parts) : JSON::Any
      components = [] of JSON::Any
      if position
        components << JSON.parse({"type" => Transform3D::TYPE, "version" => 1, "values" => Transform3D::BINDING.write(Transform3D.new(position: position))}.to_json)
      end
      parts.each do |type, values|
        components << component(type, registry, values) if registry.schema?(type)
      end
      JSON::Any.new({"id" => JSON::Any.new(id), "name" => JSON::Any.new(name), "components" => JSON::Any.new(components)})
    end

    private def self.component(type : String, registry : SceneData::Registry, values) : JSON::Any
      JSON.parse({"type" => type, "version" => registry.schema(type).version, "values" => values}.to_json)
    end

    # What `#place` put on the stage, in order.
    def subjects : Array(String)
      @document.nodes.compact_map { |node| node.id if node.parent == ROOT && !RESERVED.includes?(node.id) }
    end

    # Places scene asset *asset* (a prop, a character, an effect) on the
    # stage at *position*, as one undoable edit, and returns the id of the
    # node holding it. The asset itself is a placed instance under it, so
    # its overrides work as in any scene.
    def place(asset : String, *, id : String = next_id, position : V = V.new, name : String? = nil) : String
      place(id: id, position: position, name: name || asset) do |draft, holder|
        draft.instantiate(holder, "#{holder}.asset", asset)
      end
    end

    # Places a node built by the block (which adds components or children
    # to node *id* through the draft) at *position*, as one undoable edit.
    def place(*, id : String = next_id, position : V = V.new, name : String? = nil,
              & : SceneData::Draft, String ->) : String
      raise ArgumentError.new("#{id} is one of the sandbox stage's own nodes") if RESERVED.includes?(id)
      @document.edit(record_undo: true) do |draft|
        draft.append(ROOT, id)
        draft.rename(id, name) if name
        draft.add_component(id, Transform3D::BINDING, Transform3D.new(position: position))
        yield draft, id
      end
      id
    end

    # Moves placed node *id* to *position*.
    def move(id : String, position : V) : Nil
      values = Transform3D::BINDING.write(Transform3D.new(position: position))
      @document.apply(Transform3D::POSITION.map { |key| SceneData::Operation.set(id, Transform3D::TYPE, key, values[key]) })
    end

    # Removes placed node *id*.
    def remove(id : String) : Nil
      raise ArgumentError.new("#{id} is one of the sandbox stage's own nodes") if RESERVED.includes?(id)
      @document.apply(SceneData::Operation.remove_node(id))
    end

    # Removes everything `#place` put on the stage, as one undoable edit.
    def clear : Nil
      ids = subjects
      @document.apply(ids.map { |id| SceneData::Operation.remove_node(id) }) unless ids.empty?
    end

    private def next_id : String
      loop do
        @next_subject += 1
        id = "subject#{@next_subject}"
        return id unless @document.preview[id]?
      end
    end

    # Builds the stage into a new World and starts simulating it.
    def start : SceneData::Instance
      stop
      instance = @registry.build(@document.to_json)
      world = Garnet::World.new
      world.add_resource(@registry)
      @world_setup.try &.call(world)
      world.adopt(instance.root)
      @instance, @world = instance, world
      @synced = @document.revision
      @time = 0.0
      @paused = false
      update_camera
      instance
    end

    # Throws the running World away.
    def stop : Nil
      @instance.try { |running| running.root.kill! unless running.root.dead? }
      @instance = nil
      @world = nil
    end

    def running? : Bool
      !@instance.nil?
    end

    # Starts again from the document, dropping what the simulation changed.
    def restart : SceneData::Instance
      start
    end

    # Brings the World up to date with the document and, unless paused,
    # simulates *seconds* (at most `MAX_STEP`). Call every editor frame.
    def advance(seconds : Float64) : Nil
      world = sync || return
      update_camera
      return if paused?
      step = seconds.clamp(0.0, MAX_STEP)
      world.frame(step)
      @time += step
    end

    # Simulates one fixed step, even while paused.
    def step : Nil
      world = sync || return
      seconds = world.schedule.fixed_seconds
      world.frame(seconds)
      @time += seconds
    end

    private def sync : Garnet::World?
      instance = @instance || return
      return @world if @synced == @document.revision
      @synced = @document.revision
      return @world if @registry.sync_live(instance, @document)
      start
      @world
    end

    # The running camera entity, which `#orbit`, `#pan`, `#zoom` and
    # `#frame` steer.
    def camera : Garnet::Entity?
      @instance.try(&.[CAMERA]?)
    end

    # The running pawn, if the stage has one.
    def pawn : Garnet::Entity?
      @instance.try(&.[PAWN]?)
    end

    # Turns the camera around `#focus` by *yaw* and *pitch* radians.
    def orbit(yaw : Number, pitch : Number) : Nil
      @yaw += yaw.to_f32
      @pitch = (@pitch + pitch.to_f32).clamp(-1.55_f32, 1.55_f32)
      update_camera
    end

    # Moves the camera and `#focus` by *right*, *up* and *forward* (along
    # the ground, the way the camera faces), in multiples of the distance
    # to the focus.
    def pan(right : Number, up : Number, *, forward : Number = 0) : Nil
      step = @distance
      sin_y = ::Math.sin(@yaw).to_f32
      cos_y = ::Math.cos(@yaw).to_f32
      r, f = right.to_f32 * step, forward.to_f32 * step
      @focus = V.new(@focus.x + cos_y * r - sin_y * f, @focus.y + up.to_f32 * step, @focus.z - sin_y * r - cos_y * f)
      update_camera
    end

    # Scales the distance to `#focus` by *factor* (below 1 moves closer).
    def zoom(factor : Number) : Nil
      @distance = (@distance * factor.to_f32).clamp(0.5_f32, 300_f32)
      update_camera
    end

    # Points the camera at *point* from *distance* (the current one by default).
    def look_at(point : V, distance : Number = @distance) : Nil
      @focus = point
      @distance = distance.to_f32.clamp(0.5_f32, 300_f32)
      update_camera
    end

    # Points the camera at placed node *id*'s position.
    def frame(id : String) : Nil
      transform = @document.configuration(id, Transform3D::BINDING)
      look_at(transform.position + V.new(0_f32, 0.8_f32, 0_f32))
    end

    # Points the camera at the newest placed node, else the pawn, else the
    # middle of the stage.
    def frame : Nil
      if id = subjects.last? || (@document.nodes.any?(&.id.==(PAWN)) ? PAWN : nil)
        frame(id)
      else
        look_at(V.new(0_f32, 0.8_f32, 0_f32))
      end
    end

    # Where the orbit camera is.
    def camera_position : V
      cos_p = ::Math.cos(@pitch).to_f32
      @focus + V.new(::Math.sin(@yaw).to_f32 * cos_p, ::Math.sin(@pitch).to_f32, ::Math.cos(@yaw).to_f32 * cos_p) * @distance
    end

    # The orbit camera's world matrix.
    def camera_matrix : M
      M.identity.translate(@focus.x, @focus.y, @focus.z).rotate_y(@yaw).rotate_x(-@pitch).translate(0_f32, 0_f32, @distance)
    end

    private def update_camera : Nil
      camera.try { |entity| entity << S::Transform3D.new(camera_matrix) }
    end
  end
end
