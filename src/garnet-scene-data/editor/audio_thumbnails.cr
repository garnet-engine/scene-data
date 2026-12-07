require "garnet-graphics"
require "garnet-vector"
require "garnet-code-editor/file_icons"

module Garnet::Editor
  # Generates symmetric waveform thumbnails for audio assets (clips, music
  # packs, SFX banks, and voice packs) and paints a crisp corner badge icon
  # distinguishing music, dialogue, and sound effects.
  module AudioThumbnail
    alias G = Garnet::Graphics
    alias Icons = Garnet::CodeEditor::FileIcons

    enum Category
      Music
      Dialogue
      Sfx
    end

    SIZE = 128
    BINS =  28

    AUDIO_KINDS = {"sound", "audio", "music", "sfxbank", "voice"}
    AUDIO_EXTS  = {".wav", ".flac", ".mp3", ".ogg", ".opus", ".aiff", ".aif", ".caf", ".aac", ".m4a"}

    MUSIC_TOKENS    = {"music", "bgm", "ost", "song", "songs", "score", "musicstems", "stems", "soundtrack"}
    DIALOGUE_TOKENS = {"dialogue", "dialog", "voice", "voices", "vo", "speech", "narration", "cast", "lines"}
    SFX_TOKENS      = {"sfx", "fx", "foley", "ambience", "ambient", "effects", "effect"}

    private BG_COLOR   = Garnet::Color.srgb(0.105_f32, 0.122_f32, 0.153_f32, 1.0_f32)
    private AXIS_COLOR = Garnet::Color.srgb(0.195_f32, 0.225_f32, 0.278_f32, 1.0_f32)
    private PILL_BG    = Garnet::Color.srgb(0.085_f32, 0.102_f32, 0.130_f32, 0.92_f32)

    # Reports whether an asset with *kind* and *path* is an audio asset that
    # carries a waveform thumbnail and audio-type badge.
    def self.audio_asset?(kind : String, path : String = "") : Bool
      return true if AUDIO_KINDS.includes?(kind)
      lower = path.downcase
      AUDIO_EXTS.includes?(File.extname(lower)) ||
        lower.ends_with?(".sfxbank.json") ||
        lower.ends_with?(".music.json") ||
        lower.ends_with?(".musicstems.json") ||
        lower.ends_with?("_voice.json") ||
        lower.ends_with?(".voice.json")
    end

    # Classifies an audio asset as music, dialogue, or sound effects from its
    # importer *kind*, optional import *settings*, and *path* (plus sibling
    # `.voice.json` files when *path* points to an existing file on disk).
    def self.category(kind : String, path : String = "", settings : JSON::Any? = nil) : Category
      if explicit = category_from_kind(kind, path)
        return explicit
      end
      if from_settings = category_from_settings(settings)
        return from_settings
      end
      if from_path = category_from_path(path)
        return from_path
      end
      return Category::Dialogue if !path.empty? && referenced_in_voice_pack?(path)
      Category::Sfx
    end

    # The small vector icon and accent color for *category*.
    def self.badge_icon(cat : Category) : Icons::IconSpec
      case cat
      in .music?    then Icons::IconSpec.new(Icons::MUSIC, Icons::COLOR_MUSIC)
      in .dialogue? then Icons::IconSpec.new(Icons::VOICE, Icons::COLOR_VOICE)
      in .sfx?      then Icons::IconSpec.new(Icons::SOUND, Icons::COLOR_SFX)
      end
    end

    # Paints a compact rounded-pill corner badge in the bottom-right of a
    # thumbnail well when *kind*/*path* is an audio asset and the well is
    # large enough to keep the glyph crisp.
    def self.paint_badge(canvas : G::Recorder, width : Float32, height : Float32,
                         kind : String, path : String) : Nil
      return unless width >= 36_f32 && height >= 36_f32
      return unless audio_asset?(kind, path)
      spec = badge_icon(category(kind, path))
      pill = (width * 0.27_f32).clamp(18_f32, 26_f32)
      margin = 4_f32
      px = width - pill - margin
      py = height - pill - margin
      radius = (pill * 0.24_f32).clamp(3.5_f32, 6_f32)
      pill_path = rounded_rect_path(px, py, pill, pill, radius)

      canvas.fill(pill_path, PILL_BG)
      border_col = Garnet::Color.new(spec.color.red, spec.color.green, spec.color.blue, 0.48_f32)
      canvas.stroke(pill_path, border_col, Garnet::Vector::Stroke.new(width: 1.0))

      icon_box = pill * 0.58_f32
      draw_centered_path(canvas, spec.path, spec.color, px + (pill - icon_box) * 0.5_f32,
        py + (pill - icon_box) * 0.5_f32, icon_box, icon_box)
    end

    # Renders normalized peak amplitudes in `0..1` to a `size × size` `GTHB`
    # waveform thumbnail colored for *cat*.
    def self.render_peaks(peaks : Array(Float32), cat : Category, *, size : Int32 = SIZE) : Bytes
      pixels = Bytes.new(size * size * 4)
      fill_background(pixels, size, BG_COLOR)
      draw_center_axis(pixels, size, AXIS_COLOR)
      draw_bars(pixels, size, peaks, badge_icon(cat).color) unless peaks.empty?
      G::Thumbnail.encode(G::Image.new(size, size, pixels), size)
    end

    private def self.category_from_kind(kind : String, path : String) : Category?
      lower = path.downcase
      return Category::Music if kind == "music" || lower.ends_with?(".music.json") || lower.ends_with?(".musicstems.json")
      return Category::Dialogue if kind == "voice" || lower.ends_with?(".voice.json") || lower.ends_with?("_voice.json")
      return Category::Sfx if kind == "sfxbank" || lower.ends_with?(".sfxbank.json")
      nil
    end

    private def self.category_from_settings(settings : JSON::Any?) : Category?
      map = settings.try(&.as_h?) || return nil
      {"category", "role", "bus"}.each do |key|
        raw = map[key]?.try(&.as_s?) || next
        if cat = match_token(raw.downcase)
          return cat
        end
      end
      nil
    end

    private def self.category_from_path(path : String) : Category?
      return nil if path.empty?
      tokens = path.downcase.split(/[\/\\._\-\s]+/)
      tokens.each do |token|
        if cat = match_token(token)
          return cat
        end
      end
      nil
    end

    private def self.match_token(token : String) : Category?
      return Category::Music if MUSIC_TOKENS.includes?(token)
      return Category::Dialogue if DIALOGUE_TOKENS.includes?(token)
      return Category::Sfx if SFX_TOKENS.includes?(token)
      nil
    end

    private def self.referenced_in_voice_pack?(audio_path : String) : Bool
      return false unless File.file?(audio_path)
      stem = File.basename(audio_path, File.extname(audio_path))
      dir = File.dirname(audio_path)
      [dir, File.dirname(dir)].uniq.any? { |folder| voice_pack_has_stem?(folder, stem) }
    rescue
      false
    end

    private def self.voice_pack_has_stem?(folder : String, stem : String) : Bool
      return false unless Dir.exists?(folder)
      Dir.children(folder).any? do |name|
        next false unless name.ends_with?(".voice.json") || name.ends_with?("_voice.json")
        pack_contains_stem?(File.join(folder, name), stem)
      end
    end

    private def self.pack_contains_stem?(meta_path : String, stem : String) : Bool
      json = JSON.parse(File.read(meta_path))
      lines = json["lines"]?.try(&.as_a?) || return false
      lines.any? { |line| line["id"]?.try(&.as_s?) == stem }
    rescue
      false
    end

    private def self.rounded_rect_path(x : Float32, y : Float32, w : Float32, h : Float32, r : Float32) : Garnet::Vector::Path
      Garnet::Vector::Path.build(&.round_rect(x, y, w, h, r))
    end

    private def self.draw_centered_path(canvas : G::Recorder, path : Garnet::Vector::Path, color : Garnet::Color,
                                        x : Float32, y : Float32, width : Float32, height : Float32) : Nil
      bounds = path.bounds || return
      bx, by, br, bb = bounds.map(&.to_f32)
      bw, bh = br - bx, bb - by
      return unless bw > 0_f32 && bh > 0_f32
      scale = {width / bw, height / bh}.min
      canvas.save do
        canvas.translate(x + (width - bw * scale) * 0.5_f32, y + (height - bh * scale) * 0.5_f32)
        canvas.scale(scale, scale)
        canvas.translate(-bx, -by)
        canvas.fill(path, color)
      end
    end

    private def self.fill_background(pixels : Bytes, size : Int32, color : Garnet::Color) : Nil
      r = to_srgb_u8(color.red)
      g = to_srgb_u8(color.green)
      b = to_srgb_u8(color.blue)
      a = (color.alpha.clamp(0_f32, 1_f32) * 255).round.to_u8
      (size * size).times do |idx|
        off = idx * 4
        pixels[off] = r
        pixels[off + 1] = g
        pixels[off + 2] = b
        pixels[off + 3] = a
      end
    end

    private def self.draw_center_axis(pixels : Bytes, size : Int32, color : Garnet::Color) : Nil
      pad = (size * 0.08_f32).round.to_i
      mid = size // 2
      r = to_srgb_u8(color.red)
      g = to_srgb_u8(color.green)
      b = to_srgb_u8(color.blue)
      (pad...(size - pad)).each do |x|
        off = (mid * size + x) * 4
        pixels[off] = r
        pixels[off + 1] = g
        pixels[off + 2] = b
        pixels[off + 3] = 255_u8
      end
    end

    private def self.draw_bars(pixels : Bytes, size : Int32, peaks : Array(Float32), color : Garnet::Color) : Nil
      pad_x = (size * 0.08_f32).round.to_i
      usable_w = {size - pad_x * 2, 1}.max
      step = usable_w.to_f32 / peaks.size
      bar_w = {(step * 0.62_f32).round.to_i, 1}.max
      mid_y = size * 0.5_f32
      max_half = size * 0.38_f32

      peaks.each_with_index do |amp, idx|
        x0 = pad_x + (idx * step + (step - bar_w) * 0.5_f32).round.to_i
        x1 = {x0 + bar_w - 1, size - pad_x - 1}.min
        half_h = {amp.clamp(0.05_f32, 1.0_f32) * max_half, 2.0_f32}.max
        y0 = (mid_y - half_h).floor.to_i.clamp(2, size - 3)
        y1 = (mid_y + half_h).ceil.to_i.clamp(2, size - 3)
        paint_bar(pixels, size, x0, x1, y0, y1, mid_y, half_h, color)
      end
    end

    private def self.paint_bar(pixels : Bytes, size : Int32, x0 : Int32, x1 : Int32,
                               y0 : Int32, y1 : Int32, mid_y : Float32, half_h : Float32,
                               color : Garnet::Color) : Nil
      (y0..y1).each do |y|
        dist = ((y + 0.5_f32 - mid_y).abs / {half_h, 1.0_f32}.max).clamp(0_f32, 1_f32)
        shade = 1.08_f32 - dist * 0.28_f32
        r = to_srgb_u8(color.red * shade)
        g = to_srgb_u8(color.green * shade)
        b = to_srgb_u8(color.blue * shade)
        (x0..x1).each do |x|
          next if x < 0 || x >= size
          off = (y * size + x) * 4
          pixels[off] = r
          pixels[off + 1] = g
          pixels[off + 2] = b
          pixels[off + 3] = 255_u8
        end
      end
    end

    private def self.to_srgb_u8(channel : Float32) : UInt8
      (Garnet::Color.linear_to_srgb(channel.clamp(0_f32, 1_f32)) * 255).round.clamp(0, 255).to_u8
    end

    {% if Garnet.has_constant?(:Audio) %}
      # Computes *bins* normalized peak amplitudes in `0.05..1.0` from *sound*.
      def self.peaks_for_sound(sound : Garnet::Audio::Sound, bins : Int32 = BINS) : Array(Float32)
        pcm = sound.samples
        total_frames = sound.frames
        return Array(Float32).new(bins, 0.06_f32) if total_frames <= 0
        out = Array(Float32).new(bins, 0.06_f32)
        peak_max = 0.001_f32
        bins.times do |bin|
          first = (bin.to_i64 * total_frames // bins).to_i
          last = {((bin + 1).to_i64 * total_frames // bins).to_i, first + 1}.max
          last = total_frames if last > total_frames
          best = scan_bin_peak(pcm, first, last)
          out[bin] = best
          peak_max = best if best > peak_max
        end
        norm = peak_max > 0.12_f32 ? (1.0_f32 / peak_max) : 1.0_f32
        bins.times { |bin| out[bin] = (out[bin] * norm).clamp(0.06_f32, 1.0_f32) }
        out
      end

      private def self.scan_bin_peak(pcm : Slice(Float32), first : Int32, last : Int32) : Float32
        stride = {(last - first) // 192, 1}.max
        best = 0_f32
        frame = first
        while frame < last
          left = pcm[frame * 2].abs.to_f32
          right = pcm[frame * 2 + 1].abs.to_f32
          val = left > right ? left : right
          best = val if val > best
          frame += stride
        end
        best
      end

      # Generates a waveform thumbnail for an individual audio clip.
      def self.thumbnail_for_sound(source : Content::Source, settings : JSON::Any) : Bytes?
        path = source.as?(Content::FileSource).try(&.path) || ""
        sound = Garnet::Audio::Sound.load(source)
        render_peaks(peaks_for_sound(sound), category("sound", path, settings))
      rescue
        nil
      end

      # Generates a mixed-stem waveform thumbnail for an adaptive `.music.json` pack.
      def self.thumbnail_for_music(source : Content::Source, _settings : JSON::Any) : Bytes?
        file = source.as?(Content::FileSource) || return nil
        dir = File.dirname(file.path)
        json = JSON.parse(source.open(&.gets_to_end))
        paths = collect_music_stems(json, dir)
        return nil if paths.empty?
        peaks = mix_peaks(paths)
        return nil if peaks.empty?
        render_peaks(peaks, Category::Music)
      rescue
        nil
      end

      # Generates a waveform thumbnail from the first playable clip in an `.sfxbank.json`.
      def self.thumbnail_for_sfxbank(source : Content::Source, _settings : JSON::Any) : Bytes?
        file = source.as?(Content::FileSource) || return nil
        dir = File.dirname(file.path)
        json = JSON.parse(source.open(&.gets_to_end))
        clip_path = first_sfxbank_clip(json, dir) || return nil
        sound = Garnet::Audio::Sound.load(Content::FileSource.new(clip_path))
        render_peaks(peaks_for_sound(sound), Category::Sfx)
      rescue
        nil
      end

      # Generates a waveform thumbnail from the first playable line (or cached
      # lipsync RMS envelope) in a `.voice.json` pack.
      def self.thumbnail_for_voice(source : Content::Source, _settings : JSON::Any) : Bytes?
        file = source.as?(Content::FileSource)
        dir = file ? File.dirname(file.path) : nil
        json = JSON.parse(source.open(&.gets_to_end))
        lines = json["lines"]?.try(&.as_a?) || return nil
        if dir && (clip_path = first_voice_clip(lines, dir))
          sound = Garnet::Audio::Sound.load(Content::FileSource.new(clip_path))
          return render_peaks(peaks_for_sound(sound), Category::Dialogue)
        end
        if rms = first_voice_rms(lines)
          return render_peaks(resample_envelope(rms, BINS), Category::Dialogue)
        end
        nil
      rescue
        nil
      end

      private def self.collect_music_stems(json : JSON::Any, dir : String) : Array(String)
        stems = json["stems"]?.try(&.as_a?) || return [] of String
        paths = [] of String
        stems.each do |stem|
          rel = stem["sound"]?.try(&.as_s?) || stem["wav"]?.try(&.as_s?) || stem["ogg"]?.try(&.as_s?) || next
          full = File.expand_path(rel, dir)
          paths << full if File.file?(full)
          break if paths.size >= 4
        end
        paths
      end

      private def self.mix_peaks(paths : Array(String)) : Array(Float32)
        accum = Array(Float32).new(BINS, 0_f32)
        loaded = 0
        paths.each do |path|
          sound = Garnet::Audio::Sound.load(Content::FileSource.new(path))
          stem_peaks = peaks_for_sound(sound, BINS)
          BINS.times { |idx| accum[idx] += stem_peaks[idx] }
          loaded += 1
        rescue
        end
        return [] of Float32 if loaded == 0
        peak_max = accum.max
        scale = peak_max > 0.001_f32 ? (1.0_f32 / peak_max) : 1.0_f32
        accum.map { |val| (val * scale).clamp(0.06_f32, 1.0_f32) }
      end

      private def self.first_sfxbank_clip(json : JSON::Any, dir : String) : String?
        if groups = json["groups"]?.try(&.as_h?)
          groups.each_value do |group|
            entries = group["entries"]?.try(&.as_a?) || next
            if found = first_entry_audio(entries, dir)
              return found
            end
          end
        elsif groups = json["groups"]?.try(&.as_a?)
          groups.each do |group|
            entries = group["variations"]?.try(&.as_a?) || group["entries"]?.try(&.as_a?) || next
            if found = first_entry_audio(entries, dir)
              return found
            end
          end
        end
        nil
      end

      private def self.first_entry_audio(entries : Array(JSON::Any), dir : String) : String?
        entries.each do |item|
          rel = item["sound"]?.try(&.as_s?) || item["wav"]?.try(&.as_s?) || item["ogg"]?.try(&.as_s?) || next
          full = File.expand_path(rel, dir)
          return full if File.file?(full)
        end
        nil
      end

      private def self.first_voice_clip(lines : Array(JSON::Any), dir : String) : String?
        lines.each do |line|
          rel = line["wav"]?.try(&.as_s?) || line["ogg"]?.try(&.as_s?) || line["flac"]?.try(&.as_s?) || next
          full = File.expand_path(rel, dir)
          return full if File.file?(full)
        end
        nil
      end

      private def self.first_voice_rms(lines : Array(JSON::Any)) : Array(Float32)?
        lines.each do |line|
          raw = line["lipsync_rms_30fps"]?.try(&.as_a?) || next
          values = raw.compact_map { |item| item.as_f?.try(&.to_f32) || item.as_i64?.try(&.to_f32) }
          return values unless values.empty?
        end
        nil
      end

      private def self.resample_envelope(values : Array(Float32), bins : Int32) : Array(Float32)
        out = Array(Float32).new(bins, 0.06_f32)
        bins.times do |bin|
          first = bin * values.size // bins
          last = {(bin + 1) * values.size // bins, first + 1}.max
          last = values.size if last > values.size
          best = 0.06_f32
          (first...last).each do |idx|
            val = values[idx].abs.to_f32
            best = val if val > best
          end
          out[bin] = best.clamp(0.06_f32, 1.0_f32)
        end
        out
      end
    {% end %}
  end
end

{% if Garnet.has_constant?(:Audio) %}
  Garnet::Content::Importer.register(
    Garnet::Content::LoaderImporter(Garnet::Audio::Sound).new(
      "sound",
      [".wav", ".aiff", ".aif", ".caf", ".flac", ".mp3", ".ogg", ".opus", ".aac", ".m4a"],
      version: 2,
      thumbnail: ->(source : Garnet::Content::Source, settings : JSON::Any) {
        Garnet::Editor::AudioThumbnail.thumbnail_for_sound(source, settings)
      },
    ) { |source, _settings| Garnet::Audio::Sound.load(source) }
  )

  Garnet::Content::Importer.register(
    Garnet::Content::LoaderImporter(Garnet::Audio::SfxBank).new(
      "sfxbank",
      [".sfxbank.json"],
      version: 2,
      thumbnail: ->(source : Garnet::Content::Source, settings : JSON::Any) {
        Garnet::Editor::AudioThumbnail.thumbnail_for_sfxbank(source, settings)
      },
    ) { |source, _settings| Garnet::Audio::SfxBank.load(source) }
  )

  Garnet::Content::Importer.register(
    Garnet::Content::LoaderImporter(Garnet::Audio::AdaptiveMusic).new(
      "music",
      [".music.json"],
      version: 2,
      thumbnail: ->(source : Garnet::Content::Source, settings : JSON::Any) {
        Garnet::Editor::AudioThumbnail.thumbnail_for_music(source, settings)
      },
    ) { |source, _settings| Garnet::Audio::AdaptiveMusic.load(source) }
  )
{% end %}
