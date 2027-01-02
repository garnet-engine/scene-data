module Garnet::Editor
  # Editor metadata. Keep times as mixer frames so reopening a patch never
  # quantizes a key or hit to the precision of the inspector's seconds field.
  class PatchRenderPreset
    MAX_PRESETS = 64
    getter frames : Int32
    getter parameters : Hash(String, Float64)
    getter? stream_all : Bool
    getter hits : Hash(String, Array(Int64))
    getter curves : Hash(String, PatchLane)

    def initialize(@frames, @parameters, @stream_all, @hits, @curves)
    end

    private def self.starting_values(patch, values)
      patch.program.select(&.live_parameter?).to_h do |node|
        {node.id, values.fetch(node.id, node.values.first)}
      end
    end

    def self.capture(patch, values, stream_all, seconds, triggers, lanes)
      frames = PatchLane.frame_count(seconds, patch.duration)
      parameters = starting_values(patch, values)
      hits = {} of String => Array(Int64)
      triggers.each do |name, text|
        next if text.blank?
        hits[name] = hit_frames(name, text, frames)
      end
      new(frames, parameters, stream_all, hits, lanes.reject { |_, lane| lane.keys.empty? })
    end

    def self.hit_frames(name, text, frames)
      return [] of Int64 if text.blank?
      times = text.split(',', Audio::PatchSource::MAX_HITS + 1)
      raise ArgumentError.new("Too many hits for #{name}") if times.size > Audio::PatchSource::MAX_HITS
      times.map do |time|
        at = time.strip.to_f64?
        unless at && at.finite? && 0 <= at < frames / Audio::SAMPLE_RATE && (at * Audio::SAMPLE_RATE).round < frames
          raise ArgumentError.new("Enter #{name} times from 0 to before #{frames / Audio::SAMPLE_RATE} seconds")
        end
        (at * Audio::SAMPLE_RATE).round.to_i64
      end.sort!.uniq!
    end

    # Only capture gestures that have reached the patch output. On one frame
    # the last slider write wins and repeated presses fire the trigger once.
    def self.from_performance(patch, play : PatchPerformance)
      raise ArgumentError.new(play.problem || "Play the patch first") unless play.ready?
      frames = play.frames.to_i
      parameters = starting_values(patch, play.initial)
      hits = {} of String => Array(Int64)
      curves = {} of String => PatchLane
      play.changes.select { |change| change.frame < frames }.group_by(&.name).each do |name, changes|
        if changes.first.value
          lane = performance_lane(name, parameters[name], changes, frames)
          curves[name] = lane unless lane.keys.empty?
        else
          times = changes.map(&.frame).uniq!
          if times.size > Audio::PatchSource::MAX_HITS
            raise ArgumentError.new("#{name} exceeds #{Audio::PatchSource::MAX_HITS} preset hits. Use Render last play.")
          end
          hits[name] = times
        end
      end
      new(frames, parameters, play.stream_all?, hits, curves)
    end

    private def self.performance_lane(name, start, changes, frames)
      keys = Kino::Mixer::PatchPerformance.parameter_keys(start, changes, frames)
      if keys.size > PatchLane::MAX_KEYS
        raise ArgumentError.new("#{name} exceeds #{PatchLane::MAX_KEYS} preset keys. Use Render last play.")
      end
      PatchLane.new(keys)
    end

    def snapshot
      {frames: frames, parameters: parameters, stream_all: stream_all?, hits: hits, curves: curves.transform_values(&.snapshot)}
    end

    # Check against the current graph only when saving or using a preset.
    # A stale control must not prevent the graph opening for repair.
    def self.parse(data : JSON::Any)
      Audio::PatchPreset::Data.from_json(data)
    end

    def self.schema
      Audio::PatchPreset::Data.schema
    end
  end
end
