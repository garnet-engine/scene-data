require "./profiler_audio"
require "./profiler_panels"

module Garnet::Editor::Profiler
  module AudioPanel
    private alias U = Garnet::UI

    def self.build(mode : ProfilerMode, session : Garnet::Profile::Session, scope : Array(Garnet::Profile::FrameSample),
                   scroll : U::ScrollPosition) : Garnet::Entity
      panel = U::Widgets.panel(U::Style.new(
        layout: Garnet::Layout::Style.new(direction: :column, grow: 1_f32, min_height: 0_f32, gap: 2_f32),
        clip: true, rounded_clip: false,
      ))
      panel << U::Scroll.new(scroll)
      panel << U::Semantics.new(:status, "Game audio", test_id: "profiler-audio-panel")
      profile = AudioProfile.new(session, scope.map(&.index).to_set)
      U.build(panel, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |gui|
        gui.row(gap: 8, align: :center, shrink: 0) do
          title = scope.size == 1 ? "Frame #{scope.first.index}" : "#{scope.size} frames"
          Panels.label(gui, "Game audio  ·  #{title}", test_id: "profiler-audio-heading")
          if mode.narrowed?
            Panels.button(gui, "Full session", test_id: "profiler-audio-reset") { mode.clear_frame_selection }
          end
        end
        if profile.series.empty?
          Panels.label(gui, "No mixer samples here. Select another range or record a profiling build with audio enabled.",
            color: Panels::MUTED, test_id: "profiler-audio-empty")
          next
        end
        AudioProfile::GROUPS.each do |group, metrics|
          rows = metrics.compact_map { |metric| profile.series[metric.key]? }
          next if rows.empty?
          header(gui, group, scope.size)
          rows.each { |series| row(gui, mode, series, scope.size) }
        end
      end
      panel
    end

    private def self.header(gui, group, count)
      gui.row(U::BoxStyle.new(fill: Panels::HDR_BG), gap: 8, padding: 4, align: :center, shrink: 0) do
        gui.label(group, width: 136, color: Panels::CYAN)
        if count == 1
          gui.label("Value", color: Panels::MUTED)
        else
          gui.label("Trend", grow: 1, basis: 0, min_width: 0, color: Panels::MUTED)
          gui.label("Mean or sum", width: 134, color: Panels::MUTED)
          gui.label("Peak", width: 98, color: Panels::MUTED)
          gui.label("Peak frame", width: 90, color: Panels::MUTED)
        end
      end
    end

    private def self.row(gui, mode, series, count)
      metric = series.metric
      tint = metric.alert?(series.peak) ? Panels::AMBER : Panels::FG
      gui.row(gap: 8, padding: 4, align: :center, shrink: 0) do
        gui.label(metric.title, width: 136)
        if count == 1
          Panels.label(gui, metric.format(series.peak), color: tint, test_id: "audio-value-#{metric.key}")
        else
          if series.values.size == count
            chart = gui.spacer(basis: 0, min_width: 0, height: 20)
            SparklineCanvas.attach(chart, series.values, metric.alert?(series.peak) ? Panels::AMBER : Panels::CYAN)
          else
            gui.label("#{series.values.size} / #{count} samples", grow: 1, basis: 0, min_width: 0, color: Panels::MUTED)
          end
          if metric.total
            cell(gui, "Sum #{metric.format(series.sum)}", "audio-total-#{metric.key}", 134, Panels::MUTED)
          else
            cell(gui, "Avg #{metric.format(series.average)}", "audio-avg-#{metric.key}", 134, Panels::MUTED)
          end
          cell(gui, metric.format(series.peak), "audio-peak-#{metric.key}", 98, tint)
          gui.row(width: 90, align: :center) do
            Panels.button(gui, "##{series.peak_frame}", test_id: "audio-jump-#{metric.key}") do
              mode.detail_scroll_position.offset = 0_f32
              mode.select_frame(series.peak_frame)
            end
          end
        end
      end
    end

    private def self.cell(gui, text, id, width, color)
      gui.label(text, U::Semantics.new(:text, text, test_id: id), width: width, color: color)
    end
  end
end
