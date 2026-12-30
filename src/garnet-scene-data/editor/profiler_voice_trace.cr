require "garnet-runtime/profile"
require "./profiler_activity"

module Garnet::Editor::Profiler
  # A cue spans the request, allocation and completion. Mixer-only voices
  # have a serial local to their mixer. Unidentified events stand alone.
  record VoiceKey, cue : UInt64? = nil, mixer : UInt64? = nil, voice : UInt64? = nil, event : Int32? = nil do
    def self.for_sample(sample, index)
      return new(cue: sample.cue) if sample.cue
      return new(mixer: sample.mixer, voice: sample.voice) if sample.voice
      new(event: index)
    end

    def label : String
      return "Cue #{@cue}" if @cue
      return "Mixer #{@mixer} · Voice #{@voice}" if @voice
      "Event #{@event}"
    end
  end

  class VoiceTrace
    getter key : VoiceKey
    getter indices = [] of Int32
    getter emitter : String?
    getter handle : Garnet::EntityHandle?
    getter voice : UInt64?
    getter mixer : UInt64?

    def initialize(@key : VoiceKey)
    end

    def self.collect(session : Garnet::Profile::Session, frames : Set(UInt32), filter : ActivityFilter,
                     selected : VoiceKey? = nil) : Array(VoiceTrace)
      traces = {} of VoiceKey => VoiceTrace
      session.audio_voices.each_with_index do |sample, index|
        next unless frames.includes?(sample.frame)
        key = VoiceKey.for_sample(sample, index)
        next if selected && selected != key
        trace = traces[key] ||= new(key)
        trace.observe(session, index)
      end
      rows = traces.values
      unless selected || filter.empty?
        rows.select! do |trace|
          filter.matches?("#{trace.title} #{trace.identity} #{trace.last(session).state}")
        end
      end
      rows
    end

    protected def observe(session, index)
      sample = session.audio_voices[index]
      @indices << index
      if entity = sample.entity
        @emitter = nil if entity != @handle
        @handle = entity
      end
      if name = sample.name
        @emitter = session.name(name)
      end
      if sample.voice
        @voice = sample.voice
        @mixer = sample.mixer
      end
    end

    def last(session)
      session.audio_voices[@indices.last]
    end

    def title : String
      @emitter || @handle.try { |entity| "Entity #{entity.slot}" } || @key.label
    end

    def identity : String
      String.build do |io|
        io << @key.label
        io << " · Mixer #{@mixer} · Voice #{@voice}" if @key.cue && @voice
        if entity = @handle
          io << " · World #{entity.world_id} · Entity #{entity.slot} · Generation #{entity.generation}"
        end
      end
    end
  end
end
