require "./sound_patch_timeline"
require "./sound_patch_automation"
require "./sound_patch_hits"
require "./sound_hit_capture"
require "./sound_render_library"

module Garnet::Editor
  # One audition, in source frames. Retain the voice's clock and control
  # gestures only, never the voice, its decoders or its audio buffers.
  class PatchPerformance
    MAX_CHANGES = 65_536
    RAMP_FRAMES =    240

    record Change, frame : Int64, name : String, value : Float64?, ramp : Int32 = RAMP_FRAMES do
      def apply(source)
        if target = value
          source.parameter(name, target, ramp)
        else
          source.trigger(name)
        end
      end
    end

    getter initial : Hash(String, Float64)
    getter? stream_all : Bool
    getter changes = [] of Change
    @overflow = false

    def initialize(@clock : PatchProfile, @initial : Hash(String, Float64), @stream_all : Bool)
    end

    def frames
      @clock.played_frames
    end

    def remember(name, value = nil)
      return if frames >= SoundTake::LIMIT
      if @changes.size >= MAX_CHANGES
        @overflow = true
        return
      end
      @changes << Change.new(frames, name, value)
    end

    def problem
      return "Last play exceeded #{MAX_CHANGES} changes" if @overflow
      "Last play exceeded #{SoundTake::MINUTES} minutes" if frames > SoundTake::LIMIT
    end

    def ready?
      frames > 0 && !problem
    end

    def snapshot
      {frames: frames, sample_rate: Audio::SAMPLE_RATE, changes: @changes.size, error: problem}
    end
  end

  # Feed the same sequence to the device and the offline writer. Split a
  # buffer at each control gesture, even when two ramps interrupt each other.
  class PatchSequence < Audio::SoundSource
    getter voice : Audio::PatchSource
    @index = 0

    def initialize(@voice : Audio::PatchSource, @limit : Int32, @changes : Array(PatchPerformance::Change))
    end

    def duration
      @voice.finished? ? @voice.frame : @limit.to_i64
    end

    def finished? : Bool
      @voice.finished? || @voice.frame >= @limit
    end

    def render(output : Slice(Float32), sample_rate : Int32) : Int32
      raise ArgumentError.new("Expected stereo patch audio at 48 kHz") if output.size.odd? || sample_rate != Audio::SAMPLE_RATE
      written = 0
      until written == output.size || finished?
        while change = @changes[@index]?
          break if change.frame > @voice.frame
          change.apply(@voice)
          @index += 1
        end
        boundary = @changes[@index]?.try(&.frame) || @limit
        size = {output.size - written, (boundary - @voice.frame) * 2}.min.to_i
        frames = @voice.render(output[written, size], sample_rate)
        break if frames.zero?
        written += frames * 2
      end
      written // 2
    end

    def close : Nil
      @voice.close
    end
  end

  # A fresh voice owns the random sequence, stream cursors and timed events.
  # The worker never touches the transport, document, or audition cache.
  private class PatchRender
    RATE = Audio::SAMPLE_RATE
    @frames : Int32
    @preset : Audio::PatchPreset?
    @values = {} of String => Float64
    @changes = [] of PatchPerformance::Change

    # Freeze the boundary and event list together on the editor thread. A
    # continuing audition may change controls while the worker is running.
    def initialize(@patch : Audio::SoundPatch, @asset : String, @paths : Hash(String, String), performance : PatchPerformance)
      raise ArgumentError.new("No performance to render") unless performance.ready?
      @frames = performance.frames.to_i
      @values = performance.initial
      @stream_all = performance.stream_all?
      @changes = performance.changes.dup
    end

    def initialize(@patch : Audio::SoundPatch, @asset : String, @paths : Hash(String, String), preset : Audio::PatchPreset)
      @frames = preset.frames
      @preset = preset
      @stream_all = preset.stream_all?
    end

    def sequence(progress : JobProgress? = nil, *, profile = false)
      clips = {} of String => Audio::Sound
      streams = {} of String => Audio::MusicStream
      @paths.each do |name, path|
        progress.try(&.check!)
        if clip = SoundMode.short_clip(path, RATE, @stream_all, clips.size + streams.size)
          clips[name] = clip
        else
          streams[name] = Audio::MusicStream.new(path)
        end
      end
      source = if profile
                 ProfiledPatchSource.new(@patch, clips, RATE, streams, preset: @preset)
               else
                 Audio::PatchSource.new(@patch, clips, streams: streams, preset: @preset)
               end
      @values.each { |name, value| source.parameter(name, value) }
      PatchSequence.new(source, @frames, @changes)
    rescue error
      source.try(&.close)
      raise error
    end

    # Run from zero so repeats, random choices and envelopes enter a passage
    # in the same state as a full preview. Never allocate a take or a device.
    def capture_hits(progress, name, window)
      first = window.try(&.first) || 0_i64
      limit = window ? {window.last + 1, @frames.to_i64}.min : @frames.to_i64
      capture = PatchHitCapture.new(@asset, name, first, limit, window ? "passage" : "draft")
      source = sequence(progress)
      trace = source.voice.probe(name, capacity: 2048)
      buffer = Slice(Float32).new(trace.capacity * 2)
      position = 0_i64
      while position < limit && !source.finished?
        progress.check!
        size = {trace.capacity, limit - position}.min.to_i
        count = source.render(buffer[0, size * 2], RATE)
        # A finish pulse can occur on the first frame after the audio.
        capture.read(trace, position)
        break if count.zero?
        position += count
        progress.report(position / limit)
      end
      capture.finish
    ensure
      source.try(&.close)
    end

    def render(progress : JobProgress, window : PatchWindow? = nil, index = 0, total = 1, meter : SoundLoudness? = nil)
      first = window.try(&.first.to_i) || 0
      limit = window ? {window.last.to_i + 1, @frames}.min : @frames
      raise ArgumentError.new("View starts beyond the render limit") if first >= limit
      source = sequence(progress)
      take = SoundTake.new(limit - first, asset: @asset, patch_first: window.try(&.first))
      write_passage(source, take, first, limit, progress, index, total, meter)
      if take.frames.zero?
        raise ArgumentError.new(window ? "Patch finished before the visible range" : "Patch finished before producing audio")
      end
      take.finish
      progress.check!
      take
    rescue error
      take.try(&.release)
      raise error
    ensure
      source.try(&.close)
    end

    # Run the lead-in so voices, delays and ramps have the same state as
    # in a full render. Only the requested frames go to take storage.
    private def write_passage(source, take, first, limit, progress, index, total, meter)
      buffer = Slice(Float32).new(2048 * 2)
      position = 0
      while position < limit && !source.finished?
        progress.check!
        size = {2048, limit - position}.min
        count = source.render(buffer[0, size * 2], RATE)
        break if count.zero?
        skip = (first - position).clamp(0, count)
        append_passage(take, buffer[skip * 2, (count - skip) * 2], meter) if skip < count
        if failure = take.storage_error
          raise IO::Error.new(failure)
        end
        position += count
        progress.report((index + position / limit) / total)
      end
      meter.try(&.finish)
    end

    private def append_passage(take, samples, meter)
      take.append(samples)
      return unless meter
      # Measure the same full-scale clamp as TakeSource, after storing the
      # original samples. The lead-in and any loop padding stay unmeasured.
      samples.map! { |value| value.finite? ? value.clamp(-1_f32, 1_f32) : 0_f32 }
      meter.process(samples)
    end
  end

  class SoundMode
    @patch_render_job : Job?
    @last_play : PatchPerformance?
    @render_seconds : String?
    @render_options = false

    private def setup_patch_render(commands)
      setup_patch_timeline(commands)
      setup_render_curves(commands)
      setup_patch_hits(commands)
      setup_hit_capture(commands)
      setup_render_library(commands)
      setup_patch_drafts(commands)
      commands.register("sound.preview_last_play", "Preview last patch performance", category: "Sound", mode: "sound",
        enabled: -> { can_preview_patch? && !!@last_play.try(&.ready?) }) { preview_last_play }
      commands.register("sound.preview_render", "Preview patch with render automation", category: "Sound", mode: "sound",
        enabled: -> { can_preview_patch? }) { preview_patch_render }
      commands.register("sound.play_patch_view", "Play visible patch range", category: "Sound", mode: "sound",
        enabled: -> { can_play_patch_view? }) { preview_patch_view }
      commands.register("sound.loop_patch_view", "Loop visible patch range", category: "Sound", mode: "sound",
        enabled: -> { can_play_patch_view? }) { preview_patch_view(loop: true) }
      commands.register("sound.mix_patch_view", "Play visible patch range through mixer", category: "Sound", mode: "sound",
        enabled: -> { can_play_patch_view?(mix: true) }) { preview_patch_view(mix: true) }
      commands.register("sound.loop_patch_view_in_mix", "Loop visible patch range through mixer", category: "Sound", mode: "sound",
        enabled: -> { can_play_patch_view?(mix: true) }) { preview_patch_view(loop: true, mix: true) }
      commands.register("sound.render_patch_view", "Render visible patch range to take", category: "Sound", mode: "sound",
        enabled: -> { can_play_patch_view? && take_available? }) { render_patch_view }
      commands.register("sound.mix_last_play", "Replay last patch performance through mixer", category: "Sound", mode: "sound",
        enabled: -> { can_preview_patch?(mix: true) && !!@last_play.try(&.ready?) }) { preview_last_play(mix: true) }
      commands.register("sound.mix_render", "Play patch automation through mixer", category: "Sound", mode: "sound",
        enabled: -> { can_preview_patch?(mix: true) }) { preview_patch_render(mix: true) }
      commands.register("sound.render_last_play", "Render last patch performance to take", category: "Sound", mode: "sound",
        enabled: -> { take_available? && !!@last_play.try(&.ready?) }) { render_last_play }
      commands.register("sound.render_patch", "Render dry patch to editable take", category: "Sound", mode: "sound",
        enabled: -> { take_available? && current.try(&.kind) == "soundpatch" }) { render_patch }
      commands.register("sound.cancel_patch_render", "Cancel patch render", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_render_job }) { @patch_render_job.try(&.cancel) }
    end

    # A mix audition may start an armed recording, never interrupt one.
    private def armed_take?
      !!@monitor.mixer.take.try { |take| take.active? && take.frames.zero? }
    end

    private def can_preview_patch?(*, mix = false)
      return false unless current.try(&.kind) == "soundpatch"
      return mix && armed_take? if @monitor.mixer.take.try(&.active?)
      take_available? || editable_take? || !!@monitor.patch_view_job
    end

    private def can_play_patch_view?(*, mix = false)
      !!@patch_window && !@patch_render_job && can_preview_patch?(mix: mix) && !!patch_view_bounds
    end

    def preview_patch_view(*, output = true, loop = false, mix = false)
      return unless can_play_patch_view?(mix: mix)
      render_patch(preview: loop ? "loop_view" : "view", output: output, window: patch_window, mix: mix)
    end

    private def render_patch_view
      render_patch(window: patch_window) if can_play_patch_view? && take_available?
    end

    private def render_limit(patch, seconds = @render_seconds)
      seconds || (patch.duration > 0 ? patch.duration : 5.0).to_s
    end

    def preview_last_play(*, output = true, mix = false)
      render_last_play(preview: "last_play", output: output, mix: mix)
    end

    private def render_last_play(*, preview = nil, output = true, mix = false)
      # A command can follow a draft edit before the next view refresh.
      reset_audition(current)
      if performance = @last_play
        submit_patch_render(preview, output: output, mix: mix) { performance }
      end
    end

    def preview_patch_render(seconds : String? = nil, hits : Hash(String, String)? = nil, *, output = true, mix = false)
      render_patch(seconds, hits, preview: "options", output: output, mix: mix)
    end

    def render_patch(seconds : String? = nil, hits : Hash(String, String)? = nil, *, preview = nil, output = true, mix = false, window : PatchWindow? = nil)
      reset_audition(current)
      return if window && !@patch_window
      submit_patch_render(preview, output: output, mix: mix, window: window) do |patch|
        render_settings(patch, @patch_values, @stream_all, seconds || render_limit(patch), hits || render_hits, @render_lanes)
      end
    end

    private def render_settings(patch, values, stream, seconds, hits, curves)
      preset = PatchRenderPreset.capture(patch, values, stream, seconds, hits, curves)
      preset.curves.each do |name, lane|
        if (key = lane.keys.last?) && key.frame >= preset.frames
          raise ArgumentError.new("#{name} key at frame #{key.frame} exceeds the render. Move it or extend the limit.")
        end
      end
      Audio::PatchPreset.from_json(patch, JSON.parse(preset.snapshot.to_json))
    end

    private def patch_render_plan(file, patch, settings)
      paths = patch.program.compact_map(&.clip).uniq!.to_h { |name| {name, resolve_clip(name)} }
      PatchRender.new(patch, file.reference, paths, settings)
    end

    private def submit_patch_render(preview = nil, *, output = true, mix = false, preset_name = nil, window : PatchWindow? = nil, &)
      return unless preview ? can_preview_patch?(mix: mix) : take_available?
      file = current || return
      return unless file.kind == "soundpatch"
      patch = Audio::SoundPatch.from_json(file.document.tree)
      plan = patch_render_plan(file, patch, yield patch)
      if preview && !window
        @monitor.preview_patch(plan.sequence(profile: mix), preview, preset_name, mix: mix)
        sync_patch_scope
        @monitor.listen if output
        @notice = ""
        @seen = nil
        return
      end
      queue_patch_render(file, plan, window, preview, output, mix ? patch.bus : nil)
    rescue error
      problem(error)
    end

    private def queue_patch_render(file, plan, window, preview, output, bus)
      session = context.session || return
      @monitor.stop if preview
      job = context.jobs.submit("Render patch · #{File.basename(file.path)}", category: "audio") do |progress|
        plan.render(progress, window)
      end
      track_patch_render(job, preview)
      job.on_success do |take|
        if job.cancel_requested? || !session.same?(context.session)
          take.release
        elsif preview
          play_rendered_view(job, file, take, preview, output, bus)
        elsif @monitor.mixer.take
          take.release
        else
          @take_name = "patch_#{Time.utc.to_unix_ms}"
          @monitor.take = take
        end
      end
    rescue error
      problem(error)
    end

    private def track_patch_render(job, preview)
      @patch_render_job = job
      @monitor.patch_view_job = job if preview
      @notice = ""
      @seen = nil
      job.on_failure { |error| problem(error) }
      job.on_finish do
        @capturing_hits = nil if @capturing_hits == job
        @monitor.patch_view_job = nil if @monitor.patch_view_job == job
        @patch_render_job = nil
        @seen = nil
      end
    end

    # Job callbacks can run before the next editor frame. Recheck the signal
    # now so an intervening edit invalidates the render before any audio plays.
    private def claim_patch_preview?(job, file, bus)
      return false unless @monitor.patch_view_job == job
      selected = current || return false
      return false unless selected.reference == file.reference
      reset_audition(selected)
      return false unless @monitor.patch_view_job == job && can_preview_patch?(mix: !!bus)
      @monitor.patch_view_job = nil
      true
    rescue error
      problem(error)
      false
    end

    private def play_rendered_view(job, file, take, preview, output, bus)
      unless claim_patch_preview?(job, file, bus)
        take.release
        return
      end
      @monitor.preview_patch_view(take, preview == "loop_view", bus)
      @monitor.listen if output
    rescue error
      problem(error)
    end

    private def last_play_control(gui)
      if play = @last_play
        if error = play.problem
          gui.label(error, size: 11, color: PRIMARY)
        elsif play.ready?
          gui.row(gap: 5, align: :center, wrap: true, shrink: 0) do
            button(gui, "Replay", "preview-last-play") { preview_last_play } if can_preview_patch?
            button(gui, "Replay in mix", "mix-last-play") { preview_last_play(mix: true) }
            button(gui, "Keep as preset", "keep-last-play") { keep_last_play } if can_preview_patch?
            button(gui, "Render last play", "render-last-play") { render_last_play } if take_available?
            gui.label(size: 11, color: SIGNAL, revision: -> { @monitor.revision }) do
              "#{(play.frames / Audio::SAMPLE_RATE).round(3)} s · #{play.changes.size} changes"
            end
          end
        end
      end
    end

    private def remember_render_inputs(duration, fields)
      -> {
        @render_seconds = duration.buffer.text if duration
        remember_hit_fields(fields)
      }
    end

    private def patch_view_actions(gui, duration, fields)
      return if !@patch_window || @patch_render_job
      remember = remember_render_inputs(duration, fields)
      if can_preview_patch?
        gui.row(gap: 4, wrap: true, shrink: 0) do
          button(gui, "Play view", "play-patch-view") { remember.call; preview_patch_view }
          button(gui, "Loop view", "loop-patch-view") { remember.call; preview_patch_view(loop: true) }
          button(gui, "View to take", "render-patch-view") { remember.call; render_patch_view } if take_available?
        end
      end
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Play view in mix", "mix-patch-view") { remember.call; preview_patch_view(mix: true) }
        button(gui, "Loop view in mix", "loop-patch-view-in-mix") { remember.call; preview_patch_view(loop: true, mix: true) }
        if has_patch_lanes?
          label = @patch_event_lanes.try { |ids| "Events · #{ids.size}/#{patch_event_ids.size}…" } || "Events…"
          button(gui, label, "patch-events", @show_patch_events) { remember.call; toggle_patch_events }
        end
      end
      patch_event_controls(gui, remember) if @show_patch_events && has_patch_lanes?
    end

    private def render_actions(gui, duration, fields)
      remember = remember_render_inputs(duration, fields)
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Preview", "preview-render") { remember.call; preview_patch_render } if can_preview_patch?
        button(gui, "Play in mix", "mix-render") { remember.call; preview_patch_render(mix: true) }
        button(gui, "Render to take", "render-patch", true) { remember.call; render_patch } if take_available?
        button(gui, "Options", "render-options", @render_options) do
          remember.call
          @editing_patch_frames = false
          @render_options = !@render_options
          @seen = nil
        end
        button(gui, "Presets", "render-presets", @render_library) { remember.call; @render_library = !@render_library; @seen = nil }
      end
    end

    private def patch_render_controls(gui, patch, triggers, controls)
      # A recording locks render edits, but the live switch must stay
      # reachable. Keep idle comparison actions below the preset controls.
      editable = can_preview_patch?(mix: true)
      section(gui, "Offline render") if editable
      patch_comparison_controls(gui) if comparison
      return unless editable
      patch_render_options(gui, patch, triggers, controls)
      patch_comparison_controls(gui) if @drafts.size > 1 && !comparison
    end

    private def patch_render_options(gui, patch, triggers, controls)
      last_play_control(gui)
      limit = render_limit(patch)
      fields = {} of String => U::TextField
      if @render_options
        lanes = @render_lanes
        duration = input(gui, "Maximum seconds", limit) { |text| @render_seconds = text if @render_lanes.same?(lanes) }
        patch_view_actions(gui, duration, fields)
        @render_control ||= controls.first?.try(&.id)
        @hit_trigger ||= triggers.first?.try(&.id)
        seconds = patch.duration
        axis = -> { PatchLane.frame_count(duration.buffer.text, seconds) }
        overview = patch_navigation(gui, axis, remember_render_inputs(duration, fields))
        patch_grid_controls(gui, duration, fields, !controls.empty? || @hit_timeline) if @show_patch_grid || @hit_timeline
        hit_panel(gui, triggers, axis, overview, fields) do
          render_curve_panel(gui, controls, axis, overview)
        end
        track_patch_inputs(duration, fields)
      else
        @flush_patch_inputs = nil
      end
      patch_draft_controls(gui)
      render_library_panel(gui, patch, duration, fields) if @render_library
      render_actions(gui, duration, fields)
      if @render_options
        gui.label("Only “in mix” playback uses mixer effects", size: 11, color: MUTED)
      else
        extra = @hit_lanes.any? { |_, lane| !lane.text.blank? } ? " · timed hits" : ""
        extra += " · automation" if @render_lanes.any? { |_, lane| !lane.keys.empty? }
        gui.label("Limit #{limit} s#{extra}", size: 11, color: MUTED)
      end
    end
  end
end
