module Garnet::Editor
  # Both sides run on the same mixer clock. Read the shorter side only
  # until its end and wait for the longer side before wrapping either.
  class PatchComparison < Audio::SoundSource
    FADE = Audio::SAMPLE_RATE // 200
    getter frames : Int32
    getter first : Int64
    getter a : Int32
    getter b : Int32
    property? use_b = true
    property? match_peaks = false
    @blend : Int32 = FADE
    @gain_a : Float32
    @gain_b : Float32
    @match = 0
    @cursor = 0
    @scratch = Slice(Float32).new(4096)
    @source_a : TakePreview?
    @source_b : TakePreview?

    def self.render_pair(left, right, a, b, window, progress)
      first = left.render(progress, window, 0, 2)
      second = right.render(progress, window, 1, 2)
      new(first, second, a, b)
    rescue error
      first.try(&.release)
      second.try(&.release)
      raise error
    end

    def initialize(@left : SoundTake, @right : SoundTake, @a : Int32, @b : Int32)
      @first = @left.patch_first || 0_i64
      raise ArgumentError.new("Drafts must start together") unless @left.patch_first == @right.patch_first
      @frames = {@left.frames, @right.frames}.max
      @source_a = TakePreview.new(@left.source, :loop)
      @source_b = TakePreview.new(@right.source, :loop)
      # TakeSource clamps its output to full scale.
      peak_a = {@left.peak, 1_f32}.min
      peak_b = {@right.peak, 1_f32}.min
      peak = {peak_a, peak_b}.min
      @gain_a = peak > 0 ? peak / peak_a : 1_f32
      @gain_b = peak > 0 ? peak / peak_b : 1_f32
    end

    def can_match?
      @left.peak > 0 && @right.peak > 0
    end

    def snapshot
      {a: a, b: b, selected: use_b? ? "B" : "A", match_peaks: match_peaks?,
       frames_a: @left.frames, frames_b: @right.frames, peak_a: @left.peak, peak_b: @right.peak}
    end

    def finished? : Bool
      @source_a.nil?
    end

    def close : Nil
      return if finished?
      # Completed jobs retain their result. Drop both readers and their
      # cached loop pages along with the temporary files.
      @source_a = @source_b = nil
      @scratch = Slice(Float32).empty
      @left.release
      @right.release
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      source_a = @source_a || return 0
      source_b = @source_b || return 0
      raise ArgumentError.new("Expected stereo patch audio at 48 kHz") if output.size.odd? || sample_rate != Audio::SAMPLE_RATE
      done = 0
      while done < output.size
        count = {output.size - done, @scratch.size, (@frames - @cursor) * 2}.min
        left = @scratch[0, count]
        right = output[done, count]
        read_side(source_a, @left.frames, left)
        read_side(source_b, @right.frames, right)
        crossfade(left, right)
        @cursor = (@cursor + count // 2) % @frames
        done += count
      end
      done // 2
    end

    private def read_side(source, length, buffer)
      count = ((length - @cursor) * 2).clamp(0, buffer.size)
      source.render(buffer[0, count], Audio::SAMPLE_RATE) if count > 0
      buffer[count..].fill(0_f32) if count < buffer.size
    end

    # A five millisecond linear ramp keeps identical signals at unity.
    # Retarget the current ramp on a rapid second switch.
    private def crossfade(left, right)
      (right.size // 2).times do |frame|
        @blend = (@blend + (@use_b ? 1 : -1)).clamp(0, FADE)
        @match = (@match + (@match_peaks ? 1 : -1)).clamp(0, FADE)
        fraction = @blend.to_f32 / FADE
        amount = @match.to_f32 / FADE
        gain_a = (1 - fraction) * (1 - (1 - @gain_a) * amount)
        gain_b = fraction * (1 - (1 - @gain_b) * amount)
        index = frame * 2
        right[index] = left[index] * gain_a + right[index] * gain_b
        right[index + 1] = left[index + 1] * gain_a + right[index + 1] * gain_b
      end
    end
  end

  class SoundMode
    private def comparison
      @monitor.patch_preview.try(&.comparison)
    end

    private def can_compare_drafts?(mix = false)
      @drafts.size > 1 && !@patch_render_job && can_preview_patch?(mix: mix)
    end

    private def setup_patch_comparison(commands)
      commands.register("sound.compare_patch_drafts", "Loop patch drafts A/B", category: "Sound", mode: "sound",
        enabled: -> { can_compare_drafts? }) { compare_patch_drafts }
      commands.register("sound.mix_patch_drafts", "Loop patch drafts A/B through mixer", category: "Sound", mode: "sound",
        enabled: -> { can_compare_drafts?(true) }) { compare_patch_drafts(mix: true) }
      commands.register("sound.next_comparison_reference", "Choose next patch draft for A", category: "Sound", mode: "sound",
        enabled: -> { @drafts.size > 2 && can_compare_drafts?(true) && !comparison }) { cycle_comparison_reference }
      commands.register("sound.switch_patch_comparison", "Switch patch comparison A/B", category: "Sound", mode: "sound",
        enabled: -> { !!comparison }) { comparison.try { |pair| select_comparison(!pair.use_b?) } }
      commands.register("sound.match_patch_peaks", "Toggle peak matching for patch comparison", category: "Sound", mode: "sound",
        enabled: -> { !!comparison.try(&.can_match?) }) { toggle_comparison_peaks }
    end

    private def cycle_comparison_reference
      @drafts.next_reference
      @seen = nil
    end

    private def select_comparison(use_b)
      pair = comparison || return
      pair.use_b = use_b
      @seen = nil
    end

    private def toggle_comparison_peaks
      pair = comparison || return
      pair.match_peaks = !pair.match_peaks?
      @seen = nil
    end

    private def comparison_plan(file, patch, draft, number)
      seconds = render_limit(patch, draft.seconds)
      settings = render_settings(patch, draft.values, draft.stream, seconds, draft.hits.transform_values(&.text), draft.curves)
      patch_render_plan(file, patch, settings)
    rescue error : ArgumentError
      raise ArgumentError.new("Draft #{number} · #{error.message}")
    end

    def compare_patch_drafts(*, output = true, mix = false)
      file = current || return
      session = context.session || return
      reset_audition(file)
      return unless can_compare_drafts?(mix)
      patch = Audio::SoundPatch.from_json(file.document.tree)
      a, b = @drafts.reference + 1, @drafts.index + 1
      left = comparison_plan(file, patch, @drafts.comparison_draft, a)
      right = comparison_plan(file, patch, current_patch_draft, b)
      window = patch_window if @patch_window
      bus = patch.bus if mix
      @monitor.stop
      job = context.jobs.submit("Compare drafts #{a} and #{b}", category: "audio") do |progress|
        PatchComparison.render_pair(left, right, a, b, window, progress)
      end
      track_patch_render(job, true)
      job.on_success do |pair|
        if job.cancel_requested? || !session.same?(context.session) || !claim_patch_preview?(job, file, bus)
          pair.close
        else
          play_comparison(pair, bus, output)
        end
      end
    rescue error
      problem(error)
    end

    private def play_comparison(pair, bus, output)
      @monitor.preview_comparison(pair, bus)
      @monitor.listen if output
    rescue error
      problem(error)
    end

    private def patch_comparison_controls(gui)
      if pair = comparison
        gui.row(gap: 5, wrap: true, align: :center, shrink: 0) do
          button(gui, "A · Draft #{pair.a}", "compare-draft-a", !pair.use_b?) { select_comparison(false) }
          button(gui, "B · Draft #{pair.b}", "compare-draft-b", pair.use_b?) { select_comparison(true) }
          if pair.can_match?
            button(gui, "Match peaks", "match-patch-peaks", pair.match_peaks?) { toggle_comparison_peaks }
          end
          button(gui, "Stop A/B", "stop-patch-comparison") { stop; @seen = nil }
        end
      elsif can_compare_drafts?(true)
        gui.row(gap: 5, wrap: true, align: :center, shrink: 0) do
          reference = "A · Draft #{@drafts.reference + 1}"
          if @drafts.size > 2
            button(gui, "#{reference} ›", "next-comparison-reference") { cycle_comparison_reference }
          else
            gui.label(reference, size: 11, color: MUTED)
          end
          gui.label("B · Draft #{@drafts.index + 1}", size: 11, color: MUTED)
          if can_compare_drafts?
            button(gui, "Loop A/B", "compare-patch-drafts") { compare_patch_drafts }
          end
          button(gui, "A/B in mix", "mix-patch-drafts") { compare_patch_drafts(mix: true) }
        end
      end
    end
  end
end
