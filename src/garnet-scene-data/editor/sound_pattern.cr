module Garnet::Editor
  # The device can request several trigger intervals in one output block.
  # Split only at a trigger, so the bank sees the same clock and finished
  # voices it would see when rendering those intervals individually.
  class AuditionMixer < Audio::Mixer
    @tick : Proc(UInt64?)?
    @next_frame = 0_u64

    def repeating? : Bool
      !@tick.nil?
    end

    def cancel_pattern
      @tick = nil
    end

    def start_pattern(&tick : -> UInt64?)
      @tick = tick
      step_pattern(tick)
    end

    private def step_pattern(tick)
      if delay = tick.call
        @next_frame = sample_clock + delay.clamp(1_u64, UInt64::MAX)
      else
        cancel_pattern
      end
    end

    def render(output : Slice(Float32)) : Nil
      return super(output) unless repeating? && output.size.even?
      remaining = output
      while tick = @tick
        frames = @next_frame - sample_clock
        break if frames >= remaining.size // 2
        samples = frames.to_i * 2
        super(remaining[0, samples]) unless samples.zero?
        remaining = remaining[samples..]
        step_pattern(tick)
      end
      super(remaining)
    end
  end

  record SoundTrigger, frame : UInt64, group : String, clip : String?, gain : Float32?, pitch : Float32?, skipped : String? do
    def summary(rate, start)
      at = ((frame - start) / rate).round(3)
      return "#{at}s  ·  #{group}  ·  #{skipped}" if skipped
      "#{at}s  ·  #{File.basename(clip.to_s)}  ·  Gain #{gain.try(&.round(2))}  ·  Pitch #{pitch.try(&.round(2))}"
    end
  end
end
