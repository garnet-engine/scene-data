require "./sound_take_storage"
require "./sound_take_blend"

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
        @takes.each(&.release)
        @takes = [] of SoundTake
        return
      end
      takes.each do |track|
        next unless name = track.bus
        @recording_taps << tap_bus(buses[name], pre_fader: track.pre_fader?) { |samples| track.append(samples) }
      end
    end

    def buffer_recording(*, pages_per_track = TakeWriter::PAGES_PER_TRACK)
      return unless first = take
      return if !first.active? || first.writer
      writer = TakeWriter.new(pages_per_track * @takes.size)
      @takes.each(&.writer=(writer))
    end

    private def detach_taps
      @recording_taps.each { |tap| remove_tap(tap) }
      @recording_taps.clear
    end

    def render(output : Slice(Float32)) : Nil
      super
      return if @recording_taps.empty? && !take.try(&.active?)
      @takes.each { |track| track.append(output) unless track.bus }
      if error = @takes.find(&.storage_error).try(&.storage_error)
        # A failed write always stops at a whole page. Keep only the
        # common prefix, even if other taps already processed this buffer.
        frames = @takes.min_of(&.frames)
        @takes.each(&.finish_at(frames, error))
      end
      finish_take unless take.try(&.active?)
    end

    def finish_take(*, disarm = false)
      return unless first = take
      if first.frames > 0
        @takes.each(&.finish)
        first.writer.try(&.finish)
      elsif disarm
        @takes.each(&.release)
        @takes = [] of SoundTake
      else
        return
      end
      detach_taps
    end
  end

  class SoundTake
    MINUTES = 30
    LIMIT   = Audio::SAMPLE_RATE * 60 * MINUTES
    @storage_error : String?
    @reader : TakeStorage::Reader
    getter frames = 0
    getter? active = true
    getter peak = 0_f32
    getter? trim = false
    getter? normalize = false
    getter gain_db : Float64?
    getter? reversed = false
    getter fade_in_ms = 0
    getter fade_out_ms = 0
    getter origin : Audio::StreamRegion?
    getter asset : String?
    getter patch_first : Int64?
    getter bus : String?
    getter? pre_fader : Bool
    private BLOCK = 128
    private SILENCE = 0.00025_f32
    @crop : Tuple(Int32, Int32)?
    @blocks : Slice(Float32)

    record Edit, crop : Tuple(Int32, Int32)?, trim : Bool, linked_range : Tuple(Int32, Int32)?,
      normalize : Bool, linked_peak : Float32?, gain_db : Float64?, reversed : Bool, attack : Int32, release : Int32, blend : TakeBlend::Plan?

    def edit
      Edit.new(@crop, @trim, @linked_range, @normalize, @linked_peak, @gain_db, @reversed, @fade_in_ms, @fade_out_ms, @blend.try(&.plan))
    end

    def restore(edit : Edit, blend = blend_for(edit))
      @blend = blend
      @crop, @trim, @linked_range = edit.crop, edit.trim, edit.linked_range
      @normalize, @linked_peak, @gain_db = edit.normalize, edit.linked_peak, edit.gain_db
      @reversed, @fade_in_ms, @fade_out_ms = edit.reversed, edit.attack, edit.release
    end

    def initialize(@limit : Int32 = LIMIT, *, @origin : Audio::StreamRegion? = nil, @asset : String? = nil,
                   @patch_first : Int64? = nil,
                   @bus : String? = nil, @pre_fader : Bool = false, @storage : TakeStorage = TakeStorage.new)
      raise ArgumentError.new("Invalid recording length") unless (1..LIMIT).includes?(@limit)
      @reader = TakeStorage::Reader.new(@storage)
      @blocks = Slice(Float32).new((@limit + BLOCK - 1) // BLOCK)
    end

    delegate :writer, :writer=, to: @storage

    # Device counters belong to the whole audition. Only the leading
    # track records the change since this take began monitoring.
    @baseline : UInt64?
    getter underrun_frames : UInt64?

    def observe_output(stats : Audio::PlaybackStats, *, reset = false)
      @baseline = nil if reset
      baseline = @baseline ||= stats.underrun_frames
      @underrun_frames = stats.underrun_frames - baseline
    end

    def storage_error
      @storage_error || writer.try(&.error)
    end

    def finishing?
      !active? && !!writer.try { |worker| !worker.done? }
    end

    def append(output : Slice(Float32))
      return unless @active
      count = {output.size // 2, @limit - @frames}.min
      written = 0
      while written < count
        page = @storage.writable_page(@frames)
        start = @frames % TakeStorage::PAGE
        size = {count - written, TakeStorage::PAGE - start}.min
        size.times do |i|
          offset = 2 * (start + i)
          left = clean(output[2 * (written + i)])
          right = clean(output[2 * (written + i) + 1])
          page[offset] = left
          page[offset + 1] = right
          level = {left.abs, right.abs}.max.to_f32
          @peak = level if level > @peak
          bucket = (@frames + i) // BLOCK
          @blocks[bucket] = level if level > @blocks[bucket]
        end
        written += size
        @frames += size
      end
      finish if full?
    rescue error : IO::Error
      @storage_error = error.message || "Could not store take"
      finish
    end

    def finish_at(frames : Int32, @storage_error : String)
      return finish if @frames == frames
      @frames = frames
      @peak = peak_between(0, frames)
      finish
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
      @gain_db = nil
      @trim = !@trim
      @blend = nil
      @linked_peak = nil
    end

    @linked_peak : Float32?

    def toggle_normalize(@linked_peak : Float32? = nil)
      @gain_db = nil
      @normalize = !@normalize
    end

    def match_gain(@gain_db : Float64?)
      @normalize = false
      @linked_peak = nil
    end

    def toggle_reverse
      @gain_db = nil
      @reversed = !@reversed
    end

    def fades(fade_in_ms : Int32, fade_out_ms : Int32)
      unless (0..60_000).includes?(fade_in_ms) && (0..60_000).includes?(fade_out_ms)
        raise ArgumentError.new("Fade length must be between 0 and 60000 ms")
      end
      @gain_db = nil if @fade_in_ms != fade_in_ms || @fade_out_ms != fade_out_ms
      @fade_in_ms, @fade_out_ms = fade_in_ms, fade_out_ms
    end

    private def level(frame)
      left, right = @reader.frame(frame)
      {left.abs, right.abs}.max.to_f32
    end

    # Skip whole silent blocks, then resolve the boundary to an exact frame.
    def audible_range
      start, stop = @crop || {0, @frames}
      first, limit = start, stop
      while first < limit && (@blocks[first // BLOCK] <= SILENCE || level(first) <= SILENCE)
        bucket = first // BLOCK
        first = @blocks[bucket] <= SILENCE ? (bucket + 1) * BLOCK : first + 1
      end
      return if first >= limit
      while @blocks[(limit - 1) // BLOCK] <= SILENCE || level(limit - 1) <= SILENCE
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
    private def crop_bounds(region : Audio::StreamRegion)
      first, limit = range
      raise ArgumentError.new("Selection past end of take") if region.limit > limit - first
      if @reversed
        {limit - region.limit.to_i, limit - region.first.to_i}
      else
        {first + region.first.to_i, first + region.limit.to_i}
      end
    end

    def crop(region : Audio::StreamRegion)
      @crop = crop_bounds(region)
      reset_edges
    end

    private def reset_edges
      @gain_db = nil
      @blend = nil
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
      if (blend = @blend) && first < blend.limit && limit > blend.start
        left, right = {first, blend.start}.max, {limit, blend.limit}.min
        return {raw_peak(first, left), blend.peak(left, right), raw_peak(right, limit)}.max
      end
      raw_peak(first, limit)
    end

    private def raw_peak(first, limit)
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

    def overview(bins = SoundWave::BINS, *, region : Audio::StreamRegion? = nil)
      stream = source(region)
      first, limit = range
      left, right = region ? crop_bounds(region) : {first, limit}
      wave = TakeWave.build(left, right, stream.start, bins, BLOCK) do |a, b|
        center = (a + b - 1) // 2
        scale = stream.scale_at(@reversed ? limit - 1 - center : center - first)
        (peak_between(a, b) * scale).clamp(0.0, 1.0).to_f32
      end
      wave.peaks.reverse! if @reversed
      wave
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
       finishing: finishing?, pending_pages: writer.try(&.pending) || 0,
       capacity_pages: writer.try(&.capacity) || 0, peak_pending_pages: writer.try(&.high_water) || 0,
       underrun_frames: @underrun_frames, storage_error: storage_error, bus: @bus, pre_fader: @pre_fader,
       asset: @asset, patch_first: @patch_first, origin: @origin.try { |span| {first: span.first, limit: span.limit} },
       crossfade: crossfade, reversed: @reversed, fade_in_ms: @fade_in_ms, fade_out_ms: @fade_out_ms,
       sample_rate: Audio::SAMPLE_RATE, trim: @trim, normalize: @normalize, gain_db: @gain_db, first: first, limit: limit}
    end

    def output_gain_db
      if gain = @gain_db
        return gain
      end
      return 0.0 unless @normalize
      peak = @linked_peak || range_peak
      peak > 0 ? -1.0 - 20.0 * ::Math.log10(peak.to_f64) : 0.0
    end

    # Each playback and export has its own cursor and frozen edit settings.
    # The shared PCM stays read-only once the take is finished.
    def source(region : Audio::StreamRegion? = nil)
      raise ArgumentError.new("Finish recording first") if active? || finishing? || @frames == 0 || @storage.closed?
      first, limit = range
      gain = 10.0 ** (output_gain_db / 20)
      TakeSource.new(@storage, first, limit - first, @reversed, gain, @fade_in_ms, @fade_out_ms, region, @blend)
    end

    def encode(io, progress, index = 0, total = 1)
      source.encode(io, progress, index, total)
    end

    # Completed jobs keep their callbacks for the Jobs list.
    def release
      @blend = nil
      @reader.release
      @storage.close
      @blocks = Slice(Float32).empty
    end
  end

  record TakeWave, frames : Int64, peaks : Array(Float32), first : Int64 do
    def limit
      first + frames
    end

    # Storage coordinates can run backwards relative to the edited timeline.
    # On wide views align interior edges to the index, leaving at most two
    # partial blocks to resolve from the underlying audio.
    def self.build(left, right, start, bins, block, &)
      length = right - left
      count = {bins, length}.min
      a = left
      bars = Array(Float32).new(count) do |i|
        b = left + ((i + 1).to_i64 * length // count).to_i
        b -= b % block if length // count >= block && b < right
        peak = yield a, b
        a = b
        peak
      end
      new(length.to_i64, bars, start.to_i64)
    end
  end

  # Dry previews can seek within either a single edit or a sum of
  # synchronized edits. Positions are relative to the same take timeline.
  abstract class TakeStream < Audio::SoundSource
    abstract def frames : Int32
    abstract def start : Int32
    abstract def seek(frame : Int64) : Bool

    protected def render_export(buffer)
      render(buffer, Audio::SAMPLE_RATE)
    end

    def encode(io, progress, index = 0, total = 1)
      progress.check!
      seek(0_i64)
      encoder = Kino::WAV::Encoder.new(io, sample_rate: Audio::SAMPLE_RATE, channels: 2,
        format: Kino::WAV::SampleFormat::Float32, total_frames: frames.to_i64)
      progress.message = "Writing stereo WAV #{index + 1} of #{total}"
      buffer = Slice(Float32).new(8192)
      until finished?
        progress.check!
        count = render_export(buffer)
        encoder.write_interleaved(buffer[0, count * 2])
        progress.report((index + encoder.frames_written / frames) / total)
      end
      encoder.finish
      progress.check!
    end
  end

  # Read in output order so reversing a take preserves the stereo image and
  # the fade-in always belongs to the beginning of the resulting clip.
  class TakeSource < TakeStream
    @cursor = 0
    @attack : Int32
    @release : Int32
    getter frames : Int32
    getter start : Int32
    @total : Int32

    @reader : TakeStorage::Reader

    def initialize(storage : TakeStorage, @first : Int32, @total : Int32, @reversed : Bool, @gain : Float64,
                   fade_in_ms : Int32, fade_out_ms : Int32, region : Audio::StreamRegion? = nil, @blend : TakeBlend? = nil)
      @reader = TakeStorage::Reader.new(storage)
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

    def seek(frame : Int64) : Bool
      return false unless 0 <= frame <= @frames
      @cursor = frame.to_i
      true
    end

    def finished? : Bool
      @cursor == @frames
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      raise ArgumentError.new("Unexpected take sample rate") unless sample_rate == Audio::SAMPLE_RATE
      render_observed(output) { }
    end

    # Observe both channels before the final WAV/preview clamp. The block
    # is inlined away for ordinary playback and encoding.
    def render_observed(output : Slice(Float32), &) : Int32
      count = {output.size // 2, @frames - @cursor}.min
      count.times do |index|
        frame = @start + @cursor + index
        index_pcm = @first + (@reversed ? @total - 1 - frame : frame)
        left, right = if (blend = @blend) && blend.start <= index_pcm < blend.limit
                        blend.frame(index_pcm)
                      else
                        @reader.frame(index_pcm)
                      end
        scale = scale_at(frame)
        l, r = left * scale, right * scale
        yield frame, l, r
        output[index * 2] = l.clamp(-1.0, 1.0).to_f32
        output[index * 2 + 1] = r.clamp(-1.0, 1.0).to_f32
      end
      @cursor += count
      count
    end
  end
end
