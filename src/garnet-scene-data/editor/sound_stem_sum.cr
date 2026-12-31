require "./sound_take"

module Garnet::Editor
  # Sum the exact samples of the individual WAV exports in arm order.
  # Analysis needs the full floating-point result, even above full scale.
  # Only listening through the dry preview clamps the combined signal.
  class StemSum < TakeStream
    getter frames : Int32
    getter start : Int32
    @cursor = 0
    @scratch = Slice(Float32).new(8192)

    def initialize(@sources : Array(TakeSource))
      raise ArgumentError.new("Choose at least two stems") if @sources.size < 2
      @frames = @sources.first.frames
      @start = @sources.first.start
      unless @sources.all? { |source| source.frames == @frames && source.start == @start }
        raise ArgumentError.new("Stem ranges must agree")
      end
      seek(0_i64)
    end

    def seek(frame : Int64) : Bool
      return false unless 0 <= frame <= @frames
      @sources.each(&.seek(frame))
      @cursor = frame.to_i
      true
    end

    def finished? : Bool
      @cursor == @frames
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      raise ArgumentError.new("Unexpected take sample rate") unless sample_rate == Audio::SAMPLE_RATE
      count = render_observed(output) { }
      (count * 2).times { |i| output[i] = output[i].clamp(-1_f32, 1_f32) }
      count
    end

    # A selected excerpt may be clean even if the full sum overloads.
    # Reject a clipped copy before publishing any part of it.
    protected def render_export(buffer)
      render_observed(buffer) do |_, left, right|
        if left.abs > 1 || right.abs > 1
          raise ArgumentError.new("The selected sum clips · Fit peaks before saving")
        end
      end
    end

    def render_observed(output : Slice(Float32), &) : Int32
      count = {output.size // 2, @frames - @cursor}.min
      done = 0
      while done < count
        size = {count - done, @scratch.size // 2}.min
        block = output[done * 2, size * 2]
        block.fill(0_f32)
        samples = @scratch[0, size * 2]
        @sources.each do |source|
          raise IO::Error.new("Incomplete stem") unless source.render(samples, Audio::SAMPLE_RATE) == size
          samples.size.times { |i| block[i] += samples[i] }
        end
        size.times { |i| yield @start + @cursor + done + i, block[2 * i].to_f64, block[2 * i + 1].to_f64 }
        done += size
      end
      @cursor += count
      count
    end
  end
end
