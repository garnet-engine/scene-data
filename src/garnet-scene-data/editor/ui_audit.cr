module Garnet::Editor
  class UICanvas
    private def audit(spec)
      frame = @frame || return
      ids = frame.elements.map(&.[1]).to_set
      audit_routes(spec)
      check_links(spec, ids)
      @static_issues = @issues.size
      audit_bounds
    end

    private def check_links(spec, ids)
      if links = spec.attributes["focus"]?
        links.as_h.each do |direction, target|
          @issues << {spec.id, "#{direction} focus unavailable · #{target}"} unless ids.includes?(target.as_s)
        end
      end
      spec.children.each { |child| check_links(child, ids) }
    end

    private def audit_bounds
      frame = @frame || return
      frame.elements.each do |node, id, _, box|
        check_bounds(id, box)
        if node[U::Interactive]? && @width <= 500 && (box.width < 44 || box.height < 44)
          @issues << {id, "Touch target under 44 units"}
        end
        if (role = node[U::Semantics]?) && role.role.image? && role.label.to_s.blank?
          @issues << {id, "Missing image description"}
        end
        audit_caption(node, id, box) if node[U::Caption]?
      end
    end

    private def check_bounds(id, box)
      if box.width < 1 || box.height < 1
        @issues << {id, "Empty layout"}
      elsif box.x < inset - 0.5 || box.y < inset - 0.5 || box.x + box.width > @width - inset + 0.5 || box.y + box.height > @height - inset + 0.5
        @issues << {id, "Outside safe bounds"}
      end
    end

    private def audit_caption(node, id, box)
      label = node[U::Caption].label
      style = node[U::Style]
      spacing = style.layout.padding + style.layout.border
      if label.paragraph({box.width - spacing * 2, 1_f32}.max).height > box.height - spacing * 2 + 1
        @issues << {id, "Text may overflow"}
      end
      if (fill = style.background) && fill.alpha == 1 && label.color.alpha == 1
        low, high = {luminance(label.color), luminance(fill)}.minmax
        ratio = (high + 0.05)/(low + 0.05)
        @issues << {id, "Low text contrast · #{ratio.round(2)} to 1"} if ratio < (label.size >= 24 ? 3 : 4.5)
      end
    end

    private def luminance(color)
      color.red * 0.2126 + color.green * 0.7152 + color.blue * 0.0722
    end

    private def paint_focus(canvas, frame, x, y)
      boxes = frame.elements.to_h { |row| {row[1], row[3]} }
      frame.elements.each do |node, id, _, rect|
        next unless node[U::Interactive]?.try(&.state.focusable?)
        color = @router.focused_id == id ? ACCENT : GUIDE
        start_x = x + (rect.x + rect.width/2) * @scale
        start_y = y + (rect.y + rect.height/2) * @scale
        canvas.stroke(V::Path.rect(x + rect.x * @scale, y + rect.y * @scale, rect.width * @scale, rect.height * @scale), color, V::Stroke.new(width: 2))
        node[U::FocusNeighbors]?.try(&.targets.each_value do |target|
          if dest = boxes[target]?
            path = V::Path.build do |pen|
              pen.move_to(start_x, start_y)
              pen.line_to(x + (dest.x + dest.width/2) * @scale, y + (dest.y + dest.height/2) * @scale)
            end
            canvas.stroke(path, color, V::Stroke.new(width: 1.5))
          end
        end)
      end
    end
  end

  class UIBuilder
    @review = false
    @review_panel = H.row(wrap: true)

    private def preview_dimensions
      w, h = DEVICES[@device]
      w, h = h, w if @rotated
      {w // @density, h // @density}
    end

    private def resize_preview
      @canvas.device(*preview_dimensions)
    end

    private def compare_device
      choices = DEVICES.keys.reject(@device)
      @compare = @compare.try { |device| choices[(choices.index(device) || -1) + 1]? } || (@compare ? nil : choices.first)
      @comparison.close
      @comparison.entity << @comparison.entity[U::Style].with_display(!!@compare)
      @compare.try { |device| @comparison.device(*DEVICES[device]) }
    end

    private def review_controls
      @review_panel.children.to_a.each(&.kill!)
      return unless @review
      @review_panel << button(@compare || "Compare", "compare", !!@compare) { compare_device }
      @review_panel << button("Rotate", "rotate", @rotated) { @rotated = !@rotated; resize_preview }
      @review_panel << button("#{@density}× DPI", "density", @density > 1) { @density = @density % 3 + 1; resize_preview }
      @review_panel << button("Safe area", "safe", @canvas.safe_area?) { @canvas.safe_area = !@canvas.safe_area? }
      @review_panel << button("Long text", "expand", @canvas.expanded_text?) { @canvas.expanded_text = !@canvas.expanded_text? }
      @review_panel << button("Focus", "focus-map", @canvas.focus_map?) { @canvas.toggle_focus }
      @review_panel << button("Reduce motion", "motion", @canvas.reduced_motion?) { @canvas.reduced_motion = !@canvas.reduced_motion? }
      @review_panel << button("Issues (#{@canvas.issues.size})", "issues", @sections.includes?("Issues")) do
        @sections.delete("Issues") unless @sections.add?("Issues")
        @seen = nil
      end
    end

    private def review_issues
      return unless @review
      section("Issues") do
        panel << H.text_label(context.font, "No issues detected", muted: true) if @canvas.issues.empty?
        @canvas.issues.first(50).each do |id, message|
          panel << button("#{id} · #{message}", "issue:#{id}:#{message}") do
            select_node(id)
            @canvas.selected = @selected
            @canvas.frame_selection
          end
        end
      end
    end
  end
end
