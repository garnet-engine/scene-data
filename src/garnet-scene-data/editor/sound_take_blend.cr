module Garnet::Editor
  # Work in original PCM coordinates. The two windows always run forwards
  # from late to early material, even when playback runs backwards.
  class TakeBlend
    MAX_FRAMES = Audio::SAMPLE_RATE // 2
    record Plan, first : Int32, limit : Int32, frames : Int32, at_end : Bool
    getter plan : Plan
    getter start : Int32
    getter limit : Int32
    @pcm : Slice(Float32)

    def initialize(@plan : Plan, storage : TakeStorage)
      length = @plan.frames
      @start = @plan.at_end ? @plan.limit - length : @plan.first
      @limit = @start + length
      # Independent cursors avoid thrashing between distant storage pages.
      late = TakeStorage::Reader.new(storage)
      early = TakeStorage::Reader.new(storage)
      offset = @plan.at_end ? -length : 0
      @pcm = Slice(Float32).new(2 * length)
      length.times do |i|
        a, b = late.frame(@plan.limit + offset + i)
        c, d = early.frame(@plan.first + offset + i)
        # Complementary smoothstep weights preserve identical signals and
        # give both ends of the transition a flat gain slope.
        t = i / (length - 1)
        w = t * t * (3 - 2 * t)
        @pcm[2 * i] = (a * (1 - w) + c * w).to_f32
        @pcm[2 * i + 1] = (b * (1 - w) + d * w).to_f32
      end
    end

    def frame(index : Int32)
      offset = 2 * (index - @start)
      {@pcm[offset], @pcm[offset + 1]}
    end

    def peak(first, stop)
      peak = 0_f32
      (2 * (first - @start)...2 * (stop - @start)).each do |i|
        peak = {peak, @pcm[i].abs}.max.to_f32
      end
      peak
    end
  end

  class SoundTake
    @blend : TakeBlend?

    def blend_limit(region : Audio::StreamRegion?)
      return 0 if @blend
      first, limit = range
      size = limit - first
      return {TakeBlend::MAX_FRAMES, size // 2}.min unless region
      return 0 if region.limit > size
      available = {region.first, size - region.limit}.max
      {TakeBlend::MAX_FRAMES, available, (region.limit - region.first) // 2}.min.to_i
    end

    def prepare_blend(region : Audio::StreamRegion?, frames : Int32)
      unless 2 <= frames <= blend_limit(region)
        raise ArgumentError.new("Insufficient audio for this crossfade")
      end
      first, limit = range
      # Overlap consumes the first N frames. A selection instead borrows
      # material from outside it, leaving the exact loop period intact.
      span = region || Audio::StreamRegion.new(frames, limit - first)
      start, stop = crop_bounds(span)
      use_lead = span.first >= frames
      plan = TakeBlend::Plan.new(start, stop, frames, @reversed ? !use_lead : use_lead)
      TakeBlend.new(plan, @storage)
    end

    def apply_blend(blend : TakeBlend)
      @crop = {blend.plan.first, blend.plan.limit}
      reset_edges
      @blend = blend
      fades(0, 0)
    end

    def blend_for(edit : Edit)
      return unless plan = edit.blend
      return @blend if @blend.try(&.plan) == plan
      TakeBlend.new(plan, @storage)
    end

    def crossfade
      @blend.try do |blend|
        {frames: blend.plan.frames, edge: blend.plan.at_end == @reversed ? "start" : "end"}
      end
    end
  end
end
