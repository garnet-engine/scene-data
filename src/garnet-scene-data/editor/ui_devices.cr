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
    @device_edges = {} of String => Edges
    @inset_panel = H.row(wrap: true, gap: 8_f32)
    @editing_insets = false
    @inset_form : UInt64?

    private def device_edges(name, rotated)
      left, top, right, bottom = @device_edges[name]? || DEFAULT_EDGES[name]
      rotated ? {bottom, left, top, right} : {left, top, right, bottom}
    end

    private def preview_insets(name, primary)
      pixels = device_edges(name, primary && @rotated)
      scale = primary ? @density : 1
      U::ContentInsets.new(*pixels.map { |value| value.to_f32 / scale })
    end

    private def valid_edges?(name, edges)
      width, height = DEVICES[name]
      left, top, right, bottom = edges
      # Leave at least one logical unit at every density, even after
      # rounding the viewport down to a whole number of units.
      edges.all?(&.in?(0..{width, height}.max)) &&
        left + right <= width // 3 * 3 - 3 && top + bottom <= height // 3 * 3 - 3
    end

    private def restore_insets(state)
      @device_edges.clear
      state["device_insets"]?.try(&.as_h?).try &.each do |name, data|
        next unless DEVICES.has_key?(name)
        values = data.as_a? || next
        next unless values.size == 4
        edges = {0, 1, 2, 3}.map { |index| values[index].as_i64?.try { |pixel| pixel.in?(0..Int32::MAX) ? pixel.to_i : -1 } || -1 }
        @device_edges[name] = edges if valid_edges?(name, edges)
      end
    end

    private def apply_insets(fields)
      values = {0, 1, 2, 3}.map { |index| fields[index].buffer.text.strip.to_i? || -1 }
      left, top, right, bottom = values
      native = @rotated ? {top, right, bottom, left} : values
      unless valid_edges?(@device, native)
        @notice = "Use nonnegative whole pixels and leave space at 3× DPI"
        @error = true
        @seen = nil
        return
      end
      @inset_form = nil
      @device_edges[@device] = native
      @notice = ""
      @error = false
      @seen = nil
    end

    private def inset_controls
      panel = @inset_panel
      visible = @review && @canvas.safe_area? && @editing_insets
      # Keep the draft and keyboard focus through unrelated trace refreshes.
      key = {visible, @device, @rotated, @device_edges[@device]?}.hash
      return if @inset_form == key
      @inset_form = key
      panel << panel[U::Style].with_display(visible)
      panel.children.to_a.each(&.kill!)
      return unless visible
      panel << H.text_label(context.font, "#{@device} · px", muted: true)
      fields = [] of U::TextField
      edges = device_edges(@device, @rotated)
      %w[Left Top Right Bottom].each_with_index do |side, index|
        group = H.row
        group << H.text_label(context.font, side)
        field, input = H.text_input(context.font, edges[index].to_s, width: 46_f32,
          name: "#{side} inset in pixels", test_id: "ui-inset:#{side.downcase}") { |_| apply_insets(fields) }
        fields << field
        group << input
        panel << group
      end
      panel << button("Apply", "insets-apply", variant: :default) { apply_insets(fields) }
      panel << button("Reset", "insets-reset") do
        @inset_form = nil
        @device_edges.delete(@device)
        @notice = ""
        @error = false
        @seen = nil
      end
    end
  end
end
