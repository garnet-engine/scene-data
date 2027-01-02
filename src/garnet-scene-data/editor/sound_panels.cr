module Garnet::Editor
  class SoundMode
    private alias G = Garnet::Graphics
    private THEME   = U::Theme.dark
    private PRIMARY = THEME.color(:primary)
    private MUTED   = THEME.color(:muted)
    private TRACK   = Garnet::Color.new(0.08_f32, 0.10_f32, 0.12_f32)
    private SIGNAL  = Garnet::Color.new(0.29_f32, 0.82_f32, 0.68_f32)
    private CARD    = U::BoxStyle.new(fill: THEME.color(:background), radius: 5_f32, border: U::Border.new(1_f32, :border))

    private def selected_clip
      @clip.try { |id| context.assets.try(&.entry?(id)) }
    end

    private def clip_path
      entry = selected_clip || raise ArgumentError.new("Select a clip in the library")
      owner = context.assets.try(&.entry?(@reference.to_s)) || raise ArgumentError.new("Open a sound document")
      Path[entry.path].relative_to(Path[owner.path].parent).to_posix.to_s
    end

    # Only assets in the project database can be decoded. Relative paths
    # inside banks are resolved against their document's folder.
    private def clip_entry(name : String, relative = true)
      database = context.assets || return
      parent = database.entry?(@reference.to_s)
      path = relative && parent ? Path[parent.path].parent.join(name).normalize.to_posix.to_s : name
      entry = database.entry?(path) || database.entry?(name)
      entry if entry && entry.kind == "sound"
    end

    private def resolve_clip(name : String, relative = true)
      database = context.assets || raise ArgumentError.new("Open a project")
      entry = clip_entry(name, relative) || raise ArgumentError.new("Missing sound · #{name}")
      File.join(database.root, entry.path)
    end

    @stream_all = false
    @clip_streams = {} of String => Audio::MusicStream

    # Shared across plays of one document. Keep the tables stable across
    # bank triggers so changing groups preserves sequence and cooldown.
    private def clear_clips
      cancel_accent_load
      @loaded.clear
      @clip_streams.clear
    end

    private def clip_loading(kind, stream)
      return unless current.try(&.kind) == kind && stream != @stream_all
      stop(keep_profile: false)
      clear_clips
      @stream_all = stream
      @seen = nil
    end

    private def loading_controls(gui, kind, prefix)
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Auto", "#{prefix}-auto", !@stream_all) { clip_loading(kind, false) }
        button(gui, "Stream all", "#{prefix}-stream", @stream_all) { clip_loading(kind, true) }
      end
    end

    # Probe at most eight distinct clips per document and one second per clip.
    # An extra frame distinguishes a complete clip from a longer stream.
    def self.short_clip(path, rate, stream_all, count)
      return if stream_all || count >= 8
      Content::FileSource.new(path).open do |io|
        decoder = Kino::Audio::Decoder.new(io, sample_rate: rate, channels: 2)
        samples = Slice(Float32).new((rate + 1) * 2)
        frames = decoder.read(samples)
        raise ArgumentError.new("Empty clip · #{File.basename(path)}") if frames == 0
        Audio::Sound.new(samples[0, frames * 2], rate) if frames <= rate
      end
    end

    private def prepare_clips(names)
      names.each do |name|
        next if @loaded.has_key?(name) || @clip_streams.has_key?(name)
        path = resolve_clip(name)
        if clip = SoundMode.short_clip(path, @monitor.mixer.sample_rate, @stream_all, @loaded.size + @clip_streams.size)
          @loaded[name] = clip
        else
          @clip_streams[name] = Audio::MusicStream.new(path)
        end
      end
      names.select { |name| @clip_streams.has_key?(name) }
    end

    private def load_clip(name : String)
      @loaded[name] ||= Audio::Sound.load(Content::FileSource.new(resolve_clip(name)))
    end

    private def stop(*, keep_profile = true, disarm = false)
      cancel_stream_scan
      cancel_accent_load
      @monitor.stop(keep_profile: keep_profile, disarm: disarm)
      @notice = ""
    end

    private def toggle_loop
      return if @scene_audition
      @monitor.toggle_loop
      @seen = nil
      audition if @monitor.playing? && !@monitor.previewing_take? && !current.try(&.kind.in?("music", "sfxbank", "soundpatch"))
    end

    private def mute(name)
      @monitor.mute(name)
      @seen = nil
    end

    private def solo(name)
      @monitor.isolate(name)
      @seen = nil
    end

    private def toggle_solo(name)
      selection = @monitor.solos
      @monitor.solos = selection.includes?(name) ? selection - [name] : selection + [name]
      @seen = nil
    end

    private def clear_solos
      @monitor.solos = [] of String
      @seen = nil
    end

    def set_sound_solos(document : String, buses : Array(String))
      file = current
      unless file && file.kind == "mixer" && file.reference == document && @mix == document
        raise ArgumentError.new("Select the open mixer")
      end
      sync_mixer_document
      @monitor.solos = buses
      @seen = nil
      {solos: @monitor.solos, solo_paths: @monitor.solo_paths}
    end

    private def wave_snapshot
      return unless wave = @wave
      visible = @detail || wave
      {view: {first: visible.first, limit: visible.limit, peak: visible.peak, rms: visible.rms},
       frames: wave.frames, source_rate: wave.source_rate, channels: wave.channels,
       peak: wave.peak, rms: wave.rms, sample_rate: Audio::SAMPLE_RATE,
       position: @monitor.stream_position(wave.path, wave.frames)}
    end

    private def cancel_scan
      cancel_extract
      @wave_job.try(&.cancel)
      @wave_job = nil
      @seen = nil
    end

    private def clear_wave
      cancel_scan
      @wave = nil
      @detail = nil
      @region = nil
    end

    private def show_clip
      return unless @wave
      cancel_scan
      @detail = nil
    end

    private def clear_region
      show_clip
      @region = nil
    end

    private def zoom_region
      entry = selected_clip || return
      region = @region || return
      return if @wave_job
      waveform(entry, region)
    end

    def select_region(first : Int, limit : Int)
      wave = @wave || raise ArgumentError.new("Analyze the clip first")
      raise ArgumentError.new("Selection past end of clip") if limit > wave.frames
      @region = Audio::StreamRegion.new(first, limit)
      cancel_scan
      if (detail = @detail) && (first < detail.first || limit > detail.limit)
        @detail = nil
      end
    end

    private def waveform(entry, region : Audio::StreamRegion? = nil, *, ready : Proc(Nil)? = nil)
      return if @wave_job || (@wave && !region)
      path = resolve_clip(entry.reference, false)
      revision = entry.revision.presence
      job = context.jobs.submit("Waveform · #{File.basename(path)}", category: "audio") do |progress|
        SoundWave.scan(Content::FileSource.new(path, revision: revision), path, progress, region: region)
      end
      @seen = nil
      @wave_job = job
      job.on_success do |result|
        if @wave_job == job && @clip == entry.reference
          if region
            @detail = result
          else
            @wave = result
            ready.try(&.call)
          end
        end
      end
      job.on_failure { |error| problem(error) if @wave_job == job }
      job.on_finish do
        if @wave_job == job
          @wave_job = nil
          @seen = nil
        end
      end
    end

    private def stream_clip(entry, route, layer = false)
      path = resolve_clip(entry.reference, false)
      @monitor.play_stream(path, File.basename(entry.path), route, @region, layer: layer)
      waveform(entry)
    end

    private def prepare_pattern(file)
      raise ArgumentError.new("Select a variation bank first") unless file.try(&.kind) == "sfxbank"
      @show_pattern = true
      @seen = nil
    end

    private def audition_scene(scene, output)
      @monitor.play_scene(scene)
      @monitor.listen if output
    end

    def audition(*, output = true, pattern = false)
      @notice = ""
      file = current
      if scene = @scene_audition
        return audition_scene(scene, output)
      end
      prepare_pattern(file) if pattern
      case file.try(&.kind)
      when "soundpatch" then play_patch(file || return)
      when "music"
        return play_music(file || return, output)
      when "sfxbank" then return play_group(file || return, pattern, output)
      else
        entry = selected_clip || raise ArgumentError.new("Choose a clip in the sound library")
        stream_clip(entry, @route)
      end
      @monitor.listen if output
    rescue error
      @monitor.stop
      problem(error)
    end

    def layer(*, output = true, pcm = false)
      raise ArgumentError.new("Leave Scene Loops before layering clips") if @scene_audition
      raise ArgumentError.new("Open a mixer to layer clips") unless current.try(&.kind) == "mixer"
      entry = selected_clip || raise ArgumentError.new("Choose a clip first")
      if pcm
        raise ArgumentError.new("Clear the region before layering a full PCM clip") if @region
        @monitor.layer(load_clip(clip_path), File.basename(entry.path), @route)
      else
        stream_clip(entry, @route, layer: true)
      end
      @monitor.listen if output
      @notice = ""
    rescue error
      problem(error)
    end

    private def preview_entry(name, bus, relative = true)
      cancel_stream_scan
      @notice = ""
      route = @monitor.buses.has_key?(bus) ? bus : "master"
      if !relative && (entry = selected_clip) && entry.reference == name
        stream_clip(entry, route)
      else
        @monitor.play_stream(resolve_clip(name, relative), name, route)
      end
      @monitor.listen
    end

    private def rebuild(file)
      view
      clear_fade_menus
      {@library, @inspector, @transport}.each { |panel| panel.children.to_a.each(&.kill!) }
      build(@library) { |gui| library(gui) }
      if scene = @scene_audition
        mount_scene_audition(scene)
      elsif (stage = @zone_stage) && file && file.kind == "mixer" && (map = @monitor.config.acoustics) && (name = @zone_name) && map.zones.has_key?(name)
        mount_zone_stage(stage, file, map, name)
      elsif file && file.kind == "soundpatch"
        mount_patch(file)
      else
        build_studio(file)
      end
      build_inspector(file)
      build(@transport) { |gui| transport(gui, file.try(&.kind)) }
    end

    private def build_studio(file)
      panel = studio_scroll
      panel.children.to_a.each(&.kill!)
      build(panel) do |gui|
        if file
          gui.row(wrap: true, align: :center, gap: 6, shrink: 0) do
            gui.label(File.basename(file.path), size: 15)
            gui.label("Unsaved", color: PRIMARY) if file.dirty?
            gui.spacer
            button(gui, "Save", "save") { save }
          end
        end
        case file.try(&.kind)
        when "falloff" then distance_panel(gui)
        when "sfxbank" then bank_panel(gui, file.document.tree) if file
        when "music"   then music_panel(gui, file.document.tree) if file
        else                mixer_panel(gui, !!file)
        end
      end
    end

    private def build_inspector(file)
      build(@inspector) do |gui|
        if scene = @scene_audition
          scene_inspector(gui, scene)
          next
        end
        if @mix_page == :zones && file.try(&.kind) == "mixer"
          zone_controls(gui, @monitor.config)
          next
        end
        asset_inspector(gui, file)
      end
    end

    private def asset_inspector(gui, file)
      case file.try(&.kind)
      when "sfxbank"    then group_controls(gui, file.document.tree) if file
      when "music"      then music_controls(gui, file.document.tree) if file
      when "soundpatch" then patch_controls(gui, file.document.tree) if file
      when "mixer"      then strip_controls(gui)
      when "falloff"    then distance_controls(gui)
      else                   gui.label("Choose a mixer to edit routing.", color: MUTED)
      end
      spatial_panel(gui) unless file.try(&.kind.in?("music", "soundpatch"))
    end

    private def build(panel, &)
      U.build(panel, context.font, text_size: 12, text_color: THEME.color(:foreground)) { |gui| yield gui }
    end

    private def section(gui, title)
      gui.label(title, size: 13, color: MUTED, padding: 3, shrink: 0)
    end

    private def button(gui, text, id, active = false, &action : ->)
      gui.button(text, U::Semantics.new(:button, text, test_id: "sound-#{id}"), color: active ? PRIMARY : THEME.color(:foreground),
        size: 12, padding: 5, shrink: 0) do |event|
        event.defer do
          begin
            action.call
          rescue error
            problem(error)
          end
          nil
        end
      end
    end

    private def input(gui, label, value, *, max_bytes = 4096, caption = label, min_width = 0, &update : String ->)
      gui.label(caption, size: 11, color: MUTED, shrink: 0) unless label == "Search"
      field = U::TextField.new(value, context.font, 12_f32, max_bytes: max_bytes)
      entity = gui.add(U::Widgets.text_field(field), U::Semantics.new(:text_field, label, test_id: "sound-input:#{label}"),
        height: 28, padding: 5, min_width: min_width, shrink: 0)
      state = entity[U::Interactive].state
      state.on(:blur) { |event| event.defer { update.call(field.buffer.text); nil } }
      state.on(:click) { |event| event.defer { update.call(field.buffer.text); nil } unless event.local_position }
      field
    end

    private def slider(gui, caption, id, value, low = 0.0, high = 1.0, step = 0.01, *, live = false, snapshot : Audio::MixTarget? = nil, control : (String | Audio::SendTarget | Audio::InsertTarget | BusTrim)? = nil, &change : Float32 ->)
      gui.row(align: :center, gap: 6, shrink: 0) do
        gui.label(caption, size: 11, color: MUTED) unless caption.empty?
        bar = gui.slider(value, U::Semantics.new(:slider, caption.empty? ? id : caption, test_id: "sound-slider:#{id}"),
          minimum: low, maximum: high, step: step, grow: 1, min_width: 42, height: 20, padding: 2)
        gui.label(size: 11, width: 48) { bar[U::Amount].value.round(2).to_s }
        state = bar[U::Interactive].state
        previous = bar[U::Amount].value
        {U::EventKind::PointerUp, U::EventKind::Blur}.each do |kind|
          state.on(kind) do |event|
            event.defer do
              if (amount = bar[U::Amount]?.try(&.value)) && previous != amount
                previous = amount
                change.call(amount)
              end
              nil
            end
          end
        end
        if snapshot
          snapshot_drag(bar, state, snapshot, previous)
        elsif control
          state.on(:pointer_move) { |event| event.defer { @monitor.preview_control(control, bar[U::Amount].value); nil } if state.pressed? }
          state.on(:pointer_cancel) { |event| event.defer { bar << U::Amount.new(previous); @monitor.preview_control(control, previous); nil } }
        elsif live
          state.on(:pointer_move) { |event| event.defer { change.call(bar[U::Amount].value); nil } if state.pressed? }
        end
      end
    end

    private def library(gui)
      button(gui, "Scene Loops", "scene-loops", !!@scene_audition) { toggle_scene_audition } if can_audition_scene?
      section(gui, "New asset")
      field = input(gui, "Asset name", @name) { |text| @name = text }
      gui.row(wrap: true, gap: 4, shrink: 0) do
        SoundDocuments::KINDS.each do |kind|
          button(gui, "+ #{title(kind)}", "new:#{kind}") { @name = field.buffer.text; create(kind) }
        end
      end
      section(gui, "Find project audio")
      input(gui, "Search", @query) { |value| @query = value.strip.downcase }
      (SoundDocuments::KINDS + ["sound"]).each do |kind|
        items = entries(kind).select { |entry| entry.path.downcase.includes?(@query) || entry.reference.downcase.includes?(@query) }
        next if items.empty?
        section(gui, "#{title(kind)}  ·  #{items.size}")
        items.each do |entry|
          id = entry.reference
          if kind == "sound"
            button(gui, File.basename(entry.path), "clip:#{id}", @clip == id) do
              if current && !@scene_audition
                @clip = id
                clear_wave
              else
                open_asset(id)
              end
            end
          elsif kind == "soundpatch" && current.try(&.kind) == "soundpatch" && @reference != id
            gui.row(wrap: true, align: :center, gap: 4, shrink: 0) do
              button(gui, File.basename(entry.path, ".soundpatch.json"), "asset:#{id}") { open_asset(id) }
              gui.spacer
              button(gui, "+ Use", "subpatch:#{id}") { use_subpatch(id) }
            end
          else
            button(gui, File.basename(entry.path, ".#{kind}.json"), "asset:#{id}", @reference == id) { open_asset(id) }
          end
        end
      end
    end

    private def clip_controls(gui, kind)
      unless entry = selected_clip
        gui.label("No clip selected", color: MUTED)
        return
      end
      if kind.in?("music", "sfxbank", "soundpatch")
        button(gui, "Listen to clip", "listen") { preview_entry(entry.reference, "master", false) }
      else
        button(gui, "Loop", "loop", @monitor.looping?) { toggle_loop }
        if kind == "mixer"
          button(gui, "+ Layer", "layer") { layer }
          button(gui, "+ PCM", "layer-pcm") { layer(pcm: true) } if @monitor.config.max_real_clips && !@region
        end
      end
      button(gui, "Place 3D loop", "place-loop") { place_loop } if can_place_loop?
      gui.label(File.basename(entry.path), color: MUTED)
      if job = @wave_job
        button(gui, "Cancel scan", "cancel-wave") { cancel_scan }
        gui.label(size: 11, color: MUTED) { job.message || "Analyzing…" }
      elsif !@wave
        button(gui, "Waveform", "wave") { waveform(entry) }
      end
    end

    private def transport(gui, kind)
      gui.row(align: :center, gap: 7, shrink: 0, wrap: true) do
        action = kind == "music" ? "Play state" : (kind == "sfxbank" ? "Trigger" : "Play")
        action = "Play playlist" if kind == "music" && @music_page == :playlist
        action = "Play scene" if @scene_audition
        button(gui, action, "play", true) { audition }
        button(gui, "Stop", "stop") { stop(disarm: true) }
        record_button(gui)
        clip_controls(gui, kind) unless @scene_audition
        gui.spacer
        button(gui, "Analyze", "analyzer", !!@monitor.analyzer) { toggle_analyzer }
        gui.label("Master", size: 11)
        meter(gui, "master", 125)
        gui.label(width: 72, revision: -> { @monitor.revision }) { db_label("master") }
      end
      if !@scene_audition && (wave = @detail || @wave)
        timeline(gui, wave, kind == "mixer" || !kind ? @route : "master")
      end
      @monitor.analyzer.try { |probe| analyzer_panel(gui, probe) }
      recording_status(gui)
      transport_status(gui)
    end

    private def preview_status
      if preview = @monitor.patch_preview
        position = @monitor.patch_preview_position || 0
        route = preview.bus.try { |bus| "Mix → #{bus}" } || "Dry"
        "#{preview.label} · #{route} · #{(position / Audio::SAMPLE_RATE).round(3)} / #{(preview.frames / Audio::SAMPLE_RATE).round(3)} s"
      elsif take = @monitor.take_preview
        case take.kind
        when TakePreview::Kind::Loop then "Looping take · Stop to end preview"
        when TakePreview::Kind::Join then "Previewing loop join · end to start"
        else                              "Previewing take · bypassing the mixer rack"
        end
      end
    end

    private def transport_status(gui)
      gui.label(size: 11, color: @notice.empty? ? MUTED : PRIMARY, shrink: 0) do
        if !@notice.empty?
          @notice
        elsif status = preview_status
          status
        elsif @stream_job
          current.try(&.kind) == "sfxbank" ? "Measuring variations…" : "Measuring music clips…"
        elsif !@monitor.message.empty?
          @monitor.message
        elsif list = @monitor.playlist
          playlist_status(list)
        elsif player = @monitor.player
          music_status(player)
        elsif @monitor.tracks.empty?
          idle_status
        else
          "#{@monitor.tracks.size} voices  ·  " + @monitor.tracks.first(5).join("   ·   ") { |track| "#{track.name} → #{track.bus}" }
        end
      end
    end

    private def idle_status
      return "Waiting for next trigger" if @monitor.repeating?
      return "Listening  ·  No audible loops here" if @monitor.scene_playing?
      "Ready  ·  #{@mix || "Direct to master"}"
    end

    private def level_text(level)
      level > 0 ? "#{(20 * ::Math.log10(level)).round(1)}" : "−∞"
    end

    private def wave_range(span)
      if span.limit - span.first < Audio::SAMPLE_RATE // 100
        return "#{span.first} – #{span.limit} frames"
      end
      "#{(span.first / Audio::SAMPLE_RATE).round(3)} – #{(span.limit / Audio::SAMPLE_RATE).round(3)} s"
    end

    private def timeline(gui, wave, bus)
      gui.row(align: :center, gap: 8, shrink: 0, wrap: true) do
        span = @detail ? wave_range(wave) : "#{(wave.frames / Audio::SAMPLE_RATE).round(3)} s"
        gui.label("#{span}  ·  #{wave.source_rate} Hz  ·  #{wave.channels} ch", size: 11)
        gui.label("Peak #{level_text(wave.peak)}  ·  RMS #{level_text(wave.rms)} dBFS", size: 11, color: MUTED)
        gui.spacer
        if take_available?
          button(gui, @region ? "Edit selection" : "Edit copy", "edit-clip") { extract_take }
        end
        if region = @region
          same = region.first == wave.first && region.limit == wave.limit
          unless same
            gui.label(wave_range(region), size: 11, color: PRIMARY)
            button(gui, "Zoom to region", "zoom-region") { zoom_region } unless @wave_job
          end
          button(gui, "Full clip", "show-clip") { show_clip } if @detail
          button(gui, "Play region", "play-region") { seek(wave, bus, region.first) }
          button(gui, "Clear", "clear-region") { clear_region }
        else
          gui.label("Click to listen  ·  Drag to select", size: 11, color: MUTED)
        end
      end
      grid = section_grid
      section_wave_controls(gui, grid) if grid
      strip = gui.panel(height: grid ? 60 : 36, shrink: 0, box: CARD)
      strip << U::Semantics.new(:button, "Audition from position or drag a region", test_id: "sound-waveform")
      strip << U::Interactive.new
      bind_wave(strip, wave, bus, grid)
    end

    private def bind_wave(strip, wave, bus, grid)
      clip = wave_patch_clip
      selection = wave_input(strip, wave, grid) do |region, frame|
        if (@detail || @wave) == wave
          region ? select_region(region.first, region.limit) : seek(wave, bus, frame)
        end
      end
      strip << U::ContentPaint.new do |canvas, width, height|
        draw_wave(canvas, width, height, wave, selection.call || @region, grid)
        paint_patch_range(canvas, width, height, wave, clip)
      end
      strip[U::Interactive].state.on(:click) { |event| event.defer { seek(wave, bus, @region.try(&.first) || 0_i64); nil } unless event.local_position }
    end

    private def wave_input(strip, wave, grid, &commit : Audio::StreamRegion?, Int64 ->)
      range_input(strip, -> { wave }, grid, &commit)
    end

    private def range_input(strip, extent, grid, &commit : Audio::StreamRegion?, Int64 ->)
      state = strip[U::Interactive].state
      anchor = nil.as(Float32?)
      drag = nil.as(Audio::StreamRegion?)
      state.on(:pointer_down) { |event| anchor = event.local_position.try(&.[0]) }
      state.on(:pointer_move) do |event|
        if (start = anchor) && (point = event.local_position)
          drag = dragged_region(extent.call, start, point[0], event.target_width, grid)
        end
      end
      state.on(:pointer_cancel) { |_| anchor = nil; drag = nil }
      state.on(:pointer_up) do |event|
        start = anchor
        anchor = nil
        drag = nil
        next unless start && (point = event.local_position) && event.target_width > 0
        wave = extent.call
        region = dragged_region(wave, start, point[0], event.target_width, grid)
        frame = frame_at(wave, point[0], event.target_width)
        event.defer do
          commit.call(region, frame)
          nil
        end
      end
      -> { drag }
    end

    private def frame_at(wave, x, width)
      wave.first + ((x.to_f64 / width).clamp(0.0, 1.0) * wave.frames).to_i64.clamp(0_i64, wave.frames - 1)
    end

    private def dragged_region(wave, start, finish, width, grid)
      return if width <= 0 || (finish - start).abs < 3
      first, last = {frame_at(wave, start, width), frame_at(wave, finish, width)}.minmax
      region = Audio::StreamRegion.new(first, last + 1)
      grid ? grid.snap(region, wave, @section_snap) : region
    end

    private def draw_wave(canvas, width, height, wave, region, grid)
      full = @wave || return
      if (frame = @monitor.stream_position(wave.path, full.frames)) && wave.first <= frame < wave.limit
        x = ((frame - wave.first) / wave.frames * width).to_f32
      end
      paint_wave(canvas, width, height, wave, region, grid, x)
    end

    private def paint_wave(canvas, width, height, wave, region, grid, x)
      if region && region.limit > wave.first && region.first < wave.limit
        left = width * (({region.first, wave.first}.max - wave.first) / wave.frames)
        right = width * (({region.limit, wave.limit}.min - wave.first) / wave.frames)
        quad(canvas, left, 0, right - left, height, Garnet::Color.new(0.22_f32, 0.30_f32, 0.36_f32))
        quad(canvas, left, 0, 1, height, PRIMARY) if region.first >= wave.first
        quad(canvas, right - 1, 0, 1, height, PRIMARY) if region.limit <= wave.limit
      end
      top = grid ? 17_f32 : 0_f32
      section_ticks(canvas, width, wave, grid) if grid
      spacing = width / wave.peaks.size
      wave.peaks.each_with_index do |peak, index|
        left = index * spacing
        quad(canvas, left, top + (height - top) * (1 - peak) / 2, spacing * 0.74, (height - top) * peak, x && left < x ? SIGNAL : MUTED)
      end
      quad(canvas, x, 0, 2, height, PRIMARY) if x
    end

    private def seek(wave, bus, frame)
      return unless (@detail || @wave) == wave
      entry = selected_clip || return
      @notice = ""
      clear_region if (region = @region) && !(region.first <= frame < region.limit)
      @monitor.play_stream(resolve_clip(entry.reference, false), File.basename(entry.path), bus, @region, start: frame)
      @monitor.listen
    rescue ex
      @monitor.stop
      problem(ex)
    end

    private def db_label(name)
      level = @monitor.meter(name)
      peak = {level.peak_left, level.peak_right}.max
      peak > 0 ? "#{(20 * ::Math.log10(peak)).round(1)} dB" : "−∞ dB"
    end

    private def quad(canvas, x, y, width, height, color)
      return unless width > 0 && height > 0
      canvas.save do
        canvas.translate(x.to_f32, y.to_f32)
        canvas.scale(width.to_f32, height.to_f32)
        canvas.draw_mesh(G::Drawing::QUAD, G::Material.new(G::TextureRegion.new(G::Drawing.white), tint: color))
      end
    end

    private def meter(gui, name, fixed_width = nil)
      entity = gui.panel(height: 13, width: fixed_width || L::Length.percent(100_f32), shrink: 0)
      entity << U::Semantics.new(:image, "#{name} stereo levels", test_id: "sound-meter:#{name}")
      entity << U::ContentPaint.new do |canvas, width, _|
        levels = @monitor.meter(name)
        {levels.peak_left, levels.peak_right}.each_with_index do |peak, i|
          y = i * 7
          quad(canvas, 0, y, width, 5, TRACK)
          next if peak <= 0
          fraction = (1 + ::Math.log10(peak) / 3).clamp(0.0, 1.0)
          quad(canvas, 0, y, width * fraction, 5, peak >= 1 ? Garnet::Color.new(1_f32, 0.33_f32, 0.24_f32) : SIGNAL)
        end
      end
    end

    private def spatial_panel(gui)
      section(gui, "Listener  ·  drag the source")
      pad_height = 132_f32
      pad = gui.panel(height: pad_height, shrink: 0, box: CARD)
      pad << U::Interactive.new
      pad << U::Semantics.new(:slider, "Emitter position", test_id: "sound-position")
      pad << U::ContentPaint.new do |canvas, width, height|
        quad(canvas, width / 2, 0, 1, height, MUTED)
        quad(canvas, 0, height / 2, width, 1, MUTED)
        quad(canvas, width / 2 - 3, height / 2 - 3, 6, 6, SIGNAL)
        extent = {24_f32, @monitor.range}.max
        x = (@monitor.x / extent).clamp(-1_f32, 1_f32)
        y = (@monitor.y / extent).clamp(-1_f32, 1_f32)
        quad(canvas, (1 + x) * (width - 10) / 2, (1 + y) * (height - 10) / 2, 10, 10, PRIMARY)
      end
      state = pad[U::Interactive].state
      {U::EventKind::PointerDown, U::EventKind::PointerMove}.each do |kind|
        state.on(kind) do |event|
          next unless kind.pointer_down? || state.pressed?
          point = event.local_position || next
          next unless event.target_width > 0
          x = (point[0] / event.target_width).clamp(0_f32, 1_f32)
          y = (point[1] / pad_height).clamp(0_f32, 1_f32)
          extent = {24_f32, @monitor.range}.max
          event.defer { @monitor.place((2 * x - 1) * extent, (2 * y - 1) * extent); nil }
        end
      end
      gui.label(size: 11, color: MUTED) do
        gain, pan = @monitor.spatial
        "#{::Math.hypot(@monitor.x, @monitor.y).round(1)} units  ·  Gain #{gain.round(2)}  ·  Pan #{pan.round(2)}"
      end
      slider(gui, "Range", "range", @monitor.range, 1, 80, 1, live: true) { |v| @monitor.place(range: v) }
      slider(gui, "Occlusion", "occlusion", @monitor.obstruction, live: true) { |v| @monitor.place(obstruction: v) }
      button(gui, "Center source", "center") { @monitor.place(0_f32, 0_f32) }
    end
  end
end

require "./sound_automation"
require "./sound_strips"
require "./sound_curves"
require "./sound_distance"
require "./sound_banks"
require "./sound_transitions"
require "./sound_playlist"
require "./sound_patch"
require "./sound_subpatches"

require "./sound_zones"
