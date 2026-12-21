module Garnet::Editor
  # A local preview owns the gesture until release. Both the crop and the
  # stretch guides use the same transform from logical points to pixels.
  private class UIImageSource
    private alias U = Garnet::UI
    private alias V = Garnet::Vector
    private alias Geometry = U::Declarative::ImageGeometry
    private alias Point = Tuple(Float32, Float32)
    private ACCENT = Color.hex(0xf6b47c)
    private GUIDE  = Color.hex(0x62cacf)
    private SHADE  = Color.hex(0x060a10, 0.63)

    # Absolute edges, with an exclusive end. A crop cannot collapse below a
    # pixel or its fixed borders. Stretch guides may meet in the middle.
    private record Axis, first : Int32, last : Int32, low : Int32, high : Int32, minimum : Int32 do
      def hit(value, threshold)
        a = (value - first).abs
        b = (value - last).abs
        return :first if a <= threshold && a <= b
        return :last if b <= threshold
        :none
      end

      def shift(handle, by)
        case handle
        when :first then copy_with(first: (first + by).clamp(low, last - minimum))
        when :last  then copy_with(last: (last + by).clamp(first + minimum, high))
        when :move
          delta = by.clamp(low - first, high - last)
          copy_with(first: first + delta, last: last + delta)
        else self
        end
      end
    end

    @x : Axis
    @y : Axis
    @start : Tuple(Axis, Axis)
    @handles = {:none, :none}
    @origin : Point?
    @offset = {0_f32, 0_f32}
    @scale = 1_f32
    @box : Geometry::Crop
    @edges : Geometry::Slices

    def initialize(@source : Graphics::TextureRegion, geometry : Geometry, @slicing : Bool)
      @box = geometry.crop || Geometry::Crop.new(0, 0, @source.width, @source.height)
      @edges = geometry.slices
      @x = axis(@box.x, @box.width, @source.width, @edges.left, @edges.right)
      @y = axis(@box.y, @box.height, @source.height, @edges.top, @edges.bottom)
      @start = {@x, @y}
    end

    private def axis(first, size, available, before, after)
      if @slicing
        Axis.new(first + before, first + size - after, first, first + size, 0)
      else
        Axis.new(first, first + size, 0, available, {1, before + after}.max)
      end
    end

    def values
      if @slicing
        {"left" => @x.first - @x.low, "top" => @y.first - @y.low, "right" => @x.high - @x.last, "bottom" => @y.high - @y.last}
      else
        {"x" => @x.first, "y" => @y.first, "width" => @x.last - @x.first, "height" => @y.last - @y.first}
      end
    end

    def entity(&commit : Hash(String, Int32) ->)
      view = U::Widgets.panel(U::Style.new(layout: Layout::Style.new(height: 180, min_width: 0, shrink: 0),
        background: Color.hex(0x15191e), clip: true))
      view << U::Semantics.new(:image, "Image source, #{@source.width} by #{@source.height} pixels", test_id: "ui-image-source")
      view << U::ContentPaint.new { |canvas, width, height| paint(canvas, width, height) }
      input = U::Interaction.new(focusable: false)
      view << U::Interactive.new(input)
      input.on(:pointer_down) { |event| event.local_position.try { |point| press(point) } }
      input.on(:pointer_move) { |event| event.local_position.try { |point| move(point) } }
      input.on(:pointer_cancel) do |_|
        @origin = nil
        @x, @y = @start
      end
      input.on(:pointer_up) do |event|
        next unless @origin
        @origin = nil
        event.defer { commit.call(values) } unless @start == {@x, @y}
      end
      view
    end

    private def press(point)
      x = (point[0] - @offset[0]) / @scale
      y = (point[1] - @offset[1]) / @scale
      radius = 7 / @scale
      return unless x.in?((@box.x - radius)..(@box.x + @box.width + radius)) && y.in?((@box.y - radius)..(@box.y + @box.height + radius))
      @handles = {@x.hit(x, radius), @y.hit(y, radius)}
      if @handles == {:none, :none}
        return if @slicing
        @handles = {:move, :move}
      end
      @origin = point
    end

    private def move(point)
      origin = @origin || return
      @x = @start[0].shift(@handles[0], ((point[0] - origin[0]) / @scale).round.to_i)
      @y = @start[1].shift(@handles[1], ((point[1] - origin[1]) / @scale).round.to_i)
    end

    private def paint(canvas, w, h)
      return unless w > 20 && h > 20
      @scale = {(w - 20) / @source.width, (h - 20) / @source.height}.min
      width = @source.width * @scale
      height = @source.height * @scale
      @offset = {(w - width)/2, (h - height)/2}
      canvas.save do
        canvas.translate(*@offset)
        canvas.draw_image(@source, width, height)
        x, y = @slicing ? {@box.x, @box.y} : {@x.first, @y.first}
        right, bottom = @slicing ? {@x.high, @y.high} : {@x.last, @y.last}
        draw_crop(canvas, x * @scale, y * @scale, right * @scale, bottom * @scale, width, height)
        draw_guides(canvas) if @slicing || @edges.sliced?
      end
    end

    private def draw_crop(canvas, x, y, r, b, w, h)
      canvas.fill(V::Path.rect(0, 0, w, y), SHADE) if y > 0
      canvas.fill(V::Path.rect(0, b, w, h - b), SHADE) if h > b
      canvas.fill(V::Path.rect(0, y, x, b - y), SHADE) if x > 0
      canvas.fill(V::Path.rect(r, y, w - r, b - y), SHADE) if w > r
      canvas.stroke(V::Path.rect(x, y, r - x, b - y), ACCENT, V::Stroke.new(1))
      return if @slicing
      {x, (x + r)/2, r}.each_with_index do |point_x, i|
        {y, (y + b)/2, b}.each_with_index do |point_y, j|
          handle(canvas, point_x, point_y, ACCENT) unless i == 1 && j == 1
        end
      end
    end

    private def handle(canvas, x, y, color)
      canvas.fill(V::Path.rect(x - 4, y - 4, 8, 8), Color.hex(0x17191d))
      canvas.fill(V::Path.rect(x - 3, y - 3, 6, 6), color)
    end

    private def draw_guides(canvas)
      x = @slicing ? @x : Axis.new(@x.first + @edges.left, @x.last - @edges.right, @x.first, @x.last, 0)
      y = @slicing ? @y : Axis.new(@y.first + @edges.top, @y.last - @edges.bottom, @y.first, @y.last, 0)
      {x.first, x.last}.each do |point_x|
        canvas.fill(V::Path.rect(point_x*@scale - 0.5, y.low*@scale, 1, (y.high - y.low)*@scale), GUIDE)
        handle(canvas, point_x*@scale, (y.low + y.high)*@scale/2, GUIDE) if @slicing
      end
      {y.first, y.last}.each do |point_y|
        canvas.fill(V::Path.rect(x.low*@scale, point_y*@scale - 0.5, (x.high - x.low)*@scale, 1), GUIDE)
        handle(canvas, (x.low + x.high)*@scale/2, point_y*@scale, GUIDE) if @slicing
      end
    end
  end

  class UIBuilder
    @slice_mode = false

    private def image_editor(node)
      source = @canvas.preview_data.try(&.textures[node["source"].as_s]?)
      geometry = U::Declarative::ImageGeometry.new(node.as_h, node["id"].as_s)
      return image_resets(node) unless source && geometry.resolve(source)
      slicing = @slice_mode && !node["mask"]?
      key = slicing ? "slice" : "crop"
      row = H.row(wrap: true)
      crop = button("Crop", "image-crop", !slicing) { @slice_mode = false; @seen = nil }
      slices = button("Slices", "image-slices", slicing, :quiet, !node["mask"]?) { @slice_mode = true; @seen = nil }
      active = slicing ? slices : crop
      active << U::BoxStyle.new(fill: H::INPUT_BG, bottom: U::Border.new(2_f32, slicing ? Color.hex(0x62cacf) : H::ACCENT))
      row << crop
      row << slices
      row << H.flex_label(context.font, "#{source.width} × #{source.height} px", color: H::MUTED, size: 11_f32)
      row << button("Reset", "image-reset", false, :quiet, !!node[key]?) { update(node, key, nil) }
      panel << row
      preview = UIImageSource.new(source, geometry, slicing)
      owner = @seen
      revision = current.try(&.document.revision)
      panel << preview.entity do |values|
        update(node, key, values) if @seen == owner && revision == current.try(&.document.revision)
      end
      image_fields(node, source, key, preview.values)
    end

    private def image_fields(node, source, key, values)
      values.each do |edge, value|
        field(edge.capitalize, value, "#{key}:#{edge}") do |text|
          changed = values.dup
          default = case edge
                    when "width"  then source.width - values["x"]
                    when "height" then source.height - values["y"]
                    else               0
                    end
          changed[edge] = text.presence.try(&.to_i) || default
          attrs = node.as_h.merge({key => JSON.parse(changed.to_json)})
          U::Declarative::ImageGeometry.new(attrs, node["id"].as_s).resolve!(source)
          update(node, key, changed)
        end
      end
    end

    private def image_resets(node)
      %w[crop slice].each do |key|
        next unless node[key]?
        panel << button("Reset #{key}", "reset-image:#{key}") { update(node, key, nil) }
      end
    end
  end
end
