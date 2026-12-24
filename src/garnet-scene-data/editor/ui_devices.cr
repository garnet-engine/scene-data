module Garnet::Editor
  class UIBuilder
    # Physical edges in native orientation, clockwise from the left.
    # The presets are examples. Designers can enter measured device values.
    private alias Edges = Tuple(Int32, Int32, Int32, Int32)
    private DEFAULT_EDGES = {
      "Desktop" => {40, 24, 40, 24},
      "Phone"   => {0, 47, 0, 34},
      "Tablet"  => {0, 24, 0, 20},
      "HD"      => {96, 54, 96, 54},
    }
    @device_pixels = {} of String => Tuple(Int32, Int32)
    @device_edges = {} of String => Edges
    @rotated_edges = {} of String => Edges
    @inset_panel = H.row(wrap: true, gap: 8_f32)
    @editing_insets = false
    @inset_form : UInt64?

    private DENSITIES = {100, 125, 150, 175, 200, 300}

    private def density_menu
      anchor = nil.as(Entity?)
      caption = "#{@density.to_s.rchop(".0")}× DPI"
      trigger = anchor = H.icon_label_button(context.font, Icons::CHEVRON_DOWN, caption,
        variant: :quiet, icon_size: 10_f32, marked: @density != 1, test_id: "ui-density") do
        close_review_menu
        popup = @review_menu = U::Widgets.popover(view, anchor.as(Entity), 124_f32, DENSITIES.size * 26_f32 + 10, modal: true)
        popup << U::BoxStyle.new(fill: H::CARD_BG, radius: 4_f32)
        list = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 4)))
        DENSITIES.each do |percent|
          ratio = percent / 100_f32
          list << button("#{percent}%", "density:#{percent}", @density == ratio) do
            popup << U::Shown.new(false)
            @density = ratio
            resize_preview
          end
        end
        popup << list
        popup << U::Shown.new(true)
      end
      @review_panel << trigger
    end

    private def device_edges(name, rotated)
      return @rotated_edges[name] if rotated && @rotated_edges.has_key?(name)
      left, top, right, bottom = @device_edges[name]? || DEFAULT_EDGES[name]
      rotated ? {bottom, left, top, right} : {left, top, right, bottom}
    end

    private def preview_insets(name, primary)
      pixels = device_edges(name, primary && @rotated)
      scale = primary ? @density : 1
      U::ContentInsets.new(*pixels.map { |value| value.to_f32 / scale })
    end

    private def device_pixels(name)
      @device_pixels[name]? || DEVICES[name]
    end

    private def valid_edges?(size, edges)
      width, height = size
      return false unless width.in?(16..8192) && height.in?(16..8192) && width * height <= 16_777_216
      left, top, right, bottom = edges
      # Leave at least one logical unit at every density, even after
      # rounding the viewport down to a whole number of units.
      edges.all?(&.in?(0..{width, height}.max)) &&
        left + right <= width // 3 * 3 - 3 && top + bottom <= height // 3 * 3 - 3
    end

    private def restore_insets(state)
      @device_pixels.clear
      @device_edges.clear
      @rotated_edges.clear
      each_saved_edges(state, "device_insets") do |name, edges|
        size = restored_pixels(state, name)
        store_profile(name, size, edges) if valid_edges?(size, edges)
      end
      each_saved_edges(state, "rotated_insets") do |name, edges|
        next unless @device_edges.has_key?(name)
        width, height = device_pixels(name)
        @rotated_edges[name] = edges if valid_edges?({height, width}, edges)
      end
      refresh_dimensions
    end

    private def each_saved_edges(state, key, &)
      state[key]?.try(&.as_h?).try &.each do |name, data|
        next unless DEVICES.has_key?(name)
        values = data.as_a? || next
        next unless values.size == 4
        edges = {0, 1, 2, 3}.map { |index| values[index].as_i64?.try { |pixel| pixel.in?(0..8192) ? pixel.to_i : -1 } || -1 }
        yield name, edges
      end
    end

    private def restored_pixels(state, name)
      values = state["device_pixels"]?.try(&.as_h?).try(&.[name]?).try(&.as_a?)
      return DEVICES[name] unless values && values.size == 2
      {0, 1}.map { |index| values[index].as_i64?.try { |pixel| pixel.in?(16..8192) ? pixel.to_i : -1 } || -1 }
    end

    private def store_profile(name, size, edges)
      @device_edges[name] = edges
      if size == DEVICES[name]
        @device_pixels.delete(name)
      else
        @device_pixels[name] = size
      end
    end

    private def refresh_dimensions
      resize_preview
      configure_references if @device_grid || @compare
      @seen = nil
    end

    private def valid_profile?(size, native, rotated)
      return false unless valid_edges?(size, native)
      rotated.nil? || valid_edges?({size[1], size[0]}, rotated)
    end

    private def apply_insets(fields, separate = false)
      values = {0, 1, 2, 3}.map { |index| fields[index].buffer.text.strip.to_i? || -1 }
      left, top, right, bottom = values
      native = @rotated ? {top, right, bottom, left} : values
      width, height = {4, 5}.map { |index| fields[index].buffer.text.strip.to_i? || -1 }
      size = @rotated ? {height, width} : {width, height}
      independent = @rotated && (separate || @rotated_edges.has_key?(@device))
      native = device_edges(@device, false) if independent
      rotated = independent ? values : @rotated_edges[@device]?
      unless valid_profile?(size, native, rotated)
        @notice = "Use 16–8192 px per side, up to 16 MP. Leave space at 3× DPI."
        @error = true
        @seen = nil
        return
      end
      @inset_form = nil
      store_profile(@device, size, native)
      @rotated_edges[@device] = values if independent
      refresh_dimensions
      @notice = ""
      @error = false
    end

    private def inset_controls
      panel = @inset_panel
      visible = @review && @canvas.safe_area? && @editing_insets
      # Keep the draft and keyboard focus through unrelated trace refreshes.
      key = {visible, @device, @rotated, @device_edges[@device]?, @rotated_edges[@device]?, device_pixels(@device)}.hash
      return if @inset_form == key
      @inset_form = key
      panel << panel[U::Style].with_display(visible)
      panel.children.to_a.each(&.kill!)
      return unless visible
      panel << H.text_label(context.font, "#{@device} · px", muted: true)
      fields = [] of U::TextField
      edges = device_edges(@device, @rotated)
      width, height = device_pixels(@device)
      values = edges.to_a + (@rotated ? [height, width] : [width, height])
      %w[Left Top Right Bottom Width Height].each_with_index do |side, index|
        group = H.row
        group << H.text_label(context.font, side)
        field, input = H.text_input(context.font, values[index].to_s, width: 46_f32,
          name: "#{side} in pixels", test_id: "ui-inset:#{side.downcase}") { |_| apply_insets(fields) }
        fields << field
        group << input
        panel << group
      end
      panel << button("Apply", "insets-apply", variant: :default) { apply_insets(fields) }
      if @rotated
        if @rotated_edges.has_key?(@device)
          panel << button("Link to original", "insets-link") do
            @rotated_edges.delete(@device)
            refresh_dimensions
            @notice = ""
            @error = false
          end
        else
          panel << button("Apply rotated only", "insets-rotated") { apply_insets(fields, separate: true) }
        end
      end
      panel << button("Reset", "insets-reset") do
        @inset_form = nil
        @device_edges.delete(@device)
        @rotated_edges.delete(@device)
        @device_pixels.delete(@device)
        refresh_dimensions
        @notice = ""
        @error = false
      end
    end
  end
end
