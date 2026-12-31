require "./sound_stem_sum"

module Garnet::Editor
  # Only the dry preview wraps. The encoder always reads a finite TakeSource.
  class TakePreview < Audio::SoundSource
    enum Kind
      Once
      Loop
      Join
    end

    getter kind : Kind
    getter duration : Int32?
    @offset : Int32
    @cycle : Slice(Float32)?
    @cycle_index = 0

    def initialize(@source : TakeStream, @kind : Kind)
      @offset = 0
      case @kind
      when .once?
        @duration = @source.frames
      when .loop?
        # A tiny loop can cross a page boundary thousands of times per
        # second. Read it once, bounded by a single 64 KiB stereo page.
        if @source.frames <= TakeStorage::PAGE
          cycle = Slice(Float32).new(@source.frames * 2)
          @source.render(cycle, Audio::SAMPLE_RATE)
          @cycle = cycle
        end
      when .join?
        wing = {@source.frames, Audio::SAMPLE_RATE // 2}.min
        @duration = 2 * wing
        @offset = @source.frames - wing
        @source.seek(@offset.to_i64)
      end
    end

    # The device may still have a queue of rendered but unheard frames.
    def position(heard : Int64)
      heard = {heard, 0_i64}.max
      if @kind.once?
        @source.start + {heard, @source.frames}.min
      else
        if limit = @duration
          heard = {heard, limit}.min
        end
        @source.start + (@offset + heard) % @source.frames
      end
    end

    @written = 0

    def finished? : Bool
      @written == @duration
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      frames = output.size // 2
      if cycle = @cycle
        raise ArgumentError.new("Unexpected take sample rate") unless sample_rate == Audio::SAMPLE_RATE
        (frames * 2).times do |i|
          output[i] = cycle[@cycle_index]
          @cycle_index += 1
          @cycle_index = 0 if @cycle_index == cycle.size
        end
        return frames
      end
      if limit = @duration
        frames = {frames, limit - @written}.min
      end
      count = 0
      while count < frames
        @source.seek(0_i64) if @source.finished?
        count += @source.render(output[count * 2, (frames - count) * 2], sample_rate)
      end
      @written += count if @duration
      count
    end
  end

  # Compare the slope through the join with both adjacent slopes. Matching
  # amplitudes alone can splice a rising waveform onto a falling one.
  module TakeLoop
    def self.match_end(tracks : Array(SoundTake), span : Audio::StreamRegion)
      first, limit = span.first, span.limit
      radius = {Audio::SAMPLE_RATE // 100, (limit - first) // 4}.min
      return span if radius == 0
      start, stop = tracks.first.range
      low = limit - radius
      high = {limit + radius, stop - start}.min
      costs = Array(Float64).new((high - low + 1).to_i, 0.0)
      tracks.each do |track|
        head = samples(track, first, first + 2)
        tail = samples(track, low - 2, high)
        costs.size.times do |i|
          2.times do |channel|
            index = 2 * i + channel
            incoming = tail[index + 2] - tail[index]
            join = head[channel] - tail[index + 2]
            outgoing = head[channel + 2] - head[channel]
            costs[i] += (join - incoming).to_f64 ** 2 + (outgoing - join).to_f64 ** 2
          end
        end
      end
      best = costs.each_index.min_by { |i| {costs[i], (low + i - limit).abs} }
      Audio::StreamRegion.new(first, low + best)
    end

    private def self.samples(track, first, limit)
      source = track.source(Audio::StreamRegion.new(first, limit))
      buffer = Slice(Float32).new(source.frames * 2)
      source.render(buffer, Audio::SAMPLE_RATE)
      buffer
    end
  end
end
