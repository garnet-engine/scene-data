require "./sound_loudness"

module Garnet::Editor
  # A temporary last insert or a read-only post-fader tap. The editor reads
  # the latest window on the same thread as Device#pump.
  class SoundAnalyzer < Audio::Effect
    SIZE  =     4096
    BANDS =       60
    FLOOR =    -96.0
    LOW   =     20.0
    HIGH  = 20_000.0

    WINDOW = Slice(Float64).new(SIZE) { |i| Audio::FFT.blackman_window(i, SIZE) }
    # Keep every low band at least one mixer FFT bin wide. The rest use a
    # logarithmic scale. Precompute the mapping once for the 48 kHz monitor.
    STEP  = Audio::SAMPLE_RATE / SIZE
    EDGES = Array.new(BANDS + 1) { |i| {LOW + i * STEP, LOW * (HIGH / LOW) ** (i / BANDS)}.max }
    BINS  = Array.new(SIZE // 2) { |bin| band_at(bin * STEP) }

    class Channel
      getter levels = Array(Float64).new(BANDS, FLOOR)
      getter hold = Array(Float64).new(BANDS, FLOOR)
      getter dominant : Float64?
      getter peak = FLOOR
      getter rms = FLOOR

      def update(re, im, scale, rms)
        @rms = SoundAnalyzer.db(rms)
        @peak = FLOOR
        @dominant = nil
        @levels.fill(FLOOR)
        (1...(SIZE // 2)).each do |bin|
          hz = bin * STEP
          next unless LOW <= hz <= HIGH
          amplitude = ::Math.hypot(re[bin], im[bin]) * scale
          db = SoundAnalyzer.db(amplitude)
          if db > @peak
            @peak = db
            @dominant = hz
          end
          band = BINS[bin]
          @levels[band] = db if db > @levels[band]
        end
        BANDS.times { |i| @hold[i] = @levels[i] if @levels[i] > @hold[i] }
      end

      def snapshot
        {dominant_hz: @dominant, dominant_dbfs: @peak, rms_dbfs: @rms, bands_dbfs: @levels, hold_dbfs: @hold}
      end
    end

    getter bus : String
    getter? frozen = false
    getter spectrum = Spectrum.new
    delegate left, right, correlation, frames, cursor, inspect_band, to: @spectrum
    @ring = Slice(Float32).new(SIZE * 2)
    @write = 0
    @dirty = false
    @captured = 0

    getter? post_fader : Bool
    @meter = SoundLoudness.new
    @held : SoundLoudness::Reading?
    @ended = false

    def initialize(@bus, *, @post_fader = false)
    end

    def loudness
      @held || @meter.reading
    end

    def reset_loudness
      @meter.reset
      @held = @meter.reading if @frozen
    end

    # Keep the last reading on Stop, but don't splice two auditions together.
    def finish
      @meter.finish
      measure
      @ended = true
    end

    def process(buffer : Slice(Float32), sample_rate : Int32, channels : Int32 = 2) : Nil
      raise ArgumentError.new("Sound analyzer requires complete stereo frames") unless channels == 2 && buffer.size.even?
      return if buffer.empty?
      if @ended
        @write = @captured = 0
        @meter.reset
        @ended = false
      end
      @meter.process(buffer)
      count = {buffer.size, @ring.size}.min
      offset = buffer.size - count
      first = {count, @ring.size - @write}.min
      @ring[@write, first].copy_from(buffer[offset, first])
      @ring[0, count - first].copy_from(buffer[offset + first, count - first]) if first < count
      @write = (@write + count) % @ring.size
      @dirty = true
      @captured = {SIZE, @captured + count // 2}.min
    end

    def self.db(value)
      value > 0 ? {20.0 * ::Math.log10(value), FLOOR}.max : FLOOR
    end

    def self.band_at(hz)
      ((EDGES.bsearch_index { |edge| edge > hz } || EDGES.size) - 1).clamp(0, BANDS - 1)
    end

    def self.edge(index)
      EDGES[index]
    end

    def toggle_freeze
      measure
      @frozen = !@frozen
      @held = @frozen ? @meter.reading : nil
    end

    def clear_peaks
      measure
      @spectrum.clear_peaks
    end

    def measure
      return if @frozen || !@dirty
      @dirty = false
      start = @captured == SIZE ? @write : 0
      @spectrum.update(@captured) do |i|
        index = (start + 2 * i) % @ring.size
        {@ring[index].to_f64, @ring[index + 1].to_f64}
      end
    end

    def snapshot
      measure
      @spectrum.snapshot.merge({bus: @bus, stage: @post_fader ? "post_fader" : "post_inserts_pre_fader",
                                loudness: loudness.snapshot, frozen: @frozen})
    end

    # The bus tap and patch scope supply their own chronological stereo
    # samples. Only the reader performs transforms, never the audio callback.
    class Spectrum
      getter left = Channel.new
      getter right = Channel.new
      getter correlation : Float64?
      getter frames = 0
      getter cursor : Int32?
      @real_l = Slice(Float64).new(SIZE)
      @real_r = Slice(Float64).new(SIZE)
      @im = Slice(Float64).new(SIZE)

      def inspect_band(fraction)
        @cursor = 0 <= fraction <= 1 ? (fraction * BANDS).to_i.clamp(0, BANDS - 1) : nil
      end

      def clear_peaks
        @cursor = nil
        @left.hold.fill(FLOOR)
        @right.hold.fill(FLOOR)
      end

      def update(count, &)
        raise ArgumentError.new("Invalid spectrum length") unless 1 <= count <= SIZE
        @frames = count
        padding = (SIZE - count) // 2
        @real_l.fill(0.0)
        @real_r.fill(0.0)
        ll = rr = lr = sum_l = sum_r = 0.0
        count.times do |i|
          l, r = yield i
          @real_l[padding + i] = l
          @real_r[padding + i] = r
          sum_l += l
          sum_r += r
          ll += l * l
          rr += r * r
          lr += l * r
        end
        @correlation = ll > 0 && rr > 0 ? (lr / ::Math.sqrt(ll * rr)).clamp(-1.0, 1.0) : nil
        transform(@left, @real_l, padding, ll, sum_l / count)
        transform(@right, @real_r, padding, rr, sum_r / count)
      end

      private def transform(channel, real, padding, power, mean)
        # Compensate for the actual window sum on short, zero-padded captures.
        @im.fill(0.0)
        weight = 0.0
        @frames.times do |i|
          index = padding + i
          coefficient = WINDOW[index]
          real[index] = (real[index] - mean) * coefficient
          weight += coefficient
        end
        ::Garnet::Audio::FFT.transform!(real, @im)
        channel.update(real, @im, 2.0 / weight, ::Math.sqrt(power / @frames))
      end

      def snapshot
        {sample_rate: Audio::SAMPLE_RATE, fft_size: SIZE, frames: @frames, correlation: @correlation,
         band_edges_hz: EDGES, cursor: @cursor, left: @left.snapshot, right: @right.snapshot}
      end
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
