require "../../garnet-scene-data"
require "garnet-cli/project"
require "../editor"
require "./commands"
require "./contributions"
require "./jobs"
require "./asset_picker"
require "./asset_operations"
require "./releases"
require "./thumbnail_cache"
require "./mode_attachment"

module Garnet::Editor
  # Marks a subclass of `EditorMode` as an editor mode: a workspace in the
  # editor's top bar, such as Scenes, Code or a plugin's Animation mode.
  #
  # *id* is the stable identifier commands, plugin kinds and saved layouts
  # use; *title* is the top-bar label; modes sort by *order*, then title
  # (Scenes is 10, Code 20).
  #
  # ```
  # @[Garnet::Editor::Mode(id: "sprites", title: "Sprites", order: 30)]
  # class SpritesMode < Garnet::Editor::EditorMode
  #   def view : Garnet::Entity
  #     Garnet::UI::Widgets.panel
  #   end
  # end
  # ```
  annotation Mode
  end

  # Marks an abstract subclass of `EditorPlugin` as a kind of plugin that
  # *mode* uses, such as the Sprites mode's "frame importers". Plugins of a
  # kind whose mode isn't in the editor build are skipped. Without *mode*,
  # the kind belongs to the editor itself (see `ScenesPlugin` and
  # `CommandPlugin`).
  #
  # ```
  # @[Garnet::Editor::PluginKind(mode: "sprites")]
  # abstract class SpriteImporter < Garnet::Editor::EditorPlugin
  #   abstract def extensions : Array(String)
  # end
  # ```
  annotation PluginKind
  end

  # Marks a concrete `EditorPlugin` subclass as a plugin with the stable
  # *id*. Its kind is its nearest superclass annotated with `PluginKind`.
  #
  # ```
  # @[Garnet::Editor::Plugin(id: "aseprite")]
  # class AsepriteImporter < SpriteImporter
  #   def extensions : Array(String)
  #     ["aseprite", "ase"]
  #   end
  # end
  # ```
  annotation Plugin
  end

  # What a mode or plugin can reach in the running editor:
  #
  # * the command bus, the discovered plugins, the project's extensions,
  #   fonts and the console;
  # * the editor's state through its `Workbench`: the open document and
  #   project, the registry and the selection (`#document`, `#session`,
  #   `#registry`, `#selection`, `#select`);
  # * `#contributions`, where modes and plugins add menu items, toolbar
  #   buttons, status-bar text, viewport overlays, "Open with" handlers and
  #   settings pages;
  # * `#setting`, the values of those settings pages;
  # * `#jobs`, the background job runner for bakes, simulations and other
  #   long work;
  # * `#asset_picker`, through which reference fields ask a library mode
  #   for an asset (`#pick_asset`, `#choose_asset`);
  # * `#thumbnails`, asset thumbnails made in the background;
  # * `#asset_operations`, the undoable asset library operations (move,
  #   rename, trash, settings, reimport) the MCP server and CLI share.
  class Context
    getter commands : Commands
    getter plugins : PluginSet
    getter extensions : Extensions
    getter font : Garnet::Text::FontFamily
    getter project_root : String?
    getter contributions = Contributions.new
    getter settings : Settings
    # Runs long work off the editor thread (see `JobRunner`).
    getter jobs : JobRunner
    # Asset requests from reference fields (see `AssetPicker`).
    getter asset_picker = AssetPicker.new
    # Asset thumbnails, made on `#jobs` and shared by every mode.
    getter thumbnails : ThumbnailCache
    # The editor whose state this context reaches, if any.
    property workbench : Workbench?

    def initialize(@commands : Commands, @plugins : PluginSet, @extensions : Extensions, @font : Garnet::Text::FontFamily,
                   *, @project_root : String? = nil, @log : Proc(String, Nil) = ->(_message : String) { },
                   @report : Proc(Exception, Nil) = ->(_error : Exception) { }, @switch : Proc(String, Nil) = ->(_id : String) { },
                   @settings : Settings = Settings.new, @jobs : JobRunner = JobRunner.new)
      @thumbnails = ThumbnailCache.new(@jobs)
    end

    # Whether this context reaches a running editor's state.
    def workbench? : Bool
      !@workbench.nil?
    end

    # The open scene's document.
    def document : SceneData::Document
      editor.document
    end

    # The component registry.
    def registry : SceneData::Registry
      editor.registry
    end

    # The open project, or nil for a single-scene editor.
    def session : ProjectSession?
      editor.session
    end

    # The project's asset database, when a project is open.
    def assets : Content::AssetDatabase?
      session.try(&.database)
    end

    # The selected scene nodes, the active one last.
    def selection : Array(String)
      editor.selected_ids
    end

    # Selects scene nodes by id.
    def select(ids : Enumerable(String)) : Nil
      editor.select_nodes(ids)
    end

    # Opens a throwaway Preview World with a floor, sky, sun, orbit camera
    # and optional test pawn, which the editor advances every frame (see
    # `SandboxStage`). Close it with `#close_sandbox`.
    def open_sandbox(*, floor : Bool = true, lighting : Bool = true, pawn : Bool = false,
                     pawn_model : String? = nil, floor_size : Float64 = 40.0) : SandboxStage
      editor.open_sandbox(floor: floor, lighting: lighting, pawn: pawn, pawn_model: pawn_model, floor_size: floor_size)
    end

    def close_sandbox(stage : SandboxStage) : Nil
      editor.close_sandbox(stage)
    end

    # A panel showing *stage* through its camera, for a mode's own layout
    # (see `Workspace#sandbox_view`).
    def sandbox_view(stage : SandboxStage, gizmo : SandboxGizmo? = nil) : Garnet::Entity
      editor.sandbox_view(stage, gizmo)
    end

    # The image file at *path* as a texture, if this editor can decode it.
    def load_image(path : String) : Graphics::Texture?
      editor.load_image(path)
    end

    # The problems the discovered `Validator`s find in the open project's
    # assets (see `AssetValidation`), after the session's own: while the
    # latest refresh of the project failed (an asset names one that doesn't
    # exist, a scene no longer builds), the session keeps the last good
    # library, and that failure leads the list (domain `"assets"`, code
    # `import_blocked`). Raises `ArgumentError` without a project.
    def asset_problems : Array(AssetProblem)
      database = assets || raise ArgumentError.new("Validating assets needs an open project")
      problems = AssetValidation.run(database, @plugins)
      session.try(&.import_error).try do |error|
        failure = error.as?(ImportFailure)
        message = "The project's assets didn't refresh: #{error.message}"
        problems.unshift(AssetProblem.new("editor.session", "assets", "import_blocked", :error, message,
          failure.try(&.path) || "", asset: failure.try(&.reference)))
      end
      problems
    end

    # The value of *key* on settings page *page*, or the field's default.
    def setting(page : String, key : String) : JSON::Any?
      @settings[page, key] || @contributions.settings_pages.find(&.id.==(page)).try do |found|
        found.schema.fields.find(&.key.==(key)).try(&.default)
      end
    end

    private def editor : Workbench
      @workbench || raise "This editor context has no workbench: it isn't attached to a running editor"
    end

    @asset_operations : AssetOperations?

    # The open project's asset operations (see `AssetOperations`), one
    # history per project session. Raises `ArgumentError` without a project.
    def asset_operations : AssetOperations
      current = session || raise ArgumentError.new("Asset operations need an open project")
      operations = @asset_operations
      return operations if operations && operations.session.same?(current)
      @asset_operations = AssetOperations.new(current)
    end

    # The build profiles service, if anything used it yet.
    @releases : Releases?

    def releases? : Releases?
      @releases
    end

    # The open project's build profiles, builds and build history (see
    # `Releases`), one per project session. Raises `ArgumentError` without
    # a project.
    def releases : Releases
      current = session || raise ArgumentError.new("Build profiles need an open project")
      releases = @releases
      return releases if releases && releases.session.same?(current)
      releases.try(&.close)
      @releases = Releases.new(current, @jobs)
    end

    # Opens source file *path* at *line* in the Code mode (see
    # `Workbench#open_source`), as a compiler diagnostic links to it.
    def open_source(path : String, line : Int32? = nil) : Bool
      @workbench.try(&.open_source(path, line)) || false
    end

    # Opens profiling session *path* in the Profiler mode.
    def show_profile_session(path : String) : Bool
      @workbench.try(&.show_profile_session(path)) || false
    end

    # Asks for an asset for *label* (accepting only *kinds* when given):
    # opens an `AssetPicker` request from the current mode and switches to
    # the picker's provider mode, if one registered. *choose* receives the
    # chosen asset reference once `#choose_asset` answers.
    def pick_asset(label : String, *, kinds : Enumerable(String)? = nil, &choose : String -> Nil) : AssetPicker::Request
      origin = @workbench.try(&.mode)
      request = @asset_picker.request(label, kinds: kinds, origin: origin) { |reference| choose.call(reference) }
      @asset_picker.provider.try { |provider| switch_mode(provider) unless provider == origin }
      request
    end

    # Answers the open asset request with asset *reference* (a logical ID,
    # GUID or path) and switches back to the mode that asked. Returns false
    # when no request is open. Raises `ArgumentError` for an asset the
    # request doesn't accept, and `Content::AssetError` for an unknown one.
    def choose_asset(reference : String) : Bool
      return false unless @asset_picker.pending
      entry = (assets || raise ArgumentError.new("Choosing an asset needs an open project")).entry(reference)
      request = @asset_picker.choose(entry.reference, entry.kind) || return false
      request.origin.try { |origin| switch_mode(origin) }
      true
    end

    # Closes the open asset request unanswered and switches back to the
    # mode that asked.
    def cancel_asset_pick : Nil
      @asset_picker.cancel.try(&.origin).try { |origin| switch_mode(origin) }
    end

    # Writes *message* to the editor console.
    def log(message : String) : Nil
      @log.call(message)
    end

    # Shows *error* in the editor console.
    def report(error : Exception) : Nil
      @report.call(error)
    end

    # Makes the mode with *id* active.
    def switch_mode(id : String) : Nil
      @switch.call(id)
    end
  end

  # The name modes and plugins used before `Context` took on the editor's
  # state and contributions.
  alias ModeContext = Context

  enum AttachmentKind
    File
    Selection
    Diagnostics
  end

  # A mode advertises its controls without reading files or serializing the
  # selection. Capture runs on the editor thread when the user asks for it.
  class AttachmentSource
    getter kind : AttachmentKind

    def initialize(@kind : AttachmentKind, &@capture : -> ModeAttachment)
    end

    def capture : ModeAttachment
      @capture.call
    end
  end

  # Base class of editor modes (see `Mode`). A mode is created once per
  # editor window with no arguments, then `#attach`ed to the editor.
  abstract class EditorMode
    @context : ModeContext?

    # The editor this mode runs in, available from `#setup` on.
    def context : ModeContext
      @context || raise "Editor mode #{self.class} is not attached to an editor"
    end

    # Connects the mode to the editor and runs `#setup`. Called once.
    def attach(context : ModeContext) : Nil
      raise "Editor mode #{self.class} is already attached" if @context
      @context = context
      setup
    end

    # Registers the mode's commands and builds its state. Runs before `#view`.
    def setup : Nil
    end

    # The mode's root view, shown below the top bar while the mode is
    # active. Called once; the editor shows and hides the same entity.
    abstract def view : Garnet::Entity

    # Lightweight identities for MCP and command review. Do not serialize
    # documents or read file contents merely to report the active tab.
    def mode_state : JSON::Any
      JSON.parse("{}")
    end

    # Changes when the same tab starts offering different capture actions.
    # This is polled while composing, so keep it allocation-free.
    def attachment_variant : String?
      nil
    end

    # Other workbench views can request a snapshot from this mode. Modes
    # opt in independently and never inherit a hidden view's selection.
    def attachment_sources : Array(AttachmentSource)
      [] of AttachmentSource
    end

    # Resolve against current project state before changing the selection.
    # Only modes opting in can be reached through a message reference.
    def reveal_reference(parts : Array(String)) : Bool
      false
    end

    # Called when the mode becomes active.
    def activated : Nil
    end

    # Called when another mode becomes active.
    def deactivated : Nil
    end

    # Preserve in-progress edits before the workspace closes.
    def checkpoint : Nil
    end

    # Called every editor frame while the mode is active.
    def refresh : Nil
    end

    # Handles Save while active; returns false to let the editor save the
    # open scene.
    def save : Bool
      false
    end

    # Handles Undo (*undo*) or Redo while active; returns false to let the
    # editor undo the open scene.
    def history(undo : Bool) : Bool
      false
    end

    # Whether Undo and Redo are possible in this mode, or nil to use the
    # open scene's history.
    def history_state : {Bool, Bool}?
      nil
    end

    # The asset reference whose history `#history` acts on, if any. When
    # the newest multi-document transaction includes it (and nothing it
    # touched changed since), Undo and Redo revert or reapply the whole
    # transaction instead (see `ProjectSession#transact`).
    def history_document : String?
      nil
    end

    # Persisted panel sizing and collapsed state for this mode, written to
    # `.garnet/workspace.json` under `"modes_layout"`.
    def layout_state : JSON::Any?
      nil
    end

    # Restores a previously saved `#layout_state` payload. Modes that build
    # their UI lazily retain the payload until `#build` runs.
    def restore_layout_state(state : JSON::Any) : Nil
    end

    # Cheap fingerprint of the mode's live panel sizing/collapsed state for
    # debounced layout auto-saving.
    def layout_signature : UInt64
      0_u64
    end
  end

  # Base class of every plugin kind (see `PluginKind` and `Plugin`). Plugins
  # are created once per editor window with no arguments.
  abstract class EditorPlugin
  end

  # A plugin for the Scenes mode: adds dock panels, inspector controls,
  # commands and placeables to `Extensions` before the editor builds.
  #
  # ```
  # @[Garnet::Editor::Plugin(id: "game.waypoints")]
  # class WaypointTools < Garnet::Editor::ScenesPlugin
  #   def configure(extensions : Garnet::Editor::Extensions) : Nil
  #     extensions.dock_panel(:waypoints, "Waypoints") { |document| ... }
  #   end
  # end
  # ```
  @[PluginKind(mode: "scenes")]
  abstract class ScenesPlugin < EditorPlugin
    abstract def configure(extensions : Extensions) : Nil
  end

  # A plugin that adds editor-wide commands, which appear in the command
  # palette and can be bound in the keymap.
  @[PluginKind]
  abstract class CommandPlugin < EditorPlugin
    abstract def register(commands : Commands, context : ModeContext) : Nil
  end

  # A plugin that adds to the editor's UI through `Context#contributions`:
  # menu items, toolbar buttons, status-bar text, viewport overlays, "Open
  # with" handlers and settings pages. Runs after commands are registered,
  # so contributions can name any command.
  #
  # ```
  # @[Garnet::Editor::Plugin(id: "game.paths")]
  # class PathTools < Garnet::Editor::WorkbenchPlugin
  #   def contribute(context : Garnet::Editor::Context) : Nil
  #     context.contributions.menu_item(:workspace, "game.paths.rebuild")
  #     context.contributions.status("paths") { "#{count} paths" }
  #     context.contributions.overlay("paths") { |overlay| draw_paths(overlay) }
  #   end
  # end
  # ```
  @[PluginKind]
  abstract class WorkbenchPlugin < EditorPlugin
    abstract def contribute(context : Context) : Nil
  end

  # A plugin that registers editable asset document kinds (`SceneData::DocumentType`)
  # so `garnet asset apply|validate|schema`, `ProjectSession` and the editor MCP
  # server edit them with the same revision-checked, undoable operation protocol
  # as scenes and data tables.
  #
  # ```
  # @[Garnet::Editor::Plugin(id: "sprites.documents")]
  # class SpriteDocuments < Garnet::Editor::DocumentPlugin
  #   def register(documents : Garnet::SceneData::DocumentRegistry) : Nil
  #     documents.register(SpriteSheetDocumentType.new)
  #   end
  # end
  # ```
  @[PluginKind]
  abstract class DocumentPlugin < EditorPlugin
    abstract def register(documents : SceneData::DocumentRegistry) : Nil
  end

  # The editor modes and plugins compiled into this editor build.
  #
  # `.discover` collects every type annotated with `Mode` or `Plugin` at
  # compile time, so including a plugin's source (a shard in
  # `editor.dependencies` or a file in `editor.plugins` of
  # `garnet.project.json`) is all it takes to enable it.
  class PluginSet
    record ModeInfo, id : String, title : String, order : Int32, mode : EditorMode
    record PluginInfo, id : String, kind : String, mode : String?, plugin : EditorPlugin

    @modes = [] of ModeInfo
    @plugins = [] of PluginInfo
    @skipped = [] of PluginInfo
    @excluded = [] of String

    # The id of the built-in Scenes mode, which every profile keeps.
    SCENES_MODE = "scenes"

    # The modes, in top-bar order.
    def modes : Array(ModeInfo)
      @modes.dup
    end

    # Plugins whose kind belongs to a mode this build doesn't include.
    def skipped : Array(PluginInfo)
      @skipped.dup
    end

    # Every plugin in use, in discovery order.
    def plugin_infos : Array(PluginInfo)
      @plugins.dup
    end

    def mode?(id : String) : ModeInfo?
      @modes.find(&.id.==(id))
    end

    def mode(id : String) : ModeInfo
      mode?(id) || raise KeyError.new("No editor mode #{id}")
    end

    # Adds a mode. Raises `ArgumentError` for an empty or duplicate id.
    def add_mode(id : String, title : String, order : Int32, mode : EditorMode) : Nil
      raise ArgumentError.new("Editor mode #{mode.class} needs an id and a title") if id.empty? || title.empty?
      raise ArgumentError.new("Duplicate editor mode #{id}") if mode?(id)
      @modes << ModeInfo.new(id, title, order, mode)
      @modes.sort_by! { |info| {info.order, info.title} }
    end

    # Adds a plugin of the kind named *kind*, used by mode *mode*.
    def add_plugin(id : String, kind : String, mode : String?, plugin : EditorPlugin) : Nil
      raise ArgumentError.new("Editor plugin #{plugin.class} needs an id") if id.empty?
      if (@plugins + @skipped).any?(&.id.==(id))
        raise ArgumentError.new("Duplicate editor plugin #{id}")
      end
      @plugins << PluginInfo.new(id, kind, mode, plugin)
    end

    # Sets aside plugins whose mode isn't in this build. Call after adding
    # every mode and plugin.
    def finish : self
      usable, missing = @plugins.partition { |info| (needed = info.mode).nil? || !mode?(needed).nil? }
      @plugins = usable
      @skipped.concat(missing)
      self
    end

    # Plugins and modes left out by the editor profile in use (see `#restrict`).
    def excluded : Array(String)
      @excluded.dup
    end

    # Keeps only the modes and plugins that *profile* (from `editor.profiles`
    # in `garnet.project.json`, chosen with `garnet edit --profile`) lists.
    # The Scenes mode always stays: it hosts the workspace's scene editing.
    # Plugins of a removed mode are skipped like those of a mode the build
    # lacks. An empty list in the profile keeps everything.
    def restrict(profile : CLI::EditorProfile) : self
      kept, removed = @modes.partition { |info| info.id == SCENES_MODE || profile.mode?(info.id) }
      @modes = kept
      @excluded.concat(removed.map(&.id))
      allowed, disabled = @plugins.partition { |info| profile.plugin?(info.id) }
      @plugins = allowed
      @excluded.concat(disabled.map(&.id))
      finish
    end

    # The plugins of *kind*, a class annotated with `PluginKind`.
    def plugins(kind : T.class) : Array(T) forall T
      @plugins.compact_map { |info| info.plugin.as?(T) if info.kind == T.name }
    end

    # Builds a `SceneData::DocumentRegistry` with the built-in kinds (`"data"`,
    # `"material"`, `"anim"`, `"animgraph"`) plus every kind registered by
    # discovered `DocumentPlugin`s.
    def document_registry : SceneData::DocumentRegistry
      registry = SceneData::DocumentRegistry.default
      plugins(DocumentPlugin).each(&.register(registry))
      registry
    end

    # Every mode and plugin compiled into the program (see `Mode`,
    # `PluginKind` and `Plugin`). Compile errors name a mode without its
    # annotation, a plugin without one, or a plugin with no kind.
    def self.discover : PluginSet
      set = new
      {% for type in EditorMode.all_subclasses %}
        {% unless type.abstract? %}
          {% info = type.annotation(Mode) %}
          {% raise "#{type} must be annotated with @[Garnet::Editor::Mode(id: ..., title: ...)]" unless info && info[:id] && info[:title] %}
          set.add_mode({{ info[:id] }}, {{ info[:title] }}, {{ info[:order] || 100 }}, {{ type }}.new)
        {% end %}
      {% end %}
      {% for type in EditorPlugin.all_subclasses %}
        {% unless type.abstract? %}
          {% info = type.annotation(Plugin) %}
          {% raise "#{type} must be annotated with @[Garnet::Editor::Plugin(id: ...)]" unless info && info[:id] %}
          {% kind = type.ancestors.find(&.annotation(PluginKind)) %}
          {% raise "#{type} has no plugin kind: one of its superclasses must be annotated with @[Garnet::Editor::PluginKind]" unless kind %}
          set.add_plugin({{ info[:id] }}, {{ kind.name.stringify }}, {{ kind.annotation(PluginKind)[:mode] }}, {{ type }}.new)
        {% end %}
      {% end %}
      set.finish
    end
  end
end

require "./asset_validation"
require "./asset_previewers"
require "./asset_drag"
