module Garnet::Editor
  class SoundMode
    # 60 seconds of preallocated stereo Float32 per track, about 176 MiB total.
    private MAX_STEMS = 8
    @armed_buses = {} of String => Bool
    @stem_index = 0

    private def setup_stems(commands)
      commands.register("sound.arm_bus", "Arm selected strip post-fader or disarm", category: "Sound", mode: "sound",
        enabled: -> { take_available? && current.try(&.kind) == "mixer" }) { arm_bus(@route) }
      commands.register("sound.arm_bus_pre", "Arm selected bus pre-fader or disarm", category: "Sound", mode: "sound",
        enabled: -> { can_record_bus? }) { arm_bus(@route, true) }
      commands.register("sound.clear_arms", "Disarm all strips", category: "Sound", mode: "sound",
        enabled: -> { take_available? && !@armed_buses.empty? }) { clear_arms }
      commands.register("sound.record_stems", "Record armed strips together", category: "Sound", mode: "sound",
        enabled: -> { take_available? && !@armed_buses.empty? }) { record_stems }
      commands.register("sound.next_stem", "Select next recorded stem", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && multitrack? }) { step_stem(1) }
    end

    private def arm_bus(name, pre = false)
      return unless take_available? && @monitor.buses.has_key?(name)
      if @armed_buses[name]? == pre
        @armed_buses.delete(name)
      elsif !@armed_buses.has_key?(name) && @armed_buses.size >= MAX_STEMS
        @notice = "Disarm a strip first · up to #{MAX_STEMS} stems"
        return
      else
        @armed_buses[name] = pre
      end
      @notice = ""
      @seen = nil
    end

    private def clear_arms
      @armed_buses.clear
      @notice = ""
      @seen = nil
    end

    private def arm_controls(gui, name)
      armed = @armed_buses.has_key?(name)
      button(gui, armed ? "Armed" : "Arm", "arm:#{name}", armed) { arm_bus(name, @armed_buses[name]? || false) }
      if armed && name != "master"
        pre = @armed_buses[name]
        button(gui, pre ? "Pre" : "Post", "arm-position:#{name}") { arm_bus(name, !pre) }
      end
    end

    private def record_stems
      return if !take_available? || @armed_buses.empty?
      @stem_index = 0
      @take_name = "stems_#{Time.utc.to_unix_ms}"
      @monitor.takes = @armed_buses.map do |name, pre|
        SoundTake.new(bus: name == "master" ? nil : name, pre_fader: pre)
      end
      @notice = ""
      @seen = nil
    end

    private def multitrack?
      @monitor.mixer.takes.size > 1
    end

    private def step_stem(direction)
      return unless editable_take? && multitrack?
      @monitor.stop if @monitor.previewing_take?
      @stem_index = (@stem_index + direction) % @monitor.mixer.takes.size
      @seen = nil
    end

    # Linked trims retain the offset between every pair of events, even
    # when one of the stems is silent throughout the performance.
    private def trim_takes
      spans = @monitor.mixer.takes.compact_map(&.audible_range)
      span = {spans.min_of(&.[0]), spans.max_of(&.[1])} unless spans.empty?
      edit_take(&.toggle_trim(span))
    end

    private def normalize_takes
      peak = @monitor.mixer.takes.max_of?(&.range_peak)
      edit_take(&.toggle_normalize(peak))
    end

    private def stem_selector(gui)
      takes = @monitor.mixer.takes
      track = takes[@stem_index]
      gui.row(align: :center, gap: 6, shrink: 0, wrap: true) do
        button(gui, "‹", "prev-stem") { step_stem(-1) }
        gui.label("#{@stem_index + 1} / #{takes.size} · #{track.input_label}", size: 12, color: PRIMARY)
        button(gui, "›", "next-stem") { step_stem(1) }
        gui.label("Original peak #{level_text(track.peak)} dBFS", size: 11, color: track.peak > 1 ? PRIMARY : MUTED)
        button(gui, "Preview stem", "preview-take") { preview_take }
        gui.label("Edits apply to all stems", size: 11, color: MUTED)
      end
    end

    private def take_files
      @monitor.mixer.takes.map_with_index do |track, index|
        name = @take_name.strip
        if multitrack?
          slug = (track.bus || "master").gsub(/[^a-zA-Z0-9_-]/, "_")
          name = "#{name}_#{index + 1}_#{slug}"
        end
        {id: "sound.#{name}", path: "audio/#{name}.wav", track: track}
      end
    end

    private def stem_snapshots
      take_files.map do |file|
        track = file[:track]
        {id: file[:id], path: file[:path], bus: track.bus || "master", pre_fader: track.pre_fader?,
         frames: track.frames, peak: track.peak}
      end
    end
  end
end
