require "json"
require "file_utils"
require "compress/zlib"
require "digest/crc32"
require "garnet-graphics"
require "garnet-runtime/profile"
require "./file_commit"

module Garnet::Editor::Profiler
  # Ultra-fast uncompressed raw RGBA8 thumbnail format (`.grtf`) used to capture
  # per-frame Preview screenshots during profiling without PNG compression stall.
  #
  # Binary layout (12-byte header + tightly packed top-down RGBA8 pixels):
  #   - `0..3`  : ASCII magic `"GRTF"`
  #   - `4..5`  : `width` (`UInt16`, little-endian)
  #   - `6..7`  : `height` (`UInt16`, little-endian)
  #   - `8`     : `flags` (`0x01` = Linear color space, `0x02` = Premultiplied alpha)
  #   - `9..11` : reserved (`0`)
  #   - `12..`  : `width * height * 4` raw RGBA8 bytes
  module RawFrameSnapshot
    EXT                = ".grtf"
    MAGIC              = "GRTF"
    HEADER_SIZE        =      12
    FLAG_LINEAR        = 0x01_u8
    FLAG_PREMULTIPLIED = 0x02_u8

    def self.raw_file?(path : String) : Bool
      path.downcase.ends_with?(EXT)
    end

    def self.write(path : String, image : Garnet::Graphics::Image) : Nil
      Dir.mkdir_p(File.dirname(path))
      File.open(path, "wb") { |io| write(io, image) }
    end

    def self.write(io : IO, image : Garnet::Graphics::Image) : Nil
      w = image.width.clamp(1, UInt16::MAX.to_i).to_u16
      h = image.height.clamp(1, UInt16::MAX.to_i).to_u16
      flags = 0_u8
      flags |= FLAG_LINEAR if image.color_space.linear?
      flags |= FLAG_PREMULTIPLIED if image.alpha_mode.premultiplied?

      header = StaticArray(UInt8, HEADER_SIZE).new(0_u8)
      header[0] = 'G'.ord.to_u8
      header[1] = 'R'.ord.to_u8
      header[2] = 'T'.ord.to_u8
      header[3] = 'F'.ord.to_u8
      IO::ByteFormat::LittleEndian.encode(w, header.to_slice[4, 2])
      IO::ByteFormat::LittleEndian.encode(h, header.to_slice[6, 2])
      header[8] = flags

      bytes = image.bytes
      tight_row = w.to_i * 4
      io.write(header.to_slice)
      if image.row_stride == tight_row
        io.write(bytes[0, tight_row * h.to_i])
      else
        h.to_i.times do |y|
          io.write(bytes[y * image.row_stride, tight_row])
        end
      end
    end

    def self.read_image(path : String, *, dimensions : Tuple(Int32, Int32)? = nil) : Garnet::Graphics::Image?
      return unless File.file?(path)
      File.open(path, "rb") do |io|
        header = StaticArray(UInt8, HEADER_SIZE).new(0_u8)
        return unless io.read(header.to_slice) == HEADER_SIZE
        return unless header.to_slice[0, 4] == MAGIC.to_slice
        w = IO::ByteFormat::LittleEndian.decode(UInt16, header.to_slice[4, 2]).to_i32
        h = IO::ByteFormat::LittleEndian.decode(UInt16, header.to_slice[6, 2]).to_i32
        return if w <= 0 || h <= 0
        return if dimensions && dimensions != {w, h}
        flags = header[8]
        color_space = (flags & FLAG_LINEAR) != 0 ? Garnet::Graphics::ColorSpace::Linear : Garnet::Graphics::ColorSpace::SRGB
        alpha_mode = (flags & FLAG_PREMULTIPLIED) != 0 ? Garnet::Graphics::AlphaMode::Premultiplied : Garnet::Graphics::AlphaMode::Straight
        expected = w.to_i64 * h * 4
        return if expected > Int32::MAX
        pixels = Bytes.new(expected.to_i32)
        io.read_fully(pixels)
        Garnet::Graphics::Image.new(w, h, pixels, color_space: color_space, alpha_mode: alpha_mode)
      end
    rescue IO::Error | ArgumentError
      nil
    end

    def self.to_texture(path : String) : Garnet::Graphics::Texture?
      read_image(path).try { |image| Garnet::Graphics::Texture.new(image) }
    rescue ArgumentError | IO::Error
      nil
    end

    # On-demand PNG encoder used only when exporting a `.grtf` frame into a
    # Perfetto / Chrome DevTools JSON trace.
    def self.to_png_bytes(path : String) : Bytes?
      image = read_image(path) || return
      encode_png(image)
    end

    def self.encode_png(image : Garnet::Graphics::Image) : Bytes
      srgb = Array(UInt8).new(256) do |b|
        v = b / 255.0
        ((v <= 0.0031308 ? v * 12.92 : 1.055 * (v ** (1.0 / 2.4)) - 0.055) * 255.0).round.clamp(0, 255).to_u8
      end
      bytes = image.bytes
      linear = image.color_space.linear?
      rgb = Bytes.new(image.width * image.height * 3)
      dst = 0
      image.height.times do |y|
        row = y * image.row_stride
        image.width.times do |x|
          i = row + x * 4
          3.times do |child|
            rgb[dst] = linear ? srgb[bytes[i + child]] : bytes[i + child]
            dst += 1
          end
        end
      end
      io = IO::Memory.new
      io.write(Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
      ihdr = IO::Memory.new
      ihdr.write_bytes(image.width.to_u32, IO::ByteFormat::BigEndian)
      ihdr.write_bytes(image.height.to_u32, IO::ByteFormat::BigEndian)
      ihdr.write(Bytes[8, 2, 0, 0, 0])
      write_png_chunk(io, "IHDR", ihdr.to_slice)
      idat = IO::Memory.new(rgb.size // 2)
      Compress::Zlib::Writer.open(idat) do |zlib|
        row_bytes = image.width * 3
        image.height.times do |y|
          zlib.write_byte(0_u8)
          zlib.write(rgb[y * row_bytes, row_bytes])
        end
      end
      write_png_chunk(io, "IDAT", idat.to_slice)
      write_png_chunk(io, "IEND", Bytes.empty)
      io.to_slice.dup
    end

    private def self.write_png_chunk(io : IO, kind : String, data : Bytes) : Nil
      io.write_bytes(data.size.to_u32, IO::ByteFormat::BigEndian)
      kind_bytes = kind.to_slice
      io.write(kind_bytes)
      io.write(data)
      crc = Digest::CRC32.checksum(kind_bytes)
      crc = Digest::CRC32.update(data, crc)
      io.write_bytes(crc, IO::ByteFormat::BigEndian)
    end
  end

  # Persisted sidecar metadata for a single `.gprof` snapshot stored in
  # `.garnet/profiles/index.json`. Summary metrics are cached by `mtime_ms`
  # and `file_size` so listing dozens of snapshots stays instantaneous.
  struct ProfileSnapshotMeta
    include JSON::Serializable

    property label : String? = nil
    property? pinned : Bool = false
    property source : String? = nil
    property mtime_ms : Int64 = 0_i64
    property file_size : Int64 = 0_i64
    property frames : Int32 = 0
    property p50_ms : Float64 = 0.0
    property p95_ms : Float64 = 0.0
    property gpu_p50_ms : Float64? = nil
    property backend : String? = nil

    def initialize(
      @label : String? = nil,
      @pinned : Bool = false,
      @source : String? = nil,
      @mtime_ms : Int64 = 0_i64,
      @file_size : Int64 = 0_i64,
      @frames : Int32 = 0,
      @p50_ms : Float64 = 0.0,
      @p95_ms : Float64 = 0.0,
      @gpu_p50_ms : Float64? = nil,
      @backend : String? = nil,
    )
    end
  end

  # Resolved view model for one snapshot in the Profiler `Snapshots` sidebar.
  record ProfileSnapshotEntry,
    path : String,
    filename : String,
    display_name : String,
    pinned : Bool,
    source : String,
    mtime_ms : Int64,
    file_size : Int64,
    frames : Int32,
    p50_ms : Float64,
    p95_ms : Float64,
    gpu_p50_ms : Float64?,
    backend : String?

  # Manages the project's historical `.gprof` snapshot collection under
  # `.garnet/profiles/` along with its lightweight `index.json` metadata cache
  # (custom labels, pins, source tags, and cached frame timing summaries).
  class SnapshotLibrary
    INDEX_FILENAME = "index.json"

    @cache = {} of String => ProfileSnapshotMeta
    @loaded_root : String? = nil

    def self.profiles_dir(root : String) : String
      File.join(root, ".garnet", "profiles")
    end

    def self.index_path(root : String) : String
      File.join(profiles_dir(root), INDEX_FILENAME)
    end

    # Sidecar directory storing optional per-frame PNG thumbnails captured
    # alongside a `.gprof` session (`foo.gprof` -> `foo.frames/`).
    def self.frames_dir(gprof_path : String) : String
      if gprof_path =~ /\.gprof\z/i
        gprof_path.sub(/\.gprof\z/i, ".frames")
      else
        "#{gprof_path}.frames"
      end
    end

    # Returns a map of `frame_index => snapshot_path` for any captured frame
    # screenshots (`.grtf` raw thumbnails or `.png`) stored alongside *gprof_path*.
    def self.frame_snapshot_files(gprof_path : String?) : Hash(UInt32, String)
      return {} of UInt32 => String unless gprof_path
      frame_snapshot_files_in_dir(frames_dir(gprof_path))
    end

    # Scans *dir* directly for `frame_<n>.grtf` and `frame_<n>.png` snapshots.
    def self.frame_snapshot_files_in_dir(dir : String?) : Hash(UInt32, String)
      result = {} of UInt32 => String
      return result unless dir && File.directory?(dir)
      begin
        Dir.each_child(dir) do |entry|
          lower = entry.downcase
          is_raw = lower.ends_with?(RawFrameSnapshot::EXT)
          next unless is_raw || lower.ends_with?(".png")
          stem = File.basename(entry, File.extname(entry))
          digits = stem.lchop("frame_").lchop("frame-")
          if idx = digits.to_u32?
            # Prefer fast raw `.grtf` if both exist for the same frame.
            if is_raw || !result.has_key?(idx)
              result[idx] = File.join(dir, entry)
            end
          end
        end
      rescue IO::Error
      end
      result
    end

    # Deletes any frame snapshot files in *dir* whose frame index is not in *keep_frames*.
    def self.prune_frames_dir(dir : String, keep_frames : Set(UInt32)) : Nil
      return unless File.directory?(dir)
      Dir.each_child(dir) do |entry|
        lower = entry.downcase
        next unless lower.ends_with?(RawFrameSnapshot::EXT) || lower.ends_with?(".png")
        stem = File.basename(entry, File.extname(entry))
        digits = stem.lchop("frame_").lchop("frame-")
        if idx = digits.to_u32?
          unless keep_frames.includes?(idx)
            File.delete?(File.join(dir, entry))
          end
        end
      end
    rescue IO::Error
      nil
    end

    def self.delete_frames_dir(gprof_path : String) : Nil
      dir = frames_dir(gprof_path)
      FileUtils.rm_rf(dir) if File.directory?(dir)
    rescue IO::Error
      nil
    end

    # Returns all discovered snapshots sorted with pinned entries first,
    # then newest modification time first.
    def entries(root : String, files : Array(String)) : Array(ProfileSnapshotEntry)
      ensure_loaded(root)
      dirty = false
      seen_keys = Set(String).new

      items = files.compact_map do |raw_path|
        full = File.expand_path(raw_path, root)
        info = File.info?(full)
        next unless info && info.file?
        key = key_for(root, full)
        seen_keys << key
        mtime_ms = info.modification_time.to_unix_ms
        size = info.size.to_i64

        meta = @cache[key]?
        if meta.nil? || meta.mtime_ms != mtime_ms || meta.file_size != size
          meta = summarize_file(full, mtime_ms, size, existing: meta)
          @cache[key] = meta
          dirty = true
        end

        ProfileSnapshotEntry.new(
          path: full,
          filename: File.basename(full),
          display_name: display_name_for(full, meta.label),
          pinned: meta.pinned?,
          source: format_source(meta.source || infer_source(full)),
          mtime_ms: mtime_ms,
          file_size: size,
          frames: meta.frames,
          p50_ms: meta.p50_ms,
          p95_ms: meta.p95_ms,
          gpu_p50_ms: meta.gpu_p50_ms,
          backend: meta.backend,
        )
      end

      # Prune deleted snapshots from the index.
      @cache.keys.each do |key|
        unless seen_keys.includes?(key)
          @cache.delete(key)
          dirty = true
        end
      end

      save_index(root) if dirty

      items.sort_by! { |e| {e.pinned ? 0 : 1, -e.mtime_ms, e.filename} }
      items
    end

    def display_name(root : String, path : String?) : String
      return "Live Preview" unless path
      ensure_loaded(root)
      full = File.expand_path(path, root)
      meta = @cache[key_for(root, full)]?
      display_name_for(full, meta.try(&.label))
    end

    def set_label(root : String, path : String, label : String?) : Nil
      ensure_loaded(root)
      full = File.expand_path(path, root)
      key = key_for(root, full)
      cleaned = label.try(&.strip).presence
      meta = @cache[key]? || ProfileSnapshotMeta.new
      meta.label = cleaned
      @cache[key] = meta
      save_index(root)
    end

    def set_pinned(root : String, path : String, pinned : Bool) : Nil
      ensure_loaded(root)
      full = File.expand_path(path, root)
      key = key_for(root, full)
      meta = @cache[key]? || ProfileSnapshotMeta.new
      meta.pinned = pinned
      @cache[key] = meta
      save_index(root)
    end

    def set_source(root : String, path : String, source : String) : Nil
      ensure_loaded(root)
      full = File.expand_path(path, root)
      key = key_for(root, full)
      meta = @cache[key]? || ProfileSnapshotMeta.new
      meta.source = source
      @cache[key] = meta
      save_index(root)
    end

    def remove(root : String, path : String) : Nil
      ensure_loaded(root)
      full = File.expand_path(path, root)
      key = key_for(root, full)
      if @cache.delete(key)
        save_index(root)
      end
    end

    # Validates *source_path* as a readable `.gprof` session, copies it into
    # `.garnet/profiles/`, records `"imported"` metadata, and returns the
    # destination path.
    def import_file(root : String, source_path : String, label : String? = nil) : String
      src = File.expand_path(source_path, root)
      raise File::NotFoundError.new("Profile file not found", file: src) unless File.file?(src)
      # Validate format before copying into the project library.
      session = Garnet::Profile::Session.read(src)
      dest_dir = SnapshotLibrary.profiles_dir(root)
      Dir.mkdir_p(dest_dir)

      base_name = File.basename(src)
      base_name = "#{base_name}.gprof" unless base_name.downcase.ends_with?(".gprof")
      dest = File.join(dest_dir, base_name)
      if File.expand_path(dest) != src
        dest = unique_dest_path(dest_dir, base_name)
        FileUtils.cp(src, dest)
      end

      info = File.info(dest)
      summary = session.summary
      meta = ProfileSnapshotMeta.new(
        label: label.try(&.strip).presence,
        pinned: false,
        source: "imported",
        mtime_ms: info.modification_time.to_unix_ms,
        file_size: info.size.to_i64,
        frames: session.frames.size,
        p50_ms: summary.frame_milliseconds.p50.round(2),
        p95_ms: summary.frame_milliseconds.p95.round(2),
        gpu_p50_ms: summary.gpu_milliseconds.try(&.p50.round(2)),
        backend: session.meta["backend"]?.try(&.as_s?),
      )
      ensure_loaded(root)
      @cache[key_for(root, dest)] = meta
      save_index(root)
      dest
    end

    # Opens the OS native file chooser for `.gprof` files on a background fiber
    # (currently macOS via `osascript`) and invokes *on_selected* with the path,
    # or `nil` when cancelled or unsupported.
    def self.pick_external_gprof(&on_selected : String? ->) : Nil
      callback = on_selected
      {% if flag?(:darwin) %}
        ::spawn(name: "garnet-profile-import-dialog") do
          output = IO::Memory.new
          script = %q(POSIX path of (choose file with prompt "Import Garnet Profile (.gprof)"))
          status = Process.run("osascript", ["-e", script], output: output, error: Process::Redirect::Close)
          picked = status.success? ? output.to_s.strip.presence : nil
          callback.call(picked)
        rescue
          callback.call(nil)
        end
      {% else %}
        callback.call(nil)
      {% end %}
    end

    private def ensure_loaded(root : String) : Nil
      return if @loaded_root == root
      @loaded_root = root
      @cache.clear
      path = SnapshotLibrary.index_path(root)
      return unless File.file?(path)
      parsed = Hash(String, ProfileSnapshotMeta).from_json(File.read(path))
      @cache.merge!(parsed)
    rescue JSON::ParseException | JSON::SerializableError | IO::Error
      @cache.clear
    end

    private def save_index(root : String) : Nil
      path = SnapshotLibrary.index_path(root)
      Dir.mkdir_p(File.dirname(path))
      Editor.write_atomic(path) { |io| io << @cache.to_pretty_json << '\n' }
    rescue IO::Error
      nil
    end

    private def key_for(root : String, full : String) : String
      norm_full = normalize_path(full)
      pdir = normalize_path(SnapshotLibrary.profiles_dir(root))
      prefix = "#{pdir}#{File::SEPARATOR}"
      return norm_full[prefix.size..] if norm_full.starts_with?(prefix)
      rdir = normalize_path(root)
      rprefix = "#{rdir}#{File::SEPARATOR}"
      return norm_full[rprefix.size..] if norm_full.starts_with?(rprefix)
      norm_full
    end

    private def normalize_path(path : String) : String
      expanded = File.expand_path(path)
      File.exists?(expanded) ? (File.realpath(expanded) rescue expanded) : expanded
    end

    private def unique_dest_path(dir : String, filename : String) : String
      candidate = File.join(dir, filename)
      return candidate unless File.exists?(candidate)
      stem = File.basename(filename, ".gprof")
      counter = 2
      loop do
        next_candidate = File.join(dir, "#{stem}-#{counter}.gprof")
        return next_candidate unless File.exists?(next_candidate)
        counter += 1
      end
    end

    private def summarize_file(full : String, mtime_ms : Int64, size : Int64,
                               *, existing : ProfileSnapshotMeta?) : ProfileSnapshotMeta
      session = Garnet::Profile::Session.read(full)
      summary = session.summary
      ProfileSnapshotMeta.new(
        label: existing.try(&.label),
        pinned: existing.try(&.pinned?) || false,
        source: existing.try(&.source) || session.meta["source"]?.try(&.as_s?) || infer_source(full),
        mtime_ms: mtime_ms,
        file_size: size,
        frames: session.frames.size,
        p50_ms: summary.frame_milliseconds.p50.round(2),
        p95_ms: summary.frame_milliseconds.p95.round(2),
        gpu_p50_ms: summary.gpu_milliseconds.try(&.p50.round(2)),
        backend: session.meta["backend"]?.try(&.as_s?),
      )
    rescue
      ProfileSnapshotMeta.new(
        label: existing.try(&.label),
        pinned: existing.try(&.pinned?) || false,
        source: existing.try(&.source) || infer_source(full),
        mtime_ms: mtime_ms,
        file_size: size,
      )
    end

    private def display_name_for(full : String, label : String?) : String
      return label if label && !label.empty?
      File.basename(full, ".gprof")
    end

    private def infer_source(full : String) : String
      base = File.basename(full).downcase
      return "preview" if base.starts_with?("preview")
      return "player" if base.starts_with?("player") || base.starts_with?("desktop")
      return "device" if base.starts_with?("ios") || base.starts_with?("android")
      "capture"
    end

    private def format_source(raw : String) : String
      case raw.downcase
      when "preview", "preview_live" then "Preview"
      when "player"                  then "Player"
      when "imported"                then "Imported"
      when "device"                  then "Device"
      else                                "Capture"
      end
    end
  end
end
