require "kino-mixer/clip_reader"
require "./jobs"

module Garnet::Editor
  # Keep asset identity and source metadata alongside Kino's mixer-frame measurements.
  record SoundWave, path : String, frames : Int64, source_rate : Int32, channels : Int32,
    peak : Float32, rms : Float64, peaks : Array(Float32), first : Int64 do
    BINS = Kino::Mixer::ClipReader::BINS

    def limit : Int64
      first + frames
    end

    def self.scan(source : Content::Source, path : String, progress : JobProgress? = nil, *, bins = BINS,
                  region : Audio::StreamRegion? = nil)
      with_reader(source, progress) do |reader, decoder|
        wave = reader.scan(region, bins: bins) do |frames|
          progress.try(&.check!)
          progress.message = "#{frames // Audio::SAMPLE_RATE} s analyzed" if progress && frames > 0
        end
        new(path, wave.frames, decoder.source_sample_rate, decoder.source_channels,
          wave.peak, wave.rms, wave.peaks, wave.first)
      end
    end

    def self.extract(source : Content::Source, asset : String, region : Audio::StreamRegion, progress : JobProgress)
      frames = region.limit - region.first
      raise ArgumentError.new("Select up to #{SoundTake::MINUTES} minutes to edit") if frames > SoundTake::LIMIT
      take = SoundTake.new(frames.to_i, origin: region, asset: asset)
      with_reader(source, progress) do |reader, _|
        reader.extract_to(take, region) do |written|
          progress.check!
          progress.report(written / frames, "Reading selection")
        end
      end
      take
    rescue error
      take.try(&.release)
      raise error
    end

    private def self.with_reader(source, progress, &)
      progress.try(&.check!)
      source.open do |io|
        decoder = Kino::Audio::Decoder.new(io, sample_rate: Audio::SAMPLE_RATE, channels: 2)
        yield Kino::Mixer::ClipReader.new(decoder, seekable: source.is_a?(Content::FileSource)), decoder
      end
    end
  end
end
