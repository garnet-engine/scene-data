require "melody-bay"
require "kino-mixer/patch_sequence"

module Garnet::Editor
  # Keep the editor and MCP representation separate from the compiler analysis.
  class PatchFootprint < MelodyBay::PatchFootprint
    def snapshot
      {active: active, expanded: expanded, limit: Audio::SoundPatch::LIMIT, disconnected: disconnected,
       instances: instances, operations: operations, scope_ports: scope_ports, event_targets: event_targets.to_a, free_inputs: free_inputs,
       map_sources: map_sources, map_inputs: map_inputs, route_inputs: route_inputs,
       lanes: lanes.map { |node| {id: node.id, kind: node.live_trigger? ? "trigger" : "parameter"} }}
    end
  end

  class PatchProfile < Kino::Mixer::PatchProfile
    property device : Audio::PlaybackStats?
    @baseline = Audio::PlaybackStats.new(0_u64, 0_u64)

    def reset
      super
      @baseline = @device || Audio::PlaybackStats.new(0_u64, 0_u64)
    end

    def device_counts
      current = device || return
      {consumed_frames: current.consumed_frames - @baseline.consumed_frames,
       underrun_frames: current.underrun_frames - @baseline.underrun_frames}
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
    include Kino::Mixer::PatchProfiling
    getter profile : PatchProfile

    def initialize(patch, sounds, rate, streams, *, preset = nil)
      super(patch, sounds, streams: streams, preset: preset)
      @profile = PatchProfile.new(rate, patch, sounds, stream_count)
    end
  end
end
