require "garnet-ui"
require "./modes"
require "./workspace"
require "./profile_sessions"
require "./profiler_model"
require "./profiler_canvases"
require "./profiler_tree"
require "./profiler_activity"
require "./profiler_panels"
require "./profiler_sidebar"
require "./profiler_devtools_panels"
require "./profiler_audio_panel"

module Garnet::Editor
  # Profiler editor mode (`order: 25`, right after `Code`).
  # Targets standalone profiling game builds (`garnet run --profiling`) and
  # static `.gprof` dumps — never auto-profiling idle editor UI frames.
  # Combines a top Frame Strip overview (with DevTools timing markers), a
  # resizable unified collapsible/selectable track timeline (`Frames`, CPU
  # contexts, `GPU`), and a Chrome DevTools-inspired bottom detail pane
  # (`Summary`, `Bottom-Up`, `Call Tree`, `GPU`, `Event Log`, `Diff`).
  @[Mode(id: "profiler", title: "Profiler", order: 25)]
  class ProfilerMode < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias P = Garnet::Editor::Profiler

    enum ViewTab
      Summary
      BottomUp
      CallTree
      EventLog
      Audio
      Diff
    end

    getter? audio_voices = false
    getter audio_trace : P::VoiceKey?
    getter audio_page = 0

    def show_audio_voices(visible : Bool, trace : P::VoiceKey? = nil, page : Int32 = 0) : Nil
      @audio_voices = visible
      @audio_trace = trace
      @audio_page = page
      detail_scroll_position(ViewTab::Audio).offset = 0_f32
      bump_ui
    end

    getter active_tab : ViewTab = ViewTab::BottomUp
    getter timeline_frame : UInt32? = nil
    getter selected_range : Tuple(UInt32, UInt32)? = nil
    getter selected_timeline_item : P::TimelineSelection? = nil
    @span_session_id : UInt64?
    getter selected_gpu_pass_index : Int32? = nil
    getter selected_lane_id : String? = nil
    getter activity_grouping : P::ActivityGrouping = P::ActivityGrouping::None
    getter? activity_case_sensitive : Bool = false
    getter? activity_regex : Bool = false
    @bottom_up_sort : P::ActivitySort = P::ActivitySort::SelfTime
    @call_tree_sort : P::ActivitySort = P::ActivitySort::TotalTime
    getter event_log_sort_col : Int32 = 0
    getter? event_log_sort_asc : Bool = true
    getter last_export_path : String? = nil
    getter last_perfetto_path : String? = nil
    getter? choosing : Bool = false
    getter? pulling : Bool = false
    getter? sidebar_collapsed : Bool = false
    getter? importing_path : Bool = false
    getter renaming_path : String? = nil
    getter confirm_delete_path : String? = nil

    getter frame_strip = P::FrameStripState.new
    getter timeline_canvas = P::TimelineCanvasState.new
    getter gpu_queue_canvas = P::GpuQueueCanvasState.new

    private WATCH_INTERVAL = 500.milliseconds
    private POPOVER_EST_W  = 340_f32
    private POPOVER_EST_H  =  96_f32

    @root : Entity?
    @sidebar_split : Entity?
    @detail_split : Entity?
    @pending_layout : JSON::Any?
    @sidebar_panel : Entity?
    @sidebar_header_slot : Entity?
    @sidebar_actions_panel : Entity?
    @sidebar_list_panel : Entity?
    @toolbar_panel : Entity?
    @empty_or_picker_host : Entity?
    @session_host : Entity?
    @compare_banner_slot : Entity?
    @frame_strip_slot : Entity?
    @timeline_header_slot : Entity?
    @timeline_scroll_slot : Entity?
    @detail_tab_bar_slot : Entity?
    @detail_filter_bar : Entity?
    @filter_left_slot : Entity?
    @filter_right_slot : Entity?
    @detail_body_scroll : Entity?
    @hover_popover : Entity?
    @snapshot_context_menu : Entity? = nil
    @grouping_menu : Entity? = nil
    @snapshot_filter_field : U::TextField?
    @activity_filter_field : U::TextField?
    @rename_field : U::TextField?
    @import_path_field : U::TextField?
    @pending_import_lock = Thread::Mutex.new
    @pending_import_path : String? = nil
    @has_pending_import = Atomic(Bool).new(false)
    @hover_key : String? = nil
    @hover_pos : Tuple(Float32, Float32)? = nil
    @expanded_nodes = Hash(String, Bool).new
    @expanded_activity_nodes = Hash(String, Bool).new
    @detail_scroll_positions = Hash(ViewTab, U::ScrollPosition).new { |groups, k| groups[k] = U::ScrollPosition.new }
    @collapsed_lanes = Set(String).new
    @collapsed_initialized_for : String? = nil
    @frame_textures = Hash(String, Garnet::Graphics::Texture?).new
    @cpu_tree_roots = [] of P::CpuTreeNode
    @seen : UInt64?
    @ui_revision = 0_u64
    @closed_by_user = false
    @profiles_watch_at = Time.instant
    @profiles_snapshot : Array(Tuple(String, Int64))? = nil
    @syncing_zoom = false

    def setup : Nil
      @frame_strip.font = context.font
      @timeline_canvas.font = context.font
      @gpu_queue_canvas.font = context.font
      register_recording_commands
      register_session_commands
      register_navigation_commands
      wire_canvas_callbacks
    end

    def layout_state : JSON::Any?
      if (sidebar_split = @sidebar_split) && !sidebar_split.dead?
        fields = {
          "sidebar_collapsed" => JSON::Any.new(@sidebar_collapsed),
        }
        if ext = sidebar_split[U::SplitExtent]?.try(&.value)
          fields["sidebar_extent"] = JSON::Any.new(ext.to_f64)
        end
        if (detail_split = @detail_split) && !detail_split.dead? && (dext = detail_split[U::SplitExtent]?.try(&.value))
          fields["detail_extent"] = JSON::Any.new(dext.to_f64)
        end
        return JSON::Any.new(fields)
      end
      @pending_layout
    end

    def restore_layout_state(state : JSON::Any) : Nil
      @pending_layout = state
      apply_layout_state(state) if @sidebar_split
    end

    def layout_signature : UInt64
      s_ext = @sidebar_split.try { |split| split.dead? ? nil : split[U::SplitExtent]?.try(&.value) }
      d_ext = @detail_split.try { |split| split.dead? ? nil : split[U::SplitExtent]?.try(&.value) }
      {@sidebar_collapsed, s_ext, d_ext}.hash
    end

    private def apply_layout_state(state : JSON::Any) : Nil
      apply_split_extent(@sidebar_split, state["sidebar_extent"]?)
      apply_split_extent(@detail_split, state["detail_extent"]?)
      unless (collapsed = state["sidebar_collapsed"]?.try(&.as_bool?)).nil?
        self.sidebar_collapsed = collapsed
      end
    end

    private def apply_split_extent(split : Entity?, value : JSON::Any?) : Nil
      return if !split || split.dead?
      return unless ext = value.try(&.as_f?).try(&.to_f32)
      return unless ext.finite? && ext >= 0_f32
      split.delete(U::Amount) if split[U::Amount]?
      split << U::SplitExtent.new(ext)
    end

    def mode_state : JSON::Any
      path = context.workspace.profile_session_path
      JSON.parse({recording: path.try { |file| recording_name(file) }, frame: @timeline_frame, target: span_reference}.to_json)
    end

    def attachment_sources : Array(AttachmentSource)
      [
        AttachmentSource.new(:file) { profile_attachment },
        AttachmentSource.new(:selection) { span_attachment },
      ]
    end

    private def profile_attachment : ModeAttachment
      workspace = context.workspace
      path = workspace.profile_session_path || raise ArgumentError.new("Open a profile recording first.")
      session = workspace.profile_session || raise ArgumentError.new("Open a profile recording first.")
      # The link names the entire recording. Keep the inline overview useful
      # even for large captures with thousands of markers and counters.
      summary = session.summary
      overview = {frames: summary.frames, seconds: summary.seconds, frame_ms: summary.frame_milliseconds,
                  gpu_ms: summary.gpu_milliseconds, work_ms: summary.work_milliseconds,
                  gc_pause_ms: summary.gc_pause_milliseconds, heap_mb: summary.heap_megabytes,
                  slowest_systems: summary.systems.first(20), passes: summary.passes.first(20)}
      target = recording_name(path).try { |name| ModeAttachment.link("profiler", [name]) }
      ModeAttachment.new(File.basename(path), overview.to_json, [path], target: target)
    end

    private def span_attachment : ModeAttachment
      payload = selected_span_context
      ModeAttachment.new("Span · #{payload[:span][:name]}", payload.to_json, target: span_reference)
    end

    # Both the explicit attachment and an agent asking about the visible
    # selection must see the same occurrence in the same recording.
    def selected_span_context
      workspace = context.workspace
      session = workspace.profile_session
      path = workspace.profile_session_path
      unless session && path && @span_session_id == session.object_id
        raise ArgumentError.new("Select a span in the current profile first.")
      end
      scope = scope_frames(session)
      frame = representative_frame_index(session, scope)
      if (index = @selected_gpu_pass_index) && (pass = @timeline_canvas.gpu_passes.find(&.index.==(index)))
        name = pass.name
        source = workspace.profile_span_source(session, name, "gpu", :gpu)
        recording_ms = P::SpanQuery.recording_ms(session, name, "gpu", :gpu)
        span = {kind: "gpu", lane_id: "gpu", name: name, pass_index: pass.index, start_ms: pass.gpu_start_ms,
                milliseconds: pass.gpu_ms, cpu_ms: pass.cpu_ms, draws: pass.draws, triangles: pass.triangles,
                instances: pass.instances, averaged_over_frames: scope.size}
      elsif item = @selected_timeline_item
        name = item.name
        source = workspace.profile_span_source(session, name, item.phase, item.kind, item.stack, group: item.group)
        recording_ms = P::SpanQuery.recording_ms(session, name, item.phase, item.kind, group: item.group)
        if frame && (timeline = session.timeline(frame))
          timing = P::SpanQuery.timing(timeline, item.lane_id, name, item.phase, item.start_ms,
            item.milliseconds, group: item.group, render: item.kind == :render, pass_index: item.pass_index)
        end
        span = {kind: item.kind, lane_id: item.lane_id, lane_name: item.lane_name, name: name,
                phase: item.phase, start_ms: item.start_ms, milliseconds: item.milliseconds, runs: item.runs,
                depth: item.depth, stack: item.stack, pass_index: item.pass_index, group: item.group}
      else
        raise ArgumentError.new("Select a timeline span first.")
      end
      # Projects resolve symlinks when opened, but the recording can be
      # selected through an alias of the project directory (e.g. /var).
      profile = recording_name(path) || File.basename(path)
      {profile: profile, frame: frame, range: @selected_range, span: span, source: source, timing: timing, recording_ms: recording_ms}
    end

    def select_tab(tab : ViewTab) : Nil
      return if @active_tab == tab
      @active_tab = tab
      close_grouping_menu
      bump_ui
    end

    def select_lane(lane_id : String?) : Nil
      return if @selected_lane_id == lane_id
      @selected_lane_id = lane_id
      @timeline_canvas.selected_lane_id = lane_id
      bump_ui
    end

    def toggle_lane_collapsed(lane_id : String) : Nil
      if @collapsed_lanes.includes?(lane_id)
        @collapsed_lanes.delete(lane_id)
      else
        @collapsed_lanes << lane_id
      end
      @timeline_canvas.collapsed_lanes = @collapsed_lanes
      bump_ui
    end

    def lane_collapsed?(lane_id : String) : Bool
      @collapsed_lanes.includes?(lane_id)
    end

    def activity_filter_query : String
      @activity_filter_field.try(&.buffer.text) || ""
    end

    def activity_filter_query=(text : String) : Nil
      if field = @activity_filter_field
        field.buffer.replace_all(text)
      end
      bump_ui
    end

    def clear_activity_filter : Nil
      self.activity_filter_query = ""
    end

    def activity_filter : P::ActivityFilter
      P::ActivityFilter.new(activity_filter_query, @activity_case_sensitive, @activity_regex)
    end

    def toggle_activity_case_sensitive : Nil
      @activity_case_sensitive = !@activity_case_sensitive
      bump_ui
    end

    def toggle_activity_regex : Nil
      @activity_regex = !@activity_regex
      bump_ui
    end

    def activity_grouping=(grouping : P::ActivityGrouping) : Nil
      return if @activity_grouping == grouping
      @activity_grouping = grouping
      @expanded_activity_nodes.clear
      bump_ui
    end

    def activity_sort : P::ActivitySort
      @active_tab.call_tree? ? @call_tree_sort : @bottom_up_sort
    end

    def activity_sort=(sort : P::ActivitySort) : Nil
      if @active_tab.call_tree?
        return if @call_tree_sort == sort
        @call_tree_sort = sort
      else
        return if @bottom_up_sort == sort
        @bottom_up_sort = sort
      end
      bump_ui
    end

    def toggle_event_log_sort(col : Int32) : Nil
      @event_log_sort_col, @event_log_sort_asc = Garnet::UI::Charts::PinnedTable.next_sort(
        P::DevToolsPanels::EVENT_LOG_COLUMNS, @event_log_sort_col, @event_log_sort_asc, col
      )
      bump_ui
    end

    def activity_expanded?(row : P::ActivityRow) : Bool
      @expanded_activity_nodes.fetch(row.id, row.default_expanded?)
    end

    def toggle_activity_node(id : String, current : Bool) : Nil
      @expanded_activity_nodes[id] = !current
      bump_ui
    end

    def open_grouping_menu(anchor : Entity) : Nil
      close_grouping_menu
      font = context.font
      actions = P::ActivityGrouping.values.map do |grp|
        prefix = grp == @activity_grouping ? "✓ " : "   "
        U::MenuAction.new(
          U::Label.new("#{prefix}#{grp.label}", font, 12_f32),
          -> { self.activity_grouping = grp; nil }
        )
      end
      menu = U::Widgets.menu(context.workspace.view.entity, anchor, actions, width: 204_f32)
      menu << U::Shown.new(true)
      @grouping_menu = menu
    end

    def close_grouping_menu : Nil
      if menu = @grouping_menu
        menu.kill! unless menu.dead?
      end
      @grouping_menu = nil
    end

    def toggle_capture_frame_snapshots : Nil
      workspace = context.workspace
      workspace.capture_frame_snapshots = !workspace.capture_frame_snapshots?
      bump_ui
    end

    def inspect_gpu_pass(index : Int32) : Nil
      @selected_lane_id = "gpu"
      @timeline_canvas.selected_lane_id = "gpu"
      @active_tab = ViewTab::Summary
      focus_gpu_pass(index)
    end

    def choose_session : Nil
      @choosing = !@choosing
      bump_ui
    end

    def cancel_session_picker : Nil
      return unless @choosing
      @choosing = false
      bump_ui
    end

    def sidebar_collapsed=(collapsed : Bool) : Nil
      return if @sidebar_collapsed == collapsed
      @sidebar_collapsed = collapsed
      if sidebar = @sidebar_panel
        unless sidebar.dead?
          if collapsed
            sidebar << U::Collapsed.new
          else
            sidebar.delete(U::Collapsed)
          end
        end
      end
      bump_ui
    end

    def toggle_sidebar : Nil
      self.sidebar_collapsed = !@sidebar_collapsed
    end

    def snapshot_filter_query : String
      @snapshot_filter_field.try(&.buffer.text) || ""
    end

    def rename_field : U::TextField
      @rename_field ||= U::TextField.new("", context.font, 11.5_f32)
    end

    def import_path_field : U::TextField
      @import_path_field ||= U::TextField.new("", context.font, 11.5_f32)
    end

    # Triggers a native file chooser (on macOS) or opens the inline path import
    # card so external `.gprof` captures can be copied into the snapshot library.
    def begin_import_dialog : Nil
      {% if flag?(:darwin) %}
        P::SnapshotLibrary.pick_external_gprof do |picked|
          if path = picked
            @pending_import_lock.synchronize { @pending_import_path = path }
            @has_pending_import.set(true)
          end
        end
      {% else %}
        begin_import_path
      {% end %}
    end

    def begin_import_path : Nil
      @importing_path = true
      @renaming_path = nil
      @confirm_delete_path = nil
      import_path_field.buffer.replace_all("")
      bump_ui
    end

    def cancel_import_path : Nil
      return unless @importing_path
      @importing_path = false
      bump_ui
    end

    def commit_import_path : String?
      raw = import_path_field.buffer.text.strip
      return if raw.empty?
      imported = import_session(raw)
      @importing_path = false if imported
      imported
    end

    def import_session(source_path : String, label : String? = nil) : String?
      dest = context.workspace.import_profile_session(source_path, label: label)
      @closed_by_user = false
      reset_selection_for_new_session
      @timeline_canvas.zoom_fit
      poll_profile_sessions_dir(force: true)
      bump_ui
      dest
    rescue error : IO::Error | ArgumentError | JSON::ParseException | Garnet::Profile::FormatError
      context.log("Could not import profile #{source_path}: #{error.message}")
      nil
    end

    def toggle_baseline_snapshot(path : String) : Nil
      workspace = context.workspace
      full = File.expand_path(path, workspace.profile_root)
      if workspace.baseline_profile_path == full
        workspace.clear_baseline_session
        @active_tab = ViewTab::BottomUp if @active_tab.diff?
      else
        workspace.open_baseline_session(full)
      end
      bump_ui
    rescue error : IO::Error | ArgumentError | JSON::ParseException | Garnet::Profile::FormatError
      context.log("Could not load baseline profile #{path}: #{error.message}")
    end

    def clear_baseline : Nil
      context.workspace.clear_baseline_session
      @active_tab = ViewTab::BottomUp if @active_tab.diff?
      bump_ui
    end

    def swap_baseline : Nil
      if context.workspace.swap_profile_baseline
        reset_selection_for_new_session
        @timeline_canvas.zoom_fit
        bump_ui
      end
    end

    def begin_rename_snapshot(path : String) : Nil
      full = File.expand_path(path, context.workspace.profile_root)
      @renaming_path = full
      @confirm_delete_path = nil
      @importing_path = false
      rename_field.buffer.replace_all(context.workspace.profile_snapshot_label(full))
      bump_ui
    end

    def commit_rename_snapshot : Nil
      path = @renaming_path || return
      context.workspace.rename_profile_snapshot(path, rename_field.buffer.text)
      @renaming_path = nil
      bump_ui
    end

    def cancel_rename_snapshot : Nil
      return unless @renaming_path
      @renaming_path = nil
      bump_ui
    end

    def toggle_pin_snapshot(path : String, pinned : Bool) : Nil
      context.workspace.pin_profile_snapshot(path, pinned)
      bump_ui
    end

    def request_delete_snapshot(path : String) : Nil
      @confirm_delete_path = File.expand_path(path, context.workspace.profile_root)
      @renaming_path = nil
      bump_ui
    end

    def cancel_delete_snapshot : Nil
      return unless @confirm_delete_path
      @confirm_delete_path = nil
      bump_ui
    end

    def open_snapshot_context_menu(anchor : Entity, entry : P::ProfileSnapshotEntry) : Nil
      close_snapshot_context_menu
      workspace = context.workspace
      is_baseline = workspace.baseline_profile_path == entry.path
      path = entry.path
      pinned = entry.pinned
      font = context.font

      actions = [] of U::MenuAction
      actions << U::MenuAction.new(
        U::Label.new(is_baseline ? "Clear Baseline" : "Set as Baseline", font, 12.5_f32),
        -> { toggle_baseline_snapshot(path); nil }
      )
      if !is_baseline && !workspace.active_profile_session.nil? && workspace.profile_session_path != path
        actions << U::MenuAction.new(
          U::Label.new("Compare Against Active", font, 12.5_f32),
          -> {
            toggle_baseline_snapshot(path)
            select_tab(ViewTab::Diff)
            nil
          }
        )
      end
      actions << U::MenuAction.new(
        U::Label.new(pinned ? "Unpin" : "Pin to Top", font, 12.5_f32),
        -> { toggle_pin_snapshot(path, !pinned); nil }
      )
      actions << U::MenuAction.new(
        U::Label.new("Rename…", font, 12.5_f32),
        -> { begin_rename_snapshot(path); nil }
      )
      actions << U::MenuAction.new(
        U::Label.new("Export Perfetto…", font, 12.5_f32),
        -> {
          open_session(path)
          export_perfetto
          nil
        }
      )
      actions << U::MenuAction.new(
        U::Label.new("Delete…", font, 12.5_f32, P::Panels::RED),
        -> { request_delete_snapshot(path); nil }
      )

      menu = U::Widgets.menu(context.workspace.view.entity, anchor, actions, width: 188_f32)
      menu << U::Shown.new(true)
      @snapshot_context_menu = menu
    end

    def close_snapshot_context_menu : Nil
      if menu = @snapshot_context_menu
        menu.kill! unless menu.dead?
      end
      @snapshot_context_menu = nil
    end

    def confirm_delete_snapshot(path : String) : Bool
      @confirm_delete_path = nil
      full = File.expand_path(path, context.workspace.profile_root)
      deleted = context.workspace.delete_profile_snapshot(path)
      if deleted
        evict_cached_frame_textures(P::SnapshotLibrary.frames_dir(full))
        reset_selection_for_new_session if context.workspace.active_profile_session.nil?
        @active_tab = ViewTab::BottomUp if @active_tab.diff? && context.workspace.baseline_profile_session.nil?
        poll_profile_sessions_dir(force: true)
      end
      bump_ui
      deleted
    end

    private def evict_cached_frame_textures(frames_dir : String) : Nil
      prefix = "#{frames_dir}#{File::SEPARATOR}"
      @frame_textures.reject! { |k, _| k.starts_with?(prefix) || k == frames_dir }
    end

    def select_frame(frame : Int?) : Nil
      @timeline_frame = frame.try(&.to_u32)
      @selected_range = nil
      @selected_timeline_item = nil
      @selected_gpu_pass_index = nil
      @frame_strip.selected_frame = @timeline_frame
      @frame_strip.selected_range = nil
      @timeline_canvas.selected = nil
      @gpu_queue_canvas.selected_index = nil
      @timeline_canvas.zoom_fit
      bump_ui
    end

    def select_range(range : Tuple(UInt32, UInt32)?) : Nil
      @selected_range = range
      @timeline_frame = nil
      @selected_timeline_item = nil
      @selected_gpu_pass_index = nil
      @frame_strip.selected_range = range
      @frame_strip.selected_frame = nil
      @timeline_canvas.selected = nil
      @gpu_queue_canvas.selected_index = nil
      bump_ui
    end

    def clear_frame_selection : Nil
      return unless @timeline_frame || @selected_range || @frame_strip.zoom > 1.001
      @timeline_frame = nil
      @selected_range = nil
      @selected_timeline_item = nil
      @selected_gpu_pass_index = nil
      @frame_strip.selected_frame = nil
      @frame_strip.selected_range = nil
      @frame_strip.reset_view
      @timeline_canvas.selected = nil
      @gpu_queue_canvas.selected_index = nil
      @timeline_canvas.zoom_fit
      bump_ui
    end

    def narrowed? : Bool
      !@selected_range.nil? || !@timeline_frame.nil? || @frame_strip.zoom > 1.001
    end

    def select_timeline_item(selection : P::TimelineSelection) : Nil
      if @selected_timeline_item == selection
        clear_timeline_selection
        return
      end
      clear_gpu_selection
      @span_session_id = context.workspace.profile_session.try(&.object_id)
      context.workspace.prepare_profile_sources
      @selected_timeline_item = selection
      @timeline_canvas.selected = selection
      P::CpuTree.ancestor_ids_for(@cpu_tree_roots, selection).each do |ancestor_id|
        @expanded_nodes[ancestor_id] = true
      end
      bump_ui
    end

    def detail_scroll_position(tab : ViewTab = @active_tab) : U::ScrollPosition
      @detail_scroll_positions[tab]
    end

    def tree_expanded?(node : P::CpuTreeNode) : Bool
      @expanded_nodes.fetch(node.id, node.default_expanded?)
    end

    def toggle_tree_node(id : String, current : Bool) : Nil
      @expanded_nodes[id] = !current
      bump_ui
    end

    def clear_timeline_selection : Nil
      return unless @selected_timeline_item
      @selected_timeline_item = nil
      @timeline_canvas.selected = nil
      bump_ui
    end

    def select_gpu_pass(index : Int32) : Nil
      if @selected_gpu_pass_index == index
        clear_gpu_selection
        return
      end
      focus_gpu_pass(index)
    end

    private def focus_gpu_pass(index : Int32) : Nil
      clear_timeline_selection
      @span_session_id = context.workspace.profile_session.try(&.object_id)
      context.workspace.prepare_profile_sources
      @selected_gpu_pass_index = index
      @gpu_queue_canvas.selected_index = index
      @timeline_canvas.selected_gpu_pass_index = index
      bump_ui
    end

    def clear_gpu_selection : Nil
      return unless @selected_gpu_pass_index
      @selected_gpu_pass_index = nil
      @gpu_queue_canvas.selected_index = nil
      @timeline_canvas.selected_gpu_pass_index = nil
      bump_ui
    end

    def pull_from_device(platform : String? = nil, device : String? = nil) : Nil
      return if @pulling
      @pulling = true
      bump_ui
      context.workspace.pull_profile_sessions(platform, device) do |result|
        @pulling = false
        if result.is_a?(JSON::Any) && result["opened"]?.try(&.as_s?)
          reset_selection_for_new_session
        end
        bump_ui
      end
    end

    def record_player_build(profile_id : String? = nil) : Nil
      workspace = context.workspace
      if workspace.player_profiling?
        workspace.cancel_player_profile
        bump_ui
        return
      end
      @closed_by_user = false
      workspace.record_player_profile(profile_id) do |result|
        if result.is_a?(JSON::Any) && result["opened"]?.try(&.as_s?)
          reset_selection_for_new_session
          @timeline_canvas.zoom_fit
        end
        bump_ui
      end
      bump_ui
    end

    def open_session(path : String) : Bool
      context.workspace.open_profile_session(path)
      @closed_by_user = false
      reset_selection_for_new_session
      @timeline_canvas.zoom_fit
      bump_ui
      true
    rescue error : IO::Error | ArgumentError | JSON::ParseException
      context.log("Could not open profile session #{path}: #{error.message}")
      false
    end

    def close_session : Nil
      context.workspace.close_profile_session
      @closed_by_user = true
      reset_selection_for_new_session
      bump_ui
    end

    def save_live_session : String?
      path = context.workspace.save_live_profile_session
      bump_ui
      path
    rescue error : ArgumentError | IO::Error
      context.log("Could not save live session: #{error.message}")
      nil
    end

    def export_perfetto : String?
      path = context.workspace.export_perfetto
      @last_perfetto_path = path
      bump_ui
      path
    rescue error : ArgumentError | IO::Error
      context.log("Could not export Perfetto trace: #{error.message}")
      nil
    end

    def export_dump : String?
      workspace = context.workspace
      dir = context.session.try(&.project.root) || Dir.current
      target = File.join(dir, ".garnet", "frame-dump.json")
      Dir.mkdir_p(File.dirname(target))
      Editor.write_atomic(target) { |file| file << workspace.frame_dump_json.to_pretty_json << '\n' }
      @last_export_path = target
      context.log("Exported frame dump to #{target}")
      bump_ui
      target
    rescue error : IO::Error
      context.log("Could not export frame dump: #{error.message}")
      nil
    end

    def history_state : {Bool, Bool}
      budget = context.workspace.active_budget
      {budget.can_undo?, budget.can_redo?}
    end

    def history(undo : Bool) : Bool
      budget = context.workspace.active_budget
      changed = undo ? budget.undo : budget.redo
      return false unless changed
      bump_ui
      true
    end

    def save_active_document : Bool
      ref = context.workspace.budget_document_reference || return false
      session = context.session || return false
      file = session.open_document?(ref) || return false
      return false unless file.dirty?
      file.save
      context.log("Saved budget document #{ref}")
      true
    end

    def view : Entity
      @root ||= build_root
    end

    def activated : Nil
      poll_profile_sessions_dir(force: true)
      invalidate
      refresh
    end

    def deactivated : Nil
      workspace = context.workspace
      workspace.frame_profiler.try(&.enabled = false) unless workspace.live_profiler.recording?
      hide_hover_popover
      close_snapshot_context_menu
      close_grouping_menu
    end

    def refresh : Nil
      view
      drain_pending_import
      poll_profile_sessions_dir
      refresh_hover_popover
      workspace = context.workspace
      sig = compute_refresh_signature(workspace)
      return if sig == @seen
      @seen = sig

      session = workspace.active_profile_session
      budget_ms = workspace.active_budget.platform_target(workspace.budget_platform, "frame_ms") || 16.6

      rebuild_sidebar(workspace, budget_ms)
      rebuild_toolbar(workspace, session)
      rebuild_body(workspace, session, budget_ms)
      @seen = compute_refresh_signature(workspace)
      refresh_hover_popover
    end

    private def drain_pending_import : Nil
      return unless @has_pending_import.get
      picked = @pending_import_lock.synchronize do
        p = @pending_import_path
        @pending_import_path = nil
        @has_pending_import.set(false)
        p
      end
      import_session(picked) if picked
    end

    def active_frame_index(session : Garnet::Profile::Session?) : UInt32?
      return @timeline_frame if @timeline_frame
      return unless session
      Workspace.slowest_profile_frame(session)
    end

    def invalidate : Nil
      @seen = nil
    end

    private def reset_selection_for_new_session : Nil
      @audio_voices = false
      @audio_trace = nil
      @audio_page = 0
      @choosing = false
      @timeline_frame = nil
      @selected_range = nil
      @selected_timeline_item = nil
      @selected_gpu_pass_index = nil
      @selected_lane_id = nil
      @timeline_canvas.selected = nil
      @timeline_canvas.selected_lane_id = nil
      @timeline_canvas.selected_gpu_pass_index = nil
      @gpu_queue_canvas.selected_index = nil
      @frame_strip.reset_view
      @expanded_nodes.clear
      @expanded_activity_nodes.clear
      @detail_scroll_positions.each_value(&.offset=(0_f32))
      @collapsed_initialized_for = nil
      close_grouping_menu
      hide_hover_popover
    end

    private def bump_ui : Nil
      @ui_revision &+= 1
      @seen = nil
    end

    private def poll_profile_sessions_dir(*, force : Bool = false) : Nil
      now = Time.instant
      return if !force && (now - @profiles_watch_at) < WATCH_INTERVAL
      @profiles_watch_at = now
      snapshot = context.workspace.profile_session_files.map do |path|
        mtime = File.info?(path).try(&.modification_time.to_unix_ms) || 0_i64
        {path, mtime}
      end
      if @profiles_snapshot != snapshot
        @profiles_snapshot = snapshot
        @seen = nil
      end
    end

    private def compute_refresh_signature(workspace : Workspace) : UInt64
      {
        @ui_revision,
        @active_tab,
        @sidebar_collapsed,
        workspace.profile_session_revision,
        workspace.profile_session_path,
        workspace.baseline_profile_path,
        workspace.capture_frame_snapshots?,
        workspace.live_profiler.revision,
        workspace.live_profiler.size,
        workspace.live_profiler.recording?,
        workspace.player_profiling?,
        @choosing,
        @pulling,
        @importing_path,
        @renaming_path,
        @confirm_delete_path,
        snapshot_filter_query,
        activity_filter_query,
        @activity_grouping,
        @bottom_up_sort,
        @call_tree_sort,
        @event_log_sort_col,
        @event_log_sort_asc,
        @activity_case_sensitive,
        @activity_regex,
        @selected_lane_id,
        @collapsed_lanes.hash,
        @profiles_snapshot,
        @timeline_frame,
        @selected_range,
        @selected_timeline_item.try(&.name),
        @selected_gpu_pass_index,
        @frame_strip.zoom.round(3),
        @frame_strip.pan_frames.round(2),
        @timeline_canvas.zoom.round(3),
        @timeline_canvas.pan_ms.round(3),
      }.hash
    end

    private def active_hover_tip : P::HoverTip?
      return if @choosing
      @timeline_canvas.hover_tip || @gpu_queue_canvas.hover_tip || @frame_strip.hover_tip
    end

    private def refresh_hover_popover : Nil
      popover = @hover_popover || return
      tip = active_hover_tip
      unless tip
        hide_hover_popover
        return
      end

      pos = compute_popover_position(tip)
      return if @hover_key == tip.key && @hover_pos == pos

      if @hover_key != tip.key || popover.children.empty?
        P::Panels.populate_hover_popover(popover, context.font, tip)
        @hover_key = tip.key
      end
      @hover_pos = pos
      popover << popover[U::Style]
        .with_layout(L::Style.new(direction: :column, gap: 3_f32, padding: 8_f32, absolute: true, x: pos[0], y: pos[1]))
        .with_display(true)
    end

    private def compute_popover_position(tip : P::HoverTip) : Tuple(Float32, Float32)
      root_rect = @root.try(&.[U::Bounds]?.try(&.rect))
      rx = root_rect ? (tip.x - root_rect.x) : tip.x
      ry = root_rect ? (tip.y - root_rect.y) : tip.y
      est_h = 30_f32 + (tip.lines.size + tip.rows.size) * 18_f32
      max_w = root_rect ? root_rect.width : 1280_f32
      max_h = root_rect ? root_rect.height : 860_f32

      px = rx + 14_f32
      px = (rx - POPOVER_EST_W - 14_f32).clamp(8_f32, max_w - POPOVER_EST_W - 8_f32) if px + POPOVER_EST_W > max_w - 8_f32
      py = ry + 14_f32
      py = (ry - est_h - 10_f32).clamp(8_f32, max_h - est_h - 8_f32) if py + est_h > max_h - 8_f32
      {px.clamp(8_f32, {max_w - 40_f32, 8_f32}.max), py.clamp(8_f32, {max_h - 40_f32, 8_f32}.max)}
    end

    private def hide_hover_popover : Nil
      return if @hover_key.nil? && @hover_pos.nil?
      @hover_key = nil
      @hover_pos = nil
      if popover = @hover_popover
        popover.children.to_a.each(&.kill!)
        popover << popover[U::Style].with_display(false)
      end
    end

    private def register_recording_commands : Nil
      context.commands.register("profiler.record", "Capture Preview Profile", category: "Profiler", mode: "profiler") do
        context.workspace.live_profiler.record
        bump_ui
      end
      context.commands.register("profiler.pause", "Stop Preview Profile", category: "Profiler", mode: "profiler") do
        context.workspace.live_profiler.pause
        bump_ui
      end
      context.commands.register("profiler.clear", "Clear Preview Buffer", category: "Profiler", mode: "profiler") do
        context.workspace.live_profiler.clear
        context.workspace.clear_live_frame_snapshots
        reset_selection_for_new_session
        bump_ui
      end
      context.commands.register("profiler.save", "Save Preview Session (.gprof)", category: "Profiler", mode: "profiler") do
        save_live_session
      end
      context.commands.register("profiler.record_player", "Profile Game Build", category: "Profiler") do
        context.switch_mode("profiler")
        record_player_build
      end
    end

    private def register_session_commands : Nil
      context.commands.register("profiler.open", "Open Profile Dump (.gprof)…", category: "Profiler") do
        context.switch_mode("profiler")
        @choosing = true
        bump_ui
      end
      context.commands.register("profiler.close_session", "Close Profile Dump", category: "Profiler", mode: "profiler") do
        close_session
      end
      context.commands.register("profiler.pull_from_device", "Pull Profile Dumps from Device", category: "Profiler") do
        context.switch_mode("profiler")
        pull_from_device
      end
      context.commands.register("profiler.export_perfetto", "Export Perfetto Trace (.json)", category: "Profiler", mode: "profiler") do
        export_perfetto
      end
      context.commands.register("profiler.export", "Export Frame Dump JSON", category: "Profiler", mode: "profiler") do
        export_dump
      end
      context.commands.register("profiler.capture_frame", "Capture Frame Draws (.gframe)", category: "Profiler", mode: "profiler") do
        context.workspace.capture_frame
        bump_ui
      end
      context.commands.register("profiler.import_snapshot", "Import Profile Snapshot (.gprof)…", category: "Profiler") do
        context.switch_mode("profiler")
        begin_import_dialog
      end
      context.commands.register("profiler.toggle_snapshots_sidebar", "Toggle Snapshots Sidebar", category: "Profiler", mode: "profiler") do
        toggle_sidebar
      end
      context.commands.register("profiler.clear_baseline", "Clear Comparison Baseline", category: "Profiler", mode: "profiler") do
        clear_baseline
      end
      context.commands.register("profiler.swap_baseline", "Swap Baseline and Current Snapshot", category: "Profiler", mode: "profiler") do
        swap_baseline
      end
    end

    private def register_navigation_commands : Nil
      context.commands.register("profiler.tab_summary", "Profiler: Summary View", category: "Profiler", mode: "profiler") do
        select_tab(ViewTab::Summary)
      end
      context.commands.register("profiler.tab_bottom_up", "Profiler: Bottom-Up View", category: "Profiler", mode: "profiler") do
        select_tab(ViewTab::BottomUp)
      end
      context.commands.register("profiler.tab_cpu", "Profiler: Call Tree View", category: "Profiler", mode: "profiler") do
        select_tab(ViewTab::CallTree)
      end
      context.commands.register("profiler.tab_events", "Profiler: Event Log View", category: "Profiler", mode: "profiler") do
        select_tab(ViewTab::EventLog)
      end
      context.commands.register("profiler.tab_audio", "Profiler: Audio View", category: "Profiler", mode: "profiler") do
        select_tab(ViewTab::Audio)
      end
      context.commands.register("profiler.tab_diff", "Profiler: Comparison Diff View", category: "Profiler", mode: "profiler") do
        select_tab(ViewTab::Diff)
      end
      context.commands.register("profiler.slowest_frame", "Jump to Slowest Frame", category: "Profiler", mode: "profiler") do
        if session = context.workspace.active_profile_session
          select_frame(Workspace.slowest_profile_frame(session))
        end
      end
      context.commands.register("profiler.full_profile", "Profiler: Show Full Profile", category: "Profiler", mode: "profiler") do
        clear_frame_selection
      end
      context.commands.register("profiler.zoom_in", "Timeline Zoom In", category: "Profiler", mode: "profiler") do
        @timeline_canvas.zoom_in
        bump_ui
      end
      context.commands.register("profiler.zoom_out", "Timeline Zoom Out", category: "Profiler", mode: "profiler") do
        @timeline_canvas.zoom_out
        bump_ui
      end
      context.commands.register("profiler.zoom_fit", "Timeline Zoom Fit", category: "Profiler", mode: "profiler") do
        @timeline_canvas.zoom_fit
        bump_ui
      end
    end

    private def wire_canvas_callbacks : Nil
      @frame_strip.on_select_frame = ->(frame : UInt32) { select_frame(frame) }
      @frame_strip.on_select_range = ->(range : Tuple(UInt32, UInt32)) { select_range(range) }
      @frame_strip.on_clear_selection = -> { clear_frame_selection }
      @frame_strip.on_view_changed = -> { sync_zoom_from_frame_strip }
      @timeline_canvas.on_select = ->(selection : P::TimelineSelection) { select_timeline_item(selection) }
      @timeline_canvas.on_select_gpu_pass = ->(pass_idx : Int32) { select_gpu_pass(pass_idx) }
      @timeline_canvas.on_select_frame = ->(frame : UInt32) { select_frame(frame) }
      @timeline_canvas.on_toggle_lane = ->(_lane_id : String) {
        @collapsed_lanes = @timeline_canvas.collapsed_lanes
        bump_ui
      }
      @timeline_canvas.on_select_lane = ->(lane_id : String?) { select_lane(lane_id) }
      @timeline_canvas.on_view_changed = -> { sync_zoom_from_timeline }
      @timeline_canvas.on_zoom_reset = -> { clear_frame_selection }
      @gpu_queue_canvas.on_select = ->(pass_idx : Int32) { select_gpu_pass(pass_idx) }
    end

    private def sync_zoom_from_frame_strip : Nil
      return if @syncing_zoom
      @syncing_zoom = true
      begin
        norm_start, norm_span = @frame_strip.normalized_window
        @timeline_canvas.set_normalized_window(norm_start, norm_span)
      ensure
        @syncing_zoom = false
      end
      bump_ui
    end

    private def sync_zoom_from_timeline : Nil
      return if @syncing_zoom
      @syncing_zoom = true
      begin
        norm_start, norm_span = @timeline_canvas.normalized_window
        @frame_strip.set_normalized_window(norm_start, norm_span)
      ensure
        @syncing_zoom = false
      end
      bump_ui
    end

    private def build_root : Entity
      root = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false,
      ))
      root << U::BoxStyle.new(fill: :background)
      root << U::Semantics.new(:status, "Profiler", test_id: "profiler-view")

      # Collapsible left `Snapshots` sidebar matching Scenes/Assets/Code chrome.
      sidebar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
        clip: true, rounded_clip: false,
      ))
      sidebar << U::BoxStyle.new(fill: P::SidebarPanels::SIDEBAR_BG, right: U::Border.new(1_f32, P::SidebarPanels::SIDEBAR_BORDER))
      sidebar << U::Semantics.new(:status, "Snapshots Sidebar", test_id: "profiler-snapshots-sidebar")

      header_slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, shrink: 0_f32),
        clip: true, rounded_clip: false,
      ))

      sidebar_body = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
          basis: 0_f32, padding: 6_f32, gap: 6_f32),
        clip: true, rounded_clip: false,
      ))

      actions_holder = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, shrink: 0_f32),
      ))
      actions_panel = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 4_f32, align: :center, wrap: true,
          grow: 1_f32, basis: L::Length.points(0_f32), min_width: 0_f32, shrink: 0_f32),
      ))
      actions_holder << actions_panel

      filter_field = U::TextField.new("", context.font, 11.5_f32)
      @snapshot_filter_field = filter_field
      filter_box = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, height: L::Length.points(26_f32),
          padding: 3_f32, gap: 4_f32, shrink: 0_f32),
        clip: true, rounded_clip: false,
      ))
      filter_box << U::BoxStyle.new(fill: P::SidebarPanels::SIDEBAR_HEADER, radius: 4_f32,
        border: U::Border.new(1_f32, P::SidebarPanels::SIDEBAR_BORDER))
      filter_node = U::Widgets.text_field(filter_field, U::Style.new(
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32,
          height: L::Length.points(20_f32), padding: 2_f32),
        clip: true, rounded_clip: false,
      ))
      filter_node << U::Semantics.new(:text_field, "Filter snapshots", test_id: "profiler-snapshot-filter")
      filter_box << filter_node

      list_panel = U::Widgets.scroll_view(L::Style.new(
        direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 6_f32,
      ))

      sidebar_body << actions_holder
      sidebar_body << filter_box
      sidebar_body << list_panel
      sidebar << header_slot
      sidebar << sidebar_body

      # Main right profiler workspace area.
      main_area = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
          basis: 0_f32, padding: 8_f32, gap: 6_f32),
        clip: true, rounded_clip: false,
      ))
      main_area << U::BoxStyle.new(fill: :background)

      toolbar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 8_f32, align: :center, shrink: 0_f32),
      ))

      empty_or_picker_host = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_height: L::Length.points(0_f32), gap: 8_f32),
      ).with_display(false))

      # Persistent active-session layout:
      # Compare banner + top Frame Strip + vertical resizable split_pane(Unified Timeline, DevTools Bottom Detail Pane).
      session_host = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_height: L::Length.points(0_f32), gap: 6_f32),
      ).with_display(false))

      compare_banner_slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, shrink: 0_f32),
      ))
      frame_strip_slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, shrink: 0_f32),
      ))

      # Top pane of vertical split: Unified collapsible/selectable execution context timeline
      # aligned pixel-for-pixel horizontally with the top Frame Strip.
      timeline_card = make_card(grow: 1_f32, min_height: 0_f32, padding: 0_f32, gap: 0_f32)
      timeline_card << U::Semantics.new(:status, "Unified Timeline", test_id: "profiler-timeline-card")
      timeline_header_slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 8_f32, padding: 6_f32, align: :center, shrink: 0_f32),
      ))
      timeline_scroll_slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_height: L::Length.points(0_f32)),
        clip: true,
      ))
      timeline_scroll_slot << U::Scroll.new
      timeline_card << timeline_header_slot
      timeline_card << timeline_scroll_slot

      # Bottom pane of vertical split: Chrome DevTools detail pane.
      detail_card = make_card(grow: 1_f32, min_height: 0_f32, padding: 0_f32, gap: 0_f32)
      detail_card << U::Semantics.new(:status, "Profiler Detail", test_id: "profiler-detail-card")

      detail_tab_bar_slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 8_f32, padding: 4_f32, align: :center, shrink: 0_f32),
      ))
      detail_tab_bar_slot << U::BoxStyle.new(fill: P::DevToolsPanels::TAB_BAR_BG, bottom: U::Border.new(1_f32, :border))

      # Persistent Filter & Grouping toolbar so typing in Filter never loses focus.
      detail_filter_bar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 6_f32, padding: 5_f32, align: :center, shrink: 0_f32),
      ).with_display(false))
      detail_filter_bar << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))

      filter_left_slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 4_f32, align: :center, shrink: 0_f32),
      ))

      act_filter_field = U::TextField.new("", context.font, 11.5_f32)
      @activity_filter_field = act_filter_field
      act_filter_box = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, width: L::Length.points(210_f32),
          height: L::Length.points(24_f32), padding: 3_f32, shrink: 0_f32),
        clip: true, rounded_clip: false,
      ))
      act_filter_box << U::BoxStyle.new(fill: P::SidebarPanels::SIDEBAR_HEADER, radius: 4_f32,
        border: U::Border.new(1_f32, P::SidebarPanels::SIDEBAR_BORDER))
      act_filter_node = U::Widgets.text_field(act_filter_field, U::Style.new(
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32,
          height: L::Length.points(18_f32), padding: 2_f32),
        clip: true, rounded_clip: false,
      ))
      act_filter_node << U::Semantics.new(:text_field, "Filter activities", test_id: "profiler-activity-filter")
      act_filter_box << act_filter_node

      filter_right_slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 6_f32, align: :center, shrink: 0_f32),
      ))

      detail_filter_bar << filter_left_slot
      detail_filter_bar << act_filter_box
      detail_filter_bar << filter_right_slot

      detail_body_scroll = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: 1_f32, min_height: L::Length.points(0_f32), padding: 4_f32, gap: 2_f32),
        clip: true, rounded_clip: false,
      ))

      detail_card << detail_tab_bar_slot
      detail_card << detail_filter_bar
      detail_card << detail_body_scroll

      vertical_split = U::Widgets.split_pane(timeline_card, detail_card, nil,
        vertical: true, minimum: 0.20_f32, maximum: 0.80_f32, collapsed_extent: 0_f32,
        priority: :first, extent: 280_f32,
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32))

      session_host << compare_banner_slot
      session_host << frame_strip_slot
      session_host << vertical_split

      main_area << toolbar
      main_area << empty_or_picker_host
      main_area << session_host

      popover = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, gap: 3_f32, padding: 8_f32, absolute: true),
      ).with_display(false))
      popover << Garnet::Scene::Components::Z.new(-3_f32)
      popover << U::BoxStyle.new(fill: :popover, radius: 6_f32, border: U::Border.new(1_f32, :border))
      popover << U::Semantics.new(:tooltip, "Profiler Hover Detail", test_id: "profiler-hover-popover")

      @sidebar_panel = sidebar
      @sidebar_header_slot = header_slot
      @sidebar_actions_panel = actions_panel
      @sidebar_list_panel = list_panel
      @toolbar_panel = toolbar
      @empty_or_picker_host = empty_or_picker_host
      @session_host = session_host
      @compare_banner_slot = compare_banner_slot
      @frame_strip_slot = frame_strip_slot
      @timeline_header_slot = timeline_header_slot
      @timeline_scroll_slot = timeline_scroll_slot
      @detail_tab_bar_slot = detail_tab_bar_slot
      @detail_filter_bar = detail_filter_bar
      @filter_left_slot = filter_left_slot
      @filter_right_slot = filter_right_slot
      @detail_body_scroll = detail_body_scroll
      @hover_popover = popover

      split = U::Widgets.split_pane(sidebar, main_area, nil, minimum: 0.12_f32, maximum: 0.45_f32,
        collapsed_extent: 0_f32, priority: :second, extent: 260_f32,
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32))
      @sidebar_split = split
      @detail_split = vertical_split
      if pending = @pending_layout
        apply_layout_state(pending)
      end
      root << split
      root << popover
      root
    end

    private def rebuild_sidebar(workspace : Workspace, budget_ms : Float64) : Nil
      header_slot = @sidebar_header_slot || return
      actions_panel = @sidebar_actions_panel || return
      list_panel = @sidebar_list_panel || return
      entries = workspace.profile_snapshots

      clear_children(header_slot)
      header_slot << P::SidebarPanels.build_header(context.font, entries.size) do
        self.sidebar_collapsed = true
      end

      clear_children(actions_panel)
      U.build(actions_panel, context.font, text_size: 11.5_f32, text_color: P::Panels::FG) do |gui|
        running = workspace.player_profiling?
        P::Panels.button(gui, running ? "Stop" : "Record", marked: running, test_id: "profiler-sidebar-record") do
          record_player_build
        end
        P::Panels.button(gui, "Frames", marked: workspace.capture_frame_snapshots?, test_id: "profiler-sidebar-frames") do
          toggle_capture_frame_snapshots
        end
        P::Panels.button(gui, "Import…", marked: @importing_path, test_id: "profiler-sidebar-import") do
          begin_import_dialog
        end
        P::Panels.button(gui, "Path…", marked: @importing_path, test_id: "profiler-sidebar-import-path") do
          @importing_path ? cancel_import_path : begin_import_path
        end
        P::Panels.button(gui, @pulling ? "Pulling…" : "Pull", marked: @pulling, test_id: "profiler-sidebar-pull") do
          pull_from_device
        end
      end

      clear_children(list_panel)
      P::SidebarPanels.populate_sidebar_list(list_panel, self, workspace, entries, budget_ms)
    end

    private def clear_children(panel : Entity) : Nil
      panel.children.to_a.each(&.kill!)
    end

    private def rebuild_toolbar(workspace : Workspace, session : Garnet::Profile::Session?) : Nil
      panel = @toolbar_panel || return
      clear_children(panel)
      rec = workspace.live_profiler
      has_session = !session.nil? && !session.frames.empty?
      show_bar = @sidebar_collapsed || has_session || workspace.player_profiling?
      panel << panel[U::Style].with_display(show_bar)
      return unless show_bar

      if (sidebar = @sidebar_panel) && @sidebar_collapsed
        panel << P::SidebarPanels.build_expand_button(sidebar) { self.sidebar_collapsed = false }
      end
      U.build(panel, context.font, text_size: 12_f32, text_color: P::Panels::FG) do |gui|
        build_session_actions(gui, workspace, rec, has_session)

        gui.add(U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32))))

        if session && !session.frames.empty?
          build_toolbar_legend(gui, session)
        end

        build_toolbar_status(gui, workspace, session)

        if has_session
          gui.add(P::SidebarPanels.build_export_button { export_perfetto })
        end
      end
    end

    private def build_session_actions(gui, workspace, rec, has_session) : Nil
      gui.row(gap: 8_f32, align: :center, shrink: 0_f32) do
        if has_session
          title = workspace.profile_snapshot_label(workspace.profile_session_path || workspace.last_saved_preview_profile_path)
          P::Panels.label(gui, title, size: 12.5_f32, color: P::Panels::FG, test_id: "profiler-active-title")
        end
        if workspace.profile_session.nil? && !rec.empty?
          P::Panels.button(gui, "Save Snapshot", test_id: "profiler-save-snapshot") { save_live_session }
          P::Panels.button(gui, "Clear", test_id: "profiler-clear") do
            rec.clear
            workspace.clear_live_frame_snapshots
            reset_selection_for_new_session
            bump_ui
          end
        end
      end
    end

    private def build_toolbar_legend(gui : U::Builder, session : Garnet::Profile::Session) : Nil
      gui.row(gap: 10_f32, align: :center, shrink: 0_f32) do
        add_legend_item(gui, P::CanvasDraw::GREEN, "Frame")
        add_legend_item(gui, P::CanvasDraw::AMBER, "Over budget")
        add_legend_item(gui, P::CanvasDraw::RED, "Hitch")
        add_legend_item(gui, P::CanvasDraw::MAGENTA, "GC")
        add_legend_item(gui, P::CanvasDraw::CYAN, "GPU", line: true)
        add_legend_item(gui, P::CanvasDraw::GOLD, "Marker") unless session.markers.empty?
      end
    end

    private def add_legend_item(gui : U::Builder, color : Garnet::Color, text : String, *, line : Bool = false) : Nil
      gui.row(gap: 4_f32, align: :center, shrink: 0_f32) do
        swatch = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(
            width: L::Length.points(line ? 12_f32 : 8_f32),
            height: L::Length.points(line ? 2_f32 : 8_f32),
            shrink: 0_f32,
          ),
        ))
        swatch << U::BoxStyle.new(fill: color, radius: line ? 1_f32 : 2_f32)
        gui.add(swatch)
        P::Panels.label(gui, text, size: 11_f32, color: P::Panels::MUTED)
      end
    end

    private def build_toolbar_status(gui : U::Builder, workspace : Workspace, session : Garnet::Profile::Session?) : Nil
      gui.row(gap: 8_f32, align: :center, shrink: 0_f32) do
        if workspace.player_profiling?
          P::Panels.label(gui, "Profiling build running…", size: 11.5_f32, color: P::Panels::AMBER, test_id: "profiler-status")
        elsif session && session.frames.size > 1
          P::Panels.button(gui, "Slowest", test_id: "profiler-jump-slowest") do
            select_frame(Workspace.slowest_profile_frame(session))
          end
        end
      end
    end

    private def rebuild_body(workspace : Workspace, session : Garnet::Profile::Session?, budget_ms : Float64) : Nil
      empty_host = @empty_or_picker_host || return
      session_host = @session_host || return

      if @choosing
        empty_host << empty_host[U::Style].with_display(true)
        session_host << session_host[U::Style].with_display(false)
        clear_children(empty_host)
        picker = make_card(grow: 1_f32, min_height: 0_f32, scrollable: true)
        P::Panels.build_session_picker(picker, self, workspace)
        empty_host << picker
        return
      end

      if session.nil? || session.frames.empty?
        empty_host << empty_host[U::Style].with_display(true)
        session_host << session_host[U::Style].with_display(false)
        clear_children(empty_host)
        empty_card = make_card(grow: 1_f32, min_height: 0_f32, padding: 16_f32, gap: 10_f32)
        empty_card << U::Semantics.new(:status, "Empty Profiler", test_id: "profiler-empty-state")
        P::Panels.build_empty_state(empty_card, self, workspace)
        empty_host << empty_card
        return
      end

      empty_host << empty_host[U::Style].with_display(false)
      clear_children(empty_host)
      session_host << session_host[U::Style].with_display(true)
      rebuild_session_body(workspace, session, budget_ms)
    end

    private def scope_frames(session : Garnet::Profile::Session) : Array(Garnet::Profile::FrameSample)
      if range = @selected_range
        selected = session.frames.select { |frame| frame.index >= range[0] && frame.index <= range[1] }
        return selected unless selected.empty?
      elsif frame_id = @timeline_frame
        selected = session.frames.select(&.index.==(frame_id))
        return selected unless selected.empty?
      end
      session.frames
    end

    private def rebuild_session_body(
      workspace : Workspace,
      session : Garnet::Profile::Session,
      budget_ms : Float64,
    ) : Nil
      scope = scope_frames(session)
      rep_idx = representative_frame_index(session, scope)
      timeline = rep_idx ? session.timeline(rep_idx) : nil
      cpu_lanes = timeline ? build_cpu_lanes(session, timeline) : [] of P::RenderedLane
      timeline_cpu_lanes = timeline ? enrich_flamegraph_lanes(cpu_lanes, timeline) : [] of P::RenderedLane
      gpu_passes = resolve_scope_gpu_passes(session, scope, timeline, rep_idx, workspace)
      frame_sample = rep_idx ? session.frames.find { |sample| sample.index == rep_idx } : nil
      vram_by_frame = compute_frame_vram(session)
      scope_vram = compute_scope_vram(scope, vram_by_frame)

      snapshot_files = session_snapshot_files(workspace)
      frame_thumbs = build_frame_thumbs(scope, snapshot_files)
      unified_lanes = build_unified_lanes(timeline_cpu_lanes, gpu_passes, frame_thumbs)

      # If the user selected a track that no longer exists in this frame, clear it.
      if sel_id = @selected_lane_id
        unless unified_lanes.any? { |lane| lane.id == sel_id }
          @selected_lane_id = nil
        end
      end

      sync_canvas_data(timeline, unified_lanes, gpu_passes, frame_thumbs, rep_idx, budget_ms)

      comparison = workspace.active_profile_comparison
      rebuild_session_header(comparison, session, budget_ms, vram_by_frame)

      # Unified timeline header + scrollable canvas.
      rebuild_timeline(session, scope, timeline, gpu_passes, budget_ms)

      # Scope bottom detail panels to the selected track when one is active.
      # Feed the multi-level `timeline_cpu_lanes` (`Phase -> System -> nested spans`)
      # so `Bottom-Up` and `Call Tree` reflect the real execution hierarchy as true inverses.
      selected_track_label = @selected_lane_id.try { |id| unified_lanes.find { |lane| lane.id == id }.try(&.label) }
      detail_lanes = scoped_detail_lanes(timeline_cpu_lanes, gpu_passes)
      detail_gpu_passes = scoped_detail_gpu_passes(gpu_passes)
      resource_text = frame_sample ? format_scope_resources(scope, frame_sample, scope_vram) : nil

      if tab_slot = @detail_tab_bar_slot
        clear_children(tab_slot)
        P::DevToolsPanels.build_detail_tab_bar(tab_slot, self, comparison, @active_tab.audio? ? nil : selected_track_label, resource_text)
      end

      rebuild_detail_tab_content(
        session, scope, timeline, frame_sample,
        cpu_lanes, detail_lanes, gpu_passes, detail_gpu_passes,
        scope_vram, budget_ms, comparison, selected_track_label,
        rep_idx.try { |idx| load_frame_texture(snapshot_files[idx]?) },
      )
    end

    private def rebuild_timeline(session, scope, timeline, gpu_passes, budget_ms) : Nil
      gpu_ms = gpu_passes.compact_map(&.gpu_ms).sum
      if hdr = @timeline_header_slot
        clear_children(hdr)
        U.build(hdr, context.font, text_size: 11.5_f32, text_color: P::Panels::FG) do |gui|
          build_scope_badges(gui, session, scope, timeline, gpu_ms, budget_ms)
          gui.add(U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32))))
          P::Panels.label(gui, @timeline_canvas.zoom_label, size: 11_f32, color: P::Panels::MUTED, test_id: "profiler-zoom-label")
          P::Panels.button(gui, "-", test_id: "profiler-zoom-out") do
            @timeline_canvas.zoom_out
            bump_ui
          end
          P::Panels.button(gui, "+", test_id: "profiler-zoom-in") do
            @timeline_canvas.zoom_in
            bump_ui
          end
          P::Panels.button(gui, "Fit", test_id: "profiler-zoom-fit") do
            @timeline_canvas.zoom_fit
            bump_ui
          end
        end
      end

      if scroll = @timeline_scroll_slot
        clear_children(scroll)
        canvas_h = {@timeline_canvas.total_height, 140_f32}.max
        canvas = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(height: L::Length.points(canvas_h), shrink: 0_f32),
          clip: true, rounded_clip: false,
        ))
        canvas << U::Semantics.new(:status, "Unified Execution Timeline", test_id: "profiler-timeline-canvas")
        @timeline_canvas.attach(canvas)
        scroll << canvas
      end
    end

    private def rebuild_session_header(comparison, session, budget_ms, vram_by_frame) : Nil
      if slot = @compare_banner_slot
        clear_children(slot)
        if cmp = comparison
          slot << P::SidebarPanels.build_compare_banner(context.font, self, cmp)
        end
      end

      if slot = @frame_strip_slot
        clear_children(slot)
        slot << build_frame_strip_panel(session, budget_ms, vram_by_frame)
      end
    end

    private def session_snapshot_files(workspace)
      snap_session_path = workspace.profile_session_path || workspace.last_saved_preview_profile_path
      snapshot_files = if path = snap_session_path
                         P::SnapshotLibrary.frame_snapshot_files(path)
                       else
                         P::SnapshotLibrary.frame_snapshot_files_in_dir(workspace.live_frames_dir)
                       end
      ensure_default_lane_collapse(snap_session_path || workspace.live_frames_dir || "live", snapshot_files)
      snapshot_files
    end

    private def ensure_default_lane_collapse(session_key : String, snapshot_files : Hash(UInt32, String)) : Nil
      return if @collapsed_initialized_for == session_key
      @collapsed_initialized_for = session_key
      if snapshot_files.empty?
        @collapsed_lanes << "frames"
      else
        @collapsed_lanes.delete("frames")
      end
    end

    private def build_frame_thumbs(
      scope : Array(Garnet::Profile::FrameSample),
      snapshot_files : Hash(UInt32, String),
    ) : Array(P::FrameThumbItem)
      return [] of P::FrameThumbItem if scope.empty?
      # Show up to 12 evenly sampled frames in the filmstrip when viewing a
      # multi-frame scope, or the single selected frame when inspecting one frame.
      chosen = if scope.size <= 12
                 scope
               else
                 step = (scope.size - 1).to_f64 / 11.0
                 (0...12).map { |i| scope[(i * step).round.to_i.clamp(0, scope.size - 1)] }.uniq!(&.index)
               end
      cursor = 0.0
      chosen.map do |sample|
        dur = sample.interval_ns / 1e6
        tex = load_frame_texture(snapshot_files[sample.index]?)
        item = P::FrameThumbItem.new(sample.index, dur, cursor, tex)
        cursor += dur
        item
      end
    end

    private def load_frame_texture(path : String?) : Garnet::Graphics::Texture?
      return unless path && File.file?(path)
      return @frame_textures[path] if @frame_textures.has_key?(path)
      @frame_textures[path] = if P::RawFrameSnapshot.raw_file?(path)
                                P::RawFrameSnapshot.to_texture(path)
                              else
                                context.load_image(path)
                              end
    end

    private def build_unified_lanes(
      cpu_lanes : Array(P::RenderedLane),
      gpu_passes : Array(P::GpuPassItem),
      frame_thumbs : Array(P::FrameThumbItem),
    ) : Array(P::RenderedLane)
      lanes = [] of P::RenderedLane
      lanes << P::RenderedLane.new("frames", "Frames", :frames, [] of P::TimelineSelection) unless frame_thumbs.empty?
      lanes.concat(cpu_lanes)
      unless gpu_passes.empty?
        lanes << P::ActivityAnalyzer.gpu_lane_from_passes(gpu_passes)
      end
      lanes
    end

    private def scoped_detail_lanes(
      cpu_lanes : Array(P::RenderedLane),
      gpu_passes : Array(P::GpuPassItem),
    ) : Array(P::RenderedLane)
      sel = @selected_lane_id
      return [P::ActivityAnalyzer.gpu_lane_from_passes(gpu_passes)] if sel == "gpu"
      if sel.nil? || sel == "frames"
        world_has_nested_render = cpu_lanes.any? do |lane|
          lane.kind == :cpu && lane.spans.any? { |span| span.kind == :render && !span.group }
        end
        return world_has_nested_render ? cpu_lanes.reject { |lane| lane.id == P::RENDER_LANE.to_s } : cpu_lanes
      end
      filtered = cpu_lanes.select { |lane| lane.id == sel }
      filtered.empty? ? cpu_lanes : filtered
    end

    private def scoped_detail_gpu_passes(gpu_passes : Array(P::GpuPassItem)) : Array(P::GpuPassItem)
      sel = @selected_lane_id
      return gpu_passes if sel.nil? || sel == "gpu" || sel == "frames"
      [] of P::GpuPassItem
    end

    private def build_audio_detail(session, scope, filter_bar, left_slot, right_slot)
      frames = scope.map(&.index).to_set
      if @audio_voices && !session.audio_voices.empty?
        traces = P::VoiceTrace.collect(session, frames, activity_filter, @audio_trace)
        unless @audio_trace
          filter_bar << filter_bar[U::Style].with_display(true)
          P::DevToolsPanels.populate_filter_controls(left_slot, right_slot, self,
            show_grouping: false, match_count: traces.size)
        end
      end
      P::AudioPanel.build(self, session, frames, @detail_scroll_positions[ViewTab::Audio], traces)
    end

    private def rebuild_detail_tab_content(
      session : Garnet::Profile::Session,
      scope : Array(Garnet::Profile::FrameSample),
      timeline : Garnet::Profile::Timeline?,
      frame_sample : Garnet::Profile::FrameSample?,
      all_cpu_lanes : Array(P::RenderedLane),
      detail_lanes : Array(P::RenderedLane),
      all_gpu_passes : Array(P::GpuPassItem),
      detail_gpu_passes : Array(P::GpuPassItem),
      scope_vram : Float64,
      budget_ms : Float64,
      comparison : P::ProfileComparison::Result?,
      selected_track_label : String?,
      frame_texture : Garnet::Graphics::Texture?,
    ) : Nil
      filter_bar = @detail_filter_bar || return
      left_slot = @filter_left_slot || return
      right_slot = @filter_right_slot || return
      body = @detail_body_scroll || return

      clear_children(body)
      clear_children(left_slot)
      clear_children(right_slot)

      show_filter = @active_tab.in?(ViewTab::BottomUp, ViewTab::CallTree, ViewTab::EventLog)
      filter_bar << filter_bar[U::Style].with_display(show_filter)

      base_ms = detail_base_ms(timeline, detail_lanes, detail_gpu_passes)
      filter = activity_filter

      case @active_tab
      in .audio?
        body << build_audio_detail(session, scope, filter_bar, left_slot, right_slot)
      in .summary?
        panel = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :column, grow: 1_f32, min_height: 0_f32, gap: 8_f32),
          clip: true,
        ))
        panel << U::Scroll.new(@detail_scroll_positions[ViewTab::Summary])
        panel << U::Semantics.new(:status, "Profiler Summary", test_id: "profiler-summary-panel")
        P::DevToolsPanels.build_summary_panel(
          panel, self, timeline, frame_sample, detail_lanes, detail_gpu_passes,
          budget_ms, scope_vram, frame_texture, selected_track_label,
        )
        body << panel
      in .bottom_up?
        gpu_selected = @selected_lane_id == "gpu"
        rows = P::ActivityAnalyzer.build_bottom_up(detail_lanes, base_ms,
          grouping: @activity_grouping, filter: filter, sort: @bottom_up_sort,
          gpu_passes: gpu_selected ? detail_gpu_passes : [] of P::GpuPassItem)
        P::DevToolsPanels.populate_filter_controls(left_slot, right_slot, self,
          show_grouping: true, match_count: rows.size)
        panel = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :column, grow: 1_f32, min_height: 0_f32, gap: 2_f32),
          clip: true, rounded_clip: false,
        ))
        panel << U::Semantics.new(:status, "Bottom-Up Activity", test_id: "profiler-bottom-up-panel")
        P::DevToolsPanels.build_activity_table(panel, self, rows,
          empty_text: "No activities match the current filter.", test_prefix: "profiler-bu",
          show_gpu_columns: gpu_selected,
          scroll_position: @detail_scroll_positions[ViewTab::BottomUp])
        body << panel
      in .call_tree?
        gpu_selected = @selected_lane_id == "gpu"
        rows = P::ActivityAnalyzer.build_call_tree(detail_lanes, base_ms,
          grouping: @activity_grouping, filter: filter, sort: @call_tree_sort,
          gpu_passes: gpu_selected ? detail_gpu_passes : [] of P::GpuPassItem)
        P::DevToolsPanels.populate_filter_controls(left_slot, right_slot, self,
          show_grouping: true, match_count: rows.size)
        panel = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :column, grow: 1_f32, min_height: 0_f32, gap: 2_f32),
          clip: true, rounded_clip: false,
        ))
        panel << U::Semantics.new(:status, "Call Tree", test_id: "profiler-cpu-panel")
        P::DevToolsPanels.build_activity_table(panel, self, rows,
          empty_text: "No call tree entries match the current filter.", test_prefix: "profiler-ct",
          show_gpu_columns: gpu_selected,
          scroll_position: @detail_scroll_positions[ViewTab::CallTree])
        body << panel
      in .event_log?
        markers = event_log_markers(timeline)
        entries = P::ActivityAnalyzer.build_event_log(detail_lanes, markers, detail_gpu_passes, filter: filter)
        P::DevToolsPanels.populate_filter_controls(left_slot, right_slot, self,
          show_grouping: false, match_count: entries.size)
        panel = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :column, grow: 1_f32, min_height: 0_f32, gap: 2_f32),
          clip: true, rounded_clip: false,
        ))
        panel << U::Semantics.new(:status, "Event Log", test_id: "profiler-events-panel")
        P::DevToolsPanels.build_event_log_panel(panel, self, entries,
          scroll_position: @detail_scroll_positions[ViewTab::EventLog])
        body << panel
      in .diff?
        panel = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :column, grow: 1_f32, min_height: 0_f32, gap: 6_f32),
        ))
        panel << U::Semantics.new(:status, "Snapshot Comparison", test_id: "profiler-diff-panel")
        P::SidebarPanels.build_diff_panel(panel, self, comparison)
        body << panel
      end
    end

    private def event_log_markers(timeline) : Array(Garnet::Profile::TimelineSpan)
      (@selected_lane_id.nil? || @selected_lane_id == "frames") ? (timeline ? timeline.markers : [] of Garnet::Profile::TimelineSpan) : [] of Garnet::Profile::TimelineSpan
    end

    private def detail_base_ms(
      timeline : Garnet::Profile::Timeline?,
      lanes : Array(P::RenderedLane),
      gpu_passes : Array(P::GpuPassItem),
    ) : Float64
      if @selected_lane_id == "gpu"
        gpu_total = gpu_passes.sum { |gpu_pass| gpu_pass.gpu_ms || gpu_pass.cpu_ms }
        return {gpu_total, 0.001}.max
      end
      if @selected_lane_id
        lane_total = lanes.sum { |lane| lane.spans.select(&.depth.==(0)).sum(&.milliseconds) }
        return {lane_total, 0.001}.max
      end
      timeline ? {timeline.work_ms, timeline.span_ms, 0.001}.max : 16.6
    end

    private def representative_frame_index(session : Garnet::Profile::Session,
                                           scope : Array(Garnet::Profile::FrameSample)) : UInt32?
      return scope.first.index if scope.size == 1
      scope.max_by?(&.interval_ns).try(&.index) || active_frame_index(session)
    end

    private def resolve_scope_gpu_passes(
      session : Garnet::Profile::Session,
      scope : Array(Garnet::Profile::FrameSample),
      timeline : Garnet::Profile::Timeline?,
      rep_idx : UInt32?,
      workspace : Workspace,
    ) : Array(P::GpuPassItem)
      return build_range_gpu_passes(session, scope, workspace) if scope.size > 1
      pass_dumps = (workspace.profile_session.nil? && rep_idx) ? workspace.live_profiler.pass_details(rep_idx) : [] of Garnet::Graphics::RenderPassDump
      timeline ? build_gpu_passes(timeline, pass_dumps) : [] of P::GpuPassItem
    end

    private def build_range_gpu_passes(
      session : Garnet::Profile::Session,
      scope : Array(Garnet::Profile::FrameSample),
      workspace : Workspace,
    ) : Array(P::GpuPassItem)
      frame_start_by_id = {} of UInt32 => Int64
      scope.each { |frame| frame_start_by_id[frame.index] = frame.start_ns }
      count = scope.size.to_f64
      grouped = {} of UInt16 => Array(Garnet::Profile::PassSample)
      order = [] of UInt16
      session.passes.each do |pass|
        next unless frame_start_by_id.has_key?(pass.frame)
        unless grouped.has_key?(pass.name)
          grouped[pass.name] = [] of Garnet::Profile::PassSample
          order << pass.name
        end
        grouped[pass.name] << pass
      end
      rep_dumps = workspace.profile_session.nil? ? latest_scope_pass_dumps(scope, workspace) : {} of String => Garnet::Graphics::RenderPassDump
      order.map_with_index do |name_idx, idx|
        items = grouped[name_idx]
        name = session.name(name_idx)
        avg_cpu = (items.sum(&.cpu_ns) / 1e6) / count
        timed_gpu = items.select { |item| item.gpu_ns >= 0 }
        avg_gpu = timed_gpu.empty? ? nil : ((timed_gpu.sum(&.gpu_ns) / 1e6) / count)
        start_offsets = items.compact_map do |item|
          next if item.gpu_start_ns == Garnet::Profile::NO_START
          (item.gpu_start_ns - frame_start_by_id[item.frame]).to_f64 / 1e6
        end
        avg_gpu_start = start_offsets.empty? ? nil : (start_offsets.sum / start_offsets.size.to_f64)
        avg_draws = (items.sum(&.draws) / count).round(0).to_i
        avg_inst = (items.sum(&.instances) / count).round(0).to_i
        avg_tris = (items.sum(&.triangles) / count).round(0).to_i64
        P::GpuPassItem.new(idx, name, avg_cpu, avg_gpu, avg_draws, avg_inst, avg_tris, rep_dumps[name]?, avg_gpu_start)
      end
    end

    private def latest_scope_pass_dumps(
      scope : Array(Garnet::Profile::FrameSample),
      workspace : Workspace,
    ) : Hash(String, Garnet::Graphics::RenderPassDump)
      result = {} of String => Garnet::Graphics::RenderPassDump
      scope.reverse_each do |frame|
        dumps = workspace.live_profiler.pass_details(frame.index)
        next if dumps.empty?
        dumps.each { |dump| result[dump.name] ||= dump }
        break
      end
      result
    end

    private def sync_canvas_data(
      timeline : Garnet::Profile::Timeline?,
      unified_lanes : Array(P::RenderedLane),
      gpu_passes : Array(P::GpuPassItem),
      frame_thumbs : Array(P::FrameThumbItem),
      rep_idx : UInt32?,
      budget_ms : Float64,
    ) : Nil
      @timeline_canvas.lanes = unified_lanes
      @timeline_canvas.markers = timeline ? timeline.markers : [] of Garnet::Profile::TimelineSpan
      @timeline_canvas.passes = timeline ? timeline.passes : [] of Garnet::Profile::TimelinePass
      @timeline_canvas.gpu_passes = gpu_passes
      @timeline_canvas.gpu_fallback_start_ms = gpu_fallback_start_ms(unified_lanes)
      @timeline_canvas.frame_thumbs = frame_thumbs
      @timeline_canvas.active_frame_index = rep_idx
      @timeline_canvas.collapsed_lanes = @collapsed_lanes
      @timeline_canvas.selected_lane_id = @selected_lane_id
      gpu_max_end = gpu_passes.compact_map { |gpu_pass| (gs = gpu_pass.gpu_start_ms) ? (gs + (gpu_pass.gpu_ms || gpu_pass.cpu_ms)) : nil }.max? || 0.0
      @timeline_canvas.span_ms = timeline ? {timeline.span_ms, cpu_lanes_end_ms(unified_lanes), gpu_max_end, 0.001}.max : 16.6
      @timeline_canvas.budget_ms = budget_ms
      @timeline_canvas.selected = @selected_timeline_item
      @timeline_canvas.selected_gpu_pass_index = @selected_gpu_pass_index

      @gpu_queue_canvas.passes = gpu_passes
      @gpu_queue_canvas.selected_index = @selected_gpu_pass_index
    end

    # When viewing older v1–4 `.gprof` files that lack hardware `gpu_start_ms`,
    # anchors GPU passes to the start of `render.frame` (or `Render (CPU)`)
    # instead of bunching them at `0.0 ms`.
    private def gpu_fallback_start_ms(lanes : Array(P::RenderedLane)) : Float64
      lanes.each do |lane|
        next unless lane.kind == :cpu
        if rf = lane.spans.find { |span| !span.group && span.name == "render.frame" }
          return rf.start_ms
        end
      end
      lanes.each do |lane|
        next unless lane.kind == :render
        if first = lane.spans.reject(&.group).min_by?(&.start_ms)
          return first.start_ms
        end
      end
      0.0
    end

    private def make_card(*, grow : Float32, min_height : Float32, padding : Float32 = 8_f32,
                          gap : Float32 = 6_f32, scrollable : Bool = false) : Entity
      card = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, grow: grow, min_height: L::Length.points(min_height),
          gap: gap, padding: padding),
        clip: true,
      ))
      card << U::BoxStyle.new(fill: :surface, radius: 4_f32, border: U::Border.new(1_f32, :border))
      card << U::Scroll.new if scrollable
      card
    end

    private def build_frame_strip_panel(session : Garnet::Profile::Session, budget_ms : Float64,
                                        vram_by_frame : Hash(UInt32, Float64)) : Entity
      @frame_strip.frames = session.frames
      @frame_strip.gpu_ms_by_frame = compute_frame_gpu_totals(session)
      @frame_strip.vram_bytes_by_frame = vram_by_frame
      @frame_strip.budget_ms = budget_ms
      @frame_strip.selected_frame = @selected_range ? nil : @timeline_frame
      @frame_strip.selected_range = @selected_range

      wrapper = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, gap: 2_f32, shrink: 0_f32),
      ))
      legend = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 12_f32, align: :center, shrink: 0_f32),
      ))
      Garnet::UI::Charts::LegendBar.populate(
        legend,
        "FRAME STRIP",
        [
          Garnet::UI::Charts::LegendItem.new("On Budget", P::CanvasDraw::GREEN),
          Garnet::UI::Charts::LegendItem.new("Over Budget", P::CanvasDraw::AMBER),
          Garnet::UI::Charts::LegendItem.new("Hitch", P::CanvasDraw::RED),
          Garnet::UI::Charts::LegendItem.new("GC", P::CanvasDraw::MAGENTA),
          Garnet::UI::Charts::LegendItem.new("GPU", P::CanvasDraw::CYAN, line: true),
        ],
        sans: context.font,
        palette: Garnet::UI::Charts::Palette.dark
      )

      strip = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(height: L::Length.points(76_f32), shrink: 0_f32),
        clip: true, rounded_clip: false,
      ))
      strip << U::Semantics.new(:status, "Frame Strip", test_id: "profiler-frame-strip")
      strip << U::CursorHint.new(:hand)
      @frame_strip.attach(strip)
      wrapper << legend
      wrapper << strip
      wrapper
    end

    private def compute_frame_vram(session : Garnet::Profile::Session) : Hash(UInt32, Float64)
      result = {} of UInt32 => Float64
      session.counters.each do |counter|
        next unless session.name(counter.name) == "vram_bytes"
        result[counter.frame] = counter.value if counter.value > 0.0
      end
      result
    end

    private def compute_scope_vram(scope : Array(Garnet::Profile::FrameSample),
                                   vram_by_frame : Hash(UInt32, Float64)) : Float64
      return 0.0 if vram_by_frame.empty?
      peak = 0.0
      scope.each do |frame|
        if val = vram_by_frame[frame.index]?
          peak = val if val > peak
        end
      end
      peak
    end

    private def compute_frame_gpu_totals(session : Garnet::Profile::Session) : Hash(UInt32, Float64)
      totals = {} of UInt32 => Float64
      session.passes.each do |pass|
        next unless pass.gpu_ns >= 0
        totals[pass.frame] = (totals[pass.frame]? || 0.0) + (pass.gpu_ns / 1e6)
      end
      totals
    end

    private def build_scope_badges(
      gui : U::Builder,
      session : Garnet::Profile::Session,
      scope : Array(Garnet::Profile::FrameSample),
      timeline : Garnet::Profile::Timeline?,
      gpu_ms : Float64,
      budget_ms : Float64,
    ) : Nil
      if scope.size > 1
        avg_interval = (scope.sum(&.interval_ns) / 1e6) / scope.size.to_f64
        avg_work = (scope.sum(&.work_ns) / 1e6) / scope.size.to_f64
        total_gc_ms = scope.sum(&.gc_pause_ns) / 1e6
        summary_text = if range = @selected_range
                         "Frames #{range[0]}-#{range[1]}  avg #{avg_interval.round(2)} ms"
                       else
                         "#{scope.size} frames  avg #{avg_interval.round(2)} ms"
                       end
        P::Panels.label(gui, summary_text, size: 12_f32, color: frame_severity_color(avg_interval, budget_ms),
          test_id: "profiler-timeline-summary")
        if verdict = scope_bottleneck_verdict(avg_interval, avg_work, gpu_ms, total_gc_ms / scope.size.to_f64, budget_ms)
          P::Panels.label(gui, verdict[0], size: 11.5_f32, color: verdict[1], test_id: "profiler-bottleneck-verdict")
        end
        if total_gc_ms > 0.05
          P::Panels.label(gui, "GC #{total_gc_ms.round(2)} ms", size: 11.5_f32, color: P::Panels::RED, test_id: "profiler-gc-badge")
        end
      elsif timeline
        build_frame_badges(gui, timeline, gpu_ms, budget_ms)
      else
        P::Panels.label(gui, "Select a frame to inspect.", size: 11.5_f32, color: P::Panels::MUTED, test_id: "profiler-timeline-summary")
      end
    end

    private def build_frame_badges(gui : U::Builder, timeline : Garnet::Profile::Timeline,
                                   gpu_ms : Float64, budget_ms : Float64) : Nil
      gc_ms = timeline.lanes.select(&.lane.==(-1)).sum { |lane| lane.spans.sum(&.milliseconds) }
      title_color = frame_severity_color(timeline.interval_ms, budget_ms)
      P::Panels.label(gui, "Frame #{timeline.frame}  #{timeline.interval_ms.round(2)} ms",
        size: 12_f32, color: title_color, test_id: "profiler-timeline-summary")
      if verdict = scope_bottleneck_verdict(timeline.interval_ms, timeline.work_ms, gpu_ms, gc_ms, budget_ms)
        P::Panels.label(gui, verdict[0], size: 11.5_f32, color: verdict[1], test_id: "profiler-bottleneck-verdict")
      end
      if gc_ms > 0.05
        P::Panels.label(gui, "GC #{gc_ms.round(2)} ms", size: 11.5_f32, color: P::Panels::RED, test_id: "profiler-gc-badge")
      end
    end

    private def format_scope_resources(scope : Array(Garnet::Profile::FrameSample),
                                       sample : Garnet::Profile::FrameSample,
                                       scope_vram : Float64) : String
      if scope.size > 1
        peak_heap_mb = (scope.max_of(&.heap_bytes) / (1024.0 * 1024.0)).round(1)
        avg_alloc_kb = (scope.sum(&.allocated_bytes) / scope.size.to_f64 / 1024.0).round(0).to_i
        parts = ["Peak Heap #{peak_heap_mb} MB"]
        parts << "Peak VRAM #{(scope_vram / (1024.0 * 1024.0)).round(1)} MB" if scope_vram > 0.0
        parts << "+#{avg_alloc_kb} KB/f"
        return parts.join(" · ")
      end
      heap_mb = (sample.heap_bytes / (1024.0 * 1024.0)).round(1)
      alloc_kb = (sample.allocated_bytes / 1024.0).round(0).to_i
      parts = ["Heap #{heap_mb} MB"]
      parts << "VRAM #{(scope_vram / (1024.0 * 1024.0)).round(1)} MB" if scope_vram > 0.0
      parts << "+#{alloc_kb} KB/f"
      if sample.jobs_completed > 0 || sample.jobs_busy_ns > 0
        parts << "#{sample.jobs_completed} jobs (#{(sample.jobs_busy_ns / 1e6).round(2)} ms)"
      end
      parts.join(" · ")
    end

    private def frame_severity_color(interval_ms : Float64, budget_ms : Float64) : Garnet::Color
      if interval_ms > budget_ms * 1.5
        P::Panels::RED
      elsif interval_ms > budget_ms
        P::Panels::AMBER
      else
        P::Panels::GREEN
      end
    end

    private def scope_bottleneck_verdict(interval_ms : Float64, work_ms : Float64, gpu_ms : Float64,
                                         gc_ms : Float64, budget_ms : Float64) : Tuple(String, Garnet::Color)?
      return {"GC hitch", P::Panels::RED} if gc_ms >= interval_ms * 0.25 && gc_ms >= 2.0
      return {"GPU-bound", P::CanvasDraw::ORANGE} if gpu_ms > work_ms && gpu_ms >= budget_ms * 0.5
      return {"CPU-bound", P::Panels::AMBER} if work_ms >= budget_ms * 0.65 && work_ms >= gpu_ms
      nil
    end

    # Builds CPU execution context lanes (`World`, `Job Worker N`, `Render (CPU)`,
    # `GC Pause`, and custom plugin execution contexts).
    private def build_cpu_lanes(session : Garnet::Profile::Session?,
                                timeline : Garnet::Profile::Timeline) : Array(P::RenderedLane)
      lanes = [] of P::RenderedLane

      has_render_lane = false
      timeline.lanes.each do |lane|
        next if lane.spans.empty?
        kind = P.cpu_lane_kind(lane.lane)
        has_render_lane = true if kind == :render
        label = cpu_lane_label(lane)
        raw_spans = lane.spans.map do |span|
          P::TimelineSelection.new(kind, lane.lane.to_s, label, span.name, span.phase,
            span.start_ms, span.milliseconds, span.runs, nil, 0, span.stack)
        end
        laid_out, max_depth = P::TimelineCanvasState.layout_flame_depths(raw_spans)
        lanes << P::RenderedLane.new(lane.lane.to_s, label, kind, laid_out, nil, max_depth)
      end

      unless has_render_lane
        if render_lane = P.synthesize_render_cpu_lane(timeline)
          lanes << render_lane
        end
      end

      append_plugin_lanes(lanes, session, timeline.frame)
      lanes
    end

    # Enriches execution context lanes for the timeline flamegraph with
    # enclosing phase / pass-family parent bars and nested render sub-passes so
    # expanding any execution context opens a true multi-level flamegraph while
    # collapsing flattens it into a single-row leaf activity strip.
    private def enrich_flamegraph_lanes(
      lanes : Array(P::RenderedLane),
      timeline : Garnet::Profile::Timeline,
    ) : Array(P::RenderedLane)
      lanes.map do |lane|
        case lane.kind
        when :cpu, :worker
          enrich_phase_flamegraph_lane(lane, timeline)
        when :render
          enrich_render_flamegraph_lane(lane)
        else
          lane
        end
      end
    end

    private def enrich_phase_flamegraph_lane(
      lane : P::RenderedLane,
      timeline : Garnet::Profile::Timeline,
    ) : P::RenderedLane
      return lane if lane.spans.empty?
      combined = [] of P::TimelineSelection

      # Depth 0: Enclosing contiguous phase spans (e.g. Startup, Input, Update, Prepare Render, Render).
      top_spans = lane.spans.select(&.depth.==(0)).sort_by!(&.start_ms)
      idx = 0
      while idx < top_spans.size
        first = top_spans[idx]
        phase = first.phase
        start_ms = first.start_ms
        end_ms = first.start_ms + first.milliseconds
        count = 1
        j = idx + 1
        while j < top_spans.size && top_spans[j].phase == phase
          sp = top_spans[j]
          finish = sp.start_ms + sp.milliseconds
          end_ms = finish if finish > end_ms
          count += 1
          j += 1
        end
        dur = (end_ms - start_ms).clamp(0.0, 1_000_000.0)
        if dur > 0.0005
          phase_label = format_phase_title(phase)
          combined << P::TimelineSelection.new(
            lane.kind, lane.id, lane.label, phase_label, phase,
            start_ms, dur, count, nil, 0, [] of String, group: true
          )
        end
        idx = j
      end

      # Depth 1+: All recorded spans (systems + nested Profile.measure spans).
      lane.spans.each do |span|
        combined << span
        # On `World`, nest CPU render pass submissions beneath `render.frame` so
        # expanding `World` reveals `Render -> render.frame -> render.shadow / reflection / scene`.
        if lane.kind == :cpu && span.name == "render.frame" && span.milliseconds > 0.01
          cpu_passes = timeline.passes.select { |pass| pass.cpu_ms > 0.0 }
          unless cpu_passes.empty?
            total_sub = cpu_passes.sum(&.cpu_ms)
            scale = total_sub > span.milliseconds ? (span.milliseconds / total_sub) : 1.0
            cursor = span.start_ms
            cpu_passes.each_with_index do |pass, p_idx|
              dur = pass.cpu_ms * scale
              combined << P::TimelineSelection.new(
                :render, lane.id, lane.label, "render.#{pass.name}", "render",
                cursor, dur, 1, p_idx, 0, [] of String, group: false
              )
              cursor += dur
            end
          end
        end
      end

      laid_out, max_depth = P::TimelineCanvasState.layout_flame_depths(combined)
      P::RenderedLane.new(lane.id, lane.label, lane.kind, laid_out, lane.unavailable_note, max_depth)
    end

    private def enrich_render_flamegraph_lane(lane : P::RenderedLane) : P::RenderedLane
      return lane if lane.spans.size <= 1
      combined = [] of P::TimelineSelection
      ordered = lane.spans.sort_by(&.start_ms)
      idx = 0
      while idx < ordered.size
        first = ordered[idx]
        group_name = first.name.lchop("render.").split('.').first
        start_ms = first.start_ms
        end_ms = first.start_ms + first.milliseconds
        count = 1
        j = idx + 1
        while j < ordered.size && ordered[j].name.lchop("render.").split('.').first == group_name
          sp = ordered[j]
          finish = sp.start_ms + sp.milliseconds
          end_ms = finish if finish > end_ms
          count += 1
          j += 1
        end
        label = count > 1 ? "#{group_name} (#{count}×)" : group_name
        combined << P::TimelineSelection.new(
          lane.kind, lane.id, lane.label, label, "render",
          start_ms, (end_ms - start_ms).clamp(0.0, 1_000_000.0), count, first.pass_index, 0, [] of String, group: true
        )
        idx = j
      end
      ordered.each { |span| combined << span }
      laid_out, max_depth = P::TimelineCanvasState.layout_flame_depths(combined)
      P::RenderedLane.new(lane.id, lane.label, lane.kind, laid_out, lane.unavailable_note, max_depth)
    end

    private def format_phase_title(phase : String) : String
      case phase.downcase
      when "startup"        then "Startup"
      when "input"          then "Input"
      when "fixed_update"   then "Fixed Update"
      when "update"         then "Update"
      when "post_update"    then "Post-Update"
      when "prepare_render" then "Prepare Render"
      when "render"         then "Render"
      when "user"           then "User"
      else                       phase.gsub('_', ' ').capitalize
      end
    end

    private def cpu_lane_label(lane : Garnet::Profile::TimelineLane) : String
      return "GC Pause" if lane.lane == -1
      return "World" if lane.lane == 0
      return "Render (CPU)" if lane.lane == P::RENDER_LANE
      return "Editor (Host/UI)" if lane.lane == P::EDITOR_LANE
      return "Job Worker #{lane.lane - 1}" if lane.name.starts_with?("Worker")
      lane.name
    end

    private def append_plugin_lanes(lanes : Array(P::RenderedLane), session : Garnet::Profile::Session?,
                                    frame : UInt32) : Nil
      context.plugins.plugins(ProfilerLane).each do |plugin|
        custom = plugin.spans(session, frame)
        next if custom.empty?
        spans = custom.map do |span|
          P::TimelineSelection.new(:custom, plugin.lane_id, plugin.label, span.name, span.category,
            span.start_ms, span.milliseconds)
        end
        lanes << P::RenderedLane.new(plugin.lane_id, plugin.label, :custom, spans)
      end
    end

    private def build_gpu_passes(timeline : Garnet::Profile::Timeline,
                                 pass_dumps : Array(Garnet::Graphics::RenderPassDump)) : Array(P::GpuPassItem)
      dump_by_name = {} of String => Garnet::Graphics::RenderPassDump
      pass_dumps.each { |dump| dump_by_name[dump.name] ||= dump }

      timeline.passes.map_with_index do |pass, idx|
        dump = (idx < pass_dumps.size && pass_dumps[idx].name == pass.name) ? pass_dumps[idx] : dump_by_name[pass.name]?
        instances = pass.instances > 0 ? pass.instances : (dump.try(&.instances) || 0)
        P::GpuPassItem.new(idx, pass.name, pass.cpu_ms, pass.gpu_ms, pass.draws, instances, pass.triangles, dump, pass.gpu_start_ms)
      end
    end

    private def cpu_lanes_end_ms(lanes : Array(P::RenderedLane)) : Float64
      max_end = 0.0
      lanes.each do |lane|
        next if lane.kind == :gpu || lane.kind == :frames
        lane.spans.each do |span|
          finish = span.start_ms + span.milliseconds
          max_end = finish if finish > max_end
        end
      end
      max_end
    end
  end
end

require "./profiler_references"
