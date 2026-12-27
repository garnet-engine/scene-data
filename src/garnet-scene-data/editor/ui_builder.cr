require "./ui_canvas"
require "./animation_inspector"

module Garnet::Editor
  @[Mode(id: "ui", title: "UI Builder", order: 19)]
  class UIBuilder < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias H = AnimationInspector
    private PANELS  = [:library, :canvas, :inspector]
    private DEVICES = {"Desktop" => {960, 540}, "Phone" => {390, 844}, "Tablet" => {1024, 768}, "HD" => {1920, 1080}}
    getter active_reference : String?
    getter selected : String?
    @pending : String?
    @docks : U::DockLayout?
    @pending_layout : JSON::Any?
    @previous_layout : U::DockState?
    @seen : UInt64?
    @mounted : UInt64?
    @theme = U::Theme.dark
    @device = "Desktop"
    @sample_model : String?
    @samples = {} of String => String
    @clipboard : JSON::Any?
    @notice = ""
    @collapsed = Set(String).new
    @error = false
    @field_commits = {} of U::Interaction => Proc(Nil)
    @invalid_field = false
    @library : Entity
    @properties : Entity
    @tools : Entity = H.row(wrap: true)
    @footer : Entity = H.row
    getter canvas : UICanvas
    getter comparison : UICanvas
    @compare : String?
    @rotated = false
    @density = 1_f32

    def initialize
      @library = scroll
      @properties = scroll
      pick = ->(id : String, modifiers : Garnet::Input::Modifiers) { select_node(id, modifiers) }
      @canvas = UICanvas.new(pick, ->(id : String, values : Hash(String, JSON::Any)) {
        if @local_size
          patch_variant(id, "sizes", @device.downcase, values)
        else
          edit({op: "set_style", id: id, values: values})
        end
      })
      @canvases = [@canvas]
      (DEVICES.size - 1).times do |index|
        reference = UICanvas.new(pick, ->(_id : String, _values : Hash(String, JSON::Any)) { nil }, reference: true)
        if index > 0
          reference.entity << U::Semantics.new(:image, "UI reference #{index + 1}", test_id: "ui-comparison-#{index + 1}")
        end
        @canvases << reference
      end
      @comparison = @canvases[1]
    end

    def setup : Nil
      %w[ui theme].each do |kind|
        context.contributions.open_with(kind, "Open in UI Builder") do |ref|
          context.switch_mode("ui") if open_asset(ref)
        end
      end
      context.commands.register("ui.trace", "Trace preview input", category: "UI Builder", mode: "ui", enabled: -> { current.try(&.document).as?(UIDocument).try(&.kind) == "ui" }) { toggle_trace }
      context.commands.register("ui.flow", "Toggle screen flow", category: "UI Builder", mode: "ui") { toggle_flow }
      context.commands.register("ui.motion", "Toggle widget animation", category: "UI Builder", mode: "ui") { toggle_motion }
      context.commands.register("ui.place_world_panel", "Place screen on selected scene node", category: "UI Builder", mode: "ui",
        enabled: -> { world_panel_available? }) { place_world_panel }
      context.commands.register("ui.next_screen", "Next UI screen", category: "UI Builder", mode: "ui") { next_screen }
      context.commands.register("ui.reload_locales", "Reload UI languages", category: "UI Builder", mode: "ui") { reload_locales }
      context.commands.register("ui.compare_directions", "Compare writing directions", category: "UI Builder", mode: "ui") { compare_directions }
      context.commands.register("ui.review", "Review UI issues", category: "UI Builder", mode: "ui") { show_issues }
      context.commands.register("ui.new", "New UI screen", category: "UI Builder", mode: "ui") { create("ui") }
      context.commands.register("ui.theme", "New UI theme", category: "UI Builder", mode: "ui") { create("theme") }
      context.commands.register("ui.reset_layout", "Reset UI Builder layout", category: "UI Builder", mode: "ui") { arrange_panels(default_panels) }
      context.commands.register("ui.stack_panels", "Stack panels as tabs", category: "UI Builder", mode: "ui") do
        if @docks.try(&.groups.size) == 1
          @docks.try(&.select(:canvas))
        else
          arrange_panels(U::DockStackState.new(PANELS, :canvas))
        end
      end
      context.commands.register("ui.previous_layout", "Restore previous panel layout", category: "UI Builder", mode: "ui",
        enabled: -> { !!@previous_layout }) { @previous_layout.try { |state| arrange_panels(state) } }
      {:library => "Hierarchy", :canvas => "Canvas", :inspector => "Inspector"}.each do |id, title|
        context.commands.register("ui.show_#{title.downcase}", "Show #{title}", category: "UI Builder", mode: "ui") do
          @docks.try(&.select(id))
        end
      end
    end

    private def default_panels
      left, stage, right = PANELS.map { |id| U::DockStackState.new([id], id) }
      U::DockSplitState.new(left, U::DockSplitState.new(stage, right, 0.70_f32), 0.21_f32)
    end

    # Keep device insets and document undo independent of panel changes.
    private def arrange_panels(state)
      docks = @docks || return
      previous = docks.snapshot
      return if context.workspace.dock_json(previous) == context.workspace.dock_json(state)
      docks.restore(state)
      @previous_layout = previous
    end

    private def scroll
      U::Widgets.scroll_view(L::Style.new(grow: 1_f32, basis: 0_f32, min_width: 0_f32, min_height: 0_f32,
        direction: :column, padding: 9_f32, gap: 6_f32))
    end

    def view : Entity
      @docks.try { |existing| return existing.entity }
      center = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, gap: 6_f32, padding: 6_f32)))
      center << @tools
      center << @recovery_panel
      center << @review_panel
      center << @inset_panel
      center << (@canvas_pair = canvas_grid)
      center << @flow_panel
      center << @motion_panel
      center << @footer
      panels = [
        U::DockPanel.new(:library, U::Label.new("Hierarchy", context.font, 14_f32), @library),
        U::DockPanel.new(:canvas, U::Label.new("Canvas", context.font, 14_f32), center),
        U::DockPanel.new(:inspector, U::Label.new("Inspector", context.font, 14_f32), @properties),
      ]
      docks = U::DockLayout.new(panels, underlined_tabs: true,
        collapsible_panels: [:library, :inspector], hide_collapsed_sidebars: true)
      docks.restore(default_panels)
      @docks = docks
      @pending_layout.try { |state| restore_layout_state(state) }
      docks.entity << U::Semantics.new(:navigation, "UI Builder", test_id: "ui-builder")
      docks.entity
    end

    def layout_state : JSON::Any?
      docks = @docks || return @pending_layout
      state = context.workspace.dock_json(docks.snapshot)
      state.as_h["device_pixels"] = JSON.parse(@device_pixels.to_json) unless @device_pixels.empty?
      state.as_h["rotated_insets"] = JSON.parse(@rotated_edges.to_json) unless @rotated_edges.empty?
      state.as_h["device_insets"] = JSON.parse(@device_edges.to_json) unless @device_edges.empty?
      state
    end

    def layout_signature : UInt64
      {@docks.try(&.layout_signature), @device_edges, @rotated_edges, @device_pixels}.hash
    end

    def restore_layout_state(state : JSON::Any) : Nil
      if docks = @docks
        docks.restore(context.workspace.read_dock(state, ids: PANELS))
        @previous_layout = nil
        restore_insets(state)
        @pending_layout = nil
      else
        @pending_layout = state
      end
    rescue error
      context.report(error)
    end

    def deactivated : Nil
      clear_pixel_review
      @style_drag = nil
      close_review_menu
      flush_field
      checkpoint
      @canvases.each(&.close)
      @mounted = nil
    end

    def activated : Nil
      @seen = nil
      refresh
    end

    private def world_panel_available? : Bool
      context.workbench? && !!context.registry.schema?("garnet.world_ui3d") &&
        context.selection.size == 1 && current.try(&.document).as?(UIDocument).try(&.kind) == "ui"
    end

    private def place_world_panel : Nil
      flush_field
      return if @invalid_field || !world_panel_available?
      node = context.selection.first
      type = "garnet.world_ui3d"
      screen = JSON::Any.new(@active_reference || return)
      doc = context.document
      operation = if doc.component_types(node).includes?(type)
                    SceneData::Operation.set(node, type, "screen", screen)
                  else
                    SceneData::Operation.add_component(node, type, {"screen" => screen})
                  end
      doc.apply(operation)
      context.switch_mode("scenes")
      context.log("Placed #{@active_reference} on #{node}")
    rescue error
      problem(error)
    end

    private def next_screen : Nil
      database = context.session.try(&.database) || return
      screens = database.entries("ui").map(&.reference).sort!
      return if screens.empty?
      index = screens.index(@active_reference) || -1
      open_asset(screens[(index + 1) % screens.size])
    end

    def open_asset(reference : String) : Bool
      flush_field
      checkpoint
      session = context.session || return false
      entry = session.database.entry?(reference) || return false
      return false unless entry.kind.in?("ui", "theme")
      file = session.document(entry.reference)
      @flow_open = false
      @flow_id = nil
      @component = nil
      @screen_layers = @picked_descendant = nil
      @reveal_layer = false
      @layer_target = nil
      close_component_project
      @link_transaction = nil
      @active_reference = file.reference
      @reading_page = 0
      reset_layer_history
      @selected = file.document.tree["root"]?.try(&.["id"].as_s)
      @canvas.fit
      @state = "normal"
      @tokens = nil
      reset_scenarios
      @collapsed.clear
      @locked.clear
      @multi.clear
      @list = nil
      @library_key = nil
      @canvas.toggle_test if @canvas.testing?
      @mounted = @seen = nil
      note("")
      @field_inputs.clear
      @field_commits.clear
      open_recovery(session, entry, file)
      true
    rescue error
      problem(error)
      false
    end

    def create(kind : String, name : String = "") : String?
      session = context.session || return
      raise ArgumentError.new("Wait for asset import") if session.refreshing? || @pending
      base = name.strip.presence || (kind == "ui" ? "screen" : "theme")
      raise ArgumentError.new("Use letters, numbers, _ or -") unless base.matches?(/\A[a-zA-Z0-9_-]+\z/)
      raise ArgumentError.new("Unknown asset type") unless kind.in?("ui", "theme")
      index = 1
      loop do
        stem = index == 1 ? base : "#{base}_#{index}"
        path = "ui/#{stem}.#{kind}.json"
        id = "#{kind}.#{stem}"
        unless File.exists?(File.join(session.database.root, path)) || session.database.entry?(id)
          session.create_document(id, kind, path)
          @pending = id
          note("Importing #{stem}…")
          return id
        end
        index += 1
      end
    rescue error
      problem(error)
      nil
    end

    private def current : EditableFile?
      ref = @active_reference || return
      context.session.try(&.open_document?(ref))
    end

    private def flush_field
      # The router can restore a rebuilt field by FocusId without emitting
      # another focus event. Use the live interaction for Enter and Save.
      @field_commits.each do |state, commit|
        return commit.call if state.focused?
      end
      nil
    end

    def save : Bool
      flush_field
      return true if @invalid_field
      if file = current
        file.save
        checkpoint
        note("Saved #{File.basename(file.path)}")
      end
      true
    rescue error
      checkpoint
      problem(error)
      true
    end

    def history(undo : Bool) : Bool
      if file = current
        replay_layer_edit(file.document, undo)
        note("")
      end
      true
    end

    def history_document : String?
      current.try(&.reference)
    end

    def history_state : {Bool, Bool}?
      doc = current.try(&.document)
      {doc.try(&.can_undo?) || false, doc.try(&.can_redo?) || false}
    end

    def mode_state : JSON::Any
      file = current
      ids = @multi.size > 1 ? @multi.to_a : [@selected].compact
      JSON.parse({document: file.try(&.reference), kind: file.try(&.kind), revision: file.try(&.asset_document.revision),
                  component: @component, ids: ids, primary: @selected, descendant: @picked_descendant, device: @device}.to_json)
    end

    def attachment_sources : Array(AttachmentSource)
      [AttachmentSource.new(:file) { attachment(false) }, AttachmentSource.new(:selection) { attachment(true) }]
    end

    private def attachment(selection)
      file = current || raise ArgumentError.new("Open a UI asset first")
      parts = [file.reference]
      value = file.document.tree
      if selection
        root = working_tree(value)["root"]? || raise ArgumentError.new("Open a UI screen first")
        node = UIDocument.find(root, @selected) || raise ArgumentError.new("Select a widget first")
        parts << (@component ? "@component" : "@screen") if @multi.size > 1
        @component.try { |name| parts << name }
        parts << node["id"].as_s
        value = if @multi.size > 1
                  parts.concat(@multi.reject { |id| id == @selected })
                  widgets = @multi.map { |id| UIDocument.find(root, id) || raise ArgumentError.new("Selection has changed") }
                  JSON.parse({widgets: widgets, primary: @selected}.to_json)
                else
                  node
                end
      end
      label = selection && @multi.size > 1 ? "#{@multi.size} widgets" : parts.last
      ModeAttachment.new(label, value.to_json, source_path: file.path, target: ModeAttachment.link("ui", parts))
    end

    def reveal_reference(parts : Array(String)) : Bool
      return false if parts.empty?
      return open_asset(parts.first) if parts.size == 1
      component, ids = layer_reference(parts) || return false
      return false unless references_exist?(parts.first, component, ids)
      return false unless open_asset(parts.first)
      open_source(component) if component
      select_node(ids.first)
      @multi = ids.to_set if ids.size > 1
      true
    rescue SceneData::Error | IO::Error
      false
    end

    # Two and three parts are existing single-widget references. Multi-layer
    # links identify the editing scope explicitly and put the primary first.
    private def layer_reference(parts)
      case parts.size
      when 2 then {nil, [parts.last]}
      when 3 then {parts[1], [parts.last]}
      else
        case parts[1]
        when "@screen"    then {nil, parts.skip(2)}
        when "@component" then {parts[2], parts.skip(3)} if parts.size >= 5
        end
      end
    end

    private def references_exist?(ref, component, ids)
      session = context.session || return false
      return false unless session.database.entry?(ref).try(&.kind) == "ui"
      data = session.document(ref).document.tree
      if component
        data = data["components"]?.try(&.[component]?) || return false
      end
      ids.all? { |id| UIDocument.find(data["root"], id) }
    end

    private def edit(operation) : Nil
      file = current || return
      op = JSON.parse(operation.to_json)
      if op["op"].as_s == "set_style" && @multi.size > 1 && op["id"].as_s == @selected
        ops = @multi.map { |id| JSON::Any.new(op.as_h.merge({"id" => JSON::Any.new(id)})) }
        apply_edits(file, ops)
      else
        apply_edits(file, [op])
      end
      note("")
    rescue error
      problem(error)
    end

    private def apply_edits(file, ops)
      ops.each do |op|
        %w[id parent].each do |key|
          if (id = op[key]?.try(&.as_s)) && @locked.includes?(id)
            raise ArgumentError.new("Unlock #{id} to edit it")
          end
        end
      end
      revision = file.document.revision
      if component = @component
        source = file.document.tree
        UIComponentLinks.new(source).edit(component, ops)
        replace_screen(file, source)
      else
        file.document.apply_json(ops)
      end
      remember_layer_edit(file.document, revision)
    end

    private def problem(error)
      context.report(error)
      note(error.message || "Edit failed", true)
    end

    private def note(message, error = false) : Nil
      @notice = message
      @invalid_field = false unless error
      @error = error
      @seen = nil
    end

    @auto_database : UInt64?

    private def choose_asset(session)
      if session && !session.refreshing?
        if ref = @pending
          @pending = nil
          source = @copy_source
          @copy_source = nil
          if open_asset(ref)
            if source && (copy = current.as?(AssetFile))
              restore_draft(copy, source)
            end
          else
            note("Could not import #{ref}", true)
          end
        elsif @auto_database != session.database.object_id && !current && (first = session.database.entries("ui").first? || session.database.entries("theme").first?)
          @auto_database = session.database.object_id
          open_asset(first.reference)
        end
      end
    end

    private def inspector_key(stamp, file)
      # Tab or a pointer click can change D-pad reachability without editing
      # the document, firing an action or recording a trace.
      focus_issues = @canvas.issues.hash if @canvas.testing? && @canvas.focus_map?
      reading = @canvas.frame.try(&.accessibility.hash) if reading_order_open? && @canvas.testing?
      {stamp, @selected, @device, @canvas.testing?, @canvas.guides?, @canvas.focus_map?, focus_issues, reading,
       file.try(&.dirty?), @canvas.action, @canvas.trace.try(&.revision)}.hash
    end

    private def preview_environment(doc, database)
      {doc.try(&.object_id), database.try(&.object_id), locale_settings, @samples, @scenario, @compare_scenario, @component, @device, @state, @state == "normal" ? nil : @selected, @compare, @device_grid, @density, @rotated, @device_edges, @rotated_edges, @device_pixels, @canvas.safe_area?, @canvas.testing?, @canvas.text_percent, @canvas.expanded_text?, @canvas.reduced_motion?}.hash
    end

    def refresh : Nil
      finish_layer_reveal
      sync_pixel_review
      session = context.session
      database = session.try(&.database)
      choose_asset(session)
      checkpoint_if_due
      sync_locales(database)
      sync_flow_selection
      @canvas.advance
      advance_motion
      file = current
      doc = file.try(&.document)
      synchronize_model(doc.as?(UIDocument).try(&.model_name))
      env = preview_environment(doc, database)
      stamp = {env, doc.try(&.revision)}.hash
      @canvas.replay_step if @mounted == stamp
      key = inspector_key(stamp, file)
      if key == @seen
        preview_drag(doc)
        return
      end
      @style_drag = nil
      @seen = key
      data = doc.try { |document| working_tree(document.tree) }
      screen = data.try(&.["root"]?)
      if screen && !UIDocument.find(screen, @selected)
        @multi.clear
        @selected = screen["id"].as_s
        @seen = inspector_key(stamp, file)
      end
      sync_preview_selection
      @field_commits.clear
      @field_inputs.clear
      [@properties, @tools, @footer].each { |slot| slot.children.to_a.each &.kill! }
      if stamp != @mounted
        @mounted = stamp
        preview(data) unless update_widget(doc, env)
        @environment = env
        @revision = doc.try(&.revision)
      end
      reveal_selection
      refresh_library(database, screen, file)
      toolbar(file, screen, {doc.try(&.object_id), doc.try(&.revision), @component})
      review_controls
      inset_controls
      @motion_inspector = @motion_inspected = nil
      if screen && data
        inspector(screen, data)
      elsif data
        clear_pixel_review
        theme_inspector(data)
      else
        clear_pixel_review
        @properties << H.flex_label(context.font, "Select a widget", color: H::MUTED)
      end
      motion_panel(screen)
      recovery_controls(file, screen)
      status(file)
      context.workspace.refresh_toolbar
    rescue error
      @notice = error.message || "Preview unavailable"
      @error = true
      @footer.children.to_a.each &.kill!
      status(current)
      context.report(error)
    end

    @environment : UInt64?
    @revision : UInt64?

    private def update_widget(doc, env)
      return false if @component || @environment != env
      return false unless doc.is_a?(UIDocument)
      return false unless @revision == doc.revision.to_i64 - 1
      patch = doc.preview_patch || return false
      patch_previews(*patch)
    end

    private def patch_previews(id, change)
      return false if @canvas.preview_data.try(&.item_fields.has_key?(id))
      preview_views.all? { |_, canvas| canvas.patch_widget(id, change, @theme) }
    end

    private def refresh_library(database, screen, file)
      structure = file.try(&.document.as?(UIDocument)).try(&.structure_revision)
      key = {database.try(&.object_id), @active_reference, @component, structure, file.try(&.dirty?), @group, @search,
             @layers_filter, @collapsed, @selected, @multi, @locked}.hash
      return if @library_key == key
      @layer_scroll = @restored_scroll || @list.try(&.[U::Scroll].position.offset) || 0_f32
      @restored_scroll = nil
      @list = nil
      @library.children.to_a.each(&.kill!)
      library(database, screen)
      @library_key = key
    end

    private def forced_paint_state
      @state unless @canvas.testing? || @state == "normal"
    end

    private def preview(data)
      theme = U::Theme.dark
      if data && data["root"]?
        if ref = data["theme"]?.try(&.as_s?)
          session = context.session || raise ArgumentError.new("Open a project")
          raise ArgumentError.new("Missing theme #{ref}") unless session.database.entry?(ref).try(&.kind) == "theme"
          theme = U::ThemeAsset.from_any(session.document(ref).document.tree).to_theme
        end
      elsif data
        theme = U::ThemeAsset.from_any(data).to_theme
        data = JSON.parse({schema: U::Declarative::SCHEMA, root: {type: "column", id: "sample",
                                                                  style: {width: "100%", height: "100%", padding: 40, gap: "md", background: "background"}, children: [
                                                                    {id: "title", type: "label", text: "Theme preview", style: {font_size: 24}},
                                                                    {id: "hint", type: "label", text: "Secondary text", style: {foreground: "muted"}},
                                                                    {id: "button", type: "button", text: "Continue", style: {background: "primary", foreground: "primary_foreground", radius: "md", padding: 12}},
                                                                  ]}}.to_json)
      end
      @theme = theme
      @canvas.forced_state = forced_paint_state
      data = template_preview(data)
      schema = U::Declarative::ModelSchema.find(data.try(&.["model"]?).try(&.as_s))
      @canvas.pixel_scale = @density
      @canvas.device_insets = preview_insets(@device, true)
      shared = scenario_data(schema, @scenario).merge(@samples)
      @canvas.mount(data, theme, context, shared, @device, @catalogs, @locale, @locale_direction)
      mount_references(data, theme, schema, shared)
    rescue error
      @canvases.skip(1).each(&.close)
      @canvas.mount(nil, U::Theme.dark, context, @samples, @device)
      @notice = error.message || "Preview unavailable"
      @error = true
      context.report(error)
    end
  end
end

require "./ui_devices"
require "./ui_device_grid"
require "./ui_panels"
require "./ui_recovery"

require "./ui_library"
require "./ui_layer_drag"
require "./ui_numeric_drag"
require "./ui_arrange"
require "./ui_inspector"
require "./ui_image"
require "./ui_components"

require "./ui_audit"
require "./ui_reading_order"
require "./ui_baselines"
require "./ui_pixels"
require "./ui_locales"
require "./ui_styles"
require "./ui_routes"
require "./ui_flow"
require "./ui_trace"
require "./ui_playthrough"

require "./ui_bindings"

require "./ui_motion"
