require "./modes"
require "./workspace"
require "./profile_sessions"
require "./profiler_panels"

class Garnet::Editor::Workspace
  # The renderer's `Graphics::FrameProfiler`, when the host provides one.
  getter frame_profiler : G::FrameProfiler?

  def frame_profiler=(profiler : G::FrameProfiler?) : G::FrameProfiler?
    @frame_profiler.try(&.enabled = false) unless @frame_profiler.same?(profiler)
    @frame_profiler = profiler
    profiler
  end

  # Structured JSON frame pass dump combining `FrameProfiler#latest`,
  # `GPUTimings#latest`, Preview ECS system timings, and editor traces.
  def frame_dump_json : JSON::Any
    @frame_profiler.try(&.enabled = true)
    @gpu_timings.try(&.enabled = true)
    render_dump = @frame_profiler.try(&.latest).try(&.to_json_any)
    gpu = if timings = @gpu_timings
            JSON::Any.new({
              "available"              => JSON::Any.new(true),
              "frames"                 => JSON::Any.new(timings.frames.to_i64),
              "total_gpu_milliseconds" => JSON::Any.new(timings.total_milliseconds.round(4)),
              "passes"                 => JSON::Any.new(timings.latest.map do |pass|
                JSON::Any.new({"name" => JSON::Any.new(pass.name), "milliseconds" => JSON::Any.new(pass.milliseconds.round(4))})
              end),
            })
          else
            JSON::Any.new({"available" => JSON::Any.new(false)})
          end
    preview = preview_state
    systems = preview["systems"]? || JSON::Any.new([] of JSON::Any)
    traces = diagnostics.samples.group_by(&.name).map do |name, samples|
      times = samples.map(&.duration.total_milliseconds).sort!
      p95 = times[(times.size * 0.95).ceil.to_i - 1]
      JSON::Any.new({
        "name"    => JSON::Any.new(name.to_s),
        "samples" => JSON::Any.new(times.size.to_i64),
        "p95_ms"  => JSON::Any.new(p95.round(3)),
      })
    end
    JSON::Any.new({
      "version"         => JSON::Any.new(1_i64),
      "render"          => render_dump || JSON::Any.new(nil),
      "gpu_timings"     => gpu,
      "preview_running" => preview["running"]? || JSON::Any.new(false),
      "preview_systems" => systems,
      "editor_traces"   => JSON::Any.new(traces),
    })
  end
end

