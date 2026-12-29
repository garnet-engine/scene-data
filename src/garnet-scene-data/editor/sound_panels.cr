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
    private def load_clip(name : String, relative = true)
      database = context.assets || raise ArgumentError.new("Open a project")
      parent = database.entry?(@reference.to_s)
      path = relative && parent ? Path[parent.path].parent.join(name).normalize.to_posix.to_s : name
      entry = database.entry?(path) || database.entry?(name)
      raise ArgumentError.new("Missing sound · #{name}") unless entry && entry.kind == "sound"
      source = Content::FileSource.new(File.join(database.root, entry.path))
      return Audio::Sound.load(source) unless relative
      @loaded[name] ||= Audio::Sound.load(source)
    end

    private def stop
      @monitor.stop
      @notice = ""
    end

    private def toggle_loop
      @monitor.toggle_loop
      @seen = nil
      audition if @monitor.playing? && !current.try(&.kind.in?("music", "sfxbank", "soundpatch"))
    end

    private def mute(name)
      @monitor.mute(name)
      @seen = nil
    end

    private def solo(name)
      @monitor.isolate(name)
      @seen = nil
    end

    private def waveform(entry)
      if cached = @wave
        return cached[1] if cached[0] == entry.reference
      end
      sound = load_clip(entry.reference, false)
      @wave = {entry.reference, sound, AudioThumbnail.peaks_for_sound(sound, 192)}
      @seen = nil
      sound
    end

    def audition(*, output = true, pattern = false)
      @notice = ""
      file = current
      if pattern
        raise ArgumentError.new("Select a variation bank first") unless file.try(&.kind) == "sfxbank"
        @show_pattern = true
        @seen = nil
      end
      case file.try(&.kind)
      when "soundpatch" then play_patch(file || return)
      when "music"      then play_music(file || return)
      when "sfxbank"    then play_group(file || return, pattern)
      else
        entry = selected_clip || raise ArgumentError.new("Choose a clip in the sound library")
        @monitor.play_clip(waveform(entry), File.basename(entry.path), @route)
      end
      @monitor.listen if output
    rescue error
      @monitor.stop
      problem(error)
    end

    def layer(*, output = true)
      raise ArgumentError.new("Open a mixer to layer clips") unless current.try(&.kind) == "mixer"
      entry = selected_clip || raise ArgumentError.new("Choose a clip first")
      @monitor.layer(waveform(entry), File.basename(entry.path), @route)
      @monitor.listen if output
      @notice = ""
    rescue error
      problem(error)
    end

    private def play_music(file)
      music = Audio::AdaptiveMusic.from_json(file.document.tree)
      music.stems.each { |stem| load_clip(stem.sound) }
      target = @selected || music.initial_state
      if player = @monitor.player
        music.transition(player.source_state, target).accent.try { |name| load_clip(name) }
      end
      @monitor.music(music, @loaded, target)
    end

    private def play_group(file, pattern)
      bank = Audio::SfxBank.from_json(file.document.tree)
      name = @selected || raise ArgumentError.new("Create a group from a clip first")
      group = bank.groups[name]
      group.entries.each { |entry| load_clip(entry.sound) }
      params = {} of String => String
      group.switch_parameter.try { |key| params[key] = @switch.presence || group.switch_cases.keys.first? || "" }
      if pattern
        settings = @draft_pattern
        @monitor.run_pattern(bank, @loaded, name, params, count: settings.count, interval: settings.interval,
          jitter: settings.jitter, after_clip: settings.after_clip, seed: settings.seed, delay: settings.delay)
      else
        @monitor.trigger(bank, @loaded, name, params)
      end
    end

    private def preview_entry(name, bus, relative = true)
      @notice = ""
      @monitor.play_clip(load_clip(name, relative), name, @monitor.buses.has_key?(bus) ? bus : "master")
      @monitor.listen
    end

    private def rebuild(file)
      view
      {@library, @inspector, @transport}.each { |panel| panel.children.to_a.each(&.kill!) }
      build(@library) { |gui| library(gui) }
      if file && file.kind == "soundpatch"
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
        when "sfxbank" then bank_panel(gui, file.document.tree) if file
        when "music"   then music_panel(gui, file.document.tree) if file
        else                mixer_panel(gui, !!file)
        end
      end
    end

    private def build_inspector(file)
      build(@inspector) do |gui|
        case file.try(&.kind)
        when "sfxbank"    then group_controls(gui, file.document.tree) if file
        when "music"      then music_controls(gui, file.document.tree) if file
        when "soundpatch" then patch_controls(gui, file.document.tree) if file
        when "mixer"      then strip_controls(gui)
        else                   gui.label("Choose a mixer to edit routing.", color: MUTED)
        end
        spatial_panel(gui) unless file.try(&.kind.in?("music", "soundpatch"))
      end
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

    private def input(gui, label, value, &update : String ->)
      gui.label(label, size: 11, color: MUTED, shrink: 0) unless label == "Search"
      field = U::TextField.new(value, context.font, 12_f32)
      entity = gui.add(U::Widgets.text_field(field), U::Semantics.new(:text_field, label, test_id: "sound-input:#{label}"),
        height: 28, padding: 5, min_width: 0, shrink: 0)
      state = entity[U::Interactive].state
      state.on(:blur) { |event| event.defer { update.call(field.buffer.text); nil } }
      state.on(:click) { |event| event.defer { update.call(field.buffer.text); nil } unless event.local_position }
      field
    end

    private def slider(gui, caption, id, value, low = 0.0, high = 1.0, step = 0.01, *, live = false, fader : String? = nil, &change : Float32 ->)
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
        if fader
          state.on(:pointer_move) { |event| event.defer { @monitor.preview_gain(fader, bar[U::Amount].value); nil } if state.pressed? }
          state.on(:pointer_cancel) { |event| event.defer { bar << U::Amount.new(previous); @monitor.balance; nil } }
        elsif live
          state.on(:pointer_move) { |event| event.defer { change.call(bar[U::Amount].value); nil } if state.pressed? }
        end
      end
    end

    private def library(gui)
      section(gui, "New asset")
      field = input(gui, "Asset name", @name) { |text| @name = text }
      gui.row(wrap: true, gap: 4, shrink: 0) do
        SoundDocuments::KINDS.each do |kind|
          button(gui, "+ #{title(kind)}", "new:#{kind}") { @name = field.buffer.text; create(kind) }
        end
      end
      section(gui, "Find project audio")
      input(gui, "Search", @query) { |value| @query = value.strip.downcase }
      %w[mixer sfxbank music soundpatch sound].each do |kind|
        items = entries(kind).select { |entry| entry.path.downcase.includes?(@query) || entry.reference.downcase.includes?(@query) }
        next if items.empty?
        section(gui, "#{title(kind)}  ·  #{items.size}")
        items.each do |entry|
          id = entry.reference
          if kind == "sound"
            button(gui, File.basename(entry.path), "clip:#{id}", @clip == id) do
              if current
                @clip = id
                @wave = nil
              else
                open_asset(id)
              end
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
        button(gui, "+ Layer", "layer") { layer } if kind == "mixer"
      end
      gui.label(File.basename(entry.path), color: MUTED)
      button(gui, "Waveform", "wave") { waveform(entry) } unless @wave
    end

    private def transport(gui, kind)
      gui.row(align: :center, gap: 7, shrink: 0, wrap: true) do
        action = kind == "music" ? "Play state" : (kind == "sfxbank" ? "Trigger" : "Play")
        button(gui, action, "play", true) { audition }
        button(gui, "Stop", "stop") { stop }
        clip_controls(gui, kind)
        gui.spacer
        gui.label("Audition  ·  Master", size: 11)
        meter(gui, "master", 125)
        gui.label(width: 72, revision: -> { @monitor.revision }) { db_label("master") }
      end
      if wave = @wave
        timeline(gui, wave[1], wave[2], kind == "mixer" || !kind ? @route : "master")
      end
      transport_status(gui)
    end

    private def transport_status(gui)
      gui.label(size: 11, color: @notice.empty? ? MUTED : PRIMARY, shrink: 0) do
        if !@notice.empty?
          @notice
        elsif !@monitor.message.empty?
          @monitor.message
        elsif player = @monitor.player
          music_status(player)
        elsif @monitor.repeating? && @monitor.tracks.empty?
          "Waiting for next trigger"
        elsif @monitor.tracks.empty?
          "Ready  ·  #{@mix || "Direct to master"}"
        else
          "#{@monitor.tracks.size} voices  ·  " + @monitor.tracks.first(5).join("   ·   ") { |track| "#{track.name} → #{track.bus}" }
        end
      end
    end

    private def timeline(gui, sound, peaks, bus)
      gui.row(align: :center, gap: 8, shrink: 0) do
        gui.label("#{(sound.frames / sound.sample_rate).round(2)} s  ·  Click to audition", size: 11, color: MUTED)
        wave = gui.panel(grow: 1, min_width: 0, height: 36, box: CARD)
        wave << U::Semantics.new(:button, "Audition from position", test_id: "sound-waveform")
        wave << U::Interactive.new
        wave << U::ContentPaint.new do |canvas, width, height|
          x = @monitor.playhead(sound).try { |fraction| fraction * width }
          spacing = width / peaks.size
          peaks.each_with_index do |peak, index|
            left = index * spacing
            quad(canvas, left, height * (1 - peak) / 2, spacing * 0.74, height * peak, x && left < x ? SIGNAL : MUTED)
          end
          quad(canvas, x, 0, 2, height, PRIMARY) if x
        end
        wave[U::Interactive].state.on(:click) do |event|
          point = event.local_position
          fraction = point && event.target_width > 0 ? point[0] / event.target_width : 0_f32
          event.defer { seek(sound, bus, fraction); nil }
        end
      end
    end

    private def seek(sound, bus, fraction)
      entry = selected_clip || return
      @notice = ""
      @monitor.play_clip(sound, File.basename(entry.path), bus, fraction)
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
        quad(canvas, (1 + @monitor.x / 24) * width / 2 - 5, (1 + @monitor.y / 24) * height / 2 - 5, 10, 10, PRIMARY)
      end
      state = pad[U::Interactive].state
      {U::EventKind::PointerDown, U::EventKind::PointerMove}.each do |kind|
        state.on(kind) do |event|
          next unless kind.pointer_down? || state.pressed?
          point = event.local_position || next
          next unless event.target_width > 0
          x = (point[0] / event.target_width).clamp(0_f32, 1_f32)
          y = (point[1] / pad_height).clamp(0_f32, 1_f32)
          event.defer { @monitor.place(x * 48 - 24, y * 48 - 24); nil }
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
require "./sound_banks"
require "./sound_transitions"
require "./sound_patch"
