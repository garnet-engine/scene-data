require "json"
require "./profiler_model"
require "./profiler_audio"
require "./profiler_tree"

module Garnet::Editor::Profiler
  # Reuse the timeline's start times (including estimates for v1 recordings)
  # and pass indices, so an agent can query exactly what the user selected.
  record SpanQuery, kind : Symbol, lane_id : String, sample : Garnet::Profile::TimelineSpan | Garnet::Profile::TimelinePass,
    pass_index : Int32? = nil do
    def phase : String
      @sample.as?(Garnet::Profile::TimelineSpan).try(&.phase) || "gpu"
    end

    def stack : Array(String)
      @sample.as?(Garnet::Profile::TimelineSpan).try(&.stack) || [] of String
    end

    def start_ms : Float64?
      span = @sample
      span.is_a?(Garnet::Profile::TimelineSpan) ? span.start_ms : span.gpu_start_ms
    end

    def details
      span = @sample
      if span.is_a?(Garnet::Profile::TimelineSpan)
        {kind: kind, lane_id: lane_id, name: span.name, phase: span.phase, start_ms: span.start_ms,
         milliseconds: span.milliseconds, runs: span.runs, stack: span.stack, allocated_kb: span.allocated_kb}
      else
        {kind: kind, lane_id: lane_id, name: span.name, pass_index: pass_index, start_ms: span.gpu_start_ms,
         milliseconds: span.gpu_ms, cpu_ms: span.cpu_ms, draws: span.draws, instances: span.instances,
         triangles: span.triangles, allocated_kb: span.allocated_kb}
      end
    end

    def timing(timeline : Garnet::Profile::Timeline) : JSON::Any?
      return if kind.in?(:gpu, :marker)
      span = @sample.as(Garnet::Profile::TimelineSpan)
      SpanQuery.timing(timeline, lane_id, span.name, span.phase, span.start_ms, span.milliseconds, render: kind == :render, pass_index: pass_index)
    end

    # Compare with other observations of the same timer. A pass can occur
    # several times per frame, and untimed GPU passes are not zero samples.
    def self.recording_ms(session : Garnet::Profile::Session, name : String, phase : String, kind : Symbol, *, group = false) : Garnet::Profile::Stats?
      return if group
      case kind
      when :marker, :frames, :custom
        return
      when :gc
        values = session.gc_pauses.map(&.duration_ns./(1e6))
      when :render, :gpu
        label = kind == :render ? name.lchop("render.") : name
        values = session.passes.compact_map do |pass|
          next unless session.name(pass.name) == label
          duration = kind == :gpu ? pass.gpu_ns : pass.cpu_ns
          duration / 1e6 if duration >= 0
        end
      else
        values = session.systems.compact_map do |sample|
          next unless session.name(sample.name) == name && Garnet::Profile.phase_name(sample.phase) == phase
          sample.duration_ns / 1e6
        end
      end
      Garnet::Profile::Stats.of(values) unless values.empty?
    end

    # LiveProfileRecorder lays out render submissions back to back. Match
    # by ordinal as the same pass may recur with identical name and cost.
    # Standalone synthesized bars instead index the nonzero CPU passes.
    private def self.render_timing(timeline, spans, selected, name, pass_index)
      ordinal = pass_index || spans.index(selected)
      if ordinal
        indices = timeline.passes.each_index.select do |index|
          pass = timeline.passes[index]
          pass.cpu_ms > 0 || (!pass_index && pass.allocated_kb > 0)
        end.to_a
        if index = indices[ordinal]?
          pass = timeline.passes[index]
          if name == "render.#{pass.name}" && (pass_index || pass.cpu_ms == selected.try(&.milliseconds))
            details = JSON.parse(pass.to_json)
            details.as_h["index"] = JSON::Any.new(index.to_i64)
          end
        end
      end
      JSON.parse({work_ms: timeline.work_ms, interval_ms: timeline.interval_ms, estimated: true, pass: details,
                  allocated_kb: selected.try(&.allocated_kb), basis: "The CPU lane packs submissions in order. Its offsets are synthetic. CPU times may include nested passes. Only gpu_ms measures device time."}.to_json)
    end

    # Containment in one lane is temporal evidence only. Catch-up systems
    # sum their runs, and old captures can have estimated positions.
    def self.timing(timeline : Garnet::Profile::Timeline, lane_id : String, name : String, phase : String,
                    start : Float64, duration : Float64, *, group = false, render = false, pass_index : Int32? = nil) : JSON::Any
      spans = timeline.lanes.find { |lane| lane.lane.to_s == lane_id }.try(&.spans) || [] of Garnet::Profile::TimelineSpan
      selected = spans.find do |span|
        span.name == name && span.phase == phase && span.start_ms == start && span.milliseconds == duration
      end
      return render_timing(timeline, spans, selected, name, pass_index) if render && !group
      related = [] of Garnet::Profile::TimelineSpan
      if !timeline.estimated? && (group || selected.try(&.runs) == 1)
        related = spans.select { |span| single_interval?(span, start, duration, group) }
      end
      finish = start + duration
      enclosing = related.select { |span| span.start_ms <= start && span.end_ms >= finish }
      contained = related.select { |span| span.start_ms >= start && span.end_ms <= finish }
      brief = ->(span : Garnet::Profile::TimelineSpan) { {name: span.name, phase: span.phase, start_ms: span.start_ms, milliseconds: span.milliseconds} }
      JSON.parse({work_ms: timeline.work_ms, interval_ms: timeline.interval_ms, estimated: timeline.estimated?,
                  allocated_kb: selected.try(&.allocated_kb), basis: "Same-lane time intervals only. Use recorded stacks to verify callers.",
                  enclosing: enclosing.sort_by!(&.milliseconds).first(4).map(&brief),
                  contained: contained.sort_by!(&.milliseconds).reverse!.first(8).map(&brief)}.to_json)
    end

    private def self.single_interval?(span, start, duration, group)
      span.runs == 1 && (group || span.start_ms != start || span.milliseconds != duration)
    end

    def self.slowest_frame(session : Garnet::Profile::Session, name : String, lane : String?) : UInt32?
      candidates = Set(UInt32).new
      session.systems.each do |span|
        next if lane && lane != span.lane.to_s
        candidates << span.frame if session.name(span.name) == name
      end
      named_frames(candidates, session, session.passes, name) if lane.in?(nil, "gpu")
      submission_frames(candidates, session, name) if lane.in?(nil, RENDER_LANE.to_s) && candidates.empty?
      named_frames(candidates, session, session.markers, name) if lane.in?(nil, "markers")
      if name == "gc" && lane.in?(nil, "-1")
        session.gc_pauses.each { |pause| candidates << pause.frame }
      end
      session.frames.select { |frame| candidates.includes?(frame.index) }.max_by?(&.interval_ns).try(&.index)
    end

    private def self.named_frames(candidates, session, samples, name)
      samples.each { |sample| candidates << sample.frame if session.name(sample.name) == name }
    end

    private def self.submission_frames(candidates, session, name)
      return unless name.starts_with?("render.")
      label = name.lchop("render.")
      session.passes.each { |pass| candidates << pass.frame if pass.cpu_ns > 0 && session.name(pass.name) == label }
    end

    def self.find(timeline : Garnet::Profile::Timeline, name : String, lane_id : String?,
                  start_ms : Float64?, pass_index : Int?) : self
      found = nil
      each_sample(timeline) do |item|
        next if item.sample.name != name || (lane_id && lane_id != item.lane_id)
        next if (start_ms && start_ms != item.start_ms) || (pass_index && pass_index != item.pass_index)
        if found
          raise ArgumentError.new("Multiple occurrences in frame #{timeline.frame}. Use get_profile_timeline and specify lane_id and start_ms or pass_index.")
        end
        found = item
      end
      found || raise ArgumentError.new("No such span in frame #{timeline.frame}")
    end

    private def self.each_sample(timeline, &)
      timeline.lanes.each do |lane|
        kind = Profiler.cpu_lane_kind(lane.lane)
        id = lane.lane.to_s
        lane.spans.each { |span| yield new(kind, id, span) }
      end
      unless timeline.lanes.any?(&.lane.==(RENDER_LANE))
        if lane = Profiler.synthesize_render_cpu_lane(timeline)
          lane.spans.each do |bar|
            span = Garnet::Profile::TimelineSpan.new(bar.name, bar.phase, bar.start_ms, bar.milliseconds)
            yield new(:render, lane.id, span, bar.pass_index)
          end
        end
      end
      timeline.markers.each { |marker| yield new(:marker, "markers", marker) }
      timeline.passes.each_with_index { |pass, index| yield new(:gpu, "gpu", pass, index) }
    end
  end

  # Structured JSON query builders backing the Profiler MCP tools so AI agents
  # can explore frames, CPU call/caller trees, GPU passes/targets/shaders,
  # VRAM/heap usage, and timing bottlenecks identically to the Profiler UI.
  module McpQueries
    def self.enrich_summary(
      summary : Hash(String, JSON::Any),
      session : Garnet::Profile::Session,
      from_frame : Int?,
      to_frame : Int?,
    ) : Hash(String, JSON::Any)
      scope = select_frames(session, from_frame, to_frame)
      frame_set = scope.map(&.index).to_set
      vram_values = session.counters.compact_map do |counter|
        next unless frame_set.includes?(counter.frame) && session.name(counter.name) == "vram_bytes" && counter.value > 0.0
        counter.value / (1024.0 * 1024.0)
      end
      unless vram_values.empty?
        summary["vram_mb"] = JSON::Any.new({
          "avg"     => JSON::Any.new((vram_values.sum / vram_values.size).round(2)),
          "peak"    => JSON::Any.new(vram_values.max.round(2)),
          "min"     => JSON::Any.new(vram_values.min.round(2)),
          "samples" => JSON::Any.new(vram_values.size.to_i64),
        })
      end
      audio = AudioProfile.new(session, frame_set)
      summary["audio"] = JSON::Any.new(audio.series.transform_values(&.summary)) unless audio.series.empty?
      summary["cpu_contexts"] = JSON::Any.new(summarize_cpu_contexts(session, scope, frame_set))
      summary["top_allocators"] = JSON::Any.new(summarize_top_allocators(session, scope, frame_set))
      summary["gpu_summary"] = summarize_gpu(session, scope, frame_set)
      summary["stacks_captured"] = JSON::Any.new(session.stacks.size.to_i64)
      summary
    end

    def self.enrich_timeline(
      json : Hash(String, JSON::Any),
      session : Garnet::Profile::Session,
      timeline : Garnet::Profile::Timeline,
      pass_dumps : Array(Garnet::Graphics::RenderPassDump),
    ) : Hash(String, JSON::Any)
      frame = session.frames.find(&.index.==(timeline.frame))
      vram_mb = vram_for_frame(session, timeline.frame)
      gpu_ms = timeline.passes.compact_map(&.gpu_ms).sum.round(4)
      gc_ms = timeline.lanes.select(&.lane.==(-1)).sum { |lane| lane.spans.sum(&.milliseconds) }.round(4)
      unaccounted_ms = (timeline.interval_ms - {timeline.work_ms, gpu_ms}.max - gc_ms).clamp(0.0, timeline.interval_ms).round(4)

      audio = AudioProfile.new(session, Set{timeline.frame})
      json["audio"] = JSON::Any.new(audio.series.transform_values { |series| JSON::Any.new(series.values.first) }) unless audio.series.empty?
      voices = session.audio_voices.compact_map do |sample|
        next unless sample.frame == timeline.frame
        sample.trace_args.merge({emitter: sample.name.try { |index| session.name(index) }})
      end
      json["audio_voices"] = JSON.parse(voices.to_json) unless voices.empty?
      json["timing_breakdown"] = JSON::Any.new({
        "interval_ms"    => JSON::Any.new(timeline.interval_ms.round(4)),
        "cpu_work_ms"    => JSON::Any.new(timeline.work_ms.round(4)),
        "gpu_ms"         => JSON::Any.new(gpu_ms),
        "gc_ms"          => JSON::Any.new(gc_ms),
        "unaccounted_ms" => JSON::Any.new(unaccounted_ms),
        "bottleneck"     => JSON::Any.new(classify_bottleneck(timeline.interval_ms, timeline.work_ms, gpu_ms, gc_ms, unaccounted_ms)),
      })

      if sample = frame
        json["memory"] = JSON::Any.new({
          "heap_mb"        => JSON::Any.new((sample.heap_bytes / (1024.0 * 1024.0)).round(2)),
          "free_mb"        => JSON::Any.new((sample.free_bytes / (1024.0 * 1024.0)).round(2)),
          "allocated_kb"   => JSON::Any.new((sample.allocated_bytes / 1024.0).round(2)),
          "vram_mb"        => vram_mb ? JSON::Any.new(vram_mb) : JSON::Any.new(nil),
          "gc_collections" => JSON::Any.new(sample.gc_collections.to_i64),
          "gc_pause_ms"    => JSON::Any.new((sample.gc_pause_ns / 1e6).round(4)),
        })
        json["jobs"] = JSON::Any.new({
          "completed" => JSON::Any.new(sample.jobs_completed.to_i64),
          "busy_ms"   => JSON::Any.new((sample.jobs_busy_ns / 1e6).round(4)),
        })
      end

      json["gpu_passes"] = JSON::Any.new(build_single_frame_gpu_passes_json(timeline, pass_dumps, gpu_ms))
      json["top_allocators"] = JSON::Any.new(build_single_frame_allocators_json(timeline))
      json
    end

    def self.frames_json(
      session : Garnet::Profile::Session,
      file : String?,
      from_frame : Int?,
      to_frame : Int?,
      sort_by : String = "index",
      descending : Bool? = nil,
      limit : Int32 = 50,
    ) : JSON::Any
      scope = select_frames(session, from_frame, to_frame)
      gpu_by_frame, draws_by_frame, tris_by_frame = index_frame_passes(session)
      vram_by_frame = index_vram_mb(session)

      rows = scope.map do |frame|
        build_frame_row(frame, gpu_by_frame[frame.index]? || 0.0, draws_by_frame[frame.index]? || 0,
          tris_by_frame[frame.index]? || 0_i64, vram_by_frame[frame.index]?)
      end
      desc = descending.nil? ? (sort_by != "index") : descending
      sort_frame_rows!(rows, sort_by, desc)
      clamped = limit.clamp(1, 500)

      JSON::Any.new({
        "path"         => file ? JSON::Any.new(file) : JSON::Any.new(nil),
        "total_frames" => JSON::Any.new(scope.size.to_i64),
        "returned"     => JSON::Any.new({rows.size, clamped}.min.to_i64),
        "sort_by"      => JSON::Any.new(sort_by),
        "frames"       => JSON::Any.new(rows.first(clamped).map { |row| JSON::Any.new(row) }),
      })
    end

    def self.call_tree_json(
      session : Garnet::Profile::Session,
      file : String?,
      frame : Int?,
      from_frame : Int?,
      to_frame : Int?,
      max_depth : Int32 = 8,
      min_ms : Float64 = 0.01,
    ) : JSON::Any
      roots, scope_label, frame_count, avg_work_ms = if target = frame
                                                       build_single_frame_tree(session, target.to_u32)
                                                     else
                                                       build_range_tree(session, from_frame, to_frame)
                                                     end
      serialized = roots.compact_map { |node| serialize_tree_node(node, 0, max_depth.clamp(1, 32), min_ms) }
      JSON::Any.new({
        "path"        => file ? JSON::Any.new(file) : JSON::Any.new(nil),
        "scope"       => JSON::Any.new(scope_label),
        "frame_count" => JSON::Any.new(frame_count.to_i64),
        "cpu_work_ms" => JSON::Any.new(avg_work_ms.round(4)),
        "unit"        => JSON::Any.new(frame_count > 1 ? "ms_per_frame_avg" : "ms"),
        "roots"       => JSON::Any.new(serialized),
      })
    end

    def self.gpu_json(
      session : Garnet::Profile::Session,
      file : String?,
      frame : Int?,
      from_frame : Int?,
      to_frame : Int?,
      live_profiler : LiveProfileRecorder?,
      use_live_dumps : Bool,
    ) : JSON::Any
      scope = if target = frame
                session.frames.select(&.index.==(target.to_u32))
              else
                select_frames(session, from_frame, to_frame)
              end
      raise ArgumentError.new("No matching frames in profile session") if scope.empty?

      frame_set = scope.map(&.index).to_set
      count = scope.size.to_f64
      vram_by_frame = index_vram_mb(session)
      vram_vals = scope.compact_map { |sample| vram_by_frame[sample.index]? }
      passes_json, total_gpu_ms, total_cpu_submit_ms, total_draws, total_inst, total_tris, has_timers =
        build_gpu_passes_payload(session, scope, frame_set, count, live_profiler, use_live_dumps)

      JSON::Any.new({
        "path"                => file ? JSON::Any.new(file) : JSON::Any.new(nil),
        "backend"             => JSON::Any.new(session.meta["backend"]?.try(&.as_s?) || "unknown"),
        "scope"               => JSON::Any.new(scope.size == 1 ? "frame:#{scope.first.index}" : "frames:#{scope.first.index}-#{scope.last.index}"),
        "frame_count"         => JSON::Any.new(scope.size.to_i64),
        "unit"                => JSON::Any.new(scope.size > 1 ? "per_frame_avg" : "exact_frame"),
        "has_gpu_timers"      => JSON::Any.new(has_timers),
        "total_gpu_ms"        => JSON::Any.new(total_gpu_ms.round(4)),
        "total_cpu_submit_ms" => JSON::Any.new(total_cpu_submit_ms.round(4)),
        "total_draws"         => JSON::Any.new(total_draws.to_i64),
        "total_instances"     => JSON::Any.new(total_inst.to_i64),
        "total_triangles"     => JSON::Any.new(total_tris),
        "vram_mb"             => vram_vals.empty? ? JSON::Any.new(nil) : JSON::Any.new(vram_vals.max.round(2)),
        "passes"              => JSON::Any.new(passes_json),
      })
    end

    private def self.select_frames(session : Garnet::Profile::Session, from_frame : Int?, to_frame : Int?) : Array(Garnet::Profile::FrameSample)
      lo = from_frame.try(&.to_u32)
      hi = to_frame.try(&.to_u32)
      session.frames.select do |frame|
        (lo.nil? || frame.index >= lo) && (hi.nil? || frame.index <= hi)
      end
    end

    private def self.vram_for_frame(session : Garnet::Profile::Session, frame : UInt32) : Float64?
      session.counters.each do |counter|
        next unless counter.frame == frame && session.name(counter.name) == "vram_bytes" && counter.value > 0.0
        return (counter.value / (1024.0 * 1024.0)).round(2)
      end
      nil
    end

    private def self.index_vram_mb(session : Garnet::Profile::Session) : Hash(UInt32, Float64)
      result = {} of UInt32 => Float64
      session.counters.each do |counter|
        next unless session.name(counter.name) == "vram_bytes" && counter.value > 0.0
        result[counter.frame] = (counter.value / (1024.0 * 1024.0)).round(2)
      end
      result
    end

    private def self.index_frame_passes(session : Garnet::Profile::Session)
      gpu = {} of UInt32 => Float64
      draws = {} of UInt32 => Int32
      tris = {} of UInt32 => Int64
      session.passes.each do |pass|
        gpu[pass.frame] = (gpu[pass.frame]? || 0.0) + (pass.gpu_ns / 1e6) if pass.gpu_ns >= 0
        draws[pass.frame] = (draws[pass.frame]? || 0) + pass.draws
        tris[pass.frame] = (tris[pass.frame]? || 0_i64) + pass.triangles
      end
      {gpu, draws, tris}
    end

    private def self.build_frame_row(frame : Garnet::Profile::FrameSample, gpu_ms : Float64,
                                     draws : Int32, tris : Int64, vram_mb : Float64?) : Hash(String, JSON::Any)
      interval_ms = frame.interval_ns / 1e6
      work_ms = frame.work_ns / 1e6
      gc_ms = frame.gc_pause_ns / 1e6
      unaccounted_ms = (interval_ms - {work_ms, gpu_ms}.max - gc_ms).clamp(0.0, interval_ms)
      {
        "index"          => JSON::Any.new(frame.index.to_i64),
        "interval_ms"    => JSON::Any.new(interval_ms.round(3)),
        "cpu_work_ms"    => JSON::Any.new(work_ms.round(3)),
        "gpu_ms"         => JSON::Any.new(gpu_ms.round(3)),
        "unaccounted_ms" => JSON::Any.new(unaccounted_ms.round(3)),
        "gc_pause_ms"    => JSON::Any.new(gc_ms.round(3)),
        "gc_collections" => JSON::Any.new(frame.gc_collections.to_i64),
        "heap_mb"        => JSON::Any.new((frame.heap_bytes / (1024.0 * 1024.0)).round(2)),
        "allocated_kb"   => JSON::Any.new((frame.allocated_bytes / 1024.0).round(2)),
        "vram_mb"        => vram_mb ? JSON::Any.new(vram_mb) : JSON::Any.new(nil),
        "draws"          => JSON::Any.new(draws.to_i64),
        "triangles"      => JSON::Any.new(tris),
        "jobs_completed" => JSON::Any.new(frame.jobs_completed.to_i64),
        "jobs_busy_ms"   => JSON::Any.new((frame.jobs_busy_ns / 1e6).round(3)),
      }
    end

    private def self.sort_frame_rows!(rows : Array(Hash(String, JSON::Any)), sort_by : String, desc : Bool) : Nil
      key = case sort_by
            when "interval" then "interval_ms"
            when "cpu"      then "cpu_work_ms"
            when "gpu"      then "gpu_ms"
            when "gc"       then "gc_pause_ms"
            when "alloc"    then "allocated_kb"
            when "vram"     then "vram_mb"
            else                 "index"
            end
      rows.sort_by! do |row|
        val = row[key]?.try { |item| item.as_f? || item.as_i?.try(&.to_f64) } || 0.0
        desc ? -val : val
      end
    end

    private def self.summarize_cpu_contexts(
      session : Garnet::Profile::Session,
      scope : Array(Garnet::Profile::FrameSample),
      frame_set : Set(UInt32),
    ) : Array(JSON::Any)
      return [] of JSON::Any if scope.empty?
      count = scope.size.to_f64
      by_lane = {} of Int32 => Float64
      alloc_by_lane = Hash(Int32, Float64).new(0.0)
      session.systems.each do |sample|
        next unless frame_set.includes?(sample.frame)
        lane = sample.lane.to_i32
        by_lane[lane] = (by_lane[lane]? || 0.0) + (sample.duration_ns / 1e6)
        alloc_by_lane[lane] += sample.allocated_bytes / 1024.0
      end
      unless by_lane.has_key?(RENDER_LANE.to_i32)
        render_ms = 0.0
        render_alloc_kb = 0.0
        session.passes.each do |pass|
          next unless frame_set.includes?(pass.frame)
          render_ms += pass.cpu_ns / 1e6
          render_alloc_kb += pass.allocated_bytes / 1024.0
        end
        if render_ms > 0.0 || render_alloc_kb > 0.0
          by_lane[RENDER_LANE.to_i32] = render_ms
          alloc_by_lane[RENDER_LANE.to_i32] = render_alloc_kb
        end
      end
      gc_ms = session.gc_pauses.sum { |pause| frame_set.includes?(pause.frame) ? (pause.duration_ns / 1e6) : 0.0 }
      by_lane[-1] = gc_ms if gc_ms > 0.0

      by_lane.to_a.sort_by! { |(_, total)| -total }.map do |(lane_id, total_ms)|
        total_alloc_kb = alloc_by_lane[lane_id]
        JSON::Any.new({
          "context"            => JSON::Any.new(context_name(lane_id)),
          "avg_ms"             => JSON::Any.new((total_ms / count).round(4)),
          "total_ms"           => JSON::Any.new(total_ms.round(4)),
          "avg_allocated_kb"   => JSON::Any.new((total_alloc_kb / count).round(2)),
          "total_allocated_kb" => JSON::Any.new(total_alloc_kb.round(2)),
        })
      end
    end

    private def self.summarize_top_allocators(
      session : Garnet::Profile::Session,
      scope : Array(Garnet::Profile::FrameSample),
      frame_set : Set(UInt32),
    ) : Array(JSON::Any)
      return [] of JSON::Any if scope.empty?
      count = scope.size.to_f64
      total_frame_alloc_kb = scope.sum { |frame| frame.allocated_bytes / 1024.0 }
      grouped = {} of Tuple(String, Int32, String) => Array(Tuple(Float64, Float64))
      has_render_spans = false
      session.systems.each do |sample|
        next unless frame_set.includes?(sample.frame) && sample.allocated_bytes > 0
        has_render_spans = true if sample.lane == RENDER_LANE
        key = {session.name(sample.name), sample.lane.to_i32, Garnet::Profile.phase_name(sample.phase)}
        (grouped[key] ||= [] of Tuple(Float64, Float64)) << {sample.allocated_bytes / 1024.0, sample.duration_ns / 1e6}
      end
      unless has_render_spans
        session.passes.each do |pass|
          next unless frame_set.includes?(pass.frame) && pass.allocated_bytes > 0
          key = {"render.#{session.name(pass.name)}", RENDER_LANE.to_i32, "render"}
          (grouped[key] ||= [] of Tuple(Float64, Float64)) << {pass.allocated_bytes / 1024.0, pass.cpu_ns / 1e6}
        end
      end
      rows = grouped.map do |(name, lane_id, phase), entries|
        alloc_vals = entries.map(&.[0])
        alloc_stats = Garnet::Profile::Stats.of(alloc_vals.dup)
        sum_kb = alloc_vals.sum
        avg_kb = sum_kb / count
        avg_ms = entries.sum(&.[1]) / count
        share = total_frame_alloc_kb > 0.0 ? (sum_kb / total_frame_alloc_kb * 100.0).round(2) : 0.0
        {avg_kb, JSON::Any.new({
          "name"             => JSON::Any.new(name),
          "context"          => JSON::Any.new(context_name(lane_id)),
          "phase"            => JSON::Any.new(phase),
          "avg_allocated_kb" => JSON::Any.new(avg_kb.round(2)),
          "p95_allocated_kb" => JSON::Any.new(alloc_stats.p95.round(2)),
          "max_allocated_kb" => JSON::Any.new(alloc_stats.max.round(2)),
          "share_pct"        => JSON::Any.new(share),
          "avg_ms"           => JSON::Any.new(avg_ms.round(4)),
        })}
      end
      rows.sort_by! { |(avg_kb, _)| -avg_kb }
      rows.first(15).map(&.[1])
    end

    private def self.build_single_frame_allocators_json(timeline : Garnet::Profile::Timeline) : Array(JSON::Any)
      entries = [] of Tuple(Float64, JSON::Any)
      timeline.lanes.each do |lane|
        ctx = context_name(lane.lane)
        lane.spans.each do |span|
          next unless span.allocated_kb > 0.0
          entries << {span.allocated_kb, JSON::Any.new({
            "name"         => JSON::Any.new(span.name),
            "context"      => JSON::Any.new(ctx),
            "phase"        => JSON::Any.new(span.phase),
            "allocated_kb" => JSON::Any.new(span.allocated_kb.round(2)),
            "ms"           => JSON::Any.new(span.milliseconds.round(4)),
          })}
        end
      end
      entries.sort_by! { |(kb, _)| -kb }
      entries.first(10).map(&.[1])
    end

    private def self.summarize_gpu(
      session : Garnet::Profile::Session,
      scope : Array(Garnet::Profile::FrameSample),
      frame_set : Set(UInt32),
    ) : JSON::Any
      count = {scope.size.to_f64, 1.0}.max
      passes = session.passes.select { |pass| frame_set.includes?(pass.frame) }
      gpu_by_frame = {} of UInt32 => Float64
      passes.each do |pass|
        next unless pass.gpu_ns >= 0
        gpu_by_frame[pass.frame] = (gpu_by_frame[pass.frame]? || 0.0) + (pass.gpu_ns / 1e6)
      end
      has_timers = !gpu_by_frame.empty?
      avg_gpu = has_timers ? (gpu_by_frame.values.sum / count) : 0.0
      peak_gpu = has_timers ? gpu_by_frame.values.max : 0.0
      JSON::Any.new({
        "backend"        => JSON::Any.new(session.meta["backend"]?.try(&.as_s?) || "unknown"),
        "has_gpu_timers" => JSON::Any.new(has_timers),
        "avg_gpu_ms"     => JSON::Any.new(avg_gpu.round(4)),
        "peak_gpu_ms"    => JSON::Any.new(peak_gpu.round(4)),
        "avg_draws"      => JSON::Any.new((passes.sum(&.draws) / count).round(1)),
        "avg_instances"  => JSON::Any.new((passes.sum(&.instances) / count).round(1)),
        "avg_triangles"  => JSON::Any.new((passes.sum(&.triangles) / count).round(1)),
        "unique_passes"  => JSON::Any.new(passes.map(&.name).uniq!.size.to_i64),
      })
    end

    private def self.classify_bottleneck(interval_ms : Float64, work_ms : Float64, gpu_ms : Float64,
                                         gc_ms : Float64, unaccounted_ms : Float64) : String
      return "gc_pause" if gc_ms >= interval_ms * 0.25 && gc_ms >= 2.0
      return "gpu_bound" if gpu_ms > work_ms && gpu_ms >= interval_ms * 0.4
      return "cpu_bound" if work_ms >= interval_ms * 0.4 && work_ms >= gpu_ms
      return "idle_or_vsync_wait" if unaccounted_ms >= interval_ms * 0.5
      "balanced"
    end

    private def self.build_single_frame_tree(session : Garnet::Profile::Session, frame_idx : UInt32)
      timeline = session.timeline(frame_idx) || raise ArgumentError.new("The profile session doesn't keep frame #{frame_idx}")
      sample = session.frames.find(&.index.==(frame_idx))
      lanes = build_single_frame_lanes(timeline)
      base = {timeline.work_ms, timeline.span_ms, 0.001}.max
      roots = CpuTree.build(timeline, sample, lanes, base)
      {roots, "frame:#{frame_idx}", 1, timeline.work_ms}
    end

    private def self.build_range_tree(session : Garnet::Profile::Session, from_frame : Int?, to_frame : Int?)
      scope = select_frames(session, from_frame, to_frame)
      raise ArgumentError.new("No matching frames in profile session") if scope.empty?
      return build_single_frame_tree(session, scope.first.index) if scope.size == 1
      avg_work = (scope.sum(&.work_ns) / 1e6) / scope.size.to_f64
      roots = CpuTree.build_range(session, scope, {avg_work, 0.001}.max)
      label = from_frame || to_frame ? "frames:#{scope.first.index}-#{scope.last.index}" : "full_profile"
      {roots, label, scope.size, avg_work}
    end

    private def self.build_single_frame_lanes(timeline : Garnet::Profile::Timeline) : Array(RenderedLane)
      lanes = [] of RenderedLane
      has_render = false
      timeline.lanes.each do |lane|
        next if lane.spans.empty?
        kind = Profiler.cpu_lane_kind(lane.lane)
        has_render = true if kind == :render
        label = context_name(lane.lane)
        spans = lane.spans.map do |span|
          TimelineSelection.new(kind, lane.lane.to_s, label, span.name, span.phase,
            span.start_ms, span.milliseconds, span.runs, nil, 0, span.stack)
        end
        laid_out, max_depth = TimelineCanvasState.layout_flame_depths(spans)
        lanes << RenderedLane.new(lane.lane.to_s, label, kind, laid_out, nil, max_depth)
      end
      unless has_render
        if render_lane = Profiler.synthesize_render_cpu_lane(timeline)
          lanes << render_lane
        end
      end
      lanes
    end

    private def self.serialize_tree_node(node : CpuTreeNode, depth : Int32, max_depth : Int32, min_ms : Float64) : JSON::Any?
      return if node.total_ms > 0.0 && node.total_ms < min_ms && node.children.empty?
      children = [] of JSON::Any
      if depth < max_depth
        node.children.each do |child|
          if serialized = serialize_tree_node(child, depth + 1, max_depth, min_ms)
            children << serialized
          end
        end
      end
      fields = {
        "id"        => JSON::Any.new(node.id),
        "label"     => JSON::Any.new(node.label),
        "kind"      => JSON::Any.new(node.badge),
        "total_ms"  => JSON::Any.new(node.total_ms.round(4)),
        "self_ms"   => JSON::Any.new(node.self_ms.round(4)),
        "share_pct" => JSON::Any.new((node.share * 100.0).round(2)),
        "calls"     => JSON::Any.new(node.calls.to_i64),
      }
      if detail = node.detail
        fields["detail"] = JSON::Any.new(detail)
      end
      unless children.empty?
        fields["children"] = JSON::Any.new(children)
      end
      JSON::Any.new(fields)
    end

    private def self.build_single_frame_gpu_passes_json(
      timeline : Garnet::Profile::Timeline,
      pass_dumps : Array(Garnet::Graphics::RenderPassDump),
      total_gpu_ms : Float64,
    ) : Array(JSON::Any)
      dump_by_name = {} of String => Garnet::Graphics::RenderPassDump
      pass_dumps.each { |dump| dump_by_name[dump.name] ||= dump }
      timeline.passes.map_with_index do |pass, idx|
        dump = (idx < pass_dumps.size && pass_dumps[idx].name == pass.name) ? pass_dumps[idx] : dump_by_name[pass.name]?
        serialize_gpu_pass(idx, pass.name, pass.cpu_ms, pass.gpu_ms, pass.draws, pass.instances, pass.triangles, total_gpu_ms, dump, pass.allocated_kb)
      end
    end

    private def self.build_gpu_passes_payload(
      session : Garnet::Profile::Session,
      scope : Array(Garnet::Profile::FrameSample),
      frame_set : Set(UInt32),
      count : Float64,
      live_profiler : LiveProfileRecorder?,
      use_live_dumps : Bool,
    )
      grouped = {} of UInt16 => Array(Garnet::Profile::PassSample)
      order = [] of UInt16
      session.passes.each do |pass|
        next unless frame_set.includes?(pass.frame)
        unless grouped.has_key?(pass.name)
          grouped[pass.name] = [] of Garnet::Profile::PassSample
          order << pass.name
        end
        grouped[pass.name] << pass
      end
      rep_dumps = use_live_dumps && live_profiler ? collect_latest_dumps(scope, live_profiler) : {} of String => Garnet::Graphics::RenderPassDump
      items = order.map_with_index do |name_idx, idx|
        samples = grouped[name_idx]
        name = session.name(name_idx)
        avg_cpu = (samples.sum(&.cpu_ns) / 1e6) / count
        timed = samples.select { |item| item.gpu_ns >= 0 }
        avg_gpu = timed.empty? ? nil : ((timed.sum(&.gpu_ns) / 1e6) / count)
        avg_alloc_kb = (samples.sum(&.allocated_bytes) / 1024.0) / count
        {idx, name, avg_cpu, avg_gpu, (samples.sum(&.draws) / count).round(0).to_i,
         (samples.sum(&.instances) / count).round(0).to_i, (samples.sum(&.triangles) / count).round(0).to_i64, rep_dumps[name]?, avg_alloc_kb}
      end
      total_gpu = items.compact_map(&.[3]).sum
      total_cpu = items.sum(&.[2])
      total_draws = items.sum(&.[4])
      total_inst = items.sum(&.[5])
      total_tris = items.sum(&.[6])
      has_timers = items.any? { |item| !item[3].nil? }
      json_list = items.map do |item|
        serialize_gpu_pass(item[0], item[1], item[2], item[3], item[4], item[5], item[6], total_gpu, item[7], item[8])
      end
      {json_list, total_gpu, total_cpu, total_draws, total_inst, total_tris, has_timers}
    end

    private def self.collect_latest_dumps(
      scope : Array(Garnet::Profile::FrameSample),
      live_profiler : LiveProfileRecorder,
    ) : Hash(String, Garnet::Graphics::RenderPassDump)
      result = {} of String => Garnet::Graphics::RenderPassDump
      scope.reverse_each do |frame|
        dumps = live_profiler.pass_details(frame.index)
        next if dumps.empty?
        dumps.each { |dump| result[dump.name] ||= dump }
        break
      end
      result
    end

    private def self.serialize_gpu_pass(
      idx : Int32,
      name : String,
      cpu_ms : Float64,
      gpu_ms : Float64?,
      draws : Int32,
      instances : Int32,
      triangles : Int64,
      total_gpu_ms : Float64,
      dump : Garnet::Graphics::RenderPassDump?,
      allocated_kb : Float64 = 0.0,
    ) : JSON::Any
      share = gpu_ms && total_gpu_ms > 0.0 ? (gpu_ms / total_gpu_ms * 100.0).round(2) : 0.0
      fields = {
        "queue_index"   => JSON::Any.new(idx.to_i64),
        "name"          => JSON::Any.new(name),
        "cpu_submit_ms" => JSON::Any.new(cpu_ms.round(4)),
        "gpu_ms"        => gpu_ms ? JSON::Any.new(gpu_ms.round(4)) : JSON::Any.new(nil),
        "gpu_share_pct" => JSON::Any.new(share),
        "draws"         => JSON::Any.new(draws.to_i64),
        "instances"     => JSON::Any.new(instances.to_i64),
        "triangles"     => JSON::Any.new(triangles),
      }
      fields["allocated_kb"] = JSON::Any.new(allocated_kb.round(2)) if allocated_kb > 0.0
      if rich = dump
        attach_rich_pass_fields(fields, rich)
      end
      JSON::Any.new(fields)
    end

    private def self.attach_rich_pass_fields(fields : Hash(String, JSON::Any), dump : Garnet::Graphics::RenderPassDump) : Nil
      if dump.width > 0 && dump.height > 0
        fields["target"] = JSON::Any.new({
          "width"  => JSON::Any.new(dump.width.to_i64),
          "height" => JSON::Any.new(dump.height.to_i64),
          "msaa"   => JSON::Any.new(dump.msaa.to_i64),
          "format" => JSON::Any.new(dump.format),
        })
      end
      if vtx = dump.vertex_gpu_milliseconds
        fields["vertex_gpu_ms"] = JSON::Any.new(vtx.round(4))
      end
      if frag = dump.fragment_gpu_milliseconds
        fields["fragment_gpu_ms"] = JSON::Any.new(frag.round(4))
      end
      if od = dump.overdraw
        fields["overdraw"] = JSON::Any.new(od)
      end
      unless dump.materials.empty?
        fields["materials"] = JSON::Any.new(dump.materials.map(&.to_json_any))
      end
    end

    private def self.context_name(lane_id : Int32) : String
      return "GC Pause" if lane_id == -1
      return "World" if lane_id == 0
      return "Render (CPU)" if lane_id == RENDER_LANE
      return "Editor (Host/UI)" if lane_id == EDITOR_LANE
      "Job Worker #{lane_id - 1}"
    end
  end
end
