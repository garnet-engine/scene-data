{% if Garnet.has_constant?(:Audio) %}
  module Garnet::Editor
    # Built-in previewer: audio clips (`.wav`, `.ogg`, `.flac`, `.mp3`),
    # SFX banks (`.sfxbank.json`), adaptive music packs (`.music.json`), and
    # voice packs (`*_voice.json` / `.voice.json`). Renders a live symmetric
    # waveform inside the square inspector preview with play/pause, loop
    # toggle, scrubbable mini timeline bar, optional clip/stem selector
    # dropdown, and speaker transcript display for dialogue lines.
    @[Plugin(id: "assets.preview.audio")]
    class AudioPreviewer < AssetPreviewer
      private alias U = Garnet::UI
      private alias L = Garnet::Layout
      private alias G = Garnet::Graphics
      private alias Entity = Garnet::Entity

      private THEME      = U::Theme.palette(0x1e2228, 0x262a30, 0xfbf8f2, 0xb8c0ce, 0xf6b47c, 0x795c4d, 0x3b424d, 0xf5a18e)
      private AUDIO_EXTS = {".wav", ".flac", ".mp3", ".ogg", ".opus", ".aiff", ".aif", ".caf", ".aac", ".m4a"}
      private BINS       = 84

      private DISCLOSURE_DOWN = Garnet::Vector::Path.build do |path|
        path.move_to(0, 0); path.line_to(8, 0); path.line_to(4, 8); path.close
      end
      private PLAY_ICON = Garnet::Vector::Path.build do |path|
        path.move_to(1, 0); path.line_to(9, 5); path.line_to(1, 10); path.close
      end
      private PAUSE_ICON = Garnet::Vector::Path.build do |path|
        path.rect(1, 0, 3, 10)
        path.rect(6, 0, 3, 10)
      end

      record Clip, label : String, path : String, subtitle : String? = nil, speaker : String? = nil,
        default_loop : Bool = false, mix_paths : Array(String)? = nil

      private class PlaybackScope < U::Scope
        def initialize(@active : Proc(Bool))
          super()
        end

        protected def needs_frame? : Bool
          !closed? && @active.call
        end
      end

      private class Session
        getter clips : Array(Clip)
        getter current_index : Int32 = 0
        getter revision : UInt64 = 0_u64
        getter? playing : Bool = false
        getter? looping : Bool = false
        getter peaks : Array(Float32) = Array(Float32).new(BINS, 0.04_f32)
        getter sample_rate : Int32 = Garnet::Audio::SAMPLE_RATE
        getter duration : Float32 = 0_f32
        getter playhead : Float32 = 0_f32
        getter info_line : String = ""
        getter error_text : String? = nil

        @sound : Garnet::Audio::Sound? = nil
        @mixer : Garnet::Audio::Mixer? = nil
        @device : Garnet::Audio::Device? = nil
        @voice : Garnet::Audio::Voice? = nil
        @closed = false

        def initialize(@clips : Array(Clip), @header_badge : String? = nil)
          load_clip(0) unless @clips.empty?
        end

        def current_clip : Clip?
          @clips[@current_index]?
        end

        def current_label : String
          current_clip.try(&.label) || "Audio"
        end

        def current_subtitle : String?
          current_clip.try(&.subtitle)
        end

        def current_speaker : String?
          current_clip.try(&.speaker)
        end

        def progress : Float32
          return 0_f32 unless @duration > 0_f32
          (@playhead / @duration).clamp(0_f32, 1_f32)
        end

        def time_label : String
          return "0.00s" unless @duration > 0_f32
          "#{sprintf("%.2f", @playhead)} / #{sprintf("%.2f", @duration)}s"
        end

        def select_clip(index : Int32) : Nil
          return unless index >= 0 && index < @clips.size
          was_playing = @playing
          stop_playback
          load_clip(index)
          start_playback if was_playing
        end

        def toggle_play : Nil
          return if @sound.nil?
          if @playing
            stop_playback
          else
            @playhead = 0_f32 if @duration > 0_f32 && @playhead >= @duration - 0.02_f32
            start_playback
          end
        end

        def toggle_loop : Nil
          @looping = !@looping
          if @playing
            resume_from(@playhead)
          end
          @revision &+= 1
        end

        def scrub(fraction : Float32) : Nil
          return unless @duration > 0_f32
          @playhead = (fraction.clamp(0_f32, 1_f32) * @duration)
          if @playing
            resume_from(@playhead)
          end
          @revision &+= 1
        end

        def advance(delta : Time::Span) : Nil
          return if @closed || !@playing
          if (device = @device) && (mixer = @mixer)
            device.pump(mixer, target_frames: 4096)
          end
          dt = delta.total_seconds.to_f32.clamp(0_f32, 0.05_f32)
          @playhead += dt
          if @duration > 0_f32 && @playhead >= @duration
            if @looping
              @playhead = @playhead % @duration
            else
              @playhead = @duration
              stop_playback
              return
            end
          end
          @revision &+= 1
        rescue ex : Garnet::Audio::Error
          @error_text = ex.message
          stop_playback
        end

        def close : Nil
          return if @closed
          @closed = true
          stop_playback
          @sound = nil
        end

        private def load_clip(index : Int32) : Nil
          @current_index = index
          @playhead = 0_f32
          @error_text = nil
          clip = @clips[index]? || return
          @looping = clip.default_loop
          sound = decode_clip(clip)
          @sound = sound
          @sample_rate = sound.sample_rate
          @duration = sound.frames.to_f32 / sound.sample_rate
          @peaks = compute_peaks(sound)
          khz = sprintf("%.1f kHz", @sample_rate / 1000.0)
          badge = @header_badge
          @info_line = badge ? "#{badge} · #{khz}" : "#{khz} · Stereo"
          @revision &+= 1
        rescue ex : Exception
          @sound = nil
          @duration = 0_f32
          @peaks = Array(Float32).new(BINS, 0.04_f32)
          @error_text = ex.message || "Unable to decode audio"
          @revision &+= 1
        end

        private def decode_clip(clip : Clip) : Garnet::Audio::Sound
          if paths = clip.mix_paths
            return mix_sounds(paths)
          end
          Garnet::Audio::Sound.load(Garnet::Content::FileSource.new(clip.path))
        end

        private def mix_sounds(paths : Array(String)) : Garnet::Audio::Sound
          loaded = paths.compact_map do |path|
            File.file?(path) ? Garnet::Audio::Sound.load(Garnet::Content::FileSource.new(path)) : nil
          end
          raise Garnet::Audio::Error.new("No playable stems found") if loaded.empty?
          return loaded.first if loaded.size == 1
          rate = loaded.first.sample_rate
          max_samples = loaded.max_of(&.samples.size)
          mixed = Slice(Float32).new(max_samples, 0_f32)
          scale = 1_f32 / ::Math.sqrt(loaded.size.to_f64).to_f32
          loaded.each do |snd|
            pcm = snd.samples
            pcm.size.times { |idx| mixed[idx] = (mixed[idx] + pcm[idx] * scale).clamp(-1_f32, 1_f32) }
          end
          Garnet::Audio::Sound.new(mixed, rate)
        end

        private def compute_peaks(sound : Garnet::Audio::Sound) : Array(Float32)
          pcm = sound.samples
          total_frames = sound.frames
          return Array(Float32).new(BINS, 0.04_f32) if total_frames <= 0
          out = Array(Float32).new(BINS, 0.04_f32)
          peak_max = 0.001_f32
          BINS.times do |bin|
            first = (bin.to_i64 * total_frames // BINS).to_i
            last = {((bin + 1).to_i64 * total_frames // BINS).to_i, first + 1}.max
            last = total_frames if last > total_frames
            stride = {(last - first) // 256, 1}.max
            best = 0_f32
            frame = first
            while frame < last
              left = pcm[frame * 2].abs.to_f32
              right = pcm[frame * 2 + 1].abs.to_f32
              val = left > right ? left : right
              best = val if val > best
              frame += stride
            end
            out[bin] = best
            peak_max = best if best > peak_max
          end
          norm = peak_max > 0.15_f32 ? (1_f32 / peak_max) : 1_f32
          BINS.times { |bin| out[bin] = (out[bin] * norm).clamp(0.04_f32, 1_f32) }
          out
        end

        private def start_playback : Nil
          sound = @sound || return
          resume_from(@playhead)
          @playing = true
          @revision &+= 1
        rescue ex : Garnet::Audio::Error
          @error_text = ex.message
          stop_playback
        end

        private def resume_from(seconds : Float32) : Nil
          sound = @sound || return
          close_audio_device
          mixer = Garnet::Audio::Mixer.new(sample_rate: sound.sample_rate)
          device = Garnet::Audio::Device.new(sample_rate: sound.sample_rate, capacity: 8192)
          loop_range = @looping ? {0, sound.frames} : nil
          voice = mixer.play(sound, loop_frames: loop_range)
          frame = (seconds * sound.sample_rate).round.to_i.clamp(0, {sound.frames - 1, 0}.max)
          mixer.seek(voice, frame) if frame > 0 && sound.frames > 1
          device.pump(mixer, target_frames: 4096)
          device.start
          @mixer = mixer
          @device = device
          @voice = voice
        end

        private def stop_playback : Nil
          @playing = false
          close_audio_device
          @revision &+= 1
        end

        private def close_audio_device : Nil
          if (mixer = @mixer) && (voice = @voice)
            mixer.stop(voice, notify: false) rescue nil
          end
          @voice = nil
          @device.try { |dev| dev.close unless dev.closed? }
          @device = nil
          @mixer = nil
        end
      end

      def priority : Int32
        10
      end

      def previews?(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : Bool
        return true if entry.kind.in?("sound", "audio", "music", "sfxbank", "voice")
        lower = entry.path.downcase
        AUDIO_EXTS.includes?(File.extname(lower)) ||
          lower.ends_with?(".sfxbank.json") ||
          lower.ends_with?(".music.json") ||
          lower.ends_with?(".musicstems.json") ||
          lower.ends_with?("_voice.json") ||
          lower.ends_with?(".voice.json")
      end

      def open(context : Context, entry : Content::AssetDatabase::Entry) : AssetPreview
        database = context.assets || raise ArgumentError.new("Previewing an audio asset needs an open project")
        clips, badge = resolve_clips(database, entry)
        session = Session.new(clips, badge)

        scope = PlaybackScope.new(-> { session.playing? })
        scope.on_frame { |delta| session.advance(delta) }
        scope.on_close { session.close }

        view = build_waveform_view(context, session, scope, entry.path)
        menus = [] of Entity
        controls = build_controls(context, session, menus)

        close_proc = -> do
          menus.each { |menu| menu.kill! unless menu.dead? }
          menus.clear
          scope.close
          nil
        end

        AssetPreview.new(view, controls: controls, close: close_proc)
      end

      private def resolve_clips(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry) : {Array(Clip), String?}
        full = File.join(database.root, entry.path)
        lower = full.downcase
        if lower.ends_with?(".music.json") || lower.ends_with?(".musicstems.json")
          return parse_music_clips(full)
        elsif lower.ends_with?(".sfxbank.json")
          return parse_sfxbank_clips(full)
        elsif lower.ends_with?("_voice.json") || lower.ends_with?(".voice.json")
          return parse_voice_pack_clips(full)
        end
        speaker, subtitle = lookup_sibling_transcript(full)
        is_loop = lower.includes?("loop") || lower.includes?("waves") || lower.includes?("ambient") || lower.includes?("music")
        {[Clip.new(File.basename(entry.path), full, subtitle: subtitle, speaker: speaker, default_loop: is_loop)], nil}
      end

      private def parse_music_clips(path : String) : {Array(Clip), String?}
        json = JSON.parse(File.read(path))
        dir = File.dirname(path)
        bpm = json["bpm"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f) }
        key = json["keyscale"]?.try(&.as_s?)
        badge_parts = [] of String
        badge_parts << "#{bpm.round.to_i} BPM" if bpm
        badge_parts << key if key
        clips = [] of Clip
        stem_paths = [] of String
        if stems = json["stems"]?.try(&.as_a?)
          stems.each do |stem|
            name = stem["name"]?.try(&.as_s?) || stem["id"]?.try(&.as_s?) || "stem"
            rel = stem["sound"]?.try(&.as_s?) || stem["wav"]?.try(&.as_s?) || stem["ogg"]?.try(&.as_s?)
            next unless rel
            stem_full = File.expand_path(rel, dir)
            next unless File.file?(stem_full)
            stem_paths << stem_full
            role = stem["instrument_type"]?.try(&.as_s?)
            label = role && role != name ? "#{name} (#{role})" : name
            clips << Clip.new(label, stem_full, default_loop: true)
          end
        end
        if stem_paths.size > 1
          clips.unshift(Clip.new("Full Mix (#{stem_paths.size} stems)", stem_paths.first, default_loop: true, mix_paths: stem_paths))
        end
        {clips, badge_parts.empty? ? "Music" : badge_parts.join(" · ")}
      rescue
        {[] of Clip, "Music"}
      end

      private def parse_sfxbank_clips(path : String) : {Array(Clip), String?}
        json = JSON.parse(File.read(path))
        dir = File.dirname(path)
        clips = [] of Clip
        if groups = json["groups"]?.try(&.as_h?)
          groups.each do |group_name, group_val|
            entries = group_val["entries"]?.try(&.as_a?) || next
            append_sfx_entries(clips, dir, group_name, entries)
          end
        elsif groups = json["groups"]?.try(&.as_a?)
          groups.each do |group_val|
            group_name = group_val["id"]?.try(&.as_s?) || group_val["name"]?.try(&.as_s?) || "sfx"
            entries = group_val["variations"]?.try(&.as_a?) || group_val["entries"]?.try(&.as_a?) || next
            append_sfx_entries(clips, dir, group_name, entries)
          end
        end
        {clips, "SFX Bank"}
      rescue
        {[] of Clip, "SFX Bank"}
      end

      private def append_sfx_entries(clips : Array(Clip), dir : String, group_name : String, entries : Array(JSON::Any)) : Nil
        entries.each_with_index do |item, idx|
          rel = item["sound"]?.try(&.as_s?) || item["wav"]?.try(&.as_s?) || item["ogg"]?.try(&.as_s?) || next
          full = File.expand_path(rel, dir)
          next unless File.file?(full)
          label = entries.size > 1 ? "#{group_name} ##{idx + 1}" : group_name
          is_loop = item["loop"]?.try(&.as_bool?) || group_name.includes?("loop") || group_name.includes?("waves")
          clips << Clip.new(label, full, default_loop: is_loop)
        end
      end

      private def parse_voice_pack_clips(path : String) : {Array(Clip), String?}
        json = JSON.parse(File.read(path))
        dir = File.dirname(path)
        clips = [] of Clip
        if lines = json["lines"]?.try(&.as_a?)
          lines.each do |line|
            id = line["id"]?.try(&.as_s?) || "line"
            text = line["text"]?.try(&.as_s?)
            voice = line["voice"]?.try(&.as_s?)
            rel = line["wav"]?.try(&.as_s?) || line["ogg"]?.try(&.as_s?) || line["flac"]?.try(&.as_s?)
            next unless rel
            full = File.expand_path(rel, dir)
            next unless File.file?(full)
            speaker = id.split('_').first?.try(&.capitalize) || voice
            clips << Clip.new(id, full, subtitle: text, speaker: speaker, default_loop: false)
          end
        end
        {clips, "Dialogue"}
      rescue
        {[] of Clip, "Dialogue"}
      end

      private def lookup_sibling_transcript(audio_path : String) : {String?, String?}
        stem = File.basename(audio_path, File.extname(audio_path))
        dir = File.dirname(audio_path)
        search_dirs = [dir, File.dirname(dir)].uniq
        search_dirs.each do |candidate_dir|
          next unless Dir.exists?(candidate_dir)
          Dir.children(candidate_dir).each do |name|
            next unless name.ends_with?("_voice.json") || name.ends_with?(".voice.json")
            found = find_transcript_in(File.join(candidate_dir, name), stem)
            return found if found
          end
        end
        {nil, nil}
      rescue
        {nil, nil}
      end

      private def find_transcript_in(meta_path : String, stem : String) : {String?, String?}?
        json = JSON.parse(File.read(meta_path))
        lines = json["lines"]?.try(&.as_a?) || return nil
        lines.each do |line|
          id = line["id"]?.try(&.as_s?)
          next unless id == stem
          text = line["text"]?.try(&.as_s?)
          speaker = stem.split('_').first?.try(&.capitalize)
          return {speaker, text}
        end
        nil
      rescue
        nil
      end

      private def build_waveform_view(context : Context, session : Session, scope : U::Scope, path : String) : Entity
        view = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(grow: 1_f32, padding: 10_f32, gap: 6_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32),
          clip: true, rounded_clip: false))
        view << U::Retained.new(scope)
        view << U::Semantics.new(:image, path, test_id: "asset-preview-audio")

        info = U::Widgets.label(context.font, 11_f32, THEME.color(:muted),
          U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false),
          revision: -> { session.revision }) { session.error_text || session.info_line }
        view << info

        wave = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(grow: 1_f32, min_width: 0_f32, min_height: 48_f32, basis: 0_f32),
          clip: true, rounded_clip: false))
        wave << U::Interactive.new
        wave << U::CursorHint.new(:hand)
        wave << U::ContentPaint.new { |canvas, width, height| paint_waveform(canvas, width, height, session) }
        attach_scrub(wave, session)
        view << wave

        quote_box = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(shrink: 0_f32, gap: 2_f32, min_width: 0_f32)))
        quote_box << U::Bind.compute(U::Shown, -> { session.revision }) { !session.current_subtitle.nil? }
        speaker_lbl = U::Widgets.label(context.font, 11_f32, THEME.color(:primary),
          U::Style.new(layout: L::Style.new(shrink: 0_f32, min_width: 0_f32), clip: true, rounded_clip: false),
          revision: -> { session.revision }) { session.current_speaker || "" }
        quote_lbl = U::Widgets.label(context.font, 11.5_f32, THEME.color(:foreground),
          U::Style.new(layout: L::Style.new(shrink: 0_f32, min_width: 0_f32), clip: true, rounded_clip: false),
          revision: -> { session.revision }) do
          sub = session.current_subtitle
          sub ? "\"#{sub}\"" : ""
        end
        quote_box << speaker_lbl
        quote_box << quote_lbl
        view << quote_box
        view
      end

      private def paint_waveform(canvas : G::Recorder, width : Float32, height : Float32, session : Session) : Nil
        return unless width > 8_f32 && height > 8_f32
        peaks = session.peaks
        return if peaks.empty?
        mid_y = height * 0.5_f32
        axis_col = Garnet::Color.new(0.16_f32, 0.19_f32, 0.24_f32, 1_f32)
        draw_quad(canvas, 0_f32, mid_y - 0.5_f32, width, 1_f32, axis_col)

        played_col = THEME.color(:primary)
        idle_col = Garnet::Color.new(0.32_f32, 0.37_f32, 0.44_f32, 1_f32)
        play_x = width * session.progress
        step = width / peaks.size
        bar_w = {step - 1.5_f32, 1.5_f32}.max
        max_half = height * 0.44_f32

        peaks.each_with_index do |amp, idx|
          bx = idx * step + (step - bar_w) * 0.5_f32
          half_h = {amp * max_half, 2_f32}.max
          col = bx + bar_w * 0.5_f32 <= play_x ? played_col : idle_col
          draw_quad(canvas, bx, mid_y - half_h, bar_w, half_h * 2_f32, col)
        end

        knob_x = play_x.clamp(0_f32, {width - 2_f32, 0_f32}.max)
        draw_quad(canvas, knob_x, 4_f32, 2_f32, height - 8_f32, THEME.color(:foreground))
      end

      private def build_controls(context : Context, session : Session, menus : Array(Entity)) : Entity
        wrapper = U::Widgets.panel(U::Style.new(layout: L::Style.new(gap: 6_f32, shrink: 0_f32)))
        wrapper << build_timeline_bar(session)
        wrapper << build_transport_row(context, session, menus)
        wrapper
      end

      private def build_timeline_bar(session : Session) : Entity
        bar = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(height: L::Length.points(16_f32), shrink: 0_f32),
          clip: true, rounded_clip: false))
        bar << U::Interactive.new
        bar << U::CursorHint.new(:hand)
        bar << U::Semantics.new(:slider, "Audio timeline", test_id: "audio-preview-timeline")
        bar << U::ContentPaint.new { |canvas, width, height| paint_timeline(canvas, width, height, session.progress) }
        attach_scrub(bar, session)
        bar
      end

      private def attach_scrub(entity : Entity, session : Session) : Nil
        state = entity[U::Interactive].state
        scrub_at = ->(event : U::Event) do
          if (pt = event.local_position) && event.target_width > 0_f32
            frac = (pt[0] / event.target_width).clamp(0_f32, 1_f32)
            event.defer { session.scrub(frac); nil }
          end
        end
        state.on(:pointer_down) { |event| scrub_at.call(event) }
        state.on(:pointer_move) { |event| scrub_at.call(event) if state.pressed? }
      end

      private def paint_timeline(canvas : G::Recorder, width : Float32, height : Float32, fraction : Float32) : Nil
        return unless width > 4_f32 && height > 4_f32
        rail_h = 6_f32
        rail_y = (height - rail_h) * 0.5_f32
        rail_bg = Garnet::Color.new(0.06_f32, 0.07_f32, 0.09_f32, 1_f32)
        draw_quad(canvas, 0_f32, rail_y, width, rail_h, rail_bg)
        fill_w = width * fraction.clamp(0_f32, 1_f32)
        draw_quad(canvas, 0_f32, rail_y, fill_w, rail_h, THEME.color(:primary)) if fill_w > 0.5_f32
        knob_x = (fill_w - 1.5_f32).clamp(0_f32, {width - 3_f32, 0_f32}.max)
        draw_quad(canvas, knob_x, (height - 12_f32) * 0.5_f32, 3_f32, 12_f32, THEME.color(:foreground))
      end

      private def build_transport_row(context : Context, session : Session, menus : Array(Entity)) : Entity
        row = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, align: :center, gap: 6_f32, shrink: 0_f32)))
        row << build_play_button(session)
        row << build_loop_button(context, session)
        if session.clips.size > 1
          row << build_clip_dropdown(context, session, menus)
        else
          row << U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: L::Length.points(0_f32))))
        end
        time_lbl = U::Widgets.label(context.font, 11_f32, THEME.color(:muted),
          U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false),
          revision: -> { session.revision }) { session.time_label }
        row << time_lbl
        row
      end

      private def build_play_button(session : Session) : Entity
        btn = U::Widgets.button(style: U::Style.new(
          layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(26_f32),
            align: :center, justify: :center, shrink: 0_f32),
          clip: true, rounded_clip: false))
        btn << U::CursorHint.new(:hand)
        btn << Button.new
        btn << U::Semantics.new(:button, "Play or pause audio", test_id: "audio-preview-play-toggle")
        icon = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(width: L::Length.points(9_f32), height: L::Length.points(10_f32), shrink: 0_f32)))
        icon << U::Bind.apply(-> { session.playing? }, -> { session.revision }) do |node, playing|
          node << U::Icon.new(playing ? PAUSE_ICON : PLAY_ICON, :foreground)
        end
        btn << icon
        btn[U::Interactive].state.on(:click) { |event| event.defer { session.toggle_play; nil } }
        btn
      end

      private def build_loop_button(context : Context, session : Session) : Entity
        btn = U::Widgets.button(
          U::Label.new("Loop", context.font, 11.5_f32, THEME.color(:foreground)),
          U::Style.new(layout: L::Style.new(height: L::Length.points(26_f32), padding: 5_f32, shrink: 0_f32),
            clip: true, rounded_clip: false))
        btn << U::CursorHint.new(:hand)
        btn << Button.new
        btn << U::Semantics.new(:button, "Toggle loop", test_id: "audio-preview-loop-toggle")
        btn << U::Bind.apply(-> { session.looping? }, -> { session.revision }) do |node, looping|
          looping ? (node << U::Current.new) : node.delete(U::Current)
        end
        btn[U::Interactive].state.on(:click) { |event| event.defer { session.toggle_loop; nil } }
        btn
      end

      private def build_clip_dropdown(context : Context, session : Session, menus : Array(Entity)) : Entity
        anchor = U::Widgets.button(style: U::Style.new(
          layout: L::Style.new(direction: :row, align: :center, height: L::Length.points(26_f32),
            padding: 5_f32, gap: 5_f32, grow: 1_f32, min_width: 0_f32, basis: 0_f32),
          clip: true, rounded_clip: false))
        anchor << U::CursorHint.new(:hand)
        anchor << Button.new
        anchor << U::Semantics.new(:combo_box, "Track", test_id: "audio-preview-clip")

        lbl = U::Widgets.label(context.font, 11.5_f32, THEME.color(:foreground),
          U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true, rounded_clip: false),
          revision: -> { session.revision }) { session.current_label }
        anchor << lbl

        chevron = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(width: L::Length.points(8_f32), height: L::Length.points(5_f32), shrink: 0_f32)))
        chevron << U::Icon.new(DISCLOSURE_DOWN, :muted)
        anchor << chevron

        actions = session.clips.map_with_index do |clip, idx|
          U::MenuAction.new(
            U::Label.new(clip.label, context.font, 12_f32, THEME.color(:foreground)),
            -> { session.select_clip(idx); nil })
        end
        menus << U::Widgets.dropdown_menu(context.workspace.view.entity, anchor, actions, width: 200_f32)
        anchor
      end

      private def draw_quad(canvas : G::Recorder, x : Float32, y : Float32, w : Float32, h : Float32, color : Garnet::Color) : Nil
        return unless w > 0_f32 && h > 0_f32
        canvas.save do
          canvas.translate(x, y)
          canvas.scale(w, h)
          canvas.draw_mesh(G::Drawing::QUAD,
            G::Material.new(G::TextureRegion.new(G::Drawing.white), tint: color))
        end
      end
    end

    # Lightweight importer for Lapidary / Garnet voice packs (`.voice.json`) so
    # they appear in the asset database alongside `.music.json` and `.sfxbank.json`.
    class VoicePackImporter < Content::Importer
      def kind : String
        "voice"
      end

      def version : Int32
        2
      end

      def extensions : Array(String)
        [".voice.json"]
      end

      def thumbnail(source : Content::Source, settings : JSON::Any) : Bytes?
        AudioThumbnail.thumbnail_for_voice(source, settings)
      end

      def scan(source : Content::Source, path : String, defaults : Hash(String, JSON::Any)) : Content::Importer::Scan
        json = JSON.parse(source.open(&.gets_to_end))
        dir = File.dirname(path)
        deps = [] of String
        if lines = json["lines"]?.try(&.as_a?)
          lines.each do |line|
            rel = line["wav"]?.try(&.as_s?) || line["ogg"]?.try(&.as_s?) || line["flac"]?.try(&.as_s?)
            next unless rel
            deps << Path.posix(dir, rel).normalize.to_s
          end
        end
        Content::Importer::Scan.new(dependencies: deps.uniq)
      rescue
        Content::Importer::Scan.new
      end
    end

    Garnet::Content::Importer.register(VoicePackImporter.new)
  end
{% end %}
