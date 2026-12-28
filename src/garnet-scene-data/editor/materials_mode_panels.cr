module Garnet::Editor
  class MaterialsMode
    @search_field : U::TextField? = nil
    @search_field_rev = 0_u64
    @library_list : Entity? = nil

    private def rebuild_assets_panel : Nil
      panel = @assets_panel || return
      ensure_library_chrome(panel)
      sync_search_input
      list = @library_list || return
      clear_children(list)
      session = context.session
      unless session
        list << make_label("Open a project to browse materials", size: 12_f32, muted: true)
        return
      end
      needle = @search_query.strip.downcase
      sections = [
        {"Materials", D::MaterialAssets::KIND},
        {"Material Graphs", D::MaterialGraphDocument::KIND},
        {"Material Functions", D::MaterialFunctionDocument::KIND},
        {"Shaders (.slang)", D::ShaderDocument::KIND},
      ]
      any_shown = false
      sections.each do |title, kind|
        entries = session.database.entries(kind).select do |entry|
          needle.empty? || entry.reference.downcase.includes?(needle) || entry.path.downcase.includes?(needle)
        end
        next if entries.empty?
        any_shown = true
        list << make_label("#{title} (#{entries.size})", size: 11_f32, muted: true)
        entries.each { |entry| list << make_library_row(session, entry) }
      end
      list << make_label("No matching assets", size: 12_f32, muted: true) unless any_shown
    end

    private def ensure_library_chrome(panel : Entity) : Nil
      return if @library_list
      panel << AnimationInspector.library_heading(context.font, "Materials & Shaders")
      search = U::TextField.new(@search_query, context.font, 12_f32)
      @search_field = search
      search_ent = U::Widgets.text_field(search, U::Style.new(
        layout: L::Style.new(height: L::Length.points(26_f32), padding: 4_f32, shrink: 0_f32), clip: true, rounded_clip: false))
      search_ent << U::BoxStyle.new(fill: CARD_BG, radius: 4_f32, border: U::Border.new(1_f32, :border))
      search_ent << U::Semantics.new(:text_field, "Search materials", test_id: "materials-search")
      panel << search_ent

      creators = make_row(wrap: true)
      creators << make_button("+ Material", test_id: "materials-new:material") { create_new_material }
      creators << make_button("+ Graph", test_id: "materials-new:material_graph") { create_new_graph }
      panel << creators
      creators = make_row(wrap: true)
      creators << make_button("+ Function", test_id: "materials-new:material_function") { create_new_function }
      creators << make_button("+ Slang", test_id: "materials-new:shader") { create_new_shader }
      panel << creators

      panel << make_small_button("Check saved bakes", test_id: "materials-check-bakes") { check_bakes }
      list = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, gap: 4_f32, shrink: 0_f32)))
      panel << list
      @library_list = list
    end

    private def sync_search_input : Nil
      field = @search_field || return
      rev = field.buffer.revision
      return if rev == @search_field_rev
      @search_field_rev = rev
      @search_query = field.buffer.text
    end

    private def make_library_row(session : ProjectSession, entry : Content::AssetDatabase::Entry) : Entity
      used_by = session.database.dependents(entry.reference).size
      row = make_row
      swatch = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(10_f32),
        height: L::Length.points(22_f32), shrink: 0_f32)))
      swatch << U::BoxStyle.new(fill: kind_badge_color(entry.kind), radius: 2_f32)
      row << swatch
      row << make_button(entry.reference, marked: entry.reference == @open_reference,
        test_id: "materials-asset:#{entry.reference}") { open_asset(entry.reference) }
      row << make_label("Used by #{used_by}", size: 10_f32, muted: true, test_id: "materials-used-by:#{entry.reference}")
      row
    end

    private def kind_badge_color(kind : String) : Garnet::Color
      case kind
      when D::MaterialGraphDocument::KIND    then ACCENT
      when D::MaterialFunctionDocument::KIND then WARNING
      when D::ShaderDocument::KIND           then SUCCESS
      else                                        MUTED
      end
    end

    # Right top preview panel: shapes, lighting rig presets, debug views, and
    # drag-to-orbit 3D preview image.
    private def rebuild_preview_panel : Nil
      panel = @preview_panel || return
      key = {@preview_shape, @preview_lighting, @preview_debug_view, @plugin_shapes.keys.sort!, @canvas_schema, canvas_preview?}
      return if key == @preview_panel_key
      @preview_panel_key = key
      clear_preview_menus
      clear_children(panel)
      @rendered = nil
      @play_slot = nil
      @function_caption = nil
      if @open_kind == D::MaterialFunctionDocument::KIND
        add_playback(panel) if @playback_enabled
        caption = make_label("", muted: true, test_id: "materials-function-label")
        @function_caption = caption
        panel << caption
        @picture = make_preview_image(panel, "Function node preview", "materials-function-preview")
        return
      end

      build_surface_preview(panel)
    end

    private def build_surface_preview(panel)
      flat = @output_preview.try(&.image)
      compact_mesh = @compact_preview && !@preview_output && !canvas_preview?
      add_shape_controls(panel) unless flat || compact_mesh
      if target = @preview_output
        add_output_controls(panel, target)
      elsif canvas_preview?
        add_canvas_controls(panel)
      elsif compact_mesh
        add_preview_menus(panel)
      else
        add_mesh_controls(panel)
      end

      if !@preview_output && (preview = @output_preview) && !preview.status.empty?
        panel << make_label(preview.status, size: 11_f32, muted: true, test_id: "materials-preview-status")
      end
      add_playback(panel) if @playback_enabled
      build_preview_image(panel, flat)
    end

    private def build_preview_image(panel, flat)
      picture = make_preview_image(panel, "Material preview (#{canvas_preview? ? :canvas : @preview_shape})", "materials-preview")
      unless canvas_preview? || flat
        picture << U::Interactive.new
        wire_orbit_drag(picture)
      end
      @picture = picture
    end

    private def make_preview_image(panel, label, id)
      preview_style = U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32))
      picture = U::Widgets.picture(nil, preview_style)
      picture << U::Semantics.new(:image, label, test_id: id)
      holder = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 48_f32, min_width: 0_f32, padding: @compact_preview ? 4_f32 : 6_f32)))
      holder << U::BoxStyle.new(fill: CARD_BG, radius: 5_f32)
      holder << picture
      panel << holder
      picture
    end

    @preview_menus = [] of Entity
    @compact_preview = false

    private def sync_preview_layout
      box = @preview_panel.try(&.[U::Box]?) || return
      return unless @docks.try(&.active?(:preview)) && box.rect.height > 0
      compact = box.rect.height < 188 || box.rect.width < 260
      return if @compact_preview == compact
      @compact_preview = compact
      @preview_panel_key = nil
      invalidate
    end

    private def clear_preview_menus
      @preview_menus.each { |menu| menu.kill! unless menu.dead? }
      @preview_menus.clear
    end

    private LIGHTING_OPTIONS = {:studio => "Studio", :outdoor_sun => "Sun", :dusk => "Dusk", :unlit => "Unlit"}
    private SHADOW_OPTIONS   = {:off => "Shadows off", :split => "Split light", :ground => "Ground shadow"}
    private DEBUG_OPTIONS    = {:lit => "Lit", :albedo => "Albedo", :normals => "Norm", :roughness => "Rough",
                                :metallic => "Metal", :uvs => "UVs", :occlusion => "AO", :emission => "Emission", :complexity => "Complexity"}

    private def shape_options
      shapes = {} of Symbol => String
      shapes[:canvas] = "Canvas" if @canvas_schema
      return {:cube => "Volume box"} if @preview_domain == "volume"
      shapes.merge!({:sphere => "Sphere", :cube => "Cube", :plane => "Plane", :quad => "Quad", :cylinder => "Cyl"})
      @plugin_shapes.each_value { |entry| shapes[entry.id] = entry.label }
      shapes
    end

    private def choose_shape(shape)
      if shape == :canvas
        @preview_debug_view = :lit
        @canvas_preview = true
        invalidate
      else
        self.preview_shape = shape
      end
    end

    private def add_preview_menus(panel)
      row = make_row(wrap: true)
      row << preview_menu("shape", shape_options, @preview_domain == "volume" ? :cube : @preview_shape) { |shape| choose_shape(shape) }
      row << preview_menu("lighting", LIGHTING_OPTIONS, @preview_lighting) { |rig| self.preview_lighting = rig }
      row << preview_menu("debug", DEBUG_OPTIONS.select { |mode, _| channel_available?(mode) }, @preview_debug_view) { |mode| self.preview_debug_view = mode }
      panel << row
    end

    private def preview_menu(name, options, selected, &choose : Symbol ->)
      label = options[selected]? || "Selection"
      actions = options.map do |key, title|
        U::MenuAction.new(U::Label.new(title, context.font, 12_f32, FOREGROUND),
          -> { context.workspace.command { choose.call(key) }; nil })
      end
      if name == "lighting"
        title = @preview_fog ? "Disable fog" : "Enable fog"
        actions << U::MenuAction.new(U::Label.new(title, context.font, 12_f32, FOREGROUND),
          -> { context.workspace.command { toggle_preview_fog }; nil })
        label += " + fog" if @preview_fog
        SHADOW_OPTIONS.each do |mode, text|
          actions << U::MenuAction.new(U::Label.new(text, context.font, 12_f32, FOREGROUND),
            -> { context.workspace.command { choose_shadow(mode) }; nil })
        end
        label += @preview_shadow == :split ? " · Split" : " · Ground" unless @preview_shadow == :off
      end
      context.workspace.toolbar_menu(label, "Preview #{name}: #{label}", "materials-#{name}-menu", actions, menus: @preview_menus)
    end

    private def add_shape_controls(panel)
      shapes_row = make_row(wrap: true)
      shape_options.each do |sym, label|
        selected = canvas_preview? ? sym == :canvas : @preview_shape == sym
        shapes_row << make_small_button(label, marked: selected, test_id: "materials-shape:#{sym}") do
          choose_shape(sym)
        end
      end
      panel << shapes_row
    end

    private def add_mesh_controls(panel)
      rig_row = make_row(wrap: true)
      LIGHTING_OPTIONS.each do |rig, label|
        rig_row << make_small_button(label, marked: @preview_lighting == rig, test_id: "materials-lighting:#{rig}") do
          self.preview_lighting = rig
        end
      end
      rig_row << make_small_button("Fog", marked: @preview_fog, test_id: "materials-preview-fog") { toggle_preview_fog }
      rig_row << preview_menu("shadows", SHADOW_OPTIONS, @preview_shadow) { |mode| choose_shadow(mode) }
      panel << rig_row

      dbg_row = make_row(wrap: true)
      DEBUG_OPTIONS.each do |mode, label|
        next unless channel_available?(mode)
        dbg_row << make_small_button(label, marked: @preview_debug_view == mode, test_id: "materials-debug:#{mode}") do
          self.preview_debug_view = mode
        end
      end
      panel << dbg_row
    end

    private def wire_orbit_drag(picture : Entity) : Nil
      state = picture[U::Interactive].state
      state.on(:pointer_down) do |event|
        event.defer do
          @orbit_dragging = true
          @orbit_last = {event.x, event.y}
        end
      end
      state.on(:pointer_move) do |event|
        event.defer do
          if @orbit_dragging && (last = @orbit_last)
            dx = event.x - last[0]
            dy = event.y - last[1]
            @orbit_last = {event.x, event.y}
            orbit(dx * 0.015_f32, dy * 0.015_f32)
          end
        end
      end
      state.on(:pointer_up) { |event| event.defer { @orbit_dragging = false; @orbit_last = nil } }
      state.on(:pointer_cancel) { |event| event.defer { @orbit_dragging = false; @orbit_last = nil } }
    end

    # Dispatches center + inspector build based on the open asset's kind.
    private def rebuild_active_workspace(file : EditableFile?) : Nil
      center = @center_panel || return
      inspector = @inspector_panel || return
      @instance_base = nil
      @last_chain = [] of String
      @last_origins = {} of String => String
      @last_resolved = {} of String => JSON::Any
      @resolution &+= 1

      unless file && (session = context.session)
        show_empty_state(center, inspector)
        return
      end

      @stage = nil unless file.kind == D::MaterialAssets::KIND
      case file.kind
      when D::MaterialAssets::KIND
        show_material_workspace(center, inspector, session, file.as(DataFile))
      when D::MaterialGraphDocument::KIND
        show_graph_workspace(center, inspector, session, file)
      when D::MaterialFunctionDocument::KIND
        show_function_workspace(center, inspector, session, file)
      when D::ShaderDocument::KIND
        show_shader_workspace(center, inspector, session, file)
      else
        show_empty_state(center, inspector)
      end
    rescue error : D::Error
      clear_preview
      @center_panel.try do |panel|
        clear_children(panel)
        panel << make_label("Material error: #{error.message}", size: 12_f32)
      end
    end

    private def show_empty_state(center : Entity, inspector : Entity) : Nil
      @inspected = nil
      @center_key = nil
      @gestures.clear
      @last_compile = nil
      clear_preview
      clear_children(center)
      clear_children(inspector)
      center << make_label("Select or create a material, graph, function, or shader", size: 13_f32, muted: true)
      inspector << make_label("Inspector", size: 14_f32)
    end

    private def show_material_workspace(center : Entity, inspector : Entity, session : ProjectSession, file : DataFile) : Nil
      sources = all_material_sources(session)
      resolver = D::MaterialAssets::Resolver.new(session.registry, sources)
      @last_chain = resolver.inheritance_chain(file.reference)
      schema_id, resolved, origins = resolver.resolve_with_origins(file.reference)
      @last_origins = origins
      @last_resolved = resolved
      if parent = @last_chain[1]?
        @instance_base = resolver.resolve(parent)[1]
      else
        @side_by_side = false
        @compare_base = false
        @overrides_only = false
      end
      shown = preview_values
      @gpu_builtin = schema_id == D::MaterialAssets::STANDARD
      @material = preview_instance(session, schema_id, shown)
      @base_material = if @side_by_side && (base = @instance_base)
                         preview_instance(session, schema_id, base)
                       end
      @material_key = {schema_id, shown.to_json, @preview_shape, @preview_lighting, @preview_debug_view}.hash
      @last_compile = nil

      status = file.dirty? ? "unsaved" : "saved"
      @header = "#{file.reference} (#{file.document.schema.id} · rev #{file.document.revision} · #{status})"
      target = assignment_target(session.registry, schema_id)
      ckey = {file.reference, file.kind, @last_chain, !@canvas_schema.nil?, canvas_preview?, comparison_mode, target}
      unless ckey == @center_key
        @center_key = ckey
        clear_children(center)
        build_material_center(center, target)
      end
      update_instance_stage
      if canvas_preview?
        paint_canvas_preview(session, shown)
        paint_canvas_preview(session, shown, @stage)
        if @side_by_side && (parent_values = @instance_base)
          paint_canvas_preview(session, parent_values, @base_stage)
        end
      end
      schema = session.registry.data_schema(schema_id)
      if batch = @batch
        @inspected = nil
        clear_children(inspector)
        build_batch(inspector, session, schema, batch)
        return
      end
      ikey = inspector_key(file, schema_id, schema, resolved, origins)
      unless ikey == @inspected
        @inspected = ikey
        @gestures.clear
        clear_children(inspector)
        build_material_inspector(inspector, session, file.reference, schema)
      end
    end

    private def update_instance_stage
      return update_stage if @material
      # Do not display the last channel while a different one compiles.
      {@stage, @base_stage}.each do |stage|
        stage << U::ContentPaint.new { |_, _, _| nil } if stage
      end
    end

    private def inspector_key(file, schema_id, schema, resolved, origins)
      fixed = resolved.reject do |key, _|
        next false if D::MaterialLayers.control?(key)
        field = schema.field?(key)
        field && (field.kind.boolean? || (field.kind.number? && field.minimum && field.maximum))
      end
      # Preserve slider capture on the first drag of an inherited property.
      filtered = @overrides_only ? origins : origins.select { |key, _| D::MaterialLayers.control?(key) }
      {file.reference, schema_id, {schema.object_id, fixed, filtered, @last_chain}.hash}
    end

    private def assignment_target(registry, schema_id) : Symbol
      return :selection unless @canvas_schema && camera_selected?
      fragment = registry.material_canvases[schema_id]?
      fragment && Garnet::Scene::Components::SkyMaterial3D.basis_field(fragment) ? :sky : :camera
    end

    private def camera_selected? : Bool
      return false unless @open_kind == D::MaterialAssets::KIND
      target = context.workspace.selection || return false
      !!context.workspace.document.preview[target]?.try(&.[Garnet::Scene::Components::Camera3D]?)
    end

    private def assign_selection(*, post_process : Bool = false) : Nil
      if (target = context.workspace.selection) && (ref = @open_reference)
        context.workspace.assign_material(target, ref, post_process: post_process)
      else
        context.log(post_process ? "Select a 2D subtree in Scenes first" : "Select a 3D camera, particle emitter, sprite, mesh, terrain or projected decal in Scenes first")
      end
    rescue error : ArgumentError | D::Error
      context.report(error)
    end

    private def build_material_center(center : Entity, target : Symbol) : Nil
      U.build(center, context.font, text_size: 15, text_color: FOREGROUND) do |gui|
        gui.label(padding: 2, shrink: 0, revision: -> { @resolution }) { @header }
      end
      actions = make_row(wrap: true)
      actions << make_button("Batch edit…", test_id: "materials-batch") { batch_edit_current }
      actions << make_button("Create Instance", test_id: "materials-create-instance") { create_instance }
      label = case target
              when :sky    then "Apply as sky"
              when :camera then "Apply to camera"
              else              "Apply to selection"
              end
      actions << make_button(label, test_id: "materials-assign") { assign_selection }
      if @canvas_schema && target == :selection
        actions << make_button("Apply to subtree", test_id: "materials-assign-post") { assign_selection(post_process: true) }
      end
      if @instance_base
        actions << make_button(@compare_base ? "Show instance" : "Preview base", marked: @compare_base, test_id: "materials-compare") do
          @side_by_side = false
          @compare_base = !@compare_base
          invalidate
        end
        actions << make_button(@side_by_side ? "Single view" : "Side by side", marked: @side_by_side,
          test_id: "materials-side-by-side") { toggle_comparison }
      end
      center << actions

      build_stage(center)

      # Live PBR Summary Cards.
      cards = make_row(wrap: true)
      U.build(cards, context.font, text_size: 12, text_color: FOREGROUND) do |gui|
        {"metallic" => "Metallic", "roughness" => "Roughness", "alpha" => "Alpha", "uv_set" => "UV Set"}.each do |key, title|
          gui.panel(padding: 8, shrink: 0, box: U::BoxStyle.new(fill: CARD_BG, radius: 6_f32, border: U::Border.new(1_f32, :border))) do
            gui.label(title, size: 11, color: MUTED)
            gui.label(size: 13, revision: -> { @resolution }) { preview_values[key]?.try(&.to_s) || "–" }
          end
        end
      end
      center << cards

      build_inheritance_chain(center)
    end

    private def build_inheritance_chain(center : Entity) : Nil
      center << make_label("Inheritance chain", size: 13_f32)
      chain_row = make_row(wrap: true)
      @last_chain.each_with_index do |id, index|
        label = index == 0 ? "#{id} (current)" : "-> #{id}"
        chain_row << make_button(label, marked: index == 0, test_id: "materials-base:#{id}") { open_material(id) }
      end
      if reference = @last_chain.first?
        if @instance_base
          chain_row << make_small_button("Make independent", test_id: "materials-detach") do
            change_inheritance(reference, detach: true)
          end
        end
      end
      center << chain_row
    end

    private def show_graph_workspace(center : Entity, inspector : Entity, session : ProjectSession, file : EditableFile) : Nil
      doc = file.asset_document.as(D::MaterialGraphDocument)
      compiled = context.workspace.compile_material_asset(file.reference, native: false)
      @last_compile = compiled
      if preview = @output_preview
        show_output_preview(session, preview)
      elsif !@compiler_home && !@preview_debug_view.in?(:lit, :complexity) && !canvas_preview?
        @material = D::MaterialGraphPreview.mesh_defaults(doc)
      else
        show_program_preview(session, file.reference, D::MaterialGraphPreview.mesh_defaults(doc))
      end
      @material_key = {file.reference, doc.revision, @preview_function_stamp, @texture_stamp, @preview_shape, @preview_lighting, @preview_debug_view, compiled.stats.alu_estimate}.hash
      @header = "#{file.reference} (graph · #{doc.settings.domain} · rev #{doc.revision})"

      ckey = {file.reference, file.kind, [] of String, @show_palette, @show_node_previews, @palette_query, :selection}
      if ckey == @center_key && @graph_snapshot.try(&.first) == doc.object_id
        sync_graph_editor_from_doc
      else
        remember_graph
        @center_key = ckey
        clear_children(center)
        build_graph_center(center, doc, is_function: false)
      end

      ikey = {file.reference, "graph:#{@selected_node_id}", doc.revision}
      unless ikey == @inspected
        @inspected = ikey
        @gestures.clear
        clear_children(inspector)
        build_graph_inspector(inspector, doc, compiled) unless frame_inspector(inspector)
      end
    end

    private def show_function_workspace(center : Entity, inspector : Entity, _session : ProjectSession, file : EditableFile) : Nil
      doc = file.asset_document.as(D::MaterialFunctionDocument)
      @last_compile = nil
      clear_preview
      @material_key = {file.reference, doc.revision, @preview_shape, @preview_lighting, @preview_debug_view}.hash
      show_function_preview(doc)
      @header = "#{file.reference} (function: #{doc.name} · rev #{doc.revision})"

      ckey = {file.reference, file.kind, [] of String, @show_palette, @show_node_previews, @palette_query, :selection}
      if ckey == @center_key && @graph_snapshot.try(&.first) == doc.object_id
        sync_graph_editor_from_doc
      else
        remember_graph
        @center_key = ckey
        clear_children(center)
        build_graph_center(center, doc, is_function: true)
      end

      ikey = {file.reference, "fn:#{@selected_node_id}", doc.revision}
      unless ikey == @inspected
        @inspected = ikey
        @gestures.clear
        clear_children(inspector)
        build_function_inspector(inspector, doc) unless frame_inspector(inspector)
      end
    end

    private def build_graph_center(center : Entity, doc : D::MaterialGraphDocument | D::MaterialFunctionDocument, *, is_function : Bool) : Nil
      toolbar = make_row(wrap: true)
      toolbar << make_label(@open_reference || @header, size: 13_f32)
      toolbar << make_small_button(@show_palette ? "Hide Nodes" : "+ Add Node", marked: @show_palette, test_id: "materials-palette-toggle") { toggle_palette }
      toolbar << make_small_button(@show_node_previews ? "Previews: On" : "Previews: Off", marked: @show_node_previews, test_id: "materials-node-previews") { toggle_node_previews }
      unless is_function
        toolbar << make_small_button("Collapse Fn", test_id: "materials-collapse-fn") { collapse_selection_to_function }
        toolbar << make_small_button("Create Instance", test_id: "materials-create-instance") { create_instance }
        toolbar << make_small_button("Compile", test_id: "materials-compile") { compile_current }
        toolbar << make_small_button("Bake for game", test_id: "materials-bake") { bake_current }
      end
      center << toolbar

      body = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 6_f32)))
      if @show_palette
        body << build_node_palette(doc)
      end
      center << graph_navigation
      editor = UIGraph::GraphEditor.new(doc.to_ui_graph(@preview_functions), context.font, graph_style)
      editor.preview_height = @show_node_previews ? NODE_PREVIEW_H : 0.0
      editor.on_edit = ->(ops : Array(UIGraph::Operation)) { apply_graph_ops(D::MaterialGraphOps.ui_operations_to_json(ops)); nil }
      editor.on_undo = -> { history(true); nil }
      editor.on_redo = -> { history(false); nil }
      editor.node_preview = ->(node : UIGraph::Node) { cached_node_preview(doc, node.id) }
      editor.node_highlight = ->(node : UIGraph::Node) { node_diagnostic_highlight(node.id) }
      bind_graph(editor, doc)
      body << editor.entity
      center << body
    end

    private def build_node_palette(doc : D::MaterialGraphDocument | D::MaterialFunctionDocument) : Entity
      scroll = U::Widgets.scroll_view(L::Style.new(width: L::Length.points(210_f32), min_height: 0_f32, shrink: 0_f32, padding: 6_f32, gap: 4_f32))
      scroll << U::BoxStyle.new(fill: CARD_BG, radius: 4_f32, border: U::Border.new(1_f32, :border))
      scroll << make_label("Node Library (#{@node_registry.size})", size: 12_f32)
      scroll << AnimationInspector.input_field(context.font, @palette_query, width: 180_f32, placeholder: "Find node", test_id: "materials-palette-search") { |query| self.palette_query = query }
      needle = @palette_query.strip.downcase
      if session = context.session
        session.database.entries(D::MaterialFunctionDocument::KIND).each do |entry|
          next if entry.reference == @open_reference || !entry.reference.downcase.includes?(needle)
          scroll << make_small_button(entry.reference, test_id: "materials-call:#{entry.reference}") do
            add_palette_node(doc, "function_call", entry.reference)
          end
        end
      end
      @node_registry.categories.each do |cat|
        matches = @node_registry.nodes.select do |spec|
          next false if spec.id.ends_with?("_output") && spec.id != "function_output"
          next false if spec.id.starts_with?("function_")
          spec.category == cat && (needle.empty? || spec.title.downcase.includes?(needle) ||
            spec.id.downcase.includes?(needle) || spec.keywords.any?(&.downcase.includes?(needle)))
        end
        next if matches.empty?
        scroll << make_label(cat, size: 10_f32, muted: true)
        matches.each do |spec|
          scroll << make_small_button(spec.title, test_id: "materials-add-node:#{spec.id}") do
            add_palette_node(doc, spec.id)
          end
        end
      end
      scroll
    end

    private def add_palette_node(doc : D::MaterialGraphDocument | D::MaterialFunctionDocument, type_id : String, function : String? = nil) : Nil
      idx = doc.nodes.size + 1
      nid = "n#{idx}"
      while doc.nodes.has_key?(nid)
        idx += 1
        nid = "n#{idx}"
      end
      editor = @graph_editor || return
      signature = context.session.try(&.document(function).asset_document.as?(D::MaterialFunctionDocument)).try(&.call_type) if function
      x, y = MaterialGraphLayout.insertion(editor, signature || @node_registry.node(type_id))
      op = JSON::Any.new({
        "op"       => JSON::Any.new("add_node"),
        "id"       => JSON::Any.new(nid),
        "type"     => JSON::Any.new(type_id),
        "position" => JSON::Any.new([JSON::Any.new(x), JSON::Any.new(y)]),
      })
      if function
        op.as_h["inputs"] = JSON.parse({function: function}.to_json)
        op.as_h["title"] = JSON::Any.new(function)
      end
      apply_graph_ops([op], "Add #{type_id} node")
      reveal_new_node(editor, nid)
    end

    private def reveal_new_node(editor, nid)
      return unless box = editor.boxes[nid]?
      editor.select_items([nid])
      sync_graph_selection
      rect = box.rect
      viewport = UIGraph::Rect.new(editor.origin_x, editor.origin_y, editor.viewport_width / editor.zoom, editor.viewport_height / editor.zoom)
      editor.frame_selection unless viewport.contains?(rect.x, rect.y) && viewport.contains?(rect.x + rect.width, rect.y + rect.height)
    end

    @preview_functions = D::MaterialGraphPreview::Functions.new
    @preview_function_stamp : UInt64?

    private def sync_preview_functions(doc) : Nil
      @preview_functions = context.workspace.material_functions(doc)
      stamp = @preview_functions.map { |key, function| {key, function.object_id, function.revision} }.hash
      if stamp != @preview_function_stamp
        @node_preview_cache.clear
        @inspected = nil
      end
      @preview_function_stamp = stamp
    end

    private def cached_node_preview(doc : D::MaterialGraphDocument | D::MaterialFunctionDocument, node_id : String) : G::Drawing?
      return unless @show_node_previews
      editor = @graph_editor || return
      box = editor.boxes[node_id]? || return
      viewport = UIGraph::Rect.new(editor.origin_x, editor.origin_y, editor.viewport_width / editor.zoom, editor.viewport_height / editor.zoom)
      return unless viewport.intersects?(box.rect)
      @node_preview_cache[node_id] ||= begin
        img = D::MaterialGraphPreview.render_node(doc, node_id, size: 24, time: @preview_time.to_f64, functions: @preview_functions, textures: @preview_textures)
        D::MaterialGraphPreview.node_drawing(img, 148_f32, NODE_PREVIEW_H.to_f32)
      end
    end

    private def node_diagnostic_highlight(node_id : String) : Garnet::Color?
      compiled = @last_compile || return
      diag = compiled.diagnostics.find { |item| item.node_id == node_id } || return
      diag.error? ? DANGER : WARNING
    end

    private def show_program_preview(session : ProjectSession, ref : String, fallback : G::Material3D? = nil) : Nil
      schema = D::MaterialAssets::PREFIX + ref
      if session.registry.material_programs.has_key?(schema)
        @material = D::MaterialAssets.build(session.registry, schema, D::Registry::Values.new)
        if canvas_preview?
          paint_canvas_preview(session, D::Registry::Values.new)
        else
          @stage = @picture
          update_stage
        end
      elsif fallback
        @material = fallback
      else
        clear_preview
      end
    end

    private def show_shader_workspace(center : Entity, inspector : Entity, session : ProjectSession, file : EditableFile) : Nil
      doc = file.asset_document.as(D::ShaderDocument)
      compiled = context.workspace.compile_material_asset(file.reference, native: false)
      @last_compile = compiled
      show_program_preview(session, file.reference)
      @material_key = {file.reference, doc.revision, @preview_shape, @preview_lighting, @preview_debug_view, compiled.stats.alu_estimate}.hash
      @header = "#{file.reference} (.slang · #{doc.domain} · rev #{doc.revision})"

      ckey = {file.reference, file.kind, [] of String, false, false, "", :selection}
      if ckey == @center_key
        if buffer = @shader_code_pane.try(&.active_buffer)
          buffer.replace_contents(doc.source)
          @shader_synced_rev = buffer.revision
        end
        push_shader_diagnostics(compiled)
      else
        @center_key = ckey
        clear_children(center)
        build_shader_center(center, session, file, doc, compiled)
      end

      ikey = {file.reference, "shader", doc.revision}
      unless ikey == @inspected
        @inspected = ikey
        @gestures.clear
        clear_children(inspector)
        build_shader_inspector(inspector, doc, compiled)
      end
    end

    private def build_shader_center(center : Entity, session : ProjectSession, file : EditableFile,
                                    doc : D::ShaderDocument, compiled : D::MaterialGraphCompiler::CompileResult) : Nil
      toolbar = make_row(wrap: true)
      toolbar << make_label(@header, size: 13_f32)
      toolbar << make_small_button("Compile", test_id: "materials-compile") { compile_current }
      toolbar << make_small_button("Bake for game", test_id: "materials-bake") { bake_current }
      toolbar << make_small_button("Create Instance", test_id: "materials-create-instance") { create_instance }
      center << toolbar

      stop_shader_tools
      pane = CodeEditor::CodePane.new(context.font, context.font, workspace_root: session.project.root)
      center << pane.entity
      buf = CodeEditor::CodeBuffer.new(doc.source, path: file.path, language_id: "slang")
      pane.open_buffer(buf)
      @shader_code_pane = pane
      @shader_synced_rev = buf.revision
      @shader_loaded_ref = file.reference
      push_shader_diagnostics(compiled)
    end

    # Inspector for `.material.json` (bound in place via `UI::Bind` so sliders
    # survive live edits, undo, and MCP updates without rebuilding!).
    private def build_material_inspector(inspector : Entity, session : ProjectSession, reference : String, schema : D::Schema) : Nil
      resolution = -> { @resolution }
      U.build(inspector, context.font, text_size: 11, text_color: FOREGROUND) do |gui|
        instance_controls(gui, reference, resolution) if @instance_base
        visible = schema.fields
        if @overrides_only
          visible = visible.select { |field| field.key != "base" && origin(field.key) == "override" }
          gui.label("All properties inherited", color: MUTED) if visible.empty?
        end
        visible = instance_layer_controls(gui, visible, schema, session, reference)
        groups = visible.group_by(&.group)
        common = groups.delete(nil)
        groups.each do |group, fields|
          next unless group
          gui.add(parameter_group(group, fields.size))
          next if @collapsed_parameters.includes?(group)
          fields.each { |field| material_property(gui, session, reference, field, resolution) }
        end
        if common
          gui.label("Properties", size: 13, shrink: 0)
          common.each { |field| material_property(gui, session, reference, field, resolution) }
        end
      end
    end

    private def ordered_layers(schema, values)
      layers = schema.fields.select do |field|
        field.key.starts_with?(D::MaterialLayers::ORDER) && field.kind.number? &&
          schema.field?(D::MaterialLayers.enabled_key(field.key)).try(&.kind.boolean?)
      end
      # Match the shader's float precision and its stable tie break.
      layers.sort_by do |field|
        {D::MaterialGraphNodes.extract_float(values[field.key]? || field.default).to_f32, D::MaterialGraphNodes.extract_float(field.default)}
      end.reverse!
    end

    private def instance_layer_controls(gui, visible, schema, session, reference)
      layers = ordered_layers(schema, @last_resolved)
      return visible if layers.empty?
      keys = layers.flat_map { |field| [field.key, D::MaterialLayers.enabled_key(field.key), D::MaterialLayers.asset_key(field.key)] }
      return visible unless visible.any? { |field| keys.includes?(field.key) }
      gui.row(gap: 5, wrap: true, shrink: 0) do
        gui.label("Surface layers", size: 13, shrink: 0)
        if layers.any? { |field| origin(field.key) == "override" }
          make_small_button(gui, "Reset order", test_id: "materials-reset-order") { edit_instance_order(layers) }
        end
      end
      layers.each_with_index do |field, index|
        instance_layer_row(gui, layers, field, index)
        key = D::MaterialLayers.asset_key(field.key)
        next unless asset = visible.find { |candidate| candidate.key == key }
        material_property(gui, session, reference, asset, -> { @resolution })
        next unless @last_resolved[key]?.try(&.as_s?)
        make_small_button(gui, "Use graph", test_id: "materials-use-graph:#{key.lchop(D::MaterialLayers::ASSET)}") do
          set_property(key, JSON::Any.new(nil))
          invalidate
        end
      end
      visible.reject { |field| keys.includes?(field.key) }
    end

    private def instance_layer_row(gui, layers, field, index)
      key = D::MaterialLayers.enabled_key(field.key)
      enabled = @last_resolved[key]?.try(&.as_bool?) != false
      id = field.key.lchop(D::MaterialLayers::ORDER)
      gui.column(gap: 3, shrink: 0, padding: 3) do
        source = origin(key)
        suffix = source.starts_with?("inherited:") ? "  ·  inherited" : ""
        gui.label("#{field.label || id}#{suffix}", shrink: 0)
        gui.row(gap: 4, wrap: true, shrink: 0) do
          gui.add(make_small_button(enabled ? "Visible" : "Hidden", marked: enabled,
            accessible_name: "#{enabled ? "Hide" : "Show"} #{field.label}", test_id: "materials-visible:#{id}") do
            set_property(key, JSON::Any.new(!enabled))
          end)
          instance_move_button(gui, layers, index, -1, id) if index > 0
          instance_move_button(gui, layers, index, 1, id) if index + 1 < layers.size
          if origin(key) == "override"
            make_small_button(gui, "Reset visibility", test_id: "materials-reset:#{key}") { reset_override(key) }
          end
        end
      end
    end

    private def instance_move_button(gui, layers, index, delta, id)
      direction = delta < 0 ? "Up" : "Down"
      gui.add(make_small_button(direction, accessible_name: "Move #{layers[index].label} #{direction.downcase}",
        test_id: "materials-instance-#{direction.downcase}:#{id}") do
        edit_instance_order(layers, index, delta)
      end)
    end

    # Store the permutation together, so undo and parent edits can't leave
    # a partially swapped stack. Reset only removes ranks, never visibility.
    private def edit_instance_order(layers, index = nil, delta = 0)
      file = current_data_file || return
      values = file.document.values.dup
      if index
        layers.dup.swap(index, index + delta).each_with_index do |field, position|
          values[field.key] = JSON::Any.new((layers.size - 1 - position).to_f64)
        end
      else
        layers.each { |field| values.delete(field.key) }
      end
      edit_data(D::DataOperation.set_row(nil, values), index ? "Reorder surface layers" : "Reset surface order")
    end

    private def instance_controls(gui, reference, resolution)
      gui.row(gap: 5, shrink: 0, wrap: true) do
        gui.add(make_small_button(@overrides_only ? "Show all" : "Overrides only", marked: @overrides_only, test_id: "materials-overrides") do
          @overrides_only = !@overrides_only
          invalidate
        end)
        gui.label(revision: resolution, color: MUTED) { override_count.to_s }
        gui.show(-> { override_count > 0 }, revision: resolution) do |inner|
          make_small_button(inner, "Reset overrides", test_id: "materials-reset-all") { change_inheritance(reference, detach: false) }
        end
      end
    end

    private def parameter_group(group, count)
      marker = @collapsed_parameters.includes?(group) ? "▸" : "▾"
      make_button("#{marker}  #{group}  (#{count})", test_id: "materials-group:#{group}") do
        @collapsed_parameters.delete(group) unless @collapsed_parameters.add?(group)
        @inspected = nil
        invalidate
      end
    end

    private def material_property(gui, session, reference, field, resolution)
      key = field.key
      case key
      when "tint"       then gui.label("Surface", size: 13, shrink: 0)
      when "metallic"   then gui.label("Lighting", size: 13, shrink: 0)
      when "normal_map" then gui.label("Texture maps", size: 13, shrink: 0)
      end
      gui.column(gap: 3, shrink: 0, padding: 3, test_id: "materials-row:#{key}") do
        gui.row(gap: 4, shrink: 0) do
          gui.label(U::Semantics.new(:text, field.label, test_id: "materials-field:#{key}"), padding: 1, shrink: 0,
            revision: resolution) do
            value = resolved_value(field)
            amount = field.kind.number? ? "  #{value.as_f?.try(&.round(3)) || value}" : ""
            source = origin(key)
            suffix = source == "default" ? "" : "   ·   #{format_origin(source)}"
            "#{field.label}#{amount}#{suffix}"
          end
          gui.show(-> { origin(key) == "override" }, revision: resolution) do |inner|
            make_small_button(inner, "Reset", test_id: "materials-reset:#{key}") { reset_override(key) }
          end
        end
        if @overrides_only
          gui.label(color: MUTED, revision: resolution, shrink: 0) do
            inherited = @instance_base.try(&.[key]?)
            "Base  ·  #{inherited.try(&.to_s) || "Unset"}"
          end
        end
        field_control(gui, session, reference, field)
      end
    end

    private def build_graph_inspector(inspector : Entity, doc : D::MaterialGraphDocument,
                                      compiled : D::MaterialGraphCompiler::CompileResult) : Nil
      if doc.settings.precision == "tier" || doc.settings.quality_mode != "fixed" || doc.nodes.each_value.any? { |node| node.type.in?("quality_branch", "function_call") }
        quality_controls(inspector, doc.settings, compiled)
      end
      surface_stack(inspector, doc) if doc.settings.domain == "surface"
      add_selected_node_section(inspector, doc)
      inspector << variant_budget_row(compiled.stats) if compiled.stats.variant_count > 1
      unless compiled.stats.branches.empty?
        inspector << make_label("Active branches", size: 12_f32)
        compiled.stats.branches.each do |node, port|
          label = {"true_val" => "On", "false_val" => "Off"}[port]? || port.capitalize
          if doc.nodes.has_key?(node)
            inspector << make_small_button("#{node} · #{label}", test_id: "materials-branch:#{node}") { focus_graph_node(node) }
          else
            inspector << make_label("#{node} · #{label}", muted: true)
          end
        end
      end
      if compiled.stats.per_light_alu > 0
        stats = compiled.stats
        inspector << make_label("Each extra light · #{stats.per_light_alu} ALU · #{stats.per_light_samples} samples",
          size: 11_f32, muted: true, test_id: "materials-light-cost")
      end
      vertex_stage_section(inspector, doc, compiled)
      mesh_sampler_section(inspector, doc, compiled)
      add_exposed_params_section(inspector, doc)
      inspector << make_label("Graph Settings", size: 13_f32)
      precision_controls(inspector, doc.settings, compiled.stats)
      dom_row = make_row(wrap: true)
      @node_registry.domains.each do |dom|
        dom_row << make_small_button(dom.id, marked: doc.settings.domain == dom.id, test_id: "materials-domain:#{dom.id}") do
          apply_graph_ops([JSON::Any.new({"op" => JSON::Any.new("set_domain"), "domain" => JSON::Any.new(dom.id)})], "Set Domain")
        end
      end
      inspector << dom_row
      if doc.settings.domain == "volume"
        inspector << make_label("Assign to a unit box. Scale it to fit the fog.", size: 11_f32, muted: true)
        inspector << make_label("Volume Coordinates → Volume Sample → Density", size: 11_f32, muted: true)
        inspector << make_label("Low · 8 steps     High · 24 steps", size: 11_f32, muted: true)
        add_backend_badges(inspector, compiled)
        return
      end

      blend_row = make_row(wrap: true)
      D::MaterialGraphSettings::BLEND_MODES.each do |mode|
        blend_row << make_small_button(mode, marked: doc.settings.blend == mode, test_id: "materials-blend:#{mode}") do
          apply_graph_ops([JSON::Any.new({"op" => JSON::Any.new("set_domain"), "blend" => JSON::Any.new(mode)})], "Set Blend")
        end
      end
      inspector << blend_row

      flags_row = make_row(wrap: true)
      flags_row << make_small_button("Double-Sided: #{doc.settings.double_sided?}", marked: doc.settings.double_sided?, test_id: "materials-graph-double-sided") do
        apply_graph_ops([JSON::Any.new({"op" => JSON::Any.new("set_domain"), "double_sided" => JSON::Any.new(!doc.settings.double_sided?)})], "Toggle Double Sided")
      end
      flags_row << make_small_button("Shadows: #{doc.settings.casts_shadow?}", marked: doc.settings.casts_shadow?, test_id: "materials-graph-shadows") do
        apply_graph_ops([JSON::Any.new({"op" => JSON::Any.new("set_domain"), "casts_shadow" => JSON::Any.new(!doc.settings.casts_shadow?)})], "Toggle Shadows")
      end
      inspector << flags_row

      add_backend_badges(inspector, compiled)
    end

    # For an inlined node, frame the owning function call on this canvas.
    private def canvas_source(doc, id)
      until doc.nodes.has_key?(id) || !id.includes?("__")
        id = id.rpartition("__").first
      end
      id if doc.nodes.has_key?(id)
    end

    private def vertex_stage_section(panel, doc, compiled)
      return unless compiled.vertex_entry
      stats = compiled.stats
      panel << make_label("Estimated ALU · Vertex #{stats.vertex_alu} · Fragment #{stats.fragment_alu}",
        size: 11_f32, muted: true, test_id: "materials-stage-cost")
      return if doc.settings.domain == "volume"
      slots = compiled.interpolators
      return if slots.empty?
      panel << make_label("Interpolators · #{slots.size} / #{D::MaterialGraphCompiler::MAX_INTERPOLATORS}",
        test_id: "materials-interpolators")
      row = make_row(wrap: true)
      slots.each do |source, slot|
        id = canvas_source(doc, source) || next
        label = doc.nodes[id].title.presence || id
        row << make_small_button("#{slot + 1} · #{label.size > 20 ? label[0, 19] + "…" : label}",
          marked: id == @selected_node_id, test_id: "materials-interpolator:#{slot}",
          accessible_name: "Show interpolator #{slot + 1} · #{source}") { focus_graph_node(id) }
      end
      panel << row
    end

    private def mesh_sampler_section(panel, doc, compiled)
      if compiled.reads_scene_depth?
        panel << make_label("Depth Fade · opaque depth", test_id: "materials-scene-depth")
      end
      if compiled.reads_scene_color?
        panel << make_label("Scene Color · shared opaque pass", test_id: "materials-scene-color")
      elsif compiled.textures.empty? && compiled.inactive_textures.empty?
        return
      end
      count = compiled.textures.size
      capacity = D::MaterialAssets::SAMPLERS.size - (compiled.reads_scene_color? ? 1 : 0)
      panel << make_label("Mesh textures · #{count} / #{capacity}", test_id: "materials-mesh-samplers")
      return if compiled.textures.empty? && compiled.inactive_textures.empty?
      sampler_links(panel, doc, compiled)
    end

    private def sampler_links(panel, doc, compiled)
      row = make_row(wrap: true)
      compiled.textures.each do |tex|
        source = compiled.texture_nodes[tex.name]? || next
        id = canvas_source(doc, source) || next
        role = tex.linear? ? "Data" : "Color"
        label = tex.label.presence || tex.name
        row << make_small_button("#{role} · #{label.size > 20 ? label[0, 19] + "…" : label}", test_id: "materials-sampler:#{tex.name}",
          accessible_name: "Show #{label} · #{role} · #{tex.name}") { focus_graph_node(id) }
      end
      panel << row
      if (inactive = compiled.inactive_textures.size) > 0
        panel << make_label("#{inactive} inactive texture parameters", muted: true, size: 11_f32)
      end
    end

    private def precision_controls(panel, settings, stats)
      row = make_row(wrap: true)
      row << make_label("Default precision", size: 11_f32)
      {"full" => "Full", "half" => "Half", "tier" => "By tier"}.each do |key, label|
        row << make_small_button(label, marked: settings.precision == key, test_id: "materials-precision:#{key}") do
          if settings.precision != key
            apply_graph_ops([JSON.parse({op: "set_domain", precision: key}.to_json)], "Set math precision to #{label}")
          end
        end
      end
      panel << row
      if settings.precision == "tier"
        panel << make_label("Low uses Half. High and Fixed use Full.", muted: true, size: 11_f32)
      end
      return if settings.precision == "full" && stats.half_nodes.zero?
      requests = stats.half_nodes == 1 ? "1 node requests Half" : "#{stats.half_nodes} nodes request Half"
      panel << make_label(requests, muted: true, size: 11_f32,
        test_id: "materials-precision-info")
      panel << make_label("Metal uses half. Direct3D requests min16.", muted: true, size: 11_f32)
      panel << make_label("OpenGL and Vulkan use Full.", muted: true, size: 11_f32)
    end

    private def quality_controls(panel, settings, compiled)
      panel << make_label("Shader quality", size: 13_f32)
      quality_row(panel, "Bake", "mode", "quality_mode", settings.quality_mode, %w[fixed low high both])
      return unless settings.quality_mode == "both"
      quality_row(panel, "Preview", "preview", "preview_quality", settings.preview_quality, %w[low high])
      quality_row(panel, "Mobile default", "mobile", "mobile_quality", settings.mobile_quality, %w[low high])
      return unless compiled.ok?
      if other = compiled.alternate
        low, high = compiled.quality == "low" ? {compiled.stats, other.stats} : {other.stats, compiled.stats}
        panel << make_label("Estimated cost · Low / High", muted: true)
        panel << make_label("ALU  #{low.alu_estimate} / #{high.alu_estimate}     Samples  #{low.texture_samples} / #{high.texture_samples}",
          test_id: "materials-quality-cost")
      else
        panel << make_label("Identical tiers · one program", muted: true)
      end
    end

    private def quality_row(panel, label, id, key, selected, choices)
      row = make_row(wrap: true)
      row << make_label(label, size: 11_f32)
      choices.each do |tier|
        row << make_small_button(tier.capitalize, marked: tier == selected, test_id: "materials-quality-#{id}:#{tier}") do
          if tier != selected
            op = JSON.parse({"op" => "set_domain", key => tier}.to_json)
            apply_graph_ops([op], "Set #{label} quality to #{tier}")
          end
        end
      end
      panel << row
    end

    private def variant_budget_row(stats) : Entity
      row = make_row(wrap: true)
      row << make_label("#{stats.variant_count} variants · Budget", size: 11_f32)
      submit = ->(text : String) do
        budget = text.strip.to_i?
        if !budget || budget < 1
          context.report(D::Error.new("Variant budget must be a positive integer", code: "out_of_range", path: "variant_budget"))
        elsif budget != stats.variant_budget
          op = JSON.parse({op: "set_domain", variant_budget: budget}.to_json)
          apply_graph_ops([op], "Set variant budget")
        end
        nil
      end
      field, input = AnimationInspector.text_input(context.font, stats.variant_budget.to_s,
        grow: 1_f32, name: "Variant budget", test_id: "materials-variant-budget", &submit)
      input << U::SubmitOnEnter.new { submit.call(field.buffer.text) }
      row << input
      row
    end

    private def add_backend_badges(panel : Entity, compiled : D::MaterialGraphCompiler::CompileResult) : Nil
      panel << make_label(compiled.backends.any?(&.ok.nil?) ? "Targets · not built" : "Build targets", size: 12_f32)
      row = make_row(wrap: true)
      compiled.backends.each do |backend|
        badge = make_label("#{backend.backend}: #{backend.ok.nil? ? "—" : (backend.ok ? "OK" : "ERR")}", size: 11_f32, test_id: "materials-backend:#{backend.backend}")
        color = backend.ok.nil? ? MUTED : (backend.ok ? SUCCESS : DANGER)
        badge << U::BoxStyle.new(fill: color.with_alpha(0.16_f32), radius: 4_f32)
        row << badge
      end
      panel << row
    end

    private def add_exposed_params_section(panel : Entity, doc : D::MaterialGraphDocument) : Nil
      panel << make_label("Exposed Parameters (#{doc.parameters.size})", size: 12_f32)
      if doc.parameters.empty?
        panel << make_label("No exposed parameters yet", size: 11_f32, muted: true)
        return
      end
      doc.parameters.group_by(&.group).each do |group, parameters|
        panel << parameter_group(group, parameters.size)
        next if @collapsed_parameters.includes?(group)
        parameters.each do |param|
          row = make_row(wrap: true)
          row << make_small_button("#{param.name} (#{param.data_type}) = #{param.default.to_json}",
            test_id: "materials-param:#{param.name}") { focus_graph_node(param.node) }
          row << make_small_button("Unexpose", test_id: "materials-unexpose:#{param.name}") do
            apply_graph_ops([JSON::Any.new({"op" => JSON::Any.new("unexpose_parameter"), "name" => JSON::Any.new(param.name)})], "Unexpose #{param.name}")
          end
          panel << row
        end
      end
    end

    private def editable_ports(doc, node, spec)
      keys = node.inputs.keys + (spec.try(&.defaults.keys) || [] of String)
      if doc.is_a?(D::MaterialGraphDocument)
        doc.parameters.each { |param| keys << param.port if param.node == node.id }
      end
      keys.delete("stage") if node.type == "vertex_interpolator"
      keys.delete("precision") if node.precision_control?
      keys.uniq!
      keys
    end

    private def branch_picker(node, port, choices, caption = "Bake", current = node.branch_port) : Entity
      row = make_row(wrap: true)
      row << make_label(caption, size: 11_f32)
      choices.each do |label, branch, value|
        selected = current == branch
        row << make_small_button(label, marked: selected, test_id: "materials-branch:#{node.id}:#{branch}") do
          unless selected
            op = JSON.parse({op: "set_input", node: node.id, port: port, value: value}.to_json)
            apply_graph_ops([op], "Set #{node.id} to #{label}")
          end
        end
      end
      row
    end

    private def swizzle_picker(panel, node) : Nil
      mask = D::MaterialGraphNodes.swizzle_mask(node.inputs["mask"]?)
      panel << make_label("Output  ←  Source channel", size: 11_f32, muted: true)
      mask.each_char_with_index do |source, index|
        output = "RGBA"[index]
        row = make_row
        row << make_label("#{output} / #{"XYZW"[index]}", size: 11_f32)
        "xyzw".each_char_with_index do |channel, input|
          name = "RGBA"[input]
          row << make_small_button("#{name} / #{"XYZW"[input]}", marked: channel == source,
            accessible_name: "Output #{output} from #{name}", test_id: "materials-swizzle:#{node.id}:#{index}:#{channel}") do
            unless channel == source
              channels = mask.chars
              channels[index] = channel
              op = JSON.parse({op: "set_input", node: node.id, port: "mask", value: channels.join}.to_json)
              apply_graph_ops([op], "Set #{node.id} output #{output} from #{name}")
            end
          end
        end
        panel << row
      end
    end

    private def noise_controls(panel, node, ports)
      ports.delete("pattern")
      modes = [{"Free", "free", "free"}, {"Tile", "tile", "tile"}, {"Legacy", "legacy", "legacy"}]
      panel << branch_picker(node, "pattern", modes, "Pattern", node.noise_pattern)
      ports.delete("seed") if node.noise_pattern == "legacy"
      if node.noise_pattern == "tile"
        panel << make_label("Scale rounds to whole cells per UV tile", muted: true, size: 11_f32)
      end
      return if node.type == "noise_voronoi"
      ports.delete("octaves")
      choices = (1..6).map { |count| {count.to_s, count.to_s, count} }
      panel << branch_picker(node, "octaves", choices, "Octaves", node.noise_octaves.to_s)
      ports.delete("gain") if node.noise_octaves == 1
    end

    private def graph_input_hints(panel, node)
      case node.type
      when "surface_output", "decal_output", "terrain_layer_output", "unlit_output"
        panel << make_label("Scene Fog · 0 ignores fog, 1 follows the scene.", size: 11_f32, muted: true)
      when "sky_direction"
        panel << make_label("Apply to a 3D camera for a sky behind the scene.", size: 11_f32, muted: true)
      when "particle_info"
        panel << make_label("Age runs from 0 to 1 over a lifetime.", muted: true, size: 11_f32)
        panel << make_label("Local UV ignores flipbook tiles.", muted: true, size: 11_f32)
        panel << make_label("Preview loops once per second.", muted: true, size: 11_f32)
      when "terrain_splat"
        panel << make_label("Connect Weights to Terrain Blend.", muted: true, size: 11_f32)
        panel << make_label("Preview shows four corner masks.", muted: true, size: 11_f32)
      when "terrain_blend"
        panel << make_label("Layer values follow the color order.", muted: true, size: 11_f32)
      end
    end

    # Keep the finish together even when authored fields precede defaults.
    @show_finish = false

    private def physical_ports(panel, doc, node, ports)
      finish = %w[receive_shadow coat coat_roughness coat_normal]
      rest = ports - finish
      if doc.edges.any? { |edge| edge.to_node == node.id && edge.to_port == "diffuse_light" }
        return rest - %w[roughness metallic]
      end
      marker = @show_finish ? "▾" : "▸"
      panel << make_button("#{marker}  Shadows & clear coat", test_id: "materials-pbr-controls") do
        @show_finish = !@show_finish
        @inspected = nil
        invalidate
      end
      @show_finish ? finish + rest : rest
    end

    private def layer_ports(doc, node, ports)
      # Keep the overlay controls together. Connected base channels are
      # visible on the graph and should not offer ineffective overrides.
      ports.reject! do |port|
        port.ends_with?("_a") && doc.edges.any? { |edge| edge.to_node == node.id && edge.to_port == port }
      end
      ports.reject(&.ends_with?("_a")) + ports.select(&.ends_with?("_a"))
    end

    private def inspector_ports(panel, doc, node, spec)
      graph_input_hints(panel, node)
      ports = editable_ports(doc, node, spec)
      case node.type
      when "surface_output", "decal_output", "terrain_layer_output"
        ports = physical_ports(panel, doc, node, ports)
      when "layer_blend"
        ports = layer_ports(doc, node, ports)
      when "color_ramp"
        ports.delete("interpolation")
        ports.delete("stops")
        ramp_controls(panel, node)
      when "noise_value", "noise_perlin", "noise_voronoi"
        noise_controls(panel, node, ports)
      when "swizzle"
        swizzle_picker(panel, node)
      when "parallax_occlusion"
        ports.delete("channel")
        ports.delete("quality")
        channels = D::MaterialGraphNode::HEIGHT_CHANNELS.map { |name| {name.upcase, name, name} }
        levels = D::MaterialGraphNode::OCCLUSION_STEPS.map { |name, steps| {"#{name.capitalize} · #{steps}", name, name} }
        panel << branch_picker(node, "channel", channels, "Height", D::MaterialGraphNode::HEIGHT_CHANNELS[node.height_channel])
        panel << branch_picker(node, "quality", levels, "Layers", D::MaterialGraphNode::OCCLUSION_STEPS.key_for(node.occlusion_steps))
      when "transform_dir"
        ports.delete("space")
        current = node.inputs["space"]?.try(&.as_s?) || "tangent_to_world"
        choices = [{"Tangent → World", "tangent_to_world", "tangent_to_world"}, {"World → Tangent", "world_to_tangent", "world_to_tangent"}]
        panel << branch_picker(node, "space", choices, "Space", current)
      when "static_switch"
        ports.delete("default")
        panel << branch_picker(node, "default", [{"Off", "false_val", false}, {"On", "true_val", true}])
      when "quality_branch"
        ports.delete("tier")
        quality_branch_control(panel, doc, node)
      end
      ports
    end

    private def quality_branch_control(panel, doc, node)
      if doc.is_a?(D::MaterialGraphDocument) && (quality = doc.settings.quality)
        panel << make_label("Graph uses #{quality} quality", muted: true)
      else
        panel << branch_picker(node, "tier", [{"Low", "low", "low"}, {"High", "high", "high"}], "Fixed")
      end
    end

    private def add_selected_node_section(panel : Entity, doc : D::MaterialGraphDocument | D::MaterialFunctionDocument) : Nil
      nid = @selected_node_id || return
      node = doc.nodes[nid]? || return
      panel << make_label("Node: #{node.id} (#{node.type})", size: 12_f32, test_id: "materials-selected-node")
      if node.type == "vertex_interpolator"
        stage = node.interpolate? ? "vertex" : "pixel"
        choices = [{"Vertex", "vertex", "vertex"}, {"Pixel", "pixel", "pixel"}]
        panel << branch_picker(node, "stage", choices, "Evaluate", stage)
        hint = node.interpolate? ? "Blend vertex values across each triangle." : "Evaluate the input at each pixel."
        panel << make_label(hint, muted: true, size: 11_f32)
      end
      if node.precision_control?
        choices = [{"Inherit", "inherit", "inherit"}, {"Full", "full", "full"}, {"Half", "half", "half"}]
        panel << branch_picker(node, "precision", choices, "Precision", node.precision)
      end
      lighting_inspector(panel, doc, node)
      panel << graph_node_actions(node)
      spec = @node_registry.node?(node.type)
      add_output_picker(panel, node) if doc.is_a?(D::MaterialGraphDocument)
      return if function_fields(panel, doc, node)
      add_node_fields(panel, doc, node, spec)
    end

    private def add_node_fields(panel, doc, node, spec)
      nid = node.id
      inspector_ports(panel, doc, node, spec).each do |port|
        param = doc.parameters.find { |item| item.node == nid && item.port == port } if doc.is_a?(D::MaterialGraphDocument)
        val = param.try(&.default) || node.inputs[port]? || spec.try(&.defaults[port]?) || JSON::Any.new(nil)
        row = add_node_input(panel, doc, node, spec, port, val)
        add_input_binding(row, doc, node, spec, port, param)
        parameter_editor(panel, param) if param
      end
    end

    private def add_node_input(panel, doc, node, spec, port, val) : Entity
      nid = node.id
      row = make_row(wrap: true)
      panel << row
      row << make_label(spec.try(&.input?(port)).try(&.label) || port, size: 11_f32)
      if doc.edges.any? { |edge| edge.to_node == nid && edge.to_port == port }
        row << make_label("Driven by connection", muted: true)
      else
        texture_actions(panel, doc, nid, val) if port == "texture"
        numeric = val.as_f? || val.as_i64?
        target = numeric ? row : panel
        target << value_editor(val, port, "materials-input:#{nid}:#{port}", width: numeric ? 92_f32 : 260_f32) do |value|
          apply_graph_ops([JSON.parse({op: "set_input", node: nid, port: port, value: value}.to_json)], "Set #{nid}.#{port}")
        end
      end
      row
    end

    private def parameter_editor(panel : Entity, param : D::MaterialParameter) : Nil
      fields = {} of String => U::TextField
      feedback = make_row(wrap: true)
      commit = -> { submit_parameter(param, fields, feedback) }
      {"Name" => param.name, "Label" => param.label, "Group" => param.group}.each do |title, value|
        row = make_row
        parameter_field(row, fields, param, title, value, commit)
        panel << row
      end
      if param.data_type == "Float" && !param.toggle?
        limits = make_row
        parameter_field(limits, fields, param, "Min", param.minimum.to_s, commit)
        parameter_field(limits, fields, param, "Max", param.maximum.to_s, commit)
        panel << limits
      end
      row = make_row(wrap: true)
      row << make_small_button("Apply", test_id: "materials-rename:#{param.name}") { commit.call }
      row << make_label("Saved key · #{param.binding}", size: 11_f32, muted: true, test_id: "materials-binding:#{param.name}")
      panel << row
      panel << feedback
    end

    private def parameter_field(row, fields, param, title, value, commit)
      row << make_label(title, size: 11_f32)
      field, input = AnimationInspector.text_input(context.font, value, grow: 1_f32,
        name: "#{param.label} #{title}", test_id: "materials-param-#{title.downcase}:#{param.name}") { commit.call }
      input << U::SubmitOnEnter.new { commit.call }
      fields[title] = field
      row << input
    end

    private def submit_parameter(param, fields, feedback) : Nil
      clear_children(feedback)
      values = fields.transform_values(&.buffer.text.strip)
      changes = {} of String => JSON::Any
      changes["to"] = JSON::Any.new(values["Name"]) unless values["Name"] == param.name
      changes["label"] = JSON::Any.new(values["Label"]) unless values["Label"] == param.label
      changes["group"] = JSON::Any.new(values["Group"]) unless values["Group"] == param.group
      if values.has_key?("Min")
        limits = parameter_range(values["Min"], values["Max"])
        unless limits == (param.minimum ? [param.minimum, param.maximum] : nil)
          check_instance_limits(param, limits) if limits && limits.first < limits.last
          changes["range"] = JSON.parse(limits.to_json)
        end
      end
      return if changes.empty?
      changes["op"] = JSON::Any.new("set_parameter")
      changes["name"] = JSON::Any.new(param.name)
      transact_graph_ops([JSON::Any.new(changes)], "Edit #{param.name}")
    rescue error : D::Error
      feedback << make_label(error.message || "Invalid parameter", size: 11_f32,
        test_id: "materials-rename-error:#{param.name}")
    end

    # Only a tighter range can invalidate an existing material. Read open
    # drafts too, including bases whose values are inherited by other assets.
    private def check_instance_limits(param, limits)
      low, high = limits
      return if (min = param.minimum) && (max = param.maximum) && low <= min && high >= max
      session = context.session || return
      schema = D::MaterialAssets::PREFIX + (@open_reference || return)
      all_material_sources(session).each do |id, source|
        env = D::DataEnvelope.parse(source)
        next unless env.schema == schema
        value = env.value.try(&.[param.binding]?) || next
        number = D::AnimationFields.number(value, param.name)
        unless number.in?(low..high)
          raise D::Error.new("#{id} uses #{number} outside this range", code: "out_of_range", path: id)
        end
      end
    end

    private def parameter_range(low, high)
      return if low.empty? && high.empty?
      [low, high].map do |text|
        value = text.to_f64?
        raise D::Error.new("Enter two numbers or clear both limits", path: "range") unless value && value.finite?
        value
      end
    end

    private def graph_node_actions(node) : Entity
      row = make_row(wrap: true)
      if node.type == "function_call"
        row << make_small_button("Open function", test_id: "materials-open-function") { activate_graph_node(node.id) }
      end
      row << make_small_button("Trace inputs", test_id: "materials-upstream") { trace_graph(node.id, true) }
      row << make_small_button("Trace uses", test_id: "materials-downstream") { trace_graph(node.id, false) }
      row
    end

    private def texture_actions(panel, doc, nid, val)
      row = make_row(wrap: true)
      revision = doc.revision
      assign = ->(id : String) do
        if current_editable.try(&.asset_document.same?(doc)) && doc.revision == revision
          op = JSON.parse({op: "set_input", node: nid, port: "texture", value: id}.to_json)
          apply_graph_ops([op], "Set #{nid} texture")
        else
          context.log("The graph changed. Choose the texture again.")
        end
      end
      if context.asset_picker.provider
        row << make_small_button("Choose texture…", test_id: "materials-texture:#{nid}") do
          context.pick_asset("Material texture", kinds: ["texture"], &assign)
        end
      end
      unless val.as_s? == ""
        row << make_small_button("Clear", test_id: "materials-clear-texture:#{nid}") { assign.call("") }
      end
      panel << row
    end

    private def add_input_binding(row, doc, node, spec, port, param) : Nil
      if param
        row << make_label("Default for #{param.name}", size: 11_f32, muted: true)
      elsif doc.is_a?(D::MaterialGraphDocument) && (spec.try(&.input?(port)) || node.type == "texture_param")
        row << make_small_button("Expose", test_id: "materials-expose:#{node.id}:#{port}") do
          apply_graph_ops([JSON::Any.new({
            "op"   => JSON::Any.new("expose_parameter"),
            "node" => JSON::Any.new(node.id),
            "port" => JSON::Any.new(port),
            "name" => JSON::Any.new("#{node.id}_#{port}"),
          })], "Expose #{node.id}.#{port}")
        end
      end
    end

    private def validate_input(value : JSON::Any, parsed : JSON::Any) : Nil
      if parts = value.as_a?
        raise ArgumentError.new("Expected #{parts.size} numeric channels") unless parsed.as_a?.try { |items| items.size == parts.size && items.all? { |item| item.as_f? || item.as_i64? } }
      elsif value.as_f? || value.as_i64?
        raise ArgumentError.new("Expected a number") unless parsed.as_f? || parsed.as_i64?
      end
    end

    private def value_editor(value : JSON::Any, label : String, id : String, *, width = 260_f32, &commit : JSON::Any ->) : Entity
      initial = value.as_s? || value.to_json
      AnimationInspector.input_field(context.font, initial, width: width, placeholder: label, test_id: id) do |text|
        next if initial == text
        parsed = value.as_s? ? JSON::Any.new(text) : JSON.parse(text)
        validate_input(value, parsed)
        commit.call(parsed)
      rescue error : JSON::ParseException | ArgumentError | D::Error
        context.report(error)
      end
    end

    private def build_function_inspector(inspector : Entity, doc : D::MaterialFunctionDocument) : Nil
      inspector << make_label("Material Function: #{doc.name}", size: 13_f32)
      inspector << make_label("Category: #{doc.category}", size: 11_f32, muted: true)
      add_port_controls(inspector, doc)
      add_selected_node_section(inspector, doc)
      {"function_input" => doc.inputs, "function_output" => doc.outputs}.each do |kind, ports|
        input = kind == "function_input"
        heading = input ? "Inputs" : "Outputs"
        inspector << make_label("#{heading} (#{ports.size})", size: 12_f32)
        ports.each do |port|
          label = "#{port.name} · #{port.data_type}"
          label += " = #{port.default.to_json}" if input
          node = doc.nodes.values.find do |candidate|
            candidate.type == kind && (candidate.inputs["name"]?.try(&.as_s?) || candidate.id) == port.name
          end
          if node
            inspector << make_small_button(label, test_id: "materials-#{kind}:#{port.name}") { focus_graph_node(node.id) }
          else
            inspector << make_small_button("Restore #{port.name}", test_id: "materials-restore:#{kind}:#{port.name}") do
              insert_port_node(kind, port)
            end
          end
        end
      end
      inspector << make_label("Stock Templates", size: 12_f32)
      row = make_row(wrap: true)
      D::MaterialFunctionDocument::STOCK_TEMPLATES.each do |tpl|
        row << make_small_button(tpl, test_id: "materials-stock-fn:#{tpl}") { create_new_function(tpl, tpl) }
      end
      inspector << row
    end

    private def build_shader_inspector(inspector : Entity, doc : D::ShaderDocument,
                                       compiled : D::MaterialGraphCompiler::CompileResult) : Nil
      inspector << make_label("Slang Shader (#{doc.domain})", size: 13_f32)
      add_backend_badges(inspector, compiled)
      inspector << make_label("Reflected Uniforms (#{compiled.uniforms.size})", size: 12_f32)
      compiled.uniforms.each do |uniform|
        range_str = (uniform.minimum && uniform.maximum) ? " [#{uniform.minimum}..#{uniform.maximum}]" : ""
        inspector << make_label("#{uniform.label} (#{uniform.slang_type} #{uniform.name}#{range_str})", size: 11_f32,
          test_id: "materials-reflected:#{uniform.name}")
      end
      unless compiled.textures.empty?
        inspector << make_label("Reflected Textures (#{compiled.textures.size})", size: 12_f32)
        compiled.textures.each do |tex|
          inspector << make_label("#{tex.name} (binding #{tex.binding})", size: 11_f32)
        end
      end
    end

    # Bottom strip: live Shader Stats bar + toggleable Generated Slang viewer +
    # clickable Diagnostics list.
    private def bake_status(compiled) : String
      session = context.session || return "No project"
      bakes = session.registry.material_bakes
      return "Not baked" unless bakes.has_key?(compiled.id)
      return "Bake needs review" unless compiled.ok?
      bakes[compiled.id] == D::MaterialProgram.source_key(compiled) ? "Bake current" : "Rebake required"
    end

    private def rebuild_bottom_panel : Nil
      panel = @bottom_panel || return
      clear_children(panel)
      @generated_panel.try { |source| clear_children(source) }
      compiled = @last_compile

      bar = make_row(wrap: true)
      if compiled
        bar << make_label(bake_status(compiled), size: 11_f32, test_id: "materials-bake-status")
        s = compiled.stats
        warn = s.over_budget? ? " [OVER BUDGET]" : ""
        bar << make_label("Estimated ALU: #{s.alu_estimate} · Tex: #{s.texture_samples} · Uniforms: #{s.uniform_bytes} B · Variants: #{s.variant_count}/#{s.variant_budget}#{warn}",
          size: 11_f32, test_id: "materials-stats")
        add_compiled_counts(panel, bar, compiled)
        bar << make_small_button(@show_generated ? "Hide Generated Slang" : "Show Generated Slang",
          marked: @show_generated, test_id: "materials-toggle-generated") { toggle_generated }
        diag_count = compiled.diagnostics.size
        bar << make_label("Diagnostics: #{diag_count}", size: 11_f32, muted: diag_count == 0, test_id: "materials-diag-count")
      elsif @open_kind == D::MaterialFunctionDocument::KIND
        bar << make_label("Select an input or output in the inspector to find its node",
          size: 11_f32, muted: true, test_id: "materials-stats")
      else
        bar << make_label("Drag to orbit   ·   Use Selection to preview a scene mesh",
          size: 11_f32, muted: true, test_id: "materials-stats")
      end
      panel << bar
      @gpu_strip = nil
      @gpu_strip_key = nil
      if compiled || @open_kind == D::MaterialAssets::KIND
        strip = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, gap: 6_f32,
          grow: 1_f32, basis: 0_f32, min_width: 220_f32, min_height: 21_f32)))
        bar << strip
        @gpu_strip = strip
      end

      return unless compiled
      if !compiled.diagnostics.empty?
        messages = U::Widgets.scroll_view(L::Style.new(height: L::Length.points(84_f32), shrink: 0_f32, gap: 3_f32))
        panel << messages
        compiled.diagnostics.each_with_index do |diag, idx|
          loc = diag.node_id ? "node #{diag.node_id}" : (diag.line ? "line #{diag.line}" : diag.backend)
          messages << make_small_button("[#{diag.severity.upcase}] #{loc}: #{diag.message}",
            test_id: "materials-diag:#{idx}") { select_diagnostic(diag) }
        end
      end

      @generated_panel.try { |source| show_generated_source(source, compiled) }
    end

    private def show_generated_source(panel, compiled)
      if (target = @target_source) && (stage = selected_stage(compiled))
        source = compiled.target_sources["#{stage.program}:#{stage.stage}"]?.try(&.[target]?) || return
        language = target.in?("glsl", "essl") ? "glsl" : "slang"
        id = "materials-target-source"
      elsif @show_generated && !compiled.slang.empty?
        source = canvas_preview? ? (compiled.canvas_slang || compiled.slang) : compiled.slang
        language = "slang"
        id = "materials-generated-slang"
      else
        return
      end
      code_box = U::Widgets.scroll_view(L::Style.new(height: L::Length.points(140_f32), padding: 6_f32, gap: 2_f32, shrink: 0_f32))
      code_box << U::BoxStyle.new(fill: CARD_BG, radius: 4_f32, border: U::Border.new(1_f32, :border))
      code_box << U::Semantics.new(:text, source, test_id: id)
      label = context.workspace.code_pane.snippet(source, language, size: 11_f32).with_word_breaks
      code_box << U::Widgets.rich_text(label, U::Style.new(layout: L::Style.new(shrink: 0_f32, min_width: 0_f32), clip: true))
      panel << code_box
    end

    private def field_control(gui : U::Builder, session : ProjectSession, reference : String, field : D::Field) : Nil
      key = field.key
      if field.kind.color? && (channels = resolved_value(field).as_a?) && channels.size.in?(3, 4)
        gui.add(color_control(key, channels) { |changed| set_property(key, JSON::Any.new(changed)) })
      elsif options = field.options
        gui.row(gap: 3, wrap: true, shrink: 0) do
          options.each do |option|
            gui.add(make_small_button(option.capitalize, marked: resolved_value(field).as_s? == option, test_id: "materials-choice:#{key}:#{option}") { set_property(key, JSON::Any.new(option)) })
          end
        end
      elsif kind = field.reference_type
        reference_button(gui, kind, key, session, reference)
      elsif field.kind.boolean?
        fallback = -> { resolved_value(field).as_bool? || false }
        target = DocumentTarget.data_flag(session, reference, key, fallback: fallback, label: "Set #{field.label}")
        gui.checkbox(nil, U::Semantics.new(:checkbox, field.label, test_id: "materials-toggle:#{key}"), bind: target,
          width: 22, height: 22, padding: 2, shrink: 0)
      elsif field.kind.number? && (low = field.minimum) && (high = field.maximum) && high > low
        number_control(gui, session, reference, field, low, high)
      else
        gui.add(value_editor(resolved_value(field), key, "materials-value:#{key}") { |value| set_property(key, value) })
      end
    end

    private def number_control(gui, session, reference, field, low, high)
      key = field.key
      slider = gui.slider(low, U::Semantics.new(:slider, field.label, test_id: "materials-slider:#{key}"),
        minimum: low, maximum: high, step: field.step || 0, width: L::Length.percent(100_f32), height: 18, padding: 2, shrink: 0)
      state = slider[U::Interactive].state
      fallback = -> { (resolved_value(field).as_f? || resolved_value(field).as_i64?.try(&.to_f64) || low).to_f32 }
      held = -> { state.pressed? }
      @gestures << held
      target = DocumentTarget.data_number(session, reference, key, fallback: fallback,
        label: "Set #{field.label}", gesture: held)
      U.bind(slider, U::Bind.value(U::Amount, target))
    end

    private def color_control(key : String, channels : Array(JSON::Any), &commit : Array(JSON::Any) ->) : Entity
      values = channels.map { |item| item.as_f?.try(&.to_f32) || item.as_i64?.try(&.to_f32) || 0_f32 }
      row = make_row
      row << U::Semantics.new(:row, "Linear color", test_id: "materials-value:#{key}")
      swatch = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(24_f32),
        height: L::Length.points(24_f32), shrink: 0_f32)))
      swatch << U::BoxStyle.new(fill: Garnet::Color.new(values[0], values[1], values[2], values[3]? || 1_f32),
        radius: 4_f32, border: U::Border.new(1_f32, :border))
      row << swatch
      values.each_with_index do |value, index|
        channel = %w[R G B A][index]
        row << make_label(channel, size: 11_f32, muted: true)
        _, input = AnimationInspector.text_input(context.font, value.round(4).to_s, grow: 1_f32,
          name: channel, test_id: "materials-channel:#{key}:#{index}") do |text|
          context.workspace.command do
            number = text.to_f64
            raise ArgumentError.new("Use a channel between 0 and 1") unless number.finite? && number.in?(0.0..1.0)
            changed = channels.dup
            changed[index] = JSON::Any.new(number)
            commit.call(changed)
          end
        end
        row << input
      end
      row
    end

    private def reference_button(gui, kind, key, session, reference)
      current = @last_resolved[key]?.try(&.as_s?)
      prompt = key.starts_with?(D::MaterialLayers::ASSET) ? "Graph inputs · Choose material…" : "Choose #{kind}…"
      button = make_button(current || prompt, test_id: "materials-choose:#{key}") { choose_reference(key, kind, session, reference) }
      button << U::Droppable.new([AssetDrag::ASSETS], AssetDrag.accepts(-> { session.database.as(Content::AssetDatabase?) }, [kind], single: true))
      button[U::Interactive].state.on(:drop) do |event|
        payload = event.payload || next
        entry = AssetDrag.entries(session.database, payload).first? || next
        event.defer { assign_reference(key, entry.reference, session, reference) }
      end
      gui.add(button)
    end

    private def compatible_material?(resolver, key, session, reference, id)
      return resolver.valid_base?(reference, id) if key == "base"
      resolver.valid_layer?(session.data(reference).document.schema.id, key, id)
    end

    private def choose_reference(key, kind, session, reference)
      panel = @inspector_panel || return
      clear_children(panel)
      @inspected = nil
      panel << make_button("‹ Properties", test_id: "materials-picker-back") { invalidate }
      panel << make_label("Choose #{kind}")
      resolver = D::MaterialAssets::Resolver.new(session.registry, all_material_sources(session)) if key == "base" || key.starts_with?(D::MaterialLayers::ASSET)
      count = 0
      session.database.entries(kind).each do |item|
        next if item.reference == reference
        next if resolver && !compatible_material?(resolver, key, session, reference, item.reference)
        count += 1
        panel << make_button(item.reference, test_id: "materials-pick:#{item.reference}") do
          assign_reference(key, item.reference, session, reference)
        end
      end
      if resolver && count == 0
        message = key == "base" ? "No compatible base materials" : "No standard material fits these map slots"
        panel << make_label(message, muted: true)
      end
    end

    private def assign_reference(key, id, session, reference)
      return unless reference == @open_reference
      if key == "base" || key.starts_with?(D::MaterialLayers::ASSET)
        resolver = D::MaterialAssets::Resolver.new(session.registry, all_material_sources(session))
        unless compatible_material?(resolver, key, session, reference, id)
          raise ArgumentError.new("Choose a standard material that fits the layer's texture slots") unless key == "base"
          raise ArgumentError.new("Choose a valid material with the same shader outside this instance's descendants")
        end
      end
      set_property(key, JSON::Any.new(id))
      invalidate
    rescue error : ArgumentError | D::Error
      context.report(error)
    end

    private def origin(key : String) : String
      @last_origins[key]? || "default"
    end

    private def resolved_value(field : D::Field) : JSON::Any
      @last_resolved[field.key]? || field.default || JSON::Any.new(nil)
    end

    private def format_origin(origin : String) : String
      return "override" if origin == "override"
      return "inherited from #{origin.lchop("inherited:")}" if origin.starts_with?("inherited:")
      "default"
    end

    private def clear_children(entity : Entity) : Nil
      entity.children.to_a.each &.kill!
    end

    private def make_scroll(minimum = 0_f32) : Entity
      U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: minimum, min_height: 0_f32, basis: 0_f32, padding: 6_f32, gap: 4_f32))
    end

    private def make_row(*, wrap : Bool = false) : Entity
      U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: wrap, gap: 4_f32, shrink: 0_f32)))
    end

    private def make_label(text : String, *, size : Float32 = 12_f32, muted : Bool = false, test_id : String? = nil) : Entity
      color = muted ? MUTED : FOREGROUND
      entity = U::Widgets.label(U::Label.new(text, context.font, size, color),
        U::Style.new(layout: L::Style.new(padding: 2_f32, shrink: 0_f32), clip: true))
      entity << U::Semantics.new(:text, text, test_id: test_id)
      entity
    end

    private def make_button(gui : U::Builder, text : String, *, test_id : String? = nil, &block : ->) : Entity
      gui.add(make_button(text, test_id: test_id) { block.call })
    end

    private def make_button(text : String, *, marked : Bool = false, test_id : String? = nil, &block : ->) : Entity
      entity = U::Widgets.button(U::Label.new(text, context.font, 12_f32, FOREGROUND),
        U::Style.new(layout: L::Style.new(height: L::Length.points(24_f32), padding: 4_f32, shrink: 0_f32),
          clip: true, rounded_clip: false))
      entity << U::Semantics.new(:button, text, test_id: test_id)
      entity << U::BoxStyle.new(fill: marked ? Garnet::Color.srgb(0.38_f32, 0.28_f32, 0.21_f32) : CARD_BG,
        radius: 4_f32, border: U::Border.new(1_f32, marked ? Garnet::Color.srgb(0.91_f32, 0.65_f32, 0.44_f32) : :border))
      entity << U::Current.new if marked
      state = entity[U::Interactive].state
      state.on(:click) { |event| event.defer { context.workspace.command { block.call } } }
      entity
    end

    private def make_small_button(gui : U::Builder, text : String, *, test_id : String? = nil, &block : ->) : Entity
      gui.add(make_small_button(text, test_id: test_id) { block.call })
    end

    private def make_small_button(text : String, *, marked : Bool = false, test_id : String? = nil, accessible_name : String? = nil, &block : ->) : Entity
      entity = U::Widgets.button(U::Label.new(text, context.font, 11_f32, FOREGROUND),
        U::Style.new(layout: L::Style.new(height: L::Length.points(21_f32), padding: 3_f32, shrink: 0_f32),
          clip: true, rounded_clip: false))
      entity << U::Semantics.new(:button, accessible_name || text, test_id: test_id)
      entity << U::BoxStyle.new(fill: marked ? Garnet::Color.srgb(0.38_f32, 0.28_f32, 0.21_f32) : CARD_BG,
        radius: 4_f32, border: U::Border.new(1_f32, marked ? Garnet::Color.srgb(0.91_f32, 0.65_f32, 0.44_f32) : :border))
      entity << U::Current.new if marked
      state = entity[U::Interactive].state
      state.on(:click) { |event| event.defer { context.workspace.command { block.call } } }
      entity
    end
  end
