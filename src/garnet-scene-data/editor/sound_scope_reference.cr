module Garnet::Editor
  class PatchScope
    private record Reference, node : String, port : String, name : String
    @reference : Reference?
    getter reference_trace : Audio::PatchProbe?
    @comparison : Comparison?

    def reference
      @reference.try(&.name)
    end

    def toggle_reference
      if @reference
        clear_reference
      elsif (id = @node) && (name = target)
        @reference = Reference.new(id, @port, name)
        @pinned = false
      end
    end

    private def clear_reference
      @reference = @reference_trace = @comparison = nil
    end

    private def validate_reference(routes)
      ref = @reference || return
      clear_reference unless routes[ref.node]?.try(&.includes?(ref.port))
    end

    def reference_cursor
      point = cursor || return
      ref = @reference_trace || return
      index = point[:frame] - ref.first_frame
      return unless 0 <= index < ref.size
      left, right = ref[index.to_i]
      {frame: point[:frame], left: left, right: right}
    end

    # Never pair samples by ring index. A finishing event may already have
    # pushed the oldest frame out of one buffer but not the other.
    def comparison
      ref = @reference_trace || return
      current = view || return
      trace = @trace || return
      first = {current.first, ref.first_frame}.max
      limit = {current.first + current.frames, ref.first_frame + ref.size}.min
      return unless limit > first && trace.sample_rate == ref.sample_rate
      if cached = @comparison
        return cached if cached.view.first == first && cached.view.frames == limit - first
      end
      @comparison = Comparison.new(trace, ref, first, (limit - first).to_i)
    end

    def inspect_difference
      trace = @trace || return
      frame = comparison.try(&.peak_frame) || return
      inspect_index(trace, (frame - trace.first_frame).to_i)
    end

    class Comparison
      getter view : View
      getter peak_frame : Int64?
      getter peak : Float64?
      getter rms : Float64?
      getter both : Int32?
      getter only_current : Int32?
      getter only_reference : Int32?

      def initialize(trace, ref, first, frames)
        start = (first - trace.first_frame).to_i
        offset = (first - ref.first_frame).to_i
        @view = View.new(ref, 0, offset, length: frames)
        return unless trace.event? == ref.event?
        if trace.event?
          compare_hits(trace, ref, start, offset, frames)
        else
          compare_samples(trace, ref, start, offset, frames)
        end
      end

      private def compare_hits(trace, ref, start, offset, frames)
        both = current = other = 0
        frames.times do |i|
          hit = trace[start + i][0] > 0
          reference_hit = ref[offset + i][0] > 0
          if hit && reference_hit
            both += 1
          elsif hit || reference_hit
            @peak_frame ||= @view.first + i
            if hit
              current += 1
            else
              other += 1
            end
          end
        end
        @both, @only_current, @only_reference = both, current, other
      end

      private def compare_samples(trace, ref, start, offset, frames)
        peak = sum = 0.0
        frames.times do |i|
          left, right = trace[start + i]
          a, b = ref[offset + i]
          dl, dr = left - a, right - b
          sum += dl * dl + dr * dr
          value = {dl.abs, dr.abs}.max
          if value > peak
            peak = value
            @peak_frame = @view.first + i
          end
        end
        @peak = peak
        @rms = ::Math.sqrt(sum / (2 * frames))
      end

      def snapshot
        {view: view.snapshot, peak: peak, peak_frame: peak_frame, rms: rms,
         both: both, only_current: only_current, only_reference: only_reference}
      end

      def label
        if value = @peak
          "Δ peak #{value.round(5)}  ·  RMS #{@rms.try(&.round(5))}"
        elsif @both
          "#{@both} together  ·  #{@only_current} current only  ·  #{@only_reference} ref only"
        else
          @view.label
        end
      end
    end
  end

  class SoundMode
    private def setup_scope_comparison(commands)
      commands.register("sound.patch_scope_reference", "Set or clear patch scope reference", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try { |scope| scope.reference || scope.target } }) { toggle_scope_reference }
      commands.register("sound.patch_scope_difference", "Inspect largest signal difference or first unmatched hit", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_scope.try(&.comparison).try(&.peak_frame) }) { inspect_scope_difference }
    end

    private def toggle_scope_reference
      @patch_scope.try(&.toggle_reference)
      sync_patch_scope
      @seen = nil
    end

    private def inspect_scope_difference
      @patch_scope.try(&.inspect_difference)
      @seen = nil
    end

    private def scope_reference_panel(gui, scope)
      gui.label("Reference  ·  #{scope.reference}", size: 12, color: MUTED)
      if scope.reference == scope.target
        gui.label("Select another node or output to compare", size: 11, color: SIGNAL)
        return
      end
      panel = gui.panel(height: 84, shrink: 0, box: CARD)
      panel << U::Semantics.new(:slider, "Compare against #{scope.reference}", test_id: "sound-patch-reference-trace")
      bind_patch_cursor(panel, scope, reference: true)
      panel << U::ContentPaint.new { |canvas, width, height| paint_patch_scope(canvas, width, height, scope, reference: true) }
      gui.label(size: 11, revision: -> { @monitor.revision }) do
        scope.comparison.try(&.label) || "Play the patch to compare"
      end
      return unless ref = scope.reference_trace
      if scope.trace.try(&.event?) == ref.event?
        button(gui, ref.event? ? "First unmatched hit" : "Peak difference", "patch-scope-difference") { inspect_scope_difference }
      end
      gui.label(size: 11, color: MUTED) do
        if point = scope.reference_cursor
          ref.event? ? (point[:left] > 0 ? "Reference hit" : "No reference hit") : "Ref L #{point[:left].round(5)}   R #{point[:right].round(5)}"
        else
          ""
        end
      end
    end
  end
end
