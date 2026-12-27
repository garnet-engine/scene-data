require "log"
require "../garnet-scene-data"
require "./standard_3d"
require "./standard_2d"
require "./world_3d"
require "./animator"
require "./ui_actions"
require "./world_ui"
require "./editor/project"
require "./runtime_catalog"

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
      if @register_standard_3d && !reg.schema?("garnet.transform2d")
        Standard2D.register(reg, texture_resolver: @texture_resolver)
      end
      if @register_standard_3d && !reg.schema?("garnet.terrain3d")
        World3D.register(reg, texture_resolver: @texture_resolver)
      end
      if @register_standard_3d
        SceneData.register_physics(reg)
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
  # screen camera mounting and snapshot restoration.
  # A scene loaded into a `SceneManager`'s world, alongside any others.
  class LoadedScene
    # The ID it was loaded by: an asset reference, path or `"<inline>"`.
    getter id : String
    getter document : Document
    getter instance : Instance
    # The spawn point it was loaded with.
    getter spawn : String

    def initialize(@id : String, @document : Document, @instance : Instance, @spawn : String)
    end
  end

  # A scene being built in the background by `SceneManager#load_async` or
  # `#preload`. Poll `#state`; the manager adopts it on the main thread.
  class SceneLoad
    enum State
      # Its document is being parsed and built on a `Jobs` worker.
      Building
      # Built and waiting: a preload, or a load waiting for its frame.
      Ready
      # Adopted into the world (see `#scene`).
      Loaded
      # The build failed (see `#error`).
      Failed
    end

    getter id : String
    getter spawn : String
    getter? additive : Bool
    getter? activate : Bool
    # Whether the manager adopts it once built (`false` for a preload).
    getter? mount : Bool
    getter state = State::Building
    getter scene : LoadedScene?
    getter error : Exception?
    property snapshot : JSON::Any?
    property? preload_dependencies : Bool

    protected def initialize(@id : String, @future : Jobs::Future(Document), *, @spawn : String = "",
                             @additive : Bool = true, @activate : Bool = false, @mount : Bool = true,
                             @snapshot : JSON::Any? = nil, @preload_dependencies : Bool = true)
    end

    # Turns a preload into a load adopted with these settings.
    protected def promote(@spawn : String, @additive : Bool, @activate : Bool, @snapshot : JSON::Any?,
                          @preload_dependencies : Bool) : self
      @mount = true
      self
    end

    # Whether the background build finished, successfully or not.
    def built? : Bool
      @future.done?
    end

    # Whether the build finished and the load reached its final state.
    def done? : Bool
      @state.loaded? || @state.failed?
    end

    # The built document once the job finished, else `nil`. Marks a failed
    # build as `Failed`.
    protected def document? : Document?
      return unless @state.building? || @state.ready?
      return unless @future.done?
      document = @future.wait
      @state = State::Ready
      document
    rescue error
      @error = error
      @state = State::Failed
      nil
    end

    # Waits for the build on this thread (running it here if no worker has).
    protected def document! : Document
      @future.wait
    end

    protected def loaded(scene : LoadedScene) : Nil
      @scene = scene
      @state = State::Loaded
    end
  end

  # Loads scenes into a `Garnet::World`: one at a time (`#load`), or several
  # side by side (`#load_additive`, `#load_async`), each unloaded or made the
  # active one separately.
  #
  # Background loads build the scene's document and entities on the world's
  # `Jobs` pool, which never touches the World, and adopt the built tree on
  # the main thread at a frame boundary, one scene per frame. Scenes that a
  # loaded scene can switch to (its `garnet.load_scene` actions) are
  # preloaded the same way, so switching doesn't stall. Unloading asks for a
  # GC collection at the next frame boundary (see `docs/gc.md`).
  #
  # ```
  # manager = world.resource(SceneManager)
  # manager.load("tideweave.baloa_cove")                  # replaces every loaded scene
  # streamed = manager.load_async("tideweave.solis_vela") # additive, built in the background
  # # ... later frames: streamed.state.loaded? ...
  # manager.activate("tideweave.solis_vela")
  # manager.unload("tideweave.baloa_cove")
  # ```
  class SceneManager
    alias LoadCallback = Proc(Instance, Document, String, Nil)

    # Background loads that may be adopted in one frame.
    MOUNTS_PER_FRAME = 1

    Log = ::Log.for("garnet.scene_manager")

    # The `load_scene` actions whose `scene` argument names a scene to preload.
    LOAD_SCENE_ACTIONS = {"garnet.load_scene", "garnet.ui.load_scene"}

    getter world : Garnet::World
    getter registry : Registry
    getter project : Editor::Project?
    getter database : Content::AssetDatabase?
    getter artifacts : Hash(String, Editor::Artifact)
    property? auto_scene3d_root : Bool
    property? auto_screen_camera : Bool
    @prepared = false
    @catalog : RuntimeCatalog?
    @on_load = [] of LoadCallback
    @scenes = [] of LoadedScene
    @active : LoadedScene?
    @loads = [] of SceneLoad
    @preloads = {} of String => SceneLoad

    def initialize(@world : Garnet::World, @registry : Registry, *,
                   @project : Editor::Project? = nil,
                   @database : Content::AssetDatabase? = nil,
                   @artifacts : Hash(String, Editor::Artifact) = {} of String => Editor::Artifact,
                   @auto_scene3d_root : Bool = true,
                   @auto_screen_camera : Bool = true)
      @prepared = !@database.nil? && !@artifacts.empty?
    end

    # The loaded scenes, in load order.
    def scenes : Array(LoadedScene)
      @scenes.dup
    end

    # The loaded scene *id*, or `nil`.
    def scene?(id : String) : LoadedScene?
      @scenes.find(&.id.==(id))
    end

    # The active scene: the one `ActiveScene`, `#document` and `#instance`
    # refer to, and the one `#reload` reloads.
    def active : LoadedScene?
      @active
    end

    def active_id : String?
      @active.try(&.id)
    end

    def active_spawn : String
      @active.try(&.spawn) || ""
    end

    def document : Document?
      @active.try(&.document)
    end

    def instance : Instance?
      @active.try(&.instance)
    end

    # Whether background loads are waiting to be adopted (see `#poll`).
    def streaming? : Bool
      !@loads.empty?
    end

    # Loads not yet adopted, and preloads still building.
    def pending : Array(SceneLoad)
      @loads + @preloads.values.reject(&.built?)
    end

    # Scans and prepares the project's `AssetDatabase` using the current
    # `Registry` (including any custom schemas registered by later plugins)
    # and registers all tracked scene assets. Idempotent.
    def prepare_project : Nil
      return if @prepared
      @prepared = true
      if catalog = @world.resource?(RuntimeCatalog)
        @catalog = catalog
        catalog.register(@registry)
        publish_materials
        publish_animations
        return
      end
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
      publish_materials
      publish_animations
    end

    # Publishes the project's animation clips (`.anim.json`) and state machines
    # (`.animgraph.json`) into the world's `AnimationLibrary` so `garnet.animator`
    # components run from the real asset library in built games and Preview.
    def publish_animations : Nil
      clip_sources = animation_sources(AnimClipDocument::KIND)
      graph_sources = animation_sources(AnimGraphDocument::KIND)
      return if clip_sources.empty? && graph_sources.empty?
      library = @world.resource(AnimationLibrary) { AnimationLibrary.new }
      library.rig_source(@project.try(&.root)) do |reference|
        entry = @database.try(&.entry?(reference))
        @project.try(&.resolve_asset_file?(entry.try(&.path) || reference)) || @artifacts[reference]?.try(&.path)
      end
      library.publish(clip_sources, graph_sources).each do |id, message|
        Log.error { "Animation #{id} failed to load: #{message}" }
      end
    end

    private def animation_sources(kind : String) : Hash(String, Tuple(String, String?))
      if catalog = @catalog
        return catalog.animation_sources(kind)
      end
      db = @database || return {} of String => Tuple(String, String?)
      db.entries(kind).compact_map do |entry|
        artifact = @artifacts[entry.reference]? || next
        {entry.reference, {File.read(artifact.path), entry.path.as(String?)}}
      end.to_h
    end

    # Switch baked variants and refresh materials already in use.
    def material_quality=(quality : String)
      return if quality == @registry.material_quality
      @registry.material_quality = quality
      publish_materials if @prepared
    end

    # Publish inherited materials to the world's mesh and canvas libraries.
    def publish_materials : Nil
      if catalog = @catalog
        publish_materials(catalog.materials)
        return
      end
      db = @database || return
      sources = db.entries(MaterialAssets::KIND).compact_map do |entry|
        artifact = @artifacts[entry.reference]? || next
        {entry.reference, File.read(artifact.path)}
      end.to_h
      publish_materials(sources)
    end

    private def publish_materials(sources : Hash(String, String)) : Nil
      canvas = @world.resource(Garnet::Scene::MaterialLibrary2D) { Garnet::Scene::MaterialLibrary2D.new }
      library = @world.resource(Garnet::Scene::MaterialLibrary3D) { Garnet::Scene::MaterialLibrary3D.new }
      MaterialAssets.publish(@registry, sources, library, canvas).each do |id, error|
        Log.error { "Material #{id}: #{error.message}" }
      end
    end

    # Registers a callback invoked immediately after each scene is loaded and adopted.
    def on_load(&block : Instance, Document, String ->) : Nil
      @on_load << ->(inst : Instance, doc : Document, id : String) { block.call(inst, doc, id); nil }
    end

    # Loads scene *scene_id* (an asset alias/GUID, project-relative path,
    # filesystem path, or registered scene asset ID) in place of every
    # loaded scene and makes it active, at the current World boundary. A
    # finished preload of it is used instead of building it again.
    def load(scene_id : String, *, spawn : String = "", snapshot : JSON::Any? = nil) : Instance
      document = take_preload(scene_id) || build_document(scene_id)
      replace(document, scene_id, spawn, snapshot).instance
    end

    # Builds JSON *source* and loads it in place of every loaded scene, as the active one.
    def load_source(source : String, *, id : String = "<inline>", spawn : String = "",
                    snapshot : JSON::Any? = nil) : Instance
      replace(Document.new(@registry, source), id, spawn, snapshot).instance
    end

    # Loads scene *scene_id* next to the loaded scenes, now. It becomes
    # active with *activate*, or when no scene is active.
    def load_additive(scene_id : String, *, spawn : String = "", snapshot : JSON::Any? = nil,
                      activate : Bool = false) : LoadedScene
      unload(scene_id) if scene?(scene_id)
      document = take_preload(scene_id) || build_document(scene_id)
      mount(document, scene_id, spawn, snapshot, activate || @active.nil?)
    end

    # Builds scene *scene_id* on the world's `Jobs` pool and adopts it at a
    # later frame boundary: next to the loaded scenes when *additive*, or in
    # their place. With *preload_dependencies*, the scenes it can switch to
    # are preloaded once it is adopted.
    def load_async(scene_id : String, *, spawn : String = "", additive : Bool = true,
                   activate : Bool = !additive, snapshot : JSON::Any? = nil,
                   preload_dependencies : Bool = true) : SceneLoad
      if (preload = @preloads.delete(scene_id)) && !preload.state.failed?
        load = preload.promote(spawn, additive, activate, snapshot, preload_dependencies)
        @loads << load
        return load
      end
      load = SceneLoad.new(scene_id, submit(scene_id), spawn: spawn, additive: additive, activate: activate,
        snapshot: snapshot, preload_dependencies: preload_dependencies)
      @loads << load
      load
    end

    # Builds scene *scene_id* in the background without adopting it, so a
    # later `#load`, `#load_additive`, `#load_async` or `#request_load` of it
    # only adopts the built tree.
    def preload(scene_id : String) : SceneLoad
      @preloads[scene_id] ||= SceneLoad.new(scene_id, submit(scene_id), mount: false)
    end

    # Whether scene *scene_id* is preloading or preloaded.
    def preloaded?(scene_id : String) : Bool
      @preloads.has_key?(scene_id)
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

    # Reloads the active scene from its source, in place of every loaded scene.
    def reload : Instance?
      id = active_id || return nil
      load(id, spawn: active_spawn)
    end

    # Makes loaded scene *scene_id* the active one.
    def activate(scene_id : String) : LoadedScene
      scene = scene?(scene_id) || raise Error.new("Scene #{scene_id} isn't loaded")
      set_active(scene)
      scene
    end

    # Destroys every loaded scene and forgets pending background loads.
    def unload : Nil
      @world.request_collect unless @scenes.empty?
      @scenes.each { |scene| destroy(scene) }
      @scenes.clear
      @loads.clear
      set_active(nil)
    end

    # Destroys loaded scene *scene_id*. When it was active, the most recently
    # loaded remaining scene becomes active. Returns whether it was loaded.
    def unload(scene_id : String) : Bool
      scene = scene?(scene_id) || return false
      destroy(scene)
      @scenes.delete(scene)
      set_active(@scenes.last?) if @active.same?(scene)
      @world.request_collect
      true
    end

    # The scenes *document* can switch to: the `scene` arguments of its
    # `garnet.load_scene` and `garnet.ui.load_scene` actions, in tree order.
    def dependencies(document : Document) : Array(String)
      found = [] of String
      collect_dependencies(document.tree, found)
      found.uniq
    end

    # Adopts background loads whose build finished, at most
    # `MOUNTS_PER_FRAME` per call, and drops failed ones after logging.
    # `LoaderPlugin` runs it each frame; call it at a boundary otherwise.
    def poll : Nil
      mounted = 0
      @loads.reject! do |load|
        document = load.document?
        if load.state.failed?
          Log.error(exception: load.error) { "Scene #{load.id} failed to load" }
          next true
        end
        next false unless document && mounted < MOUNTS_PER_FRAME
        mounted += 1
        scene = if load.additive?
                  unload(load.id) if scene?(load.id)
                  mount(document, load.id, load.spawn, load.snapshot, load.activate? || @active.nil?)
                else
                  replace(document, load.id, load.spawn, load.snapshot)
                end
        load.loaded(scene)
        preload_dependencies(document) if load.preload_dependencies?
        true
      end
    end

    private def submit(scene_id : String) : Jobs::Future(Document)
      prepare_project
      registry = @registry
      if id = @catalog.try(&.scene_id?(scene_id))
        return @world.jobs.submit do
          source = registry.scene_asset_source?(id) || raise Error.new("Unknown scene #{id}")
          Document.new(registry, source)
        end
      end
      source = resolve_source(scene_id)
      @world.jobs.submit { Document.new(registry, source) }
    end

    private def build_document(scene_id : String) : Document
      prepare_project
      Document.new(@registry, resolve_source(scene_id))
    end

    # A finished or running preload of *scene_id*, waited for here.
    private def take_preload(scene_id : String) : Document?
      preload = @preloads.delete(scene_id) || return
      preload.document!
    rescue error
      Log.warn(exception: error) { "Preloading #{scene_id} failed; building it again" }
      nil
    end

    private def preload_dependencies(document : Document) : Nil
      dependencies(document).each do |id|
        next if scene?(id) || @preloads.has_key?(id)
        preload(id)
      rescue error : Error | IO::Error
        Log.warn(exception: error) { "Could not preload scene #{id}" }
      end
    end

    private def collect_dependencies(value : JSON::Any, found : Array(String)) : Nil
      if hash = value.as_h?
        if (id = hash["id"]?.try(&.as_s?)) && LOAD_SCENE_ACTIONS.includes?(id)
          hash["values"]?.try(&.["scene"]?).try(&.as_s?).try { |scene| found << scene unless scene.empty? }
        end
        hash.each_value { |child| collect_dependencies(child, found) }
      elsif array = value.as_a?
        array.each { |child| collect_dependencies(child, found) }
      end
    end

    private def replace(document : Document, id : String, spawn : String, snapshot : JSON::Any?) : LoadedScene
      @scenes.each { |scene| destroy(scene) }
      had_scenes = !@scenes.empty?
      @scenes.clear
      scene = mount(document, id, spawn, snapshot, true)
      @world.request_collect if had_scenes
      scene
    end

    private def mount(document : Document, id : String, spawn : String, snapshot : JSON::Any?, activate : Bool) : LoadedScene
      inst = document.preview
      if @auto_scene3d_root && !inst.root.has_component?(Garnet::Scene::Components::Scene3DRoot)
        inst.root << Garnet::Scene::Components::Scene3DRoot.new
      end
      ensure_screen_camera(inst) if @auto_screen_camera
      snapshot.try { |state| @registry.restore(inst, state) }
      @world.adopt(inst.root)
      scene = LoadedScene.new(id, document, inst, spawn)
      @scenes << scene
      set_active(scene) if activate
      @on_load.each &.call(inst, document, id)
      scene
    end

    private def destroy(scene : LoadedScene) : Nil
      root = scene.instance.root
      @world.destroy(root) unless root.dead?
    end

    private def set_active(scene : LoadedScene?) : Nil
      @active = scene
      active = @world.resource(ActiveScene) { ActiveScene.new }
      active.instance = scene.try(&.instance)
      active.document = scene.try(&.document)
    end

    private def resolve_source(scene_id : String) : String
      if id = @catalog.try(&.scene_id?(scene_id))
        return @registry.scene_asset_source?(id) || raise Error.new("Unknown scene #{id}")
      end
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
  # and mounts the startup scene during `Phase::Startup` (after all plugins have
  # registered their custom components and actions).
  class LoaderPlugin
    include Garnet::Plugin

    getter project_dir : String?
    getter scene : String?
    getter scene_source : String?
    getter? auto_scene3d_root : Bool
    getter? auto_screen_camera : Bool
    @manager : SceneManager? = nil

    def initialize(*, @project_dir : String? = nil, @scene : String? = nil,
                   @scene_source : String? = nil,
                   @auto_scene3d_root : Bool = true, @auto_screen_camera : Bool = true)
    end

    # The startup scene a build profile chose (`"scene"` in
    # `release/profiles/<id>.profile.json`): `garnet build --profile`
    # compiles with `GARNET_BUILD_SCENE` set, and it applies when neither
    # the plugin's *scene* nor `GARNET_SCENE` names one. Empty otherwise.
    BUILD_SCENE = {{ env("GARNET_BUILD_SCENE") || "" }}

    # The scene to start with: *explicit* (the plugin's *scene*), else
    # *environment* (`GARNET_SCENE`), else *built* (`BUILD_SCENE`); nil
    # means the project's start scene.
    def self.startup_scene(explicit : String?, environment : String? = ENV["GARNET_SCENE"]?, built : String = BUILD_SCENE) : String?
      explicit || environment.presence || built.presence
    end

    # Resolves the project directory from an explicit argument, `GARNET_PROJECT`,
    # a macOS `.app/Contents/Resources` bundle, a Windows or Linux package
    # (the project file beside the executable), or upward search from
    # `Dir.current`.
    def self.resolve_project_dir(explicit : String? = nil, executable : String? = Process.executable_path) : String?
      return File.expand_path(explicit) if explicit && !explicit.empty?
      if env = ENV["GARNET_PROJECT"]?
        return File.expand_path(env) unless env.empty?
      end
      if exe = executable
        resources = File.expand_path("../Resources", File.dirname(exe))
        return resources if File.file?(File.join(resources, CLI::Project::FILENAME))
        beside = File.dirname(exe)
        return beside if File.file?(File.join(beside, CLI::Project::FILENAME))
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

      # Adopts scenes built in the background, at the frame's boundary.
      world.schedule.add(:update, order: -100, name: "garnet.scene_loader.stream") do |w, _|
        w.defer { manager.poll } if manager.streaming?
      end

      world.schedule.add(:startup, order: -100, name: "garnet.scene_loader.startup") do |w, _|
        next if manager.instance
        manager.prepare_project
        source_override = @scene_source || ENV["GARNET_SCENE_SOURCE"]?
        if source_override && !source_override.empty?
          if File.file?(source_override)
            manager.load_source(File.read(source_override), id: source_override)
          else
            manager.load_source(source_override, id: "<env>")
          end
          next
        end
        target_scene = LoaderPlugin.startup_scene(@scene)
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
          manager.load(target_scene)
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
  end
end

module Garnet::SceneData
  # Registers the physics schemas (`garnet.collider3d`,
  # `garnet.rigid_body3d`) when `garnet-physics3d-scene/scene_data` is
  # loaded; otherwise does nothing.
  def self.register_physics(registry : Registry) : Nil
    {% if Garnet.has_constant?(:Physics3D) && Garnet::Physics3D.has_constant?(:Scene) &&
            Garnet::Physics3D::Scene.has_constant?(:SchemaPlugin) %}
      Garnet::Physics3D::Scene.register(registry)
    {% end %}
  end
end
