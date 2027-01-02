require "./sound_loudness"
require "kino-dsp/stereo_analyzer"

module Garnet::Editor
  # Keep the bus identity and MCP snapshot in the editor.
  class SoundAnalyzer < Kino::DSP::StereoAnalyzer
    getter bus : String
    getter? post_fader : Bool

    def initialize(@bus, *, @post_fader = false)
    end

    def snapshot
      measure
      @spectrum.snapshot.merge({bus: @bus, stage: @post_fader ? "post_fader" : "post_inserts_pre_fader",
                                loudness: loudness.snapshot, frozen: @frozen})
    end
  end

  class SoundMonitor
    getter analyzer : SoundAnalyzer?

    @analysis_tap : Audio::BusTap?

    # Keep authored insert indices stable for snapshots and automation.
    def analyze(name : String?, *, post_fader = false)
      if tap = @analysis_tap
        @mixer.remove_tap(tap)
        @analysis_tap = nil
      elsif previous = @analyzer
        @mixer.effects(@buses[previous.bus]).delete(previous)
      end
      @analyzer = nil
      return unless name
      probe = SoundAnalyzer.new(name, post_fader: post_fader)
      if post_fader
        @analysis_tap = @mixer.tap_bus(@buses[name]) { |samples| probe.process(samples, Audio::SAMPLE_RATE) }
      else
        @mixer.add_effect(@buses[name], probe)
      end
      @analyzer = probe
    end
  end

  class SoundMode
    private alias ScopeDraw = Profiler::CanvasDraw

    private def setup_analyzer
      commands = context.commands
      commands.register("sound.analyzer", "Toggle stereo analyzer", category: "Sound", mode: "sound") { toggle_analyzer }
      commands.register("sound.analyzer_next", "Analyze next bus", category: "Sound", mode: "sound",
        enabled: -> { !!@monitor.analyzer }) { change_analysis_bus(1) }
      commands.register("sound.analyzer_stage", "Switch analyzer between pre- and post-fader", category: "Sound", mode: "sound",
        enabled: -> { !!@monitor.analyzer }) { change_analysis_stage }
      commands.register("sound.loudness_reset", "Reset loudness and both peak readings", category: "Sound", mode: "sound",
        enabled: -> { !!@monitor.analyzer }) { @monitor.analyzer.try(&.reset_loudness) }
      commands.register("sound.analyzer_freeze", "Freeze or resume analyzer", category: "Sound", mode: "sound",
        enabled: -> { !!@monitor.analyzer }) { freeze_analyzer }
      commands.register("sound.analyzer_clear", "Clear spectrum peaks", category: "Sound", mode: "sound",
        enabled: -> { !!@monitor.analyzer }) { @monitor.analyzer.try(&.clear_peaks) }
    end

    private def toggle_analyzer
      initial = current.try(&.kind) == "mixer" && !@scene_audition ? @route : "master"
      @monitor.analyze(@monitor.analyzer ? nil : initial)
      @seen = nil
    end

    private def change_analysis_bus(direction)
      probe = @monitor.analyzer || return
      names = @monitor.buses.keys
      index = names.index(probe.bus) || return
      @monitor.analyze(names[(index + direction) % names.size], post_fader: probe.post_fader?)
      @seen = nil
    end

    private def change_analysis_stage
      probe = @monitor.analyzer || return
      @monitor.analyze(probe.bus, post_fader: !probe.post_fader?)
      @seen = nil
    end

    private def freeze_analyzer
      @monitor.analyzer.try(&.toggle_freeze)
      @seen = nil
    end

    private def analyzer_panel(gui, probe)
      gui.row(align: :center, gap: 7, shrink: 0, wrap: true) do
        button(gui, "‹", "analyzer-prev") { change_analysis_bus(-1) }
        gui.label(probe.bus, size: 12)
        button(gui, "›", "analyzer-next") { change_analysis_bus(1) }
        button(gui, probe.post_fader? ? "Post-fader" : "Pre-fader", "analyzer-stage", probe.post_fader?) { change_analysis_stage }
        gui.label("L", size: 12, color: SIGNAL)
        gui.label("R", size: 12, color: PRIMARY)
        gui.label(size: 11) { analyzer_readout(probe) }
        gui.spacer
        button(gui, probe.frozen? ? "Resume" : "Freeze", "analyzer-freeze", probe.frozen?) { freeze_analyzer }
        button(gui, "Clear peaks", "analyzer-clear") { probe.clear_peaks }
      end
      gui.row(align: :center, gap: 8, shrink: 0, wrap: true) do
        gui.label("LUFS", size: 11, color: SIGNAL)
        gui.label(size: 11, width: 108, shrink: 0) { "Momentary  #{loudness_level(probe.loudness.momentary_lufs)}" }
        gui.label(size: 11, width: 108, shrink: 0) { "Short-term  #{loudness_level(probe.loudness.short_term_lufs)}" }
        gui.label(size: 11, width: 184, shrink: 0) { integrated_readout(probe.loudness) }
        gui.label(size: 11, width: 160, shrink: 0) { "Sample peak  #{loudness_level(probe.loudness.sample_peak_dbfs)} dBFS" }
        gui.label(size: 11, width: 152, shrink: 0) { "True peak  #{loudness_level(probe.loudness.true_peak_dbtp)} dBTP" }
        gui.spacer
        button(gui, "Reset loudness", "loudness-reset") { probe.reset_loudness }
      end
      spectrum_plot(gui, "sound-spectrum", "Inspect frequency band") do
        probe.measure
        probe.spectrum
      end
    end

    private def spectrum_plot(gui, id, label, &read : -> SoundAnalyzer::Spectrum?)
      plot = gui.panel(height: 112, shrink: 0, box: CARD)
      plot << U::Semantics.new(:slider, label, test_id: id)
      plot << U::Interactive.new
      plot << U::ContentPaint.new do |canvas, width, height|
        read.call.try { |spectrum| paint_analyzer(canvas, width, height, spectrum) }
      end
      state = plot[U::Interactive].state
      {U::EventKind::PointerDown, U::EventKind::PointerMove}.each do |kind|
        state.on(kind) do |event|
          next unless kind.pointer_down? || state.pressed?
          point = event.local_position || next
          next unless event.target_width > 48
          read.call.try(&.inspect_band((point[0] - 32) / (event.target_width - 48)))
        end
      end
    end

    private def loudness_level(value)
      value && value > -120 ? value.round(1).to_s : "—"
    end

    private def integrated_readout(report)
      span = report.rolling ? "last 30 min" : "#{(report.frames / Audio::SAMPLE_RATE).round(1)} s"
      "Integrated  #{loudness_level(report.integrated_lufs)} (#{span})"
    end

    private def analyzer_readout(probe)
      probe.measure
      return "Play to measure the mix" if probe.frames == 0
      phase = probe.correlation.try(&.round(2).to_s) || "—"
      "#{spectrum_levels(probe)}   ·   Correlation  #{phase}"
    end

    private def spectrum_levels(probe)
      if index = probe.cursor
        lo = SoundAnalyzer.edge(index).round.to_i
        hi = SoundAnalyzer.edge(index + 1).round.to_i
        "#{lo}–#{hi} Hz   #{probe.left.levels[index].round(1)} / #{probe.right.levels[index].round(1)} dBFS"
      else
        left = probe.left.dominant.try(&.round.to_i.to_s) || "—"
        right = probe.right.dominant.try(&.round.to_i.to_s) || "—"
        "Peak  #{left} / #{right} Hz   ·   RMS  #{probe.left.rms.round(1)} / #{probe.right.rms.round(1)} dBFS"
      end
    end

    private def paint_analyzer(canvas, width, height, probe)
      return unless width > 90 && height > 30
      plot = width - 48_f32
      bottom = height - 18_f32
      step = plot / SoundAnalyzer::BANDS
      analyzer_grid(canvas, plot, bottom)
      if index = probe.cursor
        quad(canvas, 32 + index * step, 5, step, bottom - 5, ScopeDraw::SELECT_FILL)
      end
      {probe.left, probe.right}.each_with_index do |channel, side|
        color = side == 0 ? SIGNAL : PRIMARY
        bar = step * 0.44_f32
        channel.levels.each_with_index do |db, i|
          x = 32 + step * i + side * bar
          h = (1 - db / SoundAnalyzer::FLOOR).clamp(0.0, 1.0) * (bottom - 5)
          quad(canvas, x, bottom - h, bar, h, color)
          peak = channel.hold[i]
          next if peak <= SoundAnalyzer::FLOOR
          y = 5 + (peak / SoundAnalyzer::FLOOR).clamp(0.0, 1.0) * (bottom - 5)
          quad(canvas, x, y, bar, 1.5, peak >= 0 ? ScopeDraw::RED : color)
        end
      end
    end

    private def analyzer_grid(canvas, plot, bottom)
      5.times do |i|
        y = 5_f32 + i * (bottom - 5) / 4
        quad(canvas, 32, y, plot, 1, ScopeDraw::GRID_LINE)
        ScopeDraw.draw_text(canvas, context.font, (-24 * i).to_s, 5_f32, y - 5, 26_f32, color: MUTED)
      end
      {20, 80, 160, 300, 1000, 3000, 10000, 20000}.each_with_index do |freq, i|
        next if plot < 360 && i.odd?
        band = SoundAnalyzer.band_at(freq)
        low = SoundAnalyzer.edge(band)
        fraction = (freq - low) / (SoundAnalyzer.edge(band + 1) - low)
        x = 32_f32 + plot * ((band + fraction) / SoundAnalyzer::BANDS).to_f32
        quad(canvas, x, 5, 1, bottom - 5, ScopeDraw::GRID_LINE)
        label = freq >= 1000 ? "#{freq // 1000}k" : freq.to_s
        ScopeDraw.draw_text(canvas, context.font, label, x - 9, bottom + 2, 32_f32, color: MUTED)
      end
    end
  end
end
