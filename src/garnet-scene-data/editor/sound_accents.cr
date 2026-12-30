module Garnet::Editor
  class SoundMode
    @accent_job : Job?
    @loading_accent : String?

    private def setup_accents
      context.commands.register("sound.preload_accent", "Preload selected transition accent", category: "Sound", mode: "sound", enabled: -> { accent_cached? == false }) do
        selected_accent.try { |name| preload_accent(name) }
      end
      context.commands.register("sound.stream_accent", "Stream selected transition accent", category: "Sound", mode: "sound", enabled: -> { accent_cached? == true }) do
        selected_accent.try { |name| stream_accent(name) }
      end
    end

    # Neither action applies when the selected rule has no pickup.
    private def accent_cached?
      name = selected_accent || return
      @loaded.has_key?(name) || @loading_accent == name
    end

    private def selected_accent
      file = current || return
      return unless file.kind == "music" && @music_page == :transitions
      target = @selected || return
      music = Audio::AdaptiveMusic.from_json(file.document.tree)
      music.transition(@transition_source, @all_targets ? "*" : target).accent
    end

    private def accent_cache
      return unless current.try(&.kind) == "music"
      {clips: @loaded.keys, loading: @loading_accent, job: @accent_job.try(&.id)}
    end

    private def cancel_accent_load
      @accent_job.try(&.cancel)
      @accent_job = nil
      @loading_accent = nil
      @seen = nil
    end

    private def stream_accent(name)
      cancel_accent_load if name == @loading_accent
      @loaded.delete(name)
      @notice = ""
      @seen = nil
    end

    # Playback keeps streaming until the decoded clip is ready. The player
    # shares the lookup, while each scheduled voice retains its own source.
    private def preload_accent(name)
      return if @loaded.has_key?(name) || @loading_accent == name
      file = current || return
      source = Content::FileSource.new(resolve_clip(name))
      revision = file.document.revision
      catalog = context.assets.try(&.revision)
      rate = @monitor.mixer.sample_rate
      cancel_accent_load
      job = context.jobs.submit("Preload · #{File.basename(name)}", category: "audio") do |progress|
        progress.check!
        Audio::Sound.load(source, sample_rate: rate)
      end
      @accent_job = job
      @loading_accent = name
      @notice = ""
      job.on_success do |clip|
        next if job.cancel_requested?
        next unless @accent_job == job && current == file
        next unless file.document.revision == revision && context.assets.try(&.revision) == catalog
        @loaded[name] = clip
      end
      job.on_failure { |error| problem(error) if @accent_job == job }
      job.on_finish do
        if @accent_job == job
          @accent_job = nil
          @loading_accent = nil
          @seen = nil
        end
      end
    rescue error
      problem(error)
    end

    private def accent_controls(gui, name)
      gui.row(wrap: true, gap: 6, align: :center, shrink: 0) do
        gui.label(name, size: 11, color: MUTED)
        gui.spacer
        if @loading_accent == name
          button(gui, "Cancel preload", "cancel-accent") { cancel_accent_load }
        elsif clip = @loaded[name]?
          gui.label("PCM · #{(clip.frames * 8 / 1024).ceil.to_i} KiB", size: 11, color: SIGNAL)
          button(gui, "Stream", "stream-accent") { stream_accent(name) }
        else
          gui.label("Stream", size: 11, color: SIGNAL)
          button(gui, "Preload", "preload-accent") { preload_accent(name) }
        end
      end
    end
  end
end
