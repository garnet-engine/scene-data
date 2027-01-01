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
      keys = [] of PatchLane::Key
      changes.each_with_index do |change, index|
        first = change.frame.to_i
        boundary = changes[index + 1]?.try(&.frame.to_i) || frames
        next if boundary == first
        target = change.value || raise ArgumentError.new("Expected a parameter move for #{name}")
        next if target == start
        # The voice advances before emitting its first sample. At frame
        # zero write that sample directly, otherwise anchor the prior hold.
        if first.zero?
          keys << PatchLane::Key.new(0, start + (target - start) / change.ramp)
        elsif keys.last?.try(&.frame) != first - 1
          keys << PatchLane::Key.new(first - 1, start, step: true)
        end
        # An interruption or a stop can cut the ramp short. Keep only
        # the part we heard and start the next ramp at that value.
        count = {boundary - first, change.ramp}.min
        start = count == change.ramp ? target : start + (target - start) * (count / change.ramp)
        last = first + count - 1
        keys << PatchLane::Key.new(last, start) unless last.zero?
        if keys.size > PatchLane::MAX_KEYS
          raise ArgumentError.new("#{name} exceeds #{PatchLane::MAX_KEYS} preset keys. Use Render last play.")
        end
      end
      PatchLane.new(keys)
    end

    def snapshot
      {frames: frames, parameters: parameters, stream_all: stream_all?, hits: hits, curves: curves.transform_values(&.snapshot)}
    end

    def self.parse(data)
      frames = data["frames"].as_i
      raise ArgumentError.new("Invalid render length") unless 1 <= frames <= SoundTake::LIMIT
      parameters = data["parameters"].as_h.transform_values { |value| number(value) }
      hits = data["hits"].as_h.transform_values do |list|
        check_times(list.as_a, frames, Audio::PatchSource::MAX_HITS) { |item| item.as_i64 }
        list.as_a.map(&.as_i64)
      end
      curves = data["curves"].as_h.transform_values do |list|
        check_times(list.as_a, frames, PatchLane::MAX_KEYS) { |item| item["frame"].as_i64 }
        PatchLane.new(list.as_a.map { |key| PatchLane::Key.new(key["frame"].as_i, number(key["value"]), key["step"].as_bool) })
      end
      new(frames, parameters, data["stream_all"].as_bool, hits, curves)
    end

    private def self.number(value)
      n = value.as_f? || value.as_i64.to_f64
      raise ArgumentError.new("Invalid render value") unless n.finite?
      n
    end

    private def self.check_times(items, frames, maximum, &)
      raise ArgumentError.new("Expected 1 to #{maximum} points") unless 1 <= items.size <= maximum
      previous = -1_i64
      items.each do |item|
        frame = yield item
        raise ArgumentError.new("Use distinct, increasing frames from 0 to #{frames - 1}") unless previous < frame < frames
        previous = frame
      end
    end

    # An older preset must never prevent rewiring or opening the graph.
    # Check compatibility when writing new data and before using it.
    def check(patch)
      if patch.duration > 0 && frames > (patch.duration * Audio::SAMPLE_RATE).round
        raise ArgumentError.new("Preset exceeds the current patch duration")
      end
      controls = patch.program.select(&.live_parameter?).to_h { |node| {node.id, node.values} }
      parameters.each { |name, value| check_value(controls, name, value) }
      curves.each do |name, lane|
        lane.keys.each { |key| check_value(controls, name, key.value) }
      end
      hits.each_key do |name|
        unless patch.program.any? { |node| node.live_trigger? && node.id == name }
          raise ArgumentError.new("Missing live trigger #{name}")
        end
      end
      self
    end

    private def check_value(controls, name, value)
      range = controls[name]? || raise ArgumentError.new("Missing live parameter #{name}")
      raise ArgumentError.new("#{name} needs a value in #{range[1]} to #{range[2]}") unless range[1] <= value <= range[2]
    end

    def self.schema
      frame = {type: "integer", minimum: 0, maximum: SoundTake::LIMIT - 1}
      key = {type: "object", required: %w[frame value step], properties: {frame: frame, value: {type: "number"}, step: {type: "boolean"}}}
      {type: "object", required: %w[frames parameters stream_all hits curves], properties: {
        frames: {type: "integer", minimum: 1, maximum: SoundTake::LIMIT}, stream_all: {type: "boolean"},
        parameters: {type: "object", additionalProperties: {type: "number"}},
        hits: {type: "object", additionalProperties: {type: "array", minItems: 1, maxItems: Audio::PatchSource::MAX_HITS, items: frame}},
        curves: {type: "object", additionalProperties: {type: "array", minItems: 1, maxItems: PatchLane::MAX_KEYS, items: key}},
      }}
    end
  end
end
