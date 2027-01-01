module Garnet::Editor
  # The compiler keeps disconnected nodes after the output. A subpatch
  # counts as one canvas node but contributes its whole program to the limit.
  class PatchFootprint
    getter expanded = 0
    getter active : Int32
    getter disconnected = [] of String
    getter instances = {} of String => Int32
    getter operations = {} of String => Int32
    getter lanes = [] of Audio::PatchNode
    getter scope_ports = {} of String => Array(String)
    getter event_targets = Set(String).new
    getter free_inputs = {} of String => Array(String)
    getter route_inputs = {} of String => Array(String)
    getter map_inputs = {} of String => Array(String)
    getter map_sources = {} of String => NamedTuple(minimum: Float64, maximum: Float64, value: Float64)

    def initialize(patch : Audio::SoundPatch)
      @active = patch.program.size
      patch.nodes.each_with_index do |node, index|
        collect_inputs(patch, node)
        if node.live_parameter?
          @map_sources[node.id] = {minimum: node.values[1], maximum: node.values[2], value: node.values[0]}
        end
        size = node.definition.try { |name| patch.subpatches[name].program.size } || 1
        @expanded += size
        @disconnected << node.id if index > patch.output
        if node.definition && index <= patch.output
          @instances[node.id] = size
          @scope_ports[node.id] = ["out"]
        end
      end
      patch.program.each do |node|
        # The compiled program includes qualified nodes inside each instance.
        # Its terminal output is also observable despite having no graph socket.
        @scope_ports[node.id] = node.op.output? ? ["out"] : node.op.output_ports.keys
        node.op.output_ports.each do |name, type|
          @event_targets << (name == "out" ? node.id : "#{node.id}.#{name}") if type == "trigger"
        end
        @lanes << node if node.live_parameter? || node.live_trigger?
        kind = node.op.to_s.underscore
        @operations[kind] = @operations.fetch(kind, 0) + 1
      end
    end

    private def collect_inputs(patch, node)
      patch.pins(node.id).each_with_index do |pin, index|
        next unless pin.connect
        if node.inputs[index] < 0
          (@free_inputs[node.id] ||= [] of String) << pin.name
          (@map_inputs[node.id] ||= [] of String) << pin.name unless pin.trigger
        elsif pin.trigger
          (@route_inputs[node.id] ||= [] of String) << pin.name
        end
      end
    end

    def snapshot
      {active: active, expanded: expanded, limit: Audio::SoundPatch::LIMIT, disconnected: disconnected,
       instances: instances, operations: operations, scope_ports: scope_ports, event_targets: event_targets.to_a, free_inputs: free_inputs,
       map_sources: map_sources, map_inputs: map_inputs, route_inputs: route_inputs,
       lanes: lanes.map { |node| {id: node.id, kind: node.live_trigger? ? "trigger" : "parameter"} }}
    end
  end

  # Only scalars survive the audition. No references to the voice, clips or
  # sample buffers are retained by the history.
  class PatchProfile
    HISTORY = 96
    record Block, first : Int64, frames : Int32, elapsed_ms : Float64, load : Float64
    getter history = Deque(Block).new(HISTORY)
    getter blocks = 0_i64
    getter frames = 0_i64
    # Lifetime position remains valid across a reset of the measurement window.
    getter played_frames = 0_i64
    getter over_budget = 0_i64
    getter worst : Block?
    getter elapsed_ms = 0.0
    getter sample_rate : Int32
    getter clip_bytes : Int64
    getter clip_count : Int32
    getter stream_count : Int32
    getter stream_buffer_bytes = 0_i64
    property device : Audio::PlaybackStats?
    @baseline = Audio::PlaybackStats.new(0_u64, 0_u64)

    def initialize(@sample_rate : Int32, patch, sounds, @stream_count = 0)
      clips = patch.program.compact_map { |node| node.clip.try { |path| sounds[path]? } }.uniq!(&.object_id)
      @clip_bytes = clips.sum(0_i64) { |clip| clip.frames.to_i64 * 2 * sizeof(Float32) }
      @clip_count = clips.size
    end

    def observe_buffers(bytes : Int64)
      @stream_buffer_bytes = bytes if bytes > @stream_buffer_bytes
    end

    def reset
      @blocks = @frames = @over_budget = 0_i64
      @elapsed_ms = 0.0
      @worst = nil
      @history.clear
      @baseline = @device || Audio::PlaybackStats.new(0_u64, 0_u64)
    end

    def device_counts
      current = device || return
      {consumed_frames: current.consumed_frames - @baseline.consumed_frames,
       underrun_frames: current.underrun_frames - @baseline.underrun_frames}
    end

    def record(first : Int64, count : Int32, ms : Float64)
      return if count <= 0
      load = ms * sample_rate / (1000.0 * count)
      block = Block.new(first, count, ms, load)
      @history.shift if @history.size == HISTORY
      @history << block
      @blocks += 1
      @frames += count
      @played_frames = first + count
      @elapsed_ms += ms
      @over_budget += 1 if load > 1
      @worst = block if load > (@worst.try(&.load) || -1.0)
    end

    def mean_load
      frames.zero? ? 0.0 : elapsed_ms * sample_rate / (1000.0 * frames)
    end

    private def describe_block(block)
      {first: block.first, frames: block.frames, elapsed_ms: block.elapsed_ms, load: block.load}
    end

    def snapshot
      {sample_rate: sample_rate, device: device_counts, clip_bytes: clip_bytes, clip_count: clip_count,
       stream_count: stream_count, stream_buffer_bytes: stream_buffer_bytes, blocks: blocks, frames: frames,
       elapsed_ms: elapsed_ms, mean_load: mean_load, over_budget: over_budget,
       worst: worst.try { |block| describe_block(block) }, history: history.map { |block| describe_block(block) }}
    end
  end

  # Time only the real source render on Workshop's mixer owner thread.
  # The game's PatchSource and audio device callback stay untouched.
  class ProfiledPatchSource < Audio::PatchSource
    getter profile : PatchProfile

    def initialize(patch, sounds, rate, streams, *, preset = nil)
      super(patch, sounds, streams: streams, preset: preset)
      @profile = PatchProfile.new(rate, patch, sounds, stream_count)
    end

    # A short patch can finish and release its buffers inside the first render.
    def close : Nil
      @profile.observe_buffers(stream_buffer_bytes)
      super
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      start = Time.instant
      written = super
      elapsed = Time.instant - start
      @profile.observe_buffers(stream_buffer_bytes) if @profile.blocks.zero?
      @profile.record(frame - written, written, elapsed.total_milliseconds)
      written
    end
  end
end
