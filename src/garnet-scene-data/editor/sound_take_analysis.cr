require "./sound_loudness"

module Garnet::Editor
  # Index the actual sum while measuring it. Adding individual peak bars
  # would miss phase cancellation. A 30-minute index uses about 2.6 MiB.
  class SumPeaks
    private BLOCK = 128
    @blocks : Slice(Float32)
    @full : TakeWave?

    def initialize(@frames : Int32)
      @blocks = Slice(Float32).new((@frames + BLOCK - 1) // BLOCK)
    end

    def observe(frame, amplitude)
      i = frame // BLOCK
      @blocks[i] = amplitude.clamp(0.0, 1.0).to_f32 if amplitude > @blocks[i]
    end

    def overview(region : Audio::StreamRegion?, &)
      if !region && (cached = @full)
        return cached
      end
      left = region.try(&.first.to_i) || 0
      right = region.try(&.limit.to_i) || @frames
      raise ArgumentError.new("Selection past end of sum") if right > @frames
      source = nil.as(TakeStream?)
      buffer = Slice(Float32).new(2 * BLOCK)
      wave = TakeWave.build(left, right, left, SoundWave::BINS, BLOCK) do |a, b|
        peak = 0_f32
        while a < b
          if a % BLOCK == 0 && a + BLOCK <= b
            peak = {peak, @blocks[a // BLOCK]}.max
            a += BLOCK
          else
            stream = source ||= yield
            size = {b - a, BLOCK - a % BLOCK}.min
            peak = {peak, partial_peak(stream, a, size, buffer)}.max
            a += size
          end
        end
        peak
      end
      @full = wave unless region
      wave
    end

    private def partial_peak(stream, first, size, buffer)
      samples = buffer[0, 2 * size]
      unless stream.seek(first.to_i64) && stream.render(samples, Audio::SAMPLE_RATE) == size
        raise IO::Error.new("Incomplete stem sum")
      end
      samples.max_of(&.abs).to_f32
    end
  end

  record TakeAnalysis, reading : SoundLoudness::Reading, peak_frame : Int32?, clipped_frames : Int32, sum_peaks : SumPeaks? = nil do
    def self.measure(source : TakeStream, progress : JobProgress, index = 0, total = 1)
      meter = SoundLoudness.new
      peaks = SumPeaks.new(source.frames) if source.is_a?(StemSum)
      buffer = Slice(Float32).new(8192)
      peak = 0.0
      position = nil
      clipped = 0
      done = 0
      until source.finished?
        progress.check!
        count = source.render_observed(buffer) do |frame, left, right|
          amplitude = {left.abs, right.abs}.max
          clipped += 1 if amplitude > 1
          peaks.try(&.observe(frame - source.start, amplitude))
          if amplitude > peak
            peak = amplitude
            position = frame
          end
        end
        meter.process(buffer[0, count * 2])
        done += count
        progress.report((index + done / source.frames) / total)
      end
      meter.finish
      new(meter.reading, position, clipped, peaks)
    end

    def snapshot
      reading.snapshot.merge({peak_frame: peak_frame, clipped_frames: clipped_frames})
    end
  end

  class SoundMode
    @analysis_job : Job?
    @take_reports : Array(TakeAnalysis)?
    @stem_sum : TakeAnalysis?
    @target_lufs = -16.0

    private def clear_take_analysis
      @take_reports = nil
      @stem_sum = nil
    end

    private def setup_take_analysis(commands)
      commands.register("sound.measure_take", "Measure edited take and stems", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { measure_take }
      commands.register("sound.cancel_measurement", "Cancel take measurement", category: "Sound", mode: "sound",
        enabled: -> { !!@analysis_job }) { @analysis_job.try(&.cancel) }
      commands.register("sound.select_take_peak", "Select around take peak", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!selected_report.try(&.peak_frame) }) { select_take_peak }
      commands.register("sound.select_true_peak", "Select around estimated true peak", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!selected_report.try(&.reading.true_peak_frame) }) { select_take_peak(interpolated: true) }
      commands.register("sound.match_loudness", "Match take loudness using selected stem or sum", category: "Sound", mode: "sound",
        enabled: -> { can_match_loudness? }) { match_loudness(@target_lufs) }
      commands.register("sound.fit_sum_peaks", "Reduce stem gain to fit the sum below −1 dBTP", category: "Sound", mode: "sound",
        enabled: -> { can_fit_sum? }) { fit_sum_peaks }
      commands.register("sound.reset_take_gain", "Reset matched take gain", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!@monitor.mixer.take.try(&.gain_db) }) { edit_take(&.match_gain(nil)) }
    end

    private def take_analysis_state
      sum = @stem_sum.try { |report| report.reading.snapshot.merge({peak_frame: report.peak_frame, over_frames: report.clipped_frames}) }
      {analysis_job: @analysis_job.try(&.id), analysis: @take_reports.try(&.map(&.snapshot)), target_lufs: @target_lufs,
       stem_sum: sum, sum_indices: sum_indices}
    end

    private def measure_take(message = "", *, sum = !!@stem_sum)
      return unless editable_take?
      sources = @monitor.mixer.takes.map(&.source)
      included = sum_indices if sum
      cached = @take_reports if sum
      job = context.jobs.submit(sum ? "Measure stem sum" : "Measure take", category: "audio") do |progress|
        total = (cached ? 0 : sources.size) + (included ? 1 : 0)
        reports = cached || sources.map_with_index do |source, i|
          progress.message = "Track #{i + 1} of #{sources.size}"
          TakeAnalysis.measure(source, progress, i, total)
        end
        if included
          progress.message = "Checking combined stems"
          combined = StemSum.new(included.map { |i| sources[i] })
          result = TakeAnalysis.measure(combined, progress, total - 1, total)
        end
        {reports, result}
      end
      @analysis_job = job
      @notice = message
      @seen = nil
      job.on_success do |result|
        @take_reports, @stem_sum = result unless job.cancel_requested?
      end
      job.on_failure { |error| problem(error) }
      job.on_finish do
        sources.clear
        @analysis_job = nil
        @seen = nil
      end
    rescue error
      problem(error)
    end

    private def selected_report
      @stem_sum || @take_reports.try(&.[@stem_index]?)
    end

    private def select_take_peak(*, interpolated = false)
      report = selected_report || return
      frame = (interpolated ? report.reading.true_peak_frame : report.peak_frame) || return
      radius = Audio::SAMPLE_RATE // 20
      set_take_region(Audio::StreamRegion.new({0, frame - radius}.max, {report.reading.frames, frame + radius}.min))
    end

    private def can_match_loudness?
      editable_take? && !!selected_report.try(&.reading.integrated_lufs) && !!@take_reports.try(&.all?(&.clipped_frames.zero?))
    end

    private def match_loudness(target : Float64?)
      return unless can_match_loudness?
      unless target && target.finite? && -70 <= target <= 0
        @notice = "Enter a target between −70 and 0 LUFS"
        return
      end
      integrated = selected_report.try(&.reading.integrated_lufs) || return
      @target_lufs = target
      requested = target - integrated
      ceiling = gain_headroom || return
      message = requested > ceiling ? "Gain limited by the −1 dBTP true peak ceiling" : ""
      apply_take_gain({requested, ceiling}.min, message)
    end

    private def gain_headroom
      reports = @take_reports || return
      peaks = reports.compact_map(&.reading.true_peak_dbtp)
      if summed_peak = @stem_sum.try(&.reading.true_peak_dbtp)
        peaks << summed_peak
      end
      peaks.max?.try { |peak| -1.0 - peak }
    end

    private def can_fit_sum?
      editable_take? && !!@stem_sum && !!@take_reports.try(&.all?(&.clipped_frames.zero?)) && !!gain_headroom.try { |db| db < -0.0001 }
    end

    private def fit_sum_peaks
      return unless can_fit_sum?
      delta = gain_headroom || return
      apply_take_gain(delta, "Reduced all stems by #{delta.abs.round(2)} dB")
    end

    private def apply_take_gain(delta, message)
      summed = !!@stem_sum
      gain = @monitor.mixer.takes.first.output_gain_db + delta
      edit_take(&.match_gain(gain))
      measure_take(message, sum: summed)
    end

    private def take_analysis_controls(gui, take)
      report = selected_report
      return unless report || take.gain_db
      gui.row(align: :center, gap: 7, shrink: 0, wrap: true) do
        if gain = take.gain_db
          button(gui, "Reset gain · #{gain.round(2)} dB", "reset-take-gain") { edit_take(&.match_gain(nil)) }
        end
        if report
          reading = report.reading
          gui.label("Integrated #{loudness_level(reading.integrated_lufs)} LUFS", size: 12, color: SIGNAL)
          if report.peak_frame
            button(gui, "Sample peak · #{loudness_level(reading.sample_peak_dbfs)} dBFS", "select-take-peak") { select_take_peak }
            button(gui, "True peak · #{loudness_level(reading.true_peak_dbtp)} dBTP", "select-true-peak",
              (reading.true_peak_dbtp || -1.0) > 0) { select_take_peak(interpolated: true) }
          end
          take_match_controls(gui)
        end
      end
    end

    private def take_match_controls(gui)
      button(gui, "Fit peaks · −1 dBTP", "fit-sum-peaks", true) { fit_sum_peaks } if can_fit_sum?
      if can_match_loudness?
        field = frame_field(gui, "Target", @target_lufs)
        gui.label("LUFS", size: 11, color: MUTED)
        label = multitrack? ? "Match all to this stem" : "Match loudness"
        button(gui, @stem_sum ? "Match all to sum" : label, "match-loudness", true) do
          match_loudness(field.buffer.text.strip.to_f64?)
        end
      elsif (count = @take_reports.try(&.sum(&.clipped_frames))) && count > 0
        gui.label("#{count} clipped frames across tracks · Normalize −1 dB then measure again", size: 11, color: PRIMARY)
      else
        gui.label("Matching needs 400 ms of audio above the loudness gate", size: 11, color: MUTED)
      end
    end
  end
end
