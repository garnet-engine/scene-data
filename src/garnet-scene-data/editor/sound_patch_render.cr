require "./sound_patch_automation"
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

    def render(progress : JobProgress)
      source = sequence(progress)
      take = SoundTake.new(@frames, asset: @asset)
      buffer = Slice(Float32).new(2048 * 2)
      while take.active? && !source.finished?
        progress.check!
        count = source.render(buffer, RATE)
        break if count.zero?
        take.append(buffer[0, count * 2])
        if failure = take.storage_error
          raise IO::Error.new(failure)
        end
        progress.report(take.frames / @frames)
      end
      raise ArgumentError.new("Patch finished before producing audio") if take.frames.zero?
      take.finish
      progress.check!
      take
    rescue error
      take.try(&.release)
      raise error
    ensure
      source.try(&.close)
    end
  end

  class SoundMode
    @patch_render_job : Job?
    @last_play : PatchPerformance?
    @render_seconds : String?
    @render_hits = {} of String => String
    @render_options = false

    private def setup_patch_render(commands)
      setup_render_curves(commands)
      setup_render_library(commands)
      commands.register("sound.preview_last_play", "Preview last patch performance", category: "Sound", mode: "sound",
        enabled: -> { can_preview_patch? && !!@last_play.try(&.ready?) }) { preview_last_play }
      commands.register("sound.preview_render", "Preview patch with render automation", category: "Sound", mode: "sound",
        enabled: -> { can_preview_patch? }) { preview_patch_render }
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
      current.try(&.kind) == "soundpatch" && (take_available? || editable_take? || (mix && armed_take?))
    end

    private def render_limit(patch)
      @render_seconds || (patch.duration > 0 ? patch.duration : 5.0).to_s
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

    def render_patch(seconds : String? = nil, hits : Hash(String, String)? = nil, *, preview = nil, output = true, mix = false)
      reset_audition(current)
      submit_patch_render(preview, output: output, mix: mix) do |patch|
        preset = PatchRenderPreset.capture(patch, @patch_values, @stream_all, seconds || render_limit(patch), hits || @render_hits, @render_lanes)
        preset.curves.each do |name, lane|
          if (key = lane.keys.last?) && key.frame >= preset.frames
            raise ArgumentError.new("#{name} key at frame #{key.frame} exceeds the render. Move it or extend the limit.")
          end
        end
        Audio::PatchPreset.from_json(patch, JSON.parse(preset.snapshot.to_json))
      end
    end

    private def submit_patch_render(preview = nil, *, output = true, mix = false, preset_name = nil, &)
      return unless preview ? can_preview_patch?(mix: mix) : take_available?
      file = current || return
      return unless file.kind == "soundpatch"
      patch = Audio::SoundPatch.from_json(file.document.tree)
      settings = yield patch
      paths = patch.program.compact_map(&.clip).uniq!.to_h { |name| {name, resolve_clip(name)} }
      plan = PatchRender.new(patch, file.reference, paths, settings)
      if preview
        @monitor.preview_patch(plan.sequence(profile: mix), preview, preset_name, mix: mix)
        @monitor.listen if output
        @notice = ""
        @seen = nil
        return
      end
      queue_patch_render(file, plan)
    rescue error
      problem(error)
    end

    private def queue_patch_render(file, plan)
      session = context.session || return
      job = context.jobs.submit("Render patch · #{File.basename(file.path)}", category: "audio") do |progress|
        plan.render(progress)
      end
      @patch_render_job = job
      @notice = ""
      @seen = nil
      job.on_success do |take|
        if job.cancel_requested? || !session.same?(context.session) || @monitor.mixer.take
          take.release
        else
          @take_name = "patch_#{Time.utc.to_unix_ms}"
          @monitor.take = take
        end
      end
      job.on_failure { |error| problem(error) }
      job.on_finish do
        @patch_render_job = nil
        @seen = nil
      end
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

    private def render_actions(gui, duration, fields)
      remember = -> {
        @render_seconds = duration.buffer.text if duration
        @render_hits = fields.transform_values(&.buffer.text) unless fields.empty?
      }
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Preview", "preview-render") { remember.call; preview_patch_render } if can_preview_patch?
        button(gui, "Play in mix", "mix-render") { remember.call; preview_patch_render(mix: true) }
        button(gui, "Render to take", "render-patch", true) { remember.call; render_patch } if take_available?
        button(gui, "Options", "render-options", @render_options) { remember.call; @render_options = !@render_options; @seen = nil }
        button(gui, "Presets", "render-presets", @render_library) { remember.call; @render_library = !@render_library; @seen = nil }
      end
    end

    private def patch_render_controls(gui, patch, triggers, controls)
      return unless can_preview_patch?(mix: true)
      section(gui, "Offline render")
      last_play_control(gui)
      limit = render_limit(patch)
      fields = {} of String => U::TextField
      if @render_options
        duration = input(gui, "Maximum seconds", limit) { |text| @render_seconds = text }
        render_curve_panel(gui, controls, patch.duration, duration) unless controls.empty?
        unless triggers.empty?
          gui.label("Extra hits in seconds · separate with commas", size: 11, color: MUTED)
          triggers.each do |node|
            id = node.id
            fields[id] = input(gui, "Fire #{id} at", @render_hits.fetch(id, "")) { |text| @render_hits[id] = text }
          end
        end
      end
      render_library_panel(gui, patch, duration, fields) if @render_library
      render_actions(gui, duration, fields)
      if @render_options
        gui.label("Preview and render bypass mixer effects", size: 11, color: MUTED)
      else
        extra = @render_hits.values.any? { |value| !value.blank? } ? " · timed hits" : ""
        extra += " · automation" if @render_lanes.any? { |_, lane| !lane.keys.empty? }
        gui.label("Limit #{limit} s#{extra}", size: 11, color: MUTED)
      end
    end
  end
end
