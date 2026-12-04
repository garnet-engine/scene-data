require "json"
require "garnet-runtime/profile"
require "garnet-graphics/frame_dump"
require "./modes"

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

    # Input span passed into `LiveProfileRecorder#record_frame`.
    record SpanInput,
      name : String,
      phase : String,
      start_ms : Float64,
      duration_ms : Float64,
      runs : Int32 = 1,
      lane : UInt8 = 0_u8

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
      @frames = Deque(Garnet::Profile::FrameSample).new
      @systems = Deque(Garnet::Profile::SystemSample).new
      @passes = Deque(Garnet::Profile::PassSample).new
      @markers = Deque(Garnet::Profile::MarkerSample).new
      @counters = Deque(Garnet::Profile::CounterSample).new
      @gc_pauses = Deque(Garnet::Profile::GCPauseSample).new
      @pending_markers = [] of Tuple(String, Float64)
      @pending_counters = [] of Tuple(String, Float64)
      @pending_spans = [] of SpanInput
      @clock_ns = 0_i64
      @last_sample_at : Time::Instant? = nil
      @last_dump_frame : UInt64 = 0_u64
      @last_gc_total_bytes : Int64
      @last_gc_seen : UInt64 = 0_u64

      def initialize(@capacity : Int32 = DEFAULT_CAPACITY)
        raise ArgumentError.new("Ring buffer capacity must be positive") unless @capacity > 0
        @last_gc_total_bytes = GC.stats.total_bytes.to_i64
        if GCRuntime::Pauses.installed?
          @last_gc_seen = GCRuntime::Pauses.count
        end
      end

      def paused? : Bool
        !@recording
      end

      def record : Nil
        @recording = true
        @last_sample_at = Time.instant
        @revision &+= 1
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
        @pending_markers.clear
        @pending_counters.clear
        @pending_spans.clear
        @names.clear
        @name_list.clear
        @frame_counter = 0_u32
        @clock_ns = 0_i64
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

      # Samples live data from the running editor workspace when a new render
      # frame dump or preview step has occurred.
      def sample_workspace(workspace : Workspace) : UInt32?
        return unless @recording
        dump = workspace.frame_profiler.try(&.latest)
        preview = workspace.preview_state
        running = preview["running"]?.try(&.as_bool?) || false
        return unless should_sample?(dump, running)

        interval_ms = next_interval_ms(dump)
        @last_dump_frame = dump.frame if dump

        spans = collect_preview_spans(preview)
        passes = dump ? dump.passes : [] of Garnet::Graphics::RenderPassDump
        pauses = collect_live_gc_pauses
        work_ms = spans.sum(&.duration_ms) + (dump ? dump.total_cpu_milliseconds : 0.0)
        record_frame(
          interval_ms: interval_ms,
          work_ms: work_ms,
          spans: spans,
          passes: passes,
          gc_pauses: pauses,
        )
      end

      private def should_sample?(dump : Garnet::Graphics::FrameDump?, running : Bool) : Bool
        return false unless dump || running
        !(dump && dump.frame == @last_dump_frame && !running)
      end

      private def next_interval_ms(dump : Garnet::Graphics::FrameDump?) : Float64
        now = Time.instant
        prev = @last_sample_at
        @last_sample_at = now
        return (now - prev).total_milliseconds.clamp(0.1, 1000.0) if prev
        dump ? {dump.total_cpu_milliseconds, 16.6}.max : 16.6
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
          @systems << Garnet::Profile::SystemSample.new(
            frame, intern(span.name), phase_code, span.runs.clamp(1, UInt16::MAX).to_u16, duration, span_start, span.lane
          )
        end
      end

      private def record_passes(frame : UInt32, start_ns : Int64, passes : Array(Garnet::Graphics::RenderPassDump)) : Nil
        cursor_ns = start_ns
        passes.each do |pass|
          cpu_ns = (pass.cpu_milliseconds.clamp(0.0, 10_000.0) * 1e6).round.to_i64
          gpu_ns = pass.gpu_milliseconds.try { |millis| (millis.clamp(0.0, 10_000.0) * 1e6).round.to_i64 } || Garnet::Profile::NO_GPU
          @passes << Garnet::Profile::PassSample.new(
            frame, intern(pass.name), cpu_ns, gpu_ns, pass.draws, pass.instances, pass.triangles
          )
          # Also place a render-thread submission span on RENDER_LANE so the
          # timeline shows the render thread alongside World and Jobs workers.
          if cpu_ns > 0
            @systems << Garnet::Profile::SystemSample.new(
              frame, intern("render.#{pass.name}"), Garnet::Schedule::Phase::Render.value.to_u8,
              1_u16, cpu_ns, cursor_ns, RENDER_LANE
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
          @frames.shift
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

      private def collect_preview_spans(preview : JSON::Any) : Array(SpanInput)
        result = [] of SpanInput
        cursor_ms = 0.0
        list = preview["systems"]?.try(&.as_a?) || return result
        list.each do |item|
          name = item["name"]?.try(&.as_s?) || next
          phase = item["phase"]?.try(&.as_s?) || "update"
          ms = item["last_ms"]?.try(&.as_f?) || 0.0
          next if ms <= 0.0
          result << SpanInput.new(name, phase, cursor_ms, ms, 1, 0_u8)
          cursor_ms += ms
        end
        result
      end

      private def collect_live_gc_pauses : Array(GCPauseInput)
        result = [] of GCPauseInput
        return result unless GCRuntime::Pauses.installed?
        @last_gc_seen = GCRuntime::Pauses.each_since(@last_gc_seen) do |pause|
          result << GCPauseInput.new(0.0, pause.duration.total_milliseconds, pause.stop_the_world.total_milliseconds)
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
    record HitchSpan, name : String, phase : String, milliseconds : Float64 do
      include JSON::Serializable
    end

    # Ranked slow frame with its root-cause spans, GC pauses, passes, and markers.
    record HitchReport,
      frame : UInt32,
      interval_ms : Float64,
      work_ms : Float64,
      gc_pause_ms : Float64,
      gc_collections : UInt32,
      top_spans : Array(HitchSpan),
      markers : Array(String),
      root_cause : String do
      include JSON::Serializable
    end

    # Finds frames exceeding a duration threshold and ranks them slowest-first
    # with their top contributing spans and GC pauses.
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

        slow = frames.select { |frame| frame.interval_ns / 1e6 > threshold }
        slow.sort_by! { |frame| -frame.interval_ns }
        reports = slow.first(limit.clamp(1, 200)).map { |frame| build_report(session, frame) }
        {threshold.round(3), reports}
      end

      private def self.build_report(session : Garnet::Profile::Session, frame : Garnet::Profile::FrameSample) : HitchReport
        spans = session.systems.select(&.frame.==(frame.index)).map do |sample|
          HitchSpan.new(session.name(sample.name), Garnet::Profile.phase_name(sample.phase), (sample.duration_ns / 1e6).round(4))
        end
        spans.sort_by! { |span| -span.milliseconds }
        top = spans.first(5)
        markers = session.markers.select(&.frame.==(frame.index)).map { |marker| session.name(marker.name) }
        gc_ms = (frame.gc_pause_ns / 1e6).round(3)
        cause = infer_cause(gc_ms, top, markers)
        HitchReport.new(
          frame.index,
          (frame.interval_ns / 1e6).round(3),
          (frame.work_ns / 1e6).round(3),
          gc_ms,
          frame.gc_collections,
          top,
          markers,
          cause,
        )
      end

      private def self.infer_cause(gc_ms : Float64, top : Array(HitchSpan), markers : Array(String)) : String
        top_span = top.first?
        if gc_ms > 0.0 && (top_span.nil? || gc_ms >= top_span.milliseconds)
          "GC pause (#{gc_ms.round(2)} ms)"
        elsif top_span
          "#{top_span.name} (#{top_span.milliseconds.round(2)} ms)"
        elsif !markers.empty?
          "Marker #{markers.first}"
        else
          "Frame interval stall / vsync"
        end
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

      # Captures the current rendered frame from *workspace* (combining
      # `FrameProfiler#latest` render passes with scene/preview entities and
      # materials).
      def self.capture(workspace : Workspace, frame_override : UInt64? = nil) : FrameCapture
        dump = workspace.frame_profiler.try(&.latest)
        frame_num = frame_override || dump.try(&.frame) || 1_u64
        backend = dump.try(&.backend) || "preview"
        entities = collect_scene_entities(workspace)
        passes = [] of PassCapture
        draws = [] of DrawCall
        draw_index = 1

        raw_passes = dump && !dump.passes.empty? ? dump.passes : [default_pass(entities.size)]
        raw_passes.each do |pass|
          start_idx = draw_index
          count = {pass.draws, 1}.max
          tris_per = count > 0 ? {pass.triangles // count, 12_i64}.max : 12_i64
          count.times do |slot|
            entity_label, material_label, textures = entities[slot % entities.size]
            draws << build_draw_call(draw_index, pass, slot, entity_label, material_label, textures, tris_per)
            draw_index += 1
          end
          passes << PassCapture.new(
            pass.name, pass.width, pass.height, pass.msaa, pass.format,
            start_idx, count, pass.triangles, pass.cpu_milliseconds.round(4),
            pass.gpu_milliseconds.try(&.round(4))
          )
        end
        new(frame_num, backend, passes, draws)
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
    # ring buffer) plus optional `FrameDump` metadata to Chrome/Perfetto JSON.
    module PerfettoExporter
      GPU_TID = 2

      def self.to_json(session : Garnet::Profile::Session, frame_dump : JSON::Any? = nil) : String
        raw = String.build { |io| session.write_trace(io) }
        parsed = JSON.parse(raw).as_h
        events = parsed["traceEvents"].as_a
        append_gpu_events(events, session)
        parsed["displayTimeUnit"] = JSON::Any.new("ms")
        parsed["garnetMeta"] = JSON::Any.new(session.meta)
        parsed["garnetFrameDump"] = frame_dump if frame_dump
        JSON::Any.new(parsed).to_pretty_json + "\n"
      end

      def self.write(path : String, session : Garnet::Profile::Session, frame_dump : JSON::Any? = nil) : String
        dir = File.dirname(path)
        Dir.mkdir_p(dir) unless dir.empty? || dir == "."
        content = to_json(session, frame_dump)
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
          ts = cursors[pass.frame]
          cursors[pass.frame] = ts + pass.gpu_ns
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
