require "../garnet-scene-data"
require "./standard_3d"
require "./world_3d"
require "./ui_actions"
# The inspector serves a local socket, which WebAssembly builds lack.
{% unless flag?(:wasm32) %}
  require "./inspector"
{% end %}
require "./editor/project"

module Garnet::SceneData
  # Built-in trigger action that transitions the active scene via `SceneManager`.
  @[Action(slot: Triggers::EVENT, id: "garnet.load_scene", version: 1,
    label: "Load Scene", category: "Scene",
    description: "Transition to another scene by asset ID or project-relative path")]
  struct LoadSceneTriggerAction
    include Authored

    @[Property(label: "Scene")]
    getter scene : String

    @[Property(label: "Spawn Point")]
    getter spawn : String = ""

    def initialize(@scene, @spawn = "")
    end

    def call(event : TriggerEvent) : Nil
      event.world.try(&.resource?(SceneManager)).try(&.request_load(scene, spawn: spawn))
    end
  end

  # Built-in UI click action that transitions the active scene via `SceneManager`.
  @[Action(slot: UIActions::CLICK, id: "garnet.ui.load_scene", version: 1,
    label: "Load Scene", category: "Scene",
    description: "Transition to another scene when a UI control is clicked")]
  struct LoadSceneUIAction
    include Authored

    @[Property(label: "Scene")]
    getter scene : String

    @[Property(label: "Spawn Point")]
    getter spawn : String = ""

    def initialize(@scene, @spawn = "")
    end

    def call(event : UI::Event) : Nil
      event.world.resource?(SceneManager).try(&.request_load(scene, spawn: spawn))
    end
  end

  # Registers built-in scene transition actions (`garnet.load_scene`,
  # `garnet.ui.load_scene`) onto a `Registry`.
  module RuntimeActions
    def self.register(registry : Registry) : Nil
      registry.register_action(LoadSceneTriggerAction) unless registry.action_schema?("garnet.load_scene")
      registry.register_action(LoadSceneUIAction) unless registry.action_schema?("garnet.ui.load_scene")
    end
  end

  # Pure data and schema plugin that installs `SceneData::Registry` and
  # registers standard 3D, trigger, UI action, and built-in scene schemas.
  #
  # `SchemaPlugin` installs NO gameplay or update systems. Swapping or disabling
  # behavior plugins (`LoaderPlugin`, `TriggersPlugin`, etc.) keeps all schemas
  # and asset formats intact.
  class SchemaPlugin
    include Garnet::Plugin

    getter registry : Registry
    @texture_resolver : Proc(String, Garnet::Graphics::Texture?)?
    @configure : Proc(Registry, Nil)?
    @register_standard_3d : Bool
    @register_ui_actions : Bool
    @register_builtin_actions : Bool

    def initialize(@registry : Registry = Registry.new, *,
                   @texture_resolver : Proc(String, Garnet::Graphics::Texture?)? = nil,
                   @register_standard_3d : Bool = true,
                   @register_ui_actions : Bool = true,
                   @register_builtin_actions : Bool = true,
                   @configure : Proc(Registry, Nil)? = nil)
    end

    def self.new(registry : Registry = Registry.new, *,
                 texture_resolver : Proc(String, Garnet::Graphics::Texture?)? = nil,
                 register_standard_3d : Bool = true,
                 register_ui_actions : Bool = true,
                 register_builtin_actions : Bool = true,
                 &configure : Registry ->) : self
      new(registry,
        texture_resolver: texture_resolver,
        register_standard_3d: register_standard_3d,
        register_ui_actions: register_ui_actions,
        register_builtin_actions: register_builtin_actions,
        configure: ->(r : Registry) { configure.call(r); nil })
    end

    def build(world : Garnet::World) : Nil
      reg = world.resource(Registry) { @registry }
      if @register_standard_3d && !reg.schema?(Transform3D::TYPE)
        Standard3D.register(reg, texture_resolver: @texture_resolver)
      end
      if @register_standard_3d && !reg.schema?("garnet.terrain3d")
        World3D.register(reg, texture_resolver: @texture_resolver)
      end
      if @register_ui_actions && !reg.schema?("garnet.ui.actions")
        UIActions.register(reg)
      end
      if @register_builtin_actions
        reg.register_action(LoadSceneTriggerAction) unless reg.action_schema?("garnet.load_scene")
        reg.register_action(LoadSceneUIAction) unless reg.action_schema?("garnet.ui.load_scene")
      end
      @configure.try &.call(reg)
    end
  end

  # Manages the active authored `SceneData::Document` and `Instance` inside a
  # `Garnet::World`, handling clean scene transitions, automatic 3D root and
  # screen camera mounting, snapshot restoration, and live `Inspector` sync.
  class SceneManager
    alias LoadCallback = Proc(Instance, Document, String, Nil)

    getter world : Garnet::World
    getter registry : Registry
    getter project : Editor::Project?
    getter database : Content::AssetDatabase?
    getter artifacts : Hash(String, Editor::Artifact)
    getter active_id : String? = nil
    getter active_spawn : String = ""
    getter document : Document? = nil
    getter instance : Instance? = nil
    property? auto_scene3d_root : Bool
    property? auto_screen_camera : Bool
    @prepared = false
    @on_load = [] of LoadCallback

    def initialize(@world : Garnet::World, @registry : Registry, *,
                   @project : Editor::Project? = nil,
                   @database : Content::AssetDatabase? = nil,
                   @artifacts : Hash(String, Editor::Artifact) = {} of String => Editor::Artifact,
                   @auto_scene3d_root : Bool = true,
                   @auto_screen_camera : Bool = true)
      @prepared = !@database.nil? && !@artifacts.empty?
    end

    # Scans and prepares the project's `AssetDatabase` using the current
    # `Registry` (including any custom schemas registered by later plugins)
    # and registers all tracked scene assets. Idempotent.
    def prepare_project : Nil
      return if @prepared
      @prepared = true
      proj = @project || return
      db = @database ||= proj.database(@registry)
      arts = proj.prepare(db, @registry)
      db.entries("scene").each do |entry|
        unless @registry.scene_assets.includes?(entry.reference)
          @registry.scene_asset(entry.reference, File.read(arts[entry.reference].path))
        end
      end
      @registry.asset_database = db
      @artifacts = arts
    end

    # Registers a callback invoked immediately after each scene is loaded and adopted.
    def on_load(&block : Instance, Document, String ->) : Nil
      @on_load << ->(inst : Instance, doc : Document, id : String) { block.call(inst, doc, id); nil }
    end

    # Loads and mounts scene *scene_id* (an asset alias/GUID, project-relative
    # path, filesystem path, or registered scene asset ID) at the current World boundary.
    def load(scene_id : String, *, spawn : String = "", snapshot : JSON::Any? = nil) : Instance
      prepare_project
      source = resolve_source(scene_id)
      load_source(source, id: scene_id, spawn: spawn, snapshot: snapshot)
    end

    # Parses JSON *source*, builds its `Document` and `Instance`, tears down any
    # previously active scene root, and adopts the new root into `#world`.
    def load_source(source : String, *, id : String = "<inline>", spawn : String = "",
                    snapshot : JSON::Any? = nil) : Instance
      doc = Document.new(@registry, source)
      inst = doc.preview

      if @auto_scene3d_root && !inst.root.has_component?(Garnet::Scene::Components::Scene3DRoot)
        inst.root << Garnet::Scene::Components::Scene3DRoot.new
      end
      if @auto_screen_camera
        ensure_screen_camera(inst)
      end

      snapshot.try { |state| @registry.restore(inst, state) }

      if prev = @instance
        @world.destroy(prev.root) unless prev.root.dead?
      end

      @world.adopt(inst.root)
      @active_id = id
      @active_spawn = spawn
      @document = doc
      @instance = inst

      active = @world.resource(ActiveScene) { ActiveScene.new }
      active.instance = inst
      active.document = doc

      @world.resource?(TriggerRuntime).try &.reset
      {% unless flag?(:wasm32) %}
        @world.plugin?(Garnet::Inspector).try { |insp| insp.document = doc }
      {% end %}

      @on_load.each &.call(inst, doc, id)
      inst
    end

    # Requests a scene load safely from inside any system or action handler.
    # Runs immediately when at a World boundary, or defers to the next boundary.
    def request_load(scene_id : String, *, spawn : String = "", snapshot : JSON::Any? = nil) : Nil
      if @world.at_boundary?
        load(scene_id, spawn: spawn, snapshot: snapshot)
      else
        @world.defer { load(scene_id, spawn: spawn, snapshot: snapshot) }
      end
    end

    # Reloads the currently active scene from its source.
    def reload : Instance?
      id = @active_id || return nil
      load(id, spawn: @active_spawn)
    end

    # Destroys the active scene root, if any.
    def unload : Nil
      if prev = @instance
        @world.destroy(prev.root) unless prev.root.dead?
      end
      @instance = nil
      @document = nil
      @active_id = nil
      @world.resource?(ActiveScene).try do |active|
        active.instance = nil
        active.document = nil
      end
    end

    private def resolve_source(scene_id : String) : String
      if artifact = @artifacts[scene_id]?
        return File.read(artifact.path)
      end
      if (db = @database) && (entry = db.entry?(scene_id))
        if artifact = @artifacts[entry.reference]?
          return File.read(artifact.path)
        end
        if proj = @project
          candidate = File.join(proj.asset_root, entry.path)
          return File.read(candidate) if File.file?(candidate)
        end
      end
      if proj = @project
        asset_candidate = File.join(proj.asset_root, scene_id)
        return File.read(asset_candidate) if File.file?(asset_candidate)
        candidate = proj.definition.path(scene_id)
        return File.read(candidate) if File.file?(candidate)
      end
      return File.read(scene_id) if File.file?(scene_id)
      if @registry.scene_assets.includes?(scene_id)
        return @registry.instance_document(scene_id).to_json
      end
      raise Error.new("Unknown scene #{scene_id}")
    end

    private def ensure_screen_camera(inst : Instance) : Nil
      has_screen_cam = false
      first_cam : Garnet::Entity? = nil
      inst.ids.each do |node_id|
        entity = inst[node_id]
        if entity.has_component?(Garnet::Scene::Components::ScreenCamera3D)
          has_screen_cam = true
          break
        end
        if first_cam.nil? && entity.has_component?(Garnet::Scene::Components::Camera3D)
          first_cam = entity
        end
      end
      if !has_screen_cam && (cam = first_cam)
        cam << Garnet::Scene::Components::ScreenCamera3D.new
      end
    end
  end

  # Swappable startup and project loader plugin.
  #
  # Reads `garnet.project.json`, prepares its `Content::AssetDatabase`,
  # registers scene assets into `SceneData::Registry`, installs `SceneManager`,
  # optionally starts a live `Garnet::Inspector` when `GARNET_INSPECTOR` is set,
  # and mounts the startup scene during `Phase::Startup` (after all plugins have
  # registered their custom components and actions).
  class LoaderPlugin
    include Garnet::Plugin

    getter project_dir : String?
    getter scene : String?
    getter scene_source : String?
    getter inspector_spec : String?
    getter restore_spec : String?
    getter? auto_scene3d_root : Bool
    getter? auto_screen_camera : Bool
    @manager : SceneManager? = nil

    def initialize(*, @project_dir : String? = nil, @scene : String? = nil,
                   @scene_source : String? = nil, @inspector_spec : String? = nil,
                   @restore_spec : String? = nil,
                   @auto_scene3d_root : Bool = true, @auto_screen_camera : Bool = true)
    end

    # Resolves the project directory from an explicit argument, `GARNET_PROJECT`,
    # a macOS `.app/Contents/Resources` bundle, or upward search from `Dir.current`.
    def self.resolve_project_dir(explicit : String? = nil) : String?
      return File.expand_path(explicit) if explicit && !explicit.empty?
      if env = ENV["GARNET_PROJECT"]?
        return File.expand_path(env) unless env.empty?
      end
      if exe = Process.executable_path
        resources = File.expand_path("../Resources", File.dirname(exe))
        return resources if File.file?(File.join(resources, CLI::Project::FILENAME))
      end
      CLI::Project.find(Dir.current)
    end

    def build(world : Garnet::World) : Nil
      world.require_plugin(SchemaPlugin)
      registry = world.resource(Registry)

      resolved_dir = LoaderPlugin.resolve_project_dir(@project_dir)
      project : Editor::Project? = nil
      if resolved_dir && File.file?(File.join(resolved_dir, CLI::Project::FILENAME))
        project = Editor::Project.open(resolved_dir)
      end

      world.resource(ActiveScene) { ActiveScene.new }
      manager = SceneManager.new(world, registry,
        project: project,
        auto_scene3d_root: @auto_scene3d_root,
        auto_screen_camera: @auto_screen_camera)
      world.add_resource(manager)
      @manager = manager

      {% unless flag?(:wasm32) %}
        if spec = (@inspector_spec || ENV["GARNET_INSPECTOR"]?)
          unless spec.empty? || world.plugin?(Garnet::Inspector)
            install_inspector(world, registry, spec)
          end
        end
      {% end %}

      world.schedule.add(:startup, order: -100, name: "garnet.scene_loader.startup") do |w, _|
        next if manager.instance
        manager.prepare_project
        snapshot = load_snapshot(@restore_spec || ENV["GARNET_RESTORE"]?)
        source_override = @scene_source || ENV["GARNET_SCENE_SOURCE"]?
        if source_override && !source_override.empty?
          if File.file?(source_override)
            manager.load_source(File.read(source_override), id: source_override, snapshot: snapshot)
          else
            manager.load_source(source_override, id: "<env>", snapshot: snapshot)
          end
          next
        end
        target_scene = @scene || ENV["GARNET_SCENE"]?
        if target_scene.nil? || target_scene.empty?
          if (proj = manager.project) && (db = manager.database)
            target_scene = begin
              proj.startup(db)
            rescue ArgumentError
              proj.definition.start_scene
            end
          elsif proj = manager.project
            target_scene = proj.definition.start_scene
          end
        end
        if target_scene && !target_scene.empty?
          manager.load(target_scene, snapshot: snapshot)
        end
      end
    end

    def close(world : Garnet::World) : Nil
      if mgr = @manager
        mgr.unload
        world.remove_resource(SceneManager) if world.resource?(SceneManager).same?(mgr)
        @manager = nil
      end
    end

    private def load_snapshot(spec : String?) : JSON::Any?
      return nil if spec.nil? || spec.empty?
      raw = File.file?(spec) ? File.read(spec) : spec
      JSON.parse(raw)
    rescue JSON::ParseException | File::Error
      nil
    end

    {% unless flag?(:wasm32) %}
      private def install_inspector(world : Garnet::World, registry : Registry, spec : String) : Nil
        inspector = if spec.starts_with?("unix:")
                      Garnet::Inspector.new(registry: registry, unix: spec.lchop("unix:"))
                    elsif spec.starts_with?("/")
                      Garnet::Inspector.new(registry: registry, unix: spec)
                    elsif spec == "auto" || spec == "1" || spec == "true"
                      Garnet::Inspector.new(registry: registry, host: "127.0.0.1", port: 0)
                    elsif colon = spec.rindex(':')
                      host = spec[0, colon]
                      port = spec[colon + 1..].to_i? || 0
                      Garnet::Inspector.new(registry: registry, host: host.empty? ? "127.0.0.1" : host, port: port)
                    else
                      Garnet::Inspector.new(registry: registry, host: "127.0.0.1", port: 0)
                    end
        world.add_plugin(inspector)
        STDOUT.puts "GARNET_INSPECTOR=#{inspector.address}" if spec == "auto"
      end
    {% end %}
  end
end