module Garnet::Editor
  # Production-grade Profiler & Frame Debugger workspace mode:
  # - 600-frame interactive frame strip colored against `.budget.json` targets
  # - Microsecond-zoomable multi-lane timeline (World thread, Jobs workers,
  #   Render thread, GPU passes with explicit "not available" state, GC pauses,
  #   custom `ProfilerLane` plugins, and markers)
  # - Right Details Inspector (span range stats, pass metrics & target preview,
  #   frame annotations editor, `DocumentTarget`-bound budget controls)
  # - Bottom tabbed drawer (Systems, Memory & GC, Counters, Compare, Budgets,
  #   and custom `ProfilerView` plugins)
  # - Frame Debugger sub-view stepping draws `1..N` with state inspection.
  @[Mode(id: "profiler", title: "Profiler", order: 25)]
  class ProfilerMode < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias G = Garnet::Graphics
    private alias P = Garnet::Editor::Profiler

    getter selected_pass : Int32? = nil
    getter last_export_path : String? = nil
    getter last_perfetto_path : String? = nil
    getter last_saved_session_path : String? = nil
    getter? choosing = false
    getter timeline_frame : UInt32? = nil
    getter selected_range : Tuple(UInt32, UInt32)? = nil
    getter? pulling = false
    getter active_tab : String = "systems"
    getter view_mode : Symbol = :timeline
    getter system_sort : String = "p95"
    getter? system_sort_asc = false
    getter system_filter : String = ""
    getter selected_timeline_item : P::TimelineSelection? = nil
    getter selected_system_name : String? = nil
    getter annotation_draft : String = ""
    getter frame_debugger_draw : Int32 = 1
    getter last_comparison : P::ProfileComparison::Result? = nil

    getter frame_strip = P::FrameStripState.new
    getter timeline_canvas = P::TimelineCanvasState.new
    getter memory_chart = P::MemoryChartState.new
    getter frame_debugger_canvas = P::FrameDebuggerCanvasState.new

    @root : Entity?
    @toolbar_panel : Entity?
    @strip_panel : Entity?
    @body_panel : Entity?
    @center_panel : Entity?
    @inspector_panel : Entity?
    @drawer_tabs_panel : Entity?
    @drawer_body_panel : Entity?
    @drawer_container : Entity?
    @filter_field : Entity?
    @annotation_field : Entity?
    @draw_slider : Entity?
    @last_filter_text : String = ""
    @last_slider_draw : Int32 = 1
    @seen : UInt64?
    @ui_revision = 0_u64

    def setup : Nil
      register_recording_commands
      register_session_commands
      register_analysis_commands
      wire_canvas_callbacks
    end

    def choose_session : Nil
      @choosing = true
      @view_mode = :timeline
      bump_ui
    end

    def select_frame(frame : Int?) : Nil
      @timeline_frame = frame.try(&.to_u32)
      @selected_range = nil
      @frame_strip.selected_frame = @timeline_frame
      @frame_strip.selected_range = nil
      @timeline_canvas.zoom_fit
      bump_ui
    end

    def select_range(range : Tuple(UInt32, UInt32)?) : Nil
      @selected_range = range
      @timeline_frame = range.try(&.[1])
      @frame_strip.selected_range = range
      @frame_strip.selected_frame = @timeline_frame
      bump_ui
    end

    def select_tab(tab : String) : Nil
      return if @active_tab == tab
      @active_tab = tab
      bump_ui
    end

    def view_mode=(mode : Symbol) : Symbol
      return mode if @view_mode == mode
      @view_mode = mode
      context.workspace.capture_frame if mode == :frame_debugger && context.workspace.last_frame_capture.nil?
      bump_ui
      mode
    end

    def toggle_frame_debugger : Nil
      self.view_mode = @view_mode == :frame_debugger ? :timeline : :frame_debugger
    end

    def platform=(platform : String) : String
      return platform unless SceneData::BudgetDocument::PLATFORMS.includes?(platform)
      context.workspace.budget_platform = platform
      bump_ui
      platform
    end

    def toggle_system_sort(column : String) : Nil
      if @system_sort == column
        @system_sort_asc = !@system_sort_asc
      else
        @system_sort = column
        @system_sort_asc = column == "name"
      end
      bump_ui
    end

    def system_filter=(text : String) : String
      return text if @system_filter == text
      @system_filter = text
      bump_ui
      text
    end

    def select_system(name : String, phase : String = "update") : Nil
      @selected_system_name = name
      @selected_timeline_item = P::TimelineSelection.new(:span, "0", "World thread", name, phase, 0.0, 0.0)
      bump_ui
    end

    def select_pass(index : Int32?) : Nil
      @selected_pass = index
      bump_ui
    end

    def step_to_draw(draw_index : Int32) : Nil
      cap = context.workspace.last_frame_capture || return
      @frame_debugger_draw = draw_index.clamp(1, {cap.draws.size, 1}.max)
      @frame_debugger_canvas.current_draw = @frame_debugger_draw
      bump_ui
    end

    def capture_frame : P::FrameCapture
      cap = context.workspace.capture_frame
      @frame_debugger_draw = 1
      @frame_debugger_canvas.capture = cap
      @frame_debugger_canvas.current_draw = 1
      bump_ui
      cap
    end

    def load_baseline_session(path : String) : Bool
      context.workspace.open_baseline_session(path)
      apply_budget_ops([JSON::Any.new({"op" => JSON::Any.new("set_baseline"), "session" => JSON::Any.new(path)})], "Set baseline session")
      run_comparison
      true
    rescue error : Garnet::Profile::FormatError | IO::Error
      context.log("Cannot load baseline session #{path}: #{error.message}")
      false
    end

    def run_comparison : P::ProfileComparison::Result?
      workspace = context.workspace
      base = workspace.baseline_profile_session || return
      curr = workspace.active_profile_session || return
      base_label = workspace.baseline_profile_path.try { |path| File.basename(path) } || "baseline"
      curr_label = workspace.profile_session_path.try { |path| File.basename(path) } || "live"
      @last_comparison = P::ProfileComparison.compare(
        base.summary,
        curr.summary,
        baseline_label: base_label,
        current_label: curr_label,
        budget: workspace.active_budget,
        platform: workspace.budget_platform,
      )
      bump_ui
      @last_comparison
    end

    def compare_session_halves : P::ProfileComparison::Result?
      session = context.workspace.active_profile_session || return
      frames = session.frames
      return if frames.size < 2
      mid = frames.size // 2
      first_range = {frames.first.index, frames[mid - 1].index}
      second_range = {frames[mid].index, frames.last.index}
      @last_comparison = P::ProfileComparison.compare_ranges(
        session,
        first_range,
        second_range,
        budget: context.workspace.active_budget,
        platform: context.workspace.budget_platform,
      )
      bump_ui
      @last_comparison
    end

    def set_platform_budget(platform : String, metric : String, value : Float64) : Nil
      op = JSON::Any.new({
        "op"       => JSON::Any.new("set_budget"),
        "platform" => JSON::Any.new(platform),
        "metric"   => JSON::Any.new(metric),
        "value"    => JSON::Any.new(value.round(3)),
      })
      apply_budget_ops([op], "Set #{platform} #{metric} budget")
    end

    def set_system_budget(platform : String, system : String, ms : Float64) : Nil
      op = JSON::Any.new({
        "op"       => JSON::Any.new("set_system_budget"),
        "platform" => JSON::Any.new(platform),
        "system"   => JSON::Any.new(system),
        "ms"       => JSON::Any.new(ms.round(3)),
      })
      apply_budget_ops([op], "Set #{system} budget")
    end

    def remove_system_budget(platform : String, system : String) : Nil
      op = JSON::Any.new({
        "op"       => JSON::Any.new("remove_system_budget"),
        "platform" => JSON::Any.new(platform),
        "system"   => JSON::Any.new(system),
      })
      apply_budget_ops([op], "Remove #{system} budget")
    end

    def save_frame_annotation(text : String? = nil) : Nil
      session = context.workspace.active_profile_session
      frame = active_frame_index(session) || 0_u32
      content = (text || read_annotation_input).strip
      return if content.empty?
      @annotation_draft = content
      op = JSON::Any.new({
        "op"      => JSON::Any.new("annotate"),
        "session" => JSON::Any.new(annotation_session_key),
        "frame"   => JSON::Any.new(frame.to_i64),
        "text"    => JSON::Any.new(content),
      })
      apply_budget_ops([op], "Annotate frame #{frame}")
    end

    def delete_frame_annotation : Nil
      session = context.workspace.active_profile_session
      frame = active_frame_index(session) || return
      op = JSON::Any.new({
        "op"      => JSON::Any.new("remove_annotation"),
        "session" => JSON::Any.new(annotation_session_key),
        "frame"   => JSON::Any.new(frame.to_i64),
      })
      @annotation_draft = ""
      apply_budget_ops([op], "Remove annotation on frame #{frame}")
    end

    def annotation_session_key : String
      if path = context.workspace.profile_session_path
        root = context.session.try(&.project.root) || Dir.current
        begin
          ::Path[path].relative_to(root).to_s
        rescue ArgumentError
          File.basename(path)
        end
      else
        "preview.live"
      end
    end

    def active_frame_index(session : Garnet::Profile::Session?) : UInt32?
      return @timeline_frame if @timeline_frame
      return unless session
      Workspace.slowest_profile_frame(session)
    end

    def frames_in_range(session : Garnet::Profile::Session) : Array(Garnet::Profile::FrameSample)
      if range = @selected_range
        session.frames.select { |frame| frame.index >= range[0] && frame.index <= range[1] }
      else
        session.frames
      end
    end

    def attach_filter_field(field : Entity) : Nil
      @filter_field = field
      @last_filter_text = @system_filter
    end

    def attach_annotation_field(field : Entity) : Nil
      @annotation_field = field
    end

    def attach_draw_slider(slider : Entity) : Nil
      @draw_slider = slider
      @last_slider_draw = @frame_debugger_draw
    end

    def pull_from_device(platform : String? = nil, device : String? = nil) : Nil
      return if @pulling
      @pulling = true
      bump_ui
      context.workspace.pull_profile_sessions(platform, device) do |result|
        @pulling = false
        if result.is_a?(JSON::Any) && result["opened"]?.try(&.as_s?)
          @choosing = false
          @timeline_frame = nil
          @selected_range = nil
        end
        bump_ui
      end
    end

    def open_session(path : String) : Bool
      context.workspace.open_profile_session(path)
      @timeline_frame = nil
      @selected_range = nil
      @choosing = false
      @view_mode = :timeline
      @timeline_canvas.zoom_fit
      bump_ui
      true
    rescue error : Garnet::Profile::FormatError | IO::Error
      context.log("Cannot open profile session #{path}: #{error.message}")
      false
    end

    def open_latest_session : Bool
      if latest = context.workspace.profile_session_files.first?
        open_session(latest)
      else
        context.log("No profile sessions found. Record one with `garnet run --profiling`.")
        false
      end
    end

    def close_session : Nil
      @choosing = false
      @timeline_frame = nil
      @selected_range = nil
      @selected_timeline_item = nil
      context.workspace.close_profile_session
      bump_ui
    end

    def save_live_session(path : String? = nil) : String
      written = context.workspace.save_live_profile_session(path)
      @last_saved_session_path = written
      bump_ui
      written
    end

    def export_dump(path : String? = nil) : String
      target = path || File.join(context.session.try(&.project.root) || Dir.current, ".garnet", "frame-dump.json")
      Dir.mkdir_p(File.dirname(target))
      Editor.write_atomic(target) { |file| file << context.workspace.frame_dump_json.to_pretty_json << '\n' }
      @last_export_path = target
      context.log("Exported frame dump to #{target}")
      target
    end

    def export_perfetto(path : String? = nil) : String
      written = context.workspace.export_perfetto(path)
      @last_perfetto_path = written
      bump_ui
      written
    end

    def history(undo : Bool) : Bool
      budget = context.workspace.active_budget
      changed = undo ? budget.undo : budget.redo
      bump_ui if changed
      true
    end

    def history_state : {Bool, Bool}?
      budget = context.workspace.active_budget
      {budget.can_undo?, budget.can_redo?}
    end

    def history_document : String?
      context.workspace.budget_document_reference
    end

    def save : Bool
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
      context.workspace.frame_profiler.try(&.enabled = true)
      context.workspace.gpu_timings.try(&.enabled = true)
      invalidate
      refresh
    end

    def deactivated : Nil
      context.workspace.frame_profiler.try(&.enabled = false)
    end

    def refresh : Nil
      view
      sync_interactive_controls
      workspace = context.workspace
      workspace.live_profiler.sample_workspace(workspace) if workspace.profile_session.nil?

      dump = workspace.frame_profiler.try(&.latest)
      timings = workspace.gpu_timings
      systems = workspace.preview_state["systems"]?.try(&.as_a?) || [] of JSON::Any
      sig = compute_refresh_signature(workspace, dump, timings, systems)
      return if sig == @seen
      @seen = sig

      session = workspace.active_profile_session
      summary = session ? summarize_selection(session) : nil
      rebuild_toolbar(workspace, session, summary, dump, timings)
      rebuild_workspace_body(workspace, session, summary, dump, systems)
    end

    private def invalidate : Nil
      @seen = nil
    end

    private def bump_ui : Nil
      @ui_revision &+= 1
      @seen = nil
    end

    private def apply_budget_ops(ops : Array(JSON::Any), label : String) : Nil
      workspace = context.workspace
      if (proj_session = workspace.session) && (ref = workspace.budget_document_reference)
        proj_session.transact(label, [TransactionPart.new(ref, ops)])
      else
        workspace.active_budget.apply_json(ops)
      end
      bump_ui
    rescue error : SceneData::Error
      context.report(error)
    end

    private def sync_interactive_controls : Nil
      if field = @filter_field
        unless field.dead?
          text = field[U::Editable].field.buffer.text
          if text != @last_filter_text
            @last_filter_text = text
            @system_filter = text
            bump_ui
          end
        end
      end
      if slider = @draw_slider
        unless slider.dead?
          val = slider[U::Amount].value.round.to_i
          if val != @last_slider_draw && val >= 1
            @last_slider_draw = val
            step_to_draw(val)
          end
        end
      end
    end

    private def read_annotation_input : String
      if (field = @annotation_field) && !field.dead?
        field[U::Editable].field.buffer.text
      else
        @annotation_draft
      end
    end

    private def register_recording_commands : Nil
      context.commands.register("profiler.refresh", "Refresh Frame Profile", category: "Profiler", mode: "profiler") do
        invalidate
        refresh
      end
      context.commands.register("profiler.record", "Record Preview Profile", category: "Profiler", mode: "profiler") do
        context.workspace.live_profiler.record
        bump_ui
      end
      context.commands.register("profiler.pause", "Pause Preview Profile", category: "Profiler", mode: "profiler") do
        context.workspace.live_profiler.pause
        bump_ui
      end
      context.commands.register("profiler.clear", "Clear Live Profile Buffer", category: "Profiler", mode: "profiler") do
        context.workspace.live_profiler.clear
        @timeline_frame = nil
        @selected_range = nil
        bump_ui
      end
      context.commands.register("profiler.save_session", "Save Live Profile to .gprof", category: "Profiler", mode: "profiler") do
        save_live_session
      end
    end

    private def register_session_commands : Nil
      context.commands.register("profiler.open_session", "Open Profile Session…", category: "Profiler") do
        context.switch_mode("profiler")
        choose_session
      end
      context.commands.register("profiler.open_latest_session", "Open Latest Profile Session", category: "Profiler") do
        context.switch_mode("profiler")
        open_latest_session
      end
      context.commands.register("profiler.pull_from_device", "Pull Profile Sessions from Device", category: "Profiler",
        enabled: -> { !@pulling }) do
        context.switch_mode("profiler")
        pull_from_device
      end
      context.commands.register("profiler.close_session", "Close Profile Session", category: "Profiler", mode: "profiler",
        enabled: -> { !context.workspace.profile_session.nil? }) do
        close_session
      end
    end

    private def register_analysis_commands : Nil
      context.commands.register("profiler.capture_frame", "Capture Frame for Debugger", category: "Profiler", mode: "profiler") do
        capture_frame
        self.view_mode = :frame_debugger
      end
      context.commands.register("profiler.compare", "Compare Profile Sessions", category: "Profiler", mode: "profiler") do
        select_tab("compare")
        run_comparison || compare_session_halves
      end
      context.commands.register("profiler.export", "Export Frame Dump JSON", category: "Profiler", mode: "profiler") do
        export_dump
      end
      context.commands.register("profiler.export_perfetto", "Export Perfetto Trace JSON", category: "Profiler", mode: "profiler") do
        export_perfetto
      end
      context.commands.register("profiler.toggle_frame_debugger", "Toggle Frame Debugger", category: "Profiler", mode: "profiler") do
        toggle_frame_debugger
      end
    end

    private def wire_canvas_callbacks : Nil
      @frame_strip.on_select_frame = ->(frame : UInt32) { select_frame(frame) }
      @frame_strip.on_select_range = ->(range : Tuple(UInt32, UInt32)) { select_range(range) }
      @timeline_canvas.on_select = ->(selection : P::TimelineSelection) do
        @selected_timeline_item = selection
        if selection.kind == :gpu_pass
          @selected_pass = selection.pass_index
        else
          @selected_system_name = selection.name
        end
        bump_ui
      end
      @timeline_canvas.on_view_changed = -> { bump_ui }
    end

    private def compute_refresh_signature(workspace : Workspace, dump : G::FrameDump?,
                                          timings : G::GPUTimings?, systems : Array(JSON::Any)) : UInt64
      {
        workspace.profile_session_revision,
        workspace.live_profiler.revision,
        workspace.active_budget.revision,
        workspace.budget_platform,
        dump.try(&.frame),
        timings.try(&.frames),
        systems.size,
        workspace.diagnostics.samples.size,
        @timeline_frame,
        @selected_range,
        @selected_pass,
        @choosing,
        @pulling,
        @active_tab,
        @view_mode,
        @ui_revision,
      }.hash
    end

    private def summarize_selection(session : Garnet::Profile::Session) : Garnet::Profile::Summary
      if range = @selected_range
        session.summary(range[0], range[1])
      else
        session.summary
      end
    end

    private def build_root : Entity
      toolbar = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, padding: 6_f32, gap: 4_f32, shrink: 0_f32)))
      toolbar << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))

      strip = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, padding: 4_f32, gap: 4_f32, shrink: 0_f32)))
      strip << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))

      body = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
        basis: L::Length.points(0_f32))))
      center = make_scroll
      inspector = make_scroll
      right = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(320_f32), min_height: 0_f32, shrink: 0_f32)))
      right << U::BoxStyle.new(fill: :surface, left: U::Border.new(1_f32, :border))
      right << inspector
      body << center
      body << right

      drawer_tabs = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, padding: 3_f32, gap: 5_f32, shrink: 0_f32, wrap: true)))
      drawer_tabs << U::BoxStyle.new(fill: :surface, top: U::Border.new(1_f32, :border), bottom: U::Border.new(1_f32, :border))
      drawer_body = make_scroll
      drawer = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, height: L::Length.points(170_f32), shrink: 0_f32)))
      drawer << drawer_tabs
      drawer << drawer_body

      @toolbar_panel = toolbar
      @strip_panel = strip
      @body_panel = body
      @center_panel = center
      @inspector_panel = inspector
      @drawer_tabs_panel = drawer_tabs
      @drawer_body_panel = drawer_body
      @drawer_container = drawer

      root = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
        basis: L::Length.points(0_f32))))
      root << toolbar
      root << strip
      root << body
      root << drawer
      root
    end

    private def rebuild_toolbar(workspace : Workspace, session : Garnet::Profile::Session?,
                                summary : Garnet::Profile::Summary?, dump : G::FrameDump?,
                                timings : G::GPUTimings?) : Nil
      panel = @toolbar_panel || return
      clear_children(panel)
      UI.build(panel, context.font, text_size: 12_f32, text_color: P::Panels::FG) do |gui|
        build_action_row(gui, workspace)
        build_summary_row(gui, workspace, session, summary, dump, timings)
      end
    end

    private def build_action_row(gui : U::Builder, workspace : Workspace) : Nil
      rec = workspace.live_profiler
      gui.row(gap: 6_f32, wrap: true, shrink: 0_f32, align: :center) do
        rec_label = rec.recording? ? "Pause" : "Record"
        P::Panels.button(gui, rec_label, marked: rec.recording?, test_id: "profiler-record-toggle") do
          rec.toggle_recording
          bump_ui
        end
        P::Panels.button(gui, "Clear", test_id: "profiler-clear") do
          rec.clear
          @timeline_frame = nil
          @selected_range = nil
          bump_ui
        end
        P::Panels.button(gui, "Save .gprof", test_id: "profiler-save-session") { save_live_session }
        P::Panels.button(gui, "Open Session…", test_id: "profiler-open-session") { choose_session }
        pull_text = @pulling ? "Pulling from Device…" : "Pull from Device"
        P::Panels.button(gui, pull_text, marked: @pulling, test_id: "profiler-pull-device") { pull_from_device }
        P::Panels.button(gui, "Capture Frame", test_id: "profiler-capture-frame") do
          capture_frame
          self.view_mode = :frame_debugger
        end
        P::Panels.button(gui, "Export Perfetto", test_id: "profiler-export-perfetto") { export_perfetto }
        P::Panels.button(gui, "Export JSON", test_id: "profiler-export") { export_dump }
        if workspace.profile_session
          P::Panels.button(gui, "Close Session", test_id: "profiler-close-session") { close_session }
        end
        build_capture_source_buttons(gui)
        build_platform_and_view_selectors(gui, workspace)
      end
    end

    private def build_capture_source_buttons(gui : U::Builder) : Nil
      context.plugins.plugins(CaptureSource).each do |source|
        next unless source.available?(context)
        P::Panels.button(gui, source.label, test_id: "profiler-source:#{source.source_id}") do
          if path = source.capture(context)
            open_session(path)
          end
        end
      end
    end

    private def build_platform_and_view_selectors(gui : U::Builder, workspace : Workspace) : Nil
      P::Panels.label(gui, "Platform:", color: P::Panels::MUTED)
      ["desktop", "ios", "android", "web"].each do |platform|
        P::Panels.button(gui, platform, marked: workspace.budget_platform == platform,
          test_id: "profiler-platform:#{platform}") { self.platform = platform }
      end
      P::Panels.button(gui, "Timeline", marked: @view_mode == :timeline,
        test_id: "profiler-view:timeline") { self.view_mode = :timeline }
      P::Panels.button(gui, "Frame Debugger", marked: @view_mode == :frame_debugger,
        test_id: "profiler-view:frame_debugger") { self.view_mode = :frame_debugger }
    end

    private def build_summary_row(gui : U::Builder, workspace : Workspace, session : Garnet::Profile::Session?,
                                  summary : Garnet::Profile::Summary?, dump : G::FrameDump?,
                                  timings : G::GPUTimings?) : Nil
      if @choosing
        gui.row(gap: 8_f32, wrap: true, shrink: 0_f32) do
          P::Panels.label(gui, "Open a profiling session recorded by a player build", size: 13_f32, test_id: "profiler-summary")
          P::Panels.button(gui, "Cancel", test_id: "profiler-cancel-open") do
            @choosing = false
            bump_ui
          end
        end
        return
      end

      if workspace.profile_session && summary
        build_session_summary_labels(gui, summary, workspace.profile_session_path)
      else
        build_live_summary_labels(gui, dump, timings, workspace.live_profiler)
      end
    end

    private def build_session_summary_labels(gui : U::Builder, summary : Garnet::Profile::Summary, path : String?) : Nil
      frame = summary.frame_milliseconds
      name = path ? File.basename(path) : "session"
      backend = summary.meta["backend"]?.try(&.as_s?).try { |value| " · #{value}" } || ""
      gui.row(gap: 10_f32, wrap: true, shrink: 0_f32) do
        P::Panels.label(gui, "Session: #{name}#{backend} · #{summary.frames} frames · #{summary.seconds.round(1)} s · #{summary.fps.round(1)} fps",
          size: 13_f32, test_id: "profiler-summary")
        P::Panels.label(gui,
          "Frame ms p50 #{frame.p50.round(2)} · p95 #{frame.p95.round(2)} · p99 #{frame.p99.round(2)} · max #{frame.max.round(2)} · work p95 #{summary.work_milliseconds.p95.round(2)}",
          size: 11_f32, color: P::Panels::MUTED, test_id: "profiler-session-frames")
        gpu = summary.gpu_milliseconds.try { |stats| " · GPU p95 #{stats.p95.round(2)} ms" } || " · GPU timing: not available"
        P::Panels.label(gui, "Draws avg #{summary.draws.mean.round(1)} (max #{summary.draws.max.to_i}) · Triangles avg #{summary.triangles.mean.round.to_i64}#{gpu}",
          size: 11_f32, color: P::Panels::MUTED, test_id: "profiler-totals")
        P::Panels.label(gui,
          "GC: #{summary.gc_collections} collections · pause p95 #{summary.gc_pause_milliseconds.p95.round(2)} ms · " \
          "max #{summary.gc_pause_milliseconds.max.round(2)} ms · heap #{summary.heap_megabytes.max.round(1)} MB max · " \
          "#{summary.allocated_kilobytes_per_frame.mean.round(1)} KB/frame",
          size: 11_f32, color: P::Panels::MUTED, test_id: "profiler-session-gc")
      end
    end

    private def build_live_summary_labels(gui : U::Builder, dump : G::FrameDump?, timings : G::GPUTimings?,
                                          recorder : P::LiveProfileRecorder) : Nil
      gui.row(gap: 10_f32, wrap: true, shrink: 0_f32) do
        if dump
          gpu_text = dump.total_gpu_milliseconds.try { |value| " · GPU #{value.round(2)} ms" } || " · GPU timing: not available"
          P::Panels.label(gui, "Backend: #{dump.backend} · Frame ##{dump.frame} · CPU #{dump.total_cpu_milliseconds.round(2)} ms#{gpu_text}",
            size: 13_f32, test_id: "profiler-summary")
          P::Panels.label(gui,
            "Passes: #{dump.passes.size} · Draws: #{dump.total_draws} · Instances: #{dump.total_instances} · Triangles: #{dump.total_triangles} · Ring: #{recorder.size}/#{recorder.capacity}",
            size: 11_f32, color: P::Panels::MUTED, test_id: "profiler-totals")
        elsif timings && !timings.latest.empty?
          P::Panels.label(gui, "GPU passes: #{timings.latest.size} · #{timings.total_milliseconds.round(2)} ms total",
            size: 13_f32, test_id: "profiler-summary")
        else
          P::Panels.label(gui, "Waiting for profiled frame (Ring: #{recorder.size}/#{recorder.capacity} frames)",
            size: 13_f32, color: P::Panels::MUTED, test_id: "profiler-summary")
        end
      end
    end

    private def rebuild_workspace_body(workspace : Workspace, session : Garnet::Profile::Session?,
                                       summary : Garnet::Profile::Summary?, dump : G::FrameDump?,
                                       live_systems : Array(JSON::Any)) : Nil
      if @view_mode == :frame_debugger
        toggle_chrome_for_frame_debugger(true)
        if body = @body_panel
          clear_children(body)
          P::Panels.build_frame_debugger(body, self, workspace.last_frame_capture)
        end
        return
      end

      toggle_chrome_for_frame_debugger(false)
      ensure_timeline_body_split
      rebuild_frame_strip(workspace, session)
      rebuild_center(workspace, session, summary, dump)
      if inspector = @inspector_panel
        clear_children(inspector)
        P::Panels.build_inspector(inspector, self, session, summary, dump)
      end
      rebuild_drawer(session, summary, live_systems)
    end

    private def toggle_chrome_for_frame_debugger(debugger_active : Bool) : Nil
      @strip_panel.try { |panel| panel << U::Shown.new(!debugger_active) }
      @drawer_container.try { |panel| panel << U::Shown.new(!debugger_active) }
    end

    private def ensure_timeline_body_split : Nil
      body = @body_panel || return
      center = @center_panel
      inspector = @inspector_panel
      return if center && inspector && !center.dead? && !inspector.dead? && body.children.any?(&.same?(center))
      clear_children(body)
      new_center = make_scroll
      new_inspector = make_scroll
      right = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(320_f32), min_height: 0_f32, shrink: 0_f32)))
      right << U::BoxStyle.new(fill: :surface, left: U::Border.new(1_f32, :border))
      right << new_inspector
      body << new_center
      body << right
      @center_panel = new_center
      @inspector_panel = new_inspector
    end

    private def rebuild_frame_strip(workspace : Workspace, session : Garnet::Profile::Session?) : Nil
      panel = @strip_panel || return
      clear_children(panel)
      frames = session ? session.frames : [] of Garnet::Profile::FrameSample
      budget = workspace.active_budget
      budget_ms = budget.platform_target(workspace.budget_platform, "frame_ms") || 16.6
      annotated = budget.annotations_for(annotation_session_key).map(&.frame.to_u32).to_set

      @frame_strip.frames = frames
      @frame_strip.budget_ms = budget_ms
      @frame_strip.selected_frame = @timeline_frame
      @frame_strip.selected_range = @selected_range
      @frame_strip.annotated_frames = annotated

      UI.build(panel, context.font, text_size: 11_f32, text_color: P::Panels::FG) do |gui|
        gui.row(gap: 8_f32, shrink: 0_f32, align: :center) do
          range_text = if range = @selected_range
                         "Selected range: frames #{range[0]}..#{range[1]}"
                       elsif chosen = @timeline_frame
                         "Selected frame: ##{chosen}"
                       else
                         "Frame Strip (#{frames.size} frames · budget #{budget_ms.round(1)} ms)"
                       end
          P::Panels.label(gui, range_text, color: P::Panels::MUTED, test_id: "profiler-strip-label")
          if @selected_range
            P::Panels.button(gui, "Clear Range", test_id: "profiler-clear-range") { select_range(nil) }
          end
        end
        canvas = gui.panel(height: 40_f32, shrink: 0_f32)
        canvas << U::Semantics.new(:image, "Frame timing strip", test_id: "profiler-frame-strip")
        @frame_strip.attach(canvas)
      end
    end

    private def rebuild_center(workspace : Workspace, session : Garnet::Profile::Session?,
                               summary : Garnet::Profile::Summary?, dump : G::FrameDump?) : Nil
      panel = @center_panel || return
      clear_children(panel)
      if @choosing
        build_session_chooser(panel)
        return
      end
      if workspace.profile_session && session && summary
        build_session_center(panel, session, summary)
      else
        build_live_center(panel, session, dump)
      end
    end

    private def build_session_chooser(panel : Entity) : Nil
      UI.build(panel, context.font, text_size: 12_f32, text_color: P::Panels::FG) do |gui|
        P::Panels.label(gui, "Profile Sessions", size: 14_f32)
        files = context.workspace.profile_session_files
        if files.empty?
          P::Panels.label(gui, "No .gprof files in the project. Record one with `garnet run --profiling`, or pull one from a device.",
            color: P::Panels::MUTED, test_id: "profiler-no-sessions")
        end
        root = context.session.try(&.project.root) || Dir.current
        files.each do |file|
          relative = ::Path[file].relative_to(root).to_s
          stamp = File.info(file).modification_time.to_local.to_s("%Y-%m-%d %H:%M")
          P::Panels.button(gui, "#{relative} · #{stamp}", test_id: "profiler-session-file:#{relative}") { open_session(file) }
        end
      end
    end

    private def build_session_center(panel : Entity, session : Garnet::Profile::Session,
                                     summary : Garnet::Profile::Summary) : Nil
      UI.build(panel, context.font, text_size: 12_f32, text_color: P::Panels::FG) do |gui|
        build_timeline_section(gui, session)
        build_hitches_section(gui, summary)
        build_session_passes_section(gui, summary)
        build_markers_section(gui, summary)
        build_histogram_section(gui, summary)
      end
    end

    private def build_live_center(panel : Entity, session : Garnet::Profile::Session?, dump : G::FrameDump?) : Nil
      UI.build(panel, context.font, text_size: 12_f32, text_color: P::Panels::FG) do |gui|
        build_timeline_section(gui, session) if session && !session.frames.empty?
        P::Panels.label(gui, "Render Passes", size: 14_f32)
        if dump.nil? || dump.passes.empty?
          P::Panels.label(gui, "No render passes captured yet", color: P::Panels::MUTED)
        else
          dump.passes.each_with_index do |pass, index|
            gpu = pass.gpu_milliseconds.try { |value| " · GPU #{value.round(3)} ms" } || " · GPU timing: not available"
            target = pass.width > 0 ? "#{pass.width}x#{pass.height} #{pass.format} #{pass.msaa}x" : "internal"
            text = "#{index + 1}. #{pass.name} [#{target}] · #{pass.draws} draws · #{pass.instances} inst · #{pass.triangles} tris · CPU #{pass.cpu_milliseconds.round(3)} ms#{gpu}"
            P::Panels.button(gui, text, marked: @selected_pass == index, test_id: "profiler-pass:#{index}:#{pass.name}") do
              select_pass(index)
            end
          end
        end
      end
    end

    private def build_timeline_section(gui : U::Builder, session : Garnet::Profile::Session) : Nil
      P::Panels.label(gui, "Frame Timeline", size: 14_f32)
      frame = active_frame_index(session)
      timeline = frame.try { |idx| session.timeline(idx) }
      unless timeline
        P::Panels.label(gui, "No frame to show", color: P::Panels::MUTED, test_id: "profiler-timeline")
        return
      end

      which = @timeline_frame ? "" : " (slowest)"
      estimated = timeline.estimated? ? " · start times estimated" : ""
      gui.row(gap: 6_f32, shrink: 0_f32, wrap: true, align: :center) do
        P::Panels.label(gui,
          "Frame #{timeline.frame}#{which} · interval #{timeline.interval_ms.round(2)} ms · work #{timeline.work_ms.round(2)} ms · span #{timeline.span_ms.round(2)} ms#{estimated}",
          test_id: "profiler-timeline")
        if @timeline_frame
          P::Panels.button(gui, "Slowest Frame", test_id: "profiler-timeline-slowest") { select_frame(nil) }
        end
        P::Panels.button(gui, "-", test_id: "profiler-zoom-out") { @timeline_canvas.zoom_out }
        P::Panels.button(gui, "+", test_id: "profiler-zoom-in") { @timeline_canvas.zoom_in }
        P::Panels.button(gui, "Fit", test_id: "profiler-zoom-fit") { @timeline_canvas.zoom_fit }
        P::Panels.label(gui, @timeline_canvas.zoom_label, color: P::Panels::CYAN, test_id: "profiler-zoom-label")
      end

      lanes = build_rendered_lanes(session, timeline)
      @timeline_canvas.lanes = lanes
      @timeline_canvas.markers = timeline.markers
      @timeline_canvas.span_ms = timeline.span_ms.clamp(0.001, 10_000.0)
      @timeline_canvas.selected = @selected_timeline_item

      canvas_h = @timeline_canvas.total_height.clamp(54_f32, 130_f32)
      canvas = gui.panel(height: canvas_h, shrink: 0_f32)
      canvas << U::Semantics.new(:image, "Multi-lane timeline canvas", test_id: "profiler-timeline-canvas")
      @timeline_canvas.attach(canvas)

      build_semantic_timeline_lanes(gui, timeline, lanes)
      unless timeline.markers.empty?
        text = timeline.markers.map { |marker| "#{marker.name} @ #{marker.start_ms.round(2)} ms" }.join(" · ")
        P::Panels.label(gui, "Markers: #{text}", color: P::Panels::MUTED, test_id: "profiler-timeline-markers")
      end
      timeline.passes.each_with_index do |pass, index|
        gpu = pass.gpu_ms.try { |value| " · GPU #{value.round(3)} ms" } || " · GPU timing: not available"
        P::Panels.label(gui, "Pass #{pass.name} · CPU #{pass.cpu_ms.round(3)} ms#{gpu} · #{pass.draws} draws · #{pass.triangles} tris",
          color: P::Panels::MUTED, test_id: "profiler-timeline-pass:#{index}:#{pass.name}")
      end
    end

    private def build_rendered_lanes(session : Garnet::Profile::Session,
                                     timeline : Garnet::Profile::Timeline) : Array(P::RenderedLane)
      result = [] of P::RenderedLane
      has_render = false
      timeline.lanes.each do |lane|
        kind = lane.lane == Garnet::Profile::Timeline::GC_LANE ? :gc : (lane.lane == P::RENDER_LANE.to_i32 ? :render : :cpu)
        has_render = true if kind == :render
        label = kind == :render ? "Render thread" : lane.name
        spans = lane.spans.map do |span|
          P::TimelineSelection.new(:span, lane.lane.to_s, label, span.name, span.phase, span.start_ms, span.milliseconds, span.runs)
        end
        if lane.lane == 0 && !spans.empty?
          result << build_phase_lane(spans)
        end
        result << P::RenderedLane.new(lane.lane.to_s, label, kind, spans)
      end

      if !has_render && !timeline.passes.empty?
        cursor = 0.0
        render_spans = timeline.passes.map_with_index do |pass, idx|
          item = P::TimelineSelection.new(:span, "render", "Render thread", "render.#{pass.name}", "render", cursor, pass.cpu_ms, 1, idx)
          cursor += pass.cpu_ms
          item
        end
        result << P::RenderedLane.new("render", "Render thread", :render, render_spans)
      end

      result << build_gpu_lane(timeline)
      append_plugin_lanes(result, session, timeline.frame)
      result
    end

    private def build_phase_lane(world_spans : Array(P::TimelineSelection)) : P::RenderedLane
      grouped = world_spans.group_by(&.phase)
      phase_spans = grouped.map do |phase, items|
        start_ms = items.min_of(&.start_ms)
        end_ms = items.max_of { |item| item.start_ms + item.milliseconds }
        P::TimelineSelection.new(:span, "world_phases", "ECS Phases", "phase:#{phase}", phase,
          start_ms, (end_ms - start_ms).clamp(0.001, 10_000.0), items.size)
      end
      phase_spans.sort_by!(&.start_ms)
      P::RenderedLane.new("world_phases", "ECS Phases", :cpu, phase_spans)
    end

    private def build_gpu_lane(timeline : Garnet::Profile::Timeline) : P::RenderedLane
      timed = timeline.passes.select { |pass| !pass.gpu_ms.nil? }
      if timed.empty?
        return P::RenderedLane.new("gpu", "GPU passes", :gpu, [] of P::TimelineSelection, "GPU timing: not available")
      end
      cursor = 0.0
      spans = [] of P::TimelineSelection
      timeline.passes.each_with_index do |pass, idx|
        ms = pass.gpu_ms || next
        spans << P::TimelineSelection.new(:gpu_pass, "gpu", "GPU passes", pass.name, "gpu", cursor, ms, 1, idx)
        cursor += ms
      end
      P::RenderedLane.new("gpu", "GPU passes", :gpu, spans)
    end

    private def append_plugin_lanes(result : Array(P::RenderedLane), session : Garnet::Profile::Session,
                                    frame : UInt32) : Nil
      context.plugins.plugins(ProfilerLane).each do |plugin|
        custom = plugin.spans(session, frame).map do |span|
          P::TimelineSelection.new(:span, plugin.lane_id, plugin.label, span.name, span.category, span.start_ms, span.milliseconds)
        end
        result << P::RenderedLane.new(plugin.lane_id, plugin.label, :custom, custom)
      end
    end

    private def build_semantic_timeline_lanes(gui : U::Builder, timeline : Garnet::Profile::Timeline,
                                              rendered : Array(P::RenderedLane)) : Nil
      timeline.lanes.each do |lane|
        gui.row(gap: 6_f32, shrink: 0_f32, wrap: true, align: :center) do
          P::Panels.label(gui, lane.name, size: 11_f32, color: P::Panels::MUTED, test_id: "profiler-lane:#{lane.lane}")
          lane.spans.each do |span|
            runs = span.runs > 1 ? " ×#{span.runs}" : ""
            desc = "#{span.name} (#{span.phase}) · #{span.start_ms.round(3)}–#{span.end_ms.round(3)} ms#{runs}"
            selection = P::TimelineSelection.new(:span, lane.lane.to_s, lane.name, span.name, span.phase, span.start_ms, span.milliseconds, span.runs)
            btn = P::Panels.button(gui, desc, marked: @selected_timeline_item == selection,
              test_id: "profiler-span:#{lane.lane}:#{span.name}") do
              @selected_timeline_item = selection
              @selected_system_name = span.name
              bump_ui
            end
            btn
          end
        end
      end
      if gpu_lane = rendered.find { |lane| lane.id == "gpu" }
        if note = gpu_lane.unavailable_note
          P::Panels.label(gui, note, size: 11_f32, color: P::Panels::AMBER, test_id: "profiler-gpu-unavailable")
        end
      end
      rendered.select(&.kind.==(:custom)).each do |lane|
        P::Panels.label(gui, "#{lane.label}: #{lane.spans.map(&.name).join(", ")}",
          size: 11_f32, color: P::Panels::CYAN, test_id: "profiler-lane:#{lane.id}")
      end
    end

    private def build_hitches_section(gui : U::Builder, summary : Garnet::Profile::Summary) : Nil
      P::Panels.label(gui, "Hitches (> #{summary.hitch_threshold_ms.round(1)} ms)", size: 13_f32)
      if summary.hitches.empty?
        P::Panels.label(gui, "None", color: P::Panels::MUTED)
        return
      end
      gui.row(gap: 6_f32, shrink: 0_f32, wrap: true) do
        summary.hitches.each do |hitch|
          markers = hitch.markers.empty? ? "" : " · #{hitch.markers.join(", ")}"
          gc = hitch.gc_pause_milliseconds > 0 ? " · GC #{hitch.gc_pause_milliseconds} ms" : ""
          P::Panels.button(gui, "Frame #{hitch.frame}: #{hitch.milliseconds} ms#{gc}#{markers}",
            marked: @timeline_frame == hitch.frame, test_id: "profiler-hitch:#{hitch.frame}") do
            select_frame(hitch.frame)
          end
        end
      end
    end

    private def build_session_passes_section(gui : U::Builder, summary : Garnet::Profile::Summary) : Nil
      P::Panels.label(gui, "Render Passes", size: 13_f32)
      if summary.passes.empty?
        P::Panels.label(gui, "No render passes recorded", color: P::Panels::MUTED)
        return
      end
      summary.passes.each_with_index do |pass, index|
        gpu = pass.gpu_milliseconds.try { |stats| " · GPU p50 #{stats.p50.round(3)} / p95 #{stats.p95.round(3)} ms" } || " · GPU timing: not available"
        text = "#{index + 1}. #{pass.name} · #{pass.draws.round(1)} draws · #{pass.instances.round(1)} inst · " \
               "#{pass.triangles.round.to_i64} tris · CPU p50 #{pass.cpu_milliseconds.p50.round(3)} / p95 #{pass.cpu_milliseconds.p95.round(3)} ms#{gpu}"
        P::Panels.button(gui, text, marked: @selected_pass == index, test_id: "profiler-pass:#{index}:#{pass.name}") do
          select_pass(index)
        end
      end
    end

    private def build_markers_section(gui : U::Builder, summary : Garnet::Profile::Summary) : Nil
      return if summary.markers.empty?
      gui.row(gap: 6_f32, shrink: 0_f32, wrap: true, align: :center) do
        P::Panels.label(gui, "Markers:", size: 12_f32)
        summary.markers.each do |marker|
          P::Panels.label(gui, "#{marker.seconds.round(3)} s · frame #{marker.frame} · #{marker.name}",
            size: 11_f32, color: P::Panels::MUTED, test_id: "profiler-marker:#{marker.frame}:#{marker.name}")
        end
      end
    end

    private def build_histogram_section(gui : U::Builder, summary : Garnet::Profile::Summary) : Nil
      P::Panels.label(gui, "Frame Times Histogram", size: 13_f32)
      bounds = Garnet::Profile::Summary::HISTOGRAM_BOUNDS
      gui.row(gap: 8_f32, wrap: true, shrink: 0_f32) do
        summary.histogram.each_with_index do |count, index|
          range = (bound = bounds[index]?) ? "≤ #{bound} ms" : "> #{bounds.last} ms"
          P::Panels.label(gui, "#{range}: #{count}", color: count == 0 ? P::Panels::MUTED : P::Panels::FG,
            test_id: "profiler-histogram:#{index}")
        end
      end
    end

    private def rebuild_drawer(session : Garnet::Profile::Session?, summary : Garnet::Profile::Summary?,
                               live_systems : Array(JSON::Any)) : Nil
      tabs_panel = @drawer_tabs_panel || return
      body_panel = @drawer_body_panel || return
      clear_children(tabs_panel)
      clear_children(body_panel)

      plugin_views = context.plugins.plugins(ProfilerView)
      UI.build(tabs_panel, context.font, text_size: 12_f32, text_color: P::Panels::FG) do |gui|
        [{"systems", "Systems"}, {"memory", "Memory & GC"}, {"counters", "Counters"},
         {"compare", "Compare"}, {"budgets", "Budgets"}].each do |(id, title)|
          P::Panels.button(gui, title, marked: @active_tab == id, test_id: "profiler-tab:#{id}") { select_tab(id) }
        end
        plugin_views.each do |view|
          P::Panels.button(gui, view.title, marked: @active_tab == view.tab_id,
            test_id: "profiler-tab:#{view.tab_id}") { select_tab(view.tab_id) }
        end
      end

      case @active_tab
      when "systems"  then P::Panels.build_systems_tab(body_panel, self, summary, live_systems)
      when "memory"   then P::Panels.build_memory_tab(body_panel, self, session, summary)
      when "counters" then P::Panels.build_counters_tab(body_panel, self, session, summary)
      when "compare"  then P::Panels.build_compare_tab(body_panel, self, session)
      when "budgets"  then P::Panels.build_budgets_tab(body_panel, self, summary)
      else
        if custom = plugin_views.find { |view| view.tab_id == @active_tab }
          body_panel << custom.build(context, session, @selected_range)
        else
          P::Panels.build_systems_tab(body_panel, self, summary, live_systems)
        end
      end
    end

    private def clear_children(entity : Entity) : Nil
      entity.children.to_a.each &.kill!
    end

    private def make_scroll : Entity
      U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 4_f32, gap: 3_f32))
    end
  end
end
