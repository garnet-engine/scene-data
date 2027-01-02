require "kino-mixer/takes/wav"

module Garnet::Editor
  alias TakeStorage = Kino::Mixer::TakeStorage
  alias TakeWriter = Kino::Mixer::TakeWriter
  alias TakeBlend = Kino::Mixer::TakeBlend
  alias TakeWave = Kino::Mixer::TakeWave
  alias TakePreview = Kino::Mixer::TakePreview
  alias TakeLoop = Kino::Mixer::TakeLoop
  alias TakeSource = Kino::Mixer::TakeSource
  alias TakeStream = Kino::Mixer::TakeStream
  alias StemSum = Kino::Mixer::StemSum
  alias SumPeaks = Kino::Mixer::SumPeaks
  alias TakeAnalysis = Kino::Mixer::TakeAnalysis

  # Keep asset identity, source coordinates and device diagnostics with the editor.
  class SoundTake < Kino::Mixer::Take
    getter origin : Audio::StreamRegion?
    getter asset : String?
    getter patch_first : Int64?

    def initialize(limit : Int32 = LIMIT, *, @origin : Audio::StreamRegion? = nil, @asset : String? = nil,
                   @patch_first : Int64? = nil, bus : String? = nil, pre_fader : Bool = false,
                   storage : TakeStorage = TakeStorage.new)
      super(limit, bus: bus, pre_fader: pre_fader, storage: storage, sample_rate: Audio::SAMPLE_RATE)
    end

    # Device counters belong to the whole audition. Only the leading
    # track records the change since this take began monitoring.
    @baseline : UInt64?
    getter underrun_frames : UInt64?

    def observe_output(stats : Audio::PlaybackStats, *, reset = false)
      @baseline = nil if reset
      baseline = @baseline ||= stats.underrun_frames
      @underrun_frames = stats.underrun_frames - baseline
    end

    def input_label
      @bus ? "#{@bus} · #{@pre_fader ? "pre-fader" : "post-fader"}" : "master"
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

    def encode(io, progress, index = 0, total = 1)
      source.encode(io, progress, index, total)
    end
  end

  class AuditionMixer < Audio::Mixer
    include Kino::Mixer::TakeRecording(SoundTake)

    protected def new_take_writer(capacity)
      TakeWriter.new(capacity) do |work|
        thread = Editor.owner_thread("garnet-take-writer", &work)
        -> { thread.join; nil }
      end
    end
  end
end

abstract class Kino::Mixer::TakeStream
  def encode(io, progress, index = 0, total = 1)
    progress.message = "Writing stereo WAV #{index + 1} of #{total}"
    write_wav(io) do |fraction|
      progress.check!
      progress.report((index + fraction) / total)
    end
    progress.check!
  end
end
