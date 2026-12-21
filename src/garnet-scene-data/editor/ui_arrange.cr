module Garnet::Editor
  # Work in laid-out coordinates, then apply the displacement to the local
  # offset. This keeps margins, parent offsets and percentage sizes intact.
  class UIArrangement
    record Item, id : String, start : Float32, size : Float32, offset : Float32, reverse : Bool = false do
      def finish
        start + size
      end
    end

    getter key : String
    @items : Array(Item)
    @first : Float32
    @last : Float32

    def initialize(@key, items : Array(Item))
      @items = items.sort_by { |item| {item.start, item.finish, item.id} }
      @first = @items.first.start
      @last = @items.max_of(&.finish)
    end

    def measurement
      axis = key.upcase
      midpoint = (@first + @last) / 2
      return "#{axis} centers aligned" if @items.all? { |item| (item.start + item.size / 2 - midpoint).abs < 0.01 }
      return "#{axis} starts aligned" if @items.all? { |item| (item.start - @first).abs < 0.01 }
      return "#{axis} ends aligned" if @items.all? { |item| (item.finish - @last).abs < 0.01 }
      low, high = @items.each_cons_pair.minmax_of { |left, right| right.start - left.finish }
      if high < 0
        "#{axis} overlap #{range_label(-high, -low)}"
      else
        "#{axis} gap #{range_label(low, high)}"
      end
    end

    private def range_label(low, high)
      value = low.round(2).to_s.rchop(".0")
      value += " to #{high.round(2).to_s.rchop(".0")}" if (high - low).abs >= 0.01
      value
    end

    def distribute?
      @items.size >= 3 && @last == @items.last.finish && @last - @first >= @items.sum(&.size)
    end

    def operations(action)
      changes = [] of JSON::Any
      return changes if action == :space && !distribute?
      gap = (@last - @first - @items.sum(&.size)) / (@items.size - 1)
      cursor = @first
      @items.each_with_index do |item, index|
        target = case action
                 when :start  then @first
                 when :center then (@first + @last - item.size) / 2
                 when :end    then @last - item.size
                 when :space
                   position = cursor
                   cursor += item.size + gap
                   next if index.zero? || index == @items.size - 1
                   position
                 else raise ArgumentError.new("Unknown alignment")
                 end
        delta = target - item.start
        next if delta.abs < 0.0001
        changes << JSON.parse({op: "set_style", id: item.id, values: {@key => (item.offset + (item.reverse ? -delta : delta)).round(4)}}.to_json)
      end
      changes
    end
  end

  class UIBuilder
    private def arrange_controls(root, id)
      return if @canvas.testing?
      parent = parent_of(root, id)
      nodes = parent.try(&.["children"].as_a.select { |child| @multi.includes?(child["id"].as_s) })
      return arrange_hint("Select siblings to align layers") unless parent && nodes && nodes.size == @multi.size
      return arrange_hint("Unlock layers to align them") if @multi.any? { |key| @locked.includes?(key) }
      frame = @canvas.frame || return
      layers = frame.elements.select { |entry| @multi.includes?(entry[1]) && entry[3].width > 0 && entry[3].height > 0 }
      return arrange_hint("Select visible layers to align them") unless layers.size == @multi.size
      if parent["type"].as_s.in?("stack", "tabs", "collection") || layers.any? { |layer| !layer[0][U::Style].layout.absolute? }
        return flow_hint(parent["id"].as_s)
      end

      axis_controls(nodes, layers)
    end

    private def axis_controls(nodes, layers)
      row = H.row(wrap: true, gap: 10_f32)
      details = H.row(wrap: true, gap: 14_f32)
      {"x", "y"}.each do |key|
        horizontal = key == "x"
        axis = UIArrangement.new(key, layers.map do |node, name, _, box|
          layout = node[U::Style].layout
          horizontal ? UIArrangement::Item.new(name, box.x, box.width, layout.x, layout.pin_right?) : UIArrangement::Item.new(name, box.y, box.height, layout.y, layout.pin_bottom?)
        end)
        overridden = nodes.any? { |item| item["sizes"]?.try(&.[@device.downcase]?).try(&.[key]?) }
        arrange_buttons(row, axis, horizontal, overridden)
        info = overridden ? "#{key.upcase} overridden" : axis.measurement
        details << H.text_label(context.font, info, muted: true, size: 11_f32)
      end
      panel << row
      panel << details
    end

    private def flow_hint(parent_id)
      row = H.row
      row << H.flex_label(context.font, "Parent controls layout", color: H::MUTED, size: 12_f32)
      row << button("Edit parent", "layout-parent", variant: :default) do
        @sections << "Layout"
        select_node(parent_id)
      end
      panel << row
    end

    private def arrange_hint(text)
      panel << H.text_label(context.font, text, muted: true, size: 11_f32)
    end

    private def arrange_buttons(row, axis, horizontal, overridden)
      names = horizontal ? {"Align left", "Center horizontally", "Align right", "Space horizontally"} : {"Align top", "Center vertically", "Align bottom", "Space vertically"}
      revision = @revision
      owner = @seen
      group = H.row(gap: 2_f32)
      {:start, :center, :end, :space}.each_with_index do |action, index|
        enabled = !overridden && (action != :space || axis.distribute?)
        icon = Icons::ARRANGE[horizontal ? index : index + 4]
        group << H.icon_button(icon, names[index], size: 26_f32, icon_size: 15_f32, enabled: enabled, color: enabled ? H::FG : Color.hex(0x555e6a),
          test_id: "ui-arrange:#{axis.key}:#{action}") do
          arrange_layers(axis, action, revision) if owner == @seen
        end
      end
      row << group
    end

    private def arrange_layers(axis, action, revision)
      file = current || return
      return note("Selection changed. Try again.", true) unless file.document.revision == revision
      operations = axis.operations(action)
      return if operations.empty?
      apply_edits(file, operations)
      note("")
    rescue error
      problem(error)
    end
  end
end
