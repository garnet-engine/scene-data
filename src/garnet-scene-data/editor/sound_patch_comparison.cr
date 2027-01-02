require "./sound_loudness"
require "./sound_take"

module Garnet::Editor
  class PatchComparison < Kino::Mixer::TakeComparison
    getter first : Int64
    getter a : Int32
    getter b : Int32

    def self.render_pair(left, right, a, b, window, progress)
      meter = SoundLoudness.new
      first = left.render(progress, window, 0, 2, meter)
      reading = meter.reading
      meter.reset
      second = right.render(progress, window, 1, 2, meter)
      new(first, second, a, b, reading, meter.reading)
    rescue error
      first.try(&.release)
      second.try(&.release)
      raise error
    end

    def initialize(left : SoundTake, right : SoundTake, @a : Int32, @b : Int32, reading_a = nil, reading_b = nil)
      @first = left.patch_first || 0_i64
      raise ArgumentError.new("Drafts must start together") unless left.patch_first == right.patch_first
      super(left, right, reading_a, reading_b)
    end

    def snapshot
      {a: a, b: b, selected: use_b? ? "B" : "A", match_peaks: matching.peaks?,
       match_loudness: matching.loudness?, difference: difference?,
       lufs_a: reading_a.try(&.integrated_lufs), lufs_b: reading_b.try(&.integrated_lufs),
       dbtp_a: reading_a.try(&.true_peak_dbtp), dbtp_b: reading_b.try(&.true_peak_dbtp),
       frames_a: @left.frames, frames_b: @right.frames, peak_a: @left.peak, peak_b: @right.peak}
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
        enabled: -> { !!comparison.try(&.can_match?) }) { toggle_comparison_match(:peaks) }
      commands.register("sound.match_patch_loudness", "Match patch drafts by integrated loudness", category: "Sound", mode: "sound",
        enabled: -> { !!comparison.try(&.can_match_loudness?) }) { toggle_comparison_match(:loudness) }
      commands.register("sound.patch_difference", "Listen to the difference between patch drafts", category: "Sound", mode: "sound",
        enabled: -> { !!comparison }) { toggle_comparison_difference }
    end

    private def cycle_comparison_reference
      @drafts.next_reference
      @seen = nil
    end

    private def select_comparison(use_b)
      pair = comparison || return
      pair.difference = false
      pair.use_b = use_b
      @seen = nil
    end

    private def toggle_comparison_match(kind : PatchComparison::Match)
      pair = comparison || return
      pair.matching = pair.matching == kind ? PatchComparison::Match::Off : kind
      @seen = nil
    end

    private def toggle_comparison_difference
      pair = comparison || return
      pair.difference = !pair.difference?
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

    private def comparison_readout(side, reading)
      "#{side}  #{loudness_level(reading.try(&.integrated_lufs))} LUFS  ·  #{loudness_level(reading.try(&.true_peak_dbtp))} dBTP"
    end

    private def playing_comparison_controls(gui, pair)
      gui.row(gap: 5, wrap: true, align: :center, shrink: 0) do
        button(gui, "A · Draft #{pair.a}", "compare-draft-a", !pair.difference? && !pair.use_b?) { select_comparison(false) }
        button(gui, "B · Draft #{pair.b}", "compare-draft-b", !pair.difference? && pair.use_b?) { select_comparison(true) }
        button(gui, "Difference", "patch-difference", pair.difference?) { toggle_comparison_difference }
        button(gui, "Stop A/B", "stop-patch-comparison") { stop; @seen = nil }
      end
      gui.row(gap: 5, wrap: true, align: :center, shrink: 0) do
        if pair.can_match?
          button(gui, "Match peaks", "match-patch-peaks", pair.matching.peaks?) { toggle_comparison_match(:peaks) }
        end
        if pair.can_match_loudness?
          button(gui, "Match loudness", "match-patch-loudness", pair.matching.loudness?) { toggle_comparison_match(:loudness) }
        else
          gui.label("LUFS needs 400 ms above the gate", size: 11, color: MUTED)
        end
      end
      gui.row(gap: 12, wrap: true, shrink: 0) do
        gui.label("Dry", size: 11, color: MUTED)
        gui.label(comparison_readout("A", pair.reading_a), size: 11, color: SIGNAL)
        gui.label(comparison_readout("B", pair.reading_b), size: 11, color: SIGNAL)
      end
    end

    private def patch_comparison_controls(gui)
      if pair = comparison
        playing_comparison_controls(gui, pair)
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
