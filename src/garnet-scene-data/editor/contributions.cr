require "json"
require "./commands"
require "./session"
require "./gizmos"
require "./gizmos_2d"
require "./sandbox"
require "./sandbox_gizmo"

module Garnet::Editor
  # The editor state a mode or plugin may read and change through its
  # `Context`. The editor workspace implements it; a headless context has
  # none (see `Context#workbench?`).
  #
  # Everything here is read when needed: compare `document.revision` or
  # `#selection` with what you saw last frame rather than waiting to be
  # told about changes.
  module Workbench
    # The open scene's document.
    abstract def document : SceneData::Document

    # The component registry the editor was built with.
    abstract def registry : SceneData::Registry

    # The open project, or nil for a single-scene editor.
    abstract def session : ProjectSession?

    # The selected scene nodes, the active one last.
    abstract def selected_ids : Array(String)

    # Selects scene nodes by id (an empty list clears the selection).
    abstract def select_nodes(ids : Enumerable(String)) : Nil

    # The id of the mode the user sees.
    abstract def mode : String

    # Opens a sandbox stage the editor advances every frame until
    # `#close_sandbox` (see `SandboxStage`).
    abstract def open_sandbox(*, floor : Bool = true, lighting : Bool = true, pawn : Bool = false,
                              pawn_model : String? = nil, floor_size : Float64 = 40.0) : SandboxStage

    # Stops and forgets a sandbox stage.
    abstract def close_sandbox(stage : SandboxStage) : Nil

    # A panel that draws *stage* through its orbit camera, steered by
    # dragging, the wheel and keys while it has focus, with *gizmo* on its
    # target node.
    abstract def sandbox_view(stage : SandboxStage, gizmo : SandboxGizmo? = nil) : Garnet::Entity

    # The image file at *path* as a texture, or nil when this editor build
    # has no image decoder or the file isn't an image.
    abstract def load_image(path : String) : Graphics::Texture?

    # Opens source file *path* in the Code mode at *line* (1-based) and
    # shows that mode. Returns false when the editor can't show it.
    def open_source(path : String, line : Int32? = nil) : Bool
      false
    end

    # Opens profiling session *path* (a `.gprof` file) in the Profiler mode
    # and shows that mode. Returns false when it can't be read.
    def show_profile_session(path : String) : Bool
      false
    end
  end

  # A command in one of the editor's menus. *menu* is `:workspace` (the top
  # bar's More menu) or `:entity` (the inspector's Actions menu for the
  # selected entity). *label* defaults to the command's title.
  record MenuItem, menu : Symbol, command : String, label : String? = nil

  # A command button in the top bar, shown while *mode* is active (always,
  # when nil).
  record ToolbarItem, command : String, label : String, mode : String? = nil, sidebar : Bool = false

  # Text in the editor's status bar, read every frame; nil hides it.
  record StatusItem, id : String, text : Proc(String?)

  # What a viewport overlay draws with: the canvas over the Scenes
  # viewport, the projection from scene to viewport coordinates, the scene
  # being edited and the selected node.
  record OverlayContext, canvas : Graphics::Recorder, projection : Graphics::ViewportProjection,
    instance : SceneData::Instance, selected : String?

  # Draws over the Scenes viewport every frame (markers, paths, bounds).
  record Overlay, id : String, draw : Proc(OverlayContext, Nil)

  # Opens assets of *kind* (`"texture"`, `"scene"`, a plugin's own kind) in
  # some tool; the asset inspector offers it as "Open with *title*".
  record OpenWith, kind : String, title : String, open : Proc(String, Nil)

  # A page of settings shown under the editor's Settings, with the fields
  # of *schema*. Values are kept per project in
  # `.garnet/settings.json` and read with `Context#setting`.
  record SettingsPage, id : String, title : String, schema : SceneData::Schema

  # What modes and plugins add to the editor's UI. Register through
  # `Context#contributions`, typically in `EditorMode#setup` or
  # `WorkbenchPlugin#contribute`.
  class Contributions
    getter menu_items = [] of MenuItem
    getter toolbar_items = [] of ToolbarItem
    getter status_items = [] of StatusItem
    getter overlays = [] of Overlay
    getter open_with = [] of OpenWith
    getter settings_pages = [] of SettingsPage
    getter gizmos = [] of Gizmo

    MENUS = [:workspace, :entity]

    # Adds command *command* to *menu* (see `MenuItem`).
    def menu_item(menu : Symbol, command : String, label : String? = nil) : Nil
      raise ArgumentError.new("Unknown editor menu #{menu}; use #{MENUS.join(" or ")}") unless menu.in?(MENUS)
      @menu_items << MenuItem.new(menu, command, label)
    end

    # Adds a top-bar button running *command* (see `ToolbarItem`).
    # The workbench sidebar uses a single global toggle on the right edge.
    def toolbar_item(command : String, label : String, mode : String? = nil, *, sidebar : Bool = false) : Nil
      if sidebar
        raise ArgumentError.new("A workbench sidebar toggle must be global") if mode
        raise ArgumentError.new("A workbench sidebar toggle is already installed") if @toolbar_items.any?(&.sidebar)
      end
      @toolbar_items << ToolbarItem.new(command, label, mode, sidebar)
    end

    # Adds status-bar text (see `StatusItem`).
    def status(id : String, &text : -> String?) : Nil
      raise ArgumentError.new("Duplicate status item #{id}") if @status_items.any?(&.id.==(id))
      @status_items << StatusItem.new(id, text)
    end

    # Adds a Scenes viewport overlay (see `Overlay`).
    def overlay(id : String, &draw : OverlayContext -> Nil) : Nil
      raise ArgumentError.new("Duplicate viewport overlay #{id}") if @overlays.any?(&.id.==(id))
      @overlays << Overlay.new(id, draw)
    end

    # Adds a gizmo for nodes with component *component* (see `Gizmo`).
    # *draw* runs every frame the node is selected and registers handles
    # with `GizmoContext#handle`; *drag* starts a `GizmoDrag` when one is
    # pressed. `FieldDrag` turns a drag into one undoable field edit.
    def gizmo(id : String, component : String?, *, draw : Proc(GizmoContext, Nil),
              drag : Proc(GizmoContext, String, Tuple(Float32, Float32), GizmoDrag?)) : Nil
      raise ArgumentError.new("Duplicate gizmo #{id}") if id.in?(TransformGizmo::ID, Transform2DGizmo::ID) || @gizmos.any?(&.id.==(id))
      @gizmos << Gizmo.new(id, component, draw, drag)
    end

    # Adds an "Open with" handler for assets of *kind* (see `OpenWith`).
    def open_with(kind : String, title : String, &open : String -> Nil) : Nil
      @open_with << OpenWith.new(kind, title, open)
    end

    # Adds a settings page (see `SettingsPage`).
    def settings_page(id : String, title : String, schema : SceneData::Schema) : Nil
      raise ArgumentError.new("Duplicate settings page #{id}") if @settings_pages.any?(&.id.==(id))
      @settings_pages << SettingsPage.new(id, title, schema)
    end

    # The "Open with" handlers for assets of *kind*.
    def openers(kind : String) : Array(OpenWith)
      @open_with.select(&.kind.==(kind))
    end
  end

  # Settings values per page, saved to a JSON file.
  class Settings
    @values = {} of String => Hash(String, JSON::Any)

    # Reads *path* if it exists; nil keeps settings in memory only.
    def initialize(@path : String? = nil)
      if (file = @path) && File.exists?(file)
        JSON.parse(File.read(file)).as_h?.try &.each do |page, values|
          values.as_h?.try { |fields| @values[page] = fields.dup }
        end
      end
    rescue JSON::ParseException
      @values.clear
    end

    # The value of *key* on *page*, or nil when it was never set.
    def [](page : String, key : String) : JSON::Any?
      @values[page]?.try(&.[key]?)
    end

    # Sets *key* on *page* and saves.
    def []=(page : String, key : String, value : JSON::Any) : JSON::Any
      (@values[page] ||= {} of String => JSON::Any)[key] = value
      save
      value
    end

    private def save : Nil
      file = @path || return
      Dir.mkdir_p(File.dirname(file))
      File.write(file, @values.to_pretty_json)
    end
  end
end
