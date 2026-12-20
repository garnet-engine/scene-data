module Garnet::Editor
  class UIBuilder
    # Values are measured from the start of the gesture to avoid accumulating
    # rounding errors. A mixed selection keeps each layer's own starting value.
    private class StyleDrag
      getter key : String, group : String?, variant : String
      getter values = {} of String => JSON::Any
      getter origin = 0_f32
      @pending = false

      def initialize(@key, @group, @variant, @starts : Hash(String, Float64), @percent : Bool)
      end

      def start(@origin : Float32)
        @values.clear
        @pending = false
      end

      def move(distance, fine)
        step = case key
               when "opacity"        then 0.01
               when "grow", "shrink" then 0.1
               else                       1.0
               end
        delta = distance * step * (fine ? 0.1 : 1.0)
        updates = {} of String => JSON::Any
        @starts.each do |id, initial|
          value = limit(initial + delta)
          next if value == initial || distance.zero?
          updates[id] = @percent ? JSON::Any.new("#{value}%") : JSON::Any.new(value)
        end
        return false if updates == @values
        @values = updates
        @pending = true
      end

      private def limit(value)
        case key
        when "opacity"                         then value.clamp(0.0, 1.0).round(3)
        when "max_lines"                       then value.round.clamp(1.0, 4096.0)
        when "font_size"                       then value.clamp(0.1, 4096.0).round(3)
        when "line_height"                     then value.clamp(0.1, 16384.0).round(3)
        when "x", "y", .starts_with?("margin") then value.round(3)
        else                                        {value, 0.0}.max.round(3)
        end
      end

      def consume_pending?
        pending = @pending
        @pending = false
        pending
      end

      def preview(root)
        UIDocument.walk(root) do |node, _|
          next unless value = @values[node["id"].as_s]?
          style = (group = @group) ? node[group][@variant] : node["style"]
          style.as_h[@key] = value
        end
      end
    end

    @style_drag : StyleDrag?
    @selected_styles = {} of String => Hash(String, JSON::Any)

    private def numeric_drag(key, value, id, group, variant)
      return if @canvas.testing? || key.in?("background", "foreground", "border_color")
      return unless value
      percent = value.to_s.ends_with?("%")
      starts = {} of String => Float64
      targets = @multi.size > 1 ? @multi : [id]
      targets.each do |target|
        return if @locked.includes?(target)
        raw = @multi.size > 1 ? @selected_styles[target]?.try(&.[key]?) : value
        return unless raw && raw.to_s.ends_with?("%") == percent
        number = raw.to_s.rchop('%').to_f? || return
        return unless number.finite?
        starts[target] = number
      end
      StyleDrag.new(key, group, variant, starts, percent)
    end

    private def drag_label(label, input, drag, name)
      interaction = U::Interaction.new(focusable: false)
      label << U::Interactive.new(interaction)
      label << U::CursorHint.new(:resize_horizontal, :resize_horizontal)
      label << FieldDoc.new("Drag horizontally to adjust #{name}. Hold Shift for fine changes.")
      label << U::Semantics.new(:text, "Adjust #{name}", test_id: "ui-drag:#{drag.key}")
      original = input.buffer.text
      owner = @seen
      revision = @revision
      interaction.on(:pointer_down) do |event|
        if (point = event.local_position) && owner == @seen
          drag.start(point[0])
          @style_drag = drag
        end
      end
      interaction.on(:pointer_move) do |event|
        next unless @style_drag.same?(drag) && (point = event.local_position)
        next unless drag.move(point[0] - drag.origin, event.modifiers.shift?)
        input.buffer.replace_all(drag.values[@selected]?.try(&.to_s) || original)
      end
      interaction.on(:pointer_cancel) { |_| finish_drag(drag, false) }
      interaction.on(:pointer_up) { |event| event.defer { finish_drag(drag, owner == @seen && revision == current.try(&.document.revision)) } }
    end

    private def finish_drag(drag, commit)
      return unless @style_drag.same?(drag)
      @style_drag = nil
      @seen = nil
      return if !commit || drag.values.empty?
      file = current || return
      if group = drag.group
        id, value = drag.values.first
        patch_variant(id, group, drag.variant, {drag.key => value})
      else
        operations = drag.values.map do |id, value|
          JSON.parse({op: "set_style", id: id, values: {drag.key => value}}.to_json)
        end
        apply_edits(file, operations)
        note("")
      end
    rescue error
      problem(error)
    end

    # At most one transient mount per editor frame. Neither the asset nor
    # its undo history is changed until release. Discard on any outside edit.
    private def preview_drag(doc)
      drag = @style_drag || return
      return unless doc.is_a?(UIDocument) && drag.consume_pending?
      @mounted = @environment = nil
      if !@component && !drag.group && @multi.size <= 1 && (id = @selected)
        if style = doc.preview_layout(id, drag.key, drag.values[id]?)
          return if patch_previews(id, style)
        end
      end
      data = working_tree(doc.tree)
      drag.preview(data["root"])
      preview(data)
    end
  end
end
