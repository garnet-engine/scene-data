require "./workspace_viewport"
require "./session"
require "./build"
require "./dynamic_component_watcher"
require "./dynamic_preview_bridge"
require "garnet-runtime/diagnostics"
require "garnet-code-editor"
require "./builtin_modes"
require "./log_buffer"

# Native editor workspace that projects can host with their own registry,
# node templates, asset importers, and extensions.
module Garnet::Editor
  # Auto-discovers `.glb` / `.gltf` models inside a project's `assets/models/`
  # directory as palette placeables so any project with 3D model assets gets
  # drag-and-drop placement automatically in `garnet edit`.
  def self.discover_model_placeables(project : Project) : Array(Placeable)
    items = [] of Placeable
    models_dir = File.join(project.root, "assets", "models")
    return items unless Dir.exists?(models_dir)
    # Lists the folder rather than globbing it: `Dir.glob` reads `\` in
    # Windows paths as an escape.
    files = Dir.children(models_dir).select { |name| {".glb", ".gltf"}.includes?(File.extname(name).downcase) }
    files.map! { |name| File.join(models_dir, name) }.sort!.each do |file|
      base = File.basename(file)
      stem = File.basename(base, File.extname(base))
      rel = "models/#{base}"
      category, label, accent = if stem.starts_with?("arch_")
                                  {"Architecture", humanize_model_stem(stem.lchop("arch_")), Garnet::Color.new(0.86_f32, 0.72_f32, 0.48_f32, 1_f32)}
                                elsif stem.starts_with?("tree_")
                                  {"Foliage", humanize_model_stem(stem.lchop("tree_")), Garnet::Color.new(0.36_f32, 0.78_f32, 0.44_f32, 1_f32)}
                                elsif stem.starts_with?("prop_")
                                  {"Props", humanize_model_stem(stem.lchop("prop_")), Garnet::Color.new(0.54_f32, 0.76_f32, 0.92_f32, 1_f32)}
                                else
                                  {"Models", humanize_model_stem(stem), Garnet::Color.new(0.68_f32, 0.72_f32, 0.84_f32, 1_f32)}
                                end
      items << Placeable.new("model:#{stem}", label, category,
        ->(draft : SceneData::Draft, id : String, pos : Garnet::Math::Vec3, yaw : Float32, scale : Float32) {
          draft.append(draft.nodes.first.id, id)
          draft.rename(id, label)
          draft.add_component(id, Transform::BINDING, Transform.new(
            position: pos,
            rotation: Garnet::Math::Vec3.new(0_f32, yaw, 0_f32),
            scale: Garnet::Math::Vec3.new(scale, scale, scale),
          ))
          draft.add_component(id, "garnet.model3d", {"asset" => JSON::Any.new(rel)})
        }, accent: accent)
    end
    items
  end

  private def self.humanize_model_stem(stem : String) : String
    stem.split('_').reject(&.empty?).map(&.capitalize).join(' ')
  end
end

