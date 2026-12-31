require "./jobs"

module Garnet::Editor
  # A compact overview in mixer frames. Only the decoder and one PCM block
  # live on the worker. No decoder or full-length PCM reaches the UI thread.
  record SoundWave, path : String, frames : Int64, source_rate : Int32, channels : Int32,
    peak : Float32, rms : Float64, peaks : Array(Float32), first : Int64 do
    BINS = 192

    def limit : Int64
      first + frames
    end

    def self.scan(source : Content::Source, path : String, progress : JobProgress? = nil, *, bins = BINS,
                  region : Audio::StreamRegion? = nil)
      raise ArgumentError.new("Invalid waveform size") unless (1..4096).includes?(bins)
      with_decoder(source, region, progress) do |decoder|
        wave = scan_blocks(path, decoder, progress, bins, region)
        raise ArgumentError.new("Selection past end of clip") if region && wave.limit != region.limit
        wave
      end
    end

    # Decode just the selected mixer frames, even in long streaming assets.
    def self.extract(source : Content::Source, asset : String, region : Audio::StreamRegion, progress : JobProgress)
      frames = region.limit - region.first
      raise ArgumentError.new("Select up to #{SoundTake::MINUTES} minutes to edit") if frames > SoundTake::LIMIT
      take = SoundTake.new(frames.to_i, origin: region, asset: asset)
      with_decoder(source, region, progress) do |decoder|
        buffer = Slice(Float32).new(8192)
        while (count = read_block(decoder, buffer, region)) > 0
          progress.check!
          take.append(buffer[0, count * 2])
          if failure = take.storage_error
            raise IO::Error.new(failure)
          end
          progress.report(take.frames / frames, "Reading selection")
        end
        raise ArgumentError.new("Selection past end of clip") unless take.full?
        take
      end
    rescue error
      take.try(&.release)
      raise error
    end

    private def self.with_decoder(source, region, progress, &)
      progress.try(&.check!)
      source.open do |io|
        decoder = Kino::Audio::Decoder.new(io, sample_rate: Audio::SAMPLE_RATE, channels: 2)
        if region && region.first > 0
          if source.is_a?(Content::FileSource)
            decoder.seek(region.first)
          else
            skip_frames(decoder, region.first, progress)
          end
        end
        yield decoder
      end
    end

    # Content readers need only provide sequential access. Skip in mixer
    # frames on those sources so resampling and cancellation still work.
    private def self.skip_frames(decoder, first, progress)
      scratch = Slice(Float32).new(8192)
      while decoder.current_frame < first
        progress.try(&.check!)
        count = {first - decoder.current_frame, scratch.size // 2}.min.to_i
        if decoder.read(scratch[0, count * 2]) == 0
          raise ArgumentError.new("Selection past end of clip")
        end
      end
    end

    private def self.read_block(decoder, buffer, region)
      return decoder.read(buffer) unless region
      count = {region.limit - decoder.current_frame, buffer.size // 2}.min
      count > 0 ? decoder.read(buffer[0, count.to_i * 2]) : 0
    end

    private def self.scan_blocks(path, decoder, progress, bins, region)
      buffer = Slice(Float32).new(8192)
      buckets = Array(Float32).new(bins * 4, 0_f32)
      stride = 1_i64
      frames = 0_i64
      energy = 0.0
      while (count = read_block(decoder, buffer, region)) > 0
        progress.try(&.check!)
        count.times do |i|
          if frames == buckets.size * stride
            compact(buckets)
            stride *= 2
          end
          left, right = buffer[2 * i], buffer[2 * i + 1]
          energy += left.to_f64 * left + right.to_f64 * right
          index = (frames // stride).to_i
          buckets[index] = {buckets[index], left.abs, right.abs}.max.to_f32
          frames += 1
        end
        progress.message = "#{frames // Audio::SAMPLE_RATE} s analyzed" if progress
      end
      raise ArgumentError.new("No audio frames in clip") if frames == 0
      peak = buckets.max
      bars = Array(Float32).new(bins) do |i|
        first = (i * frames // bins) // stride
        last = (((i + 1) * frames - 1) // bins) // stride
        best = 0_f32
        (first..last).each { |j| best = {best, buckets[j]}.max }
        peak > 0 ? best / peak : 0_f32
      end
      new(path, frames, decoder.source_sample_rate, decoder.source_channels,
        peak, ::Math.sqrt(energy / (frames * 2)), bars, region.try(&.first) || 0_i64)
    end

    # Duration is unknown on some codecs. Pair neighboring maxima whenever
    # the available buckets fill, preserving transients without a second pass.
    private def self.compact(buckets)
      half = buckets.size // 2
      half.times do |i|
        buckets[i] = {buckets[i * 2], buckets[i * 2 + 1]}.max
      end
      half.times { |i| buckets[half + i] = 0_f32 }
    end
  end
end
