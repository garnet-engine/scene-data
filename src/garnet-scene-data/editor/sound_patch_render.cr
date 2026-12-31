require "./sound_patch_automation"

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

  # A fresh voice owns the random sequence, stream cursors and timed events.
  # The worker never touches the transport, document, or audition cache.
  private class PatchRender
    RATE = Audio::SAMPLE_RATE
    @frames : Int32
    @events = {} of String => Array(Int64)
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

    def initialize(@patch : Audio::SoundPatch, @asset : String, @values : Hash(String, Float64),
                   @paths : Hash(String, String), @stream_all : Bool, seconds : String, hits : Hash(String, String), lanes : Hash(String, PatchLane))
      @frames = PatchLane.frame_count(seconds, @patch.duration)
      lanes.each { |name, lane| lane.schedule(name, @frames, @changes) }
      @changes.sort_by!(&.frame)
      length = @frames / RATE
      hits.each do |name, text|
        next if text.blank?
        times = text.split(',', Audio::PatchSource::MAX_HITS + 1)
        raise ArgumentError.new("Too many hits for #{name}") if times.size > Audio::PatchSource::MAX_HITS
        @events[name] = times.map do |time|
          at = time.strip.to_f64?
          unless at && at.finite? && 0 <= at < length && (at * RATE).round < @frames
            raise ArgumentError.new("Enter #{name} times from 0 to before #{length} seconds")
          end
          (at * RATE).round.to_i64
        end.sort!.uniq!
      end
    end

    private def voice(progress)
      clips = {} of String => Audio::Sound
      streams = {} of String => Audio::MusicStream
      @paths.each do |name, path|
        progress.check!
        if clip = SoundMode.short_clip(path, RATE, @stream_all, clips.size + streams.size)
          clips[name] = clip
        else
          streams[name] = Audio::MusicStream.new(path)
        end
      end
      Audio::PatchSource.new(@patch, clips, streams: streams)
    end

    def render(progress : JobProgress)
      source = voice(progress)
      @values.each { |name, value| source.parameter(name, value) }
      @events.each { |name, times| times.each { |frame| source.trigger(name, at_frame: frame) } }
      take = SoundTake.new(@frames, asset: @asset)
      buffer = Slice(Float32).new(2048 * 2)
      index = 0
      while take.active? && !source.finished?
        progress.check!
        # Split at each gesture so ramps can be interrupted mid-block.
        while change = @changes[index]?
          break if change.frame > take.frames
          change.apply(source)
          index += 1
        end
        boundary = @changes[index]?.try(&.frame) || @frames
        size = {buffer.size, (boundary - take.frames) * 2}.min.to_i
        count = source.render(buffer[0, size], RATE)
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
      commands.register("sound.render_last_play", "Render last patch performance to take", category: "Sound", mode: "sound",
        enabled: -> { take_available? && !!@last_play.try(&.ready?) }) { render_last_play }
      commands.register("sound.render_patch", "Render dry patch to editable take", category: "Sound", mode: "sound",
        enabled: -> { take_available? && current.try(&.kind) == "soundpatch" }) { render_patch }
      commands.register("sound.cancel_patch_render", "Cancel patch render", category: "Sound", mode: "sound",
        enabled: -> { !!@patch_render_job }) { @patch_render_job.try(&.cancel) }
    end

    private def render_limit(patch)
      @render_seconds || (patch.duration > 0 ? patch.duration : 5.0).to_s
    end

    private def render_last_play
      # A command can follow a draft edit before the next view refresh.
      reset_audition(current)
      if performance = @last_play
        submit_patch_render(performance: performance)
      end
    end

    def render_patch(seconds : String? = nil, hits : Hash(String, String)? = nil)
      reset_audition(current)
      submit_patch_render(seconds, hits)
    end

    private def submit_patch_render(seconds = nil, hits = nil, *, performance : PatchPerformance? = nil)
      return unless take_available?
      file = current || return
      return unless file.kind == "soundpatch"
      patch = Audio::SoundPatch.from_json(file.document.tree)
      paths = patch.program.compact_map(&.clip).uniq!.to_h { |name| {name, resolve_clip(name)} }
      plan = if performance
               PatchRender.new(patch, file.reference, paths, performance)
             else
               PatchRender.new(patch, file.reference, @patch_values.dup, paths, @stream_all, seconds || render_limit(patch), hits || @render_hits, @render_lanes)
             end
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

    private def patch_render_controls(gui, patch, triggers, controls)
      return unless take_available?
      section(gui, "Offline render")
      if play = @last_play
        if error = play.problem
          gui.label(error, size: 11, color: PRIMARY)
        elsif play.ready?
          gui.row(gap: 5, align: :center, wrap: true, shrink: 0) do
            button(gui, "Render last play", "render-last-play") { render_last_play }
            gui.label(size: 11, color: SIGNAL, revision: -> { @monitor.revision }) do
              "#{(play.frames / Audio::SAMPLE_RATE).round(3)} s · #{play.changes.size} changes"
            end
          end
        end
      end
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
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Render to take", "render-patch", true) do
          render_patch(duration.try(&.buffer.text), fields.empty? ? nil : fields.transform_values(&.buffer.text))
        end
        button(gui, "Options", "render-options", @render_options) { @render_options = !@render_options; @seen = nil }
      end
      if @render_options
        gui.label("Dry output · before mixer effects", size: 11, color: MUTED)
      else
        extra = @render_hits.values.any? { |value| !value.blank? } ? " · timed hits" : ""
        extra += " · automation" if @render_lanes.any? { |_, lane| !lane.keys.empty? }
        gui.label("Dry output · limit #{limit} s#{extra}", size: 11, color: MUTED)
      end
    end
  end
end
