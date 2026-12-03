require "./modes"
require "./workspace"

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
  # Dedicated Profiler / Frame Debugger workspace mode: displays per-pass
  # render target sizes, draw/instance/triangle counts, CPU & GPU timings,
  # Preview ECS system timings, and editor diagnostics, with JSON export.
  @[Mode(id: "profiler", title: "Profiler", order: 25)]
  class ProfilerMode < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias G = Garnet::Graphics

    getter selected_pass : Int32? = nil
    getter last_export_path : String? = nil

    @root : Entity?
    @summary_panel : Entity?
    @passes_panel : Entity?
    @systems_panel : Entity?
    @seen : UInt64?

    def setup : Nil
      context.commands.register("profiler.refresh", "Refresh Frame Profile", category: "Profiler", mode: "profiler") do
        invalidate
        refresh
      end
      context.commands.register("profiler.export", "Export Frame Dump JSON", category: "Profiler", mode: "profiler") do
        export_dump
      end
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
      dump = context.workspace.frame_profiler.try(&.latest)
      timings = context.workspace.gpu_timings
      systems = context.workspace.preview_state["systems"]?.try(&.as_a?) || [] of JSON::Any
      sig = {dump.try(&.frame), timings.try(&.frames), systems.size, context.workspace.diagnostics.samples.size, @selected_pass}.hash
      return if sig == @seen
      @seen = sig
      rebuild_summary(dump, timings)
      rebuild_passes(dump)
      rebuild_systems(systems)
    end

    # Writes the latest structured frame dump JSON to *path* (defaults to `.garnet/frame-dump.json`).
    def export_dump(path : String? = nil) : String
      target = path || File.join(context.session.try(&.project.root) || Dir.current, ".garnet", "frame-dump.json")
      Dir.mkdir_p(File.dirname(target))
      Editor.write_atomic(target) { |file| file << context.workspace.frame_dump_json.to_pretty_json << '\n' }
      @last_export_path = target
      context.log("Exported frame dump to #{target}")
      target
    end

    private def invalidate : Nil
      @seen = nil
    end

    private def build_root : Entity
      summary = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, padding: 8_f32, gap: 8_f32, shrink: 0_f32)))
      summary << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(1_f32, :border))
      passes = make_scroll
      systems = make_scroll
      @summary_panel, @passes_panel, @systems_panel = summary, passes, systems

      right = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(340_f32), min_height: 0_f32, shrink: 0_f32)))
      right << U::BoxStyle.new(fill: :surface, left: U::Border.new(1_f32, :border))
      right << systems

      body = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
        basis: L::Length.points(0_f32))))
      body << passes
      body << right

      root = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32,
        basis: L::Length.points(0_f32))))
      root << summary
      root << body
      root
    end

    private def rebuild_summary(dump : G::FrameDump?, timings : G::GPUTimings?) : Nil
      panel = @summary_panel || return
      clear_children(panel)
      if dump
        gpu_text = dump.total_gpu_milliseconds.try { |value| " · GPU #{value.round(2)} ms" } || ""
        panel << make_label("Backend: #{dump.backend} · Frame ##{dump.frame} · CPU #{dump.total_cpu_milliseconds.round(2)} ms#{gpu_text}",
          size: 13_f32, test_id: "profiler-summary")
        panel << make_label("Passes: #{dump.passes.size} · Draws: #{dump.total_draws} · Instances: #{dump.total_instances} · Triangles: #{dump.total_triangles}",
          size: 12_f32, muted: true, test_id: "profiler-totals")
      elsif timings && !timings.latest.empty?
        panel << make_label("GPU passes: #{timings.latest.size} · #{timings.total_milliseconds.round(2)} ms total",
          size: 13_f32, test_id: "profiler-summary")
      else
        panel << make_label("Waiting for profiled frame (enable FrameProfiler or set GARNET_RENDER_DUMP)",
          size: 13_f32, muted: true, test_id: "profiler-summary")
      end
      panel << make_button("Export JSON", test_id: "profiler-export") { export_dump }
    end

    private def rebuild_passes(dump : G::FrameDump?) : Nil
      panel = @passes_panel || return
      clear_children(panel)
      panel << make_label("Render Passes", size: 14_f32)
      if dump.nil? || dump.passes.empty?
        panel << make_label("No render passes captured yet", size: 12_f32, muted: true)
        return
      end
      dump.passes.each_with_index do |pass, index|
        gpu = pass.gpu_milliseconds.try { |value| " · GPU #{value.round(3)} ms" } || ""
        target = pass.width > 0 ? "#{pass.width}x#{pass.height} #{pass.format} #{pass.msaa}x" : "internal"
        text = "#{index + 1}. #{pass.name} [#{target}] · #{pass.draws} draws · #{pass.instances} inst · #{pass.triangles} tris · CPU #{pass.cpu_milliseconds.round(3)} ms#{gpu}"
        panel << make_button(text, marked: @selected_pass == index, test_id: "profiler-pass:#{index}:#{pass.name}") do
          @selected_pass = index
          invalidate
        end
      end
      if (idx = @selected_pass) && (selected = dump.passes[idx]?)
        panel << make_label("Selected Pass: #{selected.name} (#{selected.width}x#{selected.height}, #{selected.format}, MSAA #{selected.msaa}x)",
          size: 12_f32, test_id: "profiler-selected-pass")
      end
    end

    private def rebuild_systems(systems : Array(JSON::Any)) : Nil
      panel = @systems_panel || return
      clear_children(panel)
      panel << make_label("Preview ECS Systems", size: 14_f32)
      if systems.empty?
        panel << make_label("Start Preview to measure ECS systems", size: 12_f32, muted: true)
      else
        systems.each do |sys|
          name = sys["name"].as_s
          phase = sys["phase"].as_s
          ms = sys["last_ms"]?.try(&.as_f?).try { |value| " · #{value.round(3)} ms" } || ""
          state = sys["enabled"].as_bool ? "on" : "off"
          panel << make_label("#{name} (#{phase}, #{state})#{ms}", size: 12_f32, test_id: "profiler-system:#{name}")
        end
      end

      panel << make_label("Editor Diagnostics", size: 14_f32)
      grouped = context.workspace.diagnostics.samples.group_by(&.name)
      if grouped.empty?
        panel << make_label("No editor trace samples yet", size: 12_f32, muted: true)
      else
        grouped.each do |name, samples|
          times = samples.map(&.duration.total_milliseconds).sort!
          p95 = times[(times.size * 0.95).ceil.to_i - 1]
          panel << make_label("#{name.to_s.gsub('_', ' ')} · #{p95.round(2)} ms p95 (#{times.size})",
            size: 12_f32, muted: true, test_id: "profiler-trace:#{name}")
        end
      end
    end

    private def clear_children(entity : Entity) : Nil
      entity.children.to_a.each &.kill!
    end

    private def make_scroll : Entity
      U::Widgets.scroll_view(L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, padding: 8_f32, gap: 6_f32))
    end

    FOREGROUND = Garnet::Color.srgb(0.92_f32, 0.94_f32, 0.96_f32)
    MUTED      = Garnet::Color.srgb(0.62_f32, 0.67_f32, 0.74_f32)

    private def make_label(text : String, *, size : Float32 = 13_f32, muted : Bool = false, test_id : String? = nil) : Entity
      color = muted ? MUTED : FOREGROUND
      entity = U::Widgets.label(U::Label.new(text, context.font, size, color),
        U::Style.new(layout: L::Style.new(padding: 2_f32, shrink: 0_f32), clip: true))
      entity << U::Semantics.new(:text, text, test_id: test_id)
      entity
    end

    private def make_button(text : String, *, marked : Bool = false, test_id : String? = nil, &block : ->) : Entity
      entity = U::Widgets.button(U::Label.new(text, context.font, 12_f32, FOREGROUND),
        U::Style.new(layout: L::Style.new(height: L::Length.points(26_f32), padding: 4_f32, shrink: 0_f32),
          clip: true, rounded_clip: false))
      entity << U::Semantics.new(:button, text, test_id: test_id)
      entity << U::Current.new if marked
      state = entity[U::Interactive].state
      state.on(:click) { |event| event.defer { block.call } }
      entity
    end
  end
end
