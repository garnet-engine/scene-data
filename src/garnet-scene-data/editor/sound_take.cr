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
    LIMIT   = Audio::SAMPLE_RATE * 60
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
    private BLOCK = 128
    private SILENCE = 0.00025_f32
    @crop : Tuple(Int32, Int32)?
    @blocks : Slice(Float32)

    record Edit, crop : Tuple(Int32, Int32)?, trim : Bool, linked_range : Tuple(Int32, Int32)?,
      normalize : Bool, linked_peak : Float32?, reversed : Bool, attack : Int32, release : Int32

    def edit
      Edit.new(@crop, @trim, @linked_range, @normalize, @linked_peak, @reversed, @fade_in_ms, @fade_out_ms)
    end

    def restore(edit : Edit)
      @crop, @trim, @linked_range = edit.crop, edit.trim, edit.linked_range
      @normalize, @linked_peak = edit.normalize, edit.linked_peak
      @reversed, @fade_in_ms, @fade_out_ms = edit.reversed, edit.attack, edit.release
    end

    def initialize(@limit : Int32 = LIMIT, *, @origin : Audio::StreamRegion? = nil, @asset : String? = nil,
                   @bus : String? = nil, @pre_fader : Bool = false)
      raise ArgumentError.new("Invalid recording length") unless (1..LIMIT).includes?(@limit)
      @samples = Slice(Float32).new(@limit * 2)
      @blocks = Slice(Float32).new((@limit + BLOCK - 1) // BLOCK)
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
        bucket = (@frames + i) // BLOCK
        @blocks[bucket] = level if level > @blocks[bucket]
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

    private def level(frame)
      {@samples[frame * 2].abs, @samples[frame * 2 + 1].abs}.max.to_f32
    end

    # Skip whole silent blocks, then resolve the boundary to an exact frame.
    def audible_range
      start, stop = @crop || {0, @frames}
      first, limit = start, stop
      while first < limit && level(first) <= SILENCE
        bucket = first // BLOCK
        first = @blocks[bucket] <= SILENCE ? (bucket + 1) * BLOCK : first + 1
      end
      return if first >= limit
      while level(limit - 1) <= SILENCE
        bucket = (limit - 1) // BLOCK
        limit = @blocks[bucket] <= SILENCE ? bucket * BLOCK : limit - 1
      end
      margin = Audio::SAMPLE_RATE // 100
      { {start, first - margin}.max, {stop, limit + margin}.min }
    end

    def range
      return @linked_range || audible_range || @crop || {0, @frames} if @trim
      @crop || {0, @frames}
    end

    # Selections are relative to what the user hears, even after several
    # crops and changes of direction. The stored bounds always refer to PCM.
    def crop(region : Audio::StreamRegion)
      first, limit = range
      raise ArgumentError.new("Selection past end of take") if region.limit > limit - first
      @crop = if @reversed
                {limit - region.limit.to_i, limit - region.first.to_i}
              else
                {first + region.first.to_i, first + region.limit.to_i}
              end
      @trim = false
      @linked_range = nil
      @linked_peak = nil
    end

    def range_peak
      first, limit = range
      first == 0 && limit == @frames ? @peak : peak_between(first, limit)
    end

    # The same small peak index serves waveform bins and linked normalization.
    # Read individual frames only in the partial blocks at each edge.
    private def peak_between(first, limit)
      best = 0_f32
      while first < limit
        if first % BLOCK == 0 && first + BLOCK <= limit
          best = {best, @blocks[first // BLOCK]}.max
          first += BLOCK
        else
          best = {best, level(first)}.max
          first += 1
        end
      end
      best
    end

    def link_peak(@linked_peak : Float32)
    end

    def overview(bins = SoundWave::BINS)
      stream = source
      first, limit = range
      count = {bins, stream.frames}.min
      bars = Array(Float32).new(count) do |i|
        left = i * stream.frames // count
        right = (i + 1) * stream.frames // count
        peak = @reversed ? peak_between(limit - right, limit - left) : peak_between(first + left, first + right)
        (peak * stream.scale_at((left + right - 1) // 2)).clamp(0.0, 1.0).to_f32
      end
      TakeWave.new(stream.frames.to_i64, bars)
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
    def source(region : Audio::StreamRegion? = nil)
      raise ArgumentError.new("Finish recording first") if active? || @frames == 0 || @samples.empty?
      first, limit = range
      peak = @linked_peak || range_peak
      gain = @normalize && peak > 0 ? 10.0 ** (-1.0 / 20) / peak : 1.0
      TakeSource.new(@samples[first * 2, (limit - first) * 2], @reversed, gain, @fade_in_ms, @fade_out_ms, region)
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
      @blocks = Slice(Float32).empty
    end
  end

  record TakeWave, frames : Int64, peaks : Array(Float32) do
    def first
      0_i64
    end
  end

  # Read in output order so reversing a take preserves the stereo image and
  # the fade-in always belongs to the beginning of the resulting clip.
  class TakeSource < Audio::SoundSource
    @cursor = 0
    @attack : Int32
    @release : Int32
    getter frames : Int32
    @start : Int32
    @total : Int32

    def initialize(@samples : Slice(Float32), @reversed : Bool, @gain : Float64, fade_in_ms : Int32, fade_out_ms : Int32, region : Audio::StreamRegion? = nil)
      @total = @samples.size // 2
      raise ArgumentError.new("Selection past end of take") if region && region.limit > @total
      @start = region.try(&.first.to_i) || 0
      @frames = (region.try(&.limit.to_i) || @total) - @start
      @attack = {fade_in_ms * (Audio::SAMPLE_RATE // 1000), @total - 1}.min
      @release = {fade_out_ms * (Audio::SAMPLE_RATE // 1000), @total - 1}.min
    end

    def scale_at(frame)
      remaining = @total - 1 - frame
      scale = @gain
      scale *= frame / @attack if frame < @attack
      scale *= remaining / @release if remaining < @release
      scale
    end

    def finished? : Bool
      @cursor == @frames
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      raise ArgumentError.new("Unexpected take sample rate") unless sample_rate == Audio::SAMPLE_RATE
      count = {output.size // 2, @frames - @cursor}.min
      count.times do |index|
        frame = @start + @cursor + index
        offset = 2 * (@reversed ? @total - 1 - frame : frame)
        scale = scale_at(frame)
        output[index * 2] = (@samples[offset] * scale).clamp(-1.0, 1.0).to_f32
        output[index * 2 + 1] = (@samples[offset + 1] * scale).clamp(-1.0, 1.0).to_f32
      end
      @cursor += count
      count
    end
  end
end
