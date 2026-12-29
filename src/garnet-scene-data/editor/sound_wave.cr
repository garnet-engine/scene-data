require "./jobs"

module Garnet::Editor
  # A compact overview in mixer frames. Only the decoder and one PCM block
  # live on the worker. No decoder or full-length PCM reaches the UI thread.
  record SoundWave, path : String, frames : Int64, source_rate : Int32, channels : Int32,
    peak : Float32, rms : Float64, peaks : Array(Float32) do
    BINS = 192

    def self.scan(source : Content::Source, path : String, progress : JobProgress? = nil, *, bins = BINS)
      raise ArgumentError.new("Invalid waveform size") unless (1..4096).includes?(bins)
      progress.try(&.check!)
      source.open do |io|
        decoder = Kino::Audio::Decoder.new(io, sample_rate: Audio::SAMPLE_RATE, channels: 2)
        scan_blocks(path, decoder, progress, bins)
      end
    end

    private def self.scan_blocks(path, decoder, progress, bins)
      buffer = Slice(Float32).new(8192)
      buckets = Array(Float32).new(bins * 4, 0_f32)
      stride = 1_i64
      frames = 0_i64
      energy = 0.0
      while (count = decoder.read(buffer)) > 0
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
        peak, ::Math.sqrt(energy / (frames * 2)), bars)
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