class Garnet::Editor::Workspace
  include Garnet::Editor::Workbench
  alias E = Garnet::Editor
  alias D = Garnet::SceneData
  alias U = Garnet::UI
  alias L = Garnet::Layout
  alias V = Garnet::Math::Vec3
  alias S = Garnet::Scene::Components
  alias G = Garnet::Graphics
  alias Entity = Garnet::Entity
  alias SidebarIcons = NamedTuple(open: U::Icon, closed: U::Icon)

  private PANELS           = [:hierarchy, :scene, :game, :inspector, :palette, :project, :console, :runtime, :diagnostics]
  private THEME            = U::Theme.palette(0x1e2228, 0x262a30, 0xfbf8f2, 0xb8c0ce, 0xf6b47c, 0x795c4d, 0x3b424d, 0xf5a18e)
  private TOP_BAR_FILL     = Garnet::Color.hex(0x3e444e)
  private TOP_BAR_BORDER   = Garnet::Color.hex(0x646b76)
  private DISCLOSURE_WIDTH = L::Length.points(19_f32)
  private DISCLOSURE_RIGHT = Garnet::Vector::Path.build do |path|
    path.move_to(0, 0)
    path.line_to(8, 4)
    path.line_to(0, 8)
    path.close
  end
  private DISCLOSURE_DOWN = Garnet::Vector::Path.build do |path|
    path.move_to(0, 0)
    path.line_to(8, 0)
    path.line_to(4, 8)
    path.close
  end

  getter document : D::Document, viewport : WorkshopViewport, view : U::Root, docks : U::DockLayout
  getter code_pane : Garnet::CodeEditor::CodePane
  getter file_navigator : Garnet::CodeEditor::FileNavigator
  getter code_side_panel : Garnet::CodeEditor::CodeSidePanel
  getter code_diagnostics_panel : Garnet::CodeEditor::DiagnosticsPanel
  # The editor command bus, keymap and the modes and plugins of this build.
  getter commands = E::Commands.new
  getter keymap : E::Keymap
  getter plugins : E::PluginSet
  getter code_workspace : Entity
  getter code_body : Entity
  @mode_content : Entity
  @workbench_sidebar : Entity
  @sidebar_icons : SidebarIcons?
  @poll_sidebar : Proc(Nil)?
  @close_sidebar : Proc(Nil)?
  @mode_id = "scenes"
  @mode_context : E::ModeContext?
  @mode_views = {} of String => Entity
  @pending_modes_layout = {} of String => JSON::Any
  @last_layout_signature : UInt64? = nil
  @layout_dirty_at : Time::Instant? = nil
  # The mode a remote command acts in (see `#run_remote_command`).
  @acting_mode : String?
  @command_palette : Entity?
  @nodes = NodeSelection.new

  # The current node: the last selected, which the inspector shows.
  def selection : String?
    @nodes.current
  end

  # Increments whenever the selection changes.
  def selection_revision : UInt64
    @nodes.revision
  end

  getter saved : String
  getter diagnostics = Garnet::Diagnostics.new
  @world = Garnet::World.new
  # The editor's own UI, in a world of its own: it runs the UI systems
  # (styles, bindings, attention) every frame, which must not tick the
  # scene being edited.
  @ui_world = Garnet::World.new
  @registry : D::Registry
  @extensions : E::Extensions
  @plugin_views = {} of Symbol => Entity
  @code_workspace : Entity
  @code_body : Entity
  @hierarchy : Entity
  # Holds the scene tab strip over the Scene view (see `#scene_tab_strip`).
  @scene_tab_holder : Entity
  @inspector : Entity
  @palette : Entity
  @palette_entries : Entity
  @project : Entity
  @project_entries : Entity
  @console : Entity
  @runtime : Entity
  @diagnostics_panel : Entity
  @gpu_panel : Entity
  @gpu_frames_shown : UInt64? = nil
  @gpu_shown_at : Time::Instant? = nil
  @toolbar : Entity
  @scene_tools : Entity
  @game_tools : Entity
  @game_start : Entity
  @toolbar_menus = [] of Entity
  @inspector_menus = [] of Entity
  # The inspector's entity reference fields a hierarchy row can be
  # dropped on, with what a drop sets; rebuilt with the inspector.
  @reference_drops = [] of Tuple(Entity, Proc(String, Nil))
  # The inspector's asset fields a Project dock asset can be dropped on:
  # the field, its asset kind and what a drop sets.
  @asset_drops = [] of Tuple(Entity, String, Proc(String, Nil))
  # The asset `#reveal_asset` last showed in the Project dock.
  getter revealed_asset : String?
  @hierarchy_menus = [] of Entity
  @filter : U::TextField
  @filtered = ""
  @collapsed = Set(String).new
  @collapsed_components = Set(Tuple(String, String)).new
  @hierarchy_dirty = true
  @inspector_dirty = true
  @palette_dirty = true
  # The editor log the console shows and the MCP server serves.
  getter log_buffer : E::LogBuffer
  @log : ::Log
  @console_sequence = 0_u64
  @console_dirty = true
  @errors_only = false
  getter? preview_with_profile = false
  @profiling_preview_active = false
  @seen_revision : UInt64?
  @seen_selection : String?
  @asset_selected : String?
  @show_import = false
  @build_timings : JSON::Any?
  @show_settings = false
  @status_bar : Entity = U::Widgets.panel
  @status_texts = [] of Tuple(String, String)
  @asset_filter : U::TextField
  @filtered_assets = ""
  @palette_filter : U::TextField
  @filtered_palette = ""
  @palette_category = "All"
  @active_placeable : E::Placeable?
  @place_random_yaw = false
  @place_scale_jitter = false
  @place_rng = Random.new(42)
  @placeables : Array(E::Placeable)
  @component_picker : String?
  @batch_component_picker = false
  @component_search : U::TextField
  @filtered_components = ""
  @component_clipboard : Tuple(String, D::Draft::Values)?
  @open_color_picker : String?
  @open_entity_picker : String?
  @open_asset_picker : String?
  @action_form : Tuple(String, String, String, String)?
  @new_schema : D::Schema?
  @recent_component : Tuple(String, String)?
  @sequence = 0
  @build : E::BuildJob?
  @dynamic_components : E::DynamicComponentWatcher?
  @dynamic_preview : E::DynamicPreviewBridge?
  property preview_world_setup : Proc(Garnet::World, D::Instance, Nil)?
  @dynamic_component_errors = [] of E::DynamicComponentClient::ErrorDiagnostic
  @seen_dynamic_revision : UInt64 = 0_u64
  @play_request : Tuple(String, String)?
  @player_started = false
  @profile : String?
  # Host-supplied revision covering external UI inputs (pointer/keyboard router,
  # active text editing, offscreen viewport texture reallocation). When set,
  # steady-state Preview frames whose UI state is unchanged skip full UI layout
  # and only extract the next 3D game frame.
  property ui_external_revision : Proc(UInt64)?
  @last_ui_layout_key : UInt64? = nil
  @last_presentation : WorkshopViewport::Presentation? = nil

  def initialize(source : String, @font : Garnet::Text::FontFamily, @output : String, @layout_path : String? = nil,
                 *, @extensions = E::Extensions.new, registry : D::Registry? = nil, @project_session : E::ProjectSession? = nil,
                 selected : String? = nil, @sample_asset : Tuple(String, String)? = nil,
                 @node_template : Proc(D::Draft, String, Nil)? = nil, @component_labels = {} of String => String,
                 placeables : Enumerable(E::Placeable) = [] of E::Placeable,
                 code_font : Garnet::Text::FontFamily? = nil,
                 workspace_root : String? = nil,
                 camera_id = "camera", hud_id = "hud",
                 plugins : E::PluginSet = E::PluginSet.discover, keymap_path : String? = nil,
                 log_buffer : E::LogBuffer = E::LogBuffer.new,
                 watch_dynamic_components : Bool = true)
    @log_buffer = log_buffer
    @log = ::Log.new("garnet.editor", @log_buffer, :info)
    @plugins = plugins
    @keymap = E::Keymap.new(@commands)
    # Scenes plugins contribute docks, inspectors, commands and placeables
    # before the docks are built.
    @plugins.plugins(E::ScenesPlugin).each(&.configure(@extensions))
    @registry = @project_session.try(&.registry) || registry || D::Registry.new.tap { |value| E::Transform.register(value) }
    @registry.lenient_dynamic = true
    @seen_dynamic_revision = @registry.dynamic_revision
    @document = @project_session.try(&.active.document) || D::Document.new(@registry, source)
    @placeables = Array(E::Placeable).new
    placeables.each { |item| @placeables << item }
    @extensions.placeables.each { |item| @placeables << item }
    if selected && @document.preview[selected]?
      @nodes.current = selected
      @nodes.ids = [selected]
    end
    @profile = @project_session.try(&.project.profiles.first?).try(&.id)
    @saved = @document.to_json
    @viewport = WorkshopViewport.new(@document, @nodes, @world,
      ->(error : Exception) { report(error) }, ->(id : String?) { select_node(id) },
      camera_id: camera_id, hud_id: hud_id)
    @viewport.shader_legend = ShaderInspection::Legend.new(@font)
    @viewport.on_place = ->(point : V) { command { stamp_active_placeable(point) } }
    @viewport.on_select_many = ->(ids : Array(String)) { select_nodes(ids); nil }
    @viewport.on_play_world = ->(world : Garnet::World, instance : D::Instance) do
      @preview_world_setup.try &.call(world, instance)
      @dynamic_preview.try &.attach_preview(world, instance)
      nil
    end
    @viewport.on_stop_world = -> do
      @dynamic_preview.try &.detach_preview
      nil
    end
    @viewport.on_world_exit = -> do
      stop
      nil
    end
    @viewport.hidden = -> { visibility.hidden_in(document) }
    @viewport.locked = -> { visibility.locked_in(document) }
    @viewport.view2d = Workspace.two_d_scene?(@document)
    @filter = U::TextField.new("", @font, 13_f32)
    @asset_filter = U::TextField.new("", @font, 13_f32)
    @palette_filter = U::TextField.new("", @font, 13_f32)
    @component_search = U::TextField.new("", @font, 13_f32)
    code_root = workspace_root || @project_session.try(&.project.root) || File.dirname(File.expand_path(@output))
    @code_root = code_root
    @file_navigator = Garnet::CodeEditor::FileNavigator.new(code_root, @font, collapsible: true)
    @code_pane = Garnet::CodeEditor::CodePane.new(code_font || @font, @font,
      workspace_root: code_root, sidebar: @file_navigator.entity)
    @code_pane.on_shard_added = ->(shard_name : String) { log("Added #{shard_name} to shard.yml") }
    # The code pane, with the debug panel under it while a debugger is attached,
    # and a collapsible tabbed right sidebar (Diagnostics tab for now).
    code_column = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, gap: 4_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32)))
    code_column << @code_pane.entity
    debug_view = debug_panel.entity
    debug_view << debug_view[U::Style].with_display(false)
    code_column << debug_view
    @code_side_panel = Garnet::CodeEditor::CodeSidePanel.new(@font)
    @code_diagnostics_panel = Garnet::CodeEditor::DiagnosticsPanel.new(@code_pane, @font,
      workspace_root: code_root,
      on_badge_change: ->(badge : String?) { @code_side_panel.set_tab_badge("diagnostics", badge) })
    @code_side_panel.add_tab("diagnostics", "Diagnostics", @code_diagnostics_panel.entity)
    @code_side_panel.on_close = -> { @code_pane.set_side_panel_open(false); nil }
    @code_side_panel.entity << U::Collapsed.new
    @code_pane.right_sidebar = @code_side_panel.entity
    @code_pane.sync_status_controls
    # CodePane polls even while hidden. Keep autocomplete rooted, but defer
    # the first project-wide Ameba pass until someone requests code tools.
    @code_pane.linter.workspace_root = nil
    @code_body = U::Widgets.split_pane(
      code_column, @code_side_panel.entity, nil,
      divider: 6_f32, minimum: 0.45_f32, maximum: 0.88_f32,
      collapsed_extent: 0_f32, priority: :first, extent: 320_f32,
      layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32))
    @code_workspace = U::Widgets.split_pane(
      @file_navigator.entity, @code_body, nil,
      divider: 6_f32, minimum: 0.12_f32, maximum: 0.45_f32,
      collapsed_extent: 0_f32, priority: :second, extent: 220_f32,
      layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32))
    @code_workspace << @code_workspace[U::Style].with_display(false)
    # Saved proportional docks still need room for the Hierarchy actions
    # and a Transform label with three numeric inputs in the Inspector.
    @hierarchy = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 172_f32, min_height: 0_f32,
      basis: 0_f32, padding: 8_f32, gap: 4_f32)))
    @inspector = list(min_width: 280_f32)
    @palette = list
    @palette_entries = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, gap: 6_f32, shrink: 0_f32)))
    @project = list
    @project_entries = U::Widgets.panel(U::Style.new(layout: L::Style.new(gap: 5_f32, shrink: 0_f32)))
    @console = list
    @runtime = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
      basis: 0_f32, padding: 8_f32, gap: 6_f32)))
    @diagnostics_panel = list
    @gpu_panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(gap: 2_f32, shrink: 0_f32)))
    @toolbar = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, shrink: 0_f32)))
    @toolbar << U::BoxStyle.new(fill: TOP_BAR_FILL, bottom: U::Border.new(1_f32, TOP_BAR_BORDER))
    @toolbar << U::Semantics.new(:toolbar, "Project commands")
    @scene_tools = toolbar("Scene tools")
    @game_tools = toolbar("Preview controls")
    scene_dock = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32), clip: true))
    @scene_tab_holder = U::Widgets.panel(U::Style.new(layout: L::Style.new(shrink: 0_f32)))
    scene_dock << @scene_tab_holder
    scene_dock << @scene_tools
    scene_dock << viewport.scene_panel
    game_dock = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32), clip: true))
    game_dock << @game_tools
    @game_start = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, padding: 16_f32, gap: 8_f32, align: :center, justify: :center)))
    game_dock << @game_start
    game_dock << viewport.game_panel
    panels = [
      dock(:hierarchy, "Hierarchy", @hierarchy),
      dock(:scene, "Scene", scene_dock),
      dock(:game, "Game", game_dock),
      dock(:inspector, "Inspector", @inspector),
      dock(:palette, "Palette", @palette),
      dock(:project, "Project", @project),
      dock(:console, "Console", @console),
      dock(:runtime, "Runtime", @runtime),
      dock(:diagnostics, "Diagnostics", @diagnostics_panel),
    ]
    @extensions.dock_panels.each do |extension|
      panel = list
      @plugin_views[extension.id] = panel
      panels << dock(extension.id, extension.title, panel)
    end
    @docks = U::DockLayout.new(panels, underlined_tabs: true,
      collapsible_panels: [:hierarchy, :inspector, :palette, :project, :console, :runtime, :diagnostics] + @plugin_views.keys,
      hide_collapsed_sidebars: true)
    @docks.restore(default_layout)
    stage = U::Widgets.panel(U::Style.new(background: THEME.color(:surface)))
    stage << @toolbar
    # All modes share the left side. Workspace overlays, toolbar and status
    # bar stay full width and outlive switches between modes.
    fill = L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32)
    @mode_content = U::Widgets.panel(U::Style.new(layout: fill))
    @mode_content << @docks.entity
    @mode_content << @code_workspace
    @workbench_sidebar = U::Widgets.panel(U::Style.new(layout: fill, clip: true))
    @workbench_sidebar << U::Collapsed.new
    stage << U::Widgets.split_pane(@mode_content, @workbench_sidebar, nil,
      priority: :first, extent: 384_f32, minimum: 0.42_f32, maximum: 0.86_f32,
      collapsed_extent: 0_f32, layout: fill)
    stage << @status_bar
    @code_pane.attach_overlay_root(stage)
    @file_navigator.attach_overlay_root(stage)
    @file_navigator.on_rename_path = ->(old_path : String, new_path : String) do
      @code_pane.update_renamed_path(old_path, new_path)
      log("Renamed #{File.basename(old_path)} to #{File.basename(new_path)}")
      nil
    end
    @file_navigator.on_delete_path = ->(deleted_path : String) do
      @code_pane.close_paths_under(deleted_path)
      log("Deleted #{File.basename(deleted_path)}")
      nil
    end
    @file_navigator.on_copy_path = ->(rel : String) do
      {% if flag?(:darwin) %}
        Process.run("pbcopy", input: IO::Memory.new(rel)) rescue nil
      {% end %}
      log("Copied path: #{rel}")
      nil
    end
    @file_navigator.on_error = ->(message : String) do
      log(message)
      nil
    end
    stage << U::Styles.new(U::StyleSheet.standard(THEME) + Workspace.stylesheet)
    @ui_world.adopt(stage)
    @view = U::Root.new(stage, THEME)
    @ui_world.add_plugin(U::Systems.new(@view))
    @game_start << label("Preview the open scene", size: 16_f32)
    start_row = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, gap: 8_f32, align: :center, shrink: 0_f32)))
    start_row << button("Start Preview", variant: :primary, test_id: "game-preview-start") { play }
    start_row << button("Preview with Profile", variant: :command, test_id: "game-preview-profile-start") { play_with_profile }
    @game_start << start_row
    @file_navigator.on_open_file = ->(path : String) do
      open_code_file(path)
      nil
    end
    @code_pane.on_active_change = ->(path : String?) do
      @file_navigator.active_path = path
      build_toolbar if @mode_id == "code"
      nil
    end
    @code_pane.on_save = ->(buf : Garnet::CodeEditor::CodeBuffer) do
      log("Saved #{buf.display_name}")
      nil
    end
    restore_layout
    wire_viewport_drops
    build_hierarchy_panel
    scene_tab_strip.try { |strip| @scene_tab_holder << strip.entity }
    build_toolbar
    if session = @project_session
      controls = inline
      controls << label("Search", muted: true, size: 12_f32)
      controls << field(@asset_filter, "Search assets", test_id: "asset-search")
      controls << button("Refresh", test_id: "asset-refresh") { session.refresh }
      controls << button("Import File", test_id: "asset-import-open") do
        select_node(nil)
        @show_import = true
        docks.select(:inspector)
      end
      @project << controls
    else
      @project << label("Reusable scenes", muted: true)
    end
    @project << @project_entries
    build_project
    build_palette
    rebuild_plugin_docks
    build_diagnostics
    log(@project_session.try { |session| "Opened #{session.project.name}" } || "Opened workshop scene")
    if watch_dynamic_components && (proj_session = @project_session)
      watcher = E::DynamicComponentWatcher.new(proj_session.project)
      watcher.start
      @dynamic_components = watcher
      preview_bridge = E::DynamicPreviewBridge.new(proj_session.project)
      preview_bridge.start
      @dynamic_preview = preview_bridge
    end
    start_modes(code_root, keymap_path)
    code_mode_opened if @mode_id == "code"
  end

  # The editor context modes and plugins receive.
  def mode_context : E::ModeContext
    @mode_context || raise "The editor modes have not started"
  end

  # Attaches every mode, mounts its view, registers commands and loads the keymap.
  private def start_modes(root : String, keymap_path : String?) : Nil
    settings = E::Settings.new(@project_session.try { |session| File.join(session.project.root, ".garnet", "settings.json") })
    context = E::Context.new(@commands, @plugins, @extensions, @font, project_root: root,
      log: ->(message : String) { log(message); nil },
      report: ->(error : Exception) { report(error); nil },
      switch: ->(id : String) { set_mode(id); nil }, settings: settings, jobs: job_runner)
    context.contributions.status(JOBS_STATUS) { jobs_status }
    context.workspace = self
    context.workbench = self
    @mode_context = context
    register_commands
    @mode_id = @plugins.modes.first?.try(&.id) || raise "This editor build has no modes" unless @plugins.mode?(@mode_id)
    @plugins.modes.each do |info|
      info.mode.attach(context)
      if saved = @pending_modes_layout.delete(info.id)
        info.mode.restore_layout_state(saved)
      end
      mode_view = info.mode.view
      unless mode_view.parent
        # A plugin mode's view fills the area below the top bar.
        host = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
          basis: L::Length.points(0_f32)), clip: true))
        host << mode_view
        @mode_content << host
        mode_view = host
      end
      mode_view << mode_view[U::Style].with_display(info.id == @mode_id)
      mode_view << Garnet::Name.new(Workspace.mode_element(info.id))
      @mode_views[info.id] = mode_view
    end
    @last_layout_signature = current_layout_signature
    @plugins.plugins(E::CommandPlugin).each(&.register(@commands, context))
    @plugins.plugins(E::WorkbenchPlugin).each(&.contribute(context))
    viewport.overlay = ->(overlay : E::OverlayContext) { draw_overlays(overlay); nil }
    viewport.gizmos = -> { contributions.try(&.gizmos) || [] of E::Gizmo }
    @extensions.commands.each do |id|
      command_id = "project.#{id.downcase.gsub(/[^a-z0-9_.-]/, '_').strip('.')}"
      next if @commands[command_id]?
      @commands.register(command_id, id, category: "Project") { @extensions.run(id, document) }
    end
    @plugins.skipped.each { |info| log("Skipped editor plugin #{info.id}: this editor has no #{info.mode} mode") }
    @keymap_path = keymap_path
    @keymap = E::Keymap.load(@commands, keymap_path)
    @keymap.unknown.each { |id| log("Keymap binds #{id}, which this editor doesn't have") }
    install_badges
    build_toolbar
  end

  # The active mode's id (`"scenes"`, `"code"` or a plugin mode's).
  def mode : String
    @mode_id
  end

  # The mode commands act in: the visible one, or a remote command's.
  private def active_mode : E::EditorMode
    @plugins.mode(@acting_mode || @mode_id).mode
  end

  # The mode the user sees.
  private def visible_mode : E::EditorMode
    @plugins.mode(@mode_id).mode
  end

  # Runs command *id* if it is available in the active mode.
  def run_command(id : String) : Bool
    ran = false
    command { ran = @commands.run(id, @mode_id) }
    ran
  end

  # Runs command *id* for an outside caller, such as an agent, in whatever
  # mode the user is in, without changing what they see. A command scoped
  # to a mode acts in that mode; any other acts in *mode* if given, so
  # `workspace.undo` with `"code"` undoes in the open file. A mode switch
  # the command asks for becomes a dot on that mode's tab, except for the
  # `workspace.mode.*` commands, which switch. The command's controls glow
  # when next seen. Raises if it is disabled; errors propagate.
  def run_remote_command(id : String, mode context : String? = nil) : Nil
    entry = @commands[id]
    raise ArgumentError.new("#{id} can't run right now") unless entry.enabled?
    acting = entry.mode || context || @mode_id
    raise ArgumentError.new("No editor mode #{acting}") unless @plugins.mode?(acting)
    previous = @acting_mode
    @acting_mode = acting
    begin
      entry.call
    ensure
      @acting_mode = previous
    end
  end

  # Runs the command bound to *chord* (see `Chord`) in the active mode.
  def dispatch_shortcut(chord : String) : Bool
    ran = false
    command { ran = @keymap.dispatch(chord, @mode_id) }
    ran
  end

  # App-wide toolbar shortcuts are available from an editor field or a
  # running Preview. Leave unmodified keys, modal dialogs and mode-specific
  # bindings to the usual input path. Ignore repeat events for toggles.
  def dispatch_toolbar_shortcut(chord : String, router : U::Router, *, repeat : Bool = false) : Bool
    return false if router.modal? || !chord.starts_with?("mod+")
    entry = @keymap.resolve(chord, @mode_id) || return false
    return false if entry.mode
    return false unless contributions.try(&.toolbar_items.any? { |item| item.mode.nil? && item.command == entry.id })
    repeat || run_command(entry.id)
  end

  def preview_keyboard?(router : U::Router) : Bool
    mode == "scenes" && docks.active?(:game) && !viewport.game.nil? && !viewport.paused? && !router.captures_keyboard?
  end

  def sync_preview_input(router : U::Router, *, focused : Bool) : Bool
    active = focused && preview_keyboard?(router)
    viewport.sync_game_input(active)
    active
  end

  # Opens the command palette with the commands available now.
  def open_command_palette : Nil
    if previous = @command_palette
      previous[U::Retained]?.try &.scope.close
      previous.kill!
    end
    actions = @commands.available(@mode_id).map do |entry|
      shortcut = @keymap.keys(entry.id).first?.try { |chord| "   #{E::Chord.display(chord)}" } || ""
      U::MenuAction.new(U::Label.new("#{entry.label}#{shortcut}", @font, 13_f32), -> { run_command(entry.id); nil }, enabled: entry.enabled?)
    end
    palette = U::Widgets.command_palette(view.entity, actions, @font, width: 480_f32, height: 360_f32)
    palette << U::Shown.new(true)
    @command_palette = palette
  end

  # Whether the command palette is open.
  def command_palette_open? : Bool
    @command_palette.try { |palette| !palette.dead? && palette[U::Shown].shown? } || false
  end

  # Rebuilds the top bar, after a mode changes what it shows there.
  def refresh_toolbar : Nil
    build_toolbar
  end

  private def register_commands : Nil
    register_code_commands
    c = @commands
    c.register("workspace.save", "Save", category: "File", keys: ["mod+s"]) { save }
    c.register("workspace.undo", "Undo", category: "Edit", keys: ["mod+z"]) { history(true) }
    c.register("workspace.redo", "Redo", category: "Edit", keys: ["mod+shift+z"]) { history(false) }
    c.register("preview.keep_runtime_values", "Keep Runtime Values of the Selection", category: "Preview") { keep_runtime_values }
    c.register("preview.with_profile", "Preview with Profile", category: "Preview") { play_with_profile }
    c.register("workspace.command_palette", "Show Command Palette", category: "View", keys: ["mod+shift+p", "mod+k"]) { open_command_palette }
    @plugins.modes.each do |info|
      c.register("workspace.mode.#{info.id}", "Switch to #{info.title}", category: "View") { set_mode(info.id, switch: true) }
    end
    if session = @project_session
      c.register("workspace.save_all", "Save All", category: "File", keys: ["mod+alt+s"]) do
        session.save_all
        @code_pane.save_all
        build_toolbar
      end
      c.register("project.play", "Play", category: "Project", keys: ["mod+p"]) { start_build(true) }
      c.register("project.build", "Build", category: "Project", keys: ["mod+b"]) { start_build(false) }
      c.register("project.stop_player", "Stop Player", category: "Project", enabled: -> { !@build.nil? }) { stop_build }
      c.register("editor.rebuild", "Rebuild Editor", category: "Project") { request_restart }
    end
    register_transaction_commands
    register_hierarchy_commands
    register_tab_commands
    register_job_commands
    scenes = "scenes"
    c.register("scene.duplicate", "Duplicate", category: "Scene", keys: ["mod+d"], mode: scenes) { duplicate_node }
    c.register("scene.delete", "Delete", category: "Scene", keys: ["delete", "backspace"], mode: scenes) { delete_node }
    c.register("scene.rename", "Rename", category: "Scene", keys: ["f2"], mode: scenes) { begin_rename }
    c.register("scene.toggle_active", "Toggle Active", category: "Scene", keys: ["shift+a"], mode: scenes) { toggle_active }
    c.register("scene.apply_to_source", "Apply Overrides to Source Scene", category: "Scene", mode: scenes,
      enabled: -> { !@project_session.nil? && (selection.try { |id| !document.override_origin(id).nil? || document.added?(id) } || false) }) { apply_to_source }
    c.register("scene.edit_in_context", "Edit Source Scene in Context", category: "Scene", mode: scenes,
      enabled: -> { !@project_session.nil? && !selection.try { |id| document.override_origin(id) }.nil? }) do
      selection.try { |id| document.override_origin(id).try { |origin| edit_in_context(origin[0]) } }
    end
    c.register("scene.exit_context", "Exit Context", category: "Scene", mode: scenes, enabled: -> { !@editing_context.nil? }) { exit_context }
    c.register("scene.create_prefab", "Make Reusable Scene from Selection", category: "Scene", mode: scenes,
      enabled: -> { !@project_session.nil? && !selected_ids.empty? }) do
      create_prefab(unused_asset_id((selection || "prefab").split('/').last))
    end
    c.register("scene.revert_overrides", "Revert Overrides", category: "Scene", mode: scenes,
      enabled: -> { selection.try { |id| !document.override_origin(id).nil? || document.added?(id) } || false }) { revert_overrides }
    c.register("scene.preview", "Preview Scene", category: "Scene", mode: scenes) { play }
    c.register("scene.stop_preview", "Stop Preview", category: "Scene", mode: scenes) { stop }
    c.register("scene.tool.select", "Select Tool", category: "Tools", keys: ["q"], mode: scenes) { set_tool(:select) }
    c.register("scene.tool.move", "Move Tool", category: "Tools", keys: ["w", "escape"], mode: scenes) { set_tool(:move) }
    c.register("scene.tool.rotate", "Rotate Tool", category: "Tools", keys: ["e"], mode: scenes) { set_tool(:rotate) }
    c.register("scene.tool.scale", "Scale Tool", category: "Tools", keys: ["r"], mode: scenes) { set_tool(:scale) }
    c.register("scene.tool.place", "Place Tool", category: "Tools", keys: ["p"], mode: scenes) { set_tool(:place) }
    c.register("scene.snap.toggle", "Toggle Snapping", category: "Tools", keys: ["s"], mode: scenes) { update_snap(&.enabled = !viewport.snap?) }
    c.register("scene.snap.surface", "Toggle Surface Snapping", category: "Tools", keys: ["shift+s"], mode: scenes) do
      update_snap { |snap| snap.surface = !snap.surface?; snap.enabled = true if snap.surface? }
    end
    c.register("scene.snap.vertex", "Toggle Vertex Snapping", category: "Tools", keys: ["v"], mode: scenes) do
      update_snap { |snap| snap.vertex = !snap.vertex?; snap.enabled = true if snap.vertex? }
    end
    c.register("scene.snap.finer", "Halve Snap Step", category: "Tools", keys: ["["], mode: scenes) { scale_snap_step(0.5_f32) }
    c.register("scene.snap.coarser", "Double Snap Step", category: "Tools", keys: ["]"], mode: scenes) { scale_snap_step(2_f32) }
    c.register("scene.space.toggle", "Toggle Local/World Space", category: "Tools", keys: ["x"], mode: scenes) do
      viewport.space = viewport.space.world? ? E::TransformSpace::Local : E::TransformSpace::World
      build_toolbar
    end
    c.register("scene.pivot.toggle", "Toggle Pivot/Center", category: "Tools", keys: ["z"], mode: scenes) do
      viewport.pivot = viewport.pivot.pivot? ? E::PivotMode::Center : E::PivotMode::Pivot
      build_toolbar
    end
    c.register("scene.frame_selection", "Frame Selection", category: "View", keys: ["f"], mode: scenes) { viewport.frame_selection }
    c.register("scene.frame_largest_shader", "Frame Largest Fragment Shader", category: "View", mode: scenes) { frame_largest_shader }
    c.register("scene.toggle_grid", "Toggle Grid", category: "View", keys: ["g"], mode: scenes) { viewport.show_grid = !viewport.show_grid? }
    c.register("scene.grid.finer", "Halve Grid Size", category: "View", mode: scenes) do
      update_snap { |snap| snap.grid_size = (snap.grid_size / 2).clamp(0.01_f32, 1000_f32) }
    end
    c.register("scene.grid.coarser", "Double Grid Size", category: "View", mode: scenes) do
      update_snap { |snap| snap.grid_size = (snap.grid_size * 2).clamp(0.01_f32, 1000_f32) }
    end
    c.register("scene.toggle_live", "Toggle Live Scene", category: "View", keys: ["l"], mode: scenes) { viewport.live_scene = !viewport.live_scene? }
    c.register("scene.pan_up", "Pan Up", category: "View", keys: ["up"], mode: scenes) { viewport.pan_camera(0_f32, 1_f32) }
    c.register("scene.pan_down", "Pan Down", category: "View", keys: ["down"], mode: scenes) { viewport.pan_camera(0_f32, -1_f32) }
    c.register("scene.pan_left", "Pan Left", category: "View", keys: ["left"], mode: scenes) { viewport.pan_camera(-1_f32, 0_f32) }
    c.register("scene.pan_right", "Pan Right", category: "View", keys: ["right"], mode: scenes) { viewport.pan_camera(1_f32, 0_f32) }
    G::DebugView3D.each do |view_mode|
      c.register("scene.view_mode.#{view_mode.to_s.underscore}", "View Mode: #{Workspace.view_mode_title(view_mode)}",
        category: "View", mode: scenes) { set_view_mode(view_mode) }
    end
  end

  def ui_world : Garnet::World
    @ui_world
  end

  def frame(width : Float32, height : Float32, pixel_scale = {1_f32, 1_f32}, delta = Time::Span.zero) : U::Frame
    view = prepare_frame(width, height, pixel_scale, delta)
    viewport.present(view)
    view.frame
  end

  private def measure_host_span(name : String, active : Bool, frame_origin : Time::Instant, &)
    return yield unless active
    started = Time.instant
    alloc_before = GC.stats.total_bytes.to_i64
    result = yield
    elapsed_ms = (Time.instant - started).total_milliseconds
    alloc_delta = (GC.stats.total_bytes.to_i64 - alloc_before).clamp(0_i64, Int64::MAX)
    if elapsed_ms > 0.0 || alloc_delta > 0
      @live_profiler.add_span(Profiler::SpanInput.new(
        name, "editor", (started - frame_origin).total_milliseconds, elapsed_ms, 1,
        Profiler::EDITOR_LANE, allocated_bytes: alloc_delta
      ))
    end
    result
  end

  # Runs lightweight background polls (jobs, MCP, file watchers, debounced
  # layout autosave, and scene sync) without triggering UI layout or rendering.
  def poll_idle : Nil
    poll_and_sync
    maybe_autosave_layout
  end

  # Mount one resizable, initially hidden workbench view alongside every
  # mode. Polls run on the editor thread, including when hidden or idle.
  # Optional toggle icons replace the standard dock glyphs in the top bar.
  def install_sidebar(panel : Entity, *, poll : Proc(Nil), close : Proc(Nil), toggle_icons : SidebarIcons? = nil) : Nil
    raise ArgumentError.new("A workbench sidebar is already installed") if @poll_sidebar
    @workbench_sidebar << panel
    @sidebar_icons = toggle_icons
    @poll_sidebar = poll
    @close_sidebar = close
  end

  def sidebar_open? : Bool
    @workbench_sidebar[U::Collapsed]?.nil?
  end

  def show_sidebar(open : Bool) : Nil
    return unless @poll_sidebar
    return if open == sidebar_open?
    open ? @workbench_sidebar.delete(U::Collapsed) : (@workbench_sidebar << U::Collapsed.new)
  end

  # A regular text field can idle between keystrokes. Opaque text editors
  # keep their normal frame loop until they stop accepting input.
  def idle_state_key(router : U::Router) : UInt64?
    router.idle_input_key.try { |input| {input, idle_state_key}.hash }
  end

  # Fingerprint of workspace state relevant to whether a new UI/scene frame
  # needs to be laid out and presented when no input events arrived.
  def idle_state_key : UInt64
    {
      @ui_world.revision,
      document.revision,
      selection_revision,
      @mode_id,
      viewport.running?,
      viewport.scene_time,
      viewport.tool,
      viewport.show_grid?,
      viewport.show_guides?,
      viewport.show_ui_bounds?,
      viewport.view2d?,
      viewport.planar?,
      viewport.preview_camera?,
      viewport.debug_view,
      viewport.camera_state_hash,
      docks.layout_signature,
      @hierarchy_dirty,
      @inspector_dirty,
      @palette_dirty,
      @console_dirty,
      @log_buffer.sequence,
      view.needs_frame?,
      jobs_pending?,
      @sandboxes.any?(&.running?),
      document.preview.root.world.try(&.structure_revision) || 0_u64,
    }.hash
  end

  private def poll_and_sync : Nil
    command { poll_jobs }
    command { poll_background_jobs }
    poll_player_profile_run
    sync_materials
    sync_animations
    apply_pending_material_slots
    poll_code_tools
    visible_mode.as?(E::MaterialsMode).try(&.poll_shader_tools) if @mode_context
    @poll_sidebar.try &.call
    poll_game_sources
    process_mcp
    sync_gpu_timings
    diagnostics.measure(:scene_sync) do
      viewport.sync
      sync_preview
      @mode_context.try { |context| viewport.sync_world_panels(context) }
    end
  end

  def prepare_frame(width : Float32, height : Float32, pixel_scale = {1_f32, 1_f32}, delta = Time::Span.zero) : WorkshopViewport::Presentation
    poll_capture
    frame_origin = Time.instant
    profiling_preview = @live_profiler.recording? && @profile_session.nil? && !viewport.game.nil? && !viewport.paused?
    @ui_world.schedule.profiling = profiling_preview
    measure_host_span("host.poll_and_sync", profiling_preview, frame_origin) do
      poll_and_sync
    end
    viewport.pixel_scale = pixel_scale
    viewport.advance(delta)
    advance_sandboxes(delta.total_seconds)
    measure_host_span("host.view.advance", profiling_preview, frame_origin) do
      view.advance(delta)
    end
    diagnostics.measure(:panel_update) do
      measure_host_span("host.refresh", profiling_preview, frame_origin) do
        refresh
        refresh_status_bar
        refresh_field_tooltip
        refresh_drag_label
      end
    end
    # States, bindings, attention and styles, once the panels are current.
    @ui_world.frame(delta.total_seconds.to_f32)
    horizontal, vertical = pixel_scale
    ext_rev = @ui_external_revision
    ui_key = ext_rev ? {
      @ui_world.revision, width, height, horizontal, vertical, mode,
      docks.active?(:game), docks.active?(:scene),
      viewport.game.try(&.object_id) || 0_u64, viewport.paused?,
      viewport.game_resolution, viewport.show_ui_bounds?, ext_rev.call,
    }.hash : nil
    presentation = diagnostics.measure(:layout_and_extract) do
      if ui_key && ui_key == @last_ui_layout_key && !view.needs_frame? &&
         (prev = @last_presentation) && mode == "scenes" &&
         docks.active?(:game) && !docks.active?(:scene) &&
         viewport.running? && !viewport.paused? &&
         measure_host_span("host.scene.extract_3d", profiling_preview, frame_origin) { viewport.extract_game_only }
        prev
      else
        built = measure_host_span("host.layout", profiling_preview, frame_origin) do
          viewport.prepare do
            laid_out = view.layout(width, height, pixel_scale: horizontal == vertical ? horizontal : 0_f32)
            remember_frame(laid_out)
            laid_out
          end
        end
        if ext_rev
          @last_ui_layout_key = {
            @ui_world.revision, width, height, horizontal, vertical, mode,
            docks.active?(:game), docks.active?(:scene),
            viewport.game.try(&.object_id) || 0_u64, viewport.paused?,
            viewport.game_resolution, viewport.show_ui_bounds?, ext_rev.call,
          }.hash
          @last_presentation = built
        else
          @last_ui_layout_key = nil
          @last_presentation = nil
        end
        built
      end
    end
    sample_live_profiler
    maybe_autosave_layout
    presentation
  end

  def select_node(id : String?) : Nil
    select_nodes(id ? [id] : [] of String)
  end

  # Selects entities in document order chosen by the caller. The last ID is
  # the active entity for single-target viewport tools.
  def select_nodes(ids : Enumerable(String)) : Nil
    selected = ids.uniq.select { |id| document.preview[id]? }
    if selected.size > 0
      parents = document.nodes.to_h { |node| {node.id, node.parent} }
      selected.each do |id|
        parent = parents[id]?
        while parent
          @hierarchy_dirty = true if @collapsed.delete(parent)
          parent = parents[parent]?
        end
      end
    end
    @asset_selected = nil
    @show_import = false
    @show_settings = false
    @action_form = nil
    @nodes.ids = selected
    @nodes.current = selected.last?
    @inspector_dirty = true
    selected.last?.try { |id| follow_view(id) }
  end

  # Shows the view that draws node *id*: the 2D view for a node with only a
  # 2D transform, the 3D view for one with only a 3D transform. A scene
  # mixing both keeps them in separate views, as Godot does, and selecting
  # a node (in the Hierarchy, say) switches to its view.
  private def follow_view(id : String) : Nil
    types = document.component_types(id)
    two_d = types.includes?(D::Standard2D::Transform2D.scene_binding.schema.id)
    three_d = types.includes?(E::Transform::TYPE)
    if two_d && !three_d && !viewport.view2d?
      set_view_2d
    elsif three_d && !two_d && viewport.view2d?
      set_projection(viewport.planar?)
    end
  end

  private def reveal(id : String?) : Nil
    if id
      parents = document.nodes.to_h { |node| {node.id, node.parent} }
      parent = parents[id]?
      while parent
        @hierarchy_dirty = true if @collapsed.delete(parent)
        parent = parents[parent]?
      end
    end
  end

  # Makes the mode with *id* active. Raises `ArgumentError` for an unknown mode.
  # Switches the editor to mode *id*. While a remote command runs, a switch
  # it asks for only puts a dot on the mode's tab, unless *switch* is set.
  def set_mode(id : String, *, switch = false) : Nil
    return if @mode_id == id
    target = @plugins.mode?(id) || raise ArgumentError.new("No editor mode #{id}")
    # What the command changed there shows as a dot on the mode's tab.
    return if @acting_mode && !switch
    viewport.cancel
    @file_navigator.close_context_menu
    visible_mode.deactivated
    @mode_views[@mode_id]?.try { |previous| previous << previous[U::Style].with_display(false) }
    @mode_id = id
    @mode_views[id]?.try { |current| current << current[U::Style].with_display(true) }
    target.mode.activated
    code_mode_opened if id == "code"
    build_toolbar
  end

  # Navigation is a user action. A URI can neither invoke a command nor
  # fall through to a different mode when a resource has been removed.
  def reveal_reference(target : String) : Bool
    return false if target.bytesize > 4096 || target.matches?(/%(?![0-9a-fA-F]{2})/)
    match = /\Agarnet:\/\/([a-z][a-z0-9_-]*)\/([^?#\s]+)(?:#([BL][0-9a-fL-]+))?\z/.match(target) || return false
    info = @plugins.mode?(match[1]) || return false
    parts = match[2].split('/').map { |part| URI.decode(part) }
    return false if parts.any? { |part| !part.valid_encoding? || part.blank? || part.matches?(/\p{Cc}/) }
    if anchor = match[3]?
      code = info.mode.as?(E::CodeMode) || return false
      return false unless code.reveal_source(parts, anchor)
    else
      return false unless info.mode.reveal_reference(parts)
    end
    set_mode(match[1])
    true
  rescue ArgumentError | IO::Error | D::Error | JSON::ParseException | Garnet::Profile::FormatError
    false
  end

  def collapse_files(collapsed : Bool) : Nil
    files = @file_navigator.entity
    collapsed ? (files << U::Collapsed.new) : files.delete(U::Collapsed)
  end

  # Opens *path* in the Code mode at *line* (see `Workbench#open_source`).
  def open_source(path : String, line : Int32? = nil) : Bool
    full = File.expand_path(path, @project_session.try(&.project.root) || Dir.current)
    return false unless File.file?(full)
    return open_code_file(full) unless line
    return false unless @code_pane.reveal_line(full, line)
    set_mode("code")
    log("Opened #{File.basename(full)}:#{line}")
    true
  end

  # Opens profiling session *path* in the Profiler mode (see
  # `Workbench#show_profile_session`).
  def show_profile_session(path : String) : Bool
    open_profile_session(path)
    set_mode("profiler") if @plugins.mode?("profiler")
    true
  rescue error : Garnet::Profile::FormatError | IO::Error
    log("Cannot open profile session #{path}: #{error.message}")
    false
  end

  def open_code_file(path : String) : Bool
    opened = @code_pane.open_file(path)
    return false unless opened
    @file_navigator.active_path = opened.path
    set_mode("code")
    log("Opened #{opened.display_name}")
    true
  end

  def save : Nil
    return if @mode_context && active_mode.save
    if session = @project_session
      session.active.save
      @saved = document.to_json
      log("Saved #{session.active_id}")
      build_toolbar
      return
    end
    path = @output
    E.write_atomic(File.expand_path(path)) { |file| file.puts(JSON.parse(document.to_json).to_pretty_json) }
    @saved = document.to_json
    log("Saved #{File.basename(path)}")
  end

  def close : Nil
    poll_capture(cancel: true)
    visible_mode.checkpoint if @mode_context
    visible_mode.as?(E::MaterialsMode).try(&.stop_shader_tools) if @mode_context
    @poll_sidebar = nil
    @close_sidebar.try { |shutdown| @close_sidebar = nil; command { shutdown.call } }
    @dynamic_components.try &.request_stop
    @dynamic_preview.try &.request_stop
    stop_mcp
    cancel_player_profile
    @mode_context.try(&.releases?).try(&.close)
    @job_runner.try &.close
    {% if Garnet.has_constant?(:Audio) %}
      # All extract and export workers are done, even for a hidden Sound tab.
      @plugins.mode?("sound").try(&.mode.as?(E::SoundMode)).try(&.close_takes)
    {% end %}
    close_sandboxes
    detach_debugger
    stop_language_server
    @dynamic_components.try &.close
    @dynamic_components = nil
    @dynamic_preview.try &.close
    @dynamic_preview = nil
    clear_live_frame_snapshots
    @build.try &.close
    @project_session.try &.close
    save_layout
  ensure
    viewport.close
    view.close
  end

  def set_tool(tool : E::TransformTool) : Nil
    viewport.cancel
    viewport.tool = tool
    build_toolbar
  end

  def history(undo : Bool) : Nil
    return if transaction_history(undo)
    if @mode_context && active_mode.history(undo)
      build_toolbar
      return
    end
    viewport.cancel
    changed = undo ? document.undo : document.redo
    log(undo ? "Undid scene edit" : "Redid scene edit") if changed
  end

  def select_preview_action(with_profile : Bool) : Nil
    return if @preview_with_profile == with_profile
    @preview_with_profile = with_profile
    build_toolbar
  end

  def play_with_profile : Nil
    @preview_with_profile = true
    @profiling_preview_active = true
    close_profile_session
    @last_saved_preview_profile_path = nil
    @live_profiler.clear
    begin_live_frame_snapshots
    @live_profiler.record
    play
    log("Started profiled play session")
  end

  def play : Nil
    set_mode("scenes")
    viewport.cancel
    viewport.play(@registry)
    reset_preview_sync
    docks.select(:game)
    log("Started play session")
    build_toolbar
  end

  def stop : Nil
    profiled = @profiling_preview_active
    @profiling_preview_active = false
    viewport.stop
    reset_preview_sync
    if profiled
      @live_profiler.pause
      @frame_profiler.try(&.enabled = false)
      @gpu_timings.try(&.enabled = false)
      if !@live_profiler.empty?
        save_live_profile_session rescue nil
      else
        clear_live_frame_snapshots
      end
      log("Stopped profiled play session (#{@live_profiler.size} frames)")
      set_mode("profiler", switch: true)
    else
      docks.select(:scene)
      log("Stopped play session")
    end
    build_toolbar
  end

  # Pixel-space bounds `{x, y, width, height}` of the Game Preview panel for
  # 2D preview thumbnail capture fallback (when no offscreen 3D game texture exists).
  def game_panel_pixel_rect(pixel_scale : Tuple(Float32, Float32)) : Tuple(Int32, Int32, Int32, Int32)?
    bounds = viewport.game_panel[U::Bounds]?.try(&.rect) || return
    return if bounds.width <= 1_f32 || bounds.height <= 1_f32
    sx, sy = pixel_scale
    {
      (bounds.x * sx).round.to_i32,
      (bounds.y * sy).round.to_i32,
      (bounds.width * sx).round.to_i32,
      (bounds.height * sy).round.to_i32,
    }
  end

  # Returns the running build or player job, if any.
  def build_job : E::BuildJob?
    @build
  end

  def jobs_pending? : Bool
    !!@ui_capture || !@build.nil? || (@project_session.try(&.refreshing?) || false) || code_tools_active? || job_runner.active?
  end

  # Returns a snapshot of the current console for headless or native test drivers.
  def console_messages : Array(String)
    @log_buffer.entries.map(&.message)
  end

  # Opens and activates another scene registered in the current project session.
  def open_scene(id : String) : Nil
    session = @project_session.not_nil!
    load_scene(session.activate(id))
    docks.select(:scene)
  end

  private def load_scene(scene : E::SceneFile) : Nil
    session = @project_session.not_nil!
    selected = selection
    @seen_revision = nil
    @document, @registry, @saved = scene.document, session.registry, scene.document.to_json
    @collapsed.clear
    @collapsed_components.clear
    close_component_picker
    viewport.open(document)
    refresh_scene_assets
    if view = @scene_views[view_key]?
      viewport.view2d, viewport.planar = view
    else
      viewport.view2d = Workspace.two_d_scene?(document)
    end
    select_node(selected && document.preview[selected]? ? selected : nil)
    @hierarchy_dirty = true
    build_hierarchy_actions
    build_toolbar
    build_project
    rebuild_plugin_docks
  end

  # Builds the selected profile. With *play*, starts the player on the open
  # scene, unsaved edits included. Playing again while a player runs rebuilds
  # it and restores the running player's state into the new one.
  private def start_build(play : Bool) : Nil
    session = @project_session.not_nil!
    if @build
      return unless play && @player_started
      stop_build
    end
    profile = session.project.profile(@profile.not_nil!)
    session.save_all unless play
    session.project.validate_material_bakes(session.database, session.registry)
    @build = E::BuildJob.new(session.project, profile)
    @play_request = {session.active_id, document.to_json} if play
    @player_started = false
    log("Building #{profile.label}")
    build_toolbar
  end

  private def stop_build : Nil
    @build.try &.close
    @build = nil
    @play_request = nil
    @player_started = false
    build_toolbar
  end

  private def poll_jobs : Nil
    if (session = @project_session) && session.poll
      @profile = session.project.profiles.first?.try(&.id) unless session.project.profiles.any? { |profile| profile.id == @profile }
      load_scene(session.active)
      log("Refreshed project assets")
      finish_prefab
    end
    return unless job = @build
    if @player_started
      if status = job.player_status
        finish_build(job, status.success?, "Player exited")
      end
    elsif !(status = job.poll).nil?
      if status && (request = @play_request)
        job.launch(*request)
        @play_request = nil
        @player_started = true
        log("Started #{File.basename(job.output)} in its own window")
        player_started
        build_toolbar
      else
        finish_build(job, status, "Built #{job.output}")
      end
    end
  rescue error : IO::Error | Garnet::Error | JSON::ParseException | ArgumentError | KeyError | TypeCastError
    stop_build if @build
    build_toolbar
    raise error
  end

  private def finish_build(job : E::BuildJob, success : Bool, message : String) : Nil
    job.log.lines.each { |line| log(line) unless line.empty? }
    if success
      log(message)
      load_build_timings(job.profile)
    else
      report(IO::Error.new("The project job failed. Review the compiler or player output above."), nil)
      docks.select(:console)
    end
    stop_build
  end

  def report(error : Exception, entity = selection) : Nil
    @log.error(exception: error, &.emit(error.message || "Edit failed", entity: entity || ""))
    @console_dirty = true
  end

  def command(&) : Nil
    yield
  rescue error : Garnet::Error | ArgumentError | KeyError | IO::Error | JSON::ParseException | TypeCastError
    report(error)
  end

  private def dock(id : Symbol, title : String, content : Entity) : U::DockPanel
    U::DockPanel.new(id, U::Label.new(title, @font, 14_f32), content)
  end

  private def default_layout : U::DockState
    tree = U::DockStackState.new([:hierarchy], :hierarchy)
    inspector = U::DockStackState.new([:inspector], :inspector)
    views = U::DockStackState.new([:scene, :game], :scene)
    default_bottom = @placeables.empty? ? :project : :palette
    bottom = U::DockStackState.new([:palette, :project, :console, :runtime, :diagnostics] + @plugin_views.keys, default_bottom)
    middle = U::DockSplitState.new(views, bottom, vertical: true, priority: :first, extent: 220_f32)
    U::DockSplitState.new(tree, U::DockSplitState.new(middle, inspector, priority: :first), priority: :second)
  end

  # Reads the compile timings the last build of *profile* wrote (`garnet build --timings`).
  private def load_build_timings(profile : E::BuildProfile) : Nil
    session = @project_session || return
    path = session.project.local_path(".garnet/build/#{profile.target}-#{profile.release ? "release" : "debug"}/timings.json")
    @build_timings = JSON.parse(File.read(path)) if File.exists?(path)
    build_diagnostics
  rescue JSON::ParseException
    @build_timings = nil
  end

  private def build_diagnostics : Nil
    @diagnostics_panel.children.to_a.each &.kill!
    actions = inline
    actions << button("Sample") { build_diagnostics }
    actions << button("Export Trace") do
      path = @project_session.try { |session| session.project.local_path(".garnet/editor-trace.json") } ||
             File.join(Dir.tempdir, "garnet-editor-trace.json")
      E.write_atomic(path) { |file| diagnostics.write_trace(file) }
      log("Exported #{path}")
    end
    @diagnostics_panel << actions
    @gpu_panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(gap: 2_f32, shrink: 0_f32)))
    @diagnostics_panel << @gpu_panel
    build_gpu_timings
    if timings = @build_timings
      @diagnostics_panel << label("Last build: #{timings["seconds"]?.try(&.as_f?).try(&.round(1))} s, " \
                                  "compiler #{timings["compiler_seconds"]?.try(&.as_f?).try(&.round(1))} s, " \
                                  "#{timings["peak_memory_mb"]?.try(&.as_f?).try(&.round)} MB peak", size: 12_f32)
      timings["phases"]?.try(&.as_a?).try &.each do |phase|
        seconds = phase["seconds"]?.try(&.as_f?) || 0.0
        next if seconds < 0.01
        @diagnostics_panel << label("  #{phase["name"]?.try(&.as_s?)}  #{seconds.round(2)} s", muted: true, size: 11_f32)
      end
    end
    diagnostics.samples.group_by(&.name).each do |name, samples|
      times = samples.map(&.duration.total_milliseconds).sort
      p95 = times[(times.size * 0.95).ceil.to_i - 1]
      @diagnostics_panel << label("#{name.to_s.gsub('_', ' ')}  #{p95.round(2)} ms p95 · #{times.size} samples")
    end
  end

  # The renderer's per-pass GPU timings, or `nil` when its backend cannot
  # measure them. The host sets it from the renderer it creates; the
  # workspace measures for the Diagnostics dock or an active capture.
  getter gpu_timings : G::GPUTimings?

  # Sets `#gpu_timings` and shows them in Diagnostics.
  def gpu_timings=(timings : G::GPUTimings?) : G::GPUTimings?
    @gpu_timings.try(&.enabled = false) unless @gpu_timings.same?(timings)
    @gpu_timings = timings
    build_gpu_timings
    timings
  end

  private GPU_REFRESH = 1.second

  # Turns GPU pass timing on while Diagnostics shows and refreshes its rows
  # about once a second when new frames have resolved.
  private def sync_gpu_timings : Nil
    timings = @gpu_timings || return
    showing = docks.active?(:diagnostics)
    measuring = @mode_context && visible_mode.as?(E::MaterialsMode).try(&.gpu_capture)
    timings.enabled = showing || recording_live_profile? || !measuring.nil?
    return unless showing && timings.frames != @gpu_frames_shown
    now = Time.instant
    return if (shown = @gpu_shown_at) && now - shown < GPU_REFRESH
    build_gpu_timings
  end

  private def build_gpu_timings : Nil
    @gpu_panel.children.to_a.each &.kill!
    @gpu_shown_at = Time.instant
    unless timings = @gpu_timings
      @gpu_panel << label("GPU pass timings: unavailable on this backend", muted: true, size: 12_f32)
      return
    end
    @gpu_frames_shown = timings.frames
    passes = timings.latest
    if passes.empty?
      @gpu_panel << label("GPU pass timings: waiting for a measured frame", muted: true, size: 12_f32)
      return
    end
    @gpu_panel << label("GPU passes  #{timings.total_milliseconds.round(2)} ms total", size: 12_f32)
    passes.each do |pass|
      @gpu_panel << label("  #{pass.name}  #{pass.milliseconds.round(3)} ms", muted: true, size: 11_f32)
    end
  end

  private def rebuild_plugin_docks : Nil
    @extensions.dock_panels.each do |extension|
      panel = @plugin_views[extension.id]
      content = extension.build.call(document)
      panel.children.to_a.each &.kill!
      panel << content
    end
  end

  private def list(*, min_width = 0_f32) : Entity
    U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: min_width, min_height: 0_f32, basis: 0_f32, padding: 8_f32, gap: 4_f32))
  end

  private def bar : Entity
    U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, padding: 7_f32, gap: 5_f32, shrink: 0_f32, wrap: true)))
  end

  private def inline : Entity
    U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, padding: 2_f32, gap: 4_f32, shrink: 0_f32)))
  end

  private def label(text : String, *, muted = false, size = 13_f32) : Entity
    color = THEME.color(muted ? :muted : :foreground)
    U::Widgets.label(U::Label.new(text, @font, size, color),
      U::Style.new(layout: L::Style.new(padding: 3_f32, shrink: 0_f32), clip: true))
  end

  # A wrapping paragraph label that fills the available width without inflating
  # an auto-sized sidebar's Yoga minimum content width.
  private def wrapping_label(text : String, *, muted = false, size = 13_f32) : Entity
    row = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, shrink: 0_f32)))
    node = label(text, muted: muted, size: size)
    node << node[U::Style].with_layout(L::Style.new(grow: 1_f32, basis: L::Length.points(0_f32), min_width: 0_f32, padding: 3_f32))
    row << node
    row
  end

  # A flex-wrap row nested inside a shrink-0 container with `basis: 0` so Yoga
  # wraps items across multiple lines instead of inflating an auto-sized
  # sidebar's minimum width to the single-line sum of all items.
  private def wrapping_row(*, padding : Float32 = 2_f32, gap : Float32 = 4_f32) : Tuple(Entity, Entity)
    holder = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, shrink: 0_f32)))
    inner = U::Widgets.panel(U::Style.new(layout: L::Style.new(
      direction: :row, wrap: true, padding: padding, gap: gap,
      grow: 1_f32, basis: L::Length.points(0_f32), min_width: 0_f32, shrink: 0_f32)))
    holder << inner
    {holder, inner}
  end

  private def button(text : String, *, marked = false, variant = :command, enabled = true, test_id : String? = nil,
                     element : String? = nil, &block : ->) : Entity
    entity = U::Widgets.button(U::Label.new(text, @font, 13_f32, THEME.color(:foreground)),
      U::Style.new(layout: L::Style.new(height: L::Length.points(27_f32), padding: 4_f32, shrink: 0_f32),
        clip: true, enabled: enabled, rounded_clip: false))
    entity << U::Semantics.new(:button, text, test_id: test_id)
    if element
      entity << Garnet::Name.new(element)
      entity << U::Fingerprint.of(marked) # glows when switched on or off
    end
    entity << U::CursorHint.new(:hand)
    # The stylesheet gives it its look (see `Workspace.stylesheet`).
    entity << E::Button.new
    case variant
    when :primary then entity << E::Primary.new
    when :quiet   then entity << E::Quiet.new
    when :danger  then entity << E::Danger.new
    end
    entity << U::Current.new if marked
    state = entity[U::Interactive].state
    state.on(:click) do |event|
      event.defer do
        view.attention.acknowledge(element) if element
        command { block.call }
      end
    end
    entity
  end

  private def field(input : U::TextField, name : String, *, grow = 1_f32, test_id : String? = nil) : Entity
    entity = U::Widgets.text_field(input, U::Style.new(
      layout: L::Style.new(height: L::Length.points(27_f32), min_height: L::Length.points(27_f32),
        min_width: grow > 0_f32 ? L::Length.points(44_f32) : nil,
        padding: 4_f32, grow: grow, shrink: grow == 0_f32 ? 0_f32 : 1_f32),
      background: THEME.color(:background), rounded_clip: false))
    entity << U::Semantics.new(:text_field, name, test_id: test_id)
    interaction = entity[U::Interactive].state
    entity << U::Bind.apply(-> { interaction.focused? }, -> { interaction.revision }) do |node, focused|
      node << U::BoxStyle.new(fill: :background, radius: 4_f32,
        border: U::Border.new(1_f32, focused ? :primary : :border))
    end
    entity
  end

  private def toolbar(name : String) : Entity
    row = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center, padding: 6_f32, gap: 8_f32, shrink: 0_f32, wrap: true)))
    row << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))
    row << U::Semantics.new(:toolbar, name)
    row
  end

  private def tool_group : Entity
    group = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center, padding: 2_f32, gap: 2_f32, shrink: 0_f32)))
    group << U::BoxStyle.new(fill: :background, radius: 5_f32, border: U::Border.new(1_f32, :border))
    group
  end

  private def spacer : Entity
    U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: L::Length.points(0_f32))))
  end

  private def button_icon(control : Entity, caption : String, icon : Garnet::Vector::Path, *, trailing = false) : Nil
    control.delete(U::Caption)
    control << control[U::Style].with_layout(L::Style.new(direction: :row, align: :center,
      height: L::Length.points(26_f32), padding: 5_f32, gap: 4_f32, shrink: 0_f32))
    symbol = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(8_f32),
      height: L::Length.points(5_f32), shrink: 0_f32)))
    symbol << U::Icon.new(icon, :muted)
    text = label(caption, size: 12_f32)
    if trailing
      control << text
      control << symbol
    else
      control << symbol
      control << text
    end
  end

  private def refresh : Nil
    poll_dynamic_components
    if @seen_dynamic_revision != @registry.dynamic_revision
      @seen_dynamic_revision = @registry.dynamic_revision
      document.refresh_dynamic_schemas if document.dynamic_schemas_stale?
      if (ns = @new_schema) && (!@registry.schemas.any?(&.id.==(ns.id)) || @registry.removed_dynamic?(ns.id))
        @new_schema = nil
      end
      @inspector_dirty = true
    end
    if @seen_revision != document.revision
      @seen_revision = document.revision
      @hierarchy_dirty = @inspector_dirty = true
      valid = @nodes.ids.select { |id| document.preview[id]? }
      if valid != @nodes.ids
        select_nodes(valid)
      end
      @project_session.try &.active.checkpoint
      visibility.prune(document) unless visibility.empty?
      build_toolbar
    end
    if @seen_selection != selection
      @seen_selection = selection
      close_component_picker unless @component_picker == selection
      @inspector_dirty = true
      reveal(selection)
    end
    if @filtered != @filter.buffer.text
      @filtered = @filter.buffer.text
      @hierarchy_dirty = true
    end
    sync_context
    if @filtered_assets != @asset_filter.buffer.text
      @filtered_assets = @asset_filter.buffer.text
      build_project
    else
      sync_thumbnails
    end
    if @filtered_palette != @palette_filter.buffer.text
      @filtered_palette = @palette_filter.buffer.text
      @palette_dirty = true
    end
    if @filtered_components != @component_search.buffer.text
      @filtered_components = @component_search.buffer.text
      @inspector_dirty = true if @component_picker || @batch_component_picker
    end
    @file_navigator.sync_filter
    @code_pane.sync_status
    visible_mode.refresh if @mode_context
    if @hierarchy_dirty
      @hierarchy_dirty = false
      @tree_state &+= 1
    end
    build_inspector if @inspector_dirty
    build_palette if @palette_dirty
    # Entries from other sources (plugins, the engine) arrive through the buffer.
    @console_dirty = true if @log_buffer.sequence != @console_sequence
    build_console if @console_dirty
    refresh_runtime_panel if docks.active?(:runtime)
  end

  @undo_button : Entity?
  @redo_button : Entity?

  # Retiming a key only changes history availability. Keep menus and
  # the other mode controls mounted during direct manipulation.
  def refresh_history_buttons : Nil
    state = visible_mode.history_state || return
    @undo_button.try { |node| node << node[U::Style].with_enabled(state[0]) }
    @redo_button.try { |node| node << node[U::Style].with_enabled(state[1]) }
  end

  private def build_toolbar : Nil
    @toolbar.children.to_a.each &.kill!
    @toolbar_menus.each &.kill!
    @toolbar_menus.clear
    # Actions may wrap on a narrow window. Keep the panel toggle in its
    # own column so it stays on the first row against the window edge.
    top = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center,
      padding: 6_f32, gap: 8_f32, grow: 1_f32, basis: 0_f32, min_width: 0_f32, wrap: true)))
    top << label(@project_session.try(&.project.name) || "Garnet Workshop", size: 16_f32)
    top << button("Save", test_id: "save", element: Workspace.command_element("workspace.save")) { save }
    can_undo, can_redo = (@mode_context && visible_mode.history_state) || {document.can_undo?, document.can_redo?}
    history_tools = tool_group
    history_tools << (@undo_button = button("Undo", variant: :quiet, enabled: can_undo, test_id: "undo", element: Workspace.command_element("workspace.undo")) { history(true) })
    history_tools << (@redo_button = button("Redo", variant: :quiet, enabled: can_redo, test_id: "redo", element: Workspace.command_element("workspace.redo")) { history(false) })
    top << history_tools
    top << spacer

    # The mode switcher, centered: one button per mode in this editor build.
    mode_switch = tool_group
    @plugins.modes.each do |info|
      tab = button(info.title, variant: :quiet, marked: info.id == @mode_id, test_id: "mode:#{info.id}",
        element: Workspace.mode_tab_element(info.id)) { set_mode(info.id) }
      mode_id = info.id
      tab << U::Badge.new(Workspace.mode_element(mode_id)) { mode_fingerprint(mode_id) }
      wire_mode_tab_drop(tab, mode_id)
      mode_switch << tab
    end
    top << mode_switch

    top << spacer
    contributions.try &.toolbar_items.each do |item|
      next if item.sidebar
      next unless item.mode.nil? || item.mode == @mode_id
      top << button(item.label, test_id: "toolbar:#{item.command}", element: Workspace.command_element(item.command)) { run_command(item.command) }
    end
    actions = [] of U::MenuAction
    if game_code_changed?
      top << button("Rebuild Editor", variant: :primary, test_id: "rebuild-editor",
        element: Workspace.command_element("editor.rebuild")) { request_restart }
    end
    if session = @project_session
      if @build
        status = @player_started ? "Player running" : "Building"
        top << label(status, muted: true, size: 12_f32)
        if @player_started
          top << button("Restart Player", test_id: "project-restart") { start_build(true) }
        end
        top << button(@player_started ? "Stop Player" : "Cancel Build") { stop_build }
      elsif profile = @profile
        top << toolbar_menu(session.project.profile(profile).label, "Build profile", "build-profile", session.project.profiles.map do |candidate|
          menu_action(candidate.label) do
            @profile = candidate.id
            build_toolbar
          end
        end)
        top << button("Build", test_id: "build", element: Workspace.command_element("project.build")) { start_build(false) }
        unless session.project.profile(profile).packaged?
          top << button("Play", variant: :primary, test_id: "project-play", element: Workspace.command_element("project.play")) { start_build(true) }
        end
      end
      actions << menu_action("Save All") { session.save_all; @code_pane.save_all; build_toolbar }
      if session.scene_ids.size > 1
        actions << menu_action("Close Active Scene") { session.close_scene(session.active_id); load_scene(session.active) }
      end
      if session.active.recovery? && !session.active.dirty?
        actions << menu_action("Restore Draft") { session.active.restore }
      end
    end
    if contributed = contributions
      contributed.menu_items.each do |item|
        next unless item.menu == :workspace && (entry = @commands[item.command]?)
        actions << menu_action(item.label || entry.title) { run_command(item.command) }
      end
      actions << menu_action("Settings") { show_settings } unless contributed.settings_pages.empty?
    end
    top << toolbar_menu("More", "Workspace actions", "workspace-actions", actions) unless actions.empty?
    @toolbar << top
    if toggle = contributions.try(&.toolbar_items.find(&.sidebar))
      @toolbar << sidebar_toolbar_toggle(toggle)
    end
    build_scene_tools
    build_game_tools
  end

  private def sidebar_toolbar_toggle(item : E::ToolbarItem) : Entity
    id = "toolbar:#{item.command}"
    control = U::Widgets.sidebar_toggle(:right, item.label, collapsed: !sidebar_open?, test_id: id)
    element = Workspace.command_element(item.command)
    control << Garnet::Name.new(element)
    control << U::Bind.apply(-> { sidebar_open? }) do |node, open|
      U::Widgets.update_sidebar_toggle(node, :right, item.label, collapsed: !open, test_id: id)
      if icons = @sidebar_icons
        node << (open ? icons[:open] : icons[:closed])
      end
    end
    control[U::Interactive].state.on(:click) do |event|
      event.defer do
        view.attention.acknowledge(element)
        run_command(item.command)
        nil
      end
    end
    shortcut = @keymap.keys(item.command).first?.try { |chord| "   #{E::Chord.display(chord, symbols: false)}" } || ""
    hint = U::Label.new("#{item.label}#{shortcut}", @font, 13_f32)
    size = hint.measure(L::Constraints.new(nil, nil, false, false))
    tooltip = U::Widgets.tooltip(view.entity, control, hint, width: size.width.ceil + 18_f32, height: size.height.ceil + 10_f32)
    style = tooltip[U::Style]
    tooltip << style.with_layout(style.layout.with_spacing(padding_left: 9_f32, padding_top: 5_f32))
    @toolbar_menus << tooltip
    edge = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding_top: 8_f32, padding_right: 6_f32, shrink: 0_f32)))
    edge << control
    edge
  end

  private def menu_action(title : String, &action : ->) : U::MenuAction
    U::MenuAction.new(U::Label.new(title, @font, 13_f32), -> { command { action.call }; nil })
  end

  # Modes creating transient toolbars should supply their own menu list and
  # dispose those popups when replacing the anchors.
  def toolbar_menu(caption : String, name : String, id : String, actions : Array(U::MenuAction), *, menus = @toolbar_menus) : Entity
    anchor = button(caption) { }
    button_icon(anchor, caption, DISCLOSURE_DOWN, trailing: true)
    anchor << U::Semantics.new(:combo_box, name, test_id: id)
    menus << U::Widgets.dropdown_menu(view.entity, anchor, actions, width: 174_f32)
    anchor
  end

  private def build_scene_tools : Nil
    @scene_tools.children.to_a.each &.kill!
    if context = @editing_context
      @scene_tools << label("In #{context[0]}", muted: true, size: 12_f32)
      @scene_tools << button("Exit Context", variant: :quiet, test_id: "exit-context") { exit_context }
    end
    if session = @project_session
      scene_name = document.nodes.first.name || session.active_id
      if session.scene_ids.size == 1
        @scene_tools << label("#{scene_name}#{session.active.dirty? ? " •" : ""}", size: 12_f32)
      else
        actions = session.scene_ids.map do |id|
          menu_action("#{id}#{session[id].dirty? ? " •" : ""}") { open_scene(id) }
        end
        @scene_tools << toolbar_menu(scene_name, "Open scenes", "open-scenes", actions)
      end
    end
    transform = tool_group
    {E::TransformTool::Select, E::TransformTool::Move, E::TransformTool::Rotate, E::TransformTool::Scale}.each do |tool|
      transform << button(tool.to_s, marked: viewport.tool == tool, variant: :quiet, test_id: "tool:#{tool.to_s.downcase}",
        element: Workspace.command_element("scene.tool.#{tool.to_s.downcase}")) { set_tool(tool) }
    end
    if !all_placeables.empty?
      transform << button("Place", marked: viewport.tool.place?, variant: :quiet, test_id: "tool:place",
        element: Workspace.command_element("scene.tool.place")) do
        @active_placeable ||= all_placeables.first?
        set_tool(:place)
      end
    end
    separator = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(1_f32),
      height: L::Length.points(16_f32), shrink: 0_f32), background: THEME.color(:border)))
    transform << separator
    transform << button("Snap", marked: viewport.snap?, variant: :quiet, test_id: "snap",
      element: Workspace.command_element("scene.snap.toggle")) { update_snap(&.enabled = !viewport.snap?) }
    transform << toolbar_menu(snap_caption, "Snap settings", "snap-settings", snap_actions)
    transform << button(viewport.space.local? ? "Local" : "World", variant: :quiet, test_id: "transform-space",
      element: Workspace.command_element("scene.space.toggle")) { @commands["scene.space.toggle"].call }
    transform << button(viewport.pivot.center? ? "Center" : "Pivot", variant: :quiet, test_id: "transform-pivot",
      element: Workspace.command_element("scene.pivot.toggle")) { @commands["scene.pivot.toggle"].call }
    @scene_tools << transform
    if viewport.tool.place? && (active = @active_placeable)
      brush = tool_group
      brush << label("Brush: #{active.name}", size: 12_f32)
      brush << button("Rand Yaw", marked: @place_random_yaw, variant: :quiet) do
        @place_random_yaw = !@place_random_yaw
        build_toolbar
      end
      brush << button("Scale ±", marked: @place_scale_jitter, variant: :quiet) do
        @place_scale_jitter = !@place_scale_jitter
        build_toolbar
      end
      brush << button("Done", variant: :quiet) { set_tool(:move) }
      @scene_tools << brush
    end
    camera = tool_group
    camera << button("Pan", marked: viewport.tool.pan?, variant: :quiet) { set_tool(:pan) }
    camera << button("Orbit", marked: viewport.tool.orbit?, variant: :quiet, enabled: !viewport.planar?) { set_tool(:orbit) }
    camera << button("Frame", variant: :quiet) { viewport.frame_selection }
    @scene_tools << camera
    @scene_tools << spacer
    view_options = [
      menu_action(viewport.preview_camera? ? "Editor Free Camera" : "Look Through Camera") do
        viewport.preview_camera = !viewport.preview_camera?
        build_toolbar
      end,
      menu_action("Perspective") { viewport.preview_camera = false; set_projection(false) },
      menu_action("Front Orthographic") { viewport.preview_camera = false; set_projection(true) },
      menu_action("2D") { viewport.preview_camera = false; set_view_2d },
      menu_action(viewport.live_scene? ? "Pause Live Scene" : "Animate Live Scene") do
        viewport.live_scene = !viewport.live_scene?
        build_toolbar
      end,
      menu_action(viewport.show_guides? ? "Hide Light/Trigger Guides" : "Show Light/Trigger Guides") do
        viewport.show_guides = !viewport.show_guides?
        build_toolbar
      end,
      menu_action(viewport.show_grid? ? "Hide Ground Grid" : "Show Ground Grid") do
        viewport.show_grid = !viewport.show_grid?
        build_toolbar
      end,
      menu_action(viewport.show_ui_bounds? ? "Hide UI Bounds" : "Show UI Bounds") do
        viewport.show_ui_bounds = !viewport.show_ui_bounds?
        build_toolbar
      end,
    ]
    view_label = if viewport.preview_camera?
                   "Camera View"
                 elsif viewport.view2d?
                   "2D View"
                 else
                   viewport.planar? ? "Front View" : "3D View"
                 end
    view_options.concat(view_mode_actions)
    if viewport.debug_view.shader_complexity? && !viewport.view2d?
      view_options << menu_action("Frame Largest Fragment Shader") { frame_largest_shader }
    end
    view_label += " · #{Workspace.view_mode_title(viewport.debug_view)}" unless viewport.debug_view.lit?
    @scene_tools << toolbar_menu(view_label, "Scene view options", "scene-projection", view_options)
    @scene_tools << build_preview_split_button
  end

  private def build_preview_split_button : Entity
    group = tool_group
    caption = @preview_with_profile ? "Preview + Profile" : "Preview"
    primary = button(caption, variant: @project_session ? :command : :primary, test_id: "play",
      element: Workspace.command_element("scene.preview")) do
      if viewport.game
        docks.select(:game)
      elsif @preview_with_profile
        play_with_profile
      else
        play
      end
    end
    group << primary

    divider = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(1_f32),
      height: L::Length.points(16_f32), shrink: 0_f32), background: THEME.color(:border)))
    group << divider

    chevron = button("", variant: :quiet, test_id: "preview-mode-menu") { }
    chevron.delete(U::Caption)
    chevron << chevron[U::Style].with_layout(L::Style.new(direction: :row, align: :center, justify: :center,
      width: L::Length.points(22_f32), height: L::Length.points(26_f32), shrink: 0_f32))
    symbol = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(8_f32),
      height: L::Length.points(5_f32), shrink: 0_f32)))
    symbol << U::Icon.new(DISCLOSURE_DOWN, :muted)
    chevron << symbol
    chevron << U::Semantics.new(:combo_box, "Preview action", test_id: "preview-mode-menu")

    actions = [
      menu_action(@preview_with_profile ? "Preview" : "✓ Preview") { select_preview_action(false) },
      menu_action(@preview_with_profile ? "✓ Preview with Profile" : "Preview with Profile") { select_preview_action(true) },
    ]
    @toolbar_menus << U::Widgets.dropdown_menu(view.entity, chevron, actions, width: 196_f32)
    group << chevron
    group
  end

  private def frame_largest_shader : Nil
    view = viewport.scene_view
    if view && view.instance.same?(document.preview) && !viewport.view2d?
      report = view.shader_inspection || ShaderInspection.new(view.draws, selection)
      if sample = report.largest
        select_node(sample.node)
        viewport.frame_selection
        return
      end
    end
    log("No measured fragment shaders in the 3D scene view")
  end

  # The menu and command title of a 3D scene view mode.
  def self.view_mode_title(view_mode : G::DebugView3D) : String
    return "Shader Complexity" if view_mode.shader_complexity?
    view_mode.shadow_cascades? ? "Shadow Cascades" : view_mode.to_s
  end

  # Shows the 3D scene view as *view_mode*: the lit image or a renderer
  # debug view (`Graphics::DebugView3D`).
  def set_view_mode(view_mode : G::DebugView3D) : Nil
    viewport.debug_view = view_mode
    build_toolbar
  end

  private def view_mode_actions : Array(U::MenuAction)
    G::DebugView3D.values.map do |view_mode|
      title = "View Mode: #{Workspace.view_mode_title(view_mode)}"
      menu_action(viewport.debug_view == view_mode ? "✓ #{title}" : title) { set_view_mode(view_mode) }
    end
  end

  # Changes the viewport's snap settings and shows them.
  def update_snap(& : E::SnapSettings ->) : Nil
    settings = viewport.snap_settings
    yield settings
    viewport.snap_settings = settings
    build_toolbar
  end

  # Multiplies the active tool's snap step by *factor*.
  private def scale_snap_step(factor : Float32) : Nil
    update_snap do |snap|
      case viewport.tool
      when .rotate? then snap.angle_step = (snap.angle_step * factor).clamp(0.5_f32, 180_f32)
      when .scale?  then snap.scale_step = (snap.scale_step * factor).clamp(0.01_f32, 10_f32)
      else               snap.move_step = (snap.move_step * factor).clamp(0.001_f32, 1000_f32)
      end
      snap.enabled = true
    end
  end

  # The snap menu's caption: the active tool's step.
  private def snap_caption : String
    snap = viewport.snap_settings
    case viewport.tool
    when .rotate? then "#{snap.angle_step.round(2)}°"
    when .scale?  then "×#{snap.scale_step.round(3)}"
    else               snap.move_step.round(3).to_s
    end
  end

  private SNAP_MOVES  = [0.05_f32, 0.1_f32, 0.25_f32, 0.5_f32, 1_f32, 2_f32]
  private SNAP_ANGLES = [5_f32, 15_f32, 30_f32, 45_f32, 90_f32]
  private SNAP_SCALES = [0.1_f32, 0.25_f32, 0.5_f32, 1_f32]
  private GRID_SIZES  = [0.25_f32, 0.5_f32, 1_f32, 2_f32, 5_f32, 10_f32]

  private def snap_actions : Array(U::MenuAction)
    snap = viewport.snap_settings
    mark = ->(on : Bool, text : String) { on ? "✓ #{text}" : text }
    actions = SNAP_MOVES.map do |step|
      menu_action(mark.call(snap.move_step == step, "Move step #{step}")) { update_snap { |s| s.move_step = step; s.enabled = true } }
    end
    actions += SNAP_ANGLES.map do |step|
      menu_action(mark.call(snap.angle_step == step, "Rotate step #{step.to_i}°")) { update_snap { |s| s.angle_step = step; s.enabled = true } }
    end
    actions += SNAP_SCALES.map do |step|
      menu_action(mark.call(snap.scale_step == step, "Scale step #{step}")) { update_snap { |s| s.scale_step = step; s.enabled = true } }
    end
    actions += GRID_SIZES.map do |size|
      menu_action(mark.call(snap.grid_size == size, "Grid size #{size}")) { update_snap { |s| s.grid_size = size } }
    end
    actions << menu_action(mark.call(snap.surface?, "Snap to surfaces")) { @commands["scene.snap.surface"].call }
    actions << menu_action(mark.call(snap.vertex?, "Snap to vertices")) { @commands["scene.snap.vertex"].call }
    actions
  end

  # Switches the Scenes viewport to the 2D view, remembered per scene.
  def set_view_2d : Nil
    viewport.cancel
    viewport.view2d = true
    remember_view
    build_toolbar
  end

  # Whether *document* holds 2D nodes and no 3D ones, so it opens in the
  # 2D view.
  def self.two_d_scene?(document : D::Document) : Bool
    two_d = three_d = false
    document.nodes.each do |node|
      types = document.component_types(node.id)
      two_d ||= types.includes?(D::Standard2D::Transform2D.scene_binding.schema.id)
      three_d ||= types.includes?(E::Transform::TYPE)
    end
    two_d && !three_d
  end

  @scene_views = {} of String => Tuple(Bool, Bool)

  private def view_key : String
    @project_session.try(&.active_id) || @output
  end

  private def remember_view : Nil
    @scene_views[view_key] = {viewport.view2d?, viewport.planar?}
  end

  private def set_projection(planar : Bool) : Nil
    viewport.cancel
    viewport.view2d = false
    viewport.planar = planar
    remember_view
    viewport.tool = E::TransformTool::Move if planar && viewport.tool.orbit?
    build_toolbar
  end

  private def build_game_tools : Nil
    @game_tools.children.to_a.each &.kill!
    running = !viewport.game.nil?
    @game_start << @game_start[U::Style].with_display(!running)
    viewport.game_panel << viewport.game_panel[U::Style].with_display(running)
    @game_tools << @game_tools[U::Style].with_display(running)
    return unless running
    @game_tools << button(viewport.paused? ? "Resume" : "Pause") do
      viewport.paused = !viewport.paused?
      build_toolbar
    end
    @game_tools << button("Step", enabled: viewport.paused?) { viewport.step }
    stop_caption = @profiling_preview_active ? "Stop & View Profile" : "Stop"
    @game_tools << button(stop_caption, marked: @profiling_preview_active, test_id: "stop-preview") { stop }
    @game_tools << spacer
    sizes = {"Fit" => nil, "16:9" => {960, 540}, "4:3" => {640, 480}, "Portrait" => {360, 640}}
    active = sizes.key_for?(viewport.game_resolution) || "Fit"
    @game_tools << toolbar_menu(active, "Preview aspect ratio", "preview-aspect", sizes.map do |name, size|
      menu_action(name) { viewport.game_resolution = size; build_toolbar }
    end)
  end

  private def create_node : Nil
    parent = selection || document.nodes.first.id
    id = fresh_id("entity")
    structure do |draft|
      draft.append(parent, id)
      if template = @node_template
        template.call(draft, id)
      elsif @registry.schemas.any? { |schema| schema.id == E::Transform::TYPE }
        draft.add_component(id, E::Transform::BINDING, E::Transform.new)
      end
    end
    select_node(id)
  end

  # Turns the selected nodes off, or on if they are all off, as one edit.
  def toggle_active : Nil
    ids = @nodes.ids
    return if ids.empty?
    turn_on = ids.all? { |id| document.nodes.find(&.id.==(id)).try(&.active) == false }
    structure { |draft| ids.each { |id| draft.set_active(id, turn_on) } }
  end

  # Nodes that are off: inactive themselves or under an inactive ancestor.
  private def inactive_nodes(nodes : Array(D::DocumentNode)) : Set(String)
    off = Set(String).new
    nodes.each { |node| off << node.id if !node.active || node.parent.try { |parent| off.includes?(parent) } }
    off
  end

  # Duplicates the selection (see `#duplicate_nodes`).
  def duplicate_node : Nil
    duplicate_nodes
  end

  # Deletes the selection (see `#delete_nodes`).
  def delete_node : Nil
    delete_nodes
  end

  private def reorder(offset : Int32) : Nil
    if id = selection
      structure { |draft| draft.reorder(id, offset) }
    end
  end

  private def structure(*, expected_revision = document.revision, & : D::Draft ->) : Nil
    viewport.cancel
    document.edit(record_undo: true, expected_revision: expected_revision) { |draft| yield draft }
  end

  private def fresh_id(base : String) : String
    ids = document.nodes.map(&.id).to_set
    loop do
      @sequence += 1
      id = "#{base}-#{@sequence}"
      return id unless ids.includes?(id)
    end
  end

  private def build_inspector : Nil
    @inspector_dirty = false
    @inspector.children.to_a.each &.kill!
    @inspector_menus.each &.kill!
    @inspector_menus.clear
    @reference_drops.clear
    @asset_drops.clear
    if @show_import && (session = @project_session)
      show_import_form(session)
      return
    end
    if @show_settings
      build_settings
      return
    end
    if asset_id = @asset_selected
      if session = @project_session
        database = session.database
        asset = database.entry(asset_id)
        @inspector << thumbnail_picture(database, asset, 128_f32) if database.importer?(asset.kind)
        @inspector << label(asset.reference)
        @inspector << label(asset.path, muted: true)
        @inspector << label(asset.kind, muted: true)
        build_import_settings(session, asset)
        @inspector << label("GUID #{asset.guid}", muted: true, size: 12_f32)
        @inspector << label("Revision #{session.artifact(asset.reference).revision[0, 12]}", muted: true, size: 12_f32)
        unless asset.dependencies.empty?
          @inspector << label("Uses", muted: true)
          asset.dependencies.each do |guid|
            reference = database.entry(guid).reference
            @inspector << button(reference) { inspect_asset(reference) }
          end
        end
        users = database.dependents(asset.reference)
        unless users.empty?
          @inspector << label("Used by", muted: true)
          users.each { |reference| @inspector << button(reference) { inspect_asset(reference) } }
        end
        if asset.kind == "scene"
          placing = session.scenes_placing(asset.reference)
          unless placing.empty?
            @inspector << label("Placed in", muted: true)
            placing.each { |scene| @inspector << button(scene, test_id: "placed-in:#{scene}") { open_scene(scene) } }
          end
          @inspector << button("Open Scene", test_id: "asset-open") { open_scene(asset.reference) }
          @inspector << button("Place Instance", test_id: "asset-place") { place_asset(asset.reference, V.new) }
        end
        reference = asset.reference
        contributions.try &.openers(asset.kind).each do |opener|
          @inspector << button("Open with #{opener.title}", test_id: "open-with:#{opener.title}") { opener.open.call(reference) }
        end
        move = inline
        destination = U::TextField.new(asset.path, @font, 13_f32)
        move << field(destination, "Asset path", test_id: "asset-move-path")
        move << button("Move", test_id: "asset-move") do
          session.move_asset(asset.reference, destination.buffer.text.strip)
          log("Moving #{asset.reference}; references keep its ID")
        end
        @inspector << move
      elsif sample = @sample_asset
        @inspector << label(sample[1])
        @inspector << label(sample[0], muted: true)
        @inspector << button("Place instance") { place_asset(asset_id, V.new) }
      end
      return
    end
    unless id = selection
      @inspector << label("No selection", size: 16_f32)
      @inspector << wrapping_label("Select an entity in the scene or hierarchy to edit it.", muted: true)
      return
    end
    if @nodes.ids.size > 1
      build_batch_inspector(@nodes.ids)
      return
    end
    node = document.nodes.find { |item| item.id == id }
    inherited = !document.override_origin(id).nil?
    title = label(node.try(&.name) || id, size: 17_f32)
    title << Garnet::Name.new(Workspace.entity_element(id))
    title << U::Fingerprint.of(node.try(&.name) || id)
    @inspector << title
    header = inline
    header << label(node.try(&.parent) ? "Entity" : "Scene root", muted: true, size: 12_f32)
    unless inherited
      active = node.try(&.active) != false
      revision = document.revision
      header << button(active ? "Active" : "Inactive", variant: :quiet, marked: active, test_id: "entity-active") do
        structure(expected_revision: revision) { |draft| draft.set_active(id, !active) }
      end
    end
    header << spacer
    actions = [] of U::MenuAction
    placement = !document.instance_asset(id).nil?
    unless inherited && !placement
      actions << menu_action("Rename") { begin_rename }
    end
    if node.try(&.parent) && (!inherited || placement)
      actions << menu_action("Duplicate") { duplicate_node }
      actions << menu_action("Move Up") { reorder(-1) }
      actions << menu_action("Move Down") { reorder(1) }
      actions << menu_action("Delete") { delete_node }
    elsif inherited
      actions << menu_action("Delete") { delete_node }
    end
    contributions.try &.menu_items.each do |item|
      next unless item.menu == :entity && (entry = @commands[item.command]?)
      actions << menu_action(item.label || entry.title) { run_command(item.command) }
    end
    unless actions.empty?
      header << toolbar_menu("Actions", "Entity actions", "entity-actions", actions, menus: @inspector_menus)
    end
    @inspector << header
    types = document.component_types(id)
    instance_inspector(id) if inherited
    component_picker(id, types)
    material_actions(id)
    if (recent = @recent_component) && recent[0] == id && types.delete(recent[1])
      types.unshift(recent[1])
    end
    revision = document.revision
    all_dynamic_diags = @registry.dynamic_diagnostics(document)
    types.each do |type|
      if @registry.removed_dynamic?(type)
        render_removed_component_card(id, type, revision)
        next
      end
      schema = @registry.schema(type)
      section = component_section
      section << Garnet::Name.new(Workspace.component_element(id, type))
      section << U::Fingerprint.of({authored_values(id, type), @registry.dynamic_revision})
      heading = inline
      key = {id, type}
      collapsed = @collapsed_components.includes?(key)
      component_title = component_name(type)
      disclosure = button(component_title, variant: :quiet, test_id: "component:#{type}") do
        @collapsed_components.delete(key) unless @collapsed_components.add?(key)
        @inspector_dirty = true
      end
      button_icon(disclosure, component_title, collapsed ? DISCLOSURE_RIGHT : DISCLOSURE_DOWN)
      heading << disclosure
      heading << spacer
      if viewport.game.try(&.[id]?) && @registry.live_readable?(type)
        heading << button("Keep", variant: :quiet, test_id: "keep:#{type}") { keep_runtime_values(id, type) }
      end
      heading << button("Copy", variant: :quiet, test_id: "copy:#{type}") do
        copied = D::Draft::Values.new
        schema.fields.each do |f|
          if val = E::Property.new(document, id, type, f.key).value
            copied[f.key] = val unless val.raw.nil?
          end
        end
        @component_clipboard = {type, copied}
        log("Copied #{component_title}")
        @inspector_dirty = true
      end
      if inherited
        component_override_actions(heading, id, type)
      elsif schema.fields.any? { |f| !f.default.nil? }
        heading << button("Reset", variant: :quiet, test_id: "reset:#{type}") do
          reset_component_defaults(id, schema, revision)
        end
      end
      heading << button("Remove", variant: :danger, test_id: "remove:#{type}") do
        structure(expected_revision: revision) { |draft| draft.remove_component(id, type) }
      end
      section << heading
      unless collapsed
        if desc = schema.description
          section << wrapping_label(desc, muted: true, size: 11_f32)
        end
        node_diags = all_dynamic_diags.select { |d| d.node_id == id && d.component_id == type }
        unless node_diags.empty?
          render_dynamic_diagnostics(section, id, type, node_diags, revision)
        end
        if type == E::Transform::TYPE
          inspect_transform(section, id, inherited)
        else
          inspect_fields(section, id, schema, inherited)
        end
        if type == D::AnimatorData::TYPE
          edit_anim_btn = button("Open in Animation", variant: :primary, test_id: "edit-animator:#{id}") do
            open_node_in_animation(id)
          end
          edit_anim_btn << E::FieldDoc.new("Open this node's animation and components in Animation mode")
          section << edit_anim_btn
        end
      end
      @inspector << section
    end
    @extensions.panels(document).each { |panel| @inspector << panel }
    @extensions.commands.each { |id| @inspector << button(id) { @extensions.run(id, document) } }
  end

  # Applies dynamically loaded project component schemas to the workspace
  # registry and refreshes open documents + inspector immediately.
  def sync_dynamic_components(infos : Enumerable(Garnet::Reflect::TypeInfo)) : D::DynamicSyncResult
    result = if session = @project_session
               session.sync_dynamic_schemas(infos)
             else
               res = @registry.sync_dynamic_schemas(infos)
               document.refresh_dynamic_schemas if res.changed?
               res
             end
    if result.changed?
      @seen_dynamic_revision = @registry.dynamic_revision
      @inspector_dirty = true
    end
    result
  end

  # Latest compile errors reported by the dynamic component loader, if any.
  def dynamic_component_errors : Array(E::DynamicComponentClient::ErrorDiagnostic)
    @dynamic_component_errors
  end

  # Sets a wake callback invoked from the background dynamic-component watcher
  # whenever schemas or diagnostics arrive (e.g. `-> { window.wake_events }`).
  def dynamic_components_wake=(callback : Proc(Nil)?) : Proc(Nil)?
    @dynamic_components.try &.on_wake = callback
    @dynamic_preview.try &.on_wake = callback
    callback
  end

  private def poll_dynamic_components : Nil
    if bridge = @dynamic_preview
      bridge.poll_logs do |is_err, msg|
        if is_err
          @log.error { msg }
          @console_dirty = true
        else
          log(msg)
        end
      end
    end

    watcher = @dynamic_components
    return unless watcher

    watcher.poll_logs do |is_err, msg|
      if is_err
        @log.error { msg }
        @console_dirty = true
      else
        log(msg)
      end
    end

    watcher.poll do |update|
      @dynamic_component_errors = update.errors
      update.errors.each do |err|
        @log.error { "Component error: #{err.formatted}" }
        @console_dirty = true
      end

      if update.full_sync
        result = sync_dynamic_components(update.types)
        if result.changed?
          summary = [] of String
          result.added.each { |cid| summary << "+#{cid}" }
          result.updated.each { |cid| summary << "~#{cid}" }
          result.removed.each { |cid| summary << "-#{cid}" }
          ms = update.elapsed_ms.round(1)
          log("Components reloaded (tier #{update.tier}, #{ms} ms): #{summary.join(", ")}")
        elsif update.errors.empty? && !update.types.empty?
          ms = update.elapsed_ms.round(1)
          log("Components synced (tier #{update.tier}, #{ms} ms)")
        end
      end
    end
  end

  private def render_removed_component_card(id : String, type : String, revision : UInt64) : Nil
    section = component_section
    section << Garnet::Name.new(Workspace.component_element(id, type))
    section << U::Fingerprint.of({authored_values(id, type), @registry.dynamic_revision, "removed"})
    heading = inline
    heading << label("#{component_name(type)} (Removed in code)", size: 13_f32)
    heading << spacer
    heading << button("Remove", variant: :danger, test_id: "remove:#{type}") do
      structure(expected_revision: revision) { |draft| draft.remove_component(id, type) }
    end
    section << heading
    section << wrapping_label("Component definition was removed from project code. Authored data is preserved until removed.", muted: true, size: 11_f32)
    raw = document.raw_component_values(id, type)
    if raw && !raw.empty?
      raw.each do |k, v|
        section << wrapping_label("#{k}: #{v.to_json}", muted: true, size: 11_f32)
      end
    end
    @inspector << section
  end

  private def render_dynamic_diagnostics(section : Entity, id : String, type : String,
                                         diags : Array(D::DynamicDiagnostic), revision : UInt64) : Nil
    extra_keys = [] of String
    diags.each do |diag|
      section << wrapping_label("Warning: #{diag.message}", muted: true, size: 11_f32)
      if diag.code == "unknown_property" && (field_key = diag.field)
        extra_keys << field_key
      end
    end
    unless extra_keys.empty?
      section << button("Prune removed fields (#{extra_keys.size})", variant: :quiet, test_id: "prune:#{type}") do
        document.edit_component(type, expected_revision: revision) do |draft|
          extra_keys.each { |k| draft.unset(id, type, k) }
        end
        @inspector_dirty = true
      end
    end
  end

  private def on_return(control : Entity, &commit : ->) : Nil
    control[U::Interactive].state.on(:click) do |event|
      event.defer { command { commit.call } } unless event.local_position
    end
  end

  private def inspect_transform(section : Entity, id : String, inherited : Bool) : Nil
    groups = {"Position" => E::Transform::POSITION, "Rotation °" => E::Transform::ROTATION, "Scale" => E::Transform::SCALE}
    groups.each do |title, keys|
      row = inline
      name = label(title, muted: true, size: 12_f32)
      name << name[U::Style].with_layout(L::Style.new(width: L::Length.points(65_f32), shrink: 0_f32, padding: 3_f32))
      row << name
      keys.each_with_index do |key, axis|
        property = E::Property.new(document, id, E::Transform::TYPE, key)
        hooks = FieldHooks.new
        binding = field_binding(id, E::Transform::TYPE, key, property, hooks)
        input = U::TextField.new(transform_text(binding.value), @font, 12_f32)
        control = field(input, "#{id}.#{key}", test_id: "field:#{E::Transform::TYPE}:#{key}")
        typing = control[U::Interactive].state
        hooks.show = ->(shown : JSON::Any?) { input.buffer.replace_all(transform_text(shown)); nil }
        hooks.editing = -> { typing.focused? }
        on_return(control) do
          next if input.buffer.text == transform_text(binding.value)
          number = input.buffer.text.to_f64? || raise D::Error.new("Enter a number for #{title} #{%w(X Y Z)[axis]}")
          viewport.cancel
          binding.write(JSON::Any.new(number))
        end
        column = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: L::Length.points(0_f32), min_width: L::Length.points(44_f32), gap: 2_f32)))
        axis_label = %w(X Y Z)[axis]
        if inherited && document.overridden?(id, E::Transform::TYPE, key)
          column << button("#{axis_label} · Reset", variant: :quiet) { viewport.cancel; property.reset }
        else
          column << label(axis_label, muted: true, size: 11_f32)
        end
        column << control
        column << Garnet::Name.new(Workspace.field_element(id, E::Transform::TYPE, key))
        column << U::Bind.new(binding)
        row << column
      end
      section << row
    end
    section << label("Return to apply", muted: true, size: 11_f32)
  end

  private def show_import_form(session : E::ProjectSession) : Nil
    @inspector << label("Import a project file")
    source = U::TextField.new("", @font, 13_f32)
    id = U::TextField.new("", @font, 13_f32)
    kind = U::TextField.new("scene", @font, 13_f32)
    @inspector << label("Path in #{File.basename(session.project.asset_root)}", muted: true)
    @inspector << field(source, "Asset path", test_id: "import-path")
    @inspector << label("Logical asset ID", muted: true)
    @inspector << field(id, "Logical asset ID", test_id: "import-id")
    @inspector << label("Asset kind", muted: true)
    @inspector << field(kind, "Asset kind", test_id: "import-kind")
    @inspector << button("Import", test_id: "asset-import") do
      session.add_asset(id.buffer.text.strip, kind.buffer.text.strip, source.buffer.text.strip)
      log("Preparing #{id.buffer.text.strip}")
    end
  end

  private def reset_component_defaults(id : String, schema : D::Schema, revision : UInt64) : Nil
    viewport.cancel
    document.edit_component(schema.id, expected_revision: revision) do |draft|
      schema.fields.each do |f|
        prop = E::Property.new(document, id, schema.id, f.key)
        if def_val = f.default
          prop.assign(draft, def_val)
        elsif !f.required?
          draft.apply(prop.reset_operation)
        end
      end
    end
  end

  # A searchable picker of the nodes entity field *info* may point at:
  # those with a component of its reference type, or any node.
  private def entity_picker(info : D::Field, test_id : String, current : Proc(String?), &choose : String? ->) : Entity
    expected = info.reference_type
    choices = document.nodes.compact_map do |node|
      next if expected && document.component_types(node.id).none? { |type| @registry.component_type(type) == expected }
      E::ReferenceChoice.new(node.id, node.name || node.id, node.name ? node.id : nil)
    end
    E::ReferencePicker.new(-> { choices }, current, @font, test_id: test_id, none: !info.required?) do |chosen|
      command do
        viewport.cancel
        @inspector_dirty = true
        choose.call(chosen)
      end
    end.entity
  end

  private def build_batch_inspector(ids : Array(String)) : Nil
    @inspector << label("#{ids.size} entities selected", size: 16_f32)
    revision = document.revision
    editable_ids = ids.reject { |id| !document.override_origin(id).nil? }
    unless editable_ids.empty?
      batch_component_picker(editable_ids, revision)
    end
    shared = ids.map { |id| document.component_types(id) }.reduce { |a, b| a & b }
    shared.each do |type|
      section = component_section
      section << label(component_name(type))
      @registry.schema(type).fields.each do |info|
        next if info.kind.action? || info.read_only?
        batch_field(section, ids, type, info)
      end
      @inspector << section
    end
  end

  # One field of the batch inspector: its value or "Mixed", a control that
  # sets it on every selected node, and Reset All; each is one undo.
  private def batch_field(section : Entity, ids : Array(String), type : String, info : D::Field) : Nil
    set = E::PropertySet.new(document, ids, type, info.key)
    mixed = set.mixed?
    row = inline
    row << field_name(info) if info.kind.entity?
    row << label("Mixed", muted: true, size: 11_f32).tap { |text| text << U::Semantics.new(:text, "Mixed", test_id: "mixed:#{type}:#{info.key}") } if mixed
    if info.kind.entity?
      row << spacer
      row << label(set.common.try(&.as_s?) || (mixed ? "—" : "None"), size: 12_f32)
      row << button("Reset All", variant: :quiet, test_id: "batch-reset:#{type}:#{info.key}") { viewport.cancel; set.reset }
      section << row
      reference_drop_zone(row) { |target| set.submit(JSON::Any.new(target)) }
      section << entity_picker(info, "batch-pick:#{type}:#{info.key}", -> { set.common.try(&.as_s?) }) do |chosen|
        chosen ? set.submit(JSON::Any.new(chosen)) : set.reset
      end
      return
    end
    if (count = info.kind.components) && mixed
      # Axes the nodes share show their value; the others are blank and
      # keep each node's own value unless one is typed.
      merged = JSON::Any.new(set.common_components(count).map { |item| item || JSON::Any.new(nil) })
      read = vector_control(row, info, merged, "batch:#{type}", info.key, "field:batch:#{type}:#{info.key}", count, partial: true)
      row << button("Set All", test_id: "batch:#{type}:#{info.key}") do
        typed = read.call.try(&.as_a) || raise D::Error.new("Enter a value for #{info.key}")
        viewport.cancel
        set.update do |old|
          before = old.try(&.as_a?) || [] of JSON::Any
          JSON::Any.new(typed.map_with_index { |item, index| item.raw.nil? ? (before[index]? || JSON::Any.new(0.0)) : item })
        end
      end
    else
      read = value_control(row, info, set.common, "batch:#{type}", info.key)
      row << button("Set All", test_id: "batch:#{type}:#{info.key}") do
        value = read.call || raise D::Error.new("Enter a value for #{info.key}")
        viewport.cancel
        set.submit(value)
      end
    end
    row << button("Reset All", variant: :quiet, test_id: "batch-reset:#{type}:#{info.key}") { viewport.cancel; set.reset }
    section << row
  end

  private def batch_component_picker(ids : Array(String), revision : UInt64) : Nil
    unless @batch_component_picker
      @inspector << button("+ Add Component to All (#{ids.size})", test_id: "batch-add-component") do
        @batch_component_picker = true
        @component_search.buffer.replace_all("")
        @filtered_components = ""
        @inspector_dirty = true
      end
      return
    end
    picker = component_section
    header = inline
    header << label("Attach to #{ids.size} entities", size: 12_f32)
    header << spacer
    header << button("Cancel", variant: :quiet) { @batch_component_picker = false; @inspector_dirty = true }
    picker << header
    picker << field(@component_search, "Filter components", test_id: "component-search")
    query = @filtered_components.downcase
    candidates = @registry.schemas.select do |schema|
      schema.fields.none? { |f| f.required? && f.default.nil? } &&
        ids.any? { |id| !document.component_types(id).includes?(schema.id) } &&
        schema_matches?(schema, query)
    end
    render_grouped_components(picker, candidates) do |candidate|
      structure(expected_revision: revision) do |draft|
        ids.each do |id|
          next if document.component_types(id).includes?(candidate.id)
          draft.add_component(id, candidate.id, D::Draft::Values.new)
        end
      end
      @batch_component_picker = false
      @inspector_dirty = true
    end
    @inspector << picker
  end

  private def component_section : Entity
    panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 6_f32, gap: 4_f32, shrink: 0_f32)))
    panel << U::BoxStyle.new(fill: :background, radius: 5_f32, border: U::Border.new(1_f32, :border))
    panel
  end

  private def component_picker(id : String, types : Array(String)) : Nil
    revision = document.revision
    if @component_picker != id
      bar_row = inline
      bar_row << button("+ Add Component", variant: :primary, test_id: "add-component") do
        @component_picker = id
        @component_search.buffer.replace_all("")
        @filtered_components = ""
        @inspector_dirty = true
      end
      if clip = @component_clipboard
        clip_type, clip_values = clip
        if @registry.schemas.any?(&.id.==(clip_type))
          action_label = types.includes?(clip_type) ? "Paste Values" : "Paste #{component_name(clip_type)}"
          bar_row << button(action_label, test_id: "paste-component") do
            if types.includes?(clip_type)
              viewport.cancel
              document.edit_component(clip_type, expected_revision: revision) do |draft|
                clip_values.each { |k, v| draft.set(id, clip_type, k, v) }
              end
            else
              attach_component(id, clip_type, clip_values.dup, revision)
            end
          end
        end
      end
      @inspector << bar_row
      return
    end

    picker = component_section
    top = inline
    top << label("Add Component", size: 13_f32)
    top << spacer
    top << button("Cancel", variant: :quiet, test_id: "cancel-component") { close_component_picker }
    picker << top
    if draft_schema = @new_schema
      picker << label("Configure #{component_name(draft_schema.id)}", muted: true, size: 12_f32)
      fields = draft_schema.fields.map do |info|
        row = inline
        read = value_control(row, info, info.default, "new:#{draft_schema.id}", info.key, creating: true)
        picker << row
        {info.key, read}
      end
      picker << button("Add #{component_name(draft_schema.id)}", variant: :primary, test_id: "confirm:#{draft_schema.id}") do
        values = D::Draft::Values.new
        fields.each { |key, read| read.call.try { |value| values[key] = value } }
        attach_component(id, draft_schema.id, values, revision)
      end
    else
      picker << field(@component_search, "Filter components", test_id: "component-search")
      query = @filtered_components.downcase
      available = @registry.schemas.reject { |schema| types.includes?(schema.id) }.select { |s| schema_matches?(s, query) }
      if available.empty?
        picker << label(query.empty? ? "All registered components are attached" : "No matching components", muted: true)
      else
        render_grouped_components(picker, available) do |candidate|
          if candidate.fields.any? { |info| info.required? && info.default.nil? }
            @new_schema = candidate
            @inspector_dirty = true
          else
            attach_component(id, candidate.id, D::Draft::Values.new, revision)
          end
        end
      end
    end
    @inspector << picker
  end

  private def schema_matches?(schema : D::Schema, query : String) : Bool
    return true if query.empty?
    component_name(schema.id).downcase.includes?(query) ||
      schema.id.downcase.includes?(query) ||
      schema_category(schema).downcase.includes?(query) ||
      (schema.description.try(&.downcase.includes?(query)) || false)
  end

  private def schema_category(schema : D::Schema) : String
    if cat = schema.category
      return cat
    end
    prefix = schema.id.split('.').first
    case prefix
    when "garnet" then "Engine"
    else               prefix.capitalize
    end
  end

  private def render_grouped_components(container : Entity, schemas : Array(D::Schema), &on_pick : D::Schema ->) : Nil
    groups = schemas.group_by { |s| schema_category(s) }
    order = ["Core", "Camera", "Lighting", "Effects", "Rendering", "Scripting", "Engine"]
    sorted_cats = groups.keys.sort_by { |cat| {order.index(cat) || 99, cat.downcase} }
    sorted_cats.each do |cat|
      container << label(cat, muted: true, size: 11_f32)
      groups[cat].sort_by { |s| component_name(s.id).downcase }.each do |candidate|
        btn = button(component_name(candidate.id), test_id: "attach:#{candidate.id}") { on_pick.call(candidate) }
        container << btn
      end
    end
  end

  private def attach_component(id : String, type : String, values : D::Draft::Values, revision : UInt64) : Nil
    structure(expected_revision: revision) { |draft| draft.add_component(id, type, values) }
    @recent_component = {id, type}
    close_component_picker
  end

  private def close_component_picker : Nil
    @component_picker = nil
    @batch_component_picker = false
    @new_schema = nil
    @inspector_dirty = true
  end

  private def component_name(type : String) : String
    if name = @component_labels[type]?
      return name
    end
    if schema = @registry.schemas.find(&.id.==(type))
      if title = schema.label
        return title
      end
    end
    case type
    when E::Transform::TYPE  then "Transform"
    when "garnet.ui.actions" then "Actions"
    else                          type
    end
  end

  private def field_label(info : D::Field) : String
    info.label || info.key.gsub('_', ' ').split.map(&.capitalize).join(' ')
  end

  private def inspect_field(section : Entity, id : String, schema : D::Schema, info : D::Field, inherited : Bool) : Nil
    type = schema.id
    property = E::Property.new(document, id, type, info.key)
    current = property.value
    asset_type = info.reference_type if info.kind.asset?
    # Asset actions depend on the selected file and installed providers.
    # Let the controls flow onto another line in a narrow Inspector.
    holder, row = if asset_type
                    wrapping_row
                  else
                    line = inline
                    {line, line}
                  end
    extra_rows = [] of Entity
    hooks = FieldHooks.new
    binding = nil.as(U::ValueBinding(JSON::Any?)?)
    if info.read_only?
      read_only_value(row, info, current)
      hooks.show = ->(_value : JSON::Any?) { @inspector_dirty = true; nil }
    elsif asset_type
      row << field_name(info)
      asset_lbl = label(asset_title(current.try(&.as_s?)), size: 12_f32)
      asset_lbl << asset_lbl[U::Style].with_layout(L::Style.new(grow: 1_f32, basis: L::Length.points(0_f32),
        min_width: L::Length.points(48_f32), padding: 3_f32))
      row << asset_lbl
      hooks.show = ->(_value : JSON::Any?) { @inspector_dirty = true; nil }
      assets = inspector_asset_ids(type, asset_type)
      picker_key = "#{id}:#{type}:#{info.key}"
      if assets.size > 6
        row << button(@open_asset_picker == picker_key ? "Close" : "Choose", variant: :quiet) do
          @open_asset_picker = @open_asset_picker == picker_key ? nil : picker_key
          @inspector_dirty = true
        end
      end
      browse_asset(row, id, type, info, asset_type) unless canvas_field?(type)
      show_in_project(row, current.try(&.as_s?), "show-asset:#{type}:#{info.key}")
      asset_drop_zone(row, asset_type) { |asset| submit_property(property, JSON::Any.new(asset)) }
      wire_reference_drop(row, property, asset_type)
    else
      commit = ->(val : JSON::Any) do
        if bound = binding
          bound.write(val)
        else
          submit_property(property, val)
        end
        nil
      end
      read = value_control(row, info, current, type, "#{id}.#{info.key}", on_commit: commit, extra_rows: extra_rows, hooks: hooks)
      info.units.try { |units| row << label(units, muted: true, size: 11_f32) }
      # Arrays and records commit each change themselves.
      unless info.kind.array? || info.kind.record?
        row << button("Set", variant: :quiet, test_id: "set:#{type}:#{info.key}") do
          value = read.call || raise D::Error.new("Enter a value for #{info.key}")
          commit.call(value)
        end
      end
    end
    bound = field_binding(id, type, info.key, property, hooks)
    binding = bound
    row << U::Bind.new(bound)
    if inherited
      if document.overridden?(id, type, info.key)
        if @project_session
          row << button("Apply", variant: :quiet, test_id: "apply:#{type}:#{info.key}") { apply_to_source(id, type, info.key) }
        end
        row << button("Reset", variant: :quiet, test_id: "revert:#{type}:#{info.key}") do
          viewport.cancel
          property.reset
        end
      else
        row << label("Inherited", muted: true, size: 11_f32)
      end
      if info.kind.action? && !info.required? && current && !current.raw.nil?
        section << button("Clear #{field_label(info)}", variant: :quiet) { submit_property(property, JSON::Any.new(nil)) }
      end
    elsif !info.required? && current && !current.raw.nil?
      row << button(info.default ? "Reset" : "Clear", variant: :quiet) do
        viewport.cancel
        property.reset
      end
    end
    if viewport.game && @registry.live_readable?(type)
      traced = @property_trace.try(&.path) == "#{id}/#{type}.#{info.key}"
      row << button(traced ? "Stop" : "Trace", marked: traced, variant: :quiet, test_id: "trace:#{type}.#{info.key}") do
        traced ? stop_property_trace : trace_property(id, type, info.key)
      end
    end
    row << Garnet::Name.new(Workspace.field_element(id, type, info.key))
    section << holder
    extra_rows.each { |extra| section << extra }
    # Expandable color palette & quick-tint picker
    if info.kind.color? && @open_color_picker == "#{type}:#{info.key}"
      presets = [
        {"Warm Sun", [1.0, 0.94, 0.80, 1.0]},
        {"Dusk Gold", [1.0, 0.72, 0.42, 1.0]},
        {"Lantern", [1.0, 0.68, 0.28, 1.0]},
        {"Cool Sky", [0.48, 0.68, 0.88, 1.0]},
        {"Lagoon", [0.22, 0.74, 0.78, 1.0]},
        {"Mist", [0.76, 0.85, 0.90, 1.0]},
        {"Shadow", [0.24, 0.30, 0.42, 1.0]},
        {"White", [1.0, 1.0, 1.0, 1.0]},
      ]
      holder, swatch_row = wrapping_row(padding: 4_f32, gap: 5_f32)
      presets.each do |(pname, rgba)|
        btn = button(pname, variant: :quiet) do
          submit_property(property, JSON::Any.new(rgba.map { |c| JSON::Any.new(c) }))
        end
        swatch_row << btn
      end
      section << holder
    end
    # Scene entity picker for Entity references
    if info.kind.entity?
      picker_key = "#{id}:#{type}:#{info.key}"
      ent_bar = inline
      if (target_id = current.try(&.as_s?)) && document.preview[target_id]?
        ent_bar << button("Jump to #{target_id}", variant: :quiet) { select_node(target_id) }
      end
      ent_bar << button(@open_entity_picker == picker_key ? "Hide Entities" : "Pick Entity", variant: :quiet) do
        @open_entity_picker = @open_entity_picker == picker_key ? nil : picker_key
        @inspector_dirty = true
      end
      section << ent_bar
      reference_drop_zone(section) { |target| submit_property(property, JSON::Any.new(target)) }
      if @open_entity_picker == picker_key
        section << entity_picker(info, "pick:#{type}:#{info.key}", -> { current.try(&.as_s?) }) do |chosen|
          @open_entity_picker = nil
          chosen ? submit_property(property, JSON::Any.new(chosen)) : property.reset
        end
      end
    end
    if asset_type
      assets = inspector_asset_ids(type, asset_type)
      picker_key = "#{id}:#{type}:#{info.key}"
      if assets.size <= 6
        holder, options = wrapping_row(padding: 4_f32, gap: 5_f32)
        assets.each do |asset|
          options << button(asset, marked: current.try(&.as_s?) == asset, test_id: "asset-option:#{picker_key}:#{asset}") do
            submit_property(property, JSON::Any.new(asset))
          end
        end
        section << holder unless options.children.empty?
      elsif @open_asset_picker == picker_key
        choices = assets.map { |asset| E::ReferenceChoice.new(asset, asset) }
        picker = E::ReferencePicker.new(-> { choices }, -> { current.try(&.as_s?) }, @font,
          test_id: "pick:#{type}:#{info.key}", none: !info.required?) do |chosen|
          command do
            @open_asset_picker = nil
            @inspector_dirty = true
            chosen ? submit_property(property, JSON::Any.new(chosen)) : property.reset
          end
        end
        section << picker.entity
      end
    end
    action_choices(section, id, info, property) if info.kind.action?
    custom = @extensions.control(property) { |value| command { viewport.cancel; property.submit(value) } }
    section << custom if custom
  end

  # A Browse button that asks the asset picker's provider mode (such as
  # Assets) for an asset of *kind* and sets the field to the answer.
  private def browse_asset(row : Entity, id : String, type : String, info : D::Field, kind : String) : Nil
    context = @mode_context || return
    return unless context.asset_picker.provider
    key = info.key
    label = "#{field_label(info)} of #{id}"
    row << button("Browse", variant: :quiet, test_id: "browse:#{type}:#{key}") do
      context.pick_asset(label, kinds: [kind]) do |chosen|
        command { submit_property(E::Property.new(document, id, type, key), JSON::Any.new(chosen)) }
      end
    end
  end

  private def value_control(row : Entity, info : D::Field, current : JSON::Any?, namespace : String, name : String,
                            *, creating = false, on_commit : Proc(JSON::Any, Nil)? = nil,
                            extra_rows : Array(Entity)? = nil, hooks : FieldHooks? = nil) : Proc(JSON::Any?)
    row << field_name(info)
    # Arrays, sets, maps, bitflags, records, and tagged unions edit structurally
    # where a change can commit; forms that collect values on submit edit as JSON.
    if (info.kind.array? || info.kind.set? || info.kind.map? || info.kind.bit_flags? || info.kind.record? || info.kind.tagged_union?) && (commit = on_commit)
      return structured_control(row, info, current, "#{namespace}.#{info.key}", commit, extra_rows, hooks)
    end
    test_id = "field:#{namespace}:#{info.key}"
    if info.kind.boolean?
      initial = current.try(&.as_bool?) || false
      unset = !info.required? && current.nil?
      control = U::Widgets.checkbox(nil, U::Style.new(layout: L::Style.new(
        width: L::Length.points(24_f32), height: L::Length.points(24_f32), padding: 3_f32, shrink: 0_f32)), checked: initial)
      control << U::Semantics.new(:checkbox, name, test_id: test_id)
      status_text = unset ? "Unset" : (initial ? "On" : "Off")
      status = label(status_text, muted: !initial, size: 12_f32)
      control[U::Interactive].state.on(:click) do |event|
        event.defer do
          val = control[U::Checked].checked?
          unset = false
          status << U::Caption.new(U::Label.new(val ? "On" : "Off", @font, 12_f32, THEME.color(val ? :foreground : :muted)))
          command { on_commit.call(JSON::Any.new(val)) } if on_commit
        end
      end
      row << spacer
      row << control
      row << status
      hooks.try &.show = ->(value : JSON::Any?) do
        unset = !info.required? && value.nil?
        flag = value.try(&.as_bool?) || false
        control << U::Checked.new(flag)
        text_now = unset ? "Unset" : (flag ? "On" : "Off")
        status << U::Caption.new(U::Label.new(text_now, @font, 12_f32, THEME.color(flag ? :foreground : :muted)))
        nil
      end
      return -> { unset ? nil.as(JSON::Any?) : JSON::Any.new(control[U::Checked].checked?).as(JSON::Any?) }
    end

    if count = info.kind.components
      return vector_control(row, info, current, namespace, name, test_id, count, on_commit: on_commit, hooks: hooks)
    end
    if info.kind.enum?
      # A new choice rebuilds the inspector, which shows it.
      hooks.try &.show = ->(_value : JSON::Any?) { @inspector_dirty = true; nil }
      return choice_control(row, info, current, test_id, on_commit: on_commit, extra_rows: extra_rows)
    end

    text = field_text(current)
    input = U::TextField.new(text, @font, 12_f32)
    bounded_slider = !creating && info.kind.numeric? && (lo = info.minimum) && (hi = info.maximum) && hi > lo
    if bounded_slider && (lo = info.minimum) && (hi = info.maximum)
      cur_f = (current.try { |v| D::Properties.number(v) } || info.default.try { |v| D::Properties.number(v) } || lo).clamp(lo, hi).to_f32
      slider = U::Widgets.slider(cur_f, minimum: lo.to_f32, maximum: hi.to_f32,
        style: U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: L::Length.points(64_f32),
          height: L::Length.points(20_f32), padding: 2_f32)))
      slider << U::Semantics.new(:slider, name, test_id: "slider:#{namespace}:#{info.key}")
      slider[U::Interactive].state.on(:pointer_move) do |event|
        if slider[U::Interactive].state.pressed?
          event.defer do
            val = stepped(slider[U::Amount].value.to_f64, info.step)
            input.buffer.replace_all(info.kind.integer? ? val.round.to_i64.to_s : val.round(3).to_s)
          end
        end
      end
      slider[U::Interactive].state.on(:pointer_up) do |event|
        event.defer do
          v = stepped(slider[U::Amount].value.to_f64, info.step)
          if info.kind.integer?
            iv = v.round.to_i64
            input.buffer.replace_all(iv.to_s)
            command { on_commit.call(JSON::Any.new(iv)) } if on_commit
          else
            fv = v.round(4)
            input.buffer.replace_all(fv.round(3).to_s)
            command { on_commit.call(JSON::Any.new(fv)) } if on_commit
          end
        end
      end
      row << slider
      control = field(input, name, test_id: test_id, grow: 0_f32)
      control << control[U::Style].with_layout(L::Style.new(width: L::Length.points(58_f32),
        height: L::Length.points(24_f32), padding: 3_f32, shrink: 0_f32))
      if hooks
        sliding = slider[U::Interactive].state
        hooks.show = ->(value : JSON::Any?) do
          number = value.try { |given| D::Properties.number(given) } || lo
          slider << U::Amount.new(number.clamp(lo, hi).to_f32)
          input.buffer.replace_all(field_text(value))
          nil
        end
        typing = control[U::Interactive].state
        hooks.editing = -> { sliding.pressed? || typing.focused? }
      end
    else
      control = field(input, name, test_id: test_id)
      if hooks
        typing = control[U::Interactive].state
        hooks.show = ->(value : JSON::Any?) { input.buffer.replace_all(field_text(value)); nil }
        hooks.editing = -> { typing.focused? }
      end
    end
    read = -> do
      value = input.buffer.text
      if value.empty? && (!info.kind.text? || (creating && !info.required? && !current))
        nil
      elsif info.kind.text? || info.kind.asset? || info.kind.entity? || info.kind.persistent_ref? || info.kind.gameplay_tag? || info.kind.expression?
        JSON::Any.new(value)
      else
        # Numbers, booleans, actions, arrays and records are edited as JSON.
        JSON.parse(value)
      end
    end
    if on_commit
      on_return(control) do
        if parsed = read.call
          on_commit.call(parsed)
        end
      end
    end
    row << control
    read
  end

  # Edits a vector, color or quaternion as one number field per component.
  # A field per component of a vector or color. With *partial*, a blank
  # component reads as null (a multi-object edit keeps each node's value
  # there) instead of being an error.
  private def vector_control(row : Entity, info : D::Field, current : JSON::Any?, namespace : String, name : String,
                             test_id : String, count : Int32, *, on_commit : Proc(JSON::Any, Nil)? = nil,
                             hooks : FieldHooks? = nil, partial : Bool = false) : Proc(JSON::Any?)
    values = current.try(&.as_a?) || [] of JSON::Any
    if info.kind.color?
      swatch = values.map { |item| item.as_f? || item.as_i64?.try(&.to_f64) || 0.0 }
      color = Garnet::Color.new(*{0, 1, 2}.map { |index| swatch[index]?.try(&.to_f32) || 0_f32 }, swatch[3]?.try(&.to_f32) || 1_f32)
      swatch_box = U::Widgets.button(style: U::Style.new(layout: L::Style.new(width: L::Length.points(20_f32), height: L::Length.points(20_f32),
        shrink: 0_f32)))
      swatch_box << U::BoxStyle.new(fill: color, radius: 4_f32, border: U::Border.new(1_f32, :border))
      swatch_box << U::CursorHint.new(:hand)
      color_key = "#{namespace}:#{info.key}"
      swatch_box[U::Interactive].state.on(:click) do |event|
        event.defer do
          @open_color_picker = @open_color_picker == color_key ? nil : color_key
          @inspector_dirty = true
        end
      end
      row << swatch_box
    end
    inputs = Array(U::TextField).new
    controls = Array(Entity).new
    count.times do |index|
      raw_v = values[index]?.try { |v| v.raw.nil? ? "" : (D::Properties.number(v).try(&.round(3).to_s) || v.to_json) } || ""
      input = U::TextField.new(raw_v, @font, 12_f32)
      control = field(input, "#{name}[#{index}]", test_id: "#{test_id}:#{index}")
      row << control
      inputs << input
      controls << control
    end
    if hooks
      hooks.show = ->(value : JSON::Any?) do
        if info.kind.color?
          @inspector_dirty = true # the swatch follows on the rebuild
        else
          items = value.try(&.as_a?) || [] of JSON::Any
          inputs.each_with_index do |input, index|
            input.buffer.replace_all(items[index]?.try { |item| D::Properties.number(item).try(&.round(3).to_s) || item.to_json } || "")
          end
        end
        nil
      end
      hooks.editing = -> { controls.any?(&.[U::Interactive].state.focused?) }
    end
    read = -> do
      texts = inputs.map(&.buffer.text.strip)
      if texts.all?(&.empty?)
        nil
      else
        JSON::Any.new(texts.map_with_index do |text, index|
          next JSON::Any.new(nil) if partial && text.empty?
          number = text.to_f64? || raise D::Error.new("Enter a number for #{info.key}[#{index}]")
          JSON::Any.new(number)
        end)
      end
    end
    if on_commit
      controls.each do |ctrl|
        on_return(ctrl) do
          if parsed = read.call
            on_commit.call(parsed)
          end
        end
      end
    end
    read
  end

  # Edits an enum field by choosing one of its options (commits immediately when editing live).
  private def choice_control(row : Entity, info : D::Field, current : JSON::Any?, test_id : String,
                             *, on_commit : Proc(JSON::Any, Nil)? = nil,
                             extra_rows : Array(Entity)? = nil) : Proc(JSON::Any?)
    choice = current.try(&.as_s?)
    options = info.options || [] of String
    if extra_rows
      row << spacer
      holder, pills = wrapping_row(padding: 2_f32, gap: 4_f32)
      options.each do |option|
        pretty = option.gsub('_', ' ').split.map(&.capitalize).join(' ')
        pills << button(pretty, marked: option == choice, variant: :quiet, test_id: "#{test_id}:#{option}") do
          choice = option
          on_commit.try &.call(JSON::Any.new(option))
        end
      end
      extra_rows << holder
    else
      shown = label(current.try(&.as_s?) || "Unset", size: 12_f32)
      row << shown
      options.each do |option|
        row << button(option, marked: option == choice, variant: :quiet, test_id: "#{test_id}:#{option}") do
          choice = option
          shown << U::Caption.new(U::Label.new(option, @font, 12_f32, THEME.color(:foreground)))
          on_commit.try &.call(JSON::Any.new(option))
        end
      end
    end
    -> { choice.try { |value| JSON::Any.new(value) } }
  end

  # How a transform field shows *value*.
  private def transform_text(value : JSON::Any?) : String
    value.try { |given| D::Properties.number(given).try(&.round(5).to_s) } || ""
  end

  # *value* rounded to the nearest multiple of *step*, if one is set.
  private def stepped(value : Float64, step : Float64?) : Float64
    step ? (value / step).round * step : value
  end

  # How a field shows *value* in a text box.
  private def field_text(value : JSON::Any?) : String
    value.try { |given| given.raw.nil? ? "" : (given.as_s? || given.to_json) } || ""
  end

  # Lets a hierarchy row dropped on *zone* set an entity reference: the
  # block gets the dropped node's ID.
  private def reference_drop_zone(zone : Entity, &assign : String ->) : Nil
    zone << U::Bounds.new
    @reference_drops << {zone, assign}
  end

  # Lets a Project dock asset of *kind* dropped on *zone* set an asset
  # field: the block gets the asset's reference.
  private def asset_drop_zone(zone : Entity, kind : String, &assign : String ->) : Nil
    zone << U::Bounds.new
    @asset_drops << {zone, kind, assign}
  end

  # What dropping an asset of *kind* at window point *x*, *y* sets, if it
  # is over an asset field of that kind.
  private def asset_drop_at(x : Float32, y : Float32, kind : String) : Proc(String, Nil)?
    @asset_drops.each do |(zone, wanted, assign)|
      next unless wanted == kind
      rect = zone[U::Bounds]?.try(&.rect) || next
      return assign if rect.x <= x < rect.x + rect.width && rect.y <= y < rect.y + rect.height
    end
  end

  # How an asset field shows asset *reference*: its file name when the
  # project has it (an unnamed asset's reference is its GUID), else the
  # reference itself.
  private def asset_title(reference : String?) : String
    return "None" unless reference
    @project_session.try(&.database.entry?(reference)).try { |entry| File.basename(entry.path) } || reference
  end

  # A button that shows asset *reference* in the Project dock, when the
  # project has it.
  private def show_in_project(row : Entity, reference : String?, test_id : String) : Nil
    return unless reference && @project_session.try(&.database.entry?(reference))
    row << button("Show", variant: :quiet, test_id: test_id) { reveal_asset(reference) }
  end

  # A project-wide material search also includes mesh-only programs. Use
  # the resolved library for both the short list and the searchable picker.
  private def canvas_field?(type : String) : Bool
    !@project_session.nil? && type.in?(D::Standard2D::SpriteMaterial::ID, D::Standard2D::PostProcess::ID, D::Standard3D::SkyMaterial3D::ID, D::Standard3D::CameraMaterial3D::ID)
  end

  private def inspector_asset_ids(type, kind)
    ids = @registry.asset_ids(kind)
    canvas_field?(type) ? ids & @canvas_library.ids : ids
  end

  private def submit_property(property : E::Property, value : JSON::Any) : Nil
    if canvas_field?(property.component) && (reference = value.as_s?.try(&.presence)) && !@canvas_library.ids.includes?(reference)
      log("Choose a compiled Sprite or Post-Process material")
      @inspector_dirty = true
      return
    end
    viewport.cancel
    property.submit(value)
  end

  private def action_choices(section : Entity, id : String, info : D::Field, property : E::Property) : Nil
    return unless slot = info.event_slot
    if current_h = property.value.try(&.as_h?)
      if bound_id = current_h["id"]?.try(&.as_s?)
        bound_schema = @registry.actions(slot).find(&.id.==(bound_id))
        bound_name = bound_schema.try(&.label) || bound_id
        args_h = current_h["values"]?.try(&.as_h?)
        summary = if args_h && !args_h.empty?
                    args_h.map { |k, v| "#{k}=#{v.as_s? || v.to_json}" }.join(", ")
                  else
                    "no args"
                  end
        section << label("Bound: #{bound_name} (#{summary})", size: 11_f32)
      end
    end
    @registry.actions(slot).each do |action|
      title = action.label || action.id
      show_action_form(section, id, info, property, action) unless action.fields.empty?
      required = action.fields.select { |field| field.required? && field.default.nil? }
      if required.empty?
        section << button(title) do
          link = D::ActionLink(U::Event).new(action.id, action.version, D::Draft::Values.new)
          submit_property(property, link.to_value)
        end
      elsif required.size == 1 && (target = required.first).kind.entity?
        origin = document.override_origin(id)
        document.nodes.each do |node|
          reference = if origin
                        placement = origin[0]
                        if node.id == placement
                          document.override_origin(placement).not_nil![1]
                        elsif node.id.starts_with?("#{placement}/")
                          node.id[(placement.size + 1)..]
                        end
                      else
                        node.id
                      end
          next unless reference
          if expected = target.reference_type
            next unless document.component_types(node.id).any? { |type| @registry.component_type(type) == expected }
          end
          section << button("#{title} to #{node.name || node.id}") do
            link = D::ActionLink(U::Event).new(action.id, action.version, {target.key => JSON::Any.new(reference)})
            submit_property(property, link.to_value)
          end
        end
      end
    end
  end

  private def show_action_form(section : Entity, id : String, info : D::Field, property : E::Property, action : D::Schema) : Nil
    key = {id, property.component, info.key, action.id}
    suffix = "#{info.key}:#{action.id}"
    title = action.label || action.id
    if @action_form != key
      section << button("Configure #{title}", test_id: "configure-action:#{suffix}") do
        @action_form = key
        @inspector_dirty = true
      end
      return
    end
    current = property.value.try(&.as_h?)
    current = current.try(&.["values"]?.try(&.as_h?)) if current.try(&.["id"]?.try(&.as_s?)) == action.id
    readers = action.fields.to_h do |field|
      row = inline
      read = value_control(row, field, current.try(&.[field.key]?) || field.default, "action:#{suffix}", field.key, creating: true)
      section << row
      {field, read}
    end
    section << button("Bind #{title}", variant: :primary, test_id: "bind-action:#{suffix}") do
      values = D::Draft::Values.new
      readers.each do |field, read|
        if value = read.call
          values[field.key] = value
        elsif field.required? && field.default.nil?
          raise D::Error.new("Enter a value for #{field.key}")
        end
      end
      link = D::ActionLink(U::Event).new(action.id, action.version, values)
      submit_property(property, link.to_value)
      @action_form = nil
      @inspector_dirty = true
    end
  end

  private def entity_preset_actions : Array(U::MenuAction)
    actions = [] of U::MenuAction
    has_xform = @registry.schemas.any?(&.id.==(E::Transform::TYPE))
    return actions unless has_xform
    actions << menu_action("Empty Group") do
      create_preset_entity("group", "Group") { |_draft, _id| }
    end
    if @registry.schemas.any?(&.id.==("garnet.light3d"))
      actions << menu_action("Point Light") do
        create_preset_entity("light", "Point Light", pos: V.new(0_f32, 2.5_f32, 0_f32)) do |draft, id|
          draft.add_component(id, "garnet.light3d", {"kind" => JSON::Any.new("point"), "intensity" => JSON::Any.new(1.5), "range" => JSON::Any.new(10.0)})
        end
      end
      actions << menu_action("Directional Sun") do
        create_preset_entity("sun", "Sun Light", pos: V.new(0_f32, 10.0_f32, 0_f32)) do |draft, id|
          draft.add_component(id, "garnet.light3d", {"kind" => JSON::Any.new("directional"), "intensity" => JSON::Any.new(1.2)})
        end
      end
    end
    if @registry.schemas.any?(&.id.==("garnet.camera3d"))
      actions << menu_action("Camera 3D") do
        create_preset_entity("camera", "Camera 3D", pos: V.new(0_f32, 6.0_f32, 12.0_f32)) do |draft, id|
          draft.add_component(id, "garnet.camera3d", D::Draft::Values.new)
        end
      end
    end
    if @registry.schemas.any?(&.id.==("garnet.trigger_zone"))
      actions << menu_action("Trigger Zone") do
        create_preset_entity("trigger", "Trigger Zone", pos: V.new(0_f32, 0.5_f32, 0_f32)) do |draft, id|
          draft.add_component(id, "garnet.trigger_zone", D::Draft::Values.new)
        end
      end
    end
    actions
  end

  private def create_preset_entity(prefix : String, title : String, *, pos = V.new, &configure : D::Draft, String ->) : Nil
    parent = selection || document.nodes.first.id
    id = fresh_id(prefix)
    structure do |draft|
      draft.append(parent, id)
      draft.rename(id, title)
      draft.add_component(id, E::Transform::BINDING, E::Transform.new(position: pos))
      configure.call(draft, id)
    end
    select_node(id)
    log("Added #{title}")
  end

  private def all_placeables : Array(E::Placeable)
    items = @placeables.dup
    if @registry.schemas.any?(&.id.==("garnet.light3d")) && items.none?(&.id.==("builtin.point_light"))
      items << E::Placeable.new("builtin.point_light", "Point Light", "Lights & FX",
        ->(draft : D::Draft, id : String, pos : V, _yaw : Float32, _scale : Float32) {
          draft.append(document.nodes.first.id, id)
          draft.rename(id, "Point Light")
          draft.add_component(id, E::Transform::BINDING, E::Transform.new(position: pos + V.new(0_f32, 2.0_f32, 0_f32)))
          draft.add_component(id, "garnet.light3d", {"kind" => JSON::Any.new("point"), "intensity" => JSON::Any.new(1.5), "range" => JSON::Any.new(10.0)})
        }, accent: Garnet::Color.new(1.0_f32, 0.78_f32, 0.30_f32, 1_f32))
    end
    if @registry.schemas.any?(&.id.==("garnet.trigger_zone")) && items.none?(&.id.==("builtin.trigger_zone"))
      items << E::Placeable.new("builtin.trigger_zone", "Trigger Zone", "Triggers",
        ->(draft : D::Draft, id : String, pos : V, _yaw : Float32, _scale : Float32) {
          draft.append(document.nodes.first.id, id)
          draft.rename(id, "Trigger Zone")
          draft.add_component(id, E::Transform::BINDING, E::Transform.new(position: pos))
          draft.add_component(id, "garnet.trigger_zone", D::Draft::Values.new)
        }, accent: Garnet::Color.new(0.24_f32, 0.88_f32, 0.62_f32, 1_f32))
    end
    if session = @project_session
      session.database.entries("scene").sort_by(&.reference).each do |asset|
        next if asset.reference == session.active_id
        ref = asset.reference
        items << E::Placeable.new("scene:#{ref}", File.basename(asset.path, ".json"), "Scenes",
          ->(draft : D::Draft, id : String, pos : V, _yaw : Float32, _scale : Float32) {
            draft.instantiate(document.nodes.first.id, id, ref)
            if draft.component_types(id).includes?(E::Transform::TYPE) && (source = draft.override_origin(id))
              E::Transform::POSITION.each_with_index do |key, index|
                draft.set_override(id, source[1], E::Transform::TYPE, key, JSON::Any.new(pos[index].to_f64))
              end
            end
          }, accent: Garnet::Color.new(0.45_f32, 0.68_f32, 0.96_f32, 1_f32))
      end
    end
    items
  end

  private def build_palette : Nil
    @palette_dirty = false
    @palette.children.to_a.each &.kill!
    items = all_placeables
    if items.empty?
      @palette << label("No placeable props registered", muted: true)
      return
    end
    top = inline
    top << label("Search", muted: true, size: 12_f32)
    top << field(@palette_filter, "Filter palette", test_id: "palette-search")
    if active = @active_placeable
      top << label(viewport.tool.place? ? "Stamping: #{active.name}" : "Selected: #{active.name}", size: 12_f32)
    end
    @palette << top

    categories = ["All"] + items.map(&.category).uniq
    @palette_category = "All" unless categories.includes?(@palette_category)
    cats = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, padding: 2_f32, gap: 4_f32, shrink: 0_f32, wrap: true)))
    categories.each do |cat|
      cats << button(cat, marked: @palette_category == cat, variant: :quiet, test_id: "palette-cat:#{cat.downcase}") do
        @palette_category = cat
        @palette_dirty = true
      end
    end
    @palette << cats

    @palette_entries = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, gap: 6_f32, shrink: 0_f32)))
    query = @filtered_palette.downcase
    items.each do |item|
      next unless @palette_category == "All" || item.category == @palette_category
      next unless query.empty? || item.name.downcase.includes?(query) || item.category.downcase.includes?(query) || item.id.downcase.includes?(query)
      @palette_entries << palette_card(item)
    end
    @palette << @palette_entries
  end

  private def palette_card(item : E::Placeable) : Entity
    active = @active_placeable.try(&.id) == item.id && viewport.tool.place?
    card = U::Widgets.button(style: U::Style.new(
      layout: L::Style.new(width: L::Length.points(92_f32), height: L::Length.points(84_f32),
        padding: 4_f32, gap: 3_f32, align: :center, shrink: 0_f32), clip: true, rounded_clip: false))
    card << U::Semantics.new(:button, "Place #{item.name}", test_id: "palette:#{item.id}")
    card << U::CursorHint.new(:hand)
    card << U::BoxStyle.new(
      fill: active ? :accent : :background,
      radius: 5_f32,
      border: U::Border.new(active ? 2_f32 : 1_f32, active ? :primary : :border))

    thumb = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(78_f32),
      height: L::Length.points(50_f32), shrink: 0_f32), clip: true, rounded_clip: false))
    thumb << U::BoxStyle.new(fill: Garnet::Color.new(0.11_f32, 0.13_f32, 0.16_f32, 1_f32), radius: 3_f32)
    if tex = item.preview
      thumb << U::ContentPaint.new do |canvas, tw, th|
        aspect = tex.width.to_f32 / {tex.height, 1}.max.to_f32
        dw, dh = if aspect >= tw / th
                   {tw - 4_f32, (tw - 4_f32) / aspect}
                 else
                   {(th - 4_f32) * aspect, th - 4_f32}
                 end
        canvas.save do
          canvas.translate((tw - dw) * 0.5_f32, (th - dh) * 0.5_f32)
          canvas.draw_image(Garnet::Graphics::TextureRegion.new(tex), dw, dh)
        end
      end
    else
      swatch = item.accent || Garnet::Color.new(0.45_f32, 0.62_f32, 0.80_f32, 1_f32)
      thumb << U::ContentPaint.new do |canvas, tw, th|
        canvas.fill(Garnet::Vector::Path.circle(tw * 0.5_f32, th * 0.5_f32, 14_f32), swatch)
      end
    end
    card << thumb
    card << U::Widgets.label(U::Label.new(item.name, @font, 11_f32, THEME.color(:foreground)),
      U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))

    state = card[U::Interactive].state
    state.on(:click) do |event|
      event.defer do
        command do
          @active_placeable = item
          set_tool(:place)
          @palette_dirty = true
          log("Brush ready: #{item.name} — click in Scene to place (or drag onto Scene)")
        end
      end
    end
    state.on(:pointer_up) do |event|
      if point = viewport.drop_point(event.x, event.y)
        event.prevent_default
        event.defer { command { place_from_palette(item, point) } }
      end
    end
    card
  end

  private def stamp_active_placeable(point : V) : Nil
    return unless item = @active_placeable
    place_from_palette(item, point)
  end

  private def place_from_palette(item : E::Placeable, point : V) : Nil
    prefix = item.id.split(/[:.]/).last.gsub(/[^a-zA-Z0-9_-]/, "-")
    id = fresh_id(prefix)
    yaw = @place_random_yaw ? (@place_rng.rand * 360.0).to_f32 : 0.0_f32
    scale = @place_scale_jitter ? (0.85 + @place_rng.rand * 0.30).to_f32 : 1.0_f32
    structure do |draft|
      item.place.call(draft, id, point, yaw, scale)
    end
    select_node(id)
    log("Placed #{item.name} at (#{point.x.round(2)}, #{point.y.round(2)}, #{point.z.round(2)})")
  end

  @asset_folder = ""
  @asset_kind : String?
  @asset_grid = true
  @project_menus = [] of Entity
  @project_thumbnails = 0_u64
  @own_thumbnails : E::ThumbnailCache?

  # The asset browser: folders, a kind filter, and the assets of the open
  # folder (or every match while searching) as a thumbnail grid or a list.
  # The search box takes the library's query language
  # (`Content::AssetQuery`: words, `kind:`, `ext:`, `in:`, `uses:`,
  # `usedby:`, `is:`, `-` to negate), as the Assets mode does.
  private def build_project : Nil
    @project_entries.children.to_a.each &.kill!
    @project_menus.each &.kill!
    @project_menus.clear
    @project_thumbnails = project_thumbnails.revision
    if session = @project_session
      database = session.database
      query = @filtered_assets.strip
      entries = database.entries.sort_by(&.path)
      @project_entries << asset_toolbar(entries.map(&.kind).uniq.sort!)
      visible = if query.empty?
                  asset_folders(database).each do |folder|
                    @project_entries << button("▸ #{File.basename(folder)}", variant: :quiet, test_id: "asset-folder:#{folder}") do
                      @asset_folder = folder
                      build_project
                    end
                  end
                  entries.select { |asset| asset_dir(asset.path) == @asset_folder }
                else
                  asset_matches(database, query)
                end
      visible.select! { |asset| asset.kind == @asset_kind } if @asset_kind
      if @asset_grid
        grid = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, gap: 6_f32, shrink: 0_f32)))
        visible.each { |asset| grid << asset_tile(database, asset) }
        @project_entries << grid
      else
        visible.each do |asset|
          @project_entries << asset_row(asset.reference, File.basename(asset.path), asset.kind == "scene", kind: asset.kind)
        end
      end
    elsif sample = @sample_asset
      @project_entries << asset_row(sample[0], sample[1], true, test_id: "asset:#{sample[0].split('.').last}")
    end
  end

  # The assets matching search *query*, or none (and why) when the query
  # is not valid.
  private def asset_matches(database : Content::AssetDatabase, query : String) : Array(Content::AssetDatabase::Entry)
    database.find(query)
  rescue error : ArgumentError
    message = error.message || "Invalid search"
    @project_entries << label(message, muted: true, size: 12_f32).tap do |text|
      text << U::Semantics.new(:text, message, test_id: "asset-search-error")
    end
    [] of Content::AssetDatabase::Entry
  end

  # Searches the Project dock's assets for *query* (see `#build_project`),
  # as typing in its search box does.
  def asset_search(query : String) : Nil
    @asset_filter.buffer.replace_all(query)
  end

  # Asset thumbnails, made in the background and shared with the other
  # modes (`Context#thumbnails`).
  private def project_thumbnails : E::ThumbnailCache
    @mode_context.try(&.thumbnails) || (@own_thumbnails ||= E::ThumbnailCache.new(job_runner))
  end

  # Rebuilds the asset browser (and an inspected asset) when thumbnails
  # it waits for are ready.
  private def sync_thumbnails : Nil
    return if project_thumbnails.revision == @project_thumbnails
    build_project
    @inspector_dirty = true if @asset_selected
  end

  # The open folder's path, the kind filter and the grid/list switch.
  private def asset_toolbar(kinds : Array(String)) : Entity
    row = inline
    row << button("Assets", variant: :quiet, test_id: "asset-folder:") do
      @asset_folder = ""
      build_project
    end
    path = ""
    @asset_folder.split('/', remove_empty: true).each do |part|
      path = path.empty? ? part : "#{path}/#{part}"
      target = path
      row << label("/", muted: true, size: 12_f32)
      row << button(part, variant: :quiet, test_id: "asset-crumb:#{target}") do
        @asset_folder = target
        build_project
      end
    end
    row << spacer
    actions = [menu_action("All kinds") { @asset_kind = nil; build_project }]
    kinds.each { |kind| actions << menu_action(kind.capitalize) { @asset_kind = kind; build_project } }
    row << toolbar_menu(@asset_kind.try(&.capitalize) || "All kinds", "Asset kind", "asset-kind", actions, menus: @project_menus)
    row << button(@asset_grid ? "List" : "Grid", variant: :quiet, test_id: "asset-view") do
      @asset_grid = !@asset_grid
      build_project
    end
    row
  end

  # The folders directly inside the open folder.
  private def asset_folders(database : Content::AssetDatabase) : Array(String)
    prefix = @asset_folder.empty? ? "" : "#{@asset_folder}/"
    database.folders.select { |folder| folder.starts_with?(prefix) && !folder.lchop(prefix).includes?('/') }
  end

  private def asset_dir(path : String) : String
    dir = File.dirname(path)
    dir == "." ? "" : dir
  end

  private THUMBNAIL_SIZE = 56_f32

  private def asset_tile(database : Content::AssetDatabase, asset : Content::AssetDatabase::Entry) : Entity
    reference = asset.reference
    tile = button("", variant: :quiet, test_id: "asset:#{reference}") { inspect_asset(reference) }
    tile.delete(U::Caption)
    tile << tile[U::Style].with_layout(L::Style.new(width: L::Length.points(THUMBNAIL_SIZE + 22), padding: 4_f32,
      gap: 3_f32, align: :center, shrink: 0_f32))
    tile << thumbnail_picture(database, asset, THUMBNAIL_SIZE)
    caption = label(File.basename(asset.path), size: 11_f32)
    caption << caption[U::Style].with_layout(L::Style.new(width: L::Length.points(THUMBNAIL_SIZE + 14)))
    tile << caption
    tile << U::BoxStyle.new(fill: :accent, radius: 4_f32) if reference == @revealed_asset
    wire_asset_drag(tile, reference, asset.kind)
    tile
  end

  # *asset*'s thumbnail fitted in a *size* square, or its kind's initial
  # when its importer has none.
  private def thumbnail_picture(database : Content::AssetDatabase, asset : Content::AssetDatabase::Entry, size : Float32) : Entity
    style = U::Style.new(layout: L::Style.new(width: L::Length.points(size), height: L::Length.points(size), shrink: 0_f32))
    if texture = thumbnail(database, asset)
      scale = size / {texture.width, texture.height}.max
      w, h = texture.width * scale, texture.height * scale
      drawing = G::Drawing.record do |canvas|
        canvas.save do
          canvas.translate((size - w) / 2, (size - h) / 2)
          canvas.draw_image(G::TextureRegion.new(texture), w, h)
        end
        E::AudioThumbnail.paint_badge(canvas, size, size, asset.kind, asset.path)
      end
      picture = U::Widgets.picture(drawing, style)
      picture << U::Semantics.new(:image, "#{asset.reference} thumbnail", test_id: "thumbnail:#{asset.reference}")
      picture
    else
      placeholder = U::Widgets.panel(style.with_layout(L::Style.new(width: L::Length.points(size), height: L::Length.points(size),
        shrink: 0_f32, align: :center, justify: :center)))
      placeholder << U::BoxStyle.new(fill: :background, radius: 4_f32)
      placeholder << label(asset.kind[0]?.try(&.upcase.to_s) || "?", muted: true, size: 18_f32)
      placeholder
    end
  end

  # The thumbnail of *asset*, or nil while it is being made or when its
  # importer makes none (see `ThumbnailCache`).
  private def thumbnail(database : Content::AssetDatabase, asset : Content::AssetDatabase::Entry) : G::Texture?
    project_thumbnails.texture(database, asset.reference)
  end

  # The asset's import settings, from its importer's fields; a change
  # writes the sidecar and reimports.
  private def build_import_settings(session : E::ProjectSession, asset : Content::AssetDatabase::Entry) : Nil
    fields = session.database.importer?(asset.kind).try(&.settings_fields) || return
    return if fields.empty?
    section = component_section
    section << Garnet::Name.new("import-settings")
    section << label("Import Settings", size: 14_f32)
    reference = asset.reference
    fields.each do |setting|
      row = inline
      commit = ->(value : JSON::Any) { update_import_setting(reference, setting, value); nil }
      value_control(row, Workspace.import_field(setting), asset.settings[setting.key]? || setting.default,
        "import:#{reference}", setting.key, on_commit: commit)
      section << row
    end
    @inspector << section
  end

  # The inspector field that edits import setting *setting*.
  def self.import_field(setting : Content::SettingField) : D::Field
    kind = case setting.kind
           when :boolean          then D::FieldKind::Boolean
           when :number, :integer then D::FieldKind::Number
           when :choice           then D::FieldKind::Enum
           else                        D::FieldKind::Text
           end
    D::Field.new(setting.key, kind, false, setting.minimum, setting.maximum, default: setting.default,
      options: setting.options, label: setting.label)
  end

  # Sets one import setting of asset *reference* and reimports it.
  def update_import_setting(reference : String, setting : Content::SettingField, value : JSON::Any) : Nil
    session = @project_session || raise ArgumentError.new("Import settings need an open project")
    value = JSON::Any.new(value.as_f.round.to_i64) if setting.kind == :integer && value.as_f?
    settings = session.database.settings(reference).as_h.dup
    settings[setting.key] = value
    session.update_asset_settings(reference, JSON::Any.new(settings))
    log("Reimporting #{reference} with #{setting.key} = #{value.to_json}")
  rescue error : Content::AssetError | IO::Error
    report(error)
  end

  # Shows asset *reference* in the Project dock without changing the
  # selection: opens its folder, clears the search and kind filter, and
  # marks its tile.
  def reveal_asset(reference : String) : Nil
    session = @project_session || return
    entry = session.database.entry?(reference) || return
    @asset_folder = asset_dir(entry.path)
    @asset_kind = nil
    @revealed_asset = entry.reference
    @asset_filter.buffer.replace_all("")
    @filtered_assets = ""
    docks.select(:project)
    build_project
  end

  # Shows asset *id* in the inspector.
  def inspect_asset(id : String) : Nil
    select_node(nil)
    @show_settings = false
    @asset_selected = id
    @inspector_dirty = true
  end

  private def asset_row(id : String, name : String, scene : Bool, *, kind : String? = nil, test_id = "asset:#{id}") : Entity
    entry = button(name, test_id: test_id) { inspect_asset(id) }
    if kind
      entry.delete(U::Caption)
      entry << entry[U::Style].with_layout(L::Style.new(direction: :row, align: :center, padding: 4_f32,
        height: L::Length.points(27_f32), shrink: 0_f32))
      entry << label(name)
      entry << spacer
      entry << label(kind.capitalize, muted: true, size: 12_f32)
    end
    wire_asset_drag(entry, id, kind || (scene ? "scene" : ""))
    entry
  end

  # Dragging asset *reference* (of *kind*) out of the Project dock: onto
  # an inspector asset field of its kind sets the field; a scene dropped on
  # the Scene view is placed there.
  private def wire_asset_drag(entity : Entity, reference : String, kind : String) : Nil
    entity[U::Interactive].state.on(:pointer_up) do |event|
      if assign = asset_drop_at(event.x, event.y, kind)
        event.prevent_default
        event.defer { command { assign.call(reference) } }
      elsif kind == "scene" && (point = viewport.drop_point(event.x, event.y))
        event.prevent_default
        event.defer { command { place_asset(reference, point) } }
      end
    end
  end

  private def place_asset(asset : String, point : V) : Nil
    prefix = asset.split('.').last.gsub(/[^a-zA-Z0-9_-]/, "-")
    id = fresh_id(prefix)
    structure do |draft|
      draft.instantiate(document.nodes.first.id, id, asset)
      if draft.component_types(id).includes?(E::Transform::TYPE) && (source = draft.override_origin(id))
        E::Transform::POSITION.each_with_index do |key, index|
          draft.set_override(id, source[1], E::Transform::TYPE, key, JSON::Any.new(point[index].to_f64))
        end
      end
    end
    select_node(id)
    log("Placed #{asset}")
  end

  private def build_console : Nil
    @console_dirty = false
    @console.children.to_a.each &.kill!
    row = bar
    row << button("All", marked: !@errors_only) { @errors_only = false; @console_dirty = true }
    row << button("Errors", marked: @errors_only) { @errors_only = true; @console_dirty = true }
    row << button("Clear") { @log_buffer.clear; @console_dirty = true }
    @console << row
    @console_sequence = @log_buffer.sequence
    @log_buffer.entries.last(200).reverse_each do |entry|
      next if @errors_only && !entry.error?
      text = entry.source == "garnet.editor" ? entry.message : "#{entry.source}: #{entry.message}"
      if entry.error? && (id = entry.entity) && document.preview[id]?
        @console << button(text, test_id: "diagnostic") { select_node(id); docks.select(:inspector) }
      else
        @console << label(text, muted: !entry.error?)
      end
    end
  end

  private def log(text : String) : Nil
    @log.info { text }
    @console_dirty = true
  end

  # Writes the persisted workspace layout file immediately when `@layout_path` is set.
  def save_layout : Nil
    @layout_dirty_at = nil
    @last_layout_signature = current_layout_signature
    return unless path = @layout_path
    path = File.expand_path(path)
    Dir.mkdir_p(File.dirname(path))
    E.write_atomic(path) { |file| file.puts(layout_json.to_pretty_json) }
  rescue IO::Error
  end

  private def maybe_autosave_layout : Nil
    return unless @layout_path
    sig = current_layout_signature
    if @last_layout_signature.nil?
      @last_layout_signature = sig
      return
    end
    if sig != @last_layout_signature
      @last_layout_signature = sig
      @layout_dirty_at = Time.instant
    elsif (dirty_at = @layout_dirty_at) && (Time.instant - dirty_at) >= 400.milliseconds
      save_layout
    end
  end

  private def current_layout_signature : UInt64
    hasher = Crystal::Hasher.new
    hasher = docks.layout_signature.hash(hasher)
    hasher = code_layout_signature.hash(hasher)
    @plugins.modes.each do |info|
      hasher = info.id.hash(hasher)
      hasher = info.mode.layout_signature.hash(hasher)
    end
    hasher.result
  end

  private def code_layout_signature : UInt64
    left_ext = @code_workspace[U::SplitExtent]?.try(&.value)
    right_ext = @code_body[U::SplitExtent]?.try(&.value)
    left_collapsed = !@file_navigator.entity[U::Collapsed]?.nil?
    right_collapsed = !@code_side_panel.entity[U::Collapsed]?.nil?
    {left_ext, right_ext, left_collapsed, right_collapsed}.hash
  end

  # The saved layout: the docks, code and mode panel layouts, and the
  # viewport's snap, space and pivot settings.
  private def layout_json : JSON::Any
    fields = {
      "docks"       => dock_json(docks.snapshot),
      "code_layout" => code_layout_json,
      "snap"        => JSON.parse(viewport.snap_settings.to_json),
      "space"       => JSON::Any.new(viewport.space.to_s.downcase),
      "pivot"       => JSON::Any.new(viewport.pivot.to_s.downcase),
      "session"     => session_json,
      "visibility"  => visibility_json,
    }
    modes = modes_layout_json
    fields["modes_layout"] = modes unless modes.as_h.empty?
    JSON::Any.new(fields)
  end

  private def code_layout_json : JSON::Any
    fields = {
      "left_collapsed"  => JSON::Any.new(!@file_navigator.entity[U::Collapsed]?.nil?),
      "right_collapsed" => JSON::Any.new(!@code_side_panel.entity[U::Collapsed]?.nil?),
    }
    if ext = @code_workspace[U::SplitExtent]?.try(&.value)
      fields["left_extent"] = JSON::Any.new(ext.to_f64)
    end
    if ext = @code_body[U::SplitExtent]?.try(&.value)
      fields["right_extent"] = JSON::Any.new(ext.to_f64)
    end
    JSON::Any.new(fields)
  end

  private def modes_layout_json : JSON::Any
    saved = {} of String => JSON::Any
    @pending_modes_layout.each { |id, value| saved[id] = value }
    @plugins.modes.each do |info|
      if state = info.mode.layout_state
        saved[info.id] = state
      end
    end
    JSON::Any.new(saved)
  end

  private def restore_code_layout(layout : JSON::Any) : Nil
    return unless code = layout["code_layout"]?.try(&.as_h?)
    if ext = code["left_extent"]?.try(&.as_f?).try(&.to_f32)
      @code_workspace.delete(U::Amount) if @code_workspace[U::Amount]?
      @code_workspace << U::SplitExtent.new(ext) if ext.finite? && ext >= 0_f32
    end
    if ext = code["right_extent"]?.try(&.as_f?).try(&.to_f32)
      @code_body.delete(U::Amount) if @code_body[U::Amount]?
      @code_body << U::SplitExtent.new(ext) if ext.finite? && ext >= 0_f32
    end
    unless (collapsed = code["left_collapsed"]?.try(&.as_bool?)).nil?
      files = @file_navigator.entity
      collapsed ? (files << U::Collapsed.new) : files.delete(U::Collapsed)
    end
    unless (collapsed = code["right_collapsed"]?.try(&.as_bool?)).nil?
      @code_pane.set_side_panel_open(!collapsed)
    end
  end

  private def restore_modes_layout(layout : JSON::Any) : Nil
    return unless modes = layout["modes_layout"]?.try(&.as_h?)
    modes.each do |id, state|
      if @mode_context && (info = @plugins.mode?(id))
        info.mode.restore_layout_state(state)
      else
        @pending_modes_layout[id] = state
      end
    end
  end

  def dock_json(state : U::DockState) : JSON::Any
    case state
    when U::DockStackState
      JSON::Any.new({"panels" => JSON::Any.new(state.panels.to_a.map { |id| JSON::Any.new(id.to_s) }),
                     "active" => JSON::Any.new(state.active.to_s), "collapsed" => JSON::Any.new(state.collapsed?)})
    when U::DockSplitState
      fields = {
        "first"    => dock_json(state.first),
        "second"   => dock_json(state.second),
        "vertical" => JSON::Any.new(state.vertical?),
      }
      if ratio = state.ratio
        fields["ratio"] = JSON::Any.new(ratio.to_f64)
      end
      if extent = state.extent
        fields["extent"] = JSON::Any.new(extent.to_f64)
      end
      unless state.priority.none?
        fields["priority"] = JSON::Any.new(state.priority.to_s.downcase)
      end
      JSON::Any.new(fields)
    else
      raise ArgumentError.new("Unknown dock layout")
    end
  end

  private def restore_layout : Nil
    if (path = @layout_path) && File.exists?(path)
      layout = JSON.parse(File.read(path))
      # Layouts written before the snap settings hold just the docks.
      docks_json = layout["docks"]? || layout
      if layout["docks"]?
        restore_tool_settings(layout)
        restore_visibility(layout)
        restore_code_layout(layout)
        restore_modes_layout(layout)
      end
      state = read_dock(docks_json)
      added = (PANELS + @plugin_views.keys) - layout_panels(state)
      docks.restore(add_docks(state, added))
      # Always open Scenes on the Scene viewport rather than a stale Game tab
      # saved from an earlier preview session.
      docks.select(:scene) if viewport.game.nil?
    end
  rescue error : ArgumentError | JSON::ParseException | KeyError | TypeCastError | IO::Error
    docks.restore(default_layout)
    log("Restored the default dock layout")
  end

  private def restore_tool_settings(layout : JSON::Any) : Nil
    layout["snap"]?.try { |snap| viewport.snap_settings = E::SnapSettings.from_json(snap.to_json) }
    layout["space"]?.try(&.as_s?).try { |name| E::TransformSpace.parse?(name).try { |value| viewport.space = value } }
    layout["pivot"]?.try(&.as_s?).try { |name| E::PivotMode.parse?(name).try { |value| viewport.pivot = value } }
  rescue error : JSON::SerializableError | ArgumentError
    log("Ignored the saved snap settings: #{error.message}")
  end

  private def layout_panels(state : U::DockState) : Array(Symbol)
    case state
    when U::DockStackState then state.panels.to_a
    when U::DockSplitState then layout_panels(state.first) + layout_panels(state.second)
    else                        [] of Symbol
    end
  end

  private def add_docks(state : U::DockState, added : Array(Symbol)) : U::DockState
    return state if added.empty?
    case state
    when U::DockStackState
      return state unless state.panels.includes?(:project)
      U::DockStackState.new(state.panels.to_a + added, state.active, collapsed: state.collapsed?)
    when U::DockSplitState
      U::DockSplitState.new(add_docks(state.first, added), add_docks(state.second, added), state.ratio,
        vertical: state.vertical?, priority: state.priority, extent: state.extent)
    else
      state
    end
  end

  def read_dock(state : JSON::Any, depth = 0, ids = PANELS + @plugin_views.keys) : U::DockState
    raise ArgumentError.new("Dock layout too deep") if depth > 12
    if panels = state["panels"]?
      U::DockStackState.new(panels.as_a.map { |value| panel_id(value.as_s, ids) }, panel_id(state["active"].as_s, ids),
        collapsed: state["collapsed"]?.try(&.as_bool) || false)
    else
      ratio = state["ratio"]?.try(&.as_f?).try(&.to_f32)
      extent = state["extent"]?.try(&.as_f?).try(&.to_f32)
      priority = case state["priority"]?.try(&.as_s?)
                 when "first"  then U::SplitPriority::First
                 when "second" then U::SplitPriority::Second
                 else               U::SplitPriority::None
                 end
      U::DockSplitState.new(read_dock(state["first"], depth + 1, ids), read_dock(state["second"], depth + 1, ids),
        ratio, vertical: state["vertical"].as_bool, priority: priority, extent: extent)
    end
  end

  private def panel_id(name : String, ids) : Symbol
    ids.find { |id| id.to_s == name } || raise ArgumentError.new("Unknown panel #{name}")
  end
end

require "./mcp_tools"
require "./attention"
require "./style"
require "./workbench"
require "./inspector_fields"
require "./preview_runtime"
require "./prefab_view"
require "./editor_session"
require "./code_tools"
require "./multi_scene"
require "./workspace_hierarchy"
require "./workspace_tabs"
require "./reference_picker"
require "./workspace_asset_drag"
require "./material_view"
require "./profile_sessions"
require "./document_target"
require "./assets_mode"
require "./materials_mode"
require "./animation_mode"
require "./ui_builder"
require "./profiler_mode"
require "./transaction_view"
require "./jobs_view"
require "./sandbox_view"

{% if Garnet.has_constant?(:Audio) %}
  require "./sound_mode"
{% end %}
