require "garnet-graphics"
require "garnet-ui"

module Garnet::Editor
  # Builds live vector bar and line charts (`Graphics::Drawing`) for numeric
  # columns of a `DataDocument`, rendered inside the Data mode's Chart Drawer.
  module DataChart
    alias G = Garnet::Graphics
    alias U = Garnet::UI
    alias L = Garnet::Layout

    enum Mode
      Bar
      Line
    end

    # One numeric series extracted from table rows.
    record Series, key : String, label : String, color : Garnet::Color, values : Array(Float64)

    PALETTE = {
      Garnet::Color.srgb(0.32_f32, 0.62_f32, 0.96_f32),
      Garnet::Color.srgb(0.35_f32, 0.78_f32, 0.52_f32),
      Garnet::Color.srgb(0.92_f32, 0.64_f32, 0.28_f32),
      Garnet::Color.srgb(0.72_f32, 0.48_f32, 0.92_f32),
      Garnet::Color.srgb(0.90_f32, 0.40_f32, 0.45_f32),
      Garnet::Color.srgb(0.30_f32, 0.76_f32, 0.80_f32),
    }

    BG_COLOR   = Garnet::Color.srgb(0.10_f32, 0.12_f32, 0.15_f32)
    GRID_COLOR = Garnet::Color.srgb(0.20_f32, 0.23_f32, 0.28_f32)
    AXIS_COLOR = Garnet::Color.srgb(0.45_f32, 0.50_f32, 0.58_f32)
    TEXT_COLOR = Garnet::Color.srgb(0.86_f32, 0.89_f32, 0.94_f32)
    MUTED_TEXT = Garnet::Color.srgb(0.58_f32, 0.63_f32, 0.70_f32)

    PLOT_LEFT   = 44_f32
    PLOT_RIGHT  = 16_f32
    PLOT_TOP    = 14_f32
    PLOT_BOTTOM = 22_f32

    # Extracts numeric series for *columns* across *rows* (resolved values).
    def self.extract_series(schema : SceneData::Schema, rows : Array(SceneData::DataDocument::Row),
                            columns : Array(String)) : Array(Series)
      series = [] of Series
      columns.each_with_index do |key, idx|
        field = schema.field?(key) || next
        next unless field.kind.number?
        vals = rows.map do |(_, row_vals)|
          raw = row_vals[key]? || field.default
          raw ? (SceneData::Properties.number(raw) || 0.0) : 0.0
        end
        color = PALETTE[idx % PALETTE.size]
        series << Series.new(key, field.label || key, color, vals)
      end
      series
    end

    # Computes the {min_val, max_val} Y range across *series*.
    def self.bounds(series : Array(Series), mode : Mode) : Tuple(Float64, Float64)
      all = series.flat_map(&.values)
      return {0.0, 1.0} if all.empty?
      min_v = mode.bar? ? {0.0, all.min}.min : all.min
      max_v = mode.bar? ? {0.0, all.max}.max : all.max
      if (max_v - min_v).abs < 1e-9
        max_v = min_v + 1.0
      end
      {min_v, max_v}
    end

    # Renders *series* across *row_labels* into a vector `Graphics::Drawing` of
    # size *width* × *height* with background, horizontal gridlines, axes,
    # tick marks, and grouped bars or line segments + data point markers.
    def self.render(series : Array(Series), row_labels : Array(String), mode : Mode,
                    width : Float32 = 560_f32, height : Float32 = 150_f32) : G::Drawing
      G::Drawing.record do |rec|
        # Background
        fill_rect(rec, 0_f32, 0_f32, width, height, BG_COLOR)

        plot_x = PLOT_LEFT
        plot_y = PLOT_TOP
        plot_w = (width - PLOT_LEFT - PLOT_RIGHT).clamp(40_f32, nil)
        plot_h = (height - PLOT_TOP - PLOT_BOTTOM).clamp(30_f32, nil)

        # Horizontal gridlines (4 divisions)
        4.times do |step|
          gy = plot_y + plot_h * (step.to_f32 / 4_f32)
          fill_rect(rec, plot_x, gy, plot_w, 1_f32, GRID_COLOR)
        end

        # Axes (Y-axis & X-axis)
        fill_rect(rec, plot_x, plot_y, 1.5_f32, plot_h, AXIS_COLOR)
        fill_rect(rec, plot_x, plot_y + plot_h, plot_w, 1.5_f32, AXIS_COLOR)

        next if series.empty? || row_labels.empty?

        min_v, max_v = bounds(series, mode)
        span = max_v - min_v
        count = row_labels.size

        y_of = ->(val : Float64) : Float32 do
          norm = ((val - min_v) / span).clamp(0.0, 1.0)
          plot_y + plot_h - (norm * plot_h).to_f32
        end

        zero_y = y_of.call(0.0.clamp(min_v, max_v))

        # X-axis tick marks
        group_w = plot_w / count.to_f32
        count.times do |row_idx|
          cx = plot_x + group_w * (row_idx.to_f32 + 0.5_f32)
          fill_rect(rec, cx - 0.5_f32, plot_y + plot_h, 1_f32, 4_f32, AXIS_COLOR)
        end

        case mode
        in .bar?
          series_count = series.size
          pad = (group_w * 0.14_f32).clamp(2_f32, 10_f32)
          inner_w = (group_w - pad * 2_f32).clamp(2_f32, nil)
          bar_gap = series_count > 1 ? 2_f32 : 0_f32
          bar_w = ((inner_w - bar_gap * (series_count - 1)) / series_count.to_f32).clamp(2_f32, 42_f32)
          used_w = bar_w * series_count + bar_gap * (series_count - 1)

          count.times do |row_idx|
            group_start = plot_x + group_w * row_idx.to_f32 + (group_w - used_w) * 0.5_f32
            series.each_with_index do |ser, s_idx|
              val = ser.values[row_idx]? || 0.0
              vy = y_of.call(val)
              top = {vy, zero_y}.min.to_f32
              bar_h = (vy - zero_y).abs.to_f32.clamp(2_f32, plot_h)
              bx = group_start + s_idx.to_f32 * (bar_w + bar_gap)
              fill_rect(rec, bx, top, bar_w, bar_h, ser.color)
            end
          end
        in .line?
          series.each do |ser|
            points = Array(Tuple(Float32, Float32)).new(count) do |row_idx|
              x = if count == 1
                    plot_x + plot_w * 0.5_f32
                  else
                    plot_x + (plot_w * row_idx.to_f32 / (count - 1).to_f32)
                  end
              y = y_of.call(ser.values[row_idx]? || 0.0)
              {x, y}
            end
            # Line segments
            (0...(points.size - 1)).each do |i|
              x1, y1 = points[i]
              x2, y2 = points[i + 1]
              draw_segment(rec, x1, y1, x2, y2, 2.2_f32, ser.color)
            end
            # Point markers
            points.each do |(px, py)|
              fill_rect(rec, px - 3_f32, py - 3_f32, 6_f32, 6_f32, ser.color)
            end
          end
        end
      end
    end

    # Builds the complete chart widget (canvas picture + Y/X axis labels + legend).
    def self.build_widget(series : Array(Series), row_labels : Array(String), mode : Mode,
                          font : Garnet::Text::FontFamily,
                          width : Float32 = 560_f32, height : Float32 = 150_f32) : Tuple(Entity, G::Drawing)
      drawing = render(series, row_labels, mode, width: width, height: height)
      min_v, max_v = bounds(series, mode)
      mid_v = (min_v + max_v) * 0.5

      container = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, gap: 4_f32, shrink: 0_f32)))

      # Legend row
      legend = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, wrap: true, gap: 10_f32, align: :center, shrink: 0_f32)))
      legend << U::Semantics.new(:toolbar, "Chart Legend", test_id: "data-chart-legend")
      series.each do |ser|
        chip = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, gap: 4_f32, align: :center, shrink: 0_f32)))
        swatch = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(10_f32), height: L::Length.points(10_f32), shrink: 0_f32)))
        swatch << U::BoxStyle.new(fill: ser.color, radius: 2_f32)
        chip << swatch
        lbl = U::Widgets.label(U::Label.new(ser.label, font, 11_f32, TEXT_COLOR), U::Style.new(layout: L::Style.new(shrink: 0_f32)))
        lbl << U::Semantics.new(:text, ser.label, test_id: "data-chart-legend:#{ser.key}")
        chip << lbl
        legend << chip
      end
      container << legend

      # Plot frame with overlaid axis labels
      plot_wrap = U::Widgets.panel(U::Style.new(layout: L::Style.new(
        width: L::Length.points(width), height: L::Length.points(height), shrink: 0_f32), clip: true))
      pic = U::Widgets.picture(drawing, U::Style.new(layout: L::Style.new(
        width: L::Length.points(width), height: L::Length.points(height), absolute: true, x: 0_f32, y: 0_f32)))
      pic << U::Semantics.new(:status, "Data Chart (#{mode.to_s.downcase})", test_id: "data-chart-canvas")
      plot_wrap << pic

      # Y-axis tick labels (max, mid, min)
      plot_h = (height - PLOT_TOP - PLOT_BOTTOM).clamp(30_f32, nil)
      [{max_v, PLOT_TOP - 4_f32}, {mid_v, PLOT_TOP + plot_h * 0.5_f32 - 6_f32}, {min_v, PLOT_TOP + plot_h - 10_f32}].each do |(val, y)|
        text = format_tick(val)
        tick = U::Widgets.label(U::Label.new(text, font, 10_f32, MUTED_TEXT),
          U::Style.new(layout: L::Style.new(width: L::Length.points(PLOT_LEFT - 4_f32), absolute: true, x: 2_f32, y: y), clip: true))
        plot_wrap << tick
      end

      # X-axis row labels (sampled to prevent overlap)
      unless row_labels.empty?
        plot_w = (width - PLOT_LEFT - PLOT_RIGHT).clamp(40_f32, nil)
        max_labels = {1, (plot_w / 62_f32).to_i}.max
        step = {1, (row_labels.size.to_f64 / max_labels).ceil.to_i}.max
        row_labels.each_with_index do |label_text, idx|
          next unless idx % step == 0 || idx == row_labels.size - 1
          x = if mode.line? && row_labels.size > 1
                PLOT_LEFT + plot_w * idx.to_f32 / (row_labels.size - 1).to_f32 - 24_f32
              else
                PLOT_LEFT + (plot_w / row_labels.size.to_f32) * (idx.to_f32 + 0.5_f32) - 24_f32
              end
          short = label_text.size > 9 ? "#{label_text[0, 8]}…" : label_text
          xlbl = U::Widgets.label(U::Label.new(short, font, 10_f32, MUTED_TEXT),
            U::Style.new(layout: L::Style.new(width: L::Length.points(52_f32), absolute: true,
              x: x.clamp(PLOT_LEFT, width - 54_f32), y: PLOT_TOP + plot_h + 5_f32), clip: true))
          plot_wrap << xlbl
        end
      end

      container << plot_wrap
      {container, drawing}
    end

    private def self.format_tick(value : Float64) : String
      if value.abs >= 1000
        "#{(value / 1000.0).round(1)}k"
      elsif value == value.trunc
        value.to_i64.to_s
      else
        value.round(1).to_s
      end
    end

    private def self.fill_rect(rec : G::Recorder, x : Float32, y : Float32, w : Float32, h : Float32, color : Garnet::Color) : Nil
      return if w <= 0_f32 || h <= 0_f32
      rec.save do
        rec.translate(x, y)
        rec.scale(w, h)
        rec.draw_mesh(G::Drawing::QUAD, G::Material.new(G::TextureRegion.new(G::Drawing.white), tint: color))
      end
    end

    private def self.draw_segment(rec : G::Recorder, x1 : Float32, y1 : Float32, x2 : Float32, y2 : Float32,
                                  thickness : Float32, color : Garnet::Color) : Nil
      dx = x2 - x1
      dy = y2 - y1
      len = ::Math.sqrt((dx * dx + dy * dy).to_f64).to_f32
      return if len < 0.001_f32
      angle = ::Math.atan2(dy.to_f64, dx.to_f64).to_f32
      rec.save do
        rec.translate(x1, y1)
        rec.rotate(angle)
        rec.translate(0_f32, -thickness * 0.5_f32)
        rec.scale(len, thickness)
        rec.draw_mesh(G::Drawing::QUAD, G::Material.new(G::TextureRegion.new(G::Drawing.white), tint: color))
      end
    end
  end
end
