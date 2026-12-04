require "garnet-ui"
require "garnet-graphics"
require "garnet-vector"
require "./profiler_model"

module Garnet::Editor::Profiler
  # Shared low-allocation drawing primitives for Profiler charts and timelines.
  module CanvasDraw
    alias G = Garnet::Graphics

    BG_DARK     = Garnet::Color.srgb(0.09_f32, 0.11_f32, 0.14_f32)
    BG_LANE     = Garnet::Color.srgb(0.13_f32, 0.15_f32, 0.19_f32)
    BG_LANE_ALT = Garnet::Color.srgb(0.11_f32, 0.13_f32, 0.17_f32)
    GRID_LINE   = Garnet::Color.srgb(0.22_f32, 0.25_f32, 0.30_f32, 0.65_f32)
    BORDER      = Garnet::Color.srgb(0.28_f32, 0.32_f32, 0.38_f32)
    GREEN       = Garnet::Color.srgb(0.26_f32, 0.76_f32, 0.46_f32)
    AMBER       = Garnet::Color.srgb(0.92_f32, 0.68_f32, 0.22_f32)
    RED         = Garnet::Color.srgb(0.88_f32, 0.31_f32, 0.31_f32)
    ORANGE      = Garnet::Color.srgb(0.95_f32, 0.48_f32, 0.20_f32)
    CYAN        = Garnet::Color.srgb(0.28_f32, 0.80_f32, 0.88_f32)
    BLUE        = Garnet::Color.srgb(0.32_f32, 0.58_f32, 0.92_f32)
    PURPLE      = Garnet::Color.srgb(0.64_f32, 0.45_f32, 0.86_f32)
    GOLD        = Garnet::Color.srgb(0.98_f32, 0.84_f32, 0.28_f32)
    SELECT_FILL = Garnet::Color.srgb(0.35_f32, 0.62_f32, 0.98_f32, 0.24_f32)
    SELECT_EDGE = Garnet::Color.srgb(0.45_f32, 0.74_f32, 1.00_f32, 0.95_f32)
    DIM_NA      = Garnet::Color.srgb(0.26_f32, 0.28_f32, 0.33_f32, 0.75_f32)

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
      path = Garnet::Vector::Path.build do |builder|
        first = points.first
        builder.move_to(first[0], first[1])
        points[1..].each { |point| builder.line_to(point[0], point[1]) }
      end
      canvas.stroke(path, color, Garnet::Vector::Stroke.new(width: width.to_f64))
    end

    def self.phase_color(phase : String) : Garnet::Color
      return RED if phase == "gc"
      return ORANGE if phase == "gpu"
      return CYAN if phase == "render"
      PHASE_PALETTE[phase.bytes.sum(&.to_i) % PHASE_PALETTE.size]
    end
  end

  # Interactive 600-frame bar strip colored against the active platform budget,
  # with horizontal budget threshold line, GC pause markers, annotation pins,
  # single-frame click, and range drag selection.
  class FrameStripState
    property frames = [] of Garnet::Profile::FrameSample
    property budget_ms : Float64 = 16.6
    property selected_frame : UInt32? = nil
    property selected_range : Tuple(UInt32, UInt32)? = nil
    property annotated_frames = Set(UInt32).new
    property on_select_frame : Proc(UInt32, Nil)? = nil
    property on_select_range : Proc(Tuple(UInt32, UInt32), Nil)? = nil

    @dragging = false
    @drag_anchor : Int32? = nil
    @last_width : Float32 = 600_f32

    def attach(entity : Garnet::Entity) : Nil
      entity << Garnet::UI::ContentPaint.new do |canvas, width, height|
        @last_width = width if width > 1_f32
        draw(canvas, width, height)
      end
      interactive = entity[Garnet::UI::Interactive]? || Garnet::UI::Interactive.new.tap { |comp| entity << comp }
      state = interactive.state
      state.on(:pointer_down) { |event| handle_down(event) }
      state.on(:pointer_move) { |event| handle_move(event) }
      state.on(:pointer_up) { |_event| @dragging = false }
      state.on(:pointer_cancel) { |_event| @dragging = false }
    end

    def frame_index_at(local_x : Float32, width : Float32 = @last_width) : Int32?
      return if @frames.empty? || width <= 0_f32
      ratio = (local_x / width).clamp(0_f32, 0.9999_f32)
      (ratio * @frames.size).to_i.clamp(0, @frames.size - 1)
    end

    def draw(canvas : Garnet::Graphics::Recorder, width : Float32, height : Float32) : Nil
      CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
      CanvasDraw.stroke_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BORDER)
      return if @frames.empty? || width <= 4_f32 || height <= 6_f32

      top_pad = 6_f32
      usable_h = (height - top_pad - 2_f32).clamp(4_f32, height)
      max_ms = compute_max_ms
      bar_w = width / @frames.size.to_f32
      gap = bar_w > 3_f32 ? 1_f32 : 0_f32

      @frames.each_with_index do |frame, idx|
        draw_frame_bar(canvas, frame, idx, bar_w, gap, top_pad, usable_h, max_ms)
      end
      draw_selection_overlay(canvas, bar_w, height)
      draw_budget_line(canvas, width, top_pad, usable_h, max_ms)
    end

    private def handle_down(event : Garnet::UI::Event) : Nil
      pos = event.local_position || return
      idx = frame_index_at(pos[0]) || return
      @dragging = true
      @drag_anchor = idx
      chosen = @frames[idx].index
      event.defer do
        @selected_frame = chosen
        @selected_range = nil
        @on_select_frame.try &.call(chosen)
      end
    end

    private def handle_move(event : Garnet::UI::Event) : Nil
      return unless @dragging
      anchor = @drag_anchor || return
      pos = event.local_position || return
      idx = frame_index_at(pos[0]) || return
      return if idx == anchor
      lo_idx, hi_idx = anchor < idx ? {anchor, idx} : {idx, anchor}
      lo = @frames[lo_idx].index
      hi = @frames[hi_idx].index
      event.defer do
        @selected_range = {lo, hi}
        @selected_frame = hi
        @on_select_range.try &.call({lo, hi})
      end
    end

    private def compute_max_ms : Float64
      peak = @frames.max_of(&.interval_ns) / 1e6
      {@budget_ms * 1.6, peak * 1.1, 16.6}.max
    end

    private def draw_frame_bar(canvas : Garnet::Graphics::Recorder, frame : Garnet::Profile::FrameSample,
                               idx : Int32, bar_w : Float32, gap : Float32, top_pad : Float32,
                               usable_h : Float32, max_ms : Float64) : Nil
      ms = frame.interval_ns / 1e6
      h = ((ms / max_ms) * usable_h).to_f32.clamp(2_f32, usable_h)
      x = idx * bar_w
      w = (bar_w - gap).clamp(1_f32, bar_w)
      y = top_pad + usable_h - h
      color = bar_color(ms)
      CanvasDraw.fill_rect(canvas, x, y, w, h, color)
      if frame.gc_collections > 0 || frame.gc_pause_ns > 0
        CanvasDraw.fill_rect(canvas, x, 1_f32, {w, 2_f32}.max, 4_f32, CanvasDraw::RED)
      end
      if @annotated_frames.includes?(frame.index)
        CanvasDraw.fill_rect(canvas, x, 5_f32, {w, 3_f32}.max, 3_f32, CanvasDraw::CYAN)
      end
    end

    private def bar_color(ms : Float64) : Garnet::Color
      if ms > @budget_ms
        CanvasDraw::RED
      elsif ms > @budget_ms * 0.85
        CanvasDraw::AMBER
      else
        CanvasDraw::GREEN
      end
    end

    private def draw_selection_overlay(canvas : Garnet::Graphics::Recorder, bar_w : Float32, height : Float32) : Nil
      if range = @selected_range
        lo_pos = @frames.index { |frame| frame.index >= range[0] }
        hi_pos = @frames.rindex { |frame| frame.index <= range[1] }
        if lo_pos && hi_pos && hi_pos >= lo_pos
          x = lo_pos * bar_w
          w = ((hi_pos - lo_pos + 1) * bar_w).clamp(3_f32, bar_w * @frames.size)
          CanvasDraw.fill_rect(canvas, x, 0_f32, w, height, CanvasDraw::SELECT_FILL)
          CanvasDraw.stroke_rect(canvas, x, 0_f32, w, height, CanvasDraw::SELECT_EDGE)
        end
      elsif selected = @selected_frame
        if pos = @frames.index { |frame| frame.index == selected }
          x = pos * bar_w
          w = {bar_w, 3_f32}.max
          CanvasDraw.fill_rect(canvas, x, 0_f32, w, height, CanvasDraw::SELECT_FILL)
          CanvasDraw.stroke_rect(canvas, x, 0_f32, w, height, CanvasDraw::SELECT_EDGE)
        end
      end
    end

    private def draw_budget_line(canvas : Garnet::Graphics::Recorder, width : Float32, top_pad : Float32,
                                 usable_h : Float32, max_ms : Float64) : Nil
      y = top_pad + usable_h - ((@budget_ms / max_ms) * usable_h).to_f32
      CanvasDraw.fill_rect(canvas, 0_f32, y.clamp(top_pad, top_pad + usable_h), width, 1.5_f32, CanvasDraw::GOLD)
    end
  end

  # A hit-testable span or GPU pass drawn on the multi-lane timeline canvas.
  record TimelineSelection,
    kind : Symbol,
    lane_id : String,
    lane_name : String,
    name : String,
    phase : String,
    start_ms : Float64,
    milliseconds : Float64,
    runs : Int32 = 1,
    pass_index : Int32? = nil

  # One horizontal lane row rendered in `TimelineCanvasState`.
  record RenderedLane,
    id : String,
    label : String,
    kind : Symbol,
    spans : Array(TimelineSelection),
    unavailable_note : String? = nil

  # Hitbox cache entry computed during `TimelineCanvasState#draw`.
  record HitRect, x : Float32, y : Float32, width : Float32, height : Float32, selection : TimelineSelection

  # Microsecond-zoomable multi-lane timeline canvas (World thread, Jobs workers,
  # Render thread, GPU passes, GC lane, custom `ProfilerLane` plugins, markers).
  class TimelineCanvasState
    RULER_HEIGHT =  14_f32
    LANE_HEIGHT  =  16_f32
    LANE_GAP     =   3_f32
    LABEL_GUTTER = 104_f32
    MIN_ZOOM     =     1.0
    MAX_ZOOM     =  5000.0

    property lanes = [] of RenderedLane
    property markers = [] of Garnet::Profile::TimelineSpan
    property span_ms : Float64 = 16.6
    getter zoom : Float64 = 1.0
    getter pan_ms : Float64 = 0.0
    property selected : TimelineSelection? = nil
    property hovered : TimelineSelection? = nil
    property on_select : Proc(TimelineSelection, Nil)? = nil
    property on_view_changed : Proc(Nil)? = nil

    @hits = [] of HitRect
    @dragging = false
    @drag_start_x : Float32 = 0_f32
    @drag_start_pan : Float64 = 0.0
    @last_width : Float32 = 640_f32

    def visible_duration_ms : Float64
      (@span_ms.clamp(0.001, 10_000.0)) / @zoom
    end

    def microsecond_scale? : Bool
      visible_duration_ms < 2.0
    end

    def zoom_label : String
      vis = visible_duration_ms
      if vis < 1.0
        "#{(vis * 1000.0).round(1)} µs (#{@zoom.round(1)}×)"
      else
        "#{vis.round(2)} ms (#{@zoom.round(1)}×)"
      end
    end

    def zoom_in(factor : Float64 = 2.0) : Nil
      set_zoom(@zoom * factor)
    end

    def zoom_out(factor : Float64 = 2.0) : Nil
      set_zoom(@zoom / factor)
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

    def total_height : Float32
      count = {@lanes.size, 1}.max
      RULER_HEIGHT + count * (LANE_HEIGHT + LANE_GAP) + 8_f32
    end

    def hit_test(x : Float32, y : Float32) : TimelineSelection?
      @hits.reverse_each do |box|
        if x >= box.x && x <= box.x + box.width && y >= box.y && y <= box.y + box.height
          return box.selection
        end
      end
    end

    def hit_boxes : Array(HitRect)
      @hits
    end

    def attach(entity : Garnet::Entity) : Nil
      entity << Garnet::UI::ContentPaint.new do |canvas, width, height|
        @last_width = width if width > 1_f32
        draw(canvas, width, height)
      end
      entity << Garnet::UI::WheelHandler.event do |wheel|
        track_w = (@last_width - LABEL_GUTTER).clamp(40_f32, @last_width)
        bounds_x = entity[Garnet::UI::Bounds]?.try(&.rect.try(&.x)) || 0_f32
        local_x = wheel.x - bounds_x
        frac = ((local_x - LABEL_GUTTER) / track_w).clamp(0.0, 1.0).to_f64
        factor = wheel.delta_y < 0 ? 1.35 : (1.0 / 1.35)
        set_zoom(@zoom * factor, frac)
        {0_f32, 0_f32}
      end
      interactive = entity[Garnet::UI::Interactive]? || Garnet::UI::Interactive.new.tap { |comp| entity << comp }
      state = interactive.state
      state.on(:pointer_down) { |event| handle_down(event) }
      state.on(:pointer_move) { |event| handle_move(event) }
      state.on(:pointer_up) { |_event| @dragging = false }
      state.on(:pointer_cancel) { |_event| @dragging = false }
    end

    def draw(canvas : Garnet::Graphics::Recorder, width : Float32, height : Float32) : Nil
      @hits.clear
      CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
      CanvasDraw.stroke_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BORDER)
      return if width <= LABEL_GUTTER + 10_f32

      track_x = LABEL_GUTTER
      track_w = width - LABEL_GUTTER - 4_f32
      draw_ruler(canvas, track_x, track_w, height)
      @lanes.each_with_index do |lane, idx|
        y = RULER_HEIGHT + 2_f32 + idx * (LANE_HEIGHT + LANE_GAP)
        draw_lane(canvas, lane, idx, track_x, y, track_w)
      end
      draw_markers(canvas, track_x, track_w, height)
    end

    private def handle_down(event : Garnet::UI::Event) : Nil
      pos = event.local_position || return
      x, y = pos
      if hit = hit_test(x, y)
        event.defer do
          @selected = hit
          @on_select.try &.call(hit)
        end
        return
      end
      @dragging = true
      @drag_start_x = x
      @drag_start_pan = @pan_ms
    end

    private def handle_move(event : Garnet::UI::Event) : Nil
      pos = event.local_position || return
      x, y = pos
      if @dragging && @zoom > 1.0
        track_w = (@last_width - LABEL_GUTTER).clamp(40_f32, @last_width)
        dx = x - @drag_start_x
        delta_ms = -(dx / track_w) * visible_duration_ms
        max_pan = (@span_ms - visible_duration_ms).clamp(0.0, @span_ms)
        @pan_ms = (@drag_start_pan + delta_ms).clamp(0.0, max_pan)
        @on_view_changed.try &.call
      else
        @hovered = hit_test(x, y)
      end
    end

    private def draw_ruler(canvas : Garnet::Graphics::Recorder, track_x : Float32, track_w : Float32, height : Float32) : Nil
      CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, track_x + track_w + 4_f32, RULER_HEIGHT, CanvasDraw::BG_LANE)
      ticks = 8
      (0..ticks).each do |step|
        gx = track_x + (track_w * step / ticks.to_f32)
        CanvasDraw.fill_rect(canvas, gx, RULER_HEIGHT - 6_f32, 1_f32, height - RULER_HEIGHT + 6_f32, CanvasDraw::GRID_LINE)
      end
    end

    private def draw_lane(canvas : Garnet::Graphics::Recorder, lane : RenderedLane, idx : Int32,
                          track_x : Float32, y : Float32, track_w : Float32) : Nil
      bg = idx.even? ? CanvasDraw::BG_LANE : CanvasDraw::BG_LANE_ALT
      CanvasDraw.fill_rect(canvas, 2_f32, y, LABEL_GUTTER - 6_f32, LANE_HEIGHT, bg)
      CanvasDraw.fill_rect(canvas, track_x, y, track_w, LANE_HEIGHT, bg)

      if lane.unavailable_note
        CanvasDraw.fill_rect(canvas, track_x + 2_f32, y + 3_f32, track_w - 4_f32, LANE_HEIGHT - 6_f32, CanvasDraw::DIM_NA)
        return
      end

      vis_start = @pan_ms
      vis_dur = visible_duration_ms
      lane.spans.each do |span|
        draw_span_bar(canvas, lane, span, track_x, y, track_w, vis_start, vis_dur)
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
      sw = ((rel_end - rel_start) * track_w).to_f32.clamp(3_f32, track_w)
      sy = y + 2_f32
      sh = LANE_HEIGHT - 4_f32

      color = lane.kind == :gc ? CanvasDraw::RED : (lane.kind == :gpu ? CanvasDraw::ORANGE : CanvasDraw.phase_color(span.phase))
      CanvasDraw.fill_rect(canvas, sx, sy, sw, sh, color)
      if @selected == span
        CanvasDraw.stroke_rect(canvas, sx, sy, sw, sh, CanvasDraw::GOLD, 2_f32)
      elsif @hovered == span
        CanvasDraw.stroke_rect(canvas, sx, sy, sw, sh, CanvasDraw::SELECT_EDGE, 1_f32)
      end
      @hits << HitRect.new(sx, sy, sw, sh, span)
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
          CanvasDraw.fill_rect(canvas, x, 2_f32, 2_f32, height - 4_f32, CanvasDraw::RED)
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
