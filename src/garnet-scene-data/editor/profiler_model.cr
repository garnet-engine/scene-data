require "json"
require "base64"
require "garnet-runtime/profile"
require "garnet-graphics/frame_dump"
require "./modes"
require "./profiler_snapshots"

module Garnet::Editor
  # A single timed bar contributed by a `ProfilerLane` plugin.
  record CustomLaneSpan,
    name : String,
    category : String,
    start_ms : Float64,
    milliseconds : Float64,
    color : Garnet::Color? = nil do
    def end_ms : Float64
      start_ms + milliseconds
    end
  end

  # Plugin kind for adding a custom timeline lane to the Profiler (for example
  # physics islands, audio voices, or scripting VM work).
  @[PluginKind(mode: "profiler")]
  abstract class ProfilerLane < EditorPlugin
    abstract def lane_id : String
    abstract def label : String
    abstract def spans(session : Garnet::Profile::Session?, frame : UInt32?) : Array(CustomLaneSpan)
  end

  # Plugin kind for adding a custom bottom analysis tab to the Profiler (for
  # example network bandwidth or audio voice counts).
  @[PluginKind(mode: "profiler")]
  abstract class ProfilerView < EditorPlugin
    abstract def tab_id : String
    abstract def title : String
    abstract def build(context : Context, session : Garnet::Profile::Session?,
                       range : Tuple(UInt32, UInt32)?) : Garnet::Entity
  end

  # Plugin kind for adding a session capture / import source (such as a device
  # puller for another platform or a Perfetto / Instruments importer).
  @[PluginKind(mode: "profiler")]
  abstract class CaptureSource < EditorPlugin
    abstract def source_id : String
    abstract def label : String

    def available?(context : Context) : Bool
      true
    end

    # Acquires or imports a session and returns the path to the `.gprof` file,
    # or `nil` when cancelled or unavailable.
    abstract def capture(context : Context) : String?
  end

  module Profiler
    # Render thread timeline lane index inside live/exported timelines.
    RENDER_LANE = 128_u8
    # Editor host/UI overhead lane index during live in-editor Preview captures.
    EDITOR_LANE = Garnet::Profile::EDITOR_LANE

    def self.cpu_lane_kind(lane_id : Int) : Symbol
      return :gc if lane_id == Garnet::Profile::Timeline::GC_LANE
      return :render if lane_id == RENDER_LANE
      return :editor if lane_id == EDITOR_LANE
      return :worker if lane_id > 0
      :cpu
    end

    # Input span passed into `LiveProfileRecorder#record_frame`.
    record SpanInput,
      name : String,
      phase : String,
      start_ms : Float64,
      duration_ms : Float64,
      runs : Int32 = 1,
      lane : UInt8 = 0_u8,
      stack : Array(String) = [] of String,
      allocated_bytes : Int64 = 0_i64

    # Input GC pause block passed into `LiveProfileRecorder#record_frame`.
    record GCPauseInput,
      start_ms : Float64,
      duration_ms : Float64,
      stop_the_world_ms : Float64

    # Continuous bounded ring buffer capturing up to `capacity` (default 600)
    # Preview frames with per-frame CPU spans (ECS phases & systems), job
    # worker spans, render thread spans, GPU passes, GC heap/allocation/pause
    # metrics, draw/instance/triangle counts, markers, and counters.
    #
    # Supports Record / Pause / Resume, Clear, and saving to a standard
    # `.gprof` session file (`#save_gprof`).
    class LiveProfileRecorder
      DEFAULT_CAPACITY = 600

      getter capacity : Int32
      getter? recording : Bool = true
      getter frame_counter : UInt32 = 0_u32
      getter revision : UInt64 = 0_u64

      @names = {} of String => UInt16
      @name_list = [] of String
      @stacks = [] of Array(UInt16)
      @stack_ids = {} of Array(UInt16) => UInt32
      @frames = Deque(Garnet::Profile::FrameSample).new
      @systems = Deque(Garnet::Profile::SystemSample).new
      @passes = Deque(Garnet::Profile::PassSample).new
      @markers = Deque(Garnet::Profile::MarkerSample).new
      @counters = Deque(Garnet::Profile::CounterSample).new
      @gc_pauses = Deque(Garnet::Profile::GCPauseSample).new
      @pass_details = Hash(UInt32, Array(Garnet::Graphics::RenderPassDump)).new
      @pending_markers = [] of Tuple(String, Float64)
      @pending_counters = [] of Tuple(String, Float64)
      @pending_spans = [] of SpanInput
      @clock_ns = 0_i64
      @last_sample_at : Time::Instant? = nil
      @last_dump_frame : UInt64 = 0_u64
      @last_gc_total_bytes : Int64
      @last_gc_seen : UInt64 = 0_u64
      @last_jobs_stats : Garnet::Jobs::Stats? = nil

      def initialize(@capacity : Int32 = DEFAULT_CAPACITY, @recording : Bool = true)
        raise ArgumentError.new("Ring buffer capacity must be positive") unless @capacity > 0
        @last_gc_total_bytes = GC.stats.total_bytes.to_i64
        ensure_gc_pauses_installed if @recording
      end

      def paused? : Bool
        !@recording
      end

      def record : Nil
        @recording = true
        ensure_gc_pauses_installed
        @last_sample_at = nil
        @last_gc_total_bytes = GC.stats.total_bytes.to_i64
        @revision &+= 1
      end

      private def ensure_gc_pauses_installed : Nil
        GCRuntime::Pauses.install unless GCRuntime::Pauses.installed?
        @last_gc_seen = GCRuntime::Pauses.count
      end

      def pause : Nil
        @recording = false
        @revision &+= 1
      end

      def resume : Nil
        record
      end

      def toggle_recording : Bool
        @recording ? pause : record
        @recording
      end

      def clear : Nil
        @frames.clear
        @systems.clear
        @passes.clear
        @markers.clear
        @counters.clear
        @gc_pauses.clear
        @pass_details.clear
        @pending_markers.clear
        @pending_counters.clear
        @pending_spans.clear
        @names.clear
        @name_list.clear
        @stacks.clear
        @stack_ids.clear
        @frame_counter = 0_u32
        @clock_ns = 0_i64
        @last_gc_total_bytes = GC.stats.total_bytes.to_i64
        @last_dump_frame = 0_u64
        @last_sample_at = nil
        @revision &+= 1
      end

      def empty? : Bool
        @frames.empty?
      end

      def size : Int32
        @frames.size
      end

      def frames : Array(Garnet::Profile::FrameSample)
        @frames.to_a
      end

      def latest_frame_index : UInt32?
        @frames.last?.try(&.index)
      end

      # Rich per-pass render telemetry (target resolution, MSAA, overdraw,
      # vertex/fragment stage timings, and material/shader buckets) for *frame*.
      def pass_details(frame : UInt32) : Array(Garnet::Graphics::RenderPassDump)
        @pass_details[frame]? || [] of Garnet::Graphics::RenderPassDump
      end

      def mark(name : String, offset_ms : Float64 = 0.0) : Nil
        return unless @recording
        @pending_markers << {name, offset_ms}
      end

      def count(name : String, value : Float64) : Nil
        return unless @recording
        @pending_counters << {name, value}
      end

      def add_span(span : SpanInput) : Nil
        return unless @recording
        @pending_spans << span
      end

      # Records a single frame into the bounded ring buffer. No-op while paused.
      def record_frame(
        *,
        interval_ms : Float64,
        work_ms : Float64? = nil,
        spans : Array(SpanInput) = [] of SpanInput,
        passes : Array(Garnet::Graphics::RenderPassDump) = [] of Garnet::Graphics::RenderPassDump,
        heap_bytes : Int64? = nil,
        free_bytes : Int64? = nil,
        allocated_bytes : Int64? = nil,
        gc_pauses : Array(GCPauseInput) = [] of GCPauseInput,
        jobs_completed : Int32 = 0,
        jobs_busy_ms : Float64 = 0.0,
        markers : Array(Tuple(String, Float64)) = [] of Tuple(String, Float64),
        counters : Array(Tuple(String, Float64)) = [] of Tuple(String, Float64),
      ) : UInt32?
        return unless @recording
        idx = @frame_counter
        @frame_counter &+= 1
        start_ns = @clock_ns
        interval_ns = (interval_ms.clamp(0.0, 10_000.0) * 1e6).round.to_i64
        computed_work_ms = work_ms || (spans.sum(&.duration_ms) + passes.sum(&.cpu_milliseconds))
        work_ns = (computed_work_ms.clamp(0.0, 10_000.0) * 1e6).round.to_i64
        @clock_ns += {interval_ns, 1_i64}.max

        record_spans(idx, start_ns, spans)
        record_passes(idx, start_ns, passes)
        @pass_details[idx] = passes.dup unless passes.empty?
        record_markers(idx, start_ns, markers)
        record_counters(idx, counters)
        gc_count, gc_pause_ns = record_gc_pauses(idx, start_ns, gc_pauses)

        stats = GC.stats
        actual_heap = heap_bytes || stats.heap_size.to_i64
        actual_free = free_bytes || stats.free_bytes.to_i64
        actual_alloc = allocated_bytes || sample_alloc_delta(stats)

        @frames << Garnet::Profile::FrameSample.new(
          idx, start_ns, interval_ns, work_ns, actual_heap, actual_free, actual_alloc,
          gc_count, gc_pause_ns, jobs_completed, (jobs_busy_ms * 1e6).round.to_i64
        )
        trim_to_capacity
        @revision &+= 1
        idx
      end

      # Samples live data ONLY when an in-editor Preview game world is actively
      # running (not paused), ignoring idle editor UI frames and stripping
      # `editor.*` UI passes so the editor itself is never recorded as game work.
      def sample_workspace(workspace : Workspace) : UInt32?
        return unless @recording
        preview_world = workspace.viewport.game.try(&.root.world)
        return if preview_world.nil? || workspace.viewport.paused?
        ensure_gc_pauses_installed unless GCRuntime::Pauses.installed?

        preview_world.schedule.profiling = true
        dump = workspace.frame_profiler.try(&.latest)
        @last_dump_frame = dump.frame if dump

        spans = collect_schedule_spans(preview_world.schedule)
        if ui_sched = workspace.ui_world.schedule
          collect_editor_schedule_spans(ui_sched, spans)
        end
        passes = collect_render_passes(spans, dump)
        pauses = collect_live_gc_pauses
        jobs_completed, jobs_busy_ms = sample_jobs_delta(preview_world)
        render_cpu_ms = passes.sum(&.cpu_milliseconds)
        game_spans_ms = spans.sum { |sample| sample.lane == EDITOR_LANE ? 0.0 : sample.duration_ms }
        work_ms = game_spans_ms + render_cpu_ms
        interval_ms = next_interval_ms(render_cpu_ms, work_ms)
        vram_bytes = dump ? dump.vram_bytes : (workspace.frame_profiler.try(&.vram_bytes) || 0_i64)
        counters = vram_bytes > 0 ? [{"vram_bytes", vram_bytes.to_f64}] : [] of Tuple(String, Float64)
        record_frame(
          interval_ms: interval_ms,
          work_ms: work_ms,
          spans: spans,
          passes: passes,
          gc_pauses: pauses,
          jobs_completed: jobs_completed,
          jobs_busy_ms: jobs_busy_ms,
          counters: counters,
        )
      end

      private def collect_render_passes(spans, dump) : Array(Garnet::Graphics::RenderPassDump)
        passes = [] of Garnet::Graphics::RenderPassDump
        if dump
          editor_cursor_ms = spans.select(&.lane.==(EDITOR_LANE)).sum(&.duration_ms)
          dump.passes.each do |pass|
            if pass.name.starts_with?("editor.")
              host_name = "host.render.#{pass.name.lchop("editor.")}"
              if pass.cpu_milliseconds > 0.0 || pass.allocated_bytes > 0
                spans << SpanInput.new(host_name, "editor", editor_cursor_ms, pass.cpu_milliseconds,
                  1, EDITOR_LANE, allocated_bytes: pass.allocated_bytes)
                editor_cursor_ms += pass.cpu_milliseconds
              end
            else
              passes << pass
            end
          end
        end
        passes
      end

      private def next_interval_ms(render_cpu_ms : Float64, work_ms : Float64) : Float64
        now = Time.instant
        prev = @last_sample_at
        @last_sample_at = now
        return (now - prev).total_milliseconds.clamp(0.1, 1000.0) if prev
        {work_ms, render_cpu_ms, 16.6}.max
      end

      # Materializes the ring buffer as a standard `Garnet::Profile::Session`.
      def to_session(backend : String = "preview", meta_extra : Hash(String, JSON::Any) = {} of String => JSON::Any) : Garnet::Profile::Session
        meta = {
          "format"          => JSON::Any.new("gprof"),
          "source"          => JSON::Any.new("preview_live"),
          "backend"         => JSON::Any.new(backend),
          "window"          => JSON::Any.new(@capacity.to_i64),
          "frames_recorded" => JSON::Any.new(@frame_counter.to_i64),
        }
        meta_extra.each { |key, value| meta[key] = value }
        Garnet::Profile::Session.new(
          meta,
          @name_list.dup,
          @frames.to_a,
          @systems.to_a,
          @passes.to_a,
          @markers.to_a,
          @counters.to_a,
          @gc_pauses.to_a,
          @stacks.dup,
        )
      end

      # Writes the captured ring buffer to a `.gprof` file at *path*.
      def save_gprof(path : String, backend : String = "preview") : String
        to_session(backend: backend).write(path)
        path
      end

      private def record_spans(frame : UInt32, start_ns : Int64, spans : Array(SpanInput)) : Nil
        all_spans = @pending_spans.empty? ? spans : (spans + @pending_spans)
        @pending_spans.clear
        all_spans.each do |span|
          phase_code = phase_code_for(span.phase)
          span_start = start_ns + (span.start_ms * 1e6).round.to_i64
          duration = (span.duration_ms.clamp(0.0, 10_000.0) * 1e6).round.to_i64
          stack_id = span.stack.empty? ? Garnet::Profile::NO_STACK : intern_stack(span.stack)
          @systems << Garnet::Profile::SystemSample.new(
            frame, intern(span.name), phase_code, span.runs.clamp(1, UInt16::MAX).to_u16, duration, span_start, span.lane, stack_id,
            span.allocated_bytes
          )
        end
      end

      private def intern_stack(frames : Array(String)) : UInt32
        indices = frames.map { |frame_name| intern(frame_name) }
        if existing = @stack_ids[indices]?
          return existing
        end
        id = (@stacks.size + 1).to_u32
        @stacks << indices
        @stack_ids[indices] = id
        id
      end

      private def record_passes(frame : UInt32, start_ns : Int64, passes : Array(Garnet::Graphics::RenderPassDump)) : Nil
        cursor_ns = start_ns
        base_gpu_ticks = passes.compact_map(&.gpu_start_ns).min?
        passes.each do |pass|
          cpu_ns = (pass.cpu_milliseconds.clamp(0.0, 10_000.0) * 1e6).round.to_i64
          gpu_ns = pass.gpu_milliseconds.try { |millis| (millis.clamp(0.0, 10_000.0) * 1e6).round.to_i64 } || Garnet::Profile::NO_GPU
          gpu_start_ns = if (gs = pass.gpu_start_ns) && (b = base_gpu_ticks)
                           start_ns + (gs - b).clamp(0_i64, 10_000_000_000_i64)
                         else
                           Garnet::Profile::NO_START
                         end
          @passes << Garnet::Profile::PassSample.new(
            frame, intern(pass.name), cpu_ns, gpu_ns, pass.draws, pass.instances, pass.triangles, pass.allocated_bytes,
            gpu_start_ns
          )
          # Also place a render-thread submission span on RENDER_LANE so the
          # timeline shows the render context alongside World and Jobs workers.
          if cpu_ns > 0 || pass.allocated_bytes > 0
            @systems << Garnet::Profile::SystemSample.new(
              frame, intern("render.#{pass.name}"), Garnet::Schedule::Phase::Render.value.to_u8,
              1_u16, cpu_ns, cursor_ns, RENDER_LANE, Garnet::Profile::NO_STACK, pass.allocated_bytes
            )
            cursor_ns += cpu_ns
          end
        end
      end

      private def record_markers(frame : UInt32, start_ns : Int64, markers : Array(Tuple(String, Float64))) : Nil
        all = @pending_markers.empty? ? markers : (markers + @pending_markers)
        @pending_markers.clear
        all.each do |(name, offset_ms)|
          @markers << Garnet::Profile::MarkerSample.new(frame, intern(name), start_ns + (offset_ms * 1e6).round.to_i64)
        end
      end

      private def record_counters(frame : UInt32, counters : Array(Tuple(String, Float64))) : Nil
        all = @pending_counters.empty? ? counters : (counters + @pending_counters)
        @pending_counters.clear
        all.each do |(name, value)|
          @counters << Garnet::Profile::CounterSample.new(frame, intern(name), value)
        end
      end

      private def record_gc_pauses(frame : UInt32, start_ns : Int64, pauses : Array(GCPauseInput)) : Tuple(UInt32, Int64)
        total_ns = 0_i64
        pauses.each do |pause|
          dur_ns = (pause.duration_ms.clamp(0.0, 10_000.0) * 1e6).round.to_i64
          stw_ns = (pause.stop_the_world_ms.clamp(0.0, 10_000.0) * 1e6).round.to_i64
          total_ns += dur_ns
          @gc_pauses << Garnet::Profile::GCPauseSample.new(
            frame, start_ns + (pause.start_ms * 1e6).round.to_i64, dur_ns, stw_ns
          )
        end
        {pauses.size.to_u32, total_ns}
      end

      private def trim_to_capacity : Nil
        while @frames.size > @capacity
          evicted = @frames.shift
          @pass_details.delete(evicted.index)
        end
        oldest = @frames.first?.try(&.index) || return
        trim_deque(@systems, oldest)
        trim_deque(@passes, oldest)
        trim_deque(@markers, oldest)
        trim_deque(@counters, oldest)
        trim_deque(@gc_pauses, oldest)
      end

      private def trim_deque(deque : Deque(T), oldest : UInt32) : Nil forall T
        while (first = deque.first?) && first.frame < oldest
          deque.shift
        end
      end

      private def sample_alloc_delta(stats : GC::Stats) : Int64
        total = stats.total_bytes.to_i64
        delta = (total - @last_gc_total_bytes).clamp(0_i64, Int64::MAX)
        @last_gc_total_bytes = total
        delta
      end

      private def collect_schedule_spans(schedule : Garnet::Schedule) : Array(SpanInput)
        result = [] of SpanInput
        schedule.each_frame_timing do |timing|
          ms = timing.duration.total_milliseconds
          next if ms <= 0.0 && timing.allocated_bytes <= 0
          result << SpanInput.new(
            timing.name || "system",
            timing.phase.to_s.underscore,
            timing.started.total_milliseconds,
            ms,
            timing.runs,
            timing.lane.clamp(0, UInt8::MAX).to_u8,
            allocated_bytes: timing.allocated_bytes,
          )
        end
        return result unless result.empty?
        # Fallback when schedule hasn't recorded per-frame runs yet (e.g., paused step)
        cursor_ms = 0.0
        schedule.systems.each do |info|
          span = info.last_duration || next
          ms = span.total_milliseconds
          next if ms <= 0.0
          result << SpanInput.new(info.name || "system", info.phase.to_s.underscore, cursor_ms, ms, 1, 0_u8)
          cursor_ms += ms
        end
        result
      end

      private def collect_editor_schedule_spans(schedule : Garnet::Schedule, result : Array(SpanInput)) : Nil
        return unless schedule.profiling?
        schedule.each_frame_timing do |timing|
          ms = timing.duration.total_milliseconds
          next if ms <= 0.0 && timing.allocated_bytes <= 0
          result << SpanInput.new(
            "host.ui_world.#{timing.name || "system"}",
            "editor",
            timing.started.total_milliseconds,
            ms,
            timing.runs,
            EDITOR_LANE,
            allocated_bytes: timing.allocated_bytes,
          )
        end
      end

      private def sample_jobs_delta(world : Garnet::World?) : Tuple(Int32, Float64)
        pool = world.try(&.resource?(Garnet::Jobs)) || Garnet::Jobs.shared? || return {0, 0.0}
        pool.profiling = true
        stats = pool.stats
        prev = @last_jobs_stats
        @last_jobs_stats = stats
        return {0, 0.0} unless prev
        completed = (stats.completed - prev.completed).clamp(0, Int32::MAX).to_i32
        busy_ms = (stats.busy - prev.busy).total_milliseconds.clamp(0.0, 10_000.0)
        {completed, busy_ms}
      end

      private def collect_live_gc_pauses : Array(GCPauseInput)
        result = [] of GCPauseInput
        return result unless GCRuntime::Pauses.installed?
        cursor_ms = 0.0
        @last_gc_seen = GCRuntime::Pauses.each_since(@last_gc_seen) do |pause|
          dur = pause.duration.total_milliseconds
          result << GCPauseInput.new(cursor_ms, dur, pause.stop_the_world.total_milliseconds)
          cursor_ms += dur + 0.1
        end
        result
      end

      private def intern(name : String) : UInt16
        if existing = @names[name]?
          return existing
        end
        return (@name_list.size - 1).to_u16 if @name_list.size > UInt16::MAX
        idx = @name_list.size.to_u16
        @name_list << name
        @names[name] = idx
        idx
      end

      private def phase_code_for(phase : String) : UInt8
        return Garnet::Profile::USER_PHASE if phase == "user"
        return Garnet::Profile::EDITOR_PHASE if phase == "editor"
        Garnet::Schedule::Phase.each do |entry|
          return entry.value.to_u8 if entry.to_s.underscore == phase
        end
        Garnet::Profile::USER_PHASE
      end
    end

    # Delta between a baseline and current metric across mean/p50/p95/p99.
    record MetricDelta,
      name : String,
      baseline_mean : Float64,
      current_mean : Float64,
      mean_delta : Float64,
      baseline_p50 : Float64,
      current_p50 : Float64,
      p50_delta : Float64,
      baseline_p95 : Float64,
      current_p95 : Float64,
      p95_delta : Float64,
      baseline_p99 : Float64,
      current_p99 : Float64,
      p99_delta : Float64,
      percent_change : Float64,
      regression : Bool do
      include JSON::Serializable

      def self.from_stats(name : String, base : Garnet::Profile::Stats, curr : Garnet::Profile::Stats, *,
                          threshold_pct : Float64 = 10.0, min_delta : Float64 = 0.05) : self
        mean_d = (curr.mean - base.mean).round(4)
        p50_d = (curr.p50 - base.p50).round(4)
        p95_d = (curr.p95 - base.p95).round(4)
        p99_d = (curr.p99 - base.p99).round(4)
        pct = if base.p95 > 0.0001
                ((curr.p95 - base.p95) / base.p95 * 100.0).round(2)
              elsif curr.p95 > 0.0
                100.0
              else
                0.0
              end
        regressed = p95_d > min_delta && pct >= threshold_pct
        new(name, base.mean, curr.mean, mean_d, base.p50, curr.p50, p50_d,
          base.p95, curr.p95, p95_d, base.p99, curr.p99, p99_d, pct, regressed)
      end
    end

    # Side-by-side comparison and regression diff between two profiling
    # sessions or two frame ranges, with optional budget violation checks.
    class ProfileComparison
      record Result,
        baseline_label : String,
        current_label : String,
        frame_ms : MetricDelta,
        work_ms : MetricDelta,
        gpu_ms : MetricDelta?,
        gc_pause_ms : MetricDelta,
        heap_mb : MetricDelta,
        allocated_kb : MetricDelta,
        draws : MetricDelta,
        triangles : MetricDelta,
        systems : Array(MetricDelta),
        passes_cpu : Array(MetricDelta),
        passes_gpu : Array(MetricDelta),
        regressions : Array(String),
        budget_violations : Array(SceneData::BudgetViolation) do
        include JSON::Serializable

        def to_json_any : JSON::Any
          JSON.parse(to_json)
        end
      end

      def self.compare(
        baseline : Garnet::Profile::Summary,
        current : Garnet::Profile::Summary,
        *,
        baseline_label : String = "baseline",
        current_label : String = "current",
        budget : SceneData::BudgetDocument? = nil,
        platform : String = "desktop",
        regression_threshold_pct : Float64 = 10.0,
      ) : Result
        frame_delta = MetricDelta.from_stats("frame_ms", baseline.frame_milliseconds, current.frame_milliseconds, threshold_pct: regression_threshold_pct)
        work_delta = MetricDelta.from_stats("work_ms", baseline.work_milliseconds, current.work_milliseconds, threshold_pct: regression_threshold_pct)
        gpu_delta = compare_optional_gpu(baseline.gpu_milliseconds, current.gpu_milliseconds, regression_threshold_pct)
        gc_delta = MetricDelta.from_stats("gc_pause_ms", baseline.gc_pause_milliseconds, current.gc_pause_milliseconds, threshold_pct: regression_threshold_pct)
        heap_delta = MetricDelta.from_stats("heap_mb", baseline.heap_megabytes, current.heap_megabytes, threshold_pct: regression_threshold_pct, min_delta: 1.0)
        alloc_delta = MetricDelta.from_stats("allocated_kb", baseline.allocated_kilobytes_per_frame, current.allocated_kilobytes_per_frame, threshold_pct: regression_threshold_pct, min_delta: 4.0)
        draws_delta = MetricDelta.from_stats("draws", baseline.draws, current.draws, threshold_pct: regression_threshold_pct, min_delta: 1.0)
        tris_delta = MetricDelta.from_stats("triangles", baseline.triangles, current.triangles, threshold_pct: regression_threshold_pct, min_delta: 100.0)

        systems = compare_systems(baseline, current, regression_threshold_pct)
        passes_cpu, passes_gpu = compare_passes(baseline, current, regression_threshold_pct)
        violations = budget ? budget.evaluate(current, platform) : [] of SceneData::BudgetViolation
        regressions = collect_regressions(frame_delta, gpu_delta, gc_delta, heap_delta, systems, passes_cpu, passes_gpu)

        Result.new(
          baseline_label, current_label, frame_delta, work_delta, gpu_delta, gc_delta,
          heap_delta, alloc_delta, draws_delta, tris_delta, systems, passes_cpu, passes_gpu,
          regressions, violations
        )
      end

      def self.compare_ranges(
        session : Garnet::Profile::Session,
        baseline_range : Tuple(UInt32, UInt32),
        current_range : Tuple(UInt32, UInt32),
        *,
        budget : SceneData::BudgetDocument? = nil,
        platform : String = "desktop",
      ) : Result
        base_summary = session.summary(baseline_range[0], baseline_range[1])
        curr_summary = session.summary(current_range[0], current_range[1])
        compare(
          base_summary,
          curr_summary,
          baseline_label: "Frames #{baseline_range[0]}..#{baseline_range[1]}",
          current_label: "Frames #{current_range[0]}..#{current_range[1]}",
          budget: budget,
          platform: platform,
        )
      end

      private def self.compare_optional_gpu(base : Garnet::Profile::Stats?, curr : Garnet::Profile::Stats?, threshold : Float64) : MetricDelta?
        return unless base && curr
        MetricDelta.from_stats("gpu_ms", base, curr, threshold_pct: threshold)
      end

      private def self.compare_systems(baseline : Garnet::Profile::Summary, current : Garnet::Profile::Summary,
                                       threshold : Float64) : Array(MetricDelta)
        base_map = baseline.systems.to_h { |sys| {sys.name, sys.milliseconds} }
        curr_map = current.systems.to_h { |sys| {sys.name, sys.milliseconds} }
        names = (base_map.keys | curr_map.keys).sort!
        deltas = names.map do |name|
          MetricDelta.from_stats(
            name,
            base_map[name]? || Garnet::Profile::Stats::EMPTY,
            curr_map[name]? || Garnet::Profile::Stats::EMPTY,
            threshold_pct: threshold,
          )
        end
        deltas.sort_by! { |delta| -delta.p95_delta }
      end

      private def self.compare_passes(baseline : Garnet::Profile::Summary, current : Garnet::Profile::Summary,
                                      threshold : Float64) : Tuple(Array(MetricDelta), Array(MetricDelta))
        base_map = baseline.passes.to_h { |pass| {pass.name, pass} }
        curr_map = current.passes.to_h { |pass| {pass.name, pass} }
        names = (base_map.keys | curr_map.keys).sort!
        cpu = [] of MetricDelta
        gpu = [] of MetricDelta
        names.each do |name|
          base_pass = base_map[name]?
          curr_pass = curr_map[name]?
          cpu << MetricDelta.from_stats(
            name,
            base_pass.try(&.cpu_milliseconds) || Garnet::Profile::Stats::EMPTY,
            curr_pass.try(&.cpu_milliseconds) || Garnet::Profile::Stats::EMPTY,
            threshold_pct: threshold,
          )
          if (b_gpu = base_pass.try(&.gpu_milliseconds)) && (c_gpu = curr_pass.try(&.gpu_milliseconds))
            gpu << MetricDelta.from_stats(name, b_gpu, c_gpu, threshold_pct: threshold)
          end
        end
        cpu.sort_by! { |delta| -delta.p95_delta }
        gpu.sort_by! { |delta| -delta.p95_delta }
        {cpu, gpu}
      end

      private def self.collect_regressions(
        frame_delta : MetricDelta,
        gpu_delta : MetricDelta?,
        gc_delta : MetricDelta,
        heap_delta : MetricDelta,
        systems : Array(MetricDelta),
        passes_cpu : Array(MetricDelta),
        passes_gpu : Array(MetricDelta),
      ) : Array(String)
        notes = [] of String
        append_regression(notes, "Frame p95", frame_delta, "ms")
        gpu_delta.try { |delta| append_regression(notes, "GPU p95", delta, "ms") }
        append_regression(notes, "GC pause p95", gc_delta, "ms")
        append_regression(notes, "Heap p95", heap_delta, "MB")
        systems.each { |delta| append_regression(notes, "System #{delta.name} p95", delta, "ms") }
        passes_cpu.each { |delta| append_regression(notes, "Pass #{delta.name} CPU p95", delta, "ms") }
        passes_gpu.each { |delta| append_regression(notes, "Pass #{delta.name} GPU p95", delta, "ms") }
        notes
      end

      private def self.append_regression(notes : Array(String), label : String, delta : MetricDelta, unit : String) : Nil
        return unless delta.regression
        notes << "#{label} regressed +#{delta.p95_delta.round(2)} #{unit} (+#{delta.percent_change.round(1)}%)"
      end
    end

    # A top contributing CPU span inside a detected frame hitch.
    record HitchSpan,
      name : String,
      phase : String,
      milliseconds : Float64,
      lane : String = "World",
      stack : Array(String) = [] of String,
      allocated_kb : Float64 = 0.0 do
      include JSON::Serializable
    end

    # A top contributing GPU pass inside a detected frame hitch.
    record HitchGpuPass,
      name : String,
      gpu_ms : Float64?,
      cpu_submit_ms : Float64,
      draws : Int32,
      instances : Int32,
      triangles : Int64,
      allocated_kb : Float64 = 0.0 do
      include JSON::Serializable
    end

    # A top heap allocator on a detected hitch frame.
    record HitchAllocator,
      name : String,
      lane : String,
      allocated_kb : Float64,
      milliseconds : Float64 do
      include JSON::Serializable
    end

    # Ranked slow frame with its root-cause spans, GPU passes, GC pauses,
    # memory/VRAM figures, unaccounted stall time, and markers.
    record HitchReport,
      frame : UInt32,
      interval_ms : Float64,
      work_ms : Float64,
      gc_pause_ms : Float64,
      gc_collections : UInt32,
      top_spans : Array(HitchSpan),
      markers : Array(String),
      root_cause : String,
      gpu_ms : Float64 = 0.0,
      unaccounted_ms : Float64 = 0.0,
      heap_mb : Float64 = 0.0,
      allocated_kb : Float64 = 0.0,
      vram_mb : Float64? = nil,
      top_gpu_passes : Array(HitchGpuPass) = [] of HitchGpuPass,
      top_allocators : Array(HitchAllocator) = [] of HitchAllocator do
      include JSON::Serializable
    end

    # Finds frames exceeding a duration threshold and ranks them slowest-first
    # with their top contributing CPU spans, GPU passes, GC pauses, memory,
    # and unaccounted stall / vsync time.
    module HitchAnalyzer
      def self.find_hitches(
        session : Garnet::Profile::Session,
        *,
        threshold_ms : Float64? = nil,
        limit : Int32 = 20,
        from_frame : UInt32? = nil,
        to_frame : UInt32? = nil,
      ) : Tuple(Float64, Array(HitchReport))
        frames = session.frames.select do |frame|
          (from_frame.nil? || frame.index >= from_frame) && (to_frame.nil? || frame.index <= to_frame)
        end
        intervals = frames.map { |frame| frame.interval_ns / 1e6 }
        p50 = Garnet::Profile::Stats.of(intervals.dup).p50
        threshold = threshold_ms || ::Math.max(p50 * 2.0, 1000.0 / 30.0)

        vram_by_frame = index_vram_mb(session)
        slow = frames.select { |frame| frame.interval_ns / 1e6 > threshold }
        slow.sort_by! { |frame| -frame.interval_ns }
        reports = slow.first(limit.clamp(1, 200)).map { |frame| build_report(session, frame, vram_by_frame[frame.index]?) }
        {threshold.round(3), reports}
      end

      private def self.index_vram_mb(session : Garnet::Profile::Session) : Hash(UInt32, Float64)
        result = {} of UInt32 => Float64
        session.counters.each do |counter|
          next unless session.name(counter.name) == "vram_bytes" && counter.value > 0.0
          result[counter.frame] = (counter.value / (1024.0 * 1024.0)).round(2)
        end
        result
      end

      private def self.build_report(session : Garnet::Profile::Session, frame : Garnet::Profile::FrameSample,
                                    vram_mb : Float64?) : HitchReport
        spans = session.systems.select(&.frame.==(frame.index)).map do |sample|
          HitchSpan.new(
            session.name(sample.name),
            Garnet::Profile.phase_name(sample.phase),
            (sample.duration_ns / 1e6).round(4),
            lane_display_name(sample.lane),
            session.stack_frames(sample.stack_id),
            (sample.allocated_bytes / 1024.0).round(2),
          )
        end
        spans.sort_by! { |span| -span.milliseconds }
        top = spans.first(5)
        top_allocs = spans.select(&.allocated_kb.>(0.0))
          .sort_by! { |span| -span.allocated_kb }
          .first(5)
          .map { |span| HitchAllocator.new(span.name, span.lane, span.allocated_kb, span.milliseconds) }

        passes = session.passes.select(&.frame.==(frame.index)).map do |pass|
          HitchGpuPass.new(
            session.name(pass.name),
            pass.gpu_ns >= 0 ? (pass.gpu_ns / 1e6).round(4) : nil,
            (pass.cpu_ns / 1e6).round(4),
            pass.draws,
            pass.instances,
            pass.triangles,
            (pass.allocated_bytes / 1024.0).round(2),
          )
        end
        passes.sort_by! { |pass| -(pass.gpu_ms || pass.cpu_submit_ms) }
        top_gpu = passes.first(5)
        gpu_ms = passes.compact_map(&.gpu_ms).sum.round(3)

        markers = session.markers.select(&.frame.==(frame.index)).map { |marker| session.name(marker.name) }
        interval_ms = (frame.interval_ns / 1e6).round(3)
        work_ms = (frame.work_ns / 1e6).round(3)
        gc_ms = (frame.gc_pause_ns / 1e6).round(3)
        active_ms = {work_ms, gpu_ms}.max
        unaccounted_ms = (interval_ms - active_ms - gc_ms).clamp(0.0, interval_ms).round(3)
        cause = infer_cause(interval_ms, work_ms, gpu_ms, gc_ms, unaccounted_ms, top, top_gpu, top_allocs, markers)
        HitchReport.new(
          frame.index,
          interval_ms,
          work_ms,
          gc_ms,
          frame.gc_collections,
          top,
          markers,
          cause,
          gpu_ms,
          unaccounted_ms,
          (frame.heap_bytes / (1024.0 * 1024.0)).round(2),
          (frame.allocated_bytes / 1024.0).round(2),
          vram_mb,
          top_gpu,
          top_allocs,
        )
      end

      private def self.lane_display_name(lane : UInt8) : String
        return "World" if lane == 0_u8
        return "Render (CPU)" if lane == RENDER_LANE
        return "Editor (Host/UI)" if lane == EDITOR_LANE
        "Job Worker #{lane - 1}"
      end

      private def self.infer_cause(interval_ms : Float64, work_ms : Float64, gpu_ms : Float64,
                                   gc_ms : Float64, unaccounted_ms : Float64, top : Array(HitchSpan),
                                   top_gpu : Array(HitchGpuPass), top_allocs : Array(HitchAllocator),
                                   markers : Array(String)) : String
        top_span = top.first?
        if gc_dominant?(gc_ms, top_span)
          if alloc = top_allocs.first?
            return "GC pause (#{gc_ms.round(2)} ms; top allocator: #{alloc.name} #{alloc.allocated_kb.round(1)} KB)"
          end
          return "GC pause (#{gc_ms.round(2)} ms)"
        end
        if gpu_cause = gpu_dominant_cause(interval_ms, work_ms, gpu_ms, top_gpu.first?)
          return gpu_cause
        end
        return "#{top_span.name} (#{top_span.milliseconds.round(2)} ms)" if top_span && top_span.milliseconds >= interval_ms * 0.25
        if unaccounted_ms >= interval_ms * 0.5 && unaccounted_ms >= 8.0
          return "Unaccounted stall / vsync / host wait (#{unaccounted_ms.round(2)} ms; CPU #{work_ms.round(2)} ms, GPU #{gpu_ms.round(2)} ms)"
        end
        return "#{top_span.name} (#{top_span.milliseconds.round(2)} ms)" if top_span
        return "Marker #{markers.first}" unless markers.empty?
        "Frame interval stall / vsync"
      end

      private def self.gc_dominant?(gc_ms : Float64, top_span : HitchSpan?) : Bool
        gc_ms > 0.0 && (top_span.nil? || gc_ms >= top_span.milliseconds)
      end

      private def self.gpu_dominant_cause(interval_ms : Float64, work_ms : Float64, gpu_ms : Float64,
                                          top_pass : HitchGpuPass?) : String?
        return unless top_pass && (pass_gpu = top_pass.gpu_ms)
        return unless gpu_ms > work_ms && gpu_ms >= interval_ms * 0.4
        "GPU pass #{top_pass.name} (#{pass_gpu.round(2)} ms; total GPU #{gpu_ms.round(2)} ms)"
      end
    end

    # A single draw submission inside a `.gframe` Frame Debugger capture.
    record DrawCall,
      index : Int32,
      pass : String,
      entity : String,
      material : String,
      pipeline : String,
      shader : String,
      textures : Array(String),
      uniforms : Hash(String, JSON::Any),
      vertices : Int32,
      triangles : Int64,
      instances : Int32,
      target_width : Int32,
      target_height : Int32,
      target_format : String,
      msaa : Int32,
      bounds : Array(Float32),
      color : Array(Float32) do
      include JSON::Serializable
    end

    # Pass summary inside a `.gframe` capture.
    record PassCapture,
      name : String,
      width : Int32,
      height : Int32,
      msaa : Int32,
      format : String,
      draw_start : Int32,
      draw_count : Int32,
      triangles : Int64,
      cpu_ms : Float64,
      gpu_ms : Float64? do
      include JSON::Serializable
    end

    # Result of stepping the Frame Debugger to draw `current_draw` (`1..N`).
    record StepState,
      current_draw : Int32,
      total_draws : Int32,
      highlighted : DrawCall?,
      visible : Array(DrawCall),
      hidden_count : Int32,
      active_pass : PassCapture?

    # Single-frame draw command capture (`.gframe` JSON) for the Frame Debugger.
    # Captures ordered draw submissions with pass, entity/material label,
    # pipeline/shader, bound textures, uniforms, geometry counts, and viewport
    # bounds, supporting stepping `1..N` ("draw N highlighted, earlier visible,
    # later hidden") and JSON save/load.
    class FrameCapture
      include JSON::Serializable

      VERSION = 1

      getter version : Int32 = VERSION
      getter frame : UInt64
      getter backend : String
      getter timestamp : String
      getter passes : Array(PassCapture)
      getter draws : Array(DrawCall)

      def initialize(@frame : UInt64, @backend : String, @passes : Array(PassCapture), @draws : Array(DrawCall),
                     @timestamp : String = Time.utc.to_rfc3339, @version : Int32 = VERSION)
      end

      def self.read(path : String) : FrameCapture
        from_json(File.read(path))
      end

      def write(path : String) : String
        dir = File.dirname(path)
        Dir.mkdir_p(dir) unless dir.empty? || dir == "."
        Editor.write_atomic(path) { |file| file << to_pretty_json << '\n' }
        path
      end

      def to_json_any : JSON::Any
        JSON.parse(to_json)
      end

      # Returns replay visibility state at 1-based draw *draw_number*.
      def step_state(draw_number : Int32) : StepState
        total = @draws.size
        return StepState.new(0, 0, nil, [] of DrawCall, 0, nil) if total == 0
        clamped = draw_number.clamp(1, total)
        highlighted = @draws[clamped - 1]
        visible = clamped > 1 ? @draws[0, clamped - 1] : [] of DrawCall
        pass = @passes.find { |entry| entry.name == highlighted.pass }
        StepState.new(clamped, total, highlighted, visible, total - clamped, pass)
      end

      MAX_CAPTURED_DRAWS_PER_PASS = 256

      # Captures the current rendered frame from *workspace*, combining
      # `FrameProfiler#latest` render passes with the real `Draw3D` list from
      # `WorkshopViewport#scene_view` (falling back to scene document nodes when
      # no viewport has painted yet).
      def self.capture(workspace : Workspace, frame_override : UInt64? = nil) : FrameCapture
        dump = workspace.frame_profiler.try(&.latest)
        frame_num = frame_override || dump.try(&.frame) || 1_u64
        backend = dump.try(&.backend) || "preview"
        scene_view = workspace.viewport.scene_view
        real_draws = scene_view.try(&.draws) || [] of Tuple(String, Garnet::Graphics::Draw3D)
        passes = [] of PassCapture
        draws = [] of DrawCall
        draw_index = 1

        raw_passes = dump && !dump.passes.empty? ? dump.passes : [default_pass(real_draws.empty? ? workspace.document.nodes.size : real_draws.size)]
        raw_passes.each do |pass|
          start_idx = draw_index
          captured = capture_pass_draws(workspace, pass, scene_view, real_draws, draw_index)
          draws.concat(captured)
          draw_index += captured.size
          passes << PassCapture.new(
            pass.name, pass.width, pass.height, pass.msaa, pass.format,
            start_idx, captured.size, pass.triangles, pass.cpu_milliseconds.round(4),
            pass.gpu_milliseconds.try(&.round(4))
          )
        end
        new(frame_num, backend, passes, draws)
      end

      private def self.capture_pass_draws(
        workspace : Workspace,
        pass : Garnet::Graphics::RenderPassDump,
        scene_view : WorkshopViewport::SceneView?,
        real_draws : Array(Tuple(String, Garnet::Graphics::Draw3D)),
        start_index : Int32,
      ) : Array(DrawCall)
        lower = pass.name.downcase
        if lower == "2d" || lower.starts_with?("2d")
          return [build_2d_summary_draw(start_index, pass)]
        end
        unless real_draws.empty?
          filtered = filter_real_draws(lower, real_draws)
          unless filtered.empty?
            return build_real_draw_calls(workspace, pass, scene_view, filtered, start_index)
          end
        end
        entities = collect_scene_entities(workspace)
        count = {pass.draws, 1}.max.clamp(1, MAX_CAPTURED_DRAWS_PER_PASS)
        tris_per = {pass.triangles // count, 12_i64}.max
        Array(DrawCall).new(count) do |slot|
          entity_label, material_label, textures = entities[slot % entities.size]
          build_draw_call(start_index + slot, pass, slot, entity_label, material_label, textures, tris_per)
        end
      end

      private def self.filter_real_draws(pass_lower : String,
                                         real_draws : Array(Tuple(String, Garnet::Graphics::Draw3D))) : Array(Tuple(String, Garnet::Graphics::Draw3D))
        if pass_lower.includes?("shadow") || pass_lower.includes?("depth")
          real_draws.select { |(_, draw)| draw.material.casts_shadow? }
        elsif pass_lower.includes?("reflection")
          real_draws.select { |(_, draw)| !draw.material.receives_planar_reflection? && !draw.material.alpha.translucent? }
        else
          real_draws
        end
      end

      private def self.build_real_draw_calls(
        workspace : Workspace,
        pass : Garnet::Graphics::RenderPassDump,
        scene_view : WorkshopViewport::SceneView?,
        filtered : Array(Tuple(String, Garnet::Graphics::Draw3D)),
        start_index : Int32,
      ) : Array(DrawCall)
        doc = workspace.document
        is_shadow = pass.name.downcase.includes?("shadow") || pass.name.downcase.includes?("depth")
        proj = scene_view.try(&.projection)
        limit = {filtered.size, MAX_CAPTURED_DRAWS_PER_PASS}.min
        Array(DrawCall).new(limit) do |slot|
          node_id, draw = filtered[slot]
          index = start_index + slot
          mat = draw.material
          tris = (draw.mesh.indices.size // 3).to_i64
          verts = draw.mesh.positions.size // 3
          label = doc.nodes.find(&.id.==(node_id)).try(&.name.presence) || node_id
          mat_label = describe_material(mat, is_shadow)
          textures = describe_textures(mat)
          bounds = project_draw_bounds(proj, draw, pass, index)
          uniforms = {
            "u_pass"         => JSON::Any.new(pass.name),
            "u_entity_id"    => JSON::Any.new(node_id),
            "u_alpha"        => JSON::Any.new(mat.alpha.to_s.downcase),
            "u_double_sided" => JSON::Any.new(mat.double_sided?),
            "u_unlit"        => JSON::Any.new(mat.unlit?),
            "u_skinned"      => JSON::Any.new(!draw.skin.nil?),
            "u_msaa"         => JSON::Any.new(pass.msaa.to_i64),
          }
          DrawCall.new(
            index: index,
            pass: pass.name,
            entity: label,
            material: mat_label,
            pipeline: is_shadow ? "mesh3d_depth" : "mesh3d_#{mat.alpha.to_s.downcase}_#{pass.msaa}x",
            shader: is_shadow ? "mesh3d.slang (depth)" : (mat.program ? "custom_fragment" : "mesh3d.slang"),
            textures: textures,
            uniforms: uniforms,
            vertices: verts,
            triangles: tris,
            instances: 1,
            target_width: pass.width > 0 ? pass.width : 1280,
            target_height: pass.height > 0 ? pass.height : 720,
            target_format: pass.format,
            msaa: pass.msaa,
            bounds: bounds,
            color: DRAW_PALETTE[index % DRAW_PALETTE.size],
          )
        end
      end

      private def self.build_2d_summary_draw(index : Int32, pass : Garnet::Graphics::RenderPassDump) : DrawCall
        DrawCall.new(
          index: index,
          pass: pass.name,
          entity: "UI & 2D Composite (#{pass.draws} draws)",
          material: "draw2d",
          pipeline: "draw2d_#{pass.msaa}x",
          shader: "draw2d.slang",
          textures: ["ui_atlas"],
          uniforms: {
            "u_pass"  => JSON::Any.new(pass.name),
            "u_draws" => JSON::Any.new(pass.draws.to_i64),
            "u_msaa"  => JSON::Any.new(pass.msaa.to_i64),
          },
          vertices: (pass.triangles * 3).clamp(0_i64, Int32::MAX.to_i64).to_i32,
          triangles: pass.triangles,
          instances: {pass.instances, 1}.max,
          target_width: pass.width > 0 ? pass.width : 1280,
          target_height: pass.height > 0 ? pass.height : 720,
          target_format: pass.format,
          msaa: pass.msaa,
          bounds: [0.02_f32, 0.02_f32, 0.96_f32, 0.96_f32],
          color: DRAW_PALETTE[0],
        )
      end

      private def self.describe_material(mat : Garnet::Graphics::Material3D, is_shadow : Bool) : String
        return mat.alpha.cutout? ? "depth (cutout)" : "depth (opaque)" if is_shadow
        parts = [mat.unlit? ? "unlit" : "pbr", mat.alpha.to_s.downcase]
        parts << "custom" if mat.program
        parts << "refl" if mat.receives_planar_reflection?
        parts.join(" · ")
      end

      private def self.describe_textures(mat : Garnet::Graphics::Material3D) : Array(String)
        list = [] of String
        if tex = mat.texture
          list << "base (#{tex.width}x#{tex.height})"
        end
        %w[metallic_roughness normal occlusion emissive].each_with_index do |slot, idx|
          if map = mat.physical_maps[idx]
            list << "#{slot} (#{map.texture.width}x#{map.texture.height})"
          end
        end
        if lm = mat.lightmap
          list << "lightmap (#{lm.texture.width}x#{lm.texture.height})"
        end
        list << "white" if list.empty?
        list
      end

      private def self.project_draw_bounds(
        proj : Garnet::Graphics::ViewportProjection?,
        draw : Garnet::Graphics::Draw3D,
        pass : Garnet::Graphics::RenderPassDump,
        index : Int32,
      ) : Array(Float32)
        if proj && pass.width > 0 && pass.height > 0
          pos = Garnet::Math::Vec3.new(draw.transform[0, 3], draw.transform[1, 3], draw.transform[2, 3])
          if pt = proj.project(pos)
            nx = (pt[0] / pass.width.to_f32).clamp(0.04_f32, 0.86_f32)
            ny = (pt[1] / pass.height.to_f32).clamp(0.04_f32, 0.82_f32)
            return [nx - 0.03_f32, ny - 0.03_f32, 0.10_f32, 0.10_f32]
          end
        end
        col = (index - 1) % 4
        row = ((index - 1) // 4) % 3
        [(0.06_f32 + col * 0.23_f32).clamp(0.02_f32, 0.78_f32),
         (0.08_f32 + row * 0.28_f32).clamp(0.04_f32, 0.72_f32), 0.19_f32, 0.22_f32]
      end

      private def self.default_pass(entity_count : Int32) : Garnet::Graphics::RenderPassDump
        draws = {entity_count, 1}.max
        Garnet::Graphics::RenderPassDump.new("scene", 1280, 720, 4, "rgba16f", draws, draws, draws.to_i64 * 120, 1.2, nil)
      end

      private def self.collect_scene_entities(workspace : Workspace) : Array(Tuple(String, String, Array(String)))
        list = [] of Tuple(String, String, Array(String))
        doc = workspace.document
        root_id = doc.nodes.first?.try(&.id)
        doc.nodes.each do |node|
          next if node.id == root_id
          types = doc.component_types(node.id)
          mat = node_prop(doc, node.id, types, "garnet.material3d", "material") ||
                node_prop(doc, node.id, types, "garnet.mesh3d", "material") ||
                "standard.pbr"
          tex = node_prop(doc, node.id, types, "garnet.sprite", "texture") ||
                node_prop(doc, node.id, types, "garnet.material3d", "albedo")
          textures = tex ? [tex] : ["default_albedo"]
          list << {node.name.presence || node.id, mat, textures}
        end
        list << {"scene.root", "standard.pbr", ["default_albedo"]} if list.empty?
        list
      end

      private def self.node_prop(doc : SceneData::Document, node_id : String, types : Array(String),
                                 component : String, key : String) : String?
        return unless types.includes?(component)
        doc.property?(node_id, component, key).try(&.as_s?)
      end

      private def self.build_draw_call(
        index : Int32,
        pass : Garnet::Graphics::RenderPassDump,
        slot : Int32,
        entity : String,
        material : String,
        textures : Array(String),
        triangles : Int64,
      ) : DrawCall
        is_shadow = pass.name.downcase.includes?("shadow") || pass.name.downcase.includes?("depth")
        pipeline = is_shadow ? "depth_only_pbr" : "forward_pbr_#{pass.msaa}x"
        shader = is_shadow ? "shaders/shadow_depth.wgsl" : "shaders/pbr_standard.wgsl"
        cols = 4
        col = (index - 1) % cols
        row = ((index - 1) // cols) % 3
        bx = (0.06_f32 + col * 0.23_f32).clamp(0.02_f32, 0.78_f32)
        by = (0.08_f32 + row * 0.28_f32).clamp(0.04_f32, 0.72_f32)
        hue_idx = index % 6
        color = DRAW_PALETTE[hue_idx]
        uniforms = {
          "u_pass"      => JSON::Any.new(pass.name),
          "u_material"  => JSON::Any.new(material),
          "u_draw_slot" => JSON::Any.new(slot.to_i64),
          "u_msaa"      => JSON::Any.new(pass.msaa.to_i64),
        }
        DrawCall.new(
          index: index,
          pass: pass.name,
          entity: entity,
          material: material,
          pipeline: pipeline,
          shader: shader,
          textures: textures,
          uniforms: uniforms,
          vertices: (triangles * 3).clamp(3_i64, Int32::MAX.to_i64).to_i32,
          triangles: triangles,
          instances: {pass.instances // {pass.draws, 1}.max, 1}.max,
          target_width: pass.width > 0 ? pass.width : 1280,
          target_height: pass.height > 0 ? pass.height : 720,
          target_format: pass.format,
          msaa: pass.msaa,
          bounds: [bx, by, 0.19_f32, 0.22_f32],
          color: color,
        )
      end

      DRAW_PALETTE = [
        [0.32_f32, 0.62_f32, 0.94_f32, 1.0_f32],
        [0.36_f32, 0.78_f32, 0.54_f32, 1.0_f32],
        [0.92_f32, 0.64_f32, 0.28_f32, 1.0_f32],
        [0.72_f32, 0.48_f32, 0.90_f32, 1.0_f32],
        [0.32_f32, 0.76_f32, 0.84_f32, 1.0_f32],
        [0.88_f32, 0.42_f32, 0.46_f32, 1.0_f32],
      ]
    end

    # Exports a `Garnet::Profile::Session` (either loaded `.gprof` or live
    # ring buffer) plus optional `FrameDump` metadata and frame screenshots to
    # Chrome/Perfetto JSON (`traceEvents` + counters + `Screenshot` snapshots).
    module PerfettoExporter
      GPU_TID = 2

      def self.to_json(
        session : Garnet::Profile::Session,
        frame_dump : JSON::Any? = nil,
        *,
        frame_snapshots : Hash(UInt32, String)? = nil,
      ) : String
        raw = String.build { |io| session.write_trace(io) }
        parsed = JSON.parse(raw).as_h
        events = parsed["traceEvents"].as_a
        append_gpu_events(events, session)
        append_counter_events(events, session)
        if snaps = frame_snapshots
          append_screenshot_events(events, session, snaps) unless snaps.empty?
        end
        parsed["displayTimeUnit"] = JSON::Any.new("ms")
        parsed["garnetMeta"] = JSON::Any.new(session.meta)
        parsed["garnetFrameDump"] = frame_dump if frame_dump
        JSON::Any.new(parsed).to_pretty_json + "\n"
      end

      def self.write(
        path : String,
        session : Garnet::Profile::Session,
        frame_dump : JSON::Any? = nil,
        *,
        frame_snapshots : Hash(UInt32, String)? = nil,
      ) : String
        dir = File.dirname(path)
        Dir.mkdir_p(dir) unless dir.empty? || dir == "."
        content = to_json(session, frame_dump, frame_snapshots: frame_snapshots)
        Editor.write_atomic(path) { |file| file << content }
        path
      end

      private def self.append_gpu_events(events : Array(JSON::Any), session : Garnet::Profile::Session) : Nil
        starts = session.frames.to_h { |frame| {frame.index, frame.start_ns} }
        cursors = Hash(UInt32, Int64).new { |hash, frame| hash[frame] = starts[frame]? || 0_i64 }
        added_gpu = false
        session.passes.each do |pass|
          next unless pass.gpu_ns >= 0
          added_gpu = true
          ts = pass.gpu_start_ns != Garnet::Profile::NO_START ? pass.gpu_start_ns : cursors[pass.frame]
          cursors[pass.frame] = {cursors[pass.frame], ts + pass.gpu_ns}.max
          events << JSON.parse({
            name: session.name(pass.name),
            cat:  "gpu",
            ph:   "X",
            pid:  1,
            tid:  GPU_TID,
            ts:   ts / 1000.0,
            dur:  pass.gpu_ns / 1000.0,
            args: {draws: pass.draws, instances: pass.instances, triangles: pass.triangles},
          }.to_json)
        end
        if added_gpu
          events << JSON.parse({name: "thread_name", ph: "M", pid: 1, tid: GPU_TID, args: {name: "GPU"}}.to_json)
        end
      end

      private def self.append_counter_events(events : Array(JSON::Any), session : Garnet::Profile::Session) : Nil
        vram_by_frame = {} of UInt32 => Float64
        session.counters.each do |counter|
          next unless session.name(counter.name) == "vram_bytes"
          vram_by_frame[counter.frame] = counter.value if counter.value > 0.0
        end

        session.frames.each do |frame|
          ts = frame.start_ns / 1000.0
          events << JSON.parse({
            name: "Frame Time (ms)",
            cat:  "garnet.counters",
            ph:   "C",
            pid:  1,
            ts:   ts,
            args: {
              interval_ms: (frame.interval_ns / 1e6).round(3),
              work_ms:     (frame.work_ns / 1e6).round(3),
            },
          }.to_json)
          if frame.heap_bytes > 0
            events << JSON.parse({
              name: "Heap (MB)",
              cat:  "garnet.counters",
              ph:   "C",
              pid:  1,
              ts:   ts,
              args: {heap_mb: (frame.heap_bytes / (1024.0 * 1024.0)).round(3)},
            }.to_json)
          end
          if vram = vram_by_frame[frame.index]?
            events << JSON.parse({
              name: "VRAM (MB)",
              cat:  "garnet.counters",
              ph:   "C",
              pid:  1,
              ts:   ts,
              args: {vram_mb: (vram / (1024.0 * 1024.0)).round(3)},
            }.to_json)
          end
        end
      end

      private def self.append_screenshot_events(
        events : Array(JSON::Any),
        session : Garnet::Profile::Session,
        frame_snapshots : Hash(UInt32, String),
      ) : Nil
        starts = session.frames.to_h { |frame| {frame.index, frame.start_ns} }
        frame_snapshots.keys.sort!.each do |frame_idx|
          snap_path = frame_snapshots[frame_idx]
          next unless File.file?(snap_path)
          ts = (starts[frame_idx]? || 0_i64) / 1000.0
          raw_bytes = if RawFrameSnapshot.raw_file?(snap_path)
                        RawFrameSnapshot.to_png_bytes(snap_path)
                      else
                        File.read(snap_path).to_slice
                      end
          next unless raw_bytes
          encoded = Base64.strict_encode(raw_bytes)
          events << JSON.parse({
            name: "Screenshot",
            cat:  "disabled-by-default-devtools.screenshot",
            ph:   "O",
            id:   "0x1",
            pid:  1,
            tid:  0,
            ts:   ts,
            args: {snapshot: encoded, frame: frame_idx},
          }.to_json)
        rescue IO::Error
          next
        end
      end
    end

    # Resident asset memory breakdown by asset kind and texture format.
    record AssetKindMemory, kind : String, count : Int32, bytes : Int64 do
      def megabytes : Float64
        (bytes / (1024.0 * 1024.0)).round(3)
      end
    end

    record TextureFormatMemory, format : String, count : Int32, bytes : Int64 do
      def megabytes : Float64
        (bytes / (1024.0 * 1024.0)).round(3)
      end
    end

    record ResidentMemorySummary,
      total_bytes : Int64,
      texture_bytes : Int64,
      by_kind : Array(AssetKindMemory),
      by_texture_format : Array(TextureFormatMemory) do
      def total_mb : Float64
        (total_bytes / (1024.0 * 1024.0)).round(3)
      end

      def texture_mb : Float64
        (texture_bytes / (1024.0 * 1024.0)).round(3)
      end

      def self.from_database(database : Content::AssetDatabase?) : self
        return new(0_i64, 0_i64, [] of AssetKindMemory, [] of TextureFormatMemory) unless database
        kind_counts = Hash(String, Int32).new(0)
        kind_bytes = Hash(String, Int64).new(0_i64)
        tex_counts = Hash(String, Int32).new(0)
        tex_bytes = Hash(String, Int64).new(0_i64)
        total = 0_i64
        total_tex = 0_i64

        database.entries.each do |entry|
          full = File.join(database.root, entry.path)
          size = File.file?(full) ? File.size(full).to_i64 : 0_i64
          kind_counts[entry.kind] += 1
          kind_bytes[entry.kind] += size
          total += size
          if entry.kind == "texture"
            fmt = texture_format_for(database, entry)
            tex_counts[fmt] += 1
            tex_bytes[fmt] += size
            total_tex += size
          end
        end

        by_kind = kind_bytes.keys.map { |kind| AssetKindMemory.new(kind, kind_counts[kind], kind_bytes[kind]) }
        by_kind.sort_by! { |item| -item.bytes }
        by_tex = tex_bytes.keys.map { |fmt| TextureFormatMemory.new(fmt, tex_counts[fmt], tex_bytes[fmt]) }
        by_tex.sort_by! { |item| -item.bytes }
        new(total, total_tex, by_kind, by_tex)
      end

      private def self.texture_format_for(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : String
        settings = database.settings(entry.reference).as_h?
        settings.try(&.["format"]?).try(&.as_s?) ||
          settings.try(&.["compression"]?).try(&.as_s?) ||
          File.extname(entry.path).lchop('.').downcase.presence ||
          "rgba8"
      rescue Content::AssetError
        "rgba8"
      end
    end
  end

  alias LiveProfileRecorder = Profiler::LiveProfileRecorder
  alias ProfileComparison = Profiler::ProfileComparison
end
