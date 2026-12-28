require "garnet-ui-graph"
require "garnet-code-editor"
require "./modes"
require "./workspace"
require "./document_target"
require "./material_plugins"

module Garnet::Editor
  # Contributes "Open with Materials" for material, graph, function and shader assets.
  @[Plugin(id: "garnet.materials.contributions")]
  class MaterialsContributionsPlugin < WorkbenchPlugin
    MATERIAL_KINDS = {
      SceneData::MaterialAssets::KIND,
      SceneData::MaterialGraphDocument::KIND,
      SceneData::MaterialFunctionDocument::KIND,
      SceneData::ShaderDocument::KIND,
    }

    def contribute(context : Context) : Nil
      MATERIAL_KINDS.each do |asset_kind|
        context.contributions.open_with(asset_kind, "Materials") do |asset_id|
          if mode = context.plugins.mode?("materials").try(&.mode.as?(MaterialsMode))
            mode.open_asset(asset_id)
          end
          context.switch_mode("materials")
        end
      end
      context.contributions.status("materials") do
        mode = context.plugins.mode?("materials").try(&.mode.as?(MaterialsMode))
        mode.try(&.status_summary)
      end
    end
  end

  # Surface and shader authoring workbench:
  # - Left: searchable categorized library of Materials (`.material.json`),
  #   Material Graphs (`.matgraph.json`), Material Functions (`.matfn.json`),
  #   and Shaders (`.slang`), with "+ New" creators, type markers, and "Used by N".
  # - Center: `UIGraph::GraphEditor` for graphs & functions (with a node
  #   palette, per-node 2D previews, collapse-to-function, create instance),
  #   `CodeEditor::CodePane` for `.slang` with line-mapped diagnostics, or a
  #   PBR surface overview & inheritance chain for `.material.json`.
  # - Right top: drag-to-orbit 3D preview (Sphere, Cube, Plane/Quad, Cylinder,
  #   plugin shapes, custom mesh), lighting rigs (`Studio`, `Outdoor Sun`,
  #   `Dusk`, `Unlit`), and `DebugView3D` modes (`Lit`, `Albedo`, `Normals`,
  #   `Roughness`, `Metallic`, `UVs`, `Complexity`).
  # - Right bottom: bound PBR & uniform inspector with override markers/reset
  #   for instances, or domain/blend/exposed-params/node-inputs/4-backend status
  #   for graphs & shaders.
  # - Bottom strip: live Shader Stats (`ALU`, `Tex`, `Uniforms`, `Variants`),
  #   toggleable Generated Slang viewer, and clickable diagnostics.
  @[Mode(id: "materials", title: "Materials & Shaders", order: 16)]
  class MaterialsMode < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias G = Garnet::Graphics
    private alias D = Garnet::SceneData

    PREVIEW_SIZE      = 192
    DRAG_PREVIEW_SIZE =  64
    PREVIEW_INTERVAL  = 100.milliseconds
    NODE_PREVIEW_H    = 48.0

    private START = Time.instant

    FOREGROUND = Garnet::Color.srgb(0.92_f32, 0.94_f32, 0.96_f32)
    MUTED      = Garnet::Color.srgb(0.62_f32, 0.67_f32, 0.74_f32)
    ACCENT     = Garnet::Color.srgb(0.28_f32, 0.56_f32, 0.96_f32)
    SUCCESS    = Garnet::Color.srgb(0.32_f32, 0.80_f32, 0.48_f32)
    DANGER     = Garnet::Color.srgb(0.92_f32, 0.34_f32, 0.34_f32)
    WARNING    = Garnet::Color.srgb(0.94_f32, 0.72_f32, 0.28_f32)
    CARD_BG    = Garnet::Color.srgb(0.14_f32, 0.16_f32, 0.20_f32)

    getter open_reference : String? = nil
    getter open_kind : String? = nil
    getter preview_shape : Symbol = :sphere
    getter preview_lighting : Symbol = :studio
    getter? preview_fog = false
    getter preview_shadow : Symbol = :off
    getter preview_debug_view : Symbol = :lit
    getter preview_yaw : Float32 = 0.6_f32
    getter preview_pitch : Float32 = 0.45_f32
    property custom_preview_mesh : G::Mesh3D? = nil
    getter preview_image : G::Image? = nil
    getter last_chain : Array(String) = [] of String
    getter last_origins : Hash(String, String) = {} of String => String
    getter last_compile : D::MaterialGraphCompiler::CompileResult? = nil
    getter preview_renders = 0
    getter search_query : String = ""
    getter palette_query : String = ""
    getter? show_generated : Bool = false
    getter? show_palette : Bool = false
    getter? show_node_previews : Bool = true
    getter selected_node_id : String? = nil
    getter graph_editor : UIGraph::GraphEditor? = nil
    getter shader_code_pane : CodeEditor::CodePane? = nil
    getter node_registry : D::MaterialGraphNodes::Registry = D::MaterialGraphNodes::Registry.new
    property clock : Proc(Time::Span) = -> { Time.instant - START }

    @root : Entity?
    @assets_panel : Entity?
    @center_panel : Entity?
    @generated_panel : Entity?
    @preview_panel : Entity?
    @inspector_panel : Entity?
    @bottom_panel : Entity?
    @seen : UInt64?
    @queued_build = false
    @build_candidate : D::MaterialGraphCompiler::CompileResult?
    @build_after = Time::Span.zero
    @compiler_home = MaterialBuild.home
    @inspected : Tuple(String, String, UInt64)?
    @collapsed_parameters = Set(String).new
    @instance_base : Hash(String, JSON::Any)?
    @compare_base = false
    @overrides_only = false
    @resolution = 0_u64
    @last_resolved = {} of String => JSON::Any
    @center_key : Tuple(String, String, Array(String), Bool, Bool, String, Symbol)?
    @preview_panel_key : Tuple(Symbol, Symbol, Symbol, Array(Symbol), String?, Bool)?
    @header = ""
    @picture : Entity?
    @material : G::Material3D?
    @material_key = 0_u64
    @rendered : Tuple(UInt64, Int32)?
    @rendered_at : Time::Span?
    @gestures = [] of -> Bool
    @orbit_dragging = false
    @orbit_last : Tuple(Float32, Float32)? = nil
    @node_preview_cache = {} of String => G::Drawing
    @plugin_shapes = {} of Symbol => PreviewShape::Entry
    @graph_selection_rev = 0_u64
    @shader_synced_rev = 0_u64
    @shader_loaded_ref : String? = nil

    def setup : Nil
      load_material_plugins
      register_commands
    end

    private def load_material_plugins : Nil
      context.plugins.plugins(MaterialNode).each do |plugin|
        plugin.nodes.each { |spec| @node_registry.register_node(spec) }
      end
      context.plugins.plugins(MaterialDomain).each do |plugin|
        plugin.domains.each { |spec| @node_registry.register_domain(spec) }
      end
      context.plugins.plugins(PreviewShape).each do |plugin|
        plugin.shapes.each { |entry| @plugin_shapes[entry.id] = entry }
      end
    end

    private def register_commands : Nil
      c = context.commands
      register_layout_commands(c)
      m = "materials"
      c.register("materials.save", "Save Material Assets", category: "Materials", mode: m) { save }
      c.register("materials.undo", "Undo Material Edit", category: "Materials", mode: m) { history(true) }
      c.register("materials.redo", "Redo Material Edit", category: "Materials", mode: m) { history(false) }
      c.register("materials.arrange", "Arrange Material Nodes", category: "Materials", mode: m) { arrange_graph }
      c.register("materials.group", "Group Selected Material Nodes", category: "Materials", mode: m) { group_nodes }
      c.register("materials.note", "Add Material Graph Note", category: "Materials", mode: m) { add_note }
      c.register("materials.frame_all", "Frame Material Graph", category: "Materials", mode: m) { frame_material_graph }
      c.register("materials.save_preview", "Save Material Preview as PNG", category: "Materials", mode: m) { save_preview_png }
      c.register("materials.measure_gpu", "Measure / Cancel Material Preview GPU Time", category: "Materials", mode: m) { toggle_gpu_capture }
      c.register("materials.pin_gpu", "Pin / Clear Material GPU Baseline", category: "Materials", mode: m) { pin_gpu }
      c.register("materials.go_to_definition", "Go to Shader Definition", keys: ["f12"], category: "Materials", mode: m,
        enabled: -> { @shader_client.try(&.ready?) || false }) { @shader_code_pane.try(&.editor.go_to_definition) }
      c.register("materials.restart_slangd", "Restart Slang Language Server", category: "Materials", mode: m,
        enabled: -> { !@shader_code_pane.nil? }) { stop_shader_tools }
      c.register("materials.compile", "Compile Material / Shader", category: "Materials", mode: m) { compile_current }
      c.register("materials.check_bakes", "Check Saved Material Bakes", category: "Materials", mode: m) { check_bakes }
      c.register("materials.bake", "Bake Material for Game", category: "Materials", mode: m) { bake_current }
      c.register("materials.new_sky", "Create Sky Graph", category: "Materials", mode: m) do
        create_new_graph("sky", "post", template: "sky")
      end
      c.register("materials.new_fog_volume", "Create Fog Volume Graph", category: "Materials", mode: m) do
        create_new_graph("fog_volume", "volume", template: "fog_volume")
      end
      c.register("materials.new_soft_particle", "Create Soft Particle Graph", category: "Materials", mode: m) do
        create_new_graph("soft_particle", "unlit", template: "soft_particle")
      end
      c.register("materials.new_terrain_blend", "Create Terrain Blend Graph", category: "Materials", mode: m) do
        create_new_graph("terrain_blend", "terrain_layer", template: "terrain_blend")
      end
      c.register("materials.create_instance", "Create Material Instance", category: "Materials", mode: m) { create_instance }
      c.register("materials.preview_sphere", "Preview Material on Sphere", category: "Materials", mode: m) { self.preview_shape = :sphere }
      c.register("materials.preview_cube", "Preview Material on Cube", category: "Materials", mode: m) { self.preview_shape = :cube }
      c.register("materials.preview_fog", "Toggle Fog in Material Preview", category: "Materials", mode: m) { toggle_preview_fog }
      DEBUG_OPTIONS.each do |mode, label|
        c.register("materials.preview_view_#{mode}", "Material Preview · #{label}", category: "Materials", mode: m,
          enabled: -> { channel_available?(mode) && @open_kind != D::MaterialFunctionDocument::KIND }) do
          select_output(nil) if @preview_output
          @canvas_preview = false
          self.preview_debug_view = mode
        end
      end
      c.register("materials.preview_shadow_split", "Preview Received Shadows with Split Light", category: "Materials", mode: m) { choose_shadow(:split) }
      c.register("materials.preview_shadow_ground", "Preview Cast Shadows on the Ground", category: "Materials", mode: m) { choose_shadow(:ground) }
      c.register("materials.preview_shadow_off", "Turn Off Material Preview Shadows", category: "Materials", mode: m) { choose_shadow(:off) }
      c.register("materials.preview_plane", "Preview Material on Plane", category: "Materials", mode: m) { self.preview_shape = :plane }
      c.register("materials.preview_quad", "Preview Material on Quad", category: "Materials", mode: m) { self.preview_shape = :quad }
      c.register("materials.preview_cylinder", "Preview Material on Cylinder", category: "Materials", mode: m) { self.preview_shape = :cylinder }
      c.register("materials.show_counts", "Toggle Compiled Shader Statistics", category: "Materials", mode: m) { toggle_counts }
      c.register("materials.show_generated", "Toggle Generated Slang Panel", category: "Materials", mode: m) { toggle_generated }
      c.register("materials.batch_edit", "Batch Edit Materials by Base", category: "Materials", mode: m) { batch_edit_current }
    end

    def view : Entity
      @root ||= build_root
    end

    def activated : Nil
      invalidate
      refresh
    end

    def preview_shape=(shape : Symbol) : Symbol
      return @preview_shape unless valid_shape?(shape)
      @canvas_preview = false
      @custom_preview_mesh = nil
      @preview_shape = shape
      invalidate
      @preview_shape
    end

    private def toggle_preview_fog
      @preview_fog = !@preview_fog
      @preview_panel_key = nil
      invalidate
    end

    private def choose_shadow(mode : Symbol)
      @preview_shadow = mode
      unless mode == :off
        @preview_lighting = :studio if @preview_lighting == :unlit
        @preview_debug_view = :lit
      end
      @preview_panel_key = nil
      invalidate
    end

    def preview_lighting=(rig : Symbol) : Symbol
      return @preview_lighting unless D::MaterialAssets::LIGHTING_RIGS.includes?(rig)
      @preview_shadow = :off if rig == :unlit
      @preview_lighting = rig
      invalidate
      @preview_lighting
    end

    def preview_debug_view=(view_mode : Symbol) : Symbol
      return @preview_debug_view unless D::MaterialAssets::DEBUG_VIEWS.includes?(view_mode)
      @preview_shadow = :off unless view_mode == :lit
      @preview_debug_view = view_mode
      invalidate
      @preview_debug_view
    end

    def orbit(dyaw : Float32, dpitch : Float32) : Nil
      @preview_yaw += dyaw
      @preview_pitch = (@preview_pitch + dpitch).clamp(-1.45_f32, 1.45_f32)
      @material_key &+= 1
      @rendered = nil
      update_stage
    end

    def search_query=(query : String) : String
      @search_query = query
      if field = @search_field
        buf = field.buffer
        buf.replace_all(query)
        @search_field_rev = buf.revision
      end
      invalidate
      query
    end

    def palette_query=(query : String) : String
      @palette_query = query
      invalidate
      query
    end

    def toggle_generated : Bool
      @target_source = nil
      @show_generated = !@show_generated
      invalidate
      @show_generated
    end

    def toggle_palette : Bool
      @show_palette = !@show_palette
      invalidate
      @show_palette
    end

    def toggle_node_previews : Bool
      @show_node_previews = !@show_node_previews
      @graph_editor.try { |editor| editor.preview_height = @show_node_previews ? NODE_PREVIEW_H : 0.0 }
      invalidate
      @show_node_previews
    end

    def plugin_shapes : Array(PreviewShape::Entry)
      @plugin_shapes.values
    end

    @pending_collapse : Tuple(String, String, JSON::Any)?
    @pending_open : String?

    private def finish_import : Nil
      session = context.session || return
      return if session.refreshing?
      if pending = @pending_collapse
        @pending_collapse = nil
        ref, id, op = pending
        if session.database.entry?(id)
          session.transact("Collapse to Material Function", [TransactionPart.new(ref, [op])])
          invalidate
        end
      end
      if ref = @pending_open
        @pending_open = nil
        open_asset(ref) if session.database.entry?(ref)
      end
    rescue error : D::Error | ArgumentError | IO::Error
      context.report(error)
    end

    def refresh : Nil
      finish_import
      view
      ensure_default_open if @open_reference.nil?
      sync_search_input
      sync_shader_buffer_edits
      sync_graph_selection
      file = current_editable
      if file.nil?
        @open_reference = nil
        @open_kind = nil
      end
      sync_texture_cache
      sync_preview_layout
      signature = compute_signature(file)
      unless signature == @seen
        @seen = signature
        rebuild_assets_panel
        sync_canvas_preview(file)
        sync_output_preview(file)
        sync_playback(file)
        rebuild_preview_panel
        rebuild_active_workspace(file)
        rebuild_bottom_panel
      end
      fit_graph_viewport
      refresh_preview_time(file) if @time_dirty
      schedule_output_preview
      schedule_build
      update_preview
      sync_gpu_capture
    end

    private def schedule_build : Nil
      home = @compiler_home || return
      result = @last_compile || return
      return unless result.ok? && result.backends.any?(&.ok.nil?)
      unless result.same?(@build_candidate)
        @build_candidate = result
        @build_after = @clock.call + 350.milliseconds
      end
      return if @queued_build || dragging? || @clock.call < @build_after
      @queued_build = true
      context.workspace.queue_material_build(result.id, result, home) do
        @queued_build = false
        @inspected = nil
        @preview_panel_key = nil
        invalidate
      end
    end

    def dragging? : Bool
      @gestures.any?(&.call)
    end

    def save : Bool
      if @open_kind == D::ShaderDocument::KIND
        sync_shader_buffer_edits
      end
      file = current_editable || return false
      return false unless file.dirty?
      file.save
      context.log("Saved #{file.kind} #{file.reference}")
      invalidate
      context.workspace.refresh_toolbar
      true
    end

    def history(undo : Bool) : Bool
      if file = current_editable
        undo ? file.asset_document.undo : file.asset_document.redo
        sync_graph_editor_from_doc
        invalidate
        context.workspace.refresh_toolbar
      end
      true
    end

    def history_state : {Bool, Bool}?
      doc = current_editable.try(&.asset_document)
      {doc.try(&.can_undo?) || false, doc.try(&.can_redo?) || false}
    end

    def history_document : String?
      current_editable.try(&.reference)
    end

    def open_material(reference : String) : Nil
      open_asset(reference)
    end

    def open_asset(reference : String, *, follow_call : Bool = false) : Nil
      session = context.session || return
      sync_shader_buffer_edits
      entry = session.database.entry(reference)
      file = session.document(entry.reference)
      remember_graph
      select_output(nil) if @preview_output || @output_preview
      @callers.clear unless follow_call
      @find_field = nil
      @graph_snapshot = nil
      @gpu_size = nil
      @gpu_message = nil
      if entry.reference != @open_reference
        @gpu_baseline = nil
        @count_baseline = nil
        @count_stage = nil
        @target_source = nil
      end
      @stage = nil
      @base_stage = nil
      @base_material = nil
      @node_preview_cache.clear
      @graph_editor = nil
      @center_key = nil
      @inspected = nil
      @preview_panel_key = nil
      @canvas_preview = true
      @preview_playing = false
      @preview_time = 0_f32 unless follow_call
      @time_dirty = false
      @canvas_region = nil
      @batch = nil
      @open_reference = file.reference
      @open_kind = file.kind
      @docks.try(&.select(:workbench))
      @selected_node_id = nil
      @adding_port = nil
      @collapsed_parameters.clear
      @side_by_side = false
      @compare_base = false
      @overrides_only = false
      stop_shader_tools
      @shader_loaded_ref = nil
      @shader_code_pane = nil
      invalidate
    end

    def mode_state : JSON::Any
      file = current_editable
      buffer = @shader_code_pane.try(&.active_buffer)
      measurement = gpu_measurement_json if @context && context.workspace.mode == "materials"
      JSON.parse({document: @open_reference, kind: @open_kind, revision: file.try(&.asset_document.revision),
                  comparison: comparison_mode, material_preview: measurement, instance_layers: layer_snapshot(file),
                  ids: @graph_editor.try(&.selection.nodes.to_a), source_revision: buffer.try(&.revision),
                  range: buffer.try { |buf| [buf.selection.begin, buf.selection.end] }}.to_json)
    end

    private def layer_snapshot(file)
      return unless file.is_a?(DataFile) && file.kind == D::MaterialAssets::KIND
      schema = file.document.schema
      return unless schema.fields.any?(&.key.starts_with?(D::MaterialLayers::ORDER))
      session = context.session || return
      resolver = D::MaterialAssets::Resolver.new(session.registry, all_material_sources(session))
      _, values, origins = resolver.resolve_with_origins(file.reference)
      ordered_layers(schema, values).map do |field|
        key = D::MaterialLayers.enabled_key(field.key)
        asset = D::MaterialLayers.asset_key(field.key)
        {asset_key: schema.field?(asset) ? asset : nil, asset: values[asset]?, asset_origin: origins[asset]?,
         label: field.label, order_key: field.key, order: values[field.key]?, order_origin: origins[field.key]?,
         visibility_key: key, visible: values[key]?, visibility_origin: origins[key]?}
      end
    rescue D::Error | ArgumentError
      nil
    end

    def attachment_variant : String?
      @open_kind
    end

    def attachment_sources : Array(AttachmentSource)
      sources = [AttachmentSource.new(:file) { file_attachment }]
      if @open_kind == D::MaterialGraphDocument::KIND || @open_kind == D::MaterialFunctionDocument::KIND
        sources << AttachmentSource.new(:selection) { graph_attachment }
      elsif @open_kind == D::ShaderDocument::KIND
        sources << AttachmentSource.new(:selection) { shader_attachment }
      end
      sources
    end

    private def file_attachment : ModeAttachment
      sync_shader_buffer_edits
      file = current_editable || raise ArgumentError.new("Open a material, graph, function or shader first")
      ModeAttachment.new(File.basename(file.path), file.asset_document.to_json, [file.path],
        target: ModeAttachment.link("materials", [file.reference]))
    end

    private def shader_attachment : ModeAttachment
      file = current_editable || raise ArgumentError.new("Open a shader first")
      buffer = @shader_code_pane.try(&.active_buffer) || raise ArgumentError.new("Open a shader first")
      text = buffer.selected_text || raise ArgumentError.new("Select shader source first")
      range = buffer.selection
      anchor = ModeAttachment.byte_anchor(range, text)
      ModeAttachment.new("Selection · #{File.basename(file.path)}", text, source_path: file.path,
        target: ModeAttachment.link("materials", [file.reference, anchor]))
    end

    private def reveal_shader(reference, anchor)
      file = context.session.try(&.document(reference)) || return false
      source = @shader_code_pane.try(&.active_buffer).try(&.text) if @open_reference == reference
      source ||= file.asset_document.as(D::ShaderDocument).source
      first, last = ModeAttachment.resolve_bytes(anchor, source) || return false
      open_asset(reference) unless @open_reference == reference
      refresh
      pane = @shader_code_pane || return false
      buffer = pane.active_buffer || return false
      return false unless buffer.text == source
      buffer.select(last, first)
      pane.editor.ensure_cursor_visible
      pane.editor.sync_status
      true
    end

    private def graph_attachment : ModeAttachment
      file = current_editable || raise ArgumentError.new("Open a graph first")
      ids = @graph_editor.try(&.selection.nodes.to_a) || [] of String
      doc = file.asset_document
      if ids.empty? || !(doc.is_a?(D::MaterialGraphDocument) || doc.is_a?(D::MaterialFunctionDocument))
        raise ArgumentError.new("Select a graph node first")
      end
      nodes = ids.map { |id| doc.nodes[id]? || raise ArgumentError.new("Selection has changed") }
      edges = doc.edges.select { |edge| ids.includes?(edge.from_node) || ids.includes?(edge.to_node) }
      ModeAttachment.new(ids.join(", "), {asset: file.reference, nodes: nodes, edges: edges}.to_json,
        target: ModeAttachment.link("materials", [file.reference] + ids))
    end

    def reveal_reference(parts : Array(String)) : Bool
      session = context.session || return false
      reference = parts.first? || return false
      entry = session.database.entry?(reference) || return false
      return false unless MaterialsContributionsPlugin::MATERIAL_KINDS.includes?(entry.kind)
      ids = parts.skip(1)
      if entry.kind == D::ShaderDocument::KIND && ids.size == 1
        return reveal_shader(entry.reference, ids.first)
      end
      unless ids.empty?
        return false unless graph_nodes_exist?(session.document(entry.reference), ids)
      end
      open_asset(entry.reference)
      refresh
      unless ids.empty?
        graph = @graph_editor || return false
        graph.selection.replace(nodes: ids)
        graph.frame_selection
      end
      true
    end

    private def graph_nodes_exist?(file : EditableFile, ids : Array(String)) : Bool
      doc = file.asset_document
      return false unless doc.is_a?(D::MaterialGraphDocument) || doc.is_a?(D::MaterialFunctionDocument)
      ids.all? { |id| doc.nodes.has_key?(id) }
    end

    def checkpoint : Nil
      sync_shader_buffer_edits
    end

    def deactivated : Nil
      clear_preview_menus
      @preview_panel_key = nil
      stop_shader_tools
      if @gpu_capture
        # Hidden modes retain their UI tree. Remove the sampling clock now
        # so the editor can sleep before Materials is opened again.
        finish_gpu_capture(nil)
        refresh_gpu_strip
      end
      toggle_preview_playback if @preview_playing
      checkpoint
    end

    def set_property(key : String, value : JSON::Any) : Nil
      edit_data(D::DataOperation.set(nil, key, value), "Set #{key}")
    end

    def reset_override(key : String) : Nil
      edit_data(D::DataOperation.unset(nil, key), "Reset #{key}")
    end

    private def override_count : Int32
      @last_origins.count { |key, source| key != "base" && source == "override" }
    end

    private def preview_values
      @compare_base ? (@instance_base || @last_resolved) : @last_resolved
    end

    private def change_inheritance(reference : String, *, detach : Bool) : Nil
      return unless reference == @open_reference
      file = current_data_file || return
      base = file.document.values["base"]?.try(&.as_s?)
      return if base.nil? || base.empty?
      if detach
        session = context.session || return
        resolver = D::MaterialAssets::Resolver.new(session.registry, all_material_sources(session))
        values = resolver.independent_values(reference)
        label = "Make material independent"
      else
        values = {"base" => JSON::Any.new(base)}
        label = "Reset material overrides"
      end
      edit_data(D::DataOperation.set_row(nil, values), label)
      @side_by_side = false
      @compare_base = false
      @overrides_only = false
    rescue error : ArgumentError | D::Error
      context.report(error)
    end

    def apply_graph_ops(ops : Array(JSON::Any), label : String = "Edit Material Graph") : Nil
      transact_graph_ops(ops, label)
    rescue error : D::Error
      context.report(error)
    end

    private def transact_graph_ops(ops : Array(JSON::Any), label : String) : Nil
      return if ops.empty?
      file = current_editable || return
      session = context.session || return
      session.transact(label, [TransactionPart.new(file.reference, ops)])
      sync_graph_editor_from_doc
      invalidate
      context.workspace.refresh_toolbar
    end

    # Compiles the open material graph, shader, or material immediately.
    def compile_current : D::MaterialGraphCompiler::CompileResult?
      ref = @open_reference || return
      compiled = context.workspace.compile_material_asset(ref)
      @inspected = nil
      @preview_panel_key = nil
      @last_compile = compiled
      push_shader_diagnostics(compiled) if @open_kind == D::ShaderDocument::KIND
      invalidate
      compiled
    rescue error : Exception
      context.report(error)
      nil
    end

    # Take the designer directly to the first source that blocks a build.
    private def check_bakes : Nil
      session = context.session || return
      session.project.validate_material_bakes(session.database, session.registry)
      context.log("All required material bakes match the saved sources.")
    rescue error : D::Error
      if error.domain == D::MaterialProgram::KIND && (path = error.path)
        open_asset(path)
      end
      context.report(error)
    end

    # Persist the same program the live renderer uses for compiler-free playback.
    def bake_current : String
      session = context.session || raise ArgumentError.new("Open a project first")
      ref = @open_reference || raise ArgumentError.new("Open a graph or shader first")
      entry = session.database.entry(ref)
      unless entry.kind.in?(D::MaterialGraphDocument::KIND, D::ShaderDocument::KIND)
        raise ArgumentError.new("Only graphs and shaders can be baked")
      end
      raise ArgumentError.new("Save your edits before baking") unless session.saved?
      result = compile_current
      unless result && result.ok? && result.backends.all?(&.ok)
        raise ArgumentError.new("A successful native shader build is required to bake #{ref}")
      end
      content = bake_content(result, session.registry)
      path = entry.path + D::MaterialProgram::EXTENSION
      id = "program.#{ref}"
      if existing = session.database.entry?(id)
        unless existing.kind == D::MaterialProgram::KIND && existing.path == path
          raise ArgumentError.new("Another asset uses #{id}")
        end
        full = session.project.local_asset_path(path)
        Editor.write_atomic(full) { |io| io << content }
        session.refresh
      else
        write_and_track(session, id, D::MaterialProgram::KIND, path, content)
      end
      context.log("Baked #{ref} to #{path}")
      id
    end

    private def bake_content(result, registry) : String
      if other = result.alternate
        alternate = D::Registry.new
        home = MaterialBuild.home || raise ArgumentError.new("Missing material compiler")
        MaterialBuild.compile(other, alternate, home)
        unless other.ok? && other.backends.all?(&.ok)
          raise ArgumentError.new("Failed to compile the alternate tier for #{result.id}. #{other.diagnostics.first?.try(&.message)}")
        end
      end
      D::MaterialProgram.dump(result, registry, alternate: alternate)
    end

    # Creates a new `.material.json` instance backed by the currently open
    # `.material.json`, `.matgraph.json`, or `.slang` asset (or *base_ref*).
    def create_instance(base_ref : String? = @open_reference, *, id : String? = nil, path : String? = nil) : String?
      session = context.session || return
      source_ref = base_ref || return
      entry = session.database.entry(source_ref)
      slug = sanitize_slug(source_ref)
      new_id = id || unique_asset_id(session, "#{source_ref}_inst")
      new_path = path || unique_asset_path(session, "materials/#{slug}_inst", ".material.json")
      schema_id, values = instance_payload(session, entry)
      envelope = D::DataEnvelope.new(schema_id, 1, value: values)
      write_and_track(session, new_id, D::MaterialAssets::KIND, new_path, envelope.to_json_any.to_pretty_json + "\n")
      @pending_open = new_id
      context.log("Created material instance #{new_id} from #{source_ref}")
      new_id
    end

    # Creates a new standard PBR material asset.
    def create_new_material(name : String = "material") : String?
      session = context.session || return
      slug = sanitize_slug(name)
      id = unique_asset_id(session, "mat.#{slug}")
      path = unique_asset_path(session, "materials/#{slug}", ".material.json")
      session.create_data(id, path, D::MaterialAssets::STANDARD, table: false)
      @pending_open = id
      context.log("Created material #{id}")
      id
    end

    # Creates a new Material Graph (`.matgraph.json`) asset.
    def create_new_graph(name : String = "graph", domain : String = "surface", *, template : String? = nil) : String?
      session = context.session || return
      slug = sanitize_slug(name)
      id = unique_asset_id(session, "matgraph.#{slug}")
      path = unique_asset_path(session, "materials/#{slug}", ".matgraph.json")
      options = {"domain" => JSON::Any.new(domain)}
      options["template"] = JSON::Any.new(template) if template
      session.create_document(id, D::MaterialGraphDocument::KIND, path, options)
      @pending_open = id
      context.log("Created material graph #{id}")
      id
    end

    # Creates a new Material Function (`.matfn.json`) asset, optionally from a stock template.
    def create_new_function(name : String = "function", template : String? = nil) : String?
      session = context.session || return
      slug = sanitize_slug(template || name)
      id = unique_asset_id(session, "matfn.#{slug}")
      path = unique_asset_path(session, "materials/fn/#{slug}", ".matfn.json")
      opts = {"name" => JSON::Any.new(name)}
      opts["template"] = JSON::Any.new(template) if template
      session.create_document(id, D::MaterialFunctionDocument::KIND, path, opts)
      @pending_open = id
      context.log("Created material function #{id}")
      id
    end

    # Creates a new `.slang` shader asset.
    def create_new_shader(name : String = "shader") : String?
      session = context.session || return
      slug = sanitize_slug(name)
      id = unique_asset_id(session, "shader.#{slug}")
      path = unique_asset_path(session, "materials/shaders/#{slug}", ".material.slang")
      session.create_document(id, D::ShaderDocument::KIND, path)
      @pending_open = id
      context.log("Created shader #{id}")
      id
    end

    # Collapses the selected graph nodes into a `.matfn.json` asset and replaces
    # them with a `function_call` node.
    def collapse_selection_to_function(path : String? = nil) : Bool
      file = current_editable || return false
      doc = file.asset_document.as?(D::MaterialGraphDocument) || return false
      selected = @graph_editor.try(&.selection.nodes.to_a) || ((sel = @selected_node_id) ? [sel] : [] of String)
      return false if selected.empty?
      session = context.session || return false
      target_path = path || unique_asset_path(session, "materials/fn/collapsed_#{doc.revision + 1}", ".matfn.json")
      return false unless target_path.ends_with?(".matfn.json")
      return false if File.exists?(File.join(session.database.root, target_path))
      op = JSON::Any.new({
        "op"    => JSON::Any.new("collapse_to_function"),
        "nodes" => JSON::Any.new(selected.map { |id| JSON::Any.new(id) }),
        "path"  => JSON::Any.new(target_path),
      })
      candidate = D::MaterialGraphDocument.new(doc.tree, doc.node_registry)
      candidate.apply_json([op])
      fn_tree = candidate.collapsed_functions[target_path]
      id = unique_asset_id(session, "matfn.#{sanitize_slug(File.basename(target_path, ".matfn.json"))}")
      write_and_track(session, id, D::MaterialFunctionDocument::KIND, target_path, fn_tree.to_pretty_json + "\n")
      @pending_collapse = {file.reference, id, op}
      true
    end

    # Applies a property scale or override across every material whose `base`
    # chain includes *base_filter* (or all materials when empty) as ONE undoable
    # multi-document transaction.
    def batch_edit(base_filter : String, key : String, *, scale : Float64? = nil, value : JSON::Any? = nil) : Int32
      session = context.session || return 0
      sources = all_material_sources(session)
      resolver = D::MaterialAssets::Resolver.new(session.registry, sources)
      parts = [] of TransactionPart
      sources.keys.sort!.each do |id|
        next if !base_filter.empty? && !resolver.inheritance_chain(id).includes?(base_filter)
        _, resolved, _ = resolver.resolve_with_origins(id)
        next_val = if v = value
                     v
                   elsif sc = scale
                     cur = D::MaterialGraphNodes.extract_float(resolved[key]?, 0.5)
                     JSON::Any.new((cur * sc).clamp(0.0, 1.0).round(4))
                   else
                     next
                   end
        op = D::DataOperation.set(nil, key, next_val)
        parts << TransactionPart.new(id, [JSON.parse(op.to_json)])
      end
      return 0 if parts.empty?
      session.transact("Batch edit #{key} (#{parts.size} materials)", parts)
      invalidate
      context.workspace.refresh_toolbar
      parts.size
    end

    private def focus_graph_node(nid : String) : Nil
      ed = @graph_editor || return
      ed.select_items([nid])
      sync_graph_selection
      ed.frame_selection
      invalidate
    end

    # Jumps to the offending node (for graphs) or line (for `.slang`) of a diagnostic.
    def select_diagnostic(diag : D::MaterialGraphCompiler::CompileDiagnostic) : Nil
      if nid = diag.node_id
        focus_graph_node(nid)
      elsif (line = diag.line) && (pane = @shader_code_pane) && (buf = pane.active_buffer)
        offset = line_start_byte(buf.text, line)
        buf.set_cursor(offset)
      end
    end

    def status_summary : String?
      file = current_editable || return
      case file.kind
      when D::MaterialAssets::KIND
        overrides = override_count
        "Material #{file.reference} (#{file.as(DataFile).document.schema.id} · #{overrides} #{overrides == 1 ? "override" : "overrides"})"
      when D::MaterialGraphDocument::KIND
        stats = @last_compile.try(&.stats)
        alu = stats.try(&.alu_estimate) || 0
        "Graph #{file.reference} (ALU #{alu})"
      when D::MaterialFunctionDocument::KIND
        "Function #{file.reference}"
      when D::ShaderDocument::KIND
        ok = @last_compile.try(&.ok?) != false ? "Source checked" : "Errors"
        "Shader #{file.reference} (#{ok} · #{shader_tools_status})"
      end
    end

    private def instance_payload(session : ProjectSession, entry : Content::AssetDatabase::Entry) : Tuple(String, D::Registry::Values)
      values = D::Registry::Values.new
      case entry.kind
      when D::MaterialAssets::KIND
        doc = session.data(entry.reference).document
        values["base"] = JSON::Any.new(entry.reference)
        {doc.schema.id, values}
      when D::MaterialGraphDocument::KIND, D::ShaderDocument::KIND
        compiled = context.workspace.compile_material_asset(entry.reference, native: false)
        raise ArgumentError.new("Resolve shader errors before creating an instance") unless compiled.ok?
        # Only explicit edits belong to the instance. A copied graph setting
        # would mask all future changes to that setting in the source graph.
        schema_id = D::MaterialAssets::PREFIX + entry.reference
        {schema_id, values}
      else
        {D::MaterialAssets::STANDARD, values}
      end
    end

    private def write_and_track(session : ProjectSession, id : String, kind : String, path : String, content : String) : Nil
      full = session.project.local_asset_path(path)
      raise ArgumentError.new("Asset already exists") if File.exists?(full)
      Dir.mkdir_p(File.dirname(full))
      Editor.write_atomic(full) { |io| io << content }
      begin
        session.add_asset(id, kind, path)
      rescue error
        File.delete?(full)
        raise error
      end
    end

    private def unique_asset_id(session : ProjectSession, base : String) : String
      return base unless session.database.entry?(base)
      i = 2
      while session.database.entry?("#{base}_#{i}")
        i += 1
      end
      "#{base}_#{i}"
    end

    private def unique_asset_path(session : ProjectSession, prefix : String, ext : String) : String
      candidate = "#{prefix}#{ext}"
      return candidate unless File.exists?(File.join(session.database.root, candidate))
      i = 2
      while File.exists?(File.join(session.database.root, "#{prefix}_#{i}#{ext}"))
        i += 1
      end
      "#{prefix}_#{i}#{ext}"
    end

    private def sanitize_slug(text : String) : String
      slug = text.gsub(/[^A-Za-z0-9_-]/, "_").downcase
      slug.empty? ? "asset" : slug
    end

    private def edit_data(operation : D::DataOperation, label : String) : Nil
      file = current_data_file || return
      session = context.session || return
      session.transact(label, [TransactionPart.new(file.reference, [JSON.parse(operation.to_json)])])
      invalidate
      context.workspace.refresh_toolbar
    end

    private def valid_shape?(shape : Symbol) : Bool
      D::MaterialAssets::PREVIEW_SHAPES.includes?(shape) || @plugin_shapes.has_key?(shape)
    end

    private def invalidate : Nil
      @seen = nil
    end

    private def all_library_entries : Array(Content::AssetDatabase::Entry)
      session = context.session || return [] of Content::AssetDatabase::Entry
      MaterialsContributionsPlugin::MATERIAL_KINDS.flat_map { |k| session.database.entries(k) }
    end

    private def ensure_default_open : Nil
      first = all_library_entries.first? || return
      open_asset(first.reference)
    end

    private def current_editable : EditableFile?
      ref = @open_reference || return
      session = context.session || return
      return unless session.database.entry?(ref)
      session.document(ref)
    rescue
      nil
    end

    private def current_data_file : DataFile?
      current_editable.as?(DataFile)
    end

    private def all_material_sources(session : ProjectSession) : Hash(String, String)
      Workspace.material_sources(session)
    end

    @preview_textures : D::MaterialGraphPreview::TextureCache?
    @texture_stamp : UInt64?

    private def sync_texture_cache
      session = context.session || return
      stamp = {session.database.object_id, session.database.revision, session.registry.object_id}.hash
      return if stamp == @texture_stamp
      @texture_stamp = stamp
      @preview_textures = D::MaterialGraphPreview::TextureCache.new(session.registry.material_textures)
      @node_preview_cache.clear
      @output_stamp = nil
      @output_preview = nil if @output_preview.try(&.image)
      invalidate
    end

    private def compute_signature(file : EditableFile?) : UInt64
      session = context.session
      entries = all_library_entries
      revisions = if session
                    entries.map do |entry|
                      open = session.open_document?(entry.reference)
                      open ? open.asset_document.revision : entry.revision.hash
                    end
                  else
                    [] of UInt64
                  end
      {@open_reference, @open_kind, session.try(&.registry.object_id), file.try(&.asset_document.revision) || 0_u64, file.try(&.dirty?) || false,
       @preview_shape, @preview_lighting, @preview_debug_view, @show_generated, @show_palette,
       @show_node_previews, @search_query, @palette_query, @selected_node_id,
       entries.map(&.reference), revisions, camera_selected?}.hash
    end

    private def live_preview?(material)
      canvas_preview? || (material.program && @stage == @picture) || (@stage && @preview_debug_view != :lit)
    end

    private def update_preview : Nil
      material = @material || return
      return if live_preview?(material)
      dragging = dragging?
      compact = dragging || (@preview_playing && !@preview_graph.nil?)
      return if preview_up_to_date?(compact)
      now = @clock.call
      return if dragging && (at = @rendered_at) && now - at < PREVIEW_INTERVAL
      size = compact ? DRAG_PREVIEW_SIZE : PREVIEW_SIZE
      custom_mesh = @plugin_shapes[@preview_shape]?.try(&.mesh) || @custom_preview_mesh
      alu = @last_compile.try(&.stats.alu_estimate) || 18
      image = D::MaterialAssets.preview(material, shape: @preview_shape, size: size,
        lighting: @preview_lighting, debug_view: @preview_debug_view,
        yaw: @preview_yaw, pitch: @preview_pitch, mesh: custom_mesh, alu_estimate: alu, surface: software_surface)
      @preview_image = image
      @rendered = {@material_key, size}
      @rendered_at = now
      @preview_renders += 1
      show_preview(image)
    end

    private def preview_up_to_date?(compact : Bool) : Bool
      shown = @rendered
      shown == {@material_key, PREVIEW_SIZE} || (compact && shown.try(&.[0]) == @material_key)
    end

    private def show_preview(image : G::Image) : Nil
      picture = @picture || return
      texture = G::Texture.new(image)
      region = G::TextureRegion.new(texture)
      picture << U::ContentPaint.new do |canvas, width, height|
        size = {width, height}.min
        next unless size > 0
        canvas.save do
          canvas.translate((width - size) / 2, (height - size) / 2)
          canvas.draw_image(region, size, size)
        end
      end
    end

    private def clear_preview : Nil
      @material = nil
      @preview_image = nil
      @rendered = nil
    end

    private def sync_graph_selection : Nil
      ed = @graph_editor || return
      rev = ed.selection.revision
      return if rev == @graph_selection_rev
      @graph_selection_rev = rev
      @inspected = nil
      @selected_node_id = ed.selection.nodes.first?
      invalidate
    end

    private def sync_graph_editor_from_doc : Nil
      ed = @graph_editor || return
      file = current_editable || return
      doc = file.asset_document
      return unless doc.is_a?(D::MaterialGraphDocument) || doc.is_a?(D::MaterialFunctionDocument)
      sync_preview_functions(doc)
      key = {doc.object_id, doc.revision, @preview_function_stamp}
      return if @graph_snapshot == key
      view = GraphView.capture(ed)
      ed.graph = doc.to_ui_graph(@preview_functions)
      view.restore(ed)
      @graph_snapshot = key
      @node_preview_cache.clear
      sync_graph_selection
    end

    private def sync_shader_buffer_edits : Nil
      return unless @open_kind == D::ShaderDocument::KIND
      pane = @shader_code_pane || return
      buf = pane.active_buffer || return
      return if buf.revision == @shader_synced_rev
      @shader_synced_rev = buf.revision
      file = current_editable || return
      doc = file.asset_document.as?(D::ShaderDocument) || return
      return if doc.source == buf.text
      session = context.session || return
      op = JSON::Any.new({"op" => JSON::Any.new("set_source"), "source" => JSON::Any.new(buf.text)})
      session.transact("Edit Shader Source", [TransactionPart.new(file.reference, [op])])
      invalidate
    end

    private def push_shader_diagnostics(compiled : D::MaterialGraphCompiler::CompileResult) : Nil
      pane = @shader_code_pane || return
      buf = pane.active_buffer || return
      text = buf.text
      diags = compiled.diagnostics.map do |diag|
        ln = (diag.line || 1) - 1
        start_b = line_start_byte(text, diag.line || 1)
        end_b = {start_b + 8, text.bytesize}.min
        sev = diag.error? ? CodeEditor::LSP::Severity::Error : CodeEditor::LSP::Severity::Warning
        CodeEditor::EditorDiagnostic.new(start_b, end_b, ln, sev, diag.message, diag.backend)
      end
      pane.build_diagnostics = diags
    end

    private def line_start_byte(text : String, one_based_line : Int32) : Int32
      target = {one_based_line - 1, 0}.max
      offset = 0
      text.each_line(chomp: false).with_index do |line, idx|
        return offset if idx == target
        offset += line.bytesize
      end
      text.bytesize
    end
  end
end

require "./material_graph_navigation"
require "./materials_ramp"
require "./materials_mode_panels"
require "./material_shader_tools"
require "./material_layout"
require "./material_stage"
require "./material_output_preview"
require "./material_function_inspector"
require "./material_playback"
require "./material_gpu"
require "./material_counts"

require "./material_batch"
