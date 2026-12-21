module Garnet::Editor
  class UIBuilder
    private READING_PAGE_SIZE = 10
    @reading_page = 0

    private def reading_order_open?
      @review && @sections.includes?("Reading order")
    end

    # Use the primary preview's actual semantic snapshot. A generated part
    # (for example a tab) belongs to the nearest named widget.
    private def reading_order(node)
      entries = @canvas.frame.try(&.accessibility) || return
      line = H.row
      line << H.flex_label(context.font, "#{@device} · #{entries.size} visible", color: H::MUTED, size: 12_f32)
      pages = (entries.size + READING_PAGE_SIZE - 1) // READING_PAGE_SIZE
      @reading_page = @reading_page.clamp(0, {pages - 1, 0}.max)
      if pages > 1
        line << button("Previous", "reading-prev", enabled: @reading_page > 0) { @reading_page -= 1; @seen = nil }
        line << button("Next", "reading-next", enabled: @reading_page + 1 < pages) { @reading_page += 1; @seen = nil }
      end
      panel << line
      visible = entries.map(&.entity).to_set
      start = @reading_page * READING_PAGE_SIZE
      entries[start, READING_PAGE_SIZE].each_with_index do |entry, index|
        reading_row(entry, start + index + 1, visible)
      end
      return if @multi.size > 1
      heading(panel, node["id"].as_s)
      semantics(node)
      panel << H.text_label(context.font, "Lower numbers come first among siblings.", size: 11_f32, muted: true)
    end

    private def reading_row(entry, index, visible)
      depth = 0
      id = entry.entity[Garnet::Name]?.try(&.value)
      parent = entry.entity.parent
      while parent
        id ||= parent[Garnet::Name]?.try(&.value)
        depth += 1 if visible.includes?(parent)
        parent = parent.parent
      end
      label = entry.label.to_s.presence || "Unnamed"
      state = entry.enabled ? "" : "Disabled · "
      value = entry.value.try(&.presence)
      text = "#{index}   #{state}#{label}"
      text += " · #{value}" if value && !entry.role.text_field?
      role = entry.role.to_s.underscore.tr("_", " ").capitalize
      line = H.row
      if depth > 0
        line << U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points({depth, 5}.min * 10))))
      end
      key = "reading-row:#{index}"
      control = item(text, role, key, id == @selected) do
        id.try { |target| select_node(target) }
      end
      control << U::Semantics.new(:button, "#{text} · #{role}", test_id: "ui-#{key}")
      control << U::FocusId.new("ui-#{key}")
      line << control
      panel << line
    end
  end
end
