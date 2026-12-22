module Garnet::Editor
  class UITrace
    property styles : UI::Declarative::StyleTrace?
    property style_page = 0
  end

  class UIBuilder
    # Measure once, outside the preview's input/layout timings. A remount
    # discards this trace along with the rest of the previous screen.
    private def measure_styles(trace, data)
      styles = U::Declarative::StyleTrace.new
      U::Declarative::Document.from_any(data, size_class: @device.downcase, style_trace: styles)
      styles.entries.sort_by! { |entry| -entry.duration.total_nanoseconds }
      trace.styles = styles
      trace.style_page = 0
      @seen = nil
    rescue error
      problem(error)
    end

    private def style_report(trace, styles, root)
      entries = styles.entries
      heading(@properties, "Style resolution · #{@device}")
      line = H.row
      line << button("Back to input", "trace-input") { trace.styles = nil; @seen = nil }
      line << H.flex_label(context.font, "#{entries.size} applications", color: H::MUTED)
      @properties << line
      @properties << H.text_label(context.font, "Fresh pass · merge time only", muted: true)
      start = trace.style_page * TRACE_ROWS
      if entries.size > TRACE_ROWS
        pages = H.row
        pages << button("‹", "style-prev", enabled: start > 0) { trace.style_page -= 1; @seen = nil }
        pages << H.flex_label(context.font, "#{start + 1}–#{{entries.size, start + TRACE_ROWS}.min} of #{entries.size}")
        pages << button("›", "style-next", enabled: start + TRACE_ROWS < entries.size) { trace.style_page += 1; @seen = nil }
        @properties << pages
      end
      entries[start, TRACE_ROWS].each_with_index(start) do |entry, index|
        style_cost_row(root, entry, index)
      end
    end

    private def style_cost_row(root, entry, index)
      id = entry.id
      until UIDocument.find(root, id) || !id.includes?('/')
        id = id.rpartition('/').first
      end
      group = U::Widgets.panel(U::Style.new(layout: L::Style.new(min_width: 0, shrink: 0, padding: 6, gap: 2), clip: true))
      group << U::BoxStyle.new(fill: H::INPUT_BG, radius: 3_f32)
      line = H.row(gap: 6_f32)
      line << H.flex_label(context.font, "#{entry.kind} · #{entry.name}", size: 12_f32)
      line << H.text_label(context.font, "#{entry.duration.total_microseconds.round(2)} µs", color: H::ACCENT)
      group << line
      layer = H.row
      layer << H.flex_label(context.font, entry.id, color: H::MUTED, size: 12_f32)
      layer << button("Show", "trace-style:#{index}", enabled: !!UIDocument.find(root, id)) { reveal_trace(id) }
      group << layer
      @properties << group
    end
  end
end
