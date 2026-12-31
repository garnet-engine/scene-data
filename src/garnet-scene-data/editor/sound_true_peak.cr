module Garnet::Editor
  # ITU-R BS.1770-5 Annex 2, 48 kHz to 192 kHz. The four phases of
  # the 48-tap FIR are A, B, reversed B and reversed A. Floating point
  # processing needs no input attenuation or output compensation.
  class SoundTruePeak
    private A = StaticArray[
      0.001708984375, 0.010986328125, -0.0196533203125, 0.033203125, -0.0594482421875, 0.1373291015625,
      0.97216796875, -0.102294921875, 0.047607421875, -0.026611328125, 0.014892578125, -0.00830078125,
    ]
    private B = StaticArray[
      -0.0291748046875, 0.029296875, -0.0517578125, 0.089111328125, -0.16650390625, 0.465087890625,
      0.77978515625, -0.2003173828125, 0.1015625, -0.0582275390625, 0.0330810546875, -0.0189208984375,
    ]

    private class Channel
      @history = StaticArray(Float64, 12).new(0.0)

      def reset
        @history.fill(0.0)
      end

      def push(sample)
        a = b = c = d = 0.0
        # Shift from oldest to newest while accumulating all four
        # interpolants. Keep the hot path allocation-free.
        {% for i in 0...12 %}
          {% if i == 11 %}
            x = @history[0] = sample
          {% else %}
            x = @history[{{ 11 - i }}] = @history[{{ 10 - i }}]
          {% end %}
          a += x * A[{{ 11 - i }}]
          b += x * B[{{ 11 - i }}]
          c += x * B[{{ i }}]
          d += x * A[{{ i }}]
        {% end %}
        { {a.abs, b.abs}.max, {c.abs, d.abs}.max }
      end
    end

    @left = Channel.new
    @right = Channel.new
    @frames = 0_i64
    @peak = 0.0
    getter frame : Int64?

    def reset
      @left.reset
      @right.reset
      @frames = 0_i64
      @peak = 0.0
      @frame = nil
    end

    def process(left, right)
      # Never permit a lower estimate than the actual PCM sample peak.
      index = @frames
      @frames += 1
      observe({left.abs, right.abs}.max, index)
      interpolate(left, right, index)
    end

    def finish
      return if @frames == 0
      11.times { |i| interpolate(0.0, 0.0, @frames + i) }
    end

    private def interpolate(left, right, index)
      early_l, late_l = @left.push(left)
      early_r, late_r = @right.push(right)
      # Group delay is 23.5 high-rate samples. Locate the nearest
      # original frame, including peaks in the zero-extended edges.
      observe({early_l, early_r}.max, index - 6)
      observe({late_l, late_r}.max, index - 5)
    end

    private def observe(level, index)
      return unless level > @peak
      @peak = level
      @frame = index.clamp(0_i64, @frames - 1)
    end

    def dbtp
      20.0 * ::Math.log10(@peak) if @peak > 0
    end
  end
end
