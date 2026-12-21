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
        measured = audit_size(frame, node, box)
        if node[U::Interactive]? && @width <= 500 && (measured.width < 44 || measured.height < 44)
          @issues << {id, "Touch target under 44 units"}
        end
        if (role = node[U::Semantics]?) && role.role.image? && role.label.to_s.blank?
          @issues << {id, "Missing image description"}
        end
        if label = node[U::Caption]?.try(&.label) || node[U::RichCaption]?.try(&.label)
          audit_caption(node, id, measured, label)
        end
      end
    end

    # Frame elements carry the visible intersection. A partially scrolled
    # row still lays out text at its full height. Retain the visible width
    # so horizontal clipping in a vertical scroller remains detectable.
    private def audit_size(frame, node, box)
      return box if node[U::Box].rect.height <= box.height + 0.5
      height = frame.scroll_content_height(node) || return box
      L::Rect.new(box.x, box.y, box.width, height)
    end

    private def check_bounds(id, box)
      safe = safe_bounds
      if box.width < 1 || box.height < 1
        @issues << {id, "Empty layout"}
      elsif box.x < safe.x - 0.5 || box.y < safe.y - 0.5 ||
            box.x + box.width > safe.x + safe.width + 0.5 || box.y + box.height > safe.y + safe.height + 0.5
        @issues << {id, "Outside safe bounds"}
      end
    end

    # Preview-space line segments follow alignment and the resolved logical insets.
    def text_guides(id : String)
      result = [] of Tuple(Float32, Float32, Float32)
      entry = @frame.try(&.elements.find { |item| item[1] == id }) || return result
      node, _, _, box = entry
      label = node[U::Caption]?.try(&.label) || node[U::RichCaption]?.try(&.label) || return result
      content = caption_rect(node, box)
      lines = label.paragraph(content.width).lines
      lines.each do |line|
        result << {content.x + line.x, content.y + line.baseline, line.width}
      end
      result
    end

    private def caption_rect(node, box)
      geometry = node[U::Box]
      insets = geometry.insets
      width = box.width - insets.horizontal
      height = box.height - insets.vertical
      indicator = node[U::Selected]?.try(&.indicator_width(width, height)) || 0_f32
      left = insets.left + (geometry.writing_direction.ltr? ? indicator : 0_f32)
      L::Rect.new(box.x + left, box.y + insets.top, {width - indicator, 1_f32}.max, height)
    end

    private def audit_caption(node, id, box, label)
      style = node[U::Style]
      content = caption_rect(node, box)
      width = content.width
      paragraph = label.paragraph(width)
      audit_glyphs(paragraph, id)
      @issues << {id, "Text shortened to fit the line limit"} if label.truncated?(width)
      if paragraph.width > width + 1 || paragraph.height > content.height + 1
        @issues << {id, "Text may overflow"}
      end
      if (fill = style.background) && fill.alpha == 1 && label.color.alpha == 1
        low, high = {luminance(label.color), luminance(fill)}.minmax
        ratio = (high + 0.05)/(low + 0.05)
        @issues << {id, "Low text contrast · #{ratio.round(2)} to 1"} if ratio < (label.size >= 24 ? 3 : 4.5)
      end
    end

    # Inspect the actual shaped runs after font fallback. Inline icons
    # have no glyph run. Report each missing cluster only once per widget.
    private def audit_glyphs(paragraph, id)
      missing = Set(String).new
      lines = paragraph.lines
      lines.each do |line|
        line.runs.each do |positioned|
          next unless run = positioned.run
          run.glyphs.each do |glyph|
            next unless glyph.id.zero?
            cluster = run.text.byte_slice(glyph.byte_start, glyph.byte_end - glyph.byte_start)
            next if cluster.blank?
            missing << cluster.chars.map { |char| "U+#{char.ord.to_s(16).upcase.rjust(4, '0')}" }.join(" ")
          end
        end
      end
      return if missing.empty?
      suffix = missing.size > 3 ? " (+#{missing.size - 3})" : ""
      @issues << {id, "Missing glyphs · #{missing.first(3).join(", ")}#{suffix}"}
    end

    private def luminance(color)
      color.red * 0.2126 + color.green * 0.7152 + color.blue * 0.0722
    end

    private FOCUS_WARNING = Color.hex(0xff817d)
    @focus_routes : U::DirectionalFocusMap?
    @focus_issues = [] of Tuple(String, String)

    # Compute once per presented frame, only while the overlay is requested.
    private def focus_routes(frame)
      @focus_routes ||= begin
        map = @router.directional_focus_map
        @focus_issues.clear
        start = map.entry.try(&.[Garnet::Name]?).try(&.value) || "current focus"
        frame.elements.each do |node, id, _, _|
          @focus_issues << {id, "No D-pad route from #{start}"} if map.unreachable.includes?(node)
        end
        map
      end
    end

    def issues
      return @issues unless focus_map? && (frame = @frame)
      focus_routes(frame)
      @focus_issues.empty? ? @issues : @issues + @focus_issues
    end

    private def paint_focus(canvas, frame, x, y)
      map = focus_routes(frame)
      boxes = {} of Entity => L::Rect
      source = map.entry
      frame.elements.each do |node, id, _, rect|
        next unless map.routes.has_key?(node)
        source = node if !testing? && id == @selected
        boxes[node] = L::Rect.new(x + rect.x * @scale, y + rect.y * @scale, rect.width * @scale, rect.height * @scale)
      end
      boxes.each do |node, box|
        color = map.unreachable.includes?(node) ? FOCUS_WARNING : (node == source ? ACCENT : GUIDE)
        canvas.stroke(V::Path.rect(box.x, box.y, box.width, box.height), color, V::Stroke.new(width: 2))
      end
      return unless source && (origin = boxes[source]?)
      map.routes[source].each do |direction, target|
        next unless dest = boxes[target]?
        paint_route(canvas, origin, dest, direction) unless source == target
      end
    end

    # The exit edge identifies the input direction, even when the route wraps.
    # Draw the arrowhead outside the destination to keep its caption legible.
    private def paint_route(canvas, origin, dest, direction)
      horizontal = direction.left? || direction.right?
      sign = direction.left? || direction.up? ? -1_f32 : 1_f32
      if horizontal
        sx = origin.x + origin.width * (1 + sign)/2
        sy = origin.y + origin.height/2
        tx = dest.x + dest.width/2
        ty = dest.y
        lane = {origin.y, dest.y}.min - 12
      else
        sx = origin.x + origin.width/2
        sy = origin.y + origin.height * (1 + sign)/2
        tx = dest.x + dest.width
        ty = dest.y + dest.height/2
        lane = {origin.x + origin.width, tx}.max + 12
      end
      path = V::Path.build do |pen|
        pen.move_to(sx, sy)
        if horizontal
          pen.line_to(sx + sign * 8, sy)
          pen.line_to(sx + sign * 8, lane)
          pen.line_to(tx, lane)
          pen.line_to(tx, ty - 2)
          pen.move_to(tx - 4, ty - 7)
          pen.line_to(tx, ty - 2)
          pen.line_to(tx + 4, ty - 7)
        else
          pen.line_to(sx, sy + sign * 8)
          pen.line_to(lane, sy + sign * 8)
          pen.line_to(lane, ty)
          pen.line_to(tx + 2, ty)
          pen.move_to(tx + 7, ty - 4)
          pen.line_to(tx + 2, ty)
          pen.line_to(tx + 7, ty + 4)
        end
      end
      canvas.stroke(path, ACCENT, V::Stroke.new(width: 2))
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
      @comparison.device(*preview_dimensions) if !@device_grid && @compare && @match_preview
    end

    private def comparison_device
      @match_preview ? @device : @compare
    end

    private def compare_directions : Nil
      @review = true
      device_grid(false)
      compare_device unless @compare
      @match_preview = true
      @comparison.device(*preview_dimensions)
      @compare_locale = @compare_scenario = nil
      primary = @locale_direction || @locale.try { |tag| U.writing_direction(tag) } || L::WritingDirection::LTR
      @compare_direction = primary.rtl? ? L::WritingDirection::LTR : L::WritingDirection::RTL
      @seen = nil
    end

    private def comparison_name
      return if @device_grid
      @match_preview ? "Matched" : @compare
    end

    private def compare_device
      @match_preview = false
      choices = DEVICES.keys.reject(@device)
      @compare = @compare.try { |device| choices[(choices.index(device) || -1) + 1]? } || (@compare ? nil : choices.first)
      @baseline_index = 0
      configure_references
    end

    @scenario : String?
    @compare_scenario : String?

    private def show_issues : Nil
      @review = true
      @issue_page = 0
      @sections << "Issues"
      @seen = nil
    end

    private def synchronize_model(name)
      return if @sample_model == name
      @sample_model = name
      reset_scenarios
    end

    private def reset_scenarios
      @binding_filter = ""
      @scenario = @compare_scenario = nil
      @samples.clear
    end

    private def scenario_data(schema, name)
      (name && schema.try(&.scenarios[name]?)) || {} of String => String
    end

    private def scenario_controls
      schema = @canvas.preview_data.try(&.schema) || return
      names = schema.scenarios.keys
      return if names.empty?
      @review_panel << button(@scenario || "Sample data", "scenario", !!@scenario) do
        @scenario = names[(names.index(@scenario) || -1) + 1]?
        @samples.clear
      end
      if other = comparison_name
        @review_panel << button("#{other} · #{@compare_scenario || "Linked"}", "compare-scenario", !!@compare_scenario) do
          @compare_scenario = names[(names.index(@compare_scenario) || -1) + 1]?
        end
      end
    end

    private def review_controls
      close_locale_menu
      @review_panel.children.to_a.each(&.kill!)
      return unless @review
      @review_panel << button("All devices", "all-devices", @device_grid) { device_grid(!@device_grid) }
      unless @device_grid
        @review_panel << button(comparison_name || "Compare", "compare", !!@compare) { compare_device }
      end
      @review_panel << button("Rotate", "rotate", @rotated) { @rotated = !@rotated; resize_preview }
      @review_panel << button("#{@density}× DPI", "density", @density > 1) { @density = @density % 3 + 1; resize_preview }
      @review_panel << button("Safe area", "safe", @canvas.safe_area?) { @canvas.safe_area = !@canvas.safe_area? }
      if @canvas.safe_area?
        @review_panel << button("Insets", "insets", @editing_insets) { @editing_insets = !@editing_insets; @seen = nil }
      end
      @review_panel << button("Text #{@canvas.text_percent}%", "text-size", @canvas.text_percent != 100) do
        sizes = {100, 125, 150, 200}
        @canvas.text_percent = sizes[(sizes.index(@canvas.text_percent) || 0) + 1]? || 100
      end
      @review_panel << button("Long text", "expand", @canvas.expanded_text?) { @canvas.expanded_text = !@canvas.expanded_text? }
      @review_panel << button("Focus", "focus-map", @canvas.focus_map?) { @canvas.toggle_focus }
      @review_panel << button("Reduce motion", "motion", @canvas.reduced_motion?) { @canvas.reduced_motion = !@canvas.reduced_motion? }
      scenario_controls
      locale_controls
      baseline_controls
      @review_panel << button("Issues (#{issue_count})", "issues", @sections.includes?("Issues")) do
        @sections.delete("Issues") unless @sections.add?("Issues")
        @seen = nil
      end
    end

    private ISSUE_PAGE_SIZE = 20
    @issue_page = 0

    private def issue_count
      preview_views.sum { |_, canvas| canvas.issues.size }
    end

    private def issue_pages
      count = (issue_count + ISSUE_PAGE_SIZE - 1) // ISSUE_PAGE_SIZE
      @issue_page = @issue_page.clamp(0, {0, count - 1}.max)
      return if count <= 1
      line = H.row
      line << button("Previous", "issues-prev", enabled: @issue_page > 0) { @issue_page -= 1; @seen = nil }
      line << H.text_label(context.font, "#{@issue_page + 1} / #{count}", muted: true)
      line << button("Next", "issues-next", enabled: @issue_page + 1 < count) { @issue_page += 1; @seen = nil }
      panel << line
    end

    private def review_issues
      return unless @review
      review_baselines
      section("Issues") do
        panel << H.text_label(context.font, "No issues detected", muted: true) if issue_count.zero?
        issue_pages
        first = @issue_page * ISSUE_PAGE_SIZE
        last = {first + ISSUE_PAGE_SIZE, issue_count}.min
        offset = 0
        preview_views.each do |name, canvas|
          count = canvas.issues.size
          ({first - offset, 0}.max...{last - offset, count}.min).each do |index|
            review_issue(canvas, name, index)
          end
          offset += count
        end
      end
    end

    private def review_issue(canvas, device, index)
      id, message = canvas.issues[index]
      prefix = @device_grid || @compare ? "#{device} · " : ""
      panel << button("#{prefix}#{id} · #{message}", "issue:#{device}:#{id}:#{message}") do
        select_node(id)
        canvas.selected = @selected
        canvas.frame_selection
      end
    end
  end
end