end

module Garnet::Editor
  class MaterialsMode
    private def lighting_inspector(panel, doc, node)
      case node.type
      when "surface_output"
        row = make_row(wrap: true)
        if wire = doc.edges.find { |edge| edge.to_node == node.id && edge.to_port == "diffuse_light" }
          row << make_label("Custom lighting", size: 12_f32)
          row << make_small_button("Show source", test_id: "materials-light-source") { focus_graph_node(wire.from_node) }
          row << make_small_button("Use PBR", test_id: "materials-physical") do
            apply_graph_ops([JSON.parse({op: "disconnect", to: [node.id, "diffuse_light"]}.to_json)], "Restore physical lighting")
          end
        else
          row << make_label("PBR lighting", size: 12_f32)
          row << make_small_button("+ Toon lighting", test_id: "materials-toon") { add_toon_lighting(doc, node) }
        end
        panel << row
        if wire
          panel << make_label("Use PBR to edit the surface finish.", muted: true, size: 11_f32)
        end
      when "scene_light"
        panel << make_label("Inside Sum Lights, reads each light.", muted: true, size: 11_f32)
        panel << make_label("Elsewhere, reads the first light.", muted: true, size: 11_f32)
      when "sum_lights"
        panel << make_label("Adds response × radiance × shadow.", muted: true, size: 11_f32)
      end
    end

    # Insert an ordinary, editable graph in one undo step. The surface keeps
    # its albedo, indirect light, occlusion, emission and vertex displacement.
    private def add_toon_lighting(doc, output)
      editor = @graph_editor || return
      types = %w[scene_light step sum_lights]
      suffix = 1
      while types.any? { |type| doc.nodes.has_key?("#{type}#{suffix}") }
        suffix += 1
      end
      ids = types.map { |type| "#{type}#{suffix}" }
      specs = types.map { |type| @node_registry.node(type) }
      style = editor.style
      height = style.header_height + style.row_height * specs.first.outputs.size + NODE_PREVIEW_H + style.footer
      gap = 56.0
      x, y = MaterialGraphLayout.free_space(editor, specs.sum(&.width) + 2 * gap, height, before: editor.boxes[output.id].rect)
      ops = types.map_with_index do |type, i|
        op = JSON.parse({op: "add_node", id: ids[i], type: type, position: [x, y]}.to_json)
        x += specs[i].width + gap
        op
      end
      light, band, sum = ids
      ops << JSON.parse({op: "set_input", node: band, port: "edge", value: 0.5}.to_json)
      ops << JSON.parse({op: "connect", from: [light, "ndotl"], to: [band, "x"]}.to_json)
      ops << JSON.parse({op: "connect", from: [band, "out"], to: [sum, "response"]}.to_json)
      ops << JSON.parse({op: "connect", from: [sum, "rgb"], to: [output.id, "diffuse_light"]}.to_json)
      apply_graph_ops(ops, "Add toon lighting")
      editor.select_items(ids + [output.id])
      editor.frame_selection
      editor.select_items([band])
      sync_graph_selection
    end

    private def surface_stack(panel, doc)
      output = doc.nodes.values.find { |node| node.type == "surface_output" } || return
      layers = doc.surface_layers(output)
      header = make_row(wrap: true)
      header << make_label("Surface layers", size: 13_f32)
      header << make_small_button("+ Add layer", test_id: "materials-layer-add") do
        index = doc.next_layer_number
        id = "layer#{index}"
        apply_graph_ops([JSON.parse({op: "add_layer", id: id, title: "Layer #{index}"}.to_json)], "Add surface layer")
        @graph_editor.try { |editor| reveal_new_node(editor, id) }
      end
      panel << header
      if !layers.empty? || doc.settings.instance_layers?
        enabled = doc.settings.instance_layers?
        panel << make_small_button("Instance editing: #{enabled ? "On" : "Off"}", marked: enabled, test_id: "materials-layer-instances") do
          apply_graph_ops([JSON.parse({op: "set_domain", instance_layers: !enabled}.to_json)], "Change instance layer editing")
        end
        panel << make_label("Order and visibility add shader work.", muted: true) if enabled
      end
      layers.each_with_index do |node, index|
        row = make_row(wrap: true)
        row << make_small_button(node.title || node.id, marked: @selected_node_id == node.id,
          test_id: "materials-layer:#{node.id}") { focus_graph_node(node.id) }
        layer_move_button(row, node.id, "up") if index > 0
        layer_move_button(row, node.id, "down") if index + 1 < layers.size
        row << make_small_button("Remove", test_id: "materials-layer-remove:#{node.id}") do
          apply_graph_ops([JSON.parse({op: "remove_layer", id: node.id}.to_json)], "Remove surface layer")
        end
        panel << row
        layer_source_controls(panel, node) if doc.settings.instance_layers? && @selected_node_id == node.id
      end
      panel << make_label("A is the base. Mask reveals B.", muted: true) unless layers.empty?
    end

    private def layer_source_controls(panel, node)
      mode = node.inputs["layer_source"]?.try(&.as_s?) || "graph"
      panel << make_label("Instance source", size: 12_f32)
      choices = make_row(wrap: true)
      D::MaterialLayers::SOURCES.each_key do |name|
        title = name == "pbr" ? "PBR" : name.capitalize
        choices << make_small_button(title, marked: mode == name, test_id: "materials-layer-source:#{node.id}:#{name}") do
          op = JSON.parse({op: "set_input", node: node.id, port: "layer_source", value: name}.to_json)
          apply_graph_ops([op], "Set layer source")
        end
      end
      panel << choices
      hint = case mode
             when "values" then "Standard material without maps"
             when "color"  then "1 slot · Base color"
             when "pbr"    then "3 slots · Color, normal, ORM"
             when "full"   then "5 slots · PBR, occlusion, emission"
             else               "Use only the graph’s B inputs"
             end
      panel << make_label(hint, muted: true)
    end

    private def layer_move_button(row, id, direction)
      row << make_small_button(direction.capitalize, test_id: "materials-layer-#{direction}:#{id}") do
        apply_graph_ops([JSON.parse({op: "move_layer", id: id, direction: direction}.to_json)], "Move layer #{direction}")
      end
    end
  end
end
