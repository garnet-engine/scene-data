require "garnet-ui"
require "garnet-ui-timeline"
require "garnet-ui-graph"
require "garnet-animation"
require "../animation_assets"
require "../animator"
require "./modes"
require "./workspace"
require "./animation_icons"
require "./animation_graph_projection"
require "./animation_preview"
require "./animation_inspector"

module Garnet::Editor
  # Animation authoring mode (`order: 18`, between Assets and Code).
  #
  # - Hierarchical asset tree: **Controllers** (`.animgraph.json` state machines)
  #   with their referenced **Clips** (`.anim.json`) nested underneath, plus
  #   standalone clips.
  # - Unified timeline editor switching between Keyframe Dopesheet and Curves
  #   via a compact segmented icon control inside one shared chrome.
  # - Generic schema-driven component & property animation (`SceneData::Registry`)
  #   backing `garnet.animator` in both Scenes Preview and built games.
  @[Mode(id: "animation", title: "Animation", order: 18)]
  class AnimationMode < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias A = Garnet::Animation
    private alias TL = Garnet::UI::Timeline
    private alias UG = Garnet::UIGraph
    private alias D = Garnet::SceneData
    private alias UIHelp = AnimationInspector
    private alias Icons = AnimationIcons
    private alias Entity = Garnet::Entity

    enum ClipSubView
      Dopesheet
      Curves
      Skeleton
    end

    private PANEL_BG   = Garnet::Color.hex(0x1e2228)
    private ACTIVE_GRN = Garnet::Color.hex(0x52c480)
    private FADE_AMBER = Garnet::Color.hex(0xf6b47c)
    private REC_RED    = Garnet::Color.hex(0xf57c73)
    private REC_BG     = Garnet::Color.hex(0x3a2024)
    private REC_BORDER = U::Border.new(1_f32, Garnet::Color.hex(0xc95f56))
    private STAGED_BG  = Garnet::Color.hex(0x362c22)
    private SEG_BG     = Garnet::Color.hex(0x181c22)
    private SEG_EDGE   = U::Border.new(1_f32, Garnet::Color.hex(0x3b424d))
    @timeline_fit_wait = -1
    private TRACK_COL = 204_f32

    private TIMELINE_PALETTE = AnimationInspector::TIMELINE_PALETTE

    getter active_reference : String? = nil
    @ancestors = [] of String
    getter active_layer : String = "base"
    getter clip_sub_view : ClipSubView = ClipSubView::Dopesheet
    getter preview : AnimationPreview = AnimationPreview.new
    getter playhead : TL::Playhead = TL::Playhead.new
    getter timeline_selection : TL::Selection = TL::Selection.new
    getter timeline_axis : TL::TimeAxis = TL::TimeAxis.new
    getter timeline_snap : TL::SnapSettings = TL::SnapSettings.new

    @root : Entity?
    @docks : U::DockLayout?
    @toolbar : Entity?
    @status_banner : Entity?
    @assets_list : Entity?
    @params_slot : Entity?
    @stage_slot : Entity?
    @editor_subbar : Entity?
    @editor_host : Entity?
    @dopesheet_slot : Entity?
    @curves_slot : Entity?
    @curves_legend : Entity?
    @curves_host : Entity?
    @graph_slot : Entity?
    @blend_slot : Entity?
    @blend_state : String?
    @blend_grid = true
    @empty_slot : Entity?
    @inspector_scroll : Entity?
    @events_scroll : Entity?
    @asset_filter : U::TextField?

    @timeline_doc : TL::Document?
    @timeline_view : TL::TimelineView?
    @curve_editor : TL::CurveEditor?
    @isolated_curve : String? = nil
    @link_source : String?
    @property_picker_open = false
    @property_picker_query = ""
    @folded_sections = Set(String).new
    @collapsed_controllers = Set(String).new
    @needs_curve_frame = false
    @curve_frame_wait = 0
    @needs_graph_frame = false
    @graph_frame_wait = 0
    @last_dock_title : String? = nil
    @graph_registry : UG::Registry = AnimationGraphProjection.registry
    @graph_editor : UG::GraphEditor?
    @canvas_graph : UG::Graph?
    @stage_attached = false
    @timeline_mounted = false
    @graph_mounted = false

    @seen_toolbar : UInt64?
    @seen_banner : UInt64?
    @seen_legend : UInt64?
    @seen_assets : UInt64?
    @library_query = ""
    @library_page = 0
    private CLIPS_PER_PAGE = 80
    @seen_params : UInt64?
    @seen_inspector : UInt64?
    @seen_events : UInt64?
    @seen_editor_key : Tuple(String?, UInt64, ClipSubView, String, Bool, Bool, Bool)?
    @seen_clip_rev : Tuple(String, UInt64)?
    @seen_graph_rev : Tuple(String, String, UInt64)?
    @ui_revision = 0_u64
    @pending_open_ref : String? = nil
    @pending_open_kind : String? = nil
    @last_active_state : String? = nil

    def setup : Nil
      register_commands
      context.contributions.open_with(D::AnimClipDocument::KIND, "Open in Animation") do |reference|
        open_asset(reference)
        context.switch_mode("animation")
      end
      context.contributions.open_with(D::AnimGraphDocument::KIND, "Open in Animation") do |reference|
        open_asset(reference)
        context.switch_mode("animation")
      end
    end

    def view : Entity
      @root ||= build_root
    end

    def activated : Nil
      ensure_sandbox_attached
      auto_select_first_asset if @active_reference.nil?
      @preview.pause
      invalidate_all
      refresh
    end

    def deactivated : Nil
      @preview.pause
      @preview.gizmo.cancel
    end

    def save : Bool
      file = active_file || return false
      file.save
      context.log("Saved #{file.reference}")
      @ui_revision &+= 1
      true
    rescue error : Exception
      animation_error(error)
      true
    end

    def history(undo : Bool) : Bool
      file = active_file || return false
      changed = undo ? file.document.undo : file.document.redo
      if changed
        @ui_revision &+= 1
        context.workspace.refresh_toolbar
      end
      true
    end

    def history_state : {Bool, Bool}?
      file = active_file || return
      {file.document.can_undo?, file.document.can_redo?}
    end

    def history_document : String?
      active_file.try(&.reference)
    end

    def mode_state : JSON::Any
      file = active_file
      ids = active_clip_doc ? @timeline_selection.ids.to_a : @graph_editor.try(&.selection.nodes.to_a)
      JSON.parse({document: file.try(&.reference), kind: file.try(&.kind), revision: file.try(&.asset_document.revision),
                  layer: @active_layer, ids: ids, model: @preview.model_asset}.to_json)
    end

    private def clip_selection(file : EditableFile) : ModeAttachment
      mirror = @timeline_doc || raise ArgumentError.new("Select a timeline item first")
      items = @timeline_selection.ids.map do |id|
        item = mirror.item?(id) || raise ArgumentError.new("Timeline selection has changed")
        {id: id, kind: item.kind.to_s, track: item.track, time: item.time, label: item.label, value: item.value, data: item.data}
      end
      raise ArgumentError.new("Select a timeline item first") if items.empty?
      ModeAttachment.new("Timeline · #{file.reference}", {clip: file.reference, revision: file.asset_document.revision, items: items}.to_json,
        target: ModeAttachment.link("animation", [file.reference] + @timeline_selection.ids.to_a))
    end

    def attachment_sources : Array(AttachmentSource)
      [
        AttachmentSource.new(:file) { controller_attachment },
        AttachmentSource.new(:selection) { node_attachment },
      ]
    end

    private def controller_attachment : ModeAttachment
      file = active_file
      if file && file.document.is_a?(D::AnimClipDocument)
        return ModeAttachment.new(File.basename(file.path), file.document.tree.to_json, [file.path],
          target: ModeAttachment.link("animation", [file.reference]))
      end
      unless file && (document = file.document.as?(D::AnimGraphDocument))
        raise ArgumentError.new("Open an animation controller first.")
      end
      target = ModeAttachment.link("animation", [file.reference])
      ModeAttachment.new(File.basename(file.path), document.tree.to_json, [file.path], target: target)
    end

    private def node_attachment : ModeAttachment
      if (file = active_file) && file.document.is_a?(D::AnimClipDocument)
        return clip_selection(file)
      end
      graph_selection
    end

    private def graph_selection : ModeAttachment
      document = active_graph_doc || raise ArgumentError.new("Open an animation controller first.")
      editor = @graph_editor
      if !editor || editor.selection.nodes.empty? || @seen_graph_rev != {@active_reference, @active_layer, document.revision}
        raise ArgumentError.new("Select a state machine node first.")
      end
      layer = document.graph.region?(@active_layer) || raise ArgumentError.new("Unknown controller region")
      nodes = editor.selection.nodes.map do |id|
        node = editor.graph.node?(id) || raise ArgumentError.new("Select a state machine node first.")
        state = AnimationGraphProjection.state_name(editor.graph, id)
        transitions = layer.transitions.select { |transition| transition.from == state || transition.to == state } unless id == AnimationGraphProjection::ENTRY_ID
        {id: id, title: node.title, state: state.try { |name| layer.state(name).to_json_any },
         transitions: transitions.try(&.map(&.to_json_any))}
      end
      text = {controller: @active_reference, revision: document.revision, layer: @active_layer, initial_state: layer.initial_state, nodes: nodes}.to_json
      title = nodes.size == 1 ? "Node · #{nodes.first[:title]}" : "#{nodes.size} state machine nodes"
      states = nodes.map do |node|
        state = AnimationGraphProjection.state_name(editor.graph, node[:id])
        state ? state.sub(/^@/, "@@") : "@#{node[:id]}"
      end
      reference = @active_reference || raise ArgumentError.new("Open a controller first.")
      target = ModeAttachment.link("animation", [reference, @active_layer] + states)
      ModeAttachment.new(title, text, target: target)
    end

    def reveal_reference(parts : Array(String)) : Bool
      session = context.session || return false
      entry = session.database.entry?(parts.first) || return false
      case entry.kind
      when D::AnimClipDocument::KIND
        reveal_clip(session.document(entry.reference), parts.skip(1))
      when D::AnimGraphDocument::KIND
        reveal_graph(session.document(entry.reference), parts)
      else
        false
      end
    end

    private def reveal_clip(file : EditableFile, ids : Array(String)) : Bool
      clip = file.document.as(D::AnimClipDocument).clip
      unless ids.empty?
        items = TL::ClipProjection.contents(clip, frame_rate: clip.frame_rate)[2]
        return false unless ids.all? { |id| items.any?(&.id.==(id)) }
      end
      return false unless @active_reference == file.reference || open_asset(file.reference)
      select_panel(:timeline)
      sync_active_projections
      @timeline_selection.set(ids)
      @ui_revision &+= 1
      true
    end

    private def reveal_graph(file : EditableFile, parts : Array(String)) : Bool
      graph = file.document.as(D::AnimGraphDocument).graph
      layer = parts[1]? || graph.layers.first.name
      return false unless graph.region?(layer)
      # Canvas IDs can be reassigned when states have similar names. Look
      # up names in the live graph, including any unsaved controller edits.
      projected = AnimationGraphProjection.build(graph, layer, @graph_registry)
      ids = parts.skip(2).map do |name|
        case name
        when "@entry" then AnimationGraphProjection::ENTRY_ID
        when "@any"   then AnimationGraphProjection::ANY_ID
        else
          AnimationGraphProjection.node_id_for_state(projected, name.sub(/^@@/, "@")) || return false
        end
      end
      return false unless @active_reference == file.reference || open_asset(file.reference)
      select_panel(:timeline)
      select_layer(layer)
      sync_active_projections
      editor = @graph_editor || return false
      editor.selection.replace(nodes: ids)
      @frame_reference = !ids.empty?
      true
    end

    @frame_reference = false

    # Loads a scene node's model and authored components onto the sandbox stage
    # so any of its properties can be animated directly.
    def load_target_node(
      label : String?,
      model : String?,
      components : Hash(String, D::Registry::Values),
    ) : Nil
      ensure_sandbox_attached
      stop_comparison if @comparison
      @preview.load_target(label, model, components)
      invalidate_all
    end

    # Opens `.anim.json` or `.animgraph.json` asset *reference*.
    def open_asset(reference : String) : Bool
      session = context.session || return false
      entry = session.database.entry?(reference) || return false
      return false unless entry.kind == D::AnimClipDocument::KIND || entry.kind == D::AnimGraphDocument::KIND
      file = session.document(entry.reference)
      @graph_editor.try(&.selection.clear)
      @blend_state = nil
      @rig_mask = false
      stop_comparison if @comparison
      @animation_error = nil
      @workflow = false
      reset_audit
      @preview.prop_query = nil
      @paint_draft = nil
      @rig_joint = nil
      @rig_draft = nil
      @rig_search = ""
      @rig_field = "move"
      @rig_error = nil
      @active_reference = file.reference
      @preview.reset_document
      @track_settings.clear
      @timeline_view.try(&.organize(query: "", focus: nil, pinned: Set(String).new))
      @node_search = ""
      @playhead.time = 0.0
      @timeline_selection.clear
      @isolated_curve = nil
      @link_source = nil
      @property_picker_open = false
      @property_picker_query = ""
      @curve_editor.try(&.tracks=(nil))
      @curve_editor.try(&.clear_ghost)

      restore_saved_preview_target(entry)

      if file.document.is_a?(D::AnimClipDocument)
        @timeline_fit_wait = 2
        @needs_curve_frame = true
        @curve_frame_wait = 2
      elsif doc = file.document.as?(D::AnimGraphDocument)
        @ancestors.clear
        @preview.animation_set = nil
        @active_layer = doc.graph.layers.first.name
        @needs_graph_frame = true
        @graph_frame_wait = 2
      end
      invalidate_all
      context.workspace.refresh_toolbar
      true
    rescue error : Exception
      animation_error(error)
      false
    end

    # Creates a new blank `.anim.json` clip in the asset library and opens it.
    def create_new_clip(base_name : String = "new_clip") : String?
      session = context.session || return
      if session.refreshing?
        context.log("Wait for project asset import to finish before creating a clip")
        return
      end
      name, rel_path = next_asset_path(session, "animations", base_name, ".anim.json")
      id = "anim.#{name}"
      session.create_document(id, D::AnimClipDocument::KIND, rel_path, {
        "name"     => JSON::Any.new(name),
        "duration" => JSON::Any.new(1.0),
        "loop"     => JSON::Any.new(true),
      })
      @pending_open_ref = id
      @pending_open_kind = D::AnimClipDocument::KIND
      context.log("Created animation clip #{rel_path}")
      @ui_revision &+= 1
      id
    rescue error : Exception
      animation_error(error)
      nil
    end

    # Creates a new blank `.animgraph.json` state machine in the asset library and opens it.
    def create_new_graph(base_name : String = "new_graph") : String?
      session = context.session || return
      if session.refreshing?
        context.log("Wait for project asset import to finish before creating a state machine")
        return
      end
      name, rel_path = next_asset_path(session, "animations", base_name, ".animgraph.json")
      id = "animgraph.#{name}"
      default_clip = project_clip_references.first? || "idle"
      session.create_document(id, D::AnimGraphDocument::KIND, rel_path, {
        "clip" => JSON::Any.new(default_clip),
      })
      @pending_open_ref = id
      @pending_open_kind = D::AnimGraphDocument::KIND
      context.log("Created animation state machine #{rel_path}")
      @ui_revision &+= 1
      id
    rescue error : Exception
      animation_error(error)
      nil
    end

    # Keys the sandbox subject's current transform on the active clip at the playhead.
    def key_current_pose : Nil
      doc = active_clip_doc || return
      pose = @preview.current_subject_pose(doc.clip)
      @preview.clear_staged_pose
      record_pose_values(doc, pose)
    end

    def step_frames(frames : Int32) : Nil
      @preview.pause
      if doc = active_clip_doc
        @playhead.time = (@playhead.time + frames / doc.clip.frame_rate).clamp(0.0, doc.clip.duration)
        @ui_revision &+= 1
      end
    end

    def jump_to_start : Nil
      @preview.pause
      @preview.reset_time(@playhead)
      if doc = active_graph_doc
        @preview.restart_graph(doc.graph, context.workspace.animation_library)
      end
      @ui_revision &+= 1
    end

    def jump_to_end : Nil
      @preview.pause
      if doc = active_clip_doc
        @playhead.time = doc.clip.duration
        @ui_revision &+= 1
      end
    end

    def jump_marker(forward : Bool) : Nil
      doc = active_clip_doc || return
      times = doc.clip.markers.map(&.time).sort!
      return if times.empty?
      target = if forward
                 times.find { |time| time > @playhead.time + A::PropertyClip::TIME_EPSILON } || times.first
               else
                 times.reverse.find { |time| time < @playhead.time - A::PropertyClip::TIME_EPSILON } || times.last
               end
      @playhead.time = target
      @ui_revision &+= 1
    end

    def clip_sub_view=(mode : ClipSubView) : ClipSubView
      return mode if @clip_sub_view == mode
      @rig_draft = nil
      @clip_sub_view = mode
      if mode.curves?
        @needs_curve_frame = true
        @curve_frame_wait = 2
      end
      @seen_editor_key = nil
      @seen_legend = nil
      @ui_revision &+= 1
      mode
    end

    def graph_editor : UG::GraphEditor?
      @graph_editor
    end

    def timeline_view : TL::TimelineView?
      @timeline_view
    end

    def curve_editor : TL::CurveEditor?
      @curve_editor
    end

    def select_panel(id : Symbol) : Bool
      @docks.try(&.select(id)) || false
    end

    # Sets the 3D preview model asset (and persists it into the active asset's
    # `.garnet.json` sidecar so reopening restores the same target).
    def preview_model=(reference : String?) : String?
      @rig_joint = nil
      @rig_draft = nil
      @rig_field = "move"
      @rig_search = ""
      @rig_error = nil
      @seen_editor_key = nil
      stop_comparison if @comparison
      @preview.model_asset = reference
      persist_preview_target(reference)
      @ui_revision &+= 1
      reference
    end

    def select_key(path : String, time : Float64) : Bool
      mirror = @timeline_doc || return false
      match = mirror.items.find do |item|
        ref = TL::ClipProjection.key_ref(item)
        ref && ref.path == path && (ref.time - time).abs < A::PropertyClip::TIME_EPSILON
      end
      return false unless match
      @timeline_selection.set([match.id])
      @ui_revision &+= 1
      true
    end

    def set_parameter(name : String, value : JSON::Any) : Bool
      return false if @preview.review_index
      doc = active_graph_doc || return false
      param = doc.graph.parameters.find(&.name.==(name)) || return false
      @preview.tick_graph(@active_reference || "", doc.revision, doc.graph, context.workspace.animation_library)
      eval = @preview.evaluator || return false
      return false unless apply_parameter_value(eval, param, value)
      @ui_revision &+= 1
      true
    end

    private def apply_parameter_value(eval : A::GraphEvaluator, param : A::ParameterDef, value : JSON::Any) : Bool
      case param.kind
      when .float?
        num = value.as_f? || value.as_i64?.try(&.to_f64) || return false
        eval.set_float(param.name, num)
      when .bool?
        flag = value.as_bool?
        return false if flag.nil?
        eval.set_bool(param.name, flag)
      when .int?
        num = value.as_i64? || return false
        eval.set_int(param.name, num.to_i32)
      when .trigger?
        eval.fire_trigger(param.name)
      end
      true
    end

    def next_asset : Bool
      entries = animation_asset_entries
      return false if entries.empty?
      idx = entries.index { |entry| entry.reference == @active_reference }
      target = idx ? entries[(idx + 1) % entries.size] : entries.first
      open_asset(target.reference)
    end

    def preview_state_json : JSON::Any
      evaluator = @preview.evaluator if active_graph_doc && @preview.active_state(@active_layer)
      clock = @preview.reviewed_clock(@active_layer)
      time = clock.try(&.elapsed) || evaluator.try(&.state_time(@active_layer)) || @playhead.time
      JSON::Any.new({
        "reference"       => optional_json(@active_reference),
        "model"           => optional_json(@preview.model_asset),
        "playing"         => JSON::Any.new(@preview.playing?),
        "looping"         => JSON::Any.new(@preview.looping?),
        "time"            => JSON::Any.new(time.round(4)),
        "normalized_time" => JSON::Any.new(clock.try(&.normalized) || evaluator.try(&.normalized_time(@active_layer))),
        "trace"           => trace_json,
        "direction"       => JSON::Any.new(@preview.direction),
        "audition"        => JSON.parse(@preview.audition.to_json),
        "issues"          => JSON.parse(binding_issues.to_json),
        "sub_view"        => JSON::Any.new(@clip_sub_view.to_s.downcase),
        "active_layer"    => JSON::Any.new(@active_layer),
        "active_state"    => optional_json(@preview.active_state(@active_layer)),
        "outgoing_state"  => optional_json(@preview.outgoing_state(@active_layer)),
        "events"          => JSON::Any.new((@preview.review_index ? @preview.trace_frame.try(&.events.size) || 0 : @preview.event_log.size).to_i64),
      })
    end

    private def trace_json : JSON::Any
      frame = @preview.trace_frame || return JSON::Any.new(nil)
      AnimationMode.trace_data(frame, @preview.evaluator, @preview.review_index)
    end

    def self.trace_data(frame : A::TraceFrame, evaluator : A::GraphEvaluator?, index : Int32?) : JSON::Any
      decisions = frame.decisions.map do |decision|
        {layer: decision.layer, index: decision.index, from: decision.from, to: decision.to, reason: decision.reason}
      end
      poses = frame.poses.map do |pose|
        {layer: pose.layer, state: pose.state, alpha: pose.blend_alpha, weight: pose.weight, additive: pose.additive,
         outgoing: pose.from_samples.try(&.map { |sample| {clip: sample.clip, time: sample.time, weight: sample.weight} }),
         samples: pose.to_samples.map { |sample| {clip: sample.clip, time: sample.time, weight: sample.weight} }}
      end
      parameters = evaluator.try(&.graph.parameters).try(&.to_h { |param| {param.name, AnimationPreview.parameter_value(frame.parameters, param)} })
      events = frame.events.map { |event| {name: event.name, phase: event.phase, state: event.state, layer: event.layer, receiver: event.receiver, time: event.time} }
      clocks = frame.clocks.transform_values { |clock| {elapsed: clock.elapsed, normalized: clock.normalized, outgoing: clock.outgoing, progress: clock.progress} }
      JSON.parse({index: index, clocks: clocks, time: frame.time, decisions: decisions, poses: poses, parameters: parameters, events: events, advance_ns: frame.advance_ns}.to_json)
    end

    private def optional_json(value : String?) : JSON::Any
      value ? JSON::Any.new(value) : JSON::Any.new(nil)
    end

    def refresh : Nil
      ensure_sandbox_attached
      check_pending_open
      tick_active_preview
      @preview.fit_subject
      sync_active_projections
      refresh_toolbar
      refresh_status_banner
      refresh_assets_list
      refresh_params_panel
      refresh_editor_area
      refresh_curves_legend
      refresh_inspector
      refresh_events_panel
      apply_deferred_framing
    end

    # --- Preview & Document Sync ----------------------------------------------

    private def ensure_sandbox_attached : Nil
      return if @stage_attached
      slot = @stage_slot || return
      stage = @preview.ensure_stage(context) || return
      slot.children.to_a.each &.kill!
      slot << context.sandbox_view(stage, gizmo: @preview.gizmo)
      @stage_attached = true
    end

    private def check_pending_open : Nil
      pending = @pending_open_ref || return
      session = context.session || return
      return if session.refreshing?
      if session.database.entry?(pending)
        @pending_open_ref = nil
        @pending_open_kind = nil
        open_asset(pending)
        if @baked_ref == pending
          self.preview_model = @baked_target
          @baked_ref = @baked_target = nil
        end
      end
    end

    private def auto_select_first_asset : Nil
      session = context.session || return
      entry = session.database.entries(D::AnimGraphDocument::KIND).first? ||
              session.database.entries(D::AnimClipDocument::KIND).first?
      open_asset(entry.reference) if entry
    end

    private def restore_saved_preview_target(entry : Content::AssetDatabase::Entry) : Nil
      if saved = entry.settings["preview_target"]?.try(&.as_s?).try(&.presence)
        @preview.model_asset = saved
      end
    end

    private def persist_preview_target(reference : String?) : Nil
      ref = @active_reference || return
      session = context.session || return
      entry = session.database.entry?(ref) || return
      sidecar_path = File.join(session.database.root, "#{entry.path}.garnet.json")
      raw = if File.file?(sidecar_path)
              JSON.parse(File.read(sidecar_path)).as_h?.try(&.dup) || {} of String => JSON::Any
            else
              {"guid" => JSON::Any.new(entry.guid), "kind" => JSON::Any.new(entry.kind)}
            end
      settings = raw["settings"]?.try(&.as_h?).try(&.dup) || {} of String => JSON::Any
      if reference && !reference.empty?
        settings["preview_target"] = JSON::Any.new(reference)
      else
        settings.delete("preview_target")
      end
      raw["settings"] = JSON::Any.new(settings)
      return if File.file?(sidecar_path) && JSON.parse(File.read(sidecar_path)).as_h == raw
      File.write(sidecar_path, JSON::Any.new(raw).to_pretty_json + "\n")
    rescue IO::Error | JSON::ParseException
      nil
    end

    private def tick_active_preview : Nil
      @preview.rig_library = context.workspace.animation_library
      configure_rig_gizmo
      if clip_doc = active_clip_doc
        @preview.sync_bindings(context.document, clip_doc.revision, @active_reference || "") { [clip_doc.clip] }
        if recorded = @preview.tick_clip(@rig_draft || clip_doc.clip, @playhead)
          record_pose_values(clip_doc, recorded)
        end
        tick_comparison(@rig_draft || clip_doc.clip) if @comparison
      elsif graph_doc = active_graph_doc
        ref = @active_reference || ""
        library = context.workspace.animation_library
        @preview.sync_bindings(context.document, graph_doc.revision, ref, library.revision) do
          graph_binding_clips(graph_doc.graph, library)
        end
        @preview.tick_graph(ref, graph_doc.revision, graph_doc.graph, context.workspace.animation_library)
        cur_state = @preview.active_state(@active_layer)
        if cur_state != @last_active_state
          @last_active_state = cur_state
          @ui_revision &+= 1
        end
      end
    end

    private def graph_binding_clips(graph, library)
      variants = graph.sets[@preview.animation_set || ""]? || {} of String => String
      slots = (graph.layers + graph.machines.values).flat_map(&.states).reject(&.machine).flat_map { |state| collect_motion_clip_names(state.motion) }
      slots.uniq!.compact_map { |name| library.clip?(variants.fetch(name, name)) }
    end

    private def sync_active_projections : Nil
      if clip_doc = active_clip_doc
        ref = @active_reference || ""
        key = {ref, clip_doc.revision}
        if @seen_clip_rev != key
          @rig_draft = nil
          @seen_clip_rev = key
          sync_timeline_mirror(clip_doc.clip)
        end
      elsif graph_doc = active_graph_doc
        ref = @active_reference || ""
        unless graph_doc.graph.region?(@active_layer)
          select_layer(graph_doc.graph.layers.first.name)
        end
        key = {ref, @active_layer, graph_doc.revision}
        if @seen_graph_rev != key
          @seen_graph_rev = key
          sync_graph_canvas(graph_doc.graph)
        end
      end
    end

    @track_settings = {} of String => TL::Track

    private def sync_timeline_mirror(clip : A::PropertyClip) : Nil
      ruler, raw_tracks, items = TL::ClipProjection.contents(clip, frame_rate: clip.frame_rate)
      tracks = friendly_timeline_tracks(raw_tracks, clip).map do |track|
        prior = @track_settings[track.id]? || next track
        track.copy_with(collapsed: prior.collapsed, locked: prior.locked, muted: prior.muted, solo: prior.solo)
      end
      if mirror = @timeline_doc
        prior_selected = @timeline_selection.ids.dup
        prior_copy = TL::Document.new(mirror.ruler, mirror.tracks, mirror.items)
        next_ruler = TL::Ruler.new(clip.frame_rate, mirror.ruler.tempo, mirror.ruler.beats_per_bar,
          mirror.ruler.display, clip.duration)
        mirror.replace(next_ruler, tracks, items)
        followed = TL::ClipProjection.follow(prior_selected, prior_copy, mirror)
        @timeline_selection.set(followed)
      else
        mirror = TL::Document.new(ruler, tracks, items)
        @timeline_doc = mirror
        @timeline_view = build_timeline_view(mirror)
        @curve_editor = build_curve_editor(mirror)
      end
      @timeline_view.try(&.row_height=(clip.sprite ? 72.0 : 24.0))
    end

    private def friendly_timeline_tracks(tracks : Array(TL::Track), clip : A::PropertyClip) : Array(TL::Track)
      tracks.map do |track|
        if track.parent.nil?
          label = D::AnimationBinding.display_label(track.name, context.registry)
          if track.name.starts_with?(Model::RigMotion::PREFIX)
            field, _, joint = track.name.lchop(Model::RigMotion::PREFIX).partition('/')
            label = "#{joint}  ·  #{field.tr("_", " ").capitalize}"
          end
          held = clip.track?(track.name).try(&.held?)
          label += " (hold)" if held
          TL::Track.new(track.id, label, track.kind, track.parent, track.group, track.curve && !held,
            track.collapsed, track.muted, track.solo, track.locked, track.color, track.data)
        else
          track
        end
      end
    end

    private def build_timeline_view(mirror : TL::Document) : TL::TimelineView
      view = TL::TimelineView.new(mirror, context.font,
        selection: @timeline_selection, playhead: @playhead, axis: @timeline_axis,
        snap: @timeline_snap, palette: TIMELINE_PALETTE, header_width: TRACK_COL.to_f64,
        show_toolbar: false, cue_lanes: true)
      view.thumbnail = ->(item : TL::Item) {
        if item.track == "sprite"
          region = item.data["region"]?.try(&.as_a?)
          rect = region.try { |parts| {parts[0].as_f, parts[1].as_f, parts[2].as_f, parts[3].as_f} }
          @preview.sprite_region(item.data["column"].as_i, rect)
        end
      }
      timeline_menu(view)
      view.on_edit = ->(ops : Array(TL::Operation)) { handle_timeline_edit(ops); nil }
      view
    end

    private def build_curve_editor(mirror : TL::Document) : TL::CurveEditor
      editor = TL::CurveEditor.new(mirror, context.font,
        selection: @timeline_selection, playhead: @playhead, time_axis: @timeline_axis,
        snap: @timeline_snap, palette: TIMELINE_PALETTE, show_toolbar: false)
      timeline_menu(editor)
      editor.on_edit = ->(ops : Array(TL::Operation)) { handle_timeline_edit(ops); nil }
      editor
    end

    private def handle_timeline_edit(ops : Array(TL::Operation)) : Nil
      doc = active_clip_doc || return
      mirror = @timeline_doc || return
      if ops.all?(TL::Operation::SetTrack)
        mirror.apply(ops)
        @track_settings = mirror.tracks.to_h { |track| {track.id, track} }
        @ui_revision &+= 1
        return
      end
      return if ops.size == 1 && retime_one_key(doc, mirror, ops.first)
      working = TL::Document.new(mirror.ruler, mirror.tracks, mirror.items)
      working.apply(ops)
      updated_clip = TL::ClipProjection.clip(working, doc.clip)
      clip_ops = D::AnimClipDocument.operations(doc.clip, updated_clip)
      return if clip_ops.empty?
      apply_clip_operations(clip_ops)
    rescue error : Exception
      animation_error(error)
    end

    # A horizontal drag on one key retimes the whole property, including
    # all vector components. Reproject just that track so that neighboring
    # automatic tangents are current without rebuilding every other curve.
    private def retime_one_key(doc, mirror, edit) : Bool
      return false unless edit.is_a?(TL::Operation::SetItem) && edit.changes.size == 1
      time = edit.changes["time"]?.try(&.as_f?) || return false
      return false unless @seen_clip_rev == {@active_reference || "", doc.revision}
      item = mirror.item(edit.id)
      ref = TL::ClipProjection.key_ref(item) || return false
      track = doc.clip.track?(ref.path) || return false
      return true if (time - ref.time).abs < A::PropertyClip::TIME_EPSILON
      if track.keyframe?(time)
        raise ArgumentError.new("A key already exists on #{ref.path} at #{time}s. Choose an empty time.")
      end
      doc.retime(ref, time - ref.time)
      refresh_retimed_track(doc.clip, mirror, ref.path, item, time)
      @seen_clip_rev = {@active_reference || "", doc.revision}
      context.workspace.refresh_history_buttons
      true
    end

    private def refresh_retimed_track(clip, mirror, path, item, time)
      edited = clip.track?(path) || raise ArgumentError.new("Missing retimed track")
      partial = A::PropertyClip.new("channel", clip.duration, tracks: [edited])
      _, _, keys = TL::ClipProjection.contents(partial)
      mirror.replace_key_lanes(keys)
      @timeline_selection.set(@timeline_selection.ids.map do |id|
        id == item.id ? keys.find! { |key| key.track == item.track && (key.time - time).abs < A::PropertyClip::TIME_EPSILON }.id : id
      end)
    end

    private def sync_graph_canvas(graph : A::AnimationGraph) : Nil
      projected = AnimationGraphProjection.build(graph, @active_layer, @graph_registry)
      @canvas_graph = projected
      if editor = @graph_editor
        prev_nodes = editor.selection.nodes.dup
        prev_edges = editor.selection.edges.dup
        editor.graph = projected
        editor.selection.replace(nodes: prev_nodes, edges: prev_edges)
        editor.selection.prune(projected)
      else
        editor = UG::GraphEditor.new(projected, context.font)
        editor.snap = 10.0
        editor.on_edit = ->(ops : Array(UG::Operation)) { handle_graph_canvas_edit(ops); nil }
        editor.on_undo = -> { history(true); nil }
        editor.on_redo = -> { history(false); nil }
        editor.on_activate = ->(id : String) { open_state_clip(id); nil }
        editor.node_highlight = ->(node : UG::Node) { highlight_color_for(node) }
        @graph_editor = editor
      end
      layer = graph.region?(@active_layer) || graph.layers.first
      editor.minimap = layer.states.size > 5
      editor.edge_caption = ->(edge : UG::Edge) { route_caption(projected, layer, edge) }
    end

    private def route_caption(canvas : UG::Graph, layer : A::GraphLayer, edge : UG::Edge) : String?
      endpoints = AnimationGraphProjection.edge_endpoints(canvas, edge) || return
      rules = layer.transitions.select { |rule| {rule.from, rule.to} == endpoints }
      return "#{rules.size} rules" if rules.size > 1
      rules.first?.try { |rule| "#{rule.duration.round(3)}s" }
    end

    private def open_state_clip(id : String) : Nil
      canvas = @canvas_graph || return
      name = AnimationGraphProjection.state_name(canvas, id) || return
      layer = active_graph_doc.try(&.graph.region?(@active_layer)) || return
      state = layer.states.find(&.name.==(name)) || return
      if machine = state.machine
        select_layer(machine)
        return
      end
      clip = state.motion.clip || return
      session = context.session || return
      entry = index_clips(session.database.entries(D::AnimClipDocument::KIND))[clip]? || return
      open_asset(entry.reference)
    end

    private def highlight_color_for(node : UG::Node) : Garnet::Color?
      sname = node.properties["state"]?.try(&.as_s?) || return
      root = @ancestors.first? || @active_layer
      return ACTIVE_GRN if visible_state(root, @preview.active_state(root)) == sname
      return FADE_AMBER if visible_state(root, @preview.outgoing_state(root)) == sname
      nil
    end

    private def visible_state(root, path) : String?
      graph = active_graph_doc.try(&.graph) || return
      name = root
      path.try(&.split('/')).try &.each do |part|
        return part if name == @active_layer
        name = graph.region?(name).try(&.states.find(&.name.==(part))).try(&.machine) || return
      end
      nil
    end

    private def handle_graph_canvas_edit(ops : Array(UG::Operation)) : Nil
      doc = active_graph_doc || return
      canvas = @canvas_graph || return
      default_clip = project_clip_references.first? || "idle"
      graph_ops = AnimationGraphProjection.translate_operations(
        doc.graph, @active_layer, canvas, ops, default_clip: default_clip
      )
      return if graph_ops.empty?
      apply_graph_operations(graph_ops)
    rescue error : Exception
      animation_error(error)
    end

    private def record_pose_values(doc : D::AnimClipDocument, pose : Hash(String, Array(Float64))) : Nil
      return if pose.empty?
      time = @playhead.time.clamp(0.0, doc.clip.duration)
      values = {} of String => JSON::Any
      @preview.expand_pose(doc.clip, pose).each do |path, nums|
        next if doc.clip.links.any? { |link| D::AnimationBinding.resolve_track_path(link.target) == D::AnimationBinding.resolve_track_path(path) }
        values[path] = JSON::Any.new(nums.map { |num| JSON::Any.new(num.round(4)) })
      end
      return if values.empty?
      apply_clip_operations([JSON::Any.new({
        "op"     => JSON::Any.new("set_pose_key"),
        "time"   => JSON::Any.new(time),
        "values" => JSON::Any.new(values),
      })])
    end

    private def apply_clip_operations(ops : Array(JSON::Any)) : Nil
      file = active_file || return
      return unless file.document.is_a?(D::AnimClipDocument)
      file.document.apply_json(ops)
      @ui_revision &+= 1
      context.workspace.refresh_toolbar
    rescue error : Exception
      animation_error(error)
    end

    private def apply_graph_operations(ops : Array(JSON::Any)) : Nil
      file = active_file || return
      return unless file.document.is_a?(D::AnimGraphDocument)
      file.document.apply_json(ops)
      @preview.audition = nil
      @ui_revision &+= 1
      context.workspace.refresh_toolbar
    rescue error : Exception
      animation_error(error)
    end

    # --- Layout Construction --------------------------------------------------

    private def build_root : Entity
      animations_panel = build_animations_sidebar
      params_panel = build_parameters_sidebar
      stage_panel = build_stage_dock
      timeline_panel = build_timeline_dock
      inspector_panel = build_right_pane
      events_panel = build_events_pane

      panels = [
        U::DockPanel.new(:animations, U::Label.new("Animations", context.font, 14_f32), animations_panel),
        U::DockPanel.new(:parameters, U::Label.new("Parameters", context.font, 14_f32), params_panel),
        U::DockPanel.new(:stage, U::Label.new("Preview", context.font, 14_f32), stage_panel),
        U::DockPanel.new(:timeline, U::Label.new("Timeline", context.font, 14_f32), timeline_panel),
        U::DockPanel.new(:inspector, U::Label.new("Inspector", context.font, 14_f32), inspector_panel),
        U::DockPanel.new(:events, U::Label.new("Events", context.font, 14_f32), events_panel),
      ]
      docks = U::DockLayout.new(
        panels,
        underlined_tabs: true,
        collapsible_panels: [:animations, :parameters, :timeline, :inspector, :events],
        hide_collapsed_sidebars: true,
      )
      left_stack = U::DockStackState.new([:animations, :parameters], :animations)
      stage_stack = U::DockStackState.new([:stage], :stage)
      timeline_stack = U::DockStackState.new([:timeline], :timeline)
      center_split = U::DockSplitState.new(stage_stack, timeline_stack, 0.44_f32, vertical: true)
      right_stack = U::DockStackState.new([:inspector, :events], :inspector)
      docks.restore(U::DockSplitState.new(left_stack, U::DockSplitState.new(center_split, right_stack, 0.72_f32), 0.19_f32))
      @docks = docks
      @initial_layout = docks.snapshot
      @pending_layout.try { |state| restore_layout_state(state) }

      docks.entity << U::Semantics.new(:navigation, "Animation mode", test_id: "animation-mode")
      docks.entity
    end

    private def build_animations_sidebar : Entity
      pane = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 8_f32, gap: 8_f32),
        clip: true,
      ))

      filter_row = UIHelp.row(gap: 4_f32)
      filter, filter_entity = UIHelp.text_input(context.font, "", grow: 1_f32, name: "Filter animations",
        test_id: "anim-asset-filter") { |_| @ui_revision &+= 1 }
      @asset_filter = filter
      filter_row << UIHelp.text_label(context.font, "Search", muted: true)
      filter_row << filter_entity
      filter_row << UIHelp.action_button(context.font, "Setup", variant: :quiet, tooltip: "Layouts and keyboard shortcuts", test_id: "anim-setup") { toggle_workflow }
      pane << filter_row

      create_row = UIHelp.row(gap: 5_f32, wrap: true)
      create_row << UIHelp.icon_label_button(context.font, Icons::PLUS, "Controller",
        tooltip: "New state machine controller", test_id: "anim-new-graph", height: 28_f32) { create_new_graph }
      create_row << UIHelp.icon_label_button(context.font, Icons::PLUS, "Clip",
        tooltip: "New animation clip", test_id: "anim-new-clip", height: 28_f32) { create_new_clip }
      pane << create_row

      assets_scroll = U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 3_f32))
      @assets_list = assets_scroll
      pane << assets_scroll
      pane
    end

    private def build_parameters_sidebar : Entity
      params_scroll = U::Widgets.scroll_view(L::Style.new(
        grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32,
      ))
      @params_slot = params_scroll
      params_scroll
    end

    private def build_stage_dock : Entity
      stage_dock = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true,
      ))

      toolbar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, padding: 5_f32, gap: 4_f32, shrink: 0_f32, wrap: true),
      ))
      toolbar << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))
      toolbar << U::Semantics.new(:toolbar, "Animation transport controls")
      @toolbar = toolbar
      stage_dock << toolbar

      status_banner = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, padding: 4_f32, gap: 6_f32, shrink: 0_f32),
      ))
      status_banner << status_banner[U::Style].with_display(false)
      @status_banner = status_banner
      stage_dock << status_banner

      stage_slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        background: Garnet::Color.hex(0x16191f),
        clip: true,
      ))
      @stage_slot = stage_slot
      stage_dock << stage_slot
      stage_dock
    end

    private def build_timeline_dock : Entity
      bottom = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        background: PANEL_BG,
        clip: true,
      ))
      subbar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, padding: 5_f32, gap: 4_f32, shrink: 0_f32),
      ))
      subbar << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))
      @editor_subbar = subbar
      bottom << subbar

      editor_host = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true,
      ))
      dopesheet_slot = build_editor_slot(visible: false)
      curves_slot = build_curves_slot
      graph_slot = build_editor_slot(visible: false)
      empty_slot = build_editor_slot(visible: true)
      attach_empty_editor(empty_slot)

      @dopesheet_slot = dopesheet_slot
      @curves_slot = curves_slot
      @graph_slot = graph_slot
      blend_slot = build_editor_slot(visible: false)
      @blend_slot = blend_slot
      @empty_slot = empty_slot

      editor_host << dopesheet_slot
      editor_host << curves_slot
      editor_host << graph_slot
      editor_host << blend_slot
      editor_host << empty_slot
      @editor_host = editor_host
      bottom << editor_host
      bottom
    end

    private def build_curves_slot : Entity
      slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true,
      ))
      legend = U::Widgets.scroll_view(L::Style.new(
        width: L::Length.points(TRACK_COL), shrink: 0_f32, min_height: 0_f32, padding: 6_f32, gap: 3_f32,
      ))
      legend << U::BoxStyle.new(fill: TIMELINE_PALETTE.row, right: U::Border.new(1_f32, :border))
      @curves_legend = legend
      slot << legend

      host = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true,
      ))
      @curves_host = host
      slot << host
      slot << slot[U::Style].with_display(false)
      slot
    end

    private def build_editor_slot(*, visible : Bool) : Entity
      slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true,
      ))
      slot << slot[U::Style].with_display(visible)
      slot
    end

    private def set_slot_visible(slot : Entity?, visible : Bool) : Nil
      return unless slot
      slot << slot[U::Style].with_display(visible)
    end

    private def build_right_pane : Entity
      scroll = U::Widgets.scroll_view(L::Style.new(
        grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32,
      ))
      @inspector_scroll = scroll
      scroll
    end

    private def build_events_pane : Entity
      scroll = U::Widgets.scroll_view(L::Style.new(
        grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32,
      ))
      @events_scroll = scroll
      scroll
    end

    # --- Reactive Panel Refreshes ---------------------------------------------

    private def refresh_toolbar : Nil
      bar = @toolbar || return
      time_bucket = (@playhead.time * 20.0).round.to_i64
      key = {
        @active_reference,
        @preview.playing?,
        @preview.looping?,
        @preview.recording?,
        @preview.staged_pose?,
        @preview.speed,
        @preview.gizmo.tool,
        @preview.gizmo.space,
        @preview.model_asset,
        @preview.target_label,
        active_clip_doc.try(&.clip.duration),
        @preview.active_state(@active_layer),
        time_bucket,
        @ui_revision,
      }.hash
      return if key == @seen_toolbar
      @seen_toolbar = key
      rebuild_toolbar(bar)
    end

    private def rebuild_toolbar(bar : Entity) : Nil
      bar.children.to_a.each &.kill!
      font = context.font

      bar << UIHelp.icon_button(Icons::JUMP_START, shortcut_hint("jump_start", "Jump to start"), icon_size: 11_f32, test_id: "anim-jump-start") { jump_to_start }
      if active_clip_doc
        bar << UIHelp.icon_button(Icons::STEP_BACK, shortcut_hint("step_back", "Step back 1 frame"), icon_size: 11_f32, test_id: "anim-step-back") { step_frames(-1) }
      end
      bar << UIHelp.icon_button(@preview.playing? ? Icons::PAUSE : Icons::PLAY,
        shortcut_hint("play_toggle", @preview.playing? ? "Pause playback" : "Play animation"),
        marked: @preview.playing?, icon_size: 11_f32, test_id: "anim-play") { @preview.toggle_play; @ui_revision &+= 1 }
      if active_clip_doc
        bar << UIHelp.icon_button(Icons::STEP_FORWARD, shortcut_hint("step_forward", "Step forward 1 frame"), icon_size: 11_f32, test_id: "anim-step-forward") { step_frames(1) }
        bar << UIHelp.icon_button(Icons::JUMP_END, shortcut_hint("jump_end", "Jump to end"), icon_size: 11_f32, test_id: "anim-jump-end") { jump_to_end }

        bar << UIHelp.divider
        bar << UIHelp.icon_button(Icons::LOOP, @preview.looping? ? "Loop playback: On" : "Loop playback: Off",
          marked: @preview.looping?, test_id: "anim-loop") do
          @preview.looping = !@preview.looping?
          @ui_revision &+= 1
        end
      end
      bar << UIHelp.action_button(font, "#{@preview.speed}x",
        tooltip: "Cycle playback speed", test_id: "anim-speed") { cycle_speed }

      build_toolbar_readout(bar, font)
      bar << UIHelp.spacer
      bar << UIHelp.icon_button(Icons::FIT_ALL, "Frame preview subject", test_id: "anim-frame-subject") { @preview.frame_subject }
      build_toolbar_gizmo_and_model(bar, font)
    end

    private def build_toolbar_readout(bar : Entity, font : Garnet::Text::FontFamily) : Nil
      if clip_doc = active_clip_doc
        bar << UIHelp.text_label(font, "#{@playhead.time.round(2)}s / #{clip_doc.clip.duration.round(2)}s",
          size: 11_f32, color: UIHelp::ACCENT)
        bar << UIHelp.divider
        bar << UIHelp.icon_button(Icons::RECORD,
          shortcut_hint("record_toggle", @preview.recording? ? "Auto-Key ON (click to stop)" : "Auto-Key: record viewport/property edits automatically"),
          marked: @preview.recording?,
          color: @preview.recording? ? REC_RED : :muted, test_id: "anim-record") do
          @preview.recording = !@preview.recording?
          @ui_revision &+= 1
        end
        bar << UIHelp.icon_button(@preview.staged_pose? ? Icons::KEYFRAME : Icons::KEYFRAME_OUTLINE,
          shortcut_hint("key_pose", "Key current pose at #{@playhead.time.round(2)}s"),
          variant: @preview.staged_pose? ? :primary : :default, marked: @preview.staged_pose?,
          test_id: "anim-key-pose") { key_current_pose }
      elsif active_graph_doc
        active_name = @preview.active_state(@active_layer) || "idle"
        bar << UIHelp.divider
        bar << UIHelp.text_label(font, active_name, size: 11_f32, color: ACTIVE_GRN)
      end
    end

    private def build_toolbar_gizmo_and_model(bar : Entity, font : Garnet::Text::FontFamily) : Nil
      {
        {Icons::MOVE, "Move gizmo", "move", TransformTool::Move},
        {Icons::ROTATE, "Rotate gizmo", "rotate", TransformTool::Rotate},
        {Icons::SCALE, "Scale gizmo", "scale", TransformTool::Scale},
      }.each do |(icon, tip, id_suffix, tool)|
        bar << UIHelp.icon_button(icon, tip, marked: @preview.gizmo.tool == tool, test_id: "anim-tool:#{id_suffix}") do
          @preview.gizmo_tool = tool
          @rig_field = tool.rotate? ? "turn" : id_suffix if @clip_sub_view.skeleton?
          @ui_revision &+= 1
        end
      end

      world_space = @preview.gizmo.space.world?
      bar << UIHelp.icon_button(world_space ? Icons::WORLD_SPACE : Icons::LOCAL_SPACE,
        world_space ? "Gizmo space: World (click for Local)" : "Gizmo space: Local (click for World)",
        test_id: "anim-space") do
        @preview.gizmo_space = world_space ? TransformSpace::Local : TransformSpace::World
        @ui_revision &+= 1
      end

      bar << UIHelp.divider
      target_name = @preview.target_label || @preview.model_asset.try { |ref| File.basename(ref) }
      bar << UIHelp.icon_label_button(font, Icons::PICK_MODEL, target_name || "Model...",
        tooltip: target_name ? "Preview target: #{target_name} (click to change)" : "Pick 3D preview model",
        marked: !target_name.nil?, test_id: "anim-pick-model") do
        context.pick_asset("Preview Model", kinds: ["model"]) do |reference|
          self.preview_model = reference
        end
      end
      if target_name
        bar << UIHelp.icon_button(Icons::CLOSE_X, "Clear preview target", icon_size: 9_f32, color: :muted,
          test_id: "anim-clear-model") { self.preview_model = nil }
      end
    end

    # Hierarchical sidebar: State Machine Controllers with their Clips nested
    # beneath them, followed by Standalone Clips.
    private def refresh_assets_list : Nil
      list = @assets_list || return
      session = context.session || return
      query = @asset_filter.try(&.buffer.text.strip.downcase) || ""
      if @library_query != query
        @library_page = 0
        @library_query = query
      end
      # Scaling depends on open document count while idle, not project size.
      edited = session.document_ids.compact_map do |id|
        doc = session.open_document?(id).try(&.document)
        case doc
        when D::AnimGraphDocument then {id, doc.revision}
        when D::AnimClipDocument  then {id, doc.clip.duration}
        end
      end
      key = {session.database.object_id, session.database.revision,
             edited, query, @active_reference, @collapsed_controllers.to_a, @library_page,
             active_graph_doc.try(&.revision)}.hash
      return if key == @seen_assets
      @seen_assets = key

      list.children.to_a.each &.kill!
      populate_library(list, animation_asset_entries, query)
    end

    private def populate_library(list, entries, query) : Nil
      font = context.font
      graphs = entries.select { |entry| entry.kind == D::AnimGraphDocument::KIND }
      clips = entries.select { |entry| entry.kind == D::AnimClipDocument::KIND }
      clip_by_key = index_clips(clips)
      owned_clip_refs = Set(String).new

      if graphs.empty? && clips.empty?
        list << UIHelp.text_label(font, "No animations", size: 11_f32, muted: true)
        return
      end

      shown = 0
      unless graphs.empty?
        graphs.each do |graph_entry|
          child_clips = controller_clips(graph_entry, clip_by_key)
          child_clips.each { |clip_entry| owned_clip_refs << clip_entry.reference }
          matches_graph = matches_query?(graph_entry, query)
          matching_children = child_clips.select { |clip_entry| matches_query?(clip_entry, query) }
          next if !query.empty? && !matches_graph && matching_children.empty?

          list << UIHelp.library_heading(font, "Controllers") if shown == 0
          shown += 1
          render_controller_row(list, font, graph_entry, child_clips, query)
        end
      end

      standalone = clips.reject { |entry| owned_clip_refs.includes?(entry.reference) }
      visible_standalone = AnimationMode.search_clips(standalone, query)
      unless visible_standalone.empty?
        list << UIHelp.library_heading(font, "Clips")
        library_page(list, font, visible_standalone)
      end
      if shown == 0 && visible_standalone.empty?
        list << UIHelp.text_label(font, "No matching animations", muted: true)
      end
    end

    private def library_page(list, font, entries) : Nil
      pages = (entries.size + CLIPS_PER_PAGE - 1) // CLIPS_PER_PAGE
      @library_page = @library_page.clamp(0, pages - 1)
      if pages > 1
        bar = UIHelp.row
        bar << UIHelp.action_button(font, "‹", enabled: @library_page > 0, tooltip: "Previous clip page") { @library_page -= 1 }
        bar << UIHelp.flex_label(font, "#{@library_page + 1} / #{pages} · #{entries.size} clips")
        bar << UIHelp.action_button(font, "›", enabled: @library_page < pages - 1, tooltip: "Next clip page") { @library_page += 1 }
        list << bar
      end
      entries[@library_page * CLIPS_PER_PAGE, CLIPS_PER_PAGE].each { |entry| render_clip_row(list, font, entry, indent: 0_f32) }
    end

    private def render_controller_row(
      list : Entity,
      font : Garnet::Text::FontFamily,
      entry : Content::AssetDatabase::Entry,
      children : Array(Content::AssetDatabase::Entry),
      query : String,
    ) : Nil
      ref = entry.reference
      collapsed = @collapsed_controllers.includes?(ref) && query.empty?
      name = File.basename(entry.path, ".animgraph.json")

      row = UIHelp.row(gap: 2_f32)
      unless children.empty?
        row << UIHelp.icon_button(collapsed ? Icons::CHEVRON_RIGHT : Icons::CHEVRON_DOWN,
          collapsed ? "Expand clips" : "Collapse clips", variant: :quiet, size: 18_f32, icon_size: 10_f32, color: :muted) do
          @collapsed_controllers.delete(ref) unless @collapsed_controllers.add?(ref)
          @ui_revision &+= 1
        end
      end
      item = UIHelp.library_item(font, Icons::STATE_MACHINE, name, ref, entry.path, context.session, @active_reference == ref,
        children.size.to_s, UIHelp::ACCENT) { open_asset(ref) }
      asset_menu(item, ref, false)
      row << item
      list << row

      return if collapsed
      children.each do |clip_entry|
        next unless query.empty? || matches_query?(clip_entry, query) || matches_query?(entry, query)
        render_clip_row(list, font, clip_entry, indent: 18_f32)
      end
    end

    private def render_clip_row(
      list : Entity,
      font : Garnet::Text::FontFamily,
      entry : Content::AssetDatabase::Entry,
      *,
      indent : Float32,
    ) : Nil
      ref = entry.reference
      name = File.basename(entry.path, ".anim.json")
      row = UIHelp.row(gap: 0_f32)
      if indent > 0
        row << U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(indent + 20_f32), shrink: 0_f32)))
      end
      duration = context.workspace.animation_library.clip?(ref).try { |clip| "#{clip.duration.round(2)}s" }
      item = UIHelp.library_item(font, Icons::CLIP_ASSET, name, ref, entry.path, context.session, @active_reference == ref,
        duration, UIHelp::MUTED) { open_asset(ref) }
      asset_menu(item, ref, true)
      row << item
      list << row
    end

    private def index_clips(clips : Array(Content::AssetDatabase::Entry)) : Hash(String, Content::AssetDatabase::Entry)
      map = {} of String => Content::AssetDatabase::Entry
      clips.each do |entry|
        map[entry.reference] = entry
        map[entry.path] = entry
        map[File.basename(entry.path, ".anim.json")] ||= entry
      end
      map
    end

    private def controller_clips(
      graph_entry : Content::AssetDatabase::Entry,
      clip_by_key : Hash(String, Content::AssetDatabase::Entry),
    ) : Array(Content::AssetDatabase::Entry)
      graph = read_graph_for_hierarchy(graph_entry) || return [] of Content::AssetDatabase::Entry
      seen = Set(String).new
      result = [] of Content::AssetDatabase::Entry
      names = graph.sets.values.flat_map(&.values)
      (graph.layers + graph.machines.values).each do |layer|
        layer.states.each do |state|
          names.concat(collect_motion_clip_names(state.motion)) unless state.machine
        end
      end
      names.each do |key|
        if found = clip_by_key[key]?
          result << found if seen.add?(found.reference)
        end
      end
      result
    end

    private def collect_motion_clip_names(motion : A::StateMotion) : Array(String)
      if name = motion.clip
        [name]
      elsif b1 = motion.blend1d
        b1.samples.map(&.clip)
      elsif b2 = motion.blend2d
        b2.samples.map(&.clip)
      else
        [] of String
      end
    end

    private def read_graph_for_hierarchy(entry : Content::AssetDatabase::Entry) : A::AnimationGraph?
      session = context.session || return
      if open_file = session.open_document?(entry.reference)
        doc = open_file.document
        return doc.graph if doc.is_a?(D::AnimGraphDocument)
      end
      context.workspace.animation_library.graph?(entry.reference)
    rescue ArgumentError | JSON::ParseException | IO::Error
      nil
    end

    def self.search_clips(entries, query : String)
      term = query.downcase.strip
      return entries if term.empty?
      entries.select { |entry| matches_query?(entry, term) }
    end

    def self.matches_query?(entry, query : String) : Bool
      query.empty? || entry.path.downcase.includes?(query) || entry.reference.downcase.includes?(query) ||
        entry.labels.any?(&.downcase.includes?(query))
    end

    private def matches_query?(entry : Content::AssetDatabase::Entry, query : String) : Bool
      AnimationMode.matches_query?(entry, query)
    end

    private def refresh_params_panel : Nil
      slot = @params_slot || return
      graph_doc = active_graph_doc
      key = if graph_doc
              eval_vals = @preview.displayed_parameters.try do |params|
                graph_doc.graph.parameters.map do |param|
                  {param.name, AnimationPreview.parameter_value(params, param), @preview.review_index}
                end
              end
              {@active_reference, graph_doc.revision, eval_vals, @ui_revision}.hash
            else
              {nil, @ui_revision}.hash
            end
      return if key == @seen_params
      @seen_params = key

      slot.children.to_a.each &.kill!
      unless graph_doc
        slot << UIHelp.text_label(context.font, "No controller open", size: 11_f32, muted: true)
        return
      end
      UIHelp.build_parameters_panel(slot, context.font, graph_doc.graph, @preview, inspector_callbacks)
    end

    private def refresh_events_panel : Nil
      scroll = @events_scroll || return
      key = {@preview.event_log_revision, @preview.review_index, @ui_revision}.hash
      return if key == @seen_events
      @seen_events = key
      scroll.children.to_a.each &.kill!
      scroll << UIHelp.build_event_log_card(context.font, @preview, inspector_callbacks)
    end

    private def refresh_editor_area : Nil
      subbar = @editor_subbar || return
      rev = active_graph_doc.try(&.revision) || 0_u64
      snap_on = @timeline_snap.enabled?
      ripple_on = @timeline_view.try(&.ripple?) || false
      key = {@active_reference, rev, @clip_sub_view, @active_layer, snap_on, ripple_on, @property_picker_open}
      return if key == @seen_editor_key
      @seen_editor_key = key

      subbar.children.to_a.each &.kill!

      set_slot_visible(@blend_slot, false)
      if active_clip_doc
        update_timeline_dock_title("Timeline")
        mount_timeline_widgets
        attach_unified_clip_header(subbar)
        set_slot_visible(@dopesheet_slot, @clip_sub_view.dopesheet?)
        set_slot_visible(@curves_slot, @clip_sub_view.curves?)
        set_slot_visible(@graph_slot, false)
        set_slot_visible(@empty_slot, false)
      elsif graph_doc = active_graph_doc
        update_timeline_dock_title("State Machine")
        mount_graph_widget
        if @rig_mask
          subbar << UIHelp.action_button(context.font, "‹ States", test_id: "anim-close-mask") { toggle_rig_mask }
          show_skeleton(subbar)
          set_slot_visible(@graph_slot, false)
          set_slot_visible(@dopesheet_slot, false)
          set_slot_visible(@curves_slot, false)
          return
        end
        if show_blend_workspace(subbar, graph_doc.graph)
          set_slot_visible(@graph_slot, false)
          return
        end
        attach_graph_subbar(subbar, graph_doc.graph)
        set_slot_visible(@dopesheet_slot, false)
        set_slot_visible(@curves_slot, false)
        set_slot_visible(@graph_slot, true)
        set_slot_visible(@empty_slot, false)
      else
        update_timeline_dock_title("Timeline")
        set_slot_visible(@dopesheet_slot, false)
        set_slot_visible(@curves_slot, false)
        set_slot_visible(@graph_slot, false)
        set_slot_visible(@empty_slot, true)
      end
    end

    private def update_timeline_dock_title(title : String) : Nil
      return if @last_dock_title == title
      @last_dock_title = title
      @docks.try &.set_title(:timeline, U::Label.new(title, context.font, 14_f32))
    end

    private def refresh_status_banner : Nil
      banner = @status_banner || return
      clip_doc = active_clip_doc
      time_bucket = (@playhead.time * 10.0).round.to_i64
      mode = if @animation_error
               :invalid
             elsif clip_doc && @preview.recording?
               :recording
             elsif clip_doc && @preview.staged_pose?
               :staged
             else
               :hidden
             end
      key = {mode, time_bucket, @ui_revision}.hash
      return if key == @seen_banner
      @seen_banner = key

      banner.children.to_a.each &.kill!
      if mode == :hidden
        banner << banner[U::Style].with_display(false)
        return
      end

      banner << banner[U::Style].with_display(true)
      font = context.font
      if mode == :invalid
        banner << U::BoxStyle.new(fill: REC_BG, bottom: REC_BORDER)
        banner << UIHelp.flex_label(font, @animation_error.to_s, color: REC_RED, size: 12_f32)
        banner << UIHelp.icon_button(Icons::CLOSE_X, "Dismiss", test_id: "anim-dismiss-error") do
          @animation_error = nil
          @ui_revision &+= 1
        end
      elsif mode == :recording
        banner << U::BoxStyle.new(fill: REC_BG, bottom: REC_BORDER)
        banner << UIHelp.icon_glyph(Icons::RECORD, size: 12_f32, color: REC_RED)
        banner << UIHelp.text_label(font, "Auto-Key @ #{@playhead.time.round(2)}s", size: 11_f32, color: REC_RED)
        banner << UIHelp.spacer
        banner << UIHelp.icon_button(Icons::CLOSE_X, "Stop Auto-Key", variant: :danger, size: 20_f32,
          test_id: "anim-stop-rec") do
          @preview.recording = false
          @ui_revision &+= 1
        end
      else
        banner << U::BoxStyle.new(fill: STAGED_BG, bottom: U::Border.new(1_f32, UIHelp::ACCENT))
        banner << UIHelp.icon_glyph(Icons::KEYFRAME, size: 12_f32, color: UIHelp::ACCENT)
        banner << UIHelp.text_label(font, "Modified @ #{@playhead.time.round(2)}s", size: 11_f32, color: UIHelp::ACCENT)
        banner << UIHelp.spacer
        banner << UIHelp.icon_button(Icons::KEYFRAME, "Key modified pose", variant: :primary, size: 20_f32,
          test_id: "anim-banner-key") { key_current_pose }
        banner << UIHelp.icon_button(Icons::RESET, "Revert modified pose", size: 20_f32,
          test_id: "anim-banner-revert") { revert_staged_pose }
      end
    end

    private def refresh_curves_legend : Nil
      legend = @curves_legend || return
      return unless active_clip_doc && @clip_sub_view.curves?
      mirror = @timeline_doc || return
      curve_tracks = mirror.tracks.select(&.curve)
      key = {@active_reference, mirror.revision, @isolated_curve, @ui_revision}.hash
      return if key == @seen_legend
      @seen_legend = key

      legend.children.to_a.each &.kill!
      font = context.font

      head = UIHelp.row(gap: 4_f32)
      head << UIHelp.action_button(font, "All", marked: @isolated_curve.nil?,
        tooltip: "Show all curve channels", test_id: "anim-curves-all") do
        @isolated_curve = nil
        @curve_editor.try do |editor|
          editor.tracks = nil
          editor.frame_all
        end
        @ui_revision &+= 1
      end
      head << UIHelp.spacer
      head << UIHelp.icon_button(Icons::PLUS, "Add component property track", size: 22_f32, icon_size: 10_f32,
        marked: @property_picker_open) { toggle_property_picker }
      legend << head
      if editor = @curve_editor
        compare = UIHelp.row(wrap: true)
        compare << UIHelp.action_button(font, "Normalize", marked: editor.normalized?, test_id: "anim-normalize") do
          editor.normalized = !editor.normalized?
          @ui_revision &+= 1
        end
        compare << UIHelp.action_button(font, "Ghost", marked: editor.ghost?, tooltip: "Keep a reference copy of the visible curves", test_id: "anim-ghost") do
          editor.ghost? ? editor.clear_ghost : editor.capture_ghost
          @ui_revision &+= 1
        end
        legend << compare
      end

      curve_tracks.each_with_index do |track, index|
        tid = track.id
        color = TIMELINE_PALETTE.track_color(track, index)
        selected = @isolated_curve == tid
        item_row = UIHelp.row(gap: 5_f32)
        swatch = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(width: L::Length.points(10_f32), height: L::Length.points(10_f32), shrink: 0_f32),
          background: color,
        ))
        item_row << swatch
        short_label = track_short_label(mirror, track)
        item_row << UIHelp.action_button(font, short_label, variant: :quiet, marked: selected,
          tooltip: "Isolate #{short_label} curve", test_id: "anim-curve-channel:#{tid}") do
          toggle_isolated_curve(tid)
        end
        legend << item_row
      end
    end

    private def track_short_label(mirror : TL::Document, track : TL::Track) : String
      if parent_id = track.parent
        if parent = mirror.track?(parent_id)
          raw = parent.data["path"]?.try(&.as_s?) || parent.name
          base = D::AnimationBinding.display_label(raw, context.registry)
          return "#{base}.#{track.name}"
        end
      end
      raw = track.data["path"]?.try(&.as_s?) || track.name
      D::AnimationBinding.display_label(raw, context.registry)
    end

    private def toggle_isolated_curve(track_id : String) : Nil
      next_id = (@isolated_curve == track_id) ? nil : track_id
      @isolated_curve = next_id
      if editor = @curve_editor
        editor.tracks = next_id ? [next_id] : nil
        editor.frame_all
      end
      @ui_revision &+= 1
    end

    private def apply_deferred_framing : Nil
      if @timeline_fit_wait >= 0 && active_clip_doc && @clip_sub_view.dopesheet?
        @timeline_view.try(&.frame_all) if @timeline_fit_wait == 0
        @timeline_fit_wait -= 1
      end
      frame_editors
    end

    @last_graph_size : Tuple(Float64, Float64)?

    private def frame_editors : Nil
      if active_graph_doc && (canvas = @graph_editor)
        size = {canvas.viewport_width, canvas.viewport_height}
        if @last_graph_size != size
          @needs_graph_frame = true
          @last_graph_size = size
        end
      end
      frame_pending_curves
      frame_pending_graph
    end

    private def frame_pending_curves : Nil
      if @needs_curve_frame && @clip_sub_view.curves?
        if editor = @curve_editor
          if @curve_frame_wait > 0
            @curve_frame_wait -= 1
          else
            editor.frame_all
            @needs_curve_frame = false
          end
        end
      end
    end

    private def frame_pending_graph : Nil
      if @needs_graph_frame && active_graph_doc
        if editor = @graph_editor
          if @graph_frame_wait > 0
            @graph_frame_wait -= 1
          else
            @frame_reference ? editor.frame_selection(28.0) : editor.frame_all(28.0)
            @frame_reference = false
            @needs_graph_frame = false
          end
        end
      end
    end

    private def mount_timeline_widgets : Nil
      return if @timeline_mounted
      if (dslot = @dopesheet_slot) && (timeline = @timeline_view) && (chost = @curves_host) && (curves = @curve_editor)
        dslot << timeline.entity
        chost << curves.entity
        @timeline_mounted = true
      end
    end

    private def mount_graph_widget : Nil
      return if @graph_mounted
      if (gslot = @graph_slot) && (editor = @graph_editor)
        gslot << editor.entity
        @graph_mounted = true
      end
    end

    # Single unified icon header shared by Dopesheet and Curves, with a
    # segmented view-mode switcher instead of panel tabs.
    private def attach_unified_clip_header(subbar : Entity) : Nil
      font = context.font
      # Segmented view switcher: [Dopesheet | Curves]
      seg = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, padding: 2_f32, gap: 2_f32, shrink: 0_f32),
      ))
      seg << U::BoxStyle.new(fill: SEG_BG, radius: 5_f32, border: SEG_EDGE)
      seg << UIHelp.icon_label_button(font, Icons::DOPESHEET, "Dopesheet",
        tooltip: "Dopesheet view (keyframe timing)", variant: :quiet,
        marked: @clip_sub_view.dopesheet?, height: 22_f32, icon_size: 11_f32,
        test_id: "anim-tab-dopesheet") { self.clip_sub_view = ClipSubView::Dopesheet }
      seg << UIHelp.icon_label_button(font, Icons::CURVES, "Curves",
        tooltip: "Curves view (value interpolation & tangents)", variant: :quiet,
        marked: @clip_sub_view.curves?, height: 22_f32, icon_size: 11_f32,
        test_id: "anim-tab-curves") { self.clip_sub_view = ClipSubView::Curves }
      seg << UIHelp.action_button(font, "Skeleton", variant: :quiet, marked: @clip_sub_view.skeleton?, test_id: "anim-tab-skeleton") { self.clip_sub_view = ClipSubView::Skeleton }
      subbar << seg
      if @clip_sub_view.skeleton?
        show_skeleton(subbar)
        return
      end

      subbar << UIHelp.divider
      subbar << UIHelp.icon_label_button(font, Icons::PLUS, "Track",
        tooltip: "Add Component Property track",
        variant: @property_picker_open ? :primary : :default, marked: @property_picker_open,
        icon_size: 10_f32, test_id: "anim-open-prop-picker") { toggle_property_picker }

      subbar << UIHelp.divider
      subbar << UIHelp.icon_button(Icons::SNAP, @timeline_snap.enabled? ? "Snap to frames: On" : "Snap to frames: Off",
        marked: @timeline_snap.enabled?, test_id: "anim-snap") do
        @timeline_snap.enabled = !@timeline_snap.enabled?
        @ui_revision &+= 1
      end
      if @clip_sub_view.dopesheet?
        ripple = @timeline_view.try(&.ripple?) || false
        subbar << UIHelp.icon_button(Icons::RIPPLE, ripple ? "Ripple edit: On" : "Ripple edit: Off",
          marked: ripple, test_id: "anim-ripple") do
          if tv = @timeline_view
            tv.ripple = !tv.ripple?
            tv.sync
          end
          @ui_revision &+= 1
        end
      end
      subbar << UIHelp.icon_button(Icons::ZOOM_OUT, "Zoom out timeline", test_id: "anim-zoom-out") do
        @timeline_axis.zoom(0.5, 300.0)
        @ui_revision &+= 1
      end
      subbar << UIHelp.icon_button(Icons::ZOOM_IN, "Zoom in timeline", test_id: "anim-zoom-in") do
        @timeline_axis.zoom(2.0, 300.0)
        @ui_revision &+= 1
      end
      subbar << UIHelp.icon_button(Icons::FIT_ALL, "Fit all keys in view", test_id: "anim-fit-all") do
        @clip_sub_view.curves? ? @curve_editor.try(&.frame_all) : @timeline_view.try(&.frame_all)
      end

      if @clip_sub_view.curves?
        attach_curve_icon_controls(subbar)
      end

      subbar << UIHelp.spacer
      subbar << UIHelp.icon_button(Icons::MARKER_PREV, "Previous marker", test_id: "anim-prev-marker") { jump_marker(false) }
      subbar << UIHelp.icon_button(Icons::MARKER_NEXT, "Next marker", test_id: "anim-next-marker") { jump_marker(true) }
    end

    private def attach_curve_icon_controls(subbar : Entity) : Nil
      subbar << UIHelp.icon_button(Icons::FIT_SEL, "Fit selected keys", test_id: "anim-fit-sel") do
        @curve_editor.try &.frame_selection
      end
      subbar << UIHelp.divider
      {
        {Icons::INTERP_STEP, "Step (constant) interpolation", A::CurveInterpolation::Constant},
        {Icons::INTERP_LINEAR, "Linear interpolation", A::CurveInterpolation::Linear},
        {Icons::INTERP_BEZIER, "Bezier curve interpolation", A::CurveInterpolation::Bezier},
      }.each do |(icon, tip, mode)|
        subbar << UIHelp.icon_button(icon, tip, test_id: "anim-interp:#{mode.to_s.underscore}") do
          @curve_editor.try &.apply_interpolation(mode)
        end
      end
      subbar << UIHelp.divider
      {
        {Icons::HANDLE_AUTO, "Auto smooth tangent", A::TangentMode::Auto},
        {Icons::HANDLE_FLAT, "Flat horizontal tangent", A::TangentMode::Flat},
        {Icons::HANDLE_STRAIGHT, "Linear tangent", A::TangentMode::Linear},
        {Icons::HANDLE_ALIGNED, "Aligned tangent handles", A::TangentMode::Aligned},
        {Icons::HANDLE_FREE, "Free (broken) tangent handles", A::TangentMode::Free},
      }.each do |(icon, tip, mode)|
        subbar << UIHelp.icon_button(icon, tip, test_id: "anim-handle:#{mode.to_s.underscore}") do
          @curve_editor.try &.apply_tangent_mode(mode)
        end
      end
    end

    def select_layer(name : String) : Nil
      @blend_state = nil
      graph = active_graph_doc.try(&.graph) || return
      return unless graph.region?(name)
      if !graph.machines.has_key?(name)
        @ancestors.clear
      elsif index = @ancestors.index(name)
        @ancestors = @ancestors.first(index)
      elsif @active_layer != name && graph.region?(@active_layer)
        @ancestors << @active_layer
      end
      @graph_editor.try(&.selection.clear) unless name == @active_layer
      @preview.audition = nil
      @active_layer = name
      @seen_graph_rev = nil
      @seen_editor_key = nil
      @needs_graph_frame = true
      @graph_frame_wait = 2
      @ui_revision &+= 1
    end

    private def show_blend_workspace(bar, graph) : Bool
      name = @blend_state || return false
      slot = @blend_slot || return false
      layer = graph.region?(@active_layer) || return false
      state = layer.states.find(&.name.==(name)) || return false
      return false if state.motion.clip
      update_timeline_dock_title("Blend Space")
      set_slot_visible(slot, true)
      slot.children.to_a.each &.kill!
      font = context.font
      bar << UIHelp.action_button(font, "‹ States", test_id: "anim-close-blend") do
        @blend_state = nil
        @seen_editor_key = nil
      end
      bar << UIHelp.flex_label(font, state.name)
      bar << UIHelp.action_button(font, "Snap", marked: @blend_grid, test_id: "anim-blend-snap") do
        @blend_grid = !@blend_grid
        @seen_editor_key = nil
      end
      UIHelp.blend_workspace(slot, font, layer, state, @blend_grid, inspector_callbacks)
      true
    end

    private def toggle_rig_mask
      @paint_draft = nil
      @rig_mask = !@rig_mask
      @ui_revision &+= 1
      @seen_editor_key = nil
    end

    private def attach_graph_subbar(subbar : Entity, graph : A::AnimationGraph) : Nil
      font = context.font
      subbar << UIHelp.action_button(font, "Joint mask", test_id: "anim-mask") { toggle_rig_mask }
      if graph.machines.has_key?(@active_layer)
        parent = @ancestors.last? || graph.layers.first.name
        subbar << UIHelp.action_button(font, "‹ #{parent}", tooltip: @ancestors.join(" / "), test_id: "anim-up") { select_layer(parent) }
        subbar << UIHelp.text_label(font, @active_layer)
      else
        graph.layers.each do |layer|
          lname = layer.name
          subbar << UIHelp.action_button(font, lname, marked: @active_layer == lname,
            tooltip: "Animation layer: #{lname}", test_id: "anim-layer:#{lname}") do
            select_layer(lname)
          end
        end
      end
      subbar << UIHelp.spacer
      subbar << UIHelp.icon_label_button(font, Icons::CLIP_ASSET, "+ Clip",
        tooltip: "Add Clip state", test_id: "anim-add-state-clip") do
        add_state_via_button(AnimationGraphProjection::NODE_CLIP)
      end
      subbar << UIHelp.icon_label_button(font, Icons::BLEND_1D, "+ 1D Blend",
        tooltip: "Add 1D Blend Space state", test_id: "anim-add-state-blend1d") do
        add_state_via_button(AnimationGraphProjection::NODE_BLEND1D)
      end
      subbar << UIHelp.icon_label_button(font, Icons::BLEND_2D, "+ 2D Blend",
        tooltip: "Add 2D Blend Space state", test_id: "anim-add-state-blend2d") do
        add_state_via_button(AnimationGraphProjection::NODE_BLEND2D)
      end
      subbar << UIHelp.divider
      subbar << UIHelp.action_button(font, "Debug", marked: @preview.debugging?, test_id: "anim-debug") do
        @preview.debugging = !@preview.debugging?
        @seen_editor_key = nil
        @ui_revision &+= 1
        select_panel(:inspector)
      end
      subbar << UIHelp.action_button(font, "Arrange", tooltip: "Lay out states by distance from Entry", test_id: "anim-arrange") do
        if layer = graph.region?(@active_layer)
          apply_graph_operations(AnimationGraphProjection.arrange(layer))
          @graph_frame_wait = 2
          @frame_reference = false
          @needs_graph_frame = true
        end
      end
      subbar << UIHelp.icon_button(Icons::PARAMETERS, "Open Parameters panel", test_id: "anim-open-params") do
        select_panel(:parameters)
      end
      subbar << UIHelp.icon_button(Icons::FIT_ALL, "Frame all states", test_id: "anim-frame-graph") do
        @graph_editor.try &.frame_all(28.0)
      end
      subbar << UIHelp.icon_button(Icons::RESET, "Restart state machine", test_id: "anim-restart-graph") do
        @preview.restart_graph(graph, context.workspace.animation_library)
        @ui_revision &+= 1
      end
    end

    private def attach_empty_editor(host : Entity) : Nil
      font = context.font
      card = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(grow: 1_f32, align: :center, justify: :center, gap: 10_f32, padding: 24_f32),
      ))
      actions = UIHelp.row(gap: 8_f32)
      actions << UIHelp.action_button(font, "New Clip", variant: :primary,
        tooltip: "Create an animation clip (.anim.json)", test_id: "anim-empty-new-clip") { create_new_clip }
      actions << UIHelp.action_button(font, "New State Machine", variant: :primary,
        tooltip: "Create a state machine controller (.animgraph.json)", test_id: "anim-empty-new-graph") { create_new_graph }
      card << actions
      host << card
    end

    @seen_route_selection = 0_u64

    private def refresh_inspector : Nil
      # Keep the live stage and playhead moving. Rebuild editable fields
      # from the settled time once the ruler releases pointer capture.
      return if @playhead.scrubbing?
      scroll = @inspector_scroll || return
      file = active_file
      graph_sel = @graph_editor.try(&.selection.revision) || 0_u64
      if @seen_route_selection != graph_sel
        @preview.audition = nil
        @seen_route_selection = graph_sel
      end
      pose_time_bucket = @preview.playing? ? 0.0 : @playhead.time
      key = {
        @active_reference,
        context.workspace.animation_library.revision,
        file.try(&.document.revision),
        @timeline_selection.revision,
        graph_sel,
        @active_layer,
        @preview.active_state(@active_layer),
        @preview.outgoing_state(@active_layer),
        @preview.recording?,
        @preview.staged_pose?,
        @preview.target_components.keys,
        @property_picker_open,
        @property_picker_query,
        @preview.playing?,
        @preview.review_index,
        (@preview.trace_frame.try(&.time.round(1)) if @preview.debugging?),
        pose_time_bucket,
        @ui_revision,
      }.hash
      return if key == @seen_inspector
      @seen_inspector = key

      scroll.children.to_a.each &.kill!
      font = context.font
      cb = inspector_callbacks

      @workflow ? workflow_panel(scroll, font, cb) : populate_inspector(scroll, font, cb)
    end

    private def populate_inspector(scroll, font, cb)
      audit_panel(scroll, font, cb)
      return if @audit
      show_diagnostics(scroll, font)
      if clip_doc = active_clip_doc
        if @clip_sub_view.skeleton?
          rig_inspector(scroll, font, cb, clip_doc.clip)
          return
        end
        if mirror = @timeline_doc
          curve_tools(scroll, font, cb, mirror, clip_doc.clip) if @clip_sub_view.curves?
          track_tools(scroll, font, mirror, clip_doc.clip) unless @property_picker_open
          binding_node_picker(scroll, font) if @property_picker_open
          UIHelp.build_clip_inspector(
            scroll, font, clip_doc.clip, @playhead.time, mirror, @timeline_selection,
            @preview, context.registry, @property_picker_open, @property_picker_query,
            ->(q : String) { @property_picker_query = q; @ui_revision &+= 1; nil },
            cb,
          )
        end
      elsif graph_doc = active_graph_doc
        if @rig_mask
          rig_inspector(scroll, font, cb, nil)
          return
        end
        if (canvas = @canvas_graph) && (editor = @graph_editor)
          UIHelp.build_graph_inspector(scroll, font, graph_doc.graph, @active_layer, canvas, editor.selection, @preview, cb)
        end
      end
    end

    private def show_diagnostics(scroll, font) : Nil
      issues = binding_issues
      return if issues.empty?
      repair_targets(scroll, font) if active_clip_doc
      scroll << UIHelp.section_card(font, "Check bindings (#{issues.size})", inspector_callbacks) do |card|
        issues.first(4).each { |issue| card << UIHelp.text_label(font, issue, size: 11_f32) }
      end
    end

    private def repair_targets(scroll, font)
      clip = active_clip_doc.try(&.clip) || return
      paths = D::AnimationBinding.binding_paths(clip)
      groups = paths.compact_map { |path| D::AnimationBinding.resolve_track_path(path) }.group_by(&.[0])
      groups.each do |target, bindings|
        next unless target && target.starts_with?('@')
        missing = target.lchop
        next if context.document.preview[missing]?
        types = bindings.map(&.[1]).uniq!
        matches = context.document.nodes.select { |node| (types - context.document.component_types(node.id)).empty? }
        next if matches.empty?
        scroll << UIHelp.section_card(font, "Replace #{missing}", inspector_callbacks) do |card|
          sorted = matches.sort_by { |node| node.id.split('.').last == missing.split('.').last ? 0 : 1 }
          sorted.first(4).each do |node|
            card << UIHelp.action_button(font, node.id, tooltip: "Rebind #{bindings.size} properties", test_id: "anim-repair:#{missing}:#{node.id}") do
              apply_clip_operations([JSON.parse({op: "rebind_target", from: missing, to: node.id}.to_json)])
            end
          end
        end
      end
    end

    private def diagnose_contacts(layer, library, messages)
      layer.transitions.each_with_index do |rule, index|
        marker = rule.sync_marker || next
        layer.states.each do |state|
          next if rule.from && state.name != rule.from && state.name != rule.to
          clip = state.motion.clip || state.motion.reference_clip
          next if clip && library.clip?(clip).try(&.marker_time(marker))
          messages << "#{layer.name} · rule #{index + 1} uses phase sync because #{state.name} lacks marker #{marker}"
        end
      end
    end

    private def diagnose_routes(layer, messages)
      layer.unreachable.each { |name| messages << "#{layer.name} · #{name} is unreachable" }
      layer.transitions.each_with_index do |rule, index|
        prior = layer.route_order.take_while { |i| i != index }.find do |i|
          other = layer.transitions[i]
          other.from == rule.from && other.conditions == rule.conditions && other.has_exit_time == rule.has_exit_time &&
            (!rule.has_exit_time || other.exit_time <= rule.exit_time) && (rule.from || other.to == rule.to)
        end
        messages << "#{layer.name} · rule #{index + 1} shadowed by #{prior + 1}" if prior
      end
    end

    private def binding_issues : Array(String)
      if doc = active_clip_doc
        issues = D::AnimationBinding.issues(doc.clip, context.registry) | @preview.diagnostics.to_a
        doc.clip.events.each do |cue|
          context.registry.route_animation_cue(A::FiredEvent.from_event("clip", doc.clip.name, cue)).try { |issue| issues << issue }
        end
        if sheet = doc.clip.sprite
          issues << "Missing sprite texture #{sheet.texture}" unless context.registry.asset_kind?(sheet.texture) == "texture"
          issues << "Sheet is longer than the clip" if sheet.duration > doc.clip.duration + A::PropertyClip::TIME_EPSILON
        end
        return issues
      end
      graph = active_graph_doc.try(&.graph) || return [] of String
      library = context.workspace.animation_library
      messages = @preview.diagnostics.to_a
      variants = graph.sets[@preview.animation_set || ""]? || {} of String => String
      (graph.layers + graph.machines.values).each do |layer|
        diagnose_routes(layer, messages)
        diagnose_contacts(layer, library, messages)
        layer.states.each do |state|
          next if state.machine
          collect_motion_clip_names(state.motion).each do |slot|
            name = variants.fetch(slot, slot)
            messages << "#{state.name} missing clip #{name}" unless library.clip?(name)
          end
        end
      end
      messages.uniq
    end

    # --- Helpers & Commands ---------------------------------------------------

    private def toggle_property_picker : Nil
      @link_source = nil
      @property_picker_open = !@property_picker_open
      @property_picker_query = "" unless @property_picker_open
      select_panel(:inspector) if @property_picker_open
      @ui_revision &+= 1
    end

    private def track_tools(scroll, font, mirror, clip)
      view = @timeline_view || return
      return if clip.tracks.empty? || @clip_sub_view.curves?
      line = UIHelp.row(wrap: true)
      _, field = UIHelp.text_input(font, view.filter, grow: 1_f32, name: "Filter tracks", test_id: "anim-track-search") do |term|
        view.organize(query: term, focus: nil)
      end
      line << UIHelp.text_label(font, "Tracks", muted: true)
      line << field
      line << UIHelp.action_button(font, "Selected", enabled: !@timeline_selection.empty?, test_id: "anim-focus-tracks") { view.focus_selection }
      line << UIHelp.action_button(font, "Pin", enabled: !@timeline_selection.empty?, test_id: "anim-pin-tracks") do
        view.organize(pinned: @timeline_selection.ids.compact_map { |id| mirror.item?(id).try(&.track) }.to_set)
      end
      line << UIHelp.action_button(font, "All", test_id: "anim-all-tracks") do
        view.organize(query: "", focus: nil, pinned: Set(String).new)
        @ui_revision &+= 1
      end
      scroll << line
    end

    @node_search = ""

    private def binding_node_picker(scroll, font)
      scroll << UIHelp.text_label(font, "Binding target", muted: true)
      line = UIHelp.row
      line << UIHelp.action_button(font, "Subject", marked: @preview.binding_node.nil?) { choose_target(nil) }
      _, input = UIHelp.text_input(font, @node_search, grow: 1_f32, name: "Find scene node", test_id: "anim-node-search") do |text|
        @node_search = text.strip.downcase
        @ui_revision &+= 1
      end
      line << input
      scroll << line
      nodes = context.document.nodes.select { |node| "#{node.name} #{node.id}".downcase.includes?(@node_search) }
      nodes.first(6).each do |node|
        label = node.name ? "#{node.name} · #{node.id}" : node.id
        label = "#{"  " * node.depth.clamp(0, 6)}#{label}"
        scroll << UIHelp.action_button(font, label, variant: :quiet, marked: @preview.binding_node == node.id, test_id: "anim-target:#{node.id}") { choose_target(node.id) }
      end
      scroll << UIHelp.text_label(font, "Search to narrow #{nodes.size} nodes", muted: true) if nodes.size > 6
    end

    def choose_target(id : String?)
      @preview.binding_types = id ? context.document.component_types(id).to_set : Set(String).new
      @preview.binding_node = id
      @ui_revision &+= 1
    end

    private def binding_path(prop)
      @preview.binding_node.try { |id| prop.path("@#{id}") } || prop.path
    end

    private def add_property_track(prop : D::AnimatableProperty) : Nil
      doc = active_clip_doc || return
      @preview.ensure_target_component(prop.component_id, context.registry) unless @preview.binding_node
      schema = context.registry.schema?(prop.component_id)
      field = schema.try(&.fields.find(&.key.==(prop.field_key)))
      if source = @link_source
        size = doc.clip.sample(0.0, diagnostics: @preview.diagnostics)[source]?.try(&.size) || return
        link = A::PropertyLink.new(source, binding_path(prop), channel: size > 1 && prop.channels == 1 ? 0 : nil)
        apply_clip_operations([JSON::Any.new(link.to_json_any.as_h.merge({"op" => JSON::Any.new("set_link")}))])
      elsif prop.channels == 0 || prop.kind.boolean?
        add_held_track(prop, field)
      else
        add_numeric_track(doc, prop, field)
      end
      @link_source = nil
      @property_picker_open = false
      @needs_curve_frame = true if @clip_sub_view.curves?
      @ui_revision &+= 1
    end

    private def add_held_track(prop, field)
      values = @preview.binding_node.try { |id| context.document.raw_component_values(id, prop.component_id) } || @preview.target_components[prop.component_id]?
      initial = values.try(&.[prop.field_key]?) || field.try(&.default)
      if initial
        apply_clip_operations([UIHelp.held_key_op(binding_path(prop), 0.0, initial, false)])
      else
        context.report(ArgumentError.new("Set an initial value for #{prop.display_label} on the target first."))
      end
    end

    private def add_numeric_track(doc : D::AnimClipDocument, prop : D::AnimatableProperty, field : D::Field?) : Nil
      initial = @preview.live_property_floats(prop.component_id, prop.field_key, prop.kind, field, context.registry)
      path = binding_path(prop)
      if (node = @preview.binding_node) && (target = context.document.preview[node]?)
        initial = D::AnimationBinding.base_channels(target, prop.path, context.registry, {} of Tuple(UInt64, String) => D::Registry::Values) || prop.default_values
      end
      unless doc.clip.track?(path)
        vals = JSON::Any.new(initial.map { |val| JSON::Any.new(val.round(4)) })
        kf0 = JSON::Any.new({"time" => JSON::Any.new(0.0), "values" => vals, "easing" => JSON::Any.new("ease_in_out")})
        kf1 = JSON::Any.new({"time" => JSON::Any.new(doc.clip.duration), "values" => vals, "easing" => JSON::Any.new("ease_in_out")})
        apply_clip_operations([JSON::Any.new({
          "op"        => JSON::Any.new("add_track"),
          "path"      => JSON::Any.new(path),
          "keyframes" => JSON::Any.new([kf0, kf1]),
        })])
      end
    end

    private def key_component_property(comp_id : String, field_key : String, values : Array(Float64)) : Nil
      doc = active_clip_doc || return
      @preview.ensure_target_component(comp_id, context.registry)
      existing = doc.clip.tracks.find do |track|
        if resolved = D::AnimationBinding.resolve_track_path(track.path)
          resolved[0].nil? && resolved[1] == comp_id && resolved[2] == field_key
        end
      end
      path = existing ? existing.path : "#{comp_id}.#{field_key}"
      @preview.clear_staged_pose
      record_pose_values(doc, {path => values})
    end

    private def edit_component_property(comp_id : String, field_key : String, values : Array(Float64)) : Nil
      doc = active_clip_doc || return
      @preview.ensure_target_component(comp_id, context.registry)
      if comp_id == D::Transform3D::TYPE
        edit_transform_channel(doc, field_key, values)
        return
      end
      if @preview.recording?
        @preview.preview_property_edit(comp_id, field_key, values, context.registry, stage_edit: false)
        key_component_property(comp_id, field_key, values)
      else
        @preview.preview_property_edit(comp_id, field_key, values, context.registry, stage_edit: true)
        @ui_revision &+= 1
      end
    end

    private def edit_transform_channel(doc : D::AnimClipDocument, channel : String, values : Array(Float64)) : Nil
      return if values.size < 3
      xf = @preview.subject_transform
      vec = Garnet::Math::Vec3.new(values[0].to_f32, values[1].to_f32, values[2].to_f32)
      updated = case channel
                when "position" then D::Transform3D.new(vec, xf.rotation, xf.scale)
                when "rotation" then D::Transform3D.new(xf.position, vec, xf.scale)
                when "scale"
                  clamped = Garnet::Math::Vec3.new(vec.x.clamp(0.01_f32, 1000_f32), vec.y.clamp(0.01_f32, 1000_f32), vec.z.clamp(0.01_f32, 1000_f32))
                  D::Transform3D.new(xf.position, xf.rotation, clamped)
                else
                  xf
                end
      if @preview.recording?
        @preview.preview_pose_edit(updated, stage_edit: false)
        key_component_property(D::Transform3D::TYPE, channel, values)
      else
        @preview.preview_pose_edit(updated, stage_edit: true)
        @ui_revision &+= 1
      end
    end

    private def revert_staged_pose : Nil
      @preview.clear_staged_pose
      @ui_revision &+= 1
    end

    private def add_state_via_button(node_type : String) : Nil
      doc = active_graph_doc || return
      canvas = @canvas_graph || return
      layer = doc.graph.region?(@active_layer) || return
      offset = layer.states.size
      pos_x = 80.0 + (offset % 3) * 230.0
      pos_y = 60.0 + (offset // 3) * 130.0
      add_op = UG::AddNode.new("new_state_#{offset}", node_type, pos_x, pos_y)
      default_clip = project_clip_references.first? || "idle"
      ops = AnimationGraphProjection.translate_operations(doc.graph, @active_layer, canvas, [add_op.as(UG::Operation)], default_clip: default_clip)
      apply_graph_operations(ops) unless ops.empty?
    end

    private def cycle_speed : Nil
      presets = AnimationPreview::SPEED_PRESETS
      idx = presets.index(@preview.speed) || 2
      @preview.speed = presets[(idx + 1) % presets.size]
      @ui_revision &+= 1
    end

    private def inspector_callbacks : UIHelp::Callbacks
      UIHelp::Callbacks.new(
        apply_clip_ops: ->(ops : Array(JSON::Any)) { apply_clip_operations(ops); nil },
        apply_graph_ops: ->(ops : Array(JSON::Any)) { apply_graph_operations(ops); nil },
        jump_to: ->(time : Float64) { @playhead.time = time; @ui_revision &+= 1; nil },
        select_layer: ->select_layer(String),
        project_clips: -> { project_clip_references },
        prop_targets: ->(query : String) {
          context.document.nodes.select { |node| "#{node.name} #{node.id}".downcase.includes?(query) && context.document.component_types(node.id).includes?(D::Transform3D::TYPE) }.map(&.id)
        },
        on_param_changed: -> { @ui_revision &+= 1; nil },
        on_key_pose: -> { key_current_pose; nil },
        on_key_property: ->(cid : String, fkey : String, vals : Array(Float64)) { key_component_property(cid, fkey, vals); nil },
        on_edit_property: ->(cid : String, fkey : String, vals : Array(Float64)) { edit_component_property(cid, fkey, vals); nil },
        on_add_property: ->(prop : D::AnimatableProperty) { add_property_track(prop); nil },
        registry: context.registry,
        folded: @folded_sections,
        preview: @preview,
        expand_blend: ->(name : String) { @blend_state = name; @seen_editor_key = nil; nil },
        pick_texture: ->(choose : Proc(String, Nil)) { context.pick_asset("Sprite sheet", kinds: ["texture"], &choose); nil },
        pick_clip: ->(choose : Proc(String, Nil)) { context.pick_asset("Animation clip", kinds: [D::AnimClipDocument::KIND], &choose); nil },
        link_source: @link_source,
        on_drive: ->(source : String) {
          @link_source = source
          @property_picker_query = ""
          @property_picker_open = true
          @ui_revision &+= 1
          nil
        },
        report: ->(error : Exception) { animation_error(error); nil },
        on_toggle_picker: -> { toggle_property_picker; nil },
        on_revert_pose: -> { revert_staged_pose; nil },
        on_clear_events: -> { @preview.clear_events; @ui_revision &+= 1; nil },
      )
    end

    private def active_file : EditableFile?
      ref = @active_reference || return
      session = context.session || return
      return unless session.database.entry?(ref)
      session.document(ref)
    rescue KeyError | SceneData::Error | IO::Error
      nil
    end

    private def active_clip_doc : D::AnimClipDocument?
      active_file.try(&.document).as?(D::AnimClipDocument)
    end

    private def active_graph_doc : D::AnimGraphDocument?
      active_file.try(&.document).as?(D::AnimGraphDocument)
    end

    private def animation_asset_entries : Array(Content::AssetDatabase::Entry)
      session = context.session || return [] of Content::AssetDatabase::Entry
      clips = session.database.entries(D::AnimClipDocument::KIND)
      graphs = session.database.entries(D::AnimGraphDocument::KIND)
      (clips + graphs).sort_by(&.path)
    end

    private def project_clip_references : Array(String)
      session = context.session || return [] of String
      session.database.entries(D::AnimClipDocument::KIND).map(&.reference).sort!
    end

    private def next_asset_path(session : ProjectSession, folder : String, base : String, ext : String) : Tuple(String, String)
      root = session.database.root
      candidate_name = base
      counter = 1
      loop do
        rel = File.join(folder, "#{candidate_name}#{ext}")
        return {candidate_name, rel} unless File.exists?(File.join(root, rel)) || session.database.entry?(rel)
        counter += 1
        candidate_name = "#{base}_#{counter}"
      end
    end

    private def invalidate_all : Nil
      @seen_toolbar = nil
      @seen_banner = nil
      @seen_legend = nil
      @seen_assets = nil
      @seen_params = nil
      @seen_inspector = nil
      @seen_events = nil
      @seen_editor_key = nil
      @seen_clip_rev = nil
      @seen_graph_rev = nil
      @ui_revision &+= 1
    end

    private def register_commands : Nil
      cmds = context.commands
      cmds.register("animation.setup", "Animation: Layouts and Shortcuts", category: "Animation", mode: "animation") { toggle_workflow }
      cmds.register("animation.new_clip", "Animation: New Clip", category: "Animation", mode: "animation") { create_new_clip }
      cmds.register("animation.new_graph", "Animation: New State Machine", category: "Animation", mode: "animation") { create_new_graph }
      cmds.register("animation.play_toggle", "Animation: Play / Pause", category: "Animation", mode: "animation", keys: ["space"]) { @preview.toggle_play; @ui_revision &+= 1 }
      cmds.register("animation.record_toggle", "Animation: Toggle Auto-Key", category: "Animation", mode: "animation", keys: ["shift+r"]) { @preview.recording = !@preview.recording?; @ui_revision &+= 1 }
      cmds.register("animation.step_forward", "Animation: Step Forward", category: "Animation", mode: "animation", keys: ["period"]) { step_frames(1) }
      cmds.register("animation.step_back", "Animation: Step Back", category: "Animation", mode: "animation", keys: ["comma"]) { step_frames(-1) }
      cmds.register("animation.jump_start", "Animation: Jump to Start", category: "Animation", mode: "animation", keys: ["home"]) { jump_to_start }
      cmds.register("animation.jump_end", "Animation: Jump to End", category: "Animation", mode: "animation", keys: ["end"]) { jump_to_end }
      cmds.register("animation.next_marker", "Animation: Next Marker", category: "Animation", mode: "animation") { jump_marker(true) }
      cmds.register("animation.prev_marker", "Animation: Previous Marker", category: "Animation", mode: "animation") { jump_marker(false) }
      cmds.register("animation.key_pose", "Animation: Key Current Pose", category: "Animation", mode: "animation", keys: ["shift+k"]) { key_current_pose }
      cmds.register("animation.view_dopesheet", "Animation: Show Dopesheet", category: "Animation", mode: "animation") { self.clip_sub_view = ClipSubView::Dopesheet }
      cmds.register("animation.view_skeleton", "Animation: Show Skeleton", category: "Animation", mode: "animation") { self.clip_sub_view = ClipSubView::Skeleton }
      cmds.register("animation.view_curves", "Animation: Show Curve Editor", category: "Animation", mode: "animation") { self.clip_sub_view = ClipSubView::Curves }
      cmds.register("animation.add_property", "Animation: Add Component Property Track", category: "Animation", mode: "animation") { toggle_property_picker }
      cmds.register("animation.next_asset", "Animation: Next Clip / Controller", category: "Animation", mode: "animation") { next_asset }
    end
  end
end

require "./animation_rig"
require "./animation_rig_viewport"
require "./animation_audit"

require "./animation_retarget"
require "./animation_workflow"
