module Garnet::Editor
  # The device pumps this same mixer. Copy the final interleaved output once,
  # after all automation, ducking, effects, sends and the master fader.
  class AuditionMixer < Audio::Mixer
    property take : SoundTake?

    def render(output : Slice(Float32)) : Nil
      super
      @take.try(&.append(output))
    end

    def finish_take(*, disarm = false)
      return unless take = @take
      if take.frames > 0
        take.finish
      elsif disarm
        @take = nil
      end
    end
  end

  class SoundTake
    LIMIT = Audio::SAMPLE_RATE * 60
    getter frames = 0
    getter? active = true
    getter peak = 0_f32
    getter? trim = false
    getter? normalize = false
    @first : Int32?
    @last = 0

    def initialize(@limit : Int32 = LIMIT)
      raise ArgumentError.new("Invalid recording length") unless (1..LIMIT).includes?(@limit)
      @samples = Slice(Float32).new(@limit * 2)
    end

    def append(output : Slice(Float32))
      return unless @active
      count = {output.size // 2, @limit - @frames}.min
      count.times do |i|
        offset = 2 * (@frames + i)
        left = clean(output[2 * i])
        right = clean(output[2 * i + 1])
        @samples[offset] = left
        @samples[offset + 1] = right
        level = {left.abs, right.abs}.max.to_f32
        @peak = level if level > @peak
        if level > 0.00025_f32
          @first ||= @frames + i
          @last = @frames + i + 1
        end
      end
      @frames += count
      finish if full?
    end

    private def clean(sample)
      sample.finite? ? sample : 0_f32
    end

    def full?
      @frames == @limit
    end

    def finish
      @active = false
    end

    def toggle_trim
      @trim = !@trim
    end

    def toggle_normalize
      @normalize = !@normalize
    end

    def range
      if @trim && (first = @first)
        margin = Audio::SAMPLE_RATE // 100
        { {0, first - margin}.max, {@frames, @last + margin}.min }
      else
        {0, @frames}
      end
    end

    def duration
      first, limit = range
      ((limit - first) / Audio::SAMPLE_RATE).round(3)
    end

    def snapshot
      first, limit = range
      {active: @active, full: full?, frames: @frames, max_frames: @limit, peak: @peak,
       sample_rate: Audio::SAMPLE_RATE, trim: @trim, normalize: @normalize, first: first, limit: limit}
    end

    # Only called by the export job, while the take is sealed against edits.
    def encode(io, progress)
      raise ArgumentError.new("Finish recording first") if active? || @frames == 0
      first, limit = range
      gain = @normalize && @peak > 0 ? 10.0 ** (-1.0 / 20) / @peak : 1.0
      recording = Audio::Recording.new(Audio::SAMPLE_RATE, 2, limit - first)
      buffer = Slice(Float32).new(8192)
      cursor = first * 2
      while cursor < limit * 2
        progress.check!
        count = {buffer.size, limit * 2 - cursor}.min
        count.times { |i| buffer[i] = (@samples[cursor + i] * gain).to_f32 }
        recording.append(buffer[0, count])
        cursor += count
      end
      progress.report(0.5, "Writing stereo WAV")
      recording.write_wav(io, bits: 32)
      progress.check!
    end

    # Completed jobs keep their callbacks for the Jobs list.
    def release
      @samples = Slice(Float32).empty
    end
  end
end
