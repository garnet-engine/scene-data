module Garnet::Editor
  module AnimationInspector
    # Edit a copy of a single motion. The document owns history and validates
    # the complete state before replacing it, including axis references.
    private def build_state_motion_controls(card, font, graph, layer, state, cb) : Nil
      motion = state.motion
      data = motion.to_json_any.as_h
      save = ->(fields : Hash(String, JSON::Any)) {
        cb.apply_graph_ops.call([JSON.parse({op: "set_state", layer: layer.name, name: state.name, motion: fields}.to_json)])
      }
      line = row(wrap: true)
      line << action_button(font, "Loop", marked: motion.looping?, test_id: "anim-motion-loop") do
        save.call(data.merge({"loop" => JSON::Any.new(!motion.looping?)}))
      end
      if name = motion.clip
        line << text_label(font, "Speed", muted: true)
        line << number_box(font, motion.speed, "anim-motion-speed") { |speed| save.call(data.merge({"speed" => JSON::Any.new(speed)})) if speed > 0 }
        card << line
        card << clip_selector(font, name, "anim-state-clip", cb) { |ref| save.call(data.merge({"clip" => JSON::Any.new(ref)})) }
      else
        card << line
        card << action_button(font, "Edit blend space", test_id: "anim-expand-blend") { cb.expand_blend.call(state.name) }
        blend_settings(card, font, graph, data, save)
        blend_surface(card, font, data, cb)
        blend_samples(card, font, motion, data, cb, save)
      end
    end

    private def clip_selector(font, name, id, cb, &change : String -> Nil) : Entity
      line = row(wrap: true)
      line << input_field(font, name, width: 144_f32, test_id: id) { |text| change.call(text.strip) unless text.strip.empty? }
      line << action_button(font, "Browse", test_id: "#{id}:browse") { cb.pick_clip.call(change) }
      line
    end

    private def blend_settings(card, font, graph, data, save) : Nil
      axes = data.has_key?("parameter") ? ["parameter"] : ["parameter_x", "parameter_y"]
      axes.each_with_index do |axis, index|
        line = row(wrap: true)
        line << text_label(font, index == 0 ? "X" : "Y", muted: true)
        graph.parameters.select(&.kind.float?).each do |param|
          other = axes.any? { |key| key != axis && data[key] == param.name }
          line << action_button(font, param.name, enabled: !other, marked: data[axis] == param.name, test_id: "anim-#{axis}:#{param.name}") do
            save.call(data.merge({axis => JSON::Any.new(param.name)}))
          end
        end
        card << line
      end
      spatial_settings(card, font, graph, data, save) if axes.size == 2
      modes = row(wrap: true)
      {"continuous" => "Blend", "discrete" => "Nearest", "synchronized" => "Sync phase"}.each do |mode, label|
        modes << action_button(font, label, marked: (data["blend_mode"]?.try(&.as_s) || "continuous") == mode, test_id: "anim-interpolation:#{mode}") do
          save.call(data.merge({"blend_mode" => JSON::Any.new(mode)}))
        end
      end
      card << modes
    end

    private def spatial_settings(card, font, graph, data, save)
      blend = A::BlendSpace2D.from_json_any(data)
      methods = row(wrap: true)
      inputs = graph.parameters.select(&.kind.float?).map(&.name)
      %w[cartesian directional triangulated direct].each do |method|
        methods << action_button(font, method.capitalize, marked: blend.interpolation == method, test_id: "anim-method:#{method}") do
          edit = data.merge({"interpolation" => JSON::Any.new(method)})
          if method == "direct" && blend.weights.empty?
            edit["weights"] = JSON.parse(Array.new(blend.samples.size) { |i| inputs[i % inputs.size] }.to_json)
          elsif method != "direct"
            edit.delete("weights")
          end
          save.call(edit)
        end
      end
      card << methods
      if blend.interpolation == "direct"
        weight_fields(card, font, blend, inputs, data, save)
      else
        axis_fields(card, font, blend, data, save)
      end
    end

    private def weight_fields(card, font, blend, inputs, data, save)
      blend.weights.each_with_index do |name, i|
        line = row(wrap: true)
        line << text_label(font, blend.samples[i].clip)
        inputs.each do |input|
          line << action_button(font, input, marked: input == name) do
            weights = blend.weights.dup
            weights[i] = input
            save.call(data.merge({"weights" => JSON.parse(weights.to_json)}))
          end
        end
        card << line
      end
    end

    private def axis_fields(card, font, blend, data, save)
      %w[x y].each do |key|
        points = blend.samples.map { |sample| key == "x" ? sample.x : sample.y }
        span = points.max - points.min
        span = 1.0 if span.zero?
        axis = blend.axes.fetch(key, A::BlendAxis.new(points.min, points.min + span, span / 10))
        line = row(wrap: true)
        line << text_label(font, "#{key.upcase}  min / max / snap", muted: true, size: 11_f32)
        change = ->(a : A::BlendAxis) {
          save.call(data.merge({"axes" => JSON.parse(blend.axes.merge({key => a}).to_json)}))
        }
        line << input_field(font, axis.unit, width: 52_f32, test_id: "anim-unit:#{key}") { |v| change.call(axis.copy_with(unit: v)) }
        line << number_box(font, axis.minimum, "anim-min:#{key}") { |v| change.call(axis.copy_with(minimum: v)) }
        line << number_box(font, axis.maximum, "anim-max:#{key}") { |v| change.call(axis.copy_with(maximum: v)) }
        line << number_box(font, axis.step, "anim-step:#{key}") { |v| change.call(axis.copy_with(step: v)) }
        card << line
      end
    end

    private def blend_samples(card, font, motion, data, cb, save) : Nil
      samples = data["samples"].as_a
      commit = ->(items : Array(JSON::Any)) {
        positions = items.map { |sample| {sample["threshold"]? || sample["x"], sample["y"]?} }
        if positions.uniq.size != items.size
          cb.report.call(ArgumentError.new("Blend samples need distinct positions"))
        else
          edit = data.merge({"samples" => JSON::Any.new(items)})
          if (weights = data["weights"]?.try(&.as_a)) && items.size != samples.size
            edit["weights"] = JSON::Any.new(items.map { |item| weights[samples.index(item) || 0] })
          end
          save.call(edit)
        end
      }
      weights = cb.preview.displayed_parameters.try { |params| motion.evaluate(params) } || [] of A::ClipWeight
      samples.each_with_index do |sample, index|
        name = sample["clip"].as_s
        weight = weights.select(&.clip.==(name)).sum(&.weight)
        card << text_label(font, "Sample #{index + 1} · #{(100 * weight).round(1)}% total for clip", size: 11_f32, color: weight > 0 ? ACCENT : MUTED)
        replace = ->(key : String, value : JSON::Any) {
          items = samples.dup
          items[index] = JSON::Any.new(sample.as_h.merge({key => value}))
          commit.call(items)
        }
        card << clip_selector(font, name, "anim-sample:#{index}", cb) { |ref| replace.call("clip", JSON::Any.new(ref)) }
        sample_fields(card, font, samples, index, replace, commit)
      end
      card << action_button(font, "+ Sample", test_id: "anim-add-sample") do
        cb.pick_clip.call(->(ref : String) {
          sample = if data.has_key?("parameter")
                     A::BlendSample1D.new(ref, samples.max_of(&.["threshold"].as_f) + 1.0).to_json_any
                   else
                     A::BlendSample2D.new(ref, samples.max_of(&.["x"].as_f) + 1.0, 0.0).to_json_any
                   end
          commit.call(samples + [sample])
          nil
        })
      end
    end

    private def sample_fields(card, font, samples, index, replace, commit) : Nil
      line = row(wrap: true)
      sample = samples[index]
      %w[threshold x y speed].each do |key|
        value = sample[key]? || next
        line << text_label(font, key.capitalize, muted: true, size: 10_f32)
        line << number_box(font, value.as_f, "anim-#{key}:#{index}") do |v|
          replace.call(key, JSON::Any.new(v)) unless key == "speed" && v <= 0
        end
      end
      if samples.size > 1
        line << icon_button(AnimationIcons::CLOSE_X, "Remove sample", size: 22_f32) do
          items = samples.dup
          items.delete_at(index)
          commit.call(items)
        end
      end
      card << line
    end

    private def blend_surface(card, font, data, cb) : Nil
      eval = cb.preview.evaluator || return
      params = cb.preview.displayed_parameters || eval.parameters
      px = (data["parameter"]? || data["parameter_x"]).as_s
      py = data["parameter_y"]?.try(&.as_s)
      points = data["samples"].as_a.map { |sample| {(sample["threshold"]? || sample["x"]).as_f, sample["y"]?.try(&.as_f) || 0.0} }
      xs = points.map(&.[0])
      ys = points.map(&.[1])
      left = xs.min
      bottom = ys.min
      dx = xs.max == left ? 1.0 : xs.max - left
      dy = ys.max == bottom ? 1.0 : ys.max - bottom
      card << text_label(font, "Drag to preview · #{px}#{py ? " / #{py}" : ""}", muted: true, size: 11_f32)
      pad = U::Widgets.panel(U::Style.new(layout: L::Style.new(height: L::Length.points(py ? 132_f32 : 42_f32), shrink: 0_f32)))
      pad << U::BoxStyle.new(fill: INPUT_BG, radius: 4_f32, border: CARD_EDGE)
      pad << U::ContentPaint.new do |canvas, width, height|
        points.each do |x, y|
          cx = 8 + (width - 16) * (x - left) / dx
          cy = py ? height - 8 - (height - 16) * (y - bottom) / dy : height / 2
          canvas.fill(Garnet::Vector::Path.circle(cx, cy, 6.0), MUTED)
        end
        cx = 8 + (width - 16) * ((params.float(px) - left) / dx).clamp(0.0, 1.0)
        cy = py ? height - 8 - (height - 16) * ((params.float(py) - bottom) / dy).clamp(0.0, 1.0) : height / 2
        canvas.fill(Garnet::Vector::Path.circle(cx, cy, 4.0), ACCENT)
      end
      pad << U::Interactive.new
      pad << U::Semantics.new(:slider, "Blend preview", test_id: "anim-blend-pad")
      bind_surface(pad, eval, px, py, left, bottom, dx, dy, cb)
      card << pad
    end

    private def bind_surface(pad, eval, px, py, left, bottom, dx, dy, cb) : Nil
      return if cb.preview.review_index
      state = pad[U::Interactive].state
      {U::EventKind::PointerDown, U::EventKind::PointerMove}.each do |kind|
        state.on(kind) do |event|
          if state.pressed? && (point = event.local_position) && event.target_width > 16
            eval.set_float(px, left + dx * ((point[0] - 8) / (event.target_width - 16)).clamp(0, 1))
            eval.set_float(py, bottom + dy * (1 - (point[1] - 8) / (132_f32 - 16)).clamp(0, 1)) if py
          end
        end
      end
      state.on(:pointer_up) { |event| event.defer { cb.on_param_changed.call } }
    end
  end
end

module Garnet::Editor
  module AnimationInspector
    # Keep the axis range fixed until pointer-up, including when an endpoint moves.
    private class BlendPlot
      alias Point = Tuple(Float64, Float64)
      getter points : Array(Point)
      getter px : String
      getter py : String?
      property width = 1.0
      property height = 1.0
      property dragging : Int32?
      @space : A::BlendSpace2D?
      @left : Float64
      @bottom : Float64
      @dx : Float64
      @dy : Float64

      def initialize(@data : Hash(String, JSON::Any), @snap : Bool)
        @px = (@data["parameter"]? || @data["parameter_x"]).as_s
        @py = @data["parameter_y"]?.try(&.as_s)
        @points = @data["samples"].as_a.map { |item| {(item["threshold"]? || item["x"]).as_f, item["y"]?.try(&.as_f) || 0.0} }
        @left = @points.min_of(&.[0])
        @bottom = @points.min_of(&.[1])
        @dx = @points.max_of(&.[0]) - @left
        @dy = @points.max_of(&.[1]) - @bottom
        if @py
          space = @space = A::BlendSpace2D.from_json_any(@data)
          if x = space.axes["x"]?
            @left, @dx = x.minimum, x.maximum - x.minimum
          end
          if y = space.axes["y"]?
            @bottom, @dy = y.minimum, y.maximum - y.minimum
          end
        end
        @dx = 1.0 if @dx.zero?
        @dy = 1.0 if @dy.zero?
      end

      def screen(x, y) : Point
        {16.0 + width * ((x - @left) / @dx).clamp(0.0, 1.0),
         16.0 + height * (py ? 1.0 - ((y - @bottom) / @dy).clamp(0.0, 1.0) : 0.5)}
      end

      def begin_drag(point)
        @dragging = @points.index do |x, y|
          sx, sy = screen(x, y)
          (sx - point[0]) ** 2 + (sy - point[1]) ** 2 <= 144
        end
      end

      def update(point, eval)
        x = ((point[0] - 16.0) / width).clamp(0.0, 1.0)
        y = (1.0 - (point[1] - 16.0) / height).clamp(0.0, 1.0)
        if index = @dragging
          if @snap
            x = snapped(x, "x", @dx)
            y = snapped(y, "y", @dy)
          end
          @points[index] = {@left + x * @dx, py ? @bottom + y * @dy : 0.0}
        elsif eval
          eval.parameters.set_float(px, @left + x * @dx)
          py.try { |key| eval.parameters.set_float(key, @bottom + y * @dy) }
        end
      end

      private def snapped(value, key, span)
        step = @space.try(&.axes[key]?).try(&.step) || span / 10
        ((value * span / step).round * step / span).clamp(0.0, 1.0)
      end

      def commit(layer, state, cb)
        index = @dragging || return
        @dragging = nil
        samples = @data["samples"].as_a.dup
        if @points.uniq.size < @points.size
          cb.report.call(ArgumentError.new("Blend samples need distinct positions"))
          @points = BlendPlot.new(@data, @snap).points
          return
        end
        fields = samples[index].as_h.dup
        x, y = @points[index]
        fields[py ? "x" : "threshold"] = JSON::Any.new(x)
        fields["y"] = JSON::Any.new(y) if py
        samples[index] = JSON::Any.new(fields)
        motion = @data.merge({"samples" => JSON::Any.new(samples)})
        cb.apply_graph_ops.call([JSON.parse({op: "set_state", layer: layer.name, name: state.name, motion: motion}.to_json)])
      end

      private def paint_mesh(canvas)
        mesh = @space.try(&.mesh) || return
        mesh.triangles.each do |(a, b, c)|
          triangle = Garnet::Vector::Path.build do |pen|
            pen.move_to(*screen(*@points[a]))
            pen.line_to(*screen(*@points[b]))
            pen.line_to(*screen(*@points[c]))
            pen.close
          end
          canvas.stroke(triangle, MUTED, Garnet::Vector::Stroke.new(width: 1.0))
        end
      end

      def paint(canvas, w, h, params)
        @width = {w.to_f64 - 32, 1.0}.max
        @height = {h.to_f64 - 32, 1.0}.max
        11.times do |i|
          color = MUTED.with_alpha(i == 5 ? 0.4_f32 : 0.16_f32)
          canvas.fill(Garnet::Vector::Path.rect(16 + i * width / 10, 16, 1, height), color)
          canvas.fill(Garnet::Vector::Path.rect(16, 16 + i * height / 10, width, 1), color) if py || i == 5
        end
        paint_mesh(canvas)
        influences = params.try { |values| @space.try(&.evaluate(values)) }
        @points.each_with_index do |(x, y), index|
          sx, sy = screen(x, y)
          if values = influences
            weight = values.select(&.clip.==(@data["samples"][index]["clip"].as_s)).sum(&.weight)
            canvas.fill(Garnet::Vector::Path.circle(sx, sy, 8 + 18 * weight), ACCENT.with_alpha(0.32_f32)) if weight > 0
          end
          canvas.fill(Garnet::Vector::Path.circle(sx, sy, 7), index == @dragging ? ACCENT : FG)
          canvas.fill(Garnet::Vector::Path.circle(sx, sy, 4), INPUT_BG)
        end
        if params
          sx, sy = screen(params.float(px), py.try { |key| params.float(key) } || 0.0)
          canvas.fill(Garnet::Vector::Path.circle(sx, sy, 4), ACCENT)
        end
      end
    end

    def blend_workspace(slot, font, layer, state, snap, cb)
      plot = BlendPlot.new(state.motion.to_json_any.as_h, snap)
      slot << text_label(font, "#{plot.px}  #{plot.py}    ·    Drag a sample to move it or drag empty space to preview", muted: true)
      pad = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 0_f32), background: INPUT_BG))
      pad << U::ContentPaint.new { |canvas, width, height| plot.paint(canvas, width, height, cb.preview.displayed_parameters) }
      pad << U::Interactive.new
      pad << U::Semantics.new(:slider, "Blend samples", test_id: "anim-sample-plot")
      input = pad[U::Interactive].state
      input.on(:pointer_down) do |event|
        if point = event.local_position
          plot.begin_drag(point)
          plot.update(point, cb.preview.review_index ? nil : cb.preview.evaluator) unless plot.dragging
        end
      end
      input.on(:pointer_move) do |event|
        if input.pressed? && (point = event.local_position)
          plot.update(point, cb.preview.review_index ? nil : cb.preview.evaluator)
        end
      end
      input.on(:pointer_up) do |event|
        event.defer { plot.commit(layer, state, cb); cb.on_param_changed.call }
      end
      slot << pad
    end
  end
end
