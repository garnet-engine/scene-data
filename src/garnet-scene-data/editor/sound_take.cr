module Garnet::Editor
  # The master take follows final output clipping. A stem instead receives
  # every segment of its bus before downstream routing and master processing.
  class AuditionMixer < Audio::Mixer
    getter takes = [] of SoundTake
    @recording_taps = [] of Audio::BusTap

    def take
      @takes.first?
    end

    def attach_takes(takes : Array(SoundTake), buses : Hash(String, Audio::Bus))
      detach_taps
      @takes = takes
      return unless take.try(&.active?)
      # An armed set must survive a rebuild together or disarm together.
      if takes.any? { |track| track.bus.try { |name| !buses.has_key?(name) } }
        @takes = [] of SoundTake
        return
      end
      takes.each do |track|
        next unless name = track.bus
        @recording_taps << tap_bus(buses[name], pre_fader: track.pre_fader?) { |samples| track.append(samples) }
      end
    end

    private def detach_taps
      @recording_taps.each { |tap| remove_tap(tap) }
      @recording_taps.clear
    end

    def render(output : Slice(Float32)) : Nil
      super
      return if @takes.empty?
      @takes.each { |track| track.append(output) unless track.bus }
      detach_taps if !@recording_taps.empty? && !take.try(&.active?)
    end

    def finish_take(*, disarm = false)
      return unless first = take
      if first.frames > 0
        @takes.each(&.finish)
      elsif disarm
        @takes = [] of SoundTake
      else
        return
      end
      detach_taps
    end
  end

  class SoundTake
    LIMIT = Audio::SAMPLE_RATE * 60
    getter frames = 0
    getter? active = true
    getter peak = 0_f32
    getter? trim = false
    getter? normalize = false
    getter? reversed = false
    getter fade_in_ms = 0
    getter fade_out_ms = 0
    getter origin : Audio::StreamRegion?
    getter asset : String?
    getter bus : String?
    getter? pre_fader : Bool
    @first : Int32?
    @last = 0

    def initialize(@limit : Int32 = LIMIT, *, @origin : Audio::StreamRegion? = nil, @asset : String? = nil,
                   @bus : String? = nil, @pre_fader : Bool = false)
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

    @linked_range : Tuple(Int32, Int32)?

    def toggle_trim(@linked_range : Tuple(Int32, Int32)? = nil)
      @trim = !@trim
    end

    @linked_peak : Float32?

    def toggle_normalize(@linked_peak : Float32? = nil)
      @normalize = !@normalize
    end

    def toggle_reverse
      @reversed = !@reversed
    end

    def fades(fade_in_ms : Int32, fade_out_ms : Int32)
      unless (0..60_000).includes?(fade_in_ms) && (0..60_000).includes?(fade_out_ms)
        raise ArgumentError.new("Fade length must be between 0 and 60000 ms")
      end
      @fade_in_ms, @fade_out_ms = fade_in_ms, fade_out_ms
    end

    def audible_range
      if first = @first
        margin = Audio::SAMPLE_RATE // 100
        { {0, first - margin}.max, {@frames, @last + margin}.min }
      end
    end

    def range
      span = @linked_range || audible_range
      @trim && span ? span : {0, @frames}
    end

    def input_label
      @bus ? "#{@bus} · #{@pre_fader ? "pre-fader" : "post-fader"}" : "master"
    end

    def duration
      first, limit = range
      ((limit - first) / Audio::SAMPLE_RATE).round(3)
    end

    def snapshot
      first, limit = range
      {active: @active, full: full?, frames: @frames, max_frames: @limit, peak: @peak,
       bus: @bus, pre_fader: @pre_fader,
       asset: @asset, origin: @origin.try { |span| {first: span.first, limit: span.limit} },
       reversed: @reversed, fade_in_ms: @fade_in_ms, fade_out_ms: @fade_out_ms,
       sample_rate: Audio::SAMPLE_RATE, trim: @trim, normalize: @normalize, first: first, limit: limit}
    end

    # Each playback and export has its own cursor and frozen edit settings.
    # The shared PCM stays read-only once the take is finished.
    def source
      raise ArgumentError.new("Finish recording first") if active? || @frames == 0 || @samples.empty?
      first, limit = range
      peak = @linked_peak || @peak
      gain = @normalize && peak > 0 ? 10.0 ** (-1.0 / 20) / peak : 1.0
      TakeSource.new(@samples[first * 2, (limit - first) * 2], @reversed, gain, @fade_in_ms, @fade_out_ms)
    end

    def encode(io, progress)
      stream = source
      recording = Audio::Recording.new(Audio::SAMPLE_RATE, 2, stream.frames)
      buffer = Slice(Float32).new(8192)
      until stream.finished?
        progress.check!
        count = stream.render(buffer, Audio::SAMPLE_RATE)
        recording.append(buffer[0, count * 2])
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

  # Read in output order so reversing a take preserves the stereo image and
  # the fade-in always belongs to the beginning of the resulting clip.
  class TakeSource < Audio::SoundSource
    @cursor = 0
    @attack : Int32
    @release : Int32
    getter frames : Int32

    def initialize(@samples : Slice(Float32), @reversed : Bool, @gain : Float64, fade_in_ms : Int32, fade_out_ms : Int32)
      @frames = @samples.size // 2
      @attack = {fade_in_ms * (Audio::SAMPLE_RATE // 1000), @frames - 1}.min
      @release = {fade_out_ms * (Audio::SAMPLE_RATE // 1000), @frames - 1}.min
    end

    def finished? : Bool
      @cursor == @frames
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      raise ArgumentError.new("Unexpected take sample rate") unless sample_rate == Audio::SAMPLE_RATE
      count = {output.size // 2, @frames - @cursor}.min
      count.times do |index|
        frame = @cursor + index
        remaining = @frames - 1 - frame
        offset = 2 * (@reversed ? remaining : frame)
        scale = @gain
        scale *= frame / @attack if frame < @attack
        scale *= remaining / @release if remaining < @release
        output[index * 2] = (@samples[offset] * scale).clamp(-1.0, 1.0).to_f32
        output[index * 2 + 1] = (@samples[offset + 1] * scale).clamp(-1.0, 1.0).to_f32
      end
      @cursor += count
      count
    end
  end
end
