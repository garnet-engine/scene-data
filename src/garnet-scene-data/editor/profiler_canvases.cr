require "garnet-ui"
require "garnet-ui-charts"
require "garnet-graphics"
require "garnet-vector"
require "./profiler_model"

module Garnet::Editor::Profiler
  # Shared low-allocation drawing primitives for Profiler charts and timelines.
  module CanvasDraw
    alias G = Garnet::Graphics

    BG_DARK     = Garnet::Color.hex(0x1a1e24)
    BG_LANE     = Garnet::Color.hex(0x262a30)
    BG_LANE_ALT = Garnet::Color.hex(0x21252b)
    GRID_LINE   = Garnet::Color.hex(0x3b424d, 0.65_f32)
    BORDER      = Garnet::Color.hex(0x3b424d)
    FG          = Garnet::Color.hex(0xfbf8f2)
    MUTED       = Garnet::Color.hex(0xb8c0ce)
    SPAN_TEXT   = Garnet::Color.hex(0x15181c)
    GREEN       = Garnet::Color.srgb(0.32_f32, 0.78_f32, 0.50_f32)
    AMBER       = Garnet::Color.hex(0xf6b47c)
    RED         = Garnet::Color.hex(0xf5a18e)
    MAGENTA     = Garnet::Color.srgb(0.84_f32, 0.36_f32, 0.92_f32)
    ORANGE      = Garnet::Color.srgb(0.95_f32, 0.54_f32, 0.28_f32)
    CYAN        = Garnet::Color.srgb(0.34_f32, 0.80_f32, 0.86_f32)
    BLUE        = Garnet::Color.srgb(0.38_f32, 0.62_f32, 0.92_f32)
    PURPLE      = Garnet::Color.srgb(0.68_f32, 0.52_f32, 0.88_f32)
    GOLD        = Garnet::Color.srgb(0.98_f32, 0.84_f32, 0.34_f32)
    SELECT_FILL = Garnet::Color.hex(0xf6b47c, 0.20_f32)
    SELECT_EDGE = Garnet::Color.hex(0xf6b47c, 0.90_f32)
    DIM_NA      = Garnet::Color.hex(0x252b37, 0.75_f32)

    PHASE_PALETTE = {
      Garnet::Color.srgb(0.29_f32, 0.52_f32, 0.85_f32),
      Garnet::Color.srgb(0.36_f32, 0.68_f32, 0.47_f32),
      Garnet::Color.srgb(0.78_f32, 0.60_f32, 0.28_f32),
      Garnet::Color.srgb(0.60_f32, 0.45_f32, 0.80_f32),
      Garnet::Color.srgb(0.30_f32, 0.66_f32, 0.72_f32),
    }

    def self.fill_rect(canvas : G::Recorder, x : Float32, y : Float32, width : Float32, height : Float32,
                       color : Garnet::Color) : Nil
      return if width <= 0_f32 || height <= 0_f32
      canvas.save do
        canvas.translate(x, y)
        canvas.scale(width, height)
        canvas.draw_mesh(G::Drawing::QUAD, G::Material.new(G::TextureRegion.new(G::Drawing.white), tint: color))
      end
    end

    def self.stroke_rect(canvas : G::Recorder, x : Float32, y : Float32, width : Float32, height : Float32,
                         color : Garnet::Color, thickness : Float32 = 1_f32) : Nil
      return if width <= 0_f32 || height <= 0_f32
      fill_rect(canvas, x, y, width, thickness, color)
      fill_rect(canvas, x, y + height - thickness, width, thickness, color)
      fill_rect(canvas, x, y, thickness, height, color)
      fill_rect(canvas, x + width - thickness, y, thickness, height, color)
    end

    def self.stroke_polyline(canvas : G::Recorder, points : Array(Tuple(Float32, Float32)),
                             color : Garnet::Color, width : Float32 = 1.5_f32) : Nil
      return if points.size < 2
      xs = Array(Float32).new(points.size) { |i| points[i][0] }
      ys = Array(Float32).new(points.size) { |i| points[i][1] }
      Garnet::UI::Charts::PaintHelpers.stroke_polyline(canvas, xs, ys, width, color)
    end

    def self.fill_triangle(canvas : G::Recorder,
                           ax : Float32, ay : Float32,
                           bx : Float32, by : Float32,
                           cx : Float32, cy : Float32,
                           color : Garnet::Color) : Nil
      mesh = G::Mesh.new(
        G::Stream(Float32).new([ax, ay, bx, by, cx, cy]),
        G::Stream(Float32).new([0_f32, 0_f32, 0_f32, 0_f32, 0_f32, 0_f32]),
        G::Stream(UInt32).new([0_u32, 1_u32, 2_u32]),
      )
      canvas.draw_mesh(mesh, G::Material.new(G::TextureRegion.new(G::Drawing.white), tint: color))
    end

    def self.phase_color(phase : String) : Garnet::Color
      return RED if phase == "gc"
      return ORANGE if phase == "gpu"
      return CYAN if phase == "render"
      PHASE_PALETTE[phase.bytes.sum(&.to_i) % PHASE_PALETTE.size]
    end

    def self.draw_text(canvas : G::Recorder, font : Garnet::Text::FontFamily?, text : String,
                       x : Float32, y : Float32, max_width : Float32, *,
                       size : Float32 = 10_f32, color : Garnet::Color = FG) : Nil
      return if font.nil? || text.empty? || max_width <= 8_f32
      max_chars = (max_width / (size * 0.58_f32)).to_i
      return if max_chars < 2
      display = text.size > max_chars ? "#{text[0, max_chars - 1]}..." : text
      canvas.save do
        canvas.translate(x, y)
        label = Garnet::UI::Label.new(display, font, size, color)
        canvas.draw(label.drawing(1_000_000_f32, color))
      end
    end

    def self.format_ms(ms : Float64) : String
      if ms < 0.1
        "#{(ms * 1000.0).round(0).to_i} us"
      else
        "#{ms.round(2)} ms"
      end
    end

    def self.format_count(value : Int64) : String
      if value >= 1_000_000
        "#{(value / 1_000_000.0).round(1)}M"
      elsif value >= 1_000
        "#{(value / 1_000.0).round(1)}k"
      else
        value.to_s
      end
    end
  end

  # Shared floating tooltip payload from `garnet-ui-charts`.
  alias HoverRow = Garnet::UI::Charts::HoverRow
  alias HoverTip = Garnet::UI::Charts::HoverTip

  # Interactive 600-frame bar strip colored against the active platform budget,
  # with horizontal budget threshold line, GC pause markers, annotation pins,
  # single-frame click, and range drag selection.
  class FrameStripState
    property frames = [] of Garnet::Profile::FrameSample
    property gpu_ms_by_frame = {} of UInt32 => Float64
    property vram_bytes_by_frame = {} of UInt32 => Float64
    property budget_ms : Float64 = 16.6
    property selected_frame : UInt32? = nil
    property selected_range : Tuple(UInt32, UInt32)? = nil
    property annotated_frames = Set(UInt32).new
    property font : Garnet::Text::FontFamily? = nil
    property on_select_frame : Proc(UInt32, Nil)? = nil
    property on_select_range : Proc(Tuple(UInt32, UInt32), Nil)? = nil
    property on_clear_selection : Proc(Nil)? = nil
    property on_view_changed : Proc(Nil)? = nil
    getter zoom : Float64 = 1.0
    getter pan_frames : Float64 = 0.0

    DIM_OUTSIDE = Garnet::Color.hex(0x0d1014, 0.48_f32)
    SCROLL_H    = 7_f32
    MIN_ZOOM    =   1.0

    @dragging = false
    @panning = false
    @drag_anchor : Int32? = nil
    @drag_end : Int32? = nil
    @pan_start_x : Float32 = 0_f32
    @pan_start_frames : Float64 = 0.0
    @last_width : Float32 = 600_f32
    @last_height : Float32 = 92_f32
    @last_local_x : Float32? = nil
    @interaction : Garnet::UI::Interaction? = nil
    @hovered_index : Int32? = nil
    @hover_x : Float32 = 0_f32
    @hover_y : Float32 = 0_f32

    def max_zoom : Float64
      return 1.0 if @frames.size <= 3
      {@frames.size.to_f64 / 3.0, 1.0}.max
    end

    def visible_frame_count : Float64
      return 1.0 if @frames.empty?
      (@frames.size.to_f64 / @zoom.clamp(MIN_ZOOM, max_zoom)).clamp(1.0, @frames.size.to_f64)
    end

    def normalized_window : Tuple(Float64, Float64)
      return {0.0, 1.0} if @frames.empty?
      total = @frames.size.to_f64
      {(@pan_frames / total).clamp(0.0, 1.0), (visible_frame_count / total).clamp(0.0001, 1.0)}
    end

    # Synchronizes zoom and pan from the linked execution context timeline
    # without emitting a feedback callback.
    def set_normalized_window(norm_start : Float64, norm_span : Float64) : Nil
      return if @frames.empty?
      total = @frames.size.to_f64
      clamped_span = norm_span.clamp(1.0 / max_zoom, 1.0)
      @zoom = (1.0 / clamped_span).clamp(MIN_ZOOM, max_zoom)
      vis = visible_frame_count
      max_pan = (total - vis).clamp(0.0, total)
      @pan_frames = (norm_start.clamp(0.0, 1.0) * total).clamp(0.0, max_pan)
    end

    def set_zoom(value : Float64, anchor_fraction : Float64 = 0.5) : Nil
      clamped = value.clamp(MIN_ZOOM, max_zoom)
      old_vis = visible_frame_count
      anchor = @pan_frames + old_vis * anchor_fraction.clamp(0.0, 1.0)
      @zoom = clamped
      new_vis = visible_frame_count
      max_pan = (@frames.size.to_f64 - new_vis).clamp(0.0, @frames.size.to_f64)
      @pan_frames = (anchor - new_vis * anchor_fraction.clamp(0.0, 1.0)).clamp(0.0, max_pan)
      @on_view_changed.try &.call
    end

    # Zooms anchored strictly to the mouse cursor's local x pixel position so
    # the frame directly beneath the pointer stays pinned in place.
    def set_zoom_at_x(value : Float64, local_x : Float32) : Nil
      return if @frames.empty?
      old_bar_w = computed_bar_width(@last_width)
      anchor_frame = @pan_frames + (local_x.clamp(0_f32, @last_width) / old_bar_w).to_f64
      @zoom = value.clamp(MIN_ZOOM, max_zoom)
      new_bar_w = computed_bar_width(@last_width)
      new_vis = visible_frame_count
      max_pan = (@frames.size.to_f64 - new_vis).clamp(0.0, @frames.size.to_f64)
      @pan_frames = (anchor_frame - (local_x.clamp(0_f32, @last_width) / new_bar_w).to_f64).clamp(0.0, max_pan)
      @on_view_changed.try &.call
    end

    # Zooms the strip directly onto the inclusive frame index range `[lo_idx, hi_idx]`.
    def zoom_to_indices(lo_idx : Int32, hi_idx : Int32) : Nil
      return if @frames.empty?
      lo = lo_idx.clamp(0, @frames.size - 1)
      hi = hi_idx.clamp(lo, @frames.size - 1)
      span = (hi - lo + 1).to_f64
      return if span <= 0.0
      target_zoom = (@frames.size.to_f64 / span).clamp(MIN_ZOOM, max_zoom)
      @zoom = target_zoom
      new_vis = visible_frame_count
      max_pan = (@frames.size.to_f64 - new_vis).clamp(0.0, @frames.size.to_f64)
      @pan_frames = lo.to_f64.clamp(0.0, max_pan)
      @on_view_changed.try &.call
    end

    def pan_by(delta_frames : Float64) : Nil
      max_pan = (@frames.size.to_f64 - visible_frame_count).clamp(0.0, @frames.size.to_f64)
      @pan_frames = (@pan_frames + delta_frames).clamp(0.0, max_pan)
      @on_view_changed.try &.call
    end

    def reset_view : Nil
      @zoom = 1.0
      @pan_frames = 0.0
      @on_view_changed.try &.call
    end

    def attach(entity : Garnet::Entity) : Nil
      entity << Garnet::UI::Bounds.new unless entity[Garnet::UI::Bounds]?
      entity << Garnet::UI::ContentPaint.new do |canvas, width, height|
        @last_width = width if width > 1_f32
        @last_height = height if height > 1_f32
        draw(canvas, width, height)
      end
      entity << Garnet::UI::WheelHandler.event do |wheel|
        handle_wheel(entity, wheel)
      end
      interactive = entity[Garnet::UI::Interactive]? || Garnet::UI::Interactive.new.tap { |comp| entity << comp }
      state = interactive.state
      @interaction = state
      state.on(:pointer_down) { |event| handle_down(event) }
      state.on(:pointer_move) { |event| handle_move(event) }
      state.on(:pointer_up) { |event| handle_up(event) }
      state.on(:pointer_cancel) { |_event| @dragging = false; @panning = false; @drag_anchor = nil; @drag_end = nil }
    end

    private def handle_wheel(entity : Garnet::Entity, wheel : Garnet::UI::Wheel) : Tuple(Float32, Float32)
      return {0_f32, 0_f32} if @frames.empty?
      bounds_x = entity[Garnet::UI::Bounds]?.try(&.rect.try(&.x))
      local_x = bounds_x ? (wheel.x - bounds_x) : (@last_local_x || (@last_width * 0.5_f32))
      if wheel.delta_x.abs > wheel.delta_y.abs || wheel.modifiers.shift?
        delta = wheel.delta_x.abs > 0.01_f32 ? wheel.delta_x : wheel.delta_y
        pan_by((delta / @last_width.clamp(1_f32, 10_000_f32)) * visible_frame_count * 2.5)
        {wheel.delta_x, wheel.delta_y}
      elsif wheel.delta_y != 0_f32
        factor = wheel.delta_y < 0 ? 1.35 : (1.0 / 1.35)
        set_zoom_at_x(@zoom * factor, local_x)
        clear_selection_at_full_range(factor)
        {0_f32, wheel.delta_y}
      else
        {0_f32, 0_f32}
      end
    end

    private def clear_selection_at_full_range(factor) : Nil
      if factor < 1.0 && @zoom <= 1.001 && (@selected_range || @selected_frame)
        @selected_range = nil
        @selected_frame = nil
        @on_clear_selection.try &.call
      end
    end

    def hover_tip : HoverTip?
      return unless @interaction.try(&.hovered?)
      idx = @hovered_index || return
      frame = @frames[idx]? || return
      total_ms = frame.interval_ns / 1e6
      cpu_ms = frame.work_ns / 1e6
      gpu_ms = @gpu_ms_by_frame[frame.index]?

      heap_mb = (frame.heap_bytes / (1024.0 * 1024.0)).round(1)
      alloc_kb = (frame.allocated_bytes / 1024.0).round(0).to_i

      rows = [
        HoverRow.new(bar_color(total_ms), "Frame Interval", CanvasDraw.format_ms(total_ms)),
        HoverRow.new(CanvasDraw::BLUE, "CPU Work", CanvasDraw.format_ms(cpu_ms)),
      ]
      if g = gpu_ms
        rows << HoverRow.new(CanvasDraw::CYAN, "GPU Time", CanvasDraw.format_ms(g), line_swatch: true)
      end
      rows << HoverRow.new(CanvasDraw::PURPLE, "Heap", "#{heap_mb} MB (+#{alloc_kb} KB/f)")
      if (vram = @vram_bytes_by_frame[frame.index]?) && vram > 0.0
        rows << HoverRow.new(CanvasDraw::ORANGE, "VRAM", "#{(vram / (1024.0 * 1024.0)).round(1)} MB")
      end
      if frame.gc_collections > 0 || frame.gc_pause_ns > 0
        rows << HoverRow.new(CanvasDraw::MAGENTA, "GC Pause", "#{frame.gc_collections}× (#{CanvasDraw.format_ms(frame.gc_pause_ns / 1e6)})")
      end

      fps = total_ms > 0.01 ? (1000.0 / total_ms).round(0).to_i : 0
      HoverTip.new(
        key: "frame:#{frame.index}",
        title: "Frame ##{frame.index}",
        accent: bar_color(total_ms),
        lines: [] of String,
        x: @hover_x,
        y: @hover_y,
        subtitle: "#{fps} fps",
        rows: rows,
      )
    end

    def hitch?(ms : Float64) : Bool
      ms > @budget_ms * 1.5
    end

    MAX_BAR_WIDTH = 28_f32

    def frame_index_at(local_x : Float32, width : Float32 = @last_width) : Int32?
      return if @frames.empty? || width <= 0_f32
      bar_w = computed_bar_width(width)
      total_w = bar_w * visible_frame_count.to_f32
      return if local_x < 0_f32 || local_x > total_w
      raw = @pan_frames + (local_x / bar_w).to_f64
      idx = raw.floor.to_i
      return if idx < 0 || idx >= @frames.size
      idx
    end

    def draw(canvas : Garnet::Graphics::Recorder, width : Float32, height : Float32) : Nil
      CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
      CanvasDraw.stroke_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BORDER)
      return if @frames.empty? || width <= 4_f32 || height <= 8_f32

      clamp_pan
      zoomed = @zoom > 1.001
      bottom_pad = zoomed ? (SCROLL_H + 3_f32) : 2_f32
      top_pad = 17_f32
      usable_h = (height - top_pad - bottom_pad).clamp(6_f32, height)
      max_ms = compute_max_ms
      bar_w = computed_bar_width(width)
      gap = bar_w > 3_f32 ? 1.5_f32 : 0_f32
      plot_h = height - bottom_pad

      draw_timing_ruler(canvas, bar_w, top_pad, plot_h, width)
      draw_visible_bars(canvas, bar_w, gap, top_pad, usable_h, max_ms, width)
      draw_gpu_trend(canvas, bar_w, top_pad, usable_h, max_ms, width)
      draw_hover_indicator(canvas, bar_w, plot_h, width)
      draw_selection_overlay(canvas, bar_w, width, plot_h)
      draw_budget_line(canvas, width, top_pad, usable_h, max_ms)
      draw_scrollbar(canvas, width, height) if zoomed
    end

    # Chrome DevTools-style elapsed timing markers along the top edge of the
    # frame strip (`0 ms`, `200 ms`, `400 ms`, `1.20 s`, …).
    private def draw_timing_ruler(canvas : Garnet::Graphics::Recorder, bar_w : Float32,
                                  ruler_h : Float32, plot_h : Float32, width : Float32) : Nil
      CanvasDraw.fill_rect(canvas, 1_f32, 1_f32, width - 2_f32, ruler_h - 1_f32, CanvasDraw::BG_LANE)
      CanvasDraw.fill_rect(canvas, 1_f32, ruler_h - 1_f32, width - 2_f32, 1_f32, CanvasDraw::BORDER)
      return if @frames.empty?

      start_idx = @pan_frames.floor.to_i.clamp(0, @frames.size - 1)
      end_idx = (@pan_frames + visible_frame_count).ceil.to_i.clamp(start_idx, @frames.size - 1)
      base_ns = @frames.first.start_ns
      min_spacing_px = 96_f32
      last_x = -min_spacing_px

      (start_idx..end_idx).each do |idx|
        x = frame_x(idx, bar_w)
        next if x < 0_f32 || x > width - 38_f32
        next if x - last_x < min_spacing_px && idx != start_idx

        frame = @frames[idx]
        elapsed_ms = if frame.start_ns > base_ns
                       (frame.start_ns - base_ns) / 1e6
                     else
                       idx == 0 ? 0.0 : (idx * (frame.interval_ns / 1e6))
                     end
        label = format_elapsed_tick(elapsed_ms)
        CanvasDraw.fill_rect(canvas, x, 1_f32, 1_f32, plot_h - 1_f32, CanvasDraw::GRID_LINE)
        CanvasDraw.draw_text(canvas, @font, label, x + 3_f32, 2_f32, 72_f32, size: 9_f32, color: CanvasDraw::MUTED)
        last_x = x
      end
    end

    private def format_elapsed_tick(ms : Float64) : String
      if ms >= 1000.0
        "#{(ms / 1000.0).round(2)} s"
      else
        "#{ms.round(0).to_i} ms"
      end
    end

    private def clamp_pan : Nil
      @zoom = @zoom.clamp(MIN_ZOOM, max_zoom)
      max_pan = (@frames.size.to_f64 - visible_frame_count).clamp(0.0, @frames.size.to_f64)
      @pan_frames = @pan_frames.clamp(0.0, max_pan)
    end

    private def frame_x(idx : Int32, bar_w : Float32) : Float32
      ((idx.to_f64 - @pan_frames) * bar_w.to_f64).to_f32
    end

    private def draw_visible_bars(canvas : Garnet::Graphics::Recorder, bar_w : Float32, gap : Float32,
                                  top_pad : Float32, usable_h : Float32, max_ms : Float64,
                                  width : Float32) : Nil
      start_idx = @pan_frames.floor.to_i.clamp(0, @frames.size - 1)
      end_idx = (@pan_frames + visible_frame_count).ceil.to_i.clamp(start_idx, @frames.size - 1)
      min_x = 1_f32
      max_x = width - 1_f32
      (start_idx..end_idx).each do |idx|
        x = frame_x(idx, bar_w)
        w = (bar_w - gap).clamp(1_f32, bar_w)
        clipped_l = {x, min_x}.max
        clipped_r = {x + w, max_x}.min
        next if clipped_r <= clipped_l
        draw_frame_bar(canvas, @frames[idx], clipped_l, clipped_r - clipped_l, top_pad, usable_h, max_ms)
      end
    end

    private def draw_hover_indicator(canvas : Garnet::Graphics::Recorder, bar_w : Float32,
                                     plot_h : Float32, width : Float32) : Nil
      return unless @interaction.try(&.hovered?)
      idx = @hovered_index || return
      return if idx < 0 || idx >= @frames.size
      x = frame_x(idx, bar_w)
      w = {bar_w, 2_f32}.max
      clipped_l = {x, 1_f32}.max
      clipped_r = {x + w, width - 1_f32}.min
      return if clipped_r <= clipped_l
      CanvasDraw.fill_rect(canvas, clipped_l, 1_f32, clipped_r - clipped_l, plot_h - 1_f32, Garnet::Color.hex(0xfbf8f2, 0.14_f32))
    end

    private def computed_bar_width(width : Float32) : Float32
      vis = visible_frame_count.to_f32
      (width / vis).clamp(1.5_f32, width)
    end

    private def draw_scrollbar(canvas : Garnet::Graphics::Recorder, width : Float32, height : Float32) : Nil
      track_y = height - SCROLL_H - 1_f32
      CanvasDraw.fill_rect(canvas, 2_f32, track_y, width - 4_f32, SCROLL_H, CanvasDraw::BG_LANE)
      total = {@frames.size.to_f64, 1.0}.max
      thumb_w = ((visible_frame_count / total) * (width - 4_f32)).to_f32.clamp(18_f32, width - 4_f32)
      thumb_x = 2_f32 + ((@pan_frames / total) * (width - 4_f32)).to_f32
      CanvasDraw.fill_rect(canvas, thumb_x.clamp(2_f32, width - 2_f32 - thumb_w), track_y + 1_f32,
        thumb_w, SCROLL_H - 2_f32, CanvasDraw::AMBER)
    end

    private def handle_down(event : Garnet::UI::Event) : Nil
      pos = event.local_position || return
      x, y = pos
      if @zoom > 1.001 && (y >= @last_height - SCROLL_H - 6_f32 || event.modifiers.shift?)
        @panning = true
        @pan_start_x = x
        @pan_start_frames = @pan_frames
        if y >= @last_height - SCROLL_H - 6_f32 && !event.modifiers.shift?
          jump_pan_to_track_x(x)
          @pan_start_frames = @pan_frames
        end
        return
      end
      idx = frame_index_at(x)
      unless idx
        if @selected_frame || @selected_range
          event.defer do
            @selected_frame = nil
            @selected_range = nil
            @on_clear_selection.try &.call
          end
        end
        return
      end
      @dragging = true
      @drag_anchor = idx
      @drag_end = idx
      chosen = @frames[idx].index
      event.defer do
        @selected_frame = chosen
        @selected_range = nil
        @on_select_frame.try &.call(chosen)
      end
    end

    private def handle_move(event : Garnet::UI::Event) : Nil
      @hover_x = event.x
      @hover_y = event.y
      pos = event.local_position || return
      x, _y = pos
      @last_local_x = x
      if @panning && @zoom > 1.001
        dx = x - @pan_start_x
        delta = event.modifiers.shift? ? -(dx / @last_width.clamp(1_f32, 10_000_f32)) * visible_frame_count : (dx / @last_width.clamp(1_f32, 10_000_f32)) * @frames.size.to_f64
        max_pan = (@frames.size.to_f64 - visible_frame_count).clamp(0.0, @frames.size.to_f64)
        @pan_frames = (@pan_start_frames + delta).clamp(0.0, max_pan)
        @on_view_changed.try &.call
        return
      end
      idx = frame_index_at(x)
      @hovered_index = idx
      return unless @dragging && idx
      anchor = @drag_anchor || return
      return if idx == anchor
      @drag_end = idx
      lo_idx, hi_idx = anchor < idx ? {anchor, idx} : {idx, anchor}
      lo = @frames[lo_idx].index
      hi = @frames[hi_idx].index
      event.defer do
        @selected_range = {lo, hi}
        @selected_frame = hi
        @on_select_range.try &.call({lo, hi})
      end
    end

    private def handle_up(event : Garnet::UI::Event) : Nil
      was_dragging = @dragging
      anchor = @drag_anchor
      drag_end = @drag_end
      @dragging = false
      @panning = false
      @drag_anchor = nil
      @drag_end = nil
      return unless was_dragging && anchor && drag_end && anchor != drag_end
      lo_idx, hi_idx = anchor < drag_end ? {anchor, drag_end} : {drag_end, anchor}
      event.defer do
        zoom_to_indices(lo_idx, hi_idx)
      end
    end

    private def jump_pan_to_track_x(local_x : Float32) : Nil
      frac = (local_x / @last_width.clamp(1_f32, 10_000_f32)).clamp(0.0, 1.0).to_f64
      max_pan = (@frames.size.to_f64 - visible_frame_count).clamp(0.0, @frames.size.to_f64)
      @pan_frames = (frac * @frames.size.to_f64 - visible_frame_count * 0.5).clamp(0.0, max_pan)
      @on_view_changed.try &.call
    end

    private def compute_max_ms : Float64
      peak = @frames.max_of(&.interval_ns) / 1e6
      gpu_peak = @gpu_ms_by_frame.empty? ? 0.0 : @gpu_ms_by_frame.values.max
      {@budget_ms * 1.6, peak * 1.1, gpu_peak * 1.1, 16.6}.max
    end

    private def draw_gpu_trend(canvas : Garnet::Graphics::Recorder, bar_w : Float32, top_pad : Float32,
                               usable_h : Float32, max_ms : Float64, width : Float32) : Nil
      return if @gpu_ms_by_frame.empty?
      start_idx = @pan_frames.floor.to_i.clamp(0, @frames.size - 1)
      end_idx = (@pan_frames + visible_frame_count).ceil.to_i.clamp(start_idx, @frames.size - 1)
      points = [] of Tuple(Float32, Float32)
      hovered_pt : Tuple(Float32, Float32)? = nil
      (start_idx..end_idx).each do |idx|
        frame = @frames[idx]
        gpu_ms = @gpu_ms_by_frame[frame.index]? || next
        cx = frame_x(idx, bar_w) + bar_w * 0.5_f32
        next if cx < -bar_w || cx > width + bar_w
        cy = (top_pad + usable_h - ((gpu_ms / max_ms) * usable_h).to_f32).clamp(top_pad, top_pad + usable_h)
        points << {cx, cy}
        hovered_pt = {cx, cy} if @hovered_index == idx
      end
      halo = Garnet::Color.hex(0x0d1014, 0.80_f32)
      if points.size == 1
        cx, cy = points[0]
        Garnet::UI::Charts::PaintHelpers.fill_circle(canvas, cx.to_f64, cy.to_f64, 4.2, halo)
        Garnet::UI::Charts::PaintHelpers.fill_circle(canvas, cx.to_f64, cy.to_f64, 2.8, CanvasDraw::CYAN)
      elsif points.size >= 2
        CanvasDraw.stroke_polyline(canvas, points, halo, 3.6_f32)
        CanvasDraw.stroke_polyline(canvas, points, CanvasDraw::CYAN, 2_f32)
      end
      if pt = hovered_pt
        Garnet::UI::Charts::PaintHelpers.fill_circle(canvas, pt[0].to_f64, pt[1].to_f64, 4.4, halo)
        Garnet::UI::Charts::PaintHelpers.fill_circle(canvas, pt[0].to_f64, pt[1].to_f64, 2.8, CanvasDraw::CYAN)
      end
    end

    private def draw_frame_bar(canvas : Garnet::Graphics::Recorder, frame : Garnet::Profile::FrameSample,
                               x : Float32, w : Float32, top_pad : Float32,
                               usable_h : Float32, max_ms : Float64) : Nil
      ms = frame.interval_ns / 1e6
      h = ((ms / max_ms) * usable_h).to_f32.clamp(2_f32, usable_h)
      y = top_pad + usable_h - h
      CanvasDraw.fill_rect(canvas, x, y, w, h, bar_color(ms))
      if frame.gc_collections > 0 || frame.gc_pause_ns > 0
        CanvasDraw.fill_rect(canvas, x, top_pad + 1_f32, {w, 2_f32}.max, 4_f32, CanvasDraw::MAGENTA)
      end
      if @annotated_frames.includes?(frame.index)
        CanvasDraw.fill_rect(canvas, x, top_pad + 5_f32, {w, 3_f32}.max, 3_f32, CanvasDraw::GOLD)
      end
    end

    private def bar_color(ms : Float64) : Garnet::Color
      if hitch?(ms)
        CanvasDraw::RED
      elsif ms > @budget_ms
        CanvasDraw::AMBER
      else
        CanvasDraw::GREEN
      end
    end

    private def draw_selection_overlay(canvas : Garnet::Graphics::Recorder, bar_w : Float32,
                                       width : Float32, height : Float32) : Nil
      if range = @selected_range
        draw_range_overlay(canvas, range, bar_w, width, height)
      elsif selected = @selected_frame
        draw_single_frame_overlay(canvas, selected, bar_w, width, height)
      end
    end

    private def draw_range_overlay(canvas : Garnet::Graphics::Recorder, range : Tuple(UInt32, UInt32),
                                   bar_w : Float32, width : Float32, height : Float32) : Nil
      lo_pos = @frames.index { |frame| frame.index >= range[0] }
      hi_pos = @frames.rindex { |frame| frame.index <= range[1] }
      return unless lo_pos && hi_pos && hi_pos >= lo_pos
      x = frame_x(lo_pos, bar_w).clamp(0_f32, width)
      right_x = frame_x(hi_pos + 1, bar_w).clamp(0_f32, width)
      w = (right_x - x).clamp(0_f32, width)
      # Shade ONLY the unselected outside regions so the selected/zoomed window
      # stays clear and unobstructed without an orange tint over the bars.
      CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, x, height, DIM_OUTSIDE) if x > 0_f32
      CanvasDraw.fill_rect(canvas, right_x, 0_f32, width - right_x, height, DIM_OUTSIDE) if right_x < width
      return if w <= 0_f32
      CanvasDraw.fill_rect(canvas, x, 0_f32, 1.5_f32, height, CanvasDraw::SELECT_EDGE) if x > 0_f32
      CanvasDraw.fill_rect(canvas, (right_x - 1.5_f32).clamp(0_f32, width - 1.5_f32), 0_f32, 1.5_f32, height, CanvasDraw::SELECT_EDGE) if right_x < width
    end

    private def draw_single_frame_overlay(canvas : Garnet::Graphics::Recorder, selected : UInt32,
                                          bar_w : Float32, width : Float32, height : Float32) : Nil
      pos = @frames.index { |frame| frame.index == selected } || return
      x = frame_x(pos, bar_w)
      w = {bar_w, 3_f32}.max
      clipped_l = {x, 1_f32}.max
      clipped_r = {x + w, width - 1_f32}.min
      return if clipped_r <= clipped_l
      clipped_w = clipped_r - clipped_l
      CanvasDraw.fill_rect(canvas, clipped_l, 1_f32, clipped_w, height - 1_f32, CanvasDraw::SELECT_FILL)
      CanvasDraw.stroke_rect(canvas, clipped_l, 1_f32, clipped_w, height - 1_f32, CanvasDraw::SELECT_EDGE)
    end

    private def draw_budget_line(canvas : Garnet::Graphics::Recorder, width : Float32, top_pad : Float32,
                                 usable_h : Float32, max_ms : Float64) : Nil
      y = (top_pad + usable_h - ((@budget_ms / max_ms) * usable_h).to_f32).clamp(top_pad, top_pad + usable_h)
      CanvasDraw.fill_rect(canvas, 0_f32, y, width, 1_f32, CanvasDraw::AMBER)
      label_y = y > top_pad + 13_f32 ? y - 13_f32 : y + 2_f32
      CanvasDraw.draw_text(canvas, @font, "#{@budget_ms.round(1)} ms", width - 52_f32, label_y, 48_f32, size: 9.5_f32, color: CanvasDraw::AMBER)
      unless @gpu_ms_by_frame.empty?
        CanvasDraw.draw_text(canvas, @font, "GPU", width - 40_f32, top_pad + 3_f32, 34_f32, size: 9.5_f32, color: CanvasDraw::CYAN)
      end
    end
  end

  # A hit-testable span drawn on the multi-lane execution context timeline canvas.
  record TimelineSelection,
    kind : Symbol,
    lane_id : String,
    lane_name : String,
    name : String,
    phase : String,
    start_ms : Float64,
    milliseconds : Float64,
    runs : Int32 = 1,
    pass_index : Int32? = nil,
    depth : Int32 = 0,
    stack : Array(String) = [] of String,
    group : Bool = false

  # One horizontal lane row rendered in `TimelineCanvasState`.
  record RenderedLane,
    id : String,
    label : String,
    kind : Symbol,
    spans : Array(TimelineSelection),
    unavailable_note : String? = nil,
    max_depth : Int32 = 1

  # Player recordings keep CPU submission times in passes alone. Rebuild
  # the same bars for the timeline, call tree and span lookup.
  def self.synthesize_render_cpu_lane(timeline : Garnet::Profile::Timeline) : RenderedLane?
    cpu_passes = timeline.passes.select { |pass| pass.cpu_ms > 0.0 }
    return if cpu_passes.empty?
    cursor = (timeline.work_ms - cpu_passes.sum(&.cpu_ms)).clamp(0.0, timeline.work_ms)
    spans = cpu_passes.map_with_index do |pass, index|
      selection = TimelineSelection.new(:render, RENDER_LANE.to_s, "Render (CPU)",
        "render.#{pass.name}", "render", cursor.round(4), pass.cpu_ms, 1, index)
      cursor += pass.cpu_ms
      selection
    end
    RenderedLane.new(RENDER_LANE.to_s, "Render (CPU)", :render, spans)
  end

  # Hitbox cache entry computed during `TimelineCanvasState#draw`.
  record HitRect, x : Float32, y : Float32, width : Float32, height : Float32, selection : TimelineSelection

  # Hitbox for a lane's collapse/expand disclosure chevron in the left gutter.
  record LaneToggleHit, x : Float32, y : Float32, width : Float32, height : Float32, lane_id : String

  # Hitbox for a lane's selectable header area in the left gutter.
  record LaneHeaderHit, x : Float32, y : Float32, width : Float32, height : Float32, lane_id : String

  # One frame tile (with optional captured screenshot texture) rendered in the
  # collapsible `Frames` filmstrip track.
  record FrameThumbItem,
    frame : UInt32,
    duration_ms : Float64,
    start_ms : Float64,
    texture : Garnet::Graphics::Texture? = nil

  # A single GPU pass rendered in the GPU execution context timeline & detail views.
  record GpuPassItem,
    index : Int32,
    name : String,
    cpu_ms : Float64,
    gpu_ms : Float64?,
    draws : Int32,
    instances : Int32,
    triangles : Int64,
    dump : Garnet::Graphics::RenderPassDump? = nil,
    gpu_start_ms : Float64? = nil

  # Hitbox cache entry computed during `GpuQueueCanvasState#draw`.
  record GpuHitRect, x : Float32, y : Float32, width : Float32, height : Float32, index : Int32

  # Microsecond-zoomable unified execution-context timeline canvas inspired by
  # Chrome DevTools and Perfetto: displays collapsible & selectable execution
  # contexts (`Frames`, `World`, `Render (CPU)`, `Job Worker N`, `GC Pause`,
  # custom plugin contexts, and `GPU`) on one axis. Collapsing any context
  # flattens its call stack into a single multi-colored activity strip;
  # expanding opens the full nested flamegraph; clicking a context header
  # selects it to scope the bottom `Summary`, `Bottom-Up`, `Call Tree`, and
  # `Event Log` views.
  class TimelineCanvasState
    RULER_HEIGHT           = 20_f32
    HEADER_ROW_HEIGHT      = 22_f32
    LANE_HEIGHT            = 26_f32
    COLLAPSED_LANE_HEIGHT  = 24_f32
    FRAMES_EXPANDED_HEIGHT = 40_f32
    FRAMES_THUMB_HEIGHT    = 58_f32
    SUB_ROW_HEIGHT         = 20_f32
    SUB_ROW_GAP            =  1_f32
    LANE_GAP               =  2_f32
    LABEL_GUTTER           =  0_f32
    CHEVRON_WIDTH          = 22_f32
    MIN_ZOOM               =    1.0
    MAX_ZOOM               = 5000.0

    SELECTED_LANE_BG     = Garnet::Color.srgb(0.16_f32, 0.24_f32, 0.36_f32)
    SELECTED_LANE_BORDER = Garnet::Color.srgb(0.32_f32, 0.62_f32, 0.96_f32)
    HOVER_LANE_BG        = Garnet::Color.srgb(0.17_f32, 0.20_f32, 0.26_f32)
    LABEL_PILL_BG        = Garnet::Color.srgb(0.11_f32, 0.13_f32, 0.17_f32, 0.88_f32)
    SPAN_EDGE_DARK       = Garnet::Color.srgb(0.08_f32, 0.09_f32, 0.12_f32, 0.65_f32)
    GROUP_SPAN_ALPHA     = 0.72_f32

    # Assigns vertical flamegraph nesting depths so nested `Profile.measure`
    # spans and sub-passes stack beneath their enclosing phase / parent spans.
    def self.layout_flame_depths(spans : Array(TimelineSelection)) : Tuple(Array(TimelineSelection), Int32)
      return {spans, 1} if spans.size <= 1
      ordered = spans.sort_by { |span| {span.start_ms, span.group ? 0 : 1, -span.milliseconds} }
      level_ends = [] of Float64
      laid_out = Array(TimelineSelection).new(ordered.size)
      ordered.each do |span|
        depth = level_ends.index { |finish| finish <= span.start_ms + 0.0005 }
        if depth
          level_ends[depth] = span.start_ms + span.milliseconds
        else
          depth = level_ends.size
          level_ends << (span.start_ms + span.milliseconds)
        end
        laid_out << TimelineSelection.new(
          span.kind, span.lane_id, span.lane_name, span.name, span.phase,
          span.start_ms, span.milliseconds, span.runs, span.pass_index, depth, span.stack, span.group
        )
      end
      {laid_out, {level_ends.size, 1}.max}
    end

    property lanes = [] of RenderedLane
    property markers = [] of Garnet::Profile::TimelineSpan
    property passes = [] of Garnet::Profile::TimelinePass
    property gpu_passes = [] of GpuPassItem
    property gpu_fallback_start_ms : Float64 = 0.0
    property frame_thumbs = [] of FrameThumbItem
    property active_frame_index : UInt32? = nil
    property span_ms : Float64 = 16.6
    property budget_ms : Float64 = 16.6
    property font : Garnet::Text::FontFamily? = nil
    getter zoom : Float64 = 1.0
    getter pan_ms : Float64 = 0.0
    property collapsed_lanes = Set(String).new
    property selected_lane_id : String? = nil
    property hovered_lane_id : String? = nil
    property selected : TimelineSelection? = nil
    property hovered : TimelineSelection? = nil
    property selected_gpu_pass_index : Int32? = nil
    property on_select : Proc(TimelineSelection, Nil)? = nil
    property on_select_gpu_pass : Proc(Int32, Nil)? = nil
    property on_select_frame : Proc(UInt32, Nil)? = nil
    property on_toggle_lane : Proc(String, Nil)? = nil
    property on_select_lane : Proc(String?, Nil)? = nil
    property on_view_changed : Proc(Nil)? = nil
    property on_zoom_reset : Proc(Nil)? = nil

    @hits = [] of HitRect
    @toggle_hits = [] of LaneToggleHit
    @header_hits = [] of LaneHeaderHit
    @pointer_down = false
    @dragging = false
    @down_hit : TimelineSelection? = nil
    @down_toggle_lane : String? = nil
    @down_header_lane : String? = nil
    @drag_start_x : Float32 = 0_f32
    @drag_start_pan : Float64 = 0.0
    @last_width : Float32 = 640_f32
    @last_local_x : Float32? = nil
    @interaction : Garnet::UI::Interaction? = nil
    @hover_x : Float32 = 0_f32
    @hover_y : Float32 = 0_f32

    def lane_collapsed?(lane_id : String) : Bool
      @collapsed_lanes.includes?(lane_id)
    end

    def toggle_lane(lane_id : String) : Bool
      if @collapsed_lanes.includes?(lane_id)
        @collapsed_lanes.delete(lane_id)
        false
      else
        @collapsed_lanes << lane_id
        true
      end
    end

    def visible_duration_ms : Float64
      (@span_ms.clamp(0.001, 10_000.0)) / @zoom
    end

    def normalized_window : Tuple(Float64, Float64)
      total = {@span_ms, 0.001}.max
      {(@pan_ms / total).clamp(0.0, 1.0), (visible_duration_ms / total).clamp(1.0 / MAX_ZOOM, 1.0)}
    end

    # Synchronizes zoom and pan from the linked top Frame Strip without
    # emitting a feedback callback.
    def set_normalized_window(norm_start : Float64, norm_span : Float64) : Nil
      total = {@span_ms, 0.001}.max
      clamped_span = norm_span.clamp(1.0 / MAX_ZOOM, 1.0)
      @zoom = (1.0 / clamped_span).clamp(MIN_ZOOM, MAX_ZOOM)
      vis = visible_duration_ms
      max_pan = (total - vis).clamp(0.0, total)
      @pan_ms = (norm_start.clamp(0.0, 1.0) * total).clamp(0.0, max_pan)
    end

    def microsecond_scale? : Bool
      visible_duration_ms < 2.0
    end

    def zoom_label : String
      vis = visible_duration_ms
      if vis < 1.0
        "#{(vis * 1000.0).round(1)} µs"
      else
        "#{vis.round(2)} ms"
      end
    end

    def zoom_in(factor : Float64 = 2.0) : Nil
      set_zoom(@zoom * factor, preferred_zoom_anchor)
    end

    def zoom_out(factor : Float64 = 2.0) : Nil
      set_zoom(@zoom / factor, preferred_zoom_anchor)
    end

    private def preferred_zoom_anchor : Float64
      if @interaction.try(&.hovered?) && (lx = @last_local_x)
        track_w = @last_width.clamp(40_f32, 10_000_f32)
        return (lx / track_w).clamp(0.0, 1.0).to_f64
      end
      if sel = @selected
        mid = sel.start_ms + sel.milliseconds * 0.5
        vis = visible_duration_ms
        if vis > 0.0 && mid >= @pan_ms && mid <= @pan_ms + vis
          return ((mid - @pan_ms) / vis).clamp(0.0, 1.0)
        end
      end
      0.5
    end

    def zoom_fit : Nil
      @zoom = 1.0
      @pan_ms = 0.0
      @on_view_changed.try &.call
    end

    def set_zoom(value : Float64, anchor_fraction : Float64 = 0.5) : Nil
      clamped = value.clamp(MIN_ZOOM, MAX_ZOOM)
      old_vis = visible_duration_ms
      anchor_ms = @pan_ms + old_vis * anchor_fraction.clamp(0.0, 1.0)
      @zoom = clamped
      new_vis = visible_duration_ms
      max_pan = (@span_ms - new_vis).clamp(0.0, @span_ms)
      @pan_ms = (anchor_ms - new_vis * anchor_fraction.clamp(0.0, 1.0)).clamp(0.0, max_pan)
      @on_view_changed.try &.call
    end

    def pan_by(delta_ms : Float64) : Nil
      max_pan = (@span_ms - visible_duration_ms).clamp(0.0, @span_ms)
      @pan_ms = (@pan_ms + delta_ms).clamp(0.0, max_pan)
      @on_view_changed.try &.call
    end

    def lane_height(lane : RenderedLane) : Float32
      return COLLAPSED_LANE_HEIGHT if lane_collapsed?(lane.id)
      case lane.kind
      when :frames
        HEADER_ROW_HEIGHT + (@frame_thumbs.any?(&.texture) ? FRAMES_THUMB_HEIGHT : FRAMES_EXPANDED_HEIGHT)
      when :gpu
        gpu_rows = @gpu_passes.size > 1 ? 2 : 1
        HEADER_ROW_HEIGHT + gpu_rows * SUB_ROW_HEIGHT + (gpu_rows - 1) * SUB_ROW_GAP + 4_f32
      else
        rows = {lane.max_depth, 1}.max
        HEADER_ROW_HEIGHT + rows * SUB_ROW_HEIGHT + (rows - 1) * SUB_ROW_GAP + 4_f32
      end
    end

    def total_height : Float32
      return RULER_HEIGHT + LANE_HEIGHT + LANE_GAP + 8_f32 if @lanes.empty?
      RULER_HEIGHT + @lanes.sum { |lane| lane_height(lane) + LANE_GAP } + 8_f32
    end

    # Place the selected flamegraph row just below a header's worth of
    # context. The scroll view clamps the offset at the last lane.
    def selection_offset : Float32
      y = RULER_HEIGHT + LANE_GAP
      @lanes.each do |lane|
        if lane.id == @selected_lane_id
          depth = @selected.try(&.depth) || 0
          return y + depth * (SUB_ROW_HEIGHT + SUB_ROW_GAP)
        end
        y += lane_height(lane) + LANE_GAP
      end
      0_f32
    end

    def hit_test(x : Float32, y : Float32) : TimelineSelection?
      @hits.reverse_each do |box|
        if x >= box.x && x <= box.x + box.width && y >= box.y && y <= box.y + box.height
          return box.selection
        end
      end
    end

    def hit_test_toggle(x : Float32, y : Float32) : String?
      @toggle_hits.reverse_each do |box|
        if x >= box.x && x <= box.x + box.width && y >= box.y && y <= box.y + box.height
          return box.lane_id
        end
      end
    end

    def hit_test_header(x : Float32, y : Float32) : String?
      @header_hits.reverse_each do |box|
        if x >= box.x && x <= box.x + box.width && y >= box.y && y <= box.y + box.height
          return box.lane_id
        end
      end
    end

    def hit_boxes : Array(HitRect)
      @hits
    end

    def lane_toggle_boxes : Array(LaneToggleHit)
      @toggle_hits
    end

    def lane_header_boxes : Array(LaneHeaderHit)
      @header_hits
    end

    def attach(entity : Garnet::Entity) : Nil
      entity << Garnet::UI::Bounds.new unless entity[Garnet::UI::Bounds]?
      entity << Garnet::UI::ContentPaint.new do |canvas, width, height|
        @last_width = width if width > 1_f32
        draw(canvas, width, height)
      end
      entity << Garnet::UI::WheelHandler.event do |wheel|
        scroll_timeline(entity, wheel)
      end
      interactive = entity[Garnet::UI::Interactive]? || Garnet::UI::Interactive.new.tap { |comp| entity << comp }
      state = interactive.state
      @interaction = state
      state.on(:pointer_down) { |event| handle_down(event) }
      state.on(:pointer_move) { |event| handle_move(event) }
      state.on(:pointer_up) { |event| handle_up(event) }
      state.on(:pointer_cancel) do |_event|
        @pointer_down = false
        @dragging = false
        @down_hit = nil
        @down_toggle_lane = nil
        @down_header_lane = nil
      end
    end

    private def scroll_timeline(entity, wheel) : Tuple(Float32, Float32)
      track_w = @last_width.clamp(40_f32, 10_000_f32)
      bounds_x = entity[Garnet::UI::Bounds]?.try(&.rect.try(&.x))
      local_x = bounds_x ? (wheel.x - bounds_x) : (@last_local_x || (@last_width * 0.5_f32))
      if wheel.delta_x.abs > wheel.delta_y.abs || wheel.modifiers.shift?
        delta = wheel.delta_x.abs > 0.01_f32 ? wheel.delta_x : wheel.delta_y
        pan_by((delta / track_w) * visible_duration_ms * 2.0)
        {wheel.delta_x, wheel.delta_y}
      elsif wheel.delta_y != 0_f32
        frac = (local_x / track_w).clamp(0.0, 1.0).to_f64
        factor = wheel.delta_y < 0 ? 1.35 : (1.0 / 1.35)
        set_zoom(@zoom * factor, frac)
        if factor < 1.0 && @zoom <= 1.001
          @on_zoom_reset.try &.call
        end
        {0_f32, wheel.delta_y}
      else
        {0_f32, 0_f32}
      end
    end

    def hover_tip : HoverTip?
      return unless @interaction.try(&.hovered?)
      span = @hovered || return
      if span.kind == :gpu && (pass_idx = span.pass_index)
        if pass = @gpu_passes.find { |item| item.index == pass_idx }
          total_gpu_ms = @gpu_passes.compact_map(&.gpu_ms).sum
          rows = GpuQueueCanvasState.build_gpu_tip_rows(pass, total_gpu_ms)
          sub = pass.gpu_ms.try { |duration| CanvasDraw.format_ms(duration) } || "GPU n/a"
          return HoverTip.new(
            key: "timeline-gpu:#{pass.index}:#{pass.name}",
            title: "GPU ##{pass.index + 1} #{pass.name}",
            accent: GpuQueueCanvasState.pass_color(pass.name),
            x: @hover_x,
            y: @hover_y,
            subtitle: sub,
            rows: rows,
          )
        end
      elsif span.kind == :frames
        has_img = @frame_thumbs.any? { |item| item.frame == span.runs.to_u32 && !item.texture.nil? }
        rows = [
          HoverRow.new(CanvasDraw::GREEN, "Frame", "##{span.runs}"),
          HoverRow.new(nil, "Duration", CanvasDraw.format_ms(span.milliseconds)),
          HoverRow.new(nil, "Snapshot", has_img ? "Captured (click)" : "Not captured", muted: !has_img),
        ]
        return HoverTip.new(
          key: "timeline-frame:#{span.runs}",
          title: span.name,
          accent: CanvasDraw::GREEN,
          x: @hover_x,
          y: @hover_y,
          subtitle: CanvasDraw.format_ms(span.milliseconds),
          rows: rows,
        )
      end

      cpu_hover_tip(span)
    end

    private def cpu_hover_tip(span) : HoverTip
      pct = (@span_ms > 0.0 ? (span.milliseconds / @span_ms * 100.0) : 0.0).clamp(0.0, 100.0).round(1)
      finish_ms = span.start_ms + span.milliseconds
      accent = context_accent(span.kind)
      rows = [
        HoverRow.new(accent, "Context", span.lane_name),
        HoverRow.new(CanvasDraw.phase_color(span.phase), "Phase", span.phase),
        HoverRow.new(nil, "CPU Time", "#{CanvasDraw.format_ms(span.milliseconds)} (#{pct}%)"),
        HoverRow.new(nil, "Range", "#{span.start_ms.round(2)} → #{finish_ms.round(2)} ms"),
      ]
      rows << HoverRow.new(nil, "Runs", "#{span.runs}×") if span.runs > 1
      if res = render_submit_note(span)
        rows << HoverRow.new(CanvasDraw::CYAN, "Submitted", res)
      end
      unless span.stack.empty?
        extra = span.stack.size > 1 ? " (+#{span.stack.size - 1})" : ""
        caller_txt = "#{span.stack[0]}#{extra}"
        caller_txt = "#{caller_txt[0, 35]}…" if caller_txt.size > 36
        rows << HoverRow.new(nil, "Caller", caller_txt)
      end
      HoverTip.new(
        key: "cpu:#{span.lane_id}:#{span.name}:#{span.start_ms.round(3)}",
        title: span.name,
        accent: accent,
        x: @hover_x,
        y: @hover_y,
        subtitle: CanvasDraw.format_ms(span.milliseconds),
        rows: rows,
      )
    end

    private def render_submit_note(span : TimelineSelection) : String?
      return unless span.kind == :render || span.name.starts_with?("render.")
      key = span.name.lchop("render.")
      pass = @passes.find { |item| item.name == key } || return
      parts = [] of String
      parts << "#{pass.draws} draws" if pass.draws > 0
      parts << "#{pass.instances} inst" if pass.instances > 0
      parts << "#{CanvasDraw.format_count(pass.triangles)} tris" if pass.triangles > 0
      return if parts.empty?
      parts.join(" · ")
    end

    def draw(canvas : Garnet::Graphics::Recorder, width : Float32, height : Float32) : Nil
      unless @interaction.try(&.hovered?)
        @hovered = nil
        @hovered_lane_id = nil
      end
      @hits.clear
      @toggle_hits.clear
      @header_hits.clear
      CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
      CanvasDraw.stroke_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BORDER)
      return if width <= 20_f32

      track_x = 1_f32
      track_w = width - 2_f32
      draw_ruler(canvas, track_x, track_w, height)
      cursor_y = RULER_HEIGHT + 2_f32
      @lanes.each_with_index do |lane, idx|
        lh = lane_height(lane)
        draw_lane(canvas, lane, idx, track_x, cursor_y, track_w, lh)
        cursor_y += lh + LANE_GAP
      end
      draw_markers(canvas, track_x, track_w, height)
      draw_timeline_scrollbar(canvas, track_x, track_w, height) if @zoom > 1.001
    end

    private def draw_timeline_scrollbar(canvas : Garnet::Graphics::Recorder, track_x : Float32,
                                        track_w : Float32, height : Float32) : Nil
      bar_h = 6_f32
      bar_y = height - bar_h - 2_f32
      CanvasDraw.fill_rect(canvas, track_x, bar_y, track_w, bar_h, CanvasDraw::BG_LANE)
      total = {@span_ms, 0.001}.max
      thumb_w = ((visible_duration_ms / total) * track_w).to_f32.clamp(18_f32, track_w)
      thumb_x = track_x + ((@pan_ms / total) * track_w).to_f32
      CanvasDraw.fill_rect(canvas, thumb_x.clamp(track_x, track_x + track_w - thumb_w), bar_y + 1_f32,
        thumb_w, bar_h - 2_f32, CanvasDraw::AMBER)
    end

    private def handle_down(event : Garnet::UI::Event) : Nil
      pos = event.local_position || return
      x, y = pos
      @pointer_down = true
      @dragging = false
      @down_toggle_lane = hit_test_toggle(x, y)
      @down_header_lane = @down_toggle_lane ? nil : hit_test_header(x, y)
      @down_hit = (@down_toggle_lane || @down_header_lane) ? nil : hit_test(x, y)
      @drag_start_x = x
      @drag_start_pan = @pan_ms
    end

    private def handle_move(event : Garnet::UI::Event) : Nil
      @hover_x = event.x
      @hover_y = event.y
      pos = event.local_position || return
      x, y = pos
      @last_local_x = x
      if @pointer_down && @zoom > 1.0 && @down_toggle_lane.nil? && @down_header_lane.nil?
        dx = x - @drag_start_x
        if @dragging || dx.abs > 4_f32
          @dragging = true
          track_w = (@last_width - LABEL_GUTTER).clamp(40_f32, @last_width)
          delta_ms = -(dx / track_w) * visible_duration_ms
          max_pan = (@span_ms - visible_duration_ms).clamp(0.0, @span_ms)
          @pan_ms = (@drag_start_pan + delta_ms).clamp(0.0, max_pan)
          @on_view_changed.try &.call
          return
        end
      end
      @hovered_lane_id = hit_test_header(x, y) || hit_test_toggle(x, y)
      @hovered = hit_test(x, y)
    end

    private def handle_up(event : Garnet::UI::Event) : Nil
      toggle_lane_id = @down_toggle_lane
      header_lane_id = @down_header_lane
      hit = @down_hit
      was_drag = @dragging
      was_down = @pointer_down
      @pointer_down = false
      @dragging = false
      @down_hit = nil
      @down_toggle_lane = nil
      @down_header_lane = nil
      return if !was_down || was_drag

      if toggled_id = toggle_lane_id
        event.defer do
          toggle_lane(toggled_id)
          @on_toggle_lane.try &.call(toggled_id)
        end
        return
      end

      if header_id = header_lane_id
        event.defer do
          next_selected = @selected_lane_id == header_id ? nil : header_id
          @selected_lane_id = next_selected
          @on_select_lane.try &.call(next_selected)
        end
        return
      end

      return unless hit
      event.defer do
        if hit.kind == :gpu && (pass_idx = hit.pass_index)
          @selected_gpu_pass_index = pass_idx
          @selected = hit
          @on_select_gpu_pass.try &.call(pass_idx)
        elsif hit.kind == :frames
          @on_select_frame.try &.call(hit.runs.to_u32)
        else
          @selected = hit
          @on_select.try &.call(hit)
        end
      end
    end

    private def draw_ruler(canvas : Garnet::Graphics::Recorder, track_x : Float32, track_w : Float32, height : Float32) : Nil
      CanvasDraw.fill_rect(canvas, 1_f32, 1_f32, track_w, RULER_HEIGHT - 1_f32, CanvasDraw::BG_LANE)
      CanvasDraw.fill_rect(canvas, 1_f32, RULER_HEIGHT - 1_f32, track_w, 1_f32, CanvasDraw::BORDER)
      ticks = 10
      vis_start = @pan_ms
      vis_dur = visible_duration_ms
      (0...ticks).each do |step|
        gx = track_x + (track_w * step / ticks.to_f32)
        CanvasDraw.fill_rect(canvas, gx, RULER_HEIGHT - 6_f32, 1_f32, height - RULER_HEIGHT + 6_f32, CanvasDraw::GRID_LINE)
        tick_ms = vis_start + vis_dur * step / ticks.to_f64
        tick_text = microsecond_scale? ? "#{(tick_ms * 1000.0).round(0).to_i} us" : "#{tick_ms.round(1)} ms"
        CanvasDraw.draw_text(canvas, @font, tick_text, gx + 4_f32, 3_f32, (track_w / ticks) - 8_f32, size: 9.5_f32, color: CanvasDraw::MUTED)
      end
    end

    private def draw_lane(canvas : Garnet::Graphics::Recorder, lane : RenderedLane, idx : Int32,
                          track_x : Float32, y : Float32, track_w : Float32, lh : Float32) : Nil
      collapsed = lane_collapsed?(lane.id)
      selected_track = @selected_lane_id == lane.id
      hovered_track = @hovered_lane_id == lane.id

      bg = idx.even? ? CanvasDraw::BG_LANE : CanvasDraw::BG_LANE_ALT
      CanvasDraw.fill_rect(canvas, track_x, y, track_w, lh, bg)
      if selected_track
        CanvasDraw.fill_rect(canvas, track_x, y, track_w, lh, Garnet::Color.srgb(0.24_f32, 0.45_f32, 0.78_f32, 0.10_f32))
      end

      accent = selected_track ? SELECTED_LANE_BORDER : context_accent(lane.kind)
      total_ms = lane_total_ms(lane)
      dur_str = total_ms > 0.001 ? format_span_duration(total_ms) : nil

      if collapsed
        draw_compact_lane(canvas, lane, track_x, y, track_w, lh, selected_track, hovered_track, accent, dur_str)
      else
        # Chrome DevTools expanded row: full-width header band on top, and
        # full-width stacked flamegraph rows starting at the very left edge below.
        hdr_h = HEADER_ROW_HEIGHT
        hdr_bg = if selected_track
                   SELECTED_LANE_BG
                 elsif hovered_track
                   HOVER_LANE_BG
                 else
                   Garnet::Color.srgb(0.14_f32, 0.16_f32, 0.20_f32)
                 end
        CanvasDraw.fill_rect(canvas, track_x, y, track_w, hdr_h, hdr_bg)
        CanvasDraw.fill_rect(canvas, track_x, y, 3_f32, lh, accent)
        CanvasDraw.fill_rect(canvas, track_x, y + hdr_h - 1_f32, track_w, 1_f32, CanvasDraw::GRID_LINE)
        if selected_track
          CanvasDraw.fill_rect(canvas, track_x, y, track_w, 1.5_f32, SELECTED_LANE_BORDER)
          CanvasDraw.fill_rect(canvas, track_x, y + lh - 1.5_f32, track_w, 1.5_f32, SELECTED_LANE_BORDER)
        end

        draw_disclosure_chevron(canvas, track_x + 11_f32, y + hdr_h * 0.5_f32, false,
          selected_track ? CanvasDraw::FG : CanvasDraw::MUTED)
        title = dur_str ? "#{lane.label}   #{dur_str}" : lane.label
        CanvasDraw.draw_text(canvas, @font, title, track_x + 22_f32, y + 4_f32, track_w - 30_f32, size: 10.5_f32, color: CanvasDraw::FG)
        @toggle_hits << LaneToggleHit.new(track_x, y, CHEVRON_WIDTH, hdr_h, lane.id)
        @header_hits << LaneHeaderHit.new(track_x + CHEVRON_WIDTH, y, track_w - CHEVRON_WIDTH, hdr_h, lane.id)

        content_y = y + hdr_h
        content_h = (lh - hdr_h).clamp(16_f32, lh)
        if note = lane.unavailable_note
          CanvasDraw.fill_rect(canvas, track_x + 4_f32, content_y + 3_f32, track_w - 8_f32, content_h - 6_f32, CanvasDraw::DIM_NA)
          CanvasDraw.draw_text(canvas, @font, note, track_x + 10_f32, content_y + 5_f32, track_w - 20_f32, size: 10.5_f32, color: CanvasDraw::MUTED)
        else
          draw_lane_content(canvas, lane, track_x, content_y, track_w, content_h, collapsed: false)
        end
      end
    end

    private def draw_compact_lane(canvas, lane, track_x, y, track_w, lh, selected_track, hovered_track, accent, dur_str) : Nil
      # Chrome DevTools collapsed row: full-width flattened multi-color strip
      # starts at the left edge, with a translucent floating title pill on top.
      if note = lane.unavailable_note
        CanvasDraw.fill_rect(canvas, track_x + 2_f32, y + 4_f32, track_w - 4_f32, lh - 8_f32, CanvasDraw::DIM_NA)
        CanvasDraw.draw_text(canvas, @font, note, track_x + 196_f32, y + 5_f32, track_w - 204_f32, size: 10_f32, color: CanvasDraw::MUTED)
      else
        draw_lane_content(canvas, lane, track_x, y, track_w, lh, collapsed: true)
      end

      pill_w = {194_f32, track_w * 0.45_f32}.min
      pill_bg = if selected_track
                  SELECTED_LANE_BG
                elsif hovered_track
                  HOVER_LANE_BG
                else
                  LABEL_PILL_BG
                end
      CanvasDraw.fill_rect(canvas, track_x, y, pill_w, lh, pill_bg)
      CanvasDraw.fill_rect(canvas, track_x, y, 3_f32, lh, accent)
      if selected_track
        CanvasDraw.fill_rect(canvas, track_x, y, track_w, 1.5_f32, SELECTED_LANE_BORDER)
        CanvasDraw.fill_rect(canvas, track_x, y + lh - 1.5_f32, track_w, 1.5_f32, SELECTED_LANE_BORDER)
      end

      draw_disclosure_chevron(canvas, track_x + 11_f32, y + lh * 0.5_f32, true,
        selected_track ? CanvasDraw::FG : CanvasDraw::MUTED)
      label_w = dur_str ? pill_w - 82_f32 : pill_w - 28_f32
      CanvasDraw.draw_text(canvas, @font, lane.label, track_x + 22_f32, y + 5_f32, label_w, size: 10.5_f32, color: CanvasDraw::FG)
      if d = dur_str
        CanvasDraw.draw_text(canvas, @font, d, track_x + pill_w - 56_f32, y + 5_f32, 52_f32,
          size: 9.5_f32, color: selected_track ? CanvasDraw::FG : CanvasDraw::MUTED)
      end
      @toggle_hits << LaneToggleHit.new(track_x, y, CHEVRON_WIDTH, lh, lane.id)
      @header_hits << LaneHeaderHit.new(track_x + CHEVRON_WIDTH, y, pill_w - CHEVRON_WIDTH, lh, lane.id)
    end

    private def draw_lane_content(
      canvas : Garnet::Graphics::Recorder,
      lane : RenderedLane,
      track_x : Float32,
      y : Float32,
      track_w : Float32,
      lh : Float32,
      *,
      collapsed : Bool,
    ) : Nil
      case lane.kind
      when :frames
        draw_frames_lane(canvas, lane, track_x, y, track_w, lh, collapsed)
      when :gpu
        draw_gpu_lane(canvas, lane, track_x, y, track_w, lh, collapsed)
      else
        vis_start = @pan_ms
        vis_dur = visible_duration_ms
        if collapsed
          draw_collapsed_lane_spans(canvas, lane, track_x, y, track_w, lh, vis_start, vis_dur)
        else
          lane.spans.each do |span|
            draw_span_bar(canvas, lane, span, track_x, y, track_w, vis_start, vis_dur)
          end
        end
      end
    end

    private def lane_total_ms(lane : RenderedLane) : Float64
      case lane.kind
      when :phase  then 0.0
      when :frames then @frame_thumbs.first?.try(&.duration_ms) || 0.0
      when :gpu    then @gpu_passes.compact_map(&.gpu_ms).sum
      else
        non_group = lane.spans.reject(&.group)
        min_depth = non_group.min_of?(&.depth) || 0
        non_group.select(&.depth.==(min_depth)).sum(&.milliseconds)
      end
    end

    private def draw_disclosure_chevron(canvas : Garnet::Graphics::Recorder, cx : Float32, cy : Float32,
                                        collapsed : Bool, color : Garnet::Color) : Nil
      Garnet::UI::Charts::PaintHelpers.draw_chevron(canvas, cx, cy, collapsed, color)
    end

    # Renders the `Frames` track: filmstrip thumbnails when expanded and
    # captured screenshots exist, or compact frame duration tiles otherwise.
    private def draw_frames_lane(canvas : Garnet::Graphics::Recorder, lane : RenderedLane,
                                 track_x : Float32, y : Float32, track_w : Float32, lh : Float32,
                                 collapsed : Bool) : Nil
      if @frame_thumbs.empty?
        CanvasDraw.draw_text(canvas, @font, "Enable 'Frames' in sidebar before recording to capture frame filmstrip",
          track_x + 8_f32, y + 5_f32, track_w - 16_f32, size: 10_f32, color: CanvasDraw::MUTED)
        return
      end

      count = @frame_thumbs.size
      tile_w = (track_w / count.to_f32).clamp(24_f32, track_w)
      cursor_x = track_x
      @frame_thumbs.each do |item|
        w = {tile_w - 2_f32, track_x + track_w - cursor_x}.min
        break if w <= 4_f32
        bar_y = y + 3_f32
        bar_h = lh - 6_f32
        active = @active_frame_index == item.frame
        fill = if item.duration_ms > @budget_ms * 1.5
                 Garnet::Color.srgb(0.42_f32, 0.18_f32, 0.20_f32)
               elsif item.duration_ms > @budget_ms
                 Garnet::Color.srgb(0.42_f32, 0.30_f32, 0.14_f32)
               else
                 Garnet::Color.srgb(0.18_f32, 0.25_f32, 0.22_f32)
               end
        CanvasDraw.fill_rect(canvas, cursor_x, bar_y, w, bar_h, fill)

        draw_frame_thumbnail(canvas, item, cursor_x, bar_y, w, bar_h, collapsed)

        edge = active ? CanvasDraw::GOLD : CanvasDraw::BORDER
        CanvasDraw.stroke_rect(canvas, cursor_x, bar_y, w, bar_h, edge, active ? 1.5_f32 : 1_f32)
        sel = TimelineSelection.new(:frames, lane.id, lane.label, "Frame ##{item.frame}", "frame",
          item.start_ms, item.duration_ms, item.frame.to_i32)
        @hits << HitRect.new(cursor_x, bar_y, w, bar_h, sel)
        cursor_x += tile_w
      end
    end

    private def frame_aspect(tex) : Float32
      tex.width > 0 && tex.height > 0 ? tex.width.to_f32 / tex.height.to_f32 : (16_f32 / 9_f32)
    end

    private def draw_frame_thumbnail(canvas, item, cursor_x, bar_y, w, bar_h, collapsed) : Nil
      if !collapsed && (tex = item.texture) && bar_h >= 36_f32 && w >= 40_f32
        aspect = frame_aspect(tex)
        img_h = bar_h - 14_f32
        img_w = {w - 6_f32, img_h * aspect}.min
        ix = cursor_x + (w - img_w) * 0.5_f32
        iy = bar_y + 2_f32
        canvas.save do
          canvas.translate(ix, iy)
          canvas.draw_image(Garnet::Graphics::TextureRegion.new(tex), img_w, img_h)
        end
        CanvasDraw.draw_text(canvas, @font, "##{item.frame} · #{item.duration_ms.round(1)}ms",
          cursor_x + 4_f32, bar_y + bar_h - 12_f32, w - 8_f32, size: 9_f32, color: CanvasDraw::FG)
      elsif !collapsed && bar_h >= 34_f32 && w >= 44_f32
        fps = item.duration_ms > 0.01 ? (1000.0 / item.duration_ms).round(0).to_i : 0
        CanvasDraw.draw_text(canvas, @font, "Frame ##{item.frame}",
          cursor_x + 5_f32, bar_y + 3_f32, w - 10_f32, size: 9.5_f32, color: CanvasDraw::FG)
        CanvasDraw.draw_text(canvas, @font, "#{item.duration_ms.round(1)} ms · #{fps} fps",
          cursor_x + 5_f32, bar_y + 17_f32, w - 10_f32, size: 9_f32, color: CanvasDraw::MUTED)
        ratio = (item.duration_ms / (@budget_ms * 2.0)).clamp(0.06, 1.0).to_f32
        bar_col = item.duration_ms > @budget_ms * 1.5 ? CanvasDraw::RED : (item.duration_ms > @budget_ms ? CanvasDraw::AMBER : CanvasDraw::GREEN)
        CanvasDraw.fill_rect(canvas, cursor_x + 4_f32, bar_y + bar_h - 6_f32, (w - 8_f32) * ratio, 3_f32, bar_col)
      elsif w >= 48_f32
        CanvasDraw.draw_text(canvas, @font, "##{item.frame}  #{item.duration_ms.round(1)} ms",
          cursor_x + 5_f32, bar_y + 3_f32, w - 10_f32, size: 9.5_f32, color: CanvasDraw::FG)
      end
    end

    # Renders the collapsible `GPU` execution context directly on the shared
    # wall-clock timeline axis: plots each pass at its real calibrated
    # `gpu_start_ms` when recorded (v5+ captures), or anchored sequentially at
    # `gpu_fallback_start_ms` (e.g. `render.frame` start) for older v1–4 dumps.
    # Flattens into a single-row multi-colored strip when collapsed, and expands
    # into a 2-row stacked pipeline flamegraph (Stage Groups -> Individual Passes).
    private def draw_gpu_lane(canvas : Garnet::Graphics::Recorder, lane : RenderedLane,
                              track_x : Float32, y : Float32, track_w : Float32, lh : Float32,
                              collapsed : Bool) : Nil
      if @gpu_passes.empty?
        CanvasDraw.draw_text(canvas, @font, "No GPU passes recorded in this scope",
          track_x + 8_f32, y + 5_f32, track_w - 16_f32, size: 10_f32, color: CanvasDraw::MUTED)
        return
      end

      vis_start = @pan_ms
      vis_dur = visible_duration_ms
      two_row = !collapsed && @gpu_passes.size > 1 && lh >= (2 * SUB_ROW_HEIGHT + SUB_ROW_GAP)
      group_y = y + 2_f32
      group_h = SUB_ROW_HEIGHT
      bar_y = two_row ? (y + 2_f32 + SUB_ROW_HEIGHT + SUB_ROW_GAP) : (y + 3_f32)
      bar_h = two_row ? SUB_ROW_HEIGHT : (lh - 6_f32)

      pass_rects = gpu_pass_rects(track_x, track_w, vis_start, vis_dur)

      if two_row
        draw_gpu_stage_groups(canvas, lane, pass_rects, group_y, group_h, track_x + track_w)
      end

      pass_rects.each do |(pass, sx, seg_w, start_ms, dur_ms)|
        fill = GpuQueueCanvasState.pass_color(pass.name)
        CanvasDraw.fill_rect(canvas, sx, bar_y, seg_w, bar_h, fill)
        CanvasDraw.stroke_rect(canvas, sx, bar_y, seg_w, bar_h, SPAN_EDGE_DARK, 1_f32) unless collapsed

        draw_gpu_pass_label(canvas, pass, sx, seg_w, bar_y, collapsed)

        sel = TimelineSelection.new(:gpu, lane.id, lane.label, pass.name, "gpu", start_ms, dur_ms, 1, pass.index, two_row ? 1 : 0)
        if @selected_gpu_pass_index == pass.index
          CanvasDraw.stroke_rect(canvas, sx, bar_y, seg_w, bar_h, CanvasDraw::GOLD, 2_f32)
        elsif @hovered == sel
          CanvasDraw.stroke_rect(canvas, sx, bar_y, seg_w, bar_h, CanvasDraw::SELECT_EDGE, 1_f32)
        end
        @hits << HitRect.new(sx, bar_y, seg_w, bar_h, sel)
      end
    end

    private def draw_gpu_pass_label(canvas, pass, sx, seg_w, bar_y, collapsed) : Nil
      if !collapsed && seg_w >= 44_f32
        metric = if gpu_ms = pass.gpu_ms
                   format_span_duration(gpu_ms)
                 else
                   "#{pass.draws}d"
                 end
        text = seg_w >= 110_f32 ? "#{pass.name}  #{metric}" : pass.name
        CanvasDraw.draw_text(canvas, @font, text, sx + 5_f32, bar_y + 3_f32, seg_w - 10_f32,
          size: 10_f32, color: CanvasDraw::SPAN_TEXT)
      end
    end

    private def gpu_pass_rects(track_x, track_w, vis_start, vis_dur)
      pass_rects = Array(Tuple(GpuPassItem, Float32, Float32, Float64, Float64)).new(@gpu_passes.size)
      fallback_cursor = @gpu_fallback_start_ms
      @gpu_passes.each do |pass|
        dur_ms = pass.gpu_ms || pass.cpu_ms
        next if dur_ms <= 0.0
        start_ms = if gs = pass.gpu_start_ms
                     gs
                   else
                     s = fallback_cursor
                     fallback_cursor += dur_ms
                     s
                   end
        end_ms = start_ms + dur_ms
        next if end_ms < vis_start || start_ms > vis_start + vis_dur

        rel_start = ((start_ms - vis_start) / vis_dur).clamp(0.0, 1.0)
        rel_end = ((end_ms - vis_start) / vis_dur).clamp(0.0, 1.0)
        sx = track_x + (rel_start * track_w).to_f32
        remain = track_x + track_w - sx
        next if remain <= 0.5_f32
        raw_w = ((rel_end - rel_start) * track_w).to_f32
        seg_w = (raw_w > 3_f32 ? raw_w - 1_f32 : {raw_w, 2_f32}.max).clamp(0.5_f32, remain)
        pass_rects << {pass, sx, seg_w, start_ms, dur_ms}
      end
      pass_rects
    end

    private def draw_gpu_stage_groups(
      canvas : Garnet::Graphics::Recorder,
      lane : RenderedLane,
      pass_rects : Array(Tuple(GpuPassItem, Float32, Float32, Float64, Float64)),
      gy : Float32,
      gh : Float32,
      max_x : Float32,
    ) : Nil
      idx = 0
      while idx < pass_rects.size
        first_pass, start_x, first_w, start_ms, first_dur = pass_rects[idx]
        stage = gpu_stage_group_name(first_pass.name)
        end_x = start_x + first_w
        total_dur = first_dur
        count = 1
        j = idx + 1
        while j < pass_rects.size && gpu_stage_group_name(pass_rects[j][0].name) == stage
          _p_item, px, pw, _pstart, pdur = pass_rects[j]
          end_x = {end_x, px + pw}.max
          total_dur += pdur
          count += 1
          j += 1
        end
        remain = max_x - start_x
        if remain > 0.5_f32
          gw = ({end_x - start_x, 3_f32}.max).clamp(0.5_f32, remain)
          base = GpuQueueCanvasState.pass_color(first_pass.name)
          fill = Garnet::Color.new(base.red, base.green, base.blue, 0.55_f32)
          CanvasDraw.fill_rect(canvas, start_x, gy, gw, gh, fill)
          CanvasDraw.stroke_rect(canvas, start_x, gy, gw, gh, SPAN_EDGE_DARK, 1_f32)
          if gw >= 42_f32
            label = count > 1 ? "#{stage} (#{count}×)" : stage
            text = gw >= 110_f32 ? "#{label}  #{format_span_duration(total_dur)}" : label
            CanvasDraw.draw_text(canvas, @font, text, start_x + 5_f32, gy + 3_f32, gw - 10_f32,
              size: 10_f32, color: CanvasDraw::FG)
          end
          sel = TimelineSelection.new(:gpu, lane.id, lane.label, first_pass.name, "gpu", start_ms, total_dur, count, first_pass.index, 0, group: true)
          @hits << HitRect.new(start_x, gy, gw, gh, sel)
        end
        idx = j
      end
    end

    private def gpu_stage_group_name(pass_name : String) : String
      if dot = pass_name.index('.')
        pass_name[0...dot]
      else
        pass_name
      end
    end

    private def gpu_pass_weight(pass : GpuPassItem, has_gpu_timers : Bool) : Float64
      has_gpu_timers ? (pass.gpu_ms || 0.0) : {pass.draws.to_f64, pass.cpu_ms, 1.0}.max
    end

    # Chrome DevTools-style collapsed execution context: flattens the entire
    # flamegraph stack onto a single compact horizontal bar so leaf activity
    # colors paint cleanly on top of enclosing parents without taking vertical space.
    private def draw_collapsed_lane_spans(canvas : Garnet::Graphics::Recorder, lane : RenderedLane,
                                          track_x : Float32, y : Float32, track_w : Float32, lh : Float32,
                                          vis_start : Float64, vis_dur : Float64) : Nil
      sy = y + 3_f32
      sh = lh - 6_f32
      ordered = lane.spans.reject(&.group).sort_by! { |span| {span.depth, span.start_ms} }
      ordered.each do |span|
        span_end = span.start_ms + span.milliseconds
        next if span_end < vis_start || span.start_ms > vis_start + vis_dur
        rel_start = ((span.start_ms - vis_start) / vis_dur).clamp(0.0, 1.0)
        rel_end = ((span_end - vis_start) / vis_dur).clamp(0.0, 1.0)
        sx = track_x + (rel_start * track_w).to_f32
        remain = track_x + track_w - sx
        next if remain <= 0.5_f32
        raw_w = ((rel_end - rel_start) * track_w).to_f32
        sw = ({raw_w, 2_f32}.max).clamp(0.5_f32, remain)
        hot = lane.kind != :phase && lane.kind != :gc && span.milliseconds >= @budget_ms * 0.25
        color = span_fill_color(lane, span, hot)
        CanvasDraw.fill_rect(canvas, sx, sy, sw, sh, color)
        if @selected == span
          CanvasDraw.stroke_rect(canvas, sx, sy, sw, sh, CanvasDraw::GOLD, 1.5_f32)
        elsif @hovered == span
          CanvasDraw.stroke_rect(canvas, sx, sy, sw, sh, CanvasDraw::SELECT_EDGE, 1_f32)
        end
        @hits << HitRect.new(sx, sy, sw, sh, span)
      end
    end

    private def context_accent(kind : Symbol) : Garnet::Color
      case kind
      when :gc     then CanvasDraw::MAGENTA
      when :render then CanvasDraw::CYAN
      when :gpu    then CanvasDraw::ORANGE
      when :frames then CanvasDraw::GREEN
      when :editor then CanvasDraw::AMBER
      when :worker then CanvasDraw::PURPLE
      when :custom then CanvasDraw::GREEN
      when :phase  then CanvasDraw::BORDER
      else              CanvasDraw::BLUE
      end
    end

    private def draw_span_bar(canvas : Garnet::Graphics::Recorder, lane : RenderedLane, span : TimelineSelection,
                              track_x : Float32, y : Float32, track_w : Float32,
                              vis_start : Float64, vis_dur : Float64) : Nil
      span_end = span.start_ms + span.milliseconds
      return if span_end < vis_start || span.start_ms > vis_start + vis_dur
      rel_start = ((span.start_ms - vis_start) / vis_dur).clamp(0.0, 1.0)
      rel_end = ((span_end - vis_start) / vis_dur).clamp(0.0, 1.0)
      sx = track_x + (rel_start * track_w).to_f32
      remain = track_x + track_w - sx
      return if remain <= 0.5_f32
      raw_w = ((rel_end - rel_start) * track_w).to_f32
      sw = (raw_w > 4_f32 ? raw_w - 1_f32 : {raw_w, 3_f32}.max).clamp(0.5_f32, remain)
      sy = y + 2_f32 + span.depth * (SUB_ROW_HEIGHT + SUB_ROW_GAP)
      sh = lane.max_depth > 1 ? SUB_ROW_HEIGHT : (LANE_HEIGHT - 4_f32)

      draw_span_fill(canvas, lane, span, sx, sy, sw, sh)
      draw_span_label(canvas, span, sx, sy, sw)
      if @selected == span
        CanvasDraw.stroke_rect(canvas, sx, sy, sw, sh, CanvasDraw::GOLD, 2_f32)
      elsif @hovered == span
        CanvasDraw.stroke_rect(canvas, sx, sy, sw, sh, CanvasDraw::SELECT_EDGE, 1_f32)
      end
      @hits << HitRect.new(sx, sy, sw, sh, span)
    end

    private def draw_span_fill(canvas, lane, span, sx, sy, sw, sh) : Nil
      hot = lane.kind != :phase && lane.kind != :gc && span.milliseconds >= @budget_ms * 0.25
      color = span_fill_color(lane, span, hot)
      faded = !@hovered.nil? && @hovered != span && @selected != span
      color = color.with_alpha(color.alpha * 0.32_f32) if faded
      CanvasDraw.fill_rect(canvas, sx, sy, sw, sh, color)
      CanvasDraw.stroke_rect(canvas, sx, sy, sw, sh, SPAN_EDGE_DARK, 1_f32)
      if hot
        CanvasDraw.fill_rect(canvas, sx, sy, sw, 2_f32, CanvasDraw::RED)
      end
    end

    private def span_fill_color(lane : RenderedLane, span : TimelineSelection, hot : Bool) : Garnet::Color
      if span.group
        base = lane.kind == :render ? CanvasDraw::CYAN : CanvasDraw.phase_color(span.phase)
        return Garnet::Color.new(base.red, base.green, base.blue, 0.50_f32)
      end
      return CanvasDraw::MAGENTA if lane.kind == :gc
      return CanvasDraw::AMBER if hot && span.milliseconds < @budget_ms * 0.5
      return CanvasDraw::RED if hot
      return CanvasDraw::CYAN if lane.kind == :render
      return CanvasDraw::AMBER if lane.kind == :editor
      CanvasDraw.phase_color(span.phase)
    end

    private def draw_span_label(canvas : Garnet::Graphics::Recorder, span : TimelineSelection,
                                sx : Float32, sy : Float32, sw : Float32) : Nil
      return if sw < 42_f32
      text = if sw >= 110_f32
               "#{span.name}  #{format_span_duration(span.milliseconds)}"
             else
               span.name
             end
      text_col = span.group ? CanvasDraw::FG : CanvasDraw::SPAN_TEXT
      CanvasDraw.draw_text(canvas, @font, text, sx + 5_f32, sy + 3_f32, sw - 10_f32, size: 10_f32, color: text_col)
    end

    private def format_span_duration(ms : Float64) : String
      ms < 0.1 ? "#{(ms * 1000.0).round(0).to_i} us" : "#{ms.round(2)} ms"
    end

    private def draw_markers(canvas : Garnet::Graphics::Recorder, track_x : Float32, track_w : Float32, height : Float32) : Nil
      vis_start = @pan_ms
      vis_dur = visible_duration_ms
      @markers.each do |marker|
        next if marker.start_ms < vis_start || marker.start_ms > vis_start + vis_dur
        mx = track_x + (((marker.start_ms - vis_start) / vis_dur) * track_w).to_f32
        CanvasDraw.fill_rect(canvas, mx, RULER_HEIGHT, 1.5_f32, height - RULER_HEIGHT, CanvasDraw::GOLD)
      end
    end
  end

  # Dedicated asynchronous GPU pass queue bar rendered inside the separate GPU
  # Execution panel. Displays GPU passes in submission order on their own
  # GPU-duration axis (or proportional draw-load axis when hardware GPU timer
  # queries were unavailable), completely decoupled from CPU wall-clock time.
  class GpuQueueCanvasState
    HEADER_HEIGHT = 16_f32
    BAR_HEIGHT    = 24_f32
    TOTAL_HEIGHT  = 46_f32

    GPU_SHADOW_COLOR = Garnet::Color.srgb(0.84_f32, 0.50_f32, 0.34_f32)
    GPU_OPAQUE_COLOR = CanvasDraw::ORANGE
    GPU_TRANS_COLOR  = Garnet::Color.srgb(0.93_f32, 0.67_f32, 0.30_f32)
    GPU_POST_COLOR   = Garnet::Color.srgb(0.86_f32, 0.40_f32, 0.34_f32)

    property passes = [] of GpuPassItem
    property selected_index : Int32? = nil
    property hovered_index : Int32? = nil
    property font : Garnet::Text::FontFamily? = nil
    property on_select : Proc(Int32, Nil)? = nil

    @hits = [] of GpuHitRect
    @interaction : Garnet::UI::Interaction? = nil
    @hover_x : Float32 = 0_f32
    @hover_y : Float32 = 0_f32

    def attach(entity : Garnet::Entity) : Nil
      entity << Garnet::UI::ContentPaint.new { |canvas, width, height| draw(canvas, width, height) }
      interactive = entity[Garnet::UI::Interactive]? || Garnet::UI::Interactive.new.tap { |comp| entity << comp }
      state = interactive.state
      @interaction = state
      state.on(:pointer_down) { |event| handle_down(event) }
      state.on(:pointer_move) { |event| handle_move(event) }
    end

    def hover_tip : HoverTip?
      return unless @interaction.try(&.hovered?)
      idx = @hovered_index || return
      pass = @passes.find { |item| item.index == idx } || return
      total_gpu_ms = @passes.compact_map(&.gpu_ms).sum
      rows = GpuQueueCanvasState.build_gpu_tip_rows(pass, total_gpu_ms)
      sub = pass.gpu_ms.try { |duration| CanvasDraw.format_ms(duration) } || "GPU n/a"
      HoverTip.new(
        key: "gpu:#{pass.index}:#{pass.name}",
        title: "##{pass.index + 1} #{pass.name}",
        accent: GpuQueueCanvasState.pass_color(pass.name),
        x: @hover_x,
        y: @hover_y,
        subtitle: sub,
        rows: rows,
      )
    end

    def self.build_gpu_tip_rows(pass : GpuPassItem, total_gpu_ms : Float64) : Array(HoverRow)
      rows = [] of HoverRow
      pass_col = pass_color(pass.name)
      if gpu_ms = pass.gpu_ms
        pct = total_gpu_ms > 0.0 ? (gpu_ms / total_gpu_ms * 100.0).clamp(0.0, 100.0).round(1) : 0.0
        rows << HoverRow.new(pass_col, "GPU Time", "#{CanvasDraw.format_ms(gpu_ms)} (#{pct}%)")
      else
        rows << HoverRow.new(pass_col, "GPU Time", "n/a", muted: true)
      end
      rows << HoverRow.new(CanvasDraw::BLUE, "CPU Submit", pass.cpu_ms > 0.0 ? CanvasDraw.format_ms(pass.cpu_ms) : "—", muted: pass.cpu_ms <= 0.0)

      geo = [] of String
      geo << "#{pass.draws} draws" if pass.draws > 0
      geo << "#{pass.instances} inst" if pass.instances > 0
      geo << "#{CanvasDraw.format_count(pass.triangles)} tris" if pass.triangles > 0
      rows << HoverRow.new(nil, "Geometry", geo.join(" · ")) unless geo.empty?

      if dump = pass.dump
        append_dump_tip_rows(rows, dump)
      end
      rows
    end

    private def self.append_dump_tip_rows(rows : Array(HoverRow), dump : Garnet::Graphics::RenderPassDump) : Nil
      if dump.width > 0 && dump.height > 0
        msaa = dump.msaa > 1 ? " #{dump.msaa}×" : ""
        rows << HoverRow.new(nil, "Target", "#{dump.width}×#{dump.height}#{msaa} #{dump.format}")
      end
      if (vtx = dump.vertex_gpu_milliseconds) && (frag = dump.fragment_gpu_milliseconds)
        rows << HoverRow.new(nil, "Vtx / Frag", "#{CanvasDraw.format_ms(vtx)} / #{CanvasDraw.format_ms(frag)}")
      end
      if (od = dump.overdraw) && od > 0.05
        rows << HoverRow.new(nil, "Overdraw", "#{od}×")
      end
      if top = dump.materials.first?
        rows << HoverRow.new(nil, "Top Shader", "#{top.name} (#{top.draws}d, #{CanvasDraw.format_count(top.triangles)}t)")
      end
    end

    def hit_test(x : Float32, y : Float32) : Int32?
      @hits.reverse_each do |box|
        if x >= box.x && x <= box.x + box.width && y >= box.y && y <= box.y + box.height
          return box.index
        end
      end
    end

    def draw(canvas : Garnet::Graphics::Recorder, width : Float32, height : Float32) : Nil
      @hovered_index = nil unless @interaction.try(&.hovered?)
      @hits.clear
      CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
      CanvasDraw.stroke_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BORDER)
      CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, 3_f32, height, CanvasDraw::ORANGE)
      return if width <= 16_f32 || height <= 16_f32

      if @passes.empty?
        CanvasDraw.draw_text(canvas, @font, "No GPU passes recorded for this frame.", 10_f32, height * 0.35_f32, width - 20_f32,
          size: 10.5_f32, color: CanvasDraw::MUTED)
        return
      end

      has_gpu_timers = @passes.any? { |pass| (ms = pass.gpu_ms) && ms > 0.0 }
      total_weight = compute_total_weight(has_gpu_timers)
      draw_queue_header(canvas, width, has_gpu_timers, total_weight)
      draw_pass_segments(canvas, width, has_gpu_timers, total_weight)
    end

    SHADOW_KEYWORDS = {"shadow", "depth", "zpre"}
    POST_KEYWORDS   = {"post", "bloom", "ssao", "edge", "tone", "ui"}
    TRANS_KEYWORDS  = {"water", "trans", "sky", "particle"}

    def self.pass_color(name : String) : Garnet::Color
      lower = name.downcase
      return GPU_SHADOW_COLOR if SHADOW_KEYWORDS.any? { |keyword| lower.includes?(keyword) }
      return GPU_POST_COLOR if POST_KEYWORDS.any? { |keyword| lower.includes?(keyword) }
      return GPU_TRANS_COLOR if TRANS_KEYWORDS.any? { |keyword| lower.includes?(keyword) }
      GPU_OPAQUE_COLOR
    end

    private def handle_down(event : Garnet::UI::Event) : Nil
      pos = event.local_position || return
      hit = hit_test(pos[0], pos[1]) || return
      event.defer do
        @selected_index = hit
        @on_select.try &.call(hit)
      end
    end

    private def handle_move(event : Garnet::UI::Event) : Nil
      @hover_x = event.x
      @hover_y = event.y
      pos = event.local_position || return
      @hovered_index = hit_test(pos[0], pos[1])
    end

    private def compute_total_weight(has_gpu_timers : Bool) : Float64
      total = @passes.sum { |pass| pass_weight(pass, has_gpu_timers) }
      total > 0.0 ? total : 1.0
    end

    private def pass_weight(pass : GpuPassItem, has_gpu_timers : Bool) : Float64
      if has_gpu_timers
        pass.gpu_ms || 0.0
      else
        {pass.draws.to_f64, pass.cpu_ms, 1.0}.max
      end
    end

    private def draw_queue_header(canvas : Garnet::Graphics::Recorder, width : Float32,
                                  has_gpu_timers : Bool, total_weight : Float64) : Nil
      CanvasDraw.fill_rect(canvas, 3_f32, 1_f32, width - 4_f32, HEADER_HEIGHT, CanvasDraw::BG_LANE)
      caption = if has_gpu_timers
                  "GPU Pass Queue (async pipeline · 0.0 ms to #{total_weight.round(2)} ms)"
                else
                  "GPU Pass Queue (proportioned by draw load · no hardware GPU timers in capture)"
                end
      CanvasDraw.draw_text(canvas, @font, caption, 9_f32, 2_f32, width - 18_f32, size: 9.5_f32, color: CanvasDraw::MUTED)
    end

    private def draw_pass_segments(canvas : Garnet::Graphics::Recorder, width : Float32,
                                   has_gpu_timers : Bool, total_weight : Float64) : Nil
      track_x = 8_f32
      track_w = (width - 16_f32).clamp(20_f32, width)
      bar_y = HEADER_HEIGHT + 4_f32
      cursor_x = track_x
      @passes.each do |pass|
        frac = pass_weight(pass, has_gpu_timers) / total_weight
        raw_w = (frac * track_w).to_f32
        seg_w = (raw_w > 3_f32 ? raw_w - 1.5_f32 : raw_w).clamp(3_f32, track_w - (cursor_x - track_x))
        break if seg_w <= 0_f32

        fill = GpuQueueCanvasState.pass_color(pass.name)
        CanvasDraw.fill_rect(canvas, cursor_x, bar_y, seg_w, BAR_HEIGHT, fill)
        draw_segment_label(canvas, pass, cursor_x, bar_y, seg_w)
        if @selected_index == pass.index
          CanvasDraw.stroke_rect(canvas, cursor_x, bar_y, seg_w, BAR_HEIGHT, CanvasDraw::GOLD, 2_f32)
        elsif @hovered_index == pass.index
          CanvasDraw.stroke_rect(canvas, cursor_x, bar_y, seg_w, BAR_HEIGHT, CanvasDraw::SELECT_EDGE, 1_f32)
        end
        @hits << GpuHitRect.new(cursor_x, bar_y, seg_w, BAR_HEIGHT, pass.index)
        cursor_x += raw_w
      end
    end

    private def draw_segment_label(canvas : Garnet::Graphics::Recorder, pass : GpuPassItem,
                                   sx : Float32, sy : Float32, sw : Float32) : Nil
      return if sw < 40_f32
      metric = if gpu_ms = pass.gpu_ms
                 gpu_ms < 0.1 ? "#{(gpu_ms * 1000.0).round(0).to_i} us" : "#{gpu_ms.round(2)} ms"
               else
                 "#{pass.draws}d"
               end
      text = sw >= 108_f32 ? "#{pass.name}  #{metric}" : pass.name
      CanvasDraw.draw_text(canvas, @font, text, sx + 5_f32, sy + 5_f32, sw - 10_f32, size: 10.5_f32, color: CanvasDraw::SPAN_TEXT)
    end
  end

  # Live GC heap MB line chart + per-frame allocation bars + GC pause markers.
  class MemoryChartState
    property frames = [] of Garnet::Profile::FrameSample
    property heap_budget_mb : Float64? = nil

    def attach(entity : Garnet::Entity) : Nil
      entity << Garnet::UI::ContentPaint.new { |canvas, width, height| draw(canvas, width, height) }
    end

    def draw(canvas : Garnet::Graphics::Recorder, width : Float32, height : Float32) : Nil
      CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
      CanvasDraw.stroke_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BORDER)
      return if @frames.empty? || width <= 8_f32 || height <= 8_f32

      heap_mbs = @frames.map { |frame| frame.heap_bytes / (1024.0 * 1024.0) }
      alloc_kbs = @frames.map { |frame| frame.allocated_bytes / 1024.0 }
      max_heap = {heap_mbs.max, @heap_budget_mb || 0.0, 1.0}.max * 1.15
      max_alloc = {alloc_kbs.max, 1.0}.max
      step_x = @frames.size > 1 ? (width - 8_f32) / (@frames.size - 1).to_f32 : width - 8_f32
      bar_w = (width / @frames.size.to_f32).clamp(1_f32, 8_f32)

      points = [] of Tuple(Float32, Float32)
      @frames.each_with_index do |frame, idx|
        x = 4_f32 + idx * step_x
        alloc_h = ((alloc_kbs[idx] / max_alloc) * (height * 0.35)).to_f32.clamp(0_f32, height * 0.35_f32)
        if alloc_h > 0.5_f32
          CanvasDraw.fill_rect(canvas, x, height - 2_f32 - alloc_h, bar_w, alloc_h, CanvasDraw::PURPLE)
        end
        if frame.gc_collections > 0 || frame.gc_pause_ns > 0
          CanvasDraw.fill_rect(canvas, x, 2_f32, 2_f32, height - 4_f32, CanvasDraw::MAGENTA)
        end
        hy = height - 4_f32 - ((heap_mbs[idx] / max_heap) * (height - 10_f32)).to_f32
        points << {x, hy}
      end
      CanvasDraw.stroke_polyline(canvas, points, CanvasDraw::CYAN, 2_f32)
      if budget = @heap_budget_mb
        by = height - 4_f32 - ((budget / max_heap) * (height - 10_f32)).to_f32
        CanvasDraw.fill_rect(canvas, 2_f32, by.clamp(2_f32, height - 2_f32), width - 4_f32, 1.5_f32, CanvasDraw::GOLD)
      end
    end
  end

  # Compact sparkline canvas for a single profiler counter series.
  module SparklineCanvas
    def self.attach(entity : Garnet::Entity, values : Array(Float64), color : Garnet::Color = CanvasDraw::CYAN) : Nil
      entity << Garnet::UI::ContentPaint.new do |canvas, width, height|
        CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
        next if values.empty? || width <= 4_f32 || height <= 4_f32
        lo = values.min
        hi = values.max
        span = (hi - lo).abs < 1e-6 ? 1.0 : (hi - lo)
        if values.size == 1
          y = height * 0.5_f32
          CanvasDraw.fill_rect(canvas, 2_f32, y - 1_f32, width - 4_f32, 2_f32, color)
        else
          step_x = (width - 4_f32) / (values.size - 1).to_f32
          pts = values.each_with_index.map do |val, idx|
            x = 2_f32 + idx * step_x
            y = height - 3_f32 - (((val - lo) / span) * (height - 6_f32)).to_f32
            {x, y}
          end.to_a
          CanvasDraw.stroke_polyline(canvas, pts, color, 1.5_f32)
        end
      end
    end
  end

  # Frame Debugger viewport canvas visualizing draws `1..N`: draws `1..N-1`
  # dimmed, draw `N` highlighted, draws `N+1..total` hidden.
  class FrameDebuggerCanvasState
    property capture : FrameCapture? = nil
    property current_draw : Int32 = 1

    def attach(entity : Garnet::Entity) : Nil
      entity << Garnet::UI::ContentPaint.new { |canvas, width, height| draw(canvas, width, height) }
    end

    def draw(canvas : Garnet::Graphics::Recorder, width : Float32, height : Float32) : Nil
      CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
      CanvasDraw.stroke_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BORDER)
      draw_grid(canvas, width, height)
      cap = @capture || return
      step = cap.step_state(@current_draw)
      step.visible.each { |call| draw_call_box(canvas, call, width, height, highlighted: false) }
      if active = step.highlighted
        draw_call_box(canvas, active, width, height, highlighted: true)
      end
    end

    private def draw_grid(canvas : Garnet::Graphics::Recorder, width : Float32, height : Float32) : Nil
      (1..3).each do |step|
        CanvasDraw.fill_rect(canvas, width * step / 4_f32, 0_f32, 1_f32, height, CanvasDraw::GRID_LINE)
        CanvasDraw.fill_rect(canvas, 0_f32, height * step / 4_f32, width, 1_f32, CanvasDraw::GRID_LINE)
      end
    end

    private def draw_call_box(canvas : Garnet::Graphics::Recorder, call : DrawCall, width : Float32,
                              height : Float32, *, highlighted : Bool) : Nil
      bx = (call.bounds[0]? || 0.1_f32) * width
      by = (call.bounds[1]? || 0.1_f32) * height
      bw = (call.bounds[2]? || 0.2_f32) * width
      bh = (call.bounds[3]? || 0.2_f32) * height
      r = call.color[0]? || 0.4_f32
      g = call.color[1]? || 0.6_f32
      b = call.color[2]? || 0.9_f32
      alpha = highlighted ? 0.92_f32 : 0.24_f32
      CanvasDraw.fill_rect(canvas, bx, by, bw, bh, Garnet::Color.srgb(r, g, b, alpha))
      if highlighted
        CanvasDraw.stroke_rect(canvas, bx, by, bw, bh, CanvasDraw::GOLD, 2.5_f32)
      else
        CanvasDraw.stroke_rect(canvas, bx, by, bw, bh, CanvasDraw::BORDER, 1_f32)
      end
    end
  end

  # Thumbnail preview box for a selected render pass target in the right inspector.
  module PassPreviewCanvas
    def self.attach(entity : Garnet::Entity, width_px : Int32, height_px : Int32, draws : Int32) : Nil
      entity << Garnet::UI::ContentPaint.new do |canvas, width, height|
        CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
        CanvasDraw.stroke_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BORDER)
        next if width <= 8_f32 || height <= 8_f32
        aspect = width_px > 0 && height_px > 0 ? width_px.to_f32 / height_px.to_f32 : (16_f32 / 9_f32)
        inner_w = width - 12_f32
        inner_h = height - 12_f32
        box_w, box_h = if inner_w / inner_h > aspect
                         {inner_h * aspect, inner_h}
                       else
                         {inner_w, inner_w / aspect}
                       end
        ox = (width - box_w) * 0.5_f32
        oy = (height - box_h) * 0.5_f32
        CanvasDraw.fill_rect(canvas, ox, oy, box_w, box_h, CanvasDraw::BG_LANE)
        density = (draws / 20.0).clamp(0.15, 1.0).to_f32
        CanvasDraw.fill_rect(canvas, ox + 2_f32, oy + box_h * (1_f32 - density), box_w - 4_f32,
          (box_h * density - 2_f32).clamp(2_f32, box_h), CanvasDraw::BLUE)
        CanvasDraw.stroke_rect(canvas, ox, oy, box_w, box_h, CanvasDraw::CYAN, 1_f32)
      end
    end
  end
end
