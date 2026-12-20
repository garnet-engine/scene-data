require "digest/sha256"

module Garnet::Editor
  # Snapshot resolved, visible widgets. Entity handles and binding fingerprints
  # belong to a single mount and cannot identify a widget across editor runs.
  class UIReviewBaseline
    include JSON::Serializable

    alias Fields = Hash(String, String)
    record Difference, key : String, before : String, after : String
    record Change, id : String, kind : String, details : Array(Difference)

    getter profile : Fields
    getter widgets : Hash(String, Fields)

    def initialize(@profile, frame : UI::Frame)
      @widgets = {} of String => Fields
      frame.elements.each do |node, id, _, box|
        raise ArgumentError.new("Duplicate visible widget ID #{id}") if @widgets.has_key?(id)
        @widgets[id] = describe_widget(node, box)
      end
    end

    private def describe_widget(node, box)
      style = node[UI::Style]
      paint = node[UI::BoxStyle]?
      fields = {
        "X" => number(box.x), "Y" => number(box.y), "Width" => number(box.width), "Height" => number(box.height),
        "Direction" => node[UI::Box].writing_direction.to_s, "Enabled" => style.enabled?.to_s,
      }
      fill = paint.try(&.fill) || style.background
      fields["Background"] = fill.to_hex if fill.is_a?(Garnet::Color)
      if paint
        fields["Radius"] = number(paint.radius)
        fields["Opacity"] = number(paint.opacity)
      end
      if semantics = node[UI::Semantics]?
        fields["Role"] = semantics.role.to_s
        semantics.label.try { |name| fields["Accessible name"] = name }
        semantics.test_id.try { |key| fields["Test ID"] = key }
      end
      if label = node[UI::Caption]?.try(&.label) || node[UI::RichCaption]?.try(&.label)
        fields["Text"] = label.is_a?(UI::Label) ? label.text : label.spans.join { |span| span.icon_name.try { |name| "[#{name}]" } || span.text }
        fields["Font size"] = number(label.size)
        fields["Foreground"] = label.color.to_hex
      end
      fields
    end

    private def number(value)
      value.round(2).to_s.rchop(".0")
    end

    def changes_since(previous : self)
      raise ArgumentError.new("Baseline profile mismatch") unless previous.profile == @profile
      changes = [] of Change
      @widgets.each do |id, fields|
        unless before = previous.widgets[id]?
          changes << Change.new(id, "Added", [] of Difference)
          next
        end
        details = (fields.keys | before.keys).compact_map do |key|
          a, b = before[key]?, fields[key]?
          Difference.new(key, a || "-", b || "-") unless a == b
        end
        changes << Change.new(id, "Changed", details) unless details.empty?
      end
      previous.widgets.each_key do |id|
        changes << Change.new(id, "Removed", [] of Difference) unless @widgets.has_key?(id)
      end
      changes
    end

    def path(root)
      File.join(root, ".garnet", "ui-baselines", "#{Digest::SHA256.hexdigest(@profile.to_json)}.json")
    end

    def save(path, expected)
      current = File.read(path) if File.exists?(path)
      if current != expected
        raise ArgumentError.new("Baseline changed on disk. Reopen Baselines to compare again.")
      end
      Dir.mkdir_p(File.dirname(path))
      Editor.write_atomic(path, &.puts(to_pretty_json))
    end
  end

  class UICanvas
    def baseline_profile
      bounds = safe_bounds
      {
        "size"           => "#{@width.to_i} × #{@height.to_i}",
        "safe"           => {bounds.x, bounds.y, bounds.width, bounds.height}.join(","),
        "direction"      => @writing_direction.to_s,
        "text_scale"     => @text_percent.to_s,
        "expanded"       => expanded_text?.to_s,
        "reduced_motion" => reduced_motion?.to_s,
        "pages"          => @page_paths.values.flatten.map(&.[0].current).uniq!.sort!.to_json,
      }
    end
  end

  class UIBuilder
    @baseline_index = 0
    @baseline_page = 0
    @baseline_path : String?
    @baseline_confirmation : Tuple(String, String, UInt64)?
    private BASELINE_PAGE_SIZE = 6

    private def baseline_controls
      return if @canvas.testing? || @motion_open || @flow_open || !@canvas.frame
      return unless current.try(&.document).as?(UIDocument).try(&.kind) == "ui"
      @review_panel << button("Baselines", "baselines", @sections.includes?("Baselines")) do
        @sections.delete("Baselines") unless @sections.add?("Baselines")
        @baseline_confirmation = @seen = nil
      end
    end

    private def review_baselines
      return if @canvas.testing? || @motion_open || @flow_open || !@sections.includes?("Baselines")
      project = context.session.try(&.project) || return
      section("Baselines") do
        views = preview_views
        @baseline_index = 0 unless views[@baseline_index]?
        if views.size > 1
          tabs = H.row(wrap: true)
          views.each_with_index do |(name, _), index|
            key = @device_grid ? "device:#{name}" : (index == 0 ? "primary" : "other")
            tabs << button(name, "baseline-#{key}", index == @baseline_index) { @baseline_index = index; @seen = nil }
          end
          panel << tabs
        end
        name, canvas = views[@baseline_index]
        frame = canvas.frame || next
        profile = review_profile(canvas, name)
        summary = "#{profile["device"]} · #{profile["size"]} · #{profile["locale"].presence || "Source"} · #{profile["direction"]}"
        panel << H.flex_label(context.font, summary, size: 12_f32, color: H::MUTED)
        show_baseline(project.root, canvas, UIReviewBaseline.new(profile, frame))
      end
    end

    private def review_profile(canvas, name)
      other = !@device_grid && canvas == @comparison
      profile = canvas.baseline_profile
      profile["version"] = "1"
      profile["screen"] = @active_reference.to_s
      profile["component"] = @component.to_s
      profile["device"] = other ? comparison_device.to_s : name
      locale = other ? @compare_locale || @locale : @locale
      profile["locale"] = locale.to_s
      profile["fallback"] = @catalogs.fallback.to_s if locale
      profile["scenario"] = (other ? @compare_scenario || @scenario : @scenario).to_s
      if state = canvas.forced_state
        profile["state"] = state
        profile["layer"] = @selected.to_s
      end
      profile
    end

    private def show_baseline(root, canvas, snapshot)
      path = snapshot.path(root)
      heading(panel, "Rendered pixels")
      pixel_controls(canvas, path)
      heading(panel, "Widget properties")
      if path != @baseline_path
        @baseline_path = path
        @baseline_confirmation = nil
        @baseline_page = 0
      end
      unless File.exists?(path)
        panel << button("Save baseline", "baseline-save", false, :default) { save_baseline(snapshot, path, nil) }
        return
      end
      contents = File.read(path)
      changes = snapshot.changes_since(UIReviewBaseline.from_json(contents))
      if changes.empty?
        label = H.text_label(context.font, "Matches baseline · #{snapshot.widgets.size} widgets")
        label << U::Semantics.new(:text, "Matches baseline", test_id: "ui-baseline-match")
        panel << label
        return
      end
      baseline_actions(snapshot, path, contents, changes.size)
      baseline_list(canvas, changes)
    rescue error : JSON::ParseException | ArgumentError | File::Error
      label = H.text_label(context.font, "Cannot read baseline", muted: true)
      label << U::Semantics.new(:text, "Cannot read baseline", test_id: "ui-baseline-error")
      label << FieldDoc.new("#{path} · #{error.message}")
      panel << label
    end

    private def baseline_actions(snapshot, path, contents, count)
      confirmation = {path, contents, snapshot.widgets.hash}
      line = H.row
      if @baseline_confirmation == confirmation
        line << H.text_label(context.font, "Replace baseline?")
        line << button("Replace", "baseline-confirm", false, :default) { save_baseline(snapshot, path, contents) }
        line << button("Cancel", "baseline-cancel") { @baseline_confirmation = @seen = nil }
      else
        @baseline_confirmation = nil
        line << H.text_label(context.font, count == 1 ? "1 difference" : "#{count} differences")
        line << H.spacer
        line << button("Update baseline", "baseline-update", false, :default) { @baseline_confirmation = confirmation; @seen = nil }
      end
      panel << line
    end

    private def save_baseline(snapshot, path, previous)
      snapshot.save(path, previous)
      @baseline_confirmation = nil
      note("Baseline saved")
    rescue error
      problem(error)
    end

    private def baseline_list(canvas, changes)
      pages = (changes.size + BASELINE_PAGE_SIZE - 1) // BASELINE_PAGE_SIZE
      @baseline_page = @baseline_page.clamp(0, pages - 1)
      if pages > 1
        line = H.row
        line << button("Previous", "baseline-prev", enabled: @baseline_page > 0) { @baseline_page -= 1; @seen = nil }
        line << H.text_label(context.font, "#{@baseline_page + 1} / #{pages}", muted: true)
        line << button("Next", "baseline-next", enabled: @baseline_page + 1 < pages) { @baseline_page += 1; @seen = nil }
        panel << line
      end
      page = changes[@baseline_page * BASELINE_PAGE_SIZE, BASELINE_PAGE_SIZE]
      if page.any? { |item| !item.details.empty? }
        header = H.row
        %w[Property Saved Current].each { |name| header << H.flex_label(context.font, name, size: 11_f32, color: H::MUTED) }
        panel << header
      end
      page.each { |change| baseline_row(canvas, change) }
    end

    private def baseline_row(canvas, change)
      id = change.id
      removed = change.kind == "Removed"
      title = "#{change.kind} · #{id}"
      details = change.details.map { |item| "#{item.key}   #{item.before} to #{item.after}" }
      icon = removed ? Icons::CLOSE_X : Icons::FIT_SEL
      row = H.icon_label_button(context.font, icon, change.kind, variant: :quiet, height: 24_f32,
        enabled: !removed, icon_size: 12_f32, icon_color: removed ? H::MUTED : H::ACCENT,
        tooltip: ([title] + details).join("\n"), test_id: "ui-baseline-change:#{id}") do
        select_node(id)
        canvas.selected = id
        canvas.frame_selection
      end
      row << U::BoxStyle.new(fill: H::INPUT_BG, radius: 3_f32) if id == @selected
      row << H.flex_label(context.font, id, size: 12_f32, color: removed ? H::MUTED : H::ACCENT)
      panel << row
      change.details.each do |detail|
        line = H.row
        line << H.flex_label(context.font, detail.key, size: 11_f32, color: H::MUTED)
        line << baseline_cell(id, detail.key, "before", detail.before)
        line << baseline_cell(id, detail.key, "after", detail.after)
        panel << line
      end
    end

    private def baseline_cell(id, key, side, value)
      cell = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center, grow: 1_f32,
        basis: 0_f32, min_width: 0_f32, gap: 4_f32), clip: true))
      if key.in?("Background", "Foreground") && (color = Text::RichText.parse_hex_color(value))
        cell << color_chip(color, 12_f32)
      end
      cell << H.flex_label(context.font, value, size: 11_f32, color: side == "before" ? H::MUTED : H::FG)
      cell << U::Semantics.new(:text, value, test_id: "ui-baseline-#{side}:#{id}:#{key}")
      cell << FieldDoc.new(value)
      cell
    end
  end
end
