module Garnet::Editor
  class UICanvas
    def reference_guides(source : UICanvas?)
      @guides = source.try(&.guides?) || false
      @focus_map = source.try(&.focus_map?) || false
    end
  end

  class UIBuilder
    @device_grid = false
    @canvases : Array(UICanvas)
    @device_slots = [] of Entity
    @device_headers = [] of Entity
    @second_row : Entity?
    @grid_key : UInt64?

    # Slot zero owns the editing gestures. Other slots keep their own root,
    # router and camera. Only visible slots have mounted preview documents.
    def preview_views
      views = [{@device, @canvas}]
      if @device_grid
        DEVICES.keys.reject(@device).each_with_index do |name, index|
          views << {name, @canvases[index + 1]}
        end
      elsif name = comparison_name
        views << {name, @comparison}
      end
      views
    end

    private def sync_preview_selection
      preview_views.each do |_, canvas|
        canvas.selected = @selected
        canvas.selected_layers = @multi.dup
        canvas.reference_guides(@device_grid ? @canvas : nil) unless canvas == @canvas
      end
    end

    private def preview_panel(direction)
      U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: direction,
        grow: 1, basis: 0, min_height: 0, min_width: 0, gap: 6)))
    end

    private def canvas_grid
      stage = preview_panel(L::Direction::Column)
      @canvases.each_slice(2).with_index do |pair, index|
        row = preview_panel(L::Direction::Row)
        @second_row = row if index == 1
        pair.each do |canvas|
          slot = preview_panel(L::Direction::Column)
          header = H.row
          @device_headers << header
          @device_slots << slot
          slot << header
          slot << canvas.entity
          row << slot
        end
        stage << row
      end
      refresh_grid
      stage
    end

    private def refresh_grid
      return if @device_slots.empty?
      key = {@device_grid, @device, @compare, preview_dimensions, @device_pixels}.hash
      return if @grid_key == key
      @grid_key = key
      @second_row.try { |row| row << row[U::Style].with_display(@device_grid) }
      views = preview_views
      @device_slots.each_with_index do |slot, index|
        slot << slot[U::Style].with_display(index < views.size)
        header = @device_headers[index]
        header << header[U::Style].with_display(@device_grid)
        header.children.to_a.each(&.kill!)
        next unless @device_grid
        name = views[index][0]
        primary = index == 0
        size = primary ? preview_dimensions : device_pixels(name)
        tooltip = primary ? "Fit the primary preview" : "Make #{name} the primary preview"
        header << H.text_label(context.font, "Primary", size: 11_f32, color: H::ACCENT) if primary
        header << H.action_button(context.font, name, marked: primary, variant: :quiet, tooltip: tooltip, test_id: "ui-grid:#{name}") do
          primary ? @canvas.fit : choose_device(name)
        end
        header << H.flex_label(context.font, size.join(" × "), size: 11_f32, color: H::MUTED)
      end
    end

    private def choose_device(name)
      return if @device == name
      @compare = @device if @compare == name && !@match_preview
      @device = name
      @baseline_index = 0
      @canvas.device(*preview_dimensions)
      configure_references
    end

    private def device_grid(active)
      return if active == @device_grid
      @device_grid = active
      @baseline_index = 0
      clear_pixel_review
      @canvas.fit
      configure_references
    end

    private def configure_references
      @canvases.skip(1).each(&.close)
      preview_views.each_with_index do |(name, canvas), index|
        next if index == 0
        canvas.device(*(!@device_grid && @match_preview ? preview_dimensions : device_pixels(name)))
      end
      @seen = nil
    end

    private def mount_references(data, theme, schema, shared)
      preview_views.each do |name, canvas|
        next if canvas == @canvas
        matched = !@device_grid && @match_preview
        device = matched ? @device : name
        canvas.pixel_scale = matched ? @density : 1_f32
        canvas.device_insets = preview_insets(device, matched)
        canvas.safe_area = @canvas.safe_area?
        canvas.text_percent = @canvas.text_percent
        canvas.expanded_text = @canvas.expanded_text?
        canvas.reduced_motion = @canvas.reduced_motion?
        canvas.forced_state = @canvas.forced_state
        if @device_grid
          canvas.mount(data, theme, context, shared, device, @catalogs, @locale, @locale_direction)
        else
          samples = @compare_scenario ? scenario_data(schema, @compare_scenario) : shared
          canvas.mount(data, theme, context, samples, device, @catalogs, @compare_locale || @locale, @compare_direction)
        end
      end
    end
  end
end
