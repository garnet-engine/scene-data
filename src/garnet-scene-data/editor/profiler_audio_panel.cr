require "./profiler_audio"
require "./profiler_voice_trace"
require "./profiler_panels"

module Garnet::Editor::Profiler
  module AudioPanel
    private alias U = Garnet::UI

    def self.build(mode : ProfilerMode, session : Garnet::Profile::Session, scope : Set(UInt32),
                   scroll : U::ScrollPosition, traces : Array(VoiceTrace)?) : Garnet::Entity
      panel = U::Widgets.panel(U::Style.new(
        layout: Garnet::Layout::Style.new(direction: :column, grow: 1_f32, min_height: 0_f32, gap: 2_f32),
        clip: true, rounded_clip: false,
      ))
      panel << U::Scroll.new(scroll)
      panel << U::Semantics.new(:status, "Game audio", test_id: "profiler-audio-panel")
      U.build(panel, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |gui|
        gui.row(gap: 8, align: :center, shrink: 0) do
          title = scope.size == 1 ? "Frame #{scope.first}" : "#{scope.size} frames"
          Panels.label(gui, "Game audio  ·  #{title}", test_id: "profiler-audio-heading")
          unless session.audio_voices.empty?
            Panels.button(gui, "Mixer", marked: traces.nil?, test_id: "audio-mixer") { mode.show_audio_voices(false) }
            Panels.button(gui, "Voices", marked: !!traces && !mode.audio_trace, test_id: "audio-voices") { mode.show_audio_voices(true) }
          end
          if mode.narrowed?
            Panels.button(gui, "Full session", test_id: "profiler-audio-reset") { mode.clear_frame_selection }
          end
        end
        if traces
          voices(gui, mode, session, traces)
          next
        end
        profile = AudioProfile.new(session, scope)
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

    PAGE_SIZE = 32

    private def self.voices(gui, mode, session, traces)
      if traces.empty?
        message = mode.audio_trace ? "No events for this voice in the selection." : "No voices match this range and filter."
        Panels.label(gui, message, color: Panels::MUTED, test_id: "audio-voices-empty")
        return
      end
      selected = traces.first if mode.audio_trace
      count = selected ? selected.indices.size : traces.size
      page = mode.audio_page.clamp(0, (count - 1) // PAGE_SIZE)
      first = page * PAGE_SIZE
      limit = {first + PAGE_SIZE, count}.min
      if selected
        Panels.label(gui, selected.title, color: Panels::CYAN, test_id: "audio-trace-title")
        Panels.label(gui, selected.identity, color: Panels::MUTED, test_id: "audio-trace-id")
      end
      if count > PAGE_SIZE
        gui.row(gap: 8, align: :center, shrink: 0) do
          Panels.label(gui, "#{first + 1}–#{limit} of #{count}")
          if page > 0
            Panels.button(gui, "Previous", test_id: "audio-prev") { mode.show_audio_voices(true, mode.audio_trace, page - 1) }
          end
          if limit < count
            Panels.button(gui, "Next", test_id: "audio-next") { mode.show_audio_voices(true, mode.audio_trace, page + 1) }
          end
        end
      end
      if selected
        voice_header(gui, "Frame", ["State", "Source", "Bus", "Gain", "Pan"])
        (first...limit).each do |index|
          event_row(gui, mode, session.audio_voices[selected.indices[index]], index)
        end
      else
        voice_header(gui, "Emitter or cue", ["Latest", "First frame", "Last frame", "Events"])
        (first...limit).each { |index| trace_row(gui, mode, session, traces[index], index) }
      end
    end

    private def self.voice_header(gui, title, columns)
      gui.row(U::BoxStyle.new(fill: Panels::HDR_BG), gap: 8, padding: 4, align: :center, shrink: 0) do
        gui.label(title, grow: 1, basis: 0, min_width: 0, color: Panels::CYAN)
        columns.each { |heading| gui.label(heading, width: 84, color: Panels::MUTED) }
      end
    end

    private def self.trace_row(gui, mode, session, trace, index)
      last = trace.last(session)
      gui.row(gap: 8, padding: 4, align: :center, shrink: 0) do
        gui.row(gap: 6, grow: 1, basis: 0, min_width: 0, align: :center) do
          Panels.button(gui, "Inspect", test_id: "audio-inspect-#{index}") { mode.show_audio_voices(true, trace.key) }
          text = trace.emitter || trace.handle ? "#{trace.title} · #{trace.key.label}" : trace.title
          gui.label(text, U::Semantics.new(:text, text, test_id: "audio-name-#{index}"), grow: 1, basis: 0, min_width: 0)
        end
        state_cell(gui, last, index)
        gui.label("##{session.audio_voices[trace.indices.first].frame}", width: 84)
        gui.label("##{last.frame}", width: 84)
        gui.label(trace.indices.size.to_s, width: 84)
      end
    end

    private def self.state_cell(gui, sample, index)
      state = sample.state
      tint = state.failed? || state.skipped? ? Panels::AMBER : Panels::FG
      cell(gui, state.to_s, "audio-state-#{index}", 84, tint)
    end

    private def self.event_row(gui, mode, sample, index)
      gui.row(gap: 8, padding: 4, align: :center, shrink: 0) do
        gui.row(grow: 1, basis: 0, min_width: 0, align: :center) do
          Panels.button(gui, "##{sample.frame}", test_id: "audio-frame-#{index}") do
            mode.show_audio_voices(true, mode.audio_trace)
            mode.select_frame(sample.frame)
          end
        end
        state_cell(gui, sample, index)
        gui.label(sample.kind.unknown? ? "—" : sample.kind.to_s, width: 84)
        gui.label(sample.bus.try(&.to_s) || "—", width: 84)
        cell(gui, sample.gain.try { |gain| "%.3f" % gain } || "—", "audio-gain-#{index}", 84, Panels::FG)
        cell(gui, sample.pan.try { |pan| "%.3f" % pan } || "—", "audio-pan-#{index}", 84, Panels::FG)
      end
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
