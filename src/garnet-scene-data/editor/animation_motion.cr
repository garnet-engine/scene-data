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
      modes = row(wrap: true)
      {"continuous" => "Blend", "discrete" => "Nearest", "synchronized" => "Sync phase"}.each do |mode, label|
        modes << action_button(font, label, marked: (data["blend_mode"]?.try(&.as_s) || "continuous") == mode, test_id: "anim-interpolation:#{mode}") do
          save.call(data.merge({"blend_mode" => JSON::Any.new(mode)}))
        end
      end
      card << modes
    end

    private def blend_samples(card, font, motion, data, cb, save) : Nil
      samples = data["samples"].as_a
      commit = ->(items : Array(JSON::Any)) {
        positions = items.map { |sample| {sample["threshold"]? || sample["x"], sample["y"]?} }
        if positions.uniq.size != items.size
          cb.report.call(ArgumentError.new("Blend samples need distinct positions"))
        else
          save.call(data.merge({"samples" => JSON::Any.new(items)}))
        end
      }
      weights = cb.preview.evaluator.try { |eval| motion.evaluate(eval.parameters) } || [] of A::ClipWeight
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
        cx = 8 + (width - 16) * ((eval.parameters.float(px) - left) / dx).clamp(0.0, 1.0)
        cy = py ? height - 8 - (height - 16) * ((eval.parameters.float(py) - bottom) / dy).clamp(0.0, 1.0) : height / 2
        canvas.fill(Garnet::Vector::Path.circle(cx, cy, 4.0), ACCENT)
      end
      pad << U::Interactive.new
      pad << U::Semantics.new(:slider, "Blend preview", test_id: "anim-blend-pad")
      bind_surface(pad, eval, px, py, left, bottom, dx, dy, cb)
      card << pad
    end

    private def bind_surface(pad, eval, px, py, left, bottom, dx, dy, cb) : Nil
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
