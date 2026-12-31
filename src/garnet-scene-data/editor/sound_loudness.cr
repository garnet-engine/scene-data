require "./sound_true_peak"

module Garnet::Editor
  # ITU-R BS.1770-5 Annex 1, stereo at the monitor's fixed 48 kHz rate.
  # Accumulate power continuously, including render segments that never
  # reach the FFT display. Only evaluate the two gates on the UI read path.
  class SoundLoudness
    private HOP        = Audio::SAMPLE_RATE // 10
    private MOMENTARY  =  4
    private SHORT_TERM = 30
    private MAX_BLOCKS = 30 * 60 * 10 - MOMENTARY + 1
    private OFFSET     = -0.691
    private ABSOLUTE   = 10.0 ** ((-70.0 - OFFSET) / 10)

    record Reading, frames : Int64, momentary_lufs : Float64?, short_term_lufs : Float64?,
      integrated_lufs : Float64?, sample_peak_dbfs : Float64?, true_peak_dbtp : Float64?, true_peak_frame : Int64?, rolling : Bool do
      def snapshot
        {frames: frames, momentary_lufs: momentary_lufs, short_term_lufs: short_term_lufs,
         integrated_lufs: integrated_lufs, sample_peak_dbfs: sample_peak_dbfs, true_peak_dbtp: true_peak_dbtp, true_peak_frame: true_peak_frame, rolling: rolling}
      end
    end

    # Tables 1 and 2. Each channel has its own shelf and high-pass state.
    private class Weighting
      @s1 = 0.0
      @s2 = 0.0
      @h1 = 0.0
      @h2 = 0.0

      def reset
        @s1 = @s2 = @h1 = @h2 = 0.0
      end

      def apply(x)
        y = 1.53512485958697 * x + @s1
        @s1 = -2.69169618940638 * x + 1.69065929318241 * y + @s2
        @s2 = 1.19839281085285 * x - 0.73248077421585 * y
        z = y + @h1
        @h1 = -2.0 * y + 1.99004745483398 * z + @h2
        @h2 = y - 0.99007225036621 * z
        z
      end
    end

    @true_peak = SoundTruePeak.new
    @left = Weighting.new
    @right = Weighting.new
    @recent = Slice(Float64).new(SHORT_TERM)
    @blocks : Slice(Float64)
    @hops = 0_i64
    @partial = 0
    @power = 0.0
    @peak = 0.0
    @integrated : Float64?
    @dirty = false

    def initialize(max_blocks = MAX_BLOCKS)
      raise ArgumentError.new("Invalid loudness history") unless 1 <= max_blocks <= MAX_BLOCKS
      @blocks = Slice(Float64).new(max_blocks)
    end

    def reset
      @true_peak.reset
      @left.reset
      @right.reset
      @hops = 0_i64
      @partial = 0
      @power = @peak = 0.0
      @integrated = nil
      @dirty = false
    end

    def process(buffer : Slice(Float32))
      (buffer.size // 2).times do |i|
        l = buffer[2 * i].to_f64
        r = buffer[2 * i + 1].to_f64
        l = 0.0 unless l.finite?
        r = 0.0 unless r.finite?
        @peak = {@peak, l.abs, r.abs}.max
        @true_peak.process(l, r)
        a = @left.apply(l)
        b = @right.apply(r)
        @power += a * a + b * b
        @partial += 1
        finish_hop if @partial == HOP
      end
    end

    # Drain the interpolator only. Padding must never enter LUFS windows.
    def finish
      @true_peak.finish
    end

    private def finish_hop
      @recent[@hops % SHORT_TERM] = @power / HOP
      @partial = 0
      @power = 0.0
      @hops += 1
      return if @hops < MOMENTARY
      @blocks[(@hops - MOMENTARY) % @blocks.size] = mean(MOMENTARY)
      @dirty = true
    end

    private def mean(count)
      sum = 0.0
      count.times { |i| sum += @recent[(@hops - i - 1) % SHORT_TERM] }
      sum / count
    end

    private def gated_mean(threshold)
      sum = 0.0
      count = 0
      {@hops - MOMENTARY + 1, @blocks.size}.min.times do |i|
        power = @blocks[i]
        next unless power > threshold
        sum += power
        count += 1
      end
      count > 0 ? sum / count : 0.0
    end

    private def lufs(power)
      OFFSET + 10.0 * ::Math.log10(power) if power > 0
    end

    def reading
      if @dirty
        # Ten LU below the absolute-gated mean is a tenth of its power.
        relative = gated_mean(ABSOLUTE) / 10
        @integrated = lufs(gated_mean({relative, ABSOLUTE}.max))
        @dirty = false
      end
      momentary = lufs(mean(MOMENTARY)) if @hops >= MOMENTARY
      short = lufs(mean(SHORT_TERM)) if @hops >= SHORT_TERM
      peak = 20.0 * ::Math.log10(@peak) if @peak > 0
      Reading.new(@hops * HOP + @partial, momentary, short, @integrated, peak, @true_peak.dbtp, @true_peak.frame, @hops - MOMENTARY + 1 > @blocks.size)
    end
  end
end
