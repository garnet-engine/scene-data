module Garnet::Editor
  # The label travels with the recorded view through the render queue.
  # Never infer a preview from a generic scene timing or elapsed CPU time.
  class MaterialGPUCapture
    WARMUP  =  4
    SAMPLES = 30
    TIMEOUT = 10.seconds

    record Stats, median : Float64, p95 : Float64, vertex : Float64?, fragment : Float64?

    getter label = "material.preview.#{Random::Secure.hex(8)}"
    getter started : Time::Span
    getter count = 0
    getter result : Stats?
    @elapsed = [] of Float64
    @vertices = [] of Float64
    @fragments = [] of Float64
    @last_frame : UInt64

    def initialize(@timer : Graphics::GPUTimings, @started)
      @last_frame = @timer.snapshot[0]
    end

    def poll : Nil
      return if @result
      number, passes = @timer.snapshot
      return if number == @last_frame
      @last_frame = number
      phases = passes.select { |pass| pass.name == @label }
      return unless phases.all? { |pass| pass.milliseconds.finite? && pass.milliseconds >= 0 }
      elapsed = phases.sum(&.milliseconds)
      return unless elapsed.finite? && elapsed > 0
      @count += 1
      return if @count <= WARMUP
      @elapsed << elapsed
      add_stage(@vertices, phases.map(&.vertex_milliseconds))
      add_stage(@fragments, phases.map(&.fragment_milliseconds))
      return unless @elapsed.size == SAMPLES
      @elapsed.sort!
      @result = Stats.new(median(@elapsed), @elapsed[(95 * SAMPLES - 1) // 100],
        @vertices.size == SAMPLES ? median(@vertices.sort!) : nil,
        @fragments.size == SAMPLES ? median(@fragments.sort!) : nil)
    end

    private def add_stage(samples, values)
      total = 0.0
      values.each do |value|
        return unless value && value.finite? && value >= 0
        total += value
      end
      samples << total if total.finite?
    end

    private def median(values)
      (values[(SAMPLES - 1) // 2] + values[SAMPLES // 2]) / 2
    end
  end

  class MaterialsMode
    record GPUTarget, asset : String, revision : UInt64, quality : String?, view : UInt64, content : UInt64,
      width : Int32, height : Int32 do
      def version : String
        [quality, "r#{revision}"].compact.join(" ")
      end

      def description : String
        "#{version} · #{width}×#{height}"
      end
    end

    record GPUResult, target : GPUTarget, stats : MaterialGPUCapture::Stats do
      def summary
        {asset: target.asset, revision: target.revision, quality: target.quality,
         width: target.width, height: target.height, samples: MaterialGPUCapture::SAMPLES,
         median_ms: stats.median, p95_ms: stats.p95, vertex_median_ms: stats.vertex, fragment_median_ms: stats.fragment}
      end
    end

    def gpu_measurement_json : JSON::Any
      run = @gpu_capture
      JSON.parse({
        measuring: !run.nil?, unavailable: gpu_unavailable, message: @gpu_message,
        debug_view: @preview_debug_view.to_s, fog: @preview_fog, shadows: @preview_shadow.to_s,
        reads_scene_color: @material.try(&.reads_scene_color?), reads_scene_depth: @material.try(&.reads_scene_depth?),
        samples: run.try { |capture| (capture.count - MaterialGPUCapture::WARMUP).clamp(0, MaterialGPUCapture::SAMPLES) },
        result: @gpu_result.try(&.summary), baseline: @gpu_baseline.try(&.summary), median_change_percent: gpu_delta,
      }.to_json)
    end

    getter gpu_capture : MaterialGPUCapture?
    getter gpu_result : GPUResult?
    @gpu_baseline : GPUResult?
    @gpu_target : GPUTarget?
    @gpu_size : Tuple(Int32, Int32)?
    @gpu_message : String?
    @gpu_strip : Entity?
    @gpu_strip_key : UInt64?
    @gpu_builtin = false

    private def gpu_unavailable : String?
      return "GPU timestamps unavailable" unless context.workspace.gpu_timings
      return "Show the preview to measure" unless @docks.try(&.active?(@stage == @picture ? :preview : :workbench))
      return "Choose a 3D mesh" if canvas_preview?
      return "Return to the material output" if @preview_output
      return "Choose Lit to measure the material" unless @preview_debug_view == :lit
      return "Pause playback to measure a fixed frame" if @preview_playing
      return "Compile the current shader first" unless gpu_program_ready?
      return "Waiting for a live mesh preview" unless @material && @stage && @gpu_size
      nil
    end

    private def gpu_program_ready? : Bool
      if compiled = @last_compile
        return compiled.ok? && compiled.backends.all?(&.ok) && !@material.try(&.program).nil?
      end
      return false unless @open_kind == D::MaterialAssets::KIND
      @gpu_builtin || !@material.try(&.program).nil?
    end

    private def gpu_target : GPUTarget?
      return if gpu_unavailable
      file = current_editable || return
      width, height = @gpu_size || return
      mesh = @custom_preview_mesh || @plugin_shapes[@preview_shape]?.try(&.mesh)
      view = {context.workspace.gpu_timings.object_id, file.reference, width, height, @preview_shape,
              mesh.try(&.positions.object_id), @zoom, @preview_pitch, @preview_yaw, @preview_lighting, @preview_fog, @preview_shadow, @preview_time}.hash
      content = {@material_key, @compare_base, @material.try(&.program).try(&.object_id), @texture_stamp}.hash
      GPUTarget.new(file.reference, file.asset_document.revision, @last_compile.try(&.quality), view, content, width, height)
    end

    def gpu_delta : Float64?
      baseline = @gpu_baseline || return
      current = @gpu_result || return
      return unless baseline.target.view == current.target.view
      (current.stats.median / baseline.stats.median - 1) * 100
    end

    private def toggle_gpu_capture : Nil
      return finish_gpu_capture(nil) if @gpu_capture
      return unless context.workspace.mode == "materials"
      timer = context.workspace.gpu_timings || return
      target = gpu_target || return
      @gpu_target = target
      @gpu_result = nil
      @gpu_message = nil
      @gpu_capture = MaterialGPUCapture.new(timer, @clock.call)
      update_stage
    end

    private def finish_gpu_capture(@gpu_message : String?) : Nil
      @gpu_capture = nil
      @gpu_target = nil
      update_stage
    end

    private def pin_gpu : Nil
      @gpu_baseline = @gpu_baseline ? nil : @gpu_result
    end

    private def sync_gpu_capture : Nil
      if @gpu_capture || @gpu_result
        target = gpu_target
        @gpu_result = nil if @gpu_result.try(&.target) != target
        if run = @gpu_capture
          if !target || target != @gpu_target
            finish_gpu_capture("Preview changed · measure again")
          elsif @clock.call - run.started >= MaterialGPUCapture::TIMEOUT
            finish_gpu_capture("Timed out waiting for GPU samples")
          elsif stats = run.result
            @gpu_result = GPUResult.new(target, stats)
            finish_gpu_capture(nil)
          end
        end
      end
      refresh_gpu_strip
    end

    private def refresh_gpu_strip : Nil
      strip = @gpu_strip || return
      reason = gpu_unavailable
      key = {reason, @gpu_message, @gpu_capture.try(&.label), @gpu_baseline, @gpu_result}.hash
      return if key == @gpu_strip_key
      @gpu_strip_key = key
      clear_children(strip)
      if run = @gpu_capture
        button = make_small_button("Cancel", test_id: "materials-gpu-cancel") { toggle_gpu_capture }
        scope = U::Scope.new
        scope.on_frame { |_delta| run.poll if @gpu_capture == run }
        button << U::Retained.new(scope)
        strip << button
        U.build(strip, context.font) do |gui|
          gui.label(size: 11) do
            n = run.count - MaterialGPUCapture::WARMUP
            n < 0 ? "Warming up GPU…" : "Measuring preview GPU · #{n}/#{MaterialGPUCapture::SAMPLES}"
          end
        end
        return
      end
      if reason
        strip << make_label(reason, size: 11_f32, muted: true, test_id: "materials-gpu-unavailable")
      else
        strip << make_small_button("Measure GPU", test_id: "materials-measure-gpu") { toggle_gpu_capture }
        if result = @gpu_result
          add_gpu_stats(strip, result)
        else
          strip << make_label(@gpu_message || "Preview mesh · #{MaterialGPUCapture::SAMPLES} frames", size: 11_f32, muted: true)
        end
      end
      if baseline = @gpu_baseline
        target = gpu_delta ? baseline.target.version : baseline.target.description
        text = "Baseline #{target} · %.3f ms" % baseline.stats.median
        group = make_row
        group << make_label(text, size: 11_f32, muted: true, test_id: "materials-gpu-baseline")
        group << make_small_button("Clear", test_id: "materials-gpu-clear", accessible_name: "Clear GPU baseline") { pin_gpu }
        strip << group
      elsif @gpu_result
        strip << make_small_button("Pin baseline", test_id: "materials-gpu-pin") { pin_gpu }
      end
    end

    private def add_gpu_stats(strip, result)
      stats = result.stats
      text = "GPU · #{result.target.description} · Median %.3f ms · p95 %.3f ms" % {stats.median, stats.p95}
      strip << make_label(text, size: 11_f32, test_id: "materials-gpu-stats")
      if (vertex = stats.vertex) && (fragment = stats.fragment)
        strip << make_label("Vertex %.3f · Fragment %.3f ms" % {vertex, fragment}, size: 11_f32, muted: true)
      end
      if @gpu_baseline
        delta = gpu_delta
        strip << make_label(delta ? "%+.1f%%" % delta : "Different view", size: 11_f32, test_id: "materials-gpu-delta")
      end
    end
  end
end
