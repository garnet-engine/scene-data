require "./sound_loudness"

module Garnet::Editor
  record TakeAnalysis, reading : SoundLoudness::Reading, peak_frame : Int32?, clipped_frames : Int32 do
    def self.measure(source : TakeSource, progress : JobProgress, index = 0, total = 1)
      meter = SoundLoudness.new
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
      new(meter.reading, position, clipped)
    end

    def snapshot
      reading.snapshot.merge({peak_frame: peak_frame, clipped_frames: clipped_frames})
    end
  end

  class SoundMode
    @analysis_job : Job?
    @take_reports : Array(TakeAnalysis)?
    @target_lufs = -16.0

    private def setup_take_analysis(commands)
      commands.register("sound.measure_take", "Measure edited take and stems", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { measure_take }
      commands.register("sound.cancel_measurement", "Cancel take measurement", category: "Sound", mode: "sound",
        enabled: -> { !!@analysis_job }) { @analysis_job.try(&.cancel) }
      commands.register("sound.select_take_peak", "Select around take peak", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!selected_report.try(&.peak_frame) }) { select_take_peak }
      commands.register("sound.select_true_peak", "Select around estimated true peak", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!selected_report.try(&.reading.true_peak_frame) }) { select_take_peak(interpolated: true) }
      commands.register("sound.match_loudness", "Match take loudness using selected stem", category: "Sound", mode: "sound",
        enabled: -> { can_match_loudness? }) { match_loudness(@target_lufs) }
      commands.register("sound.reset_take_gain", "Reset matched take gain", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!@monitor.mixer.take.try(&.gain_db) }) { edit_take(&.match_gain(nil)) }
    end

    private def take_analysis_state
      {analysis_job: @analysis_job.try(&.id), analysis: @take_reports.try(&.map(&.snapshot)), target_lufs: @target_lufs}
    end

    private def measure_take(message = "")
      return unless editable_take?
      sources = @monitor.mixer.takes.map(&.source)
      job = context.jobs.submit("Measure take", category: "audio") do |progress|
        sources.map_with_index do |source, i|
          progress.message = "Track #{i + 1} of #{sources.size}"
          TakeAnalysis.measure(source, progress, i, sources.size)
        end
      end
      @analysis_job = job
      @notice = message
      @seen = nil
      job.on_success { |reports| @take_reports = reports unless job.cancel_requested? }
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
      @take_reports.try(&.[@stem_index]?)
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
      reports = @take_reports || return
      integrated = selected_report.try(&.reading.integrated_lufs) || return
      peak = reports.compact_map(&.reading.true_peak_dbtp).max
      @target_lufs = target
      requested = target - integrated
      ceiling = -1.0 - peak
      delta = {requested, ceiling}.min
      gain = @monitor.mixer.takes.first.output_gain_db + delta
      edit_take(&.match_gain(gain))
      measure_take(requested > ceiling ? "Gain limited by the −1 dBTP true peak ceiling" : "")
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
      if can_match_loudness?
        field = frame_field(gui, "Target", @target_lufs)
        gui.label("LUFS", size: 11, color: MUTED)
        button(gui, multitrack? ? "Match all to this stem" : "Match loudness", "match-loudness", true) do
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
