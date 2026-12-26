module Garnet::Editor
  class MaterialsMode
    private alias Ramp = D::MaterialColorRamp
    @ramp_selection : Tuple(String?, String, Int32)?

    private def ramp_controls(panel, node)
      ramp = Ramp.new(node.inputs)
      stops = ramp.stops
      selection = @ramp_selection
      index = selection && selection[0] == @open_reference && selection[1] == node.id ? selection[2].clamp(0, stops.size - 1) : 0
      choices = Ramp::MODES.map { |name| {name.capitalize, name, name} }
      panel << branch_picker(node, "interpolation", choices, "Blend", ramp.mode)
      panel << ramp_strip(node, ramp, index)
      panel << ramp_actions(node, ramp, index)
      row = make_row
      row << make_label("Position", size: 11_f32)
      row << AnimationInspector.input_field(context.font, stops[index].position.to_s, width: 80_f32,
        placeholder: "Position", test_id: "materials-ramp-position") do |text|
        context.workspace.command do
          number = text.to_f64
          raise ArgumentError.new("Use a position between 0 and 1") unless number.finite? && number.in?(0.0..1.0)
          next if number == stops[index].position
          moved = stops.dup
          moved[index] = Ramp::Stop.new(number, stops[index].color)
          moved.sort_by!(&.position)
          commit_stops(node, moved, moved.index! { |stop| stop.position == number }, "Move stop")
        end
      end
      row << make_label("Drag a marker to move it", size: 11_f32, muted: true)
      panel << row
      channels = stops[index].color.map { |value| JSON::Any.new(value) }.to_a
      panel << color_control("ramp", channels) do |changed|
        colors = stops.dup
        colors[index] = Ramp::Stop.new(stops[index].position, Ramp::Channels.new { |i| changed[i].as_f })
        commit_stops(node, colors, index, "Change stop color")
      end
    end

    private def commit_stops(node, stops, index, label)
      op = JSON.parse({op: "set_input", node: node.id, port: "stops", value: stops}.to_json)
      apply_graph_ops([op], label)
      select_stop(node, index)
    end

    private def select_stop(node, index)
      @ramp_selection = {@open_reference, node.id, index}
      invalidate
    end

    private def ramp_actions(node, ramp, index)
      stops = ramp.stops
      row = make_row(wrap: true)
      row << make_small_button("‹", accessible_name: "Previous stop", test_id: "materials-ramp-prev") { select_stop(node, (index - 1) % stops.size) }
      row << make_label("Stop #{index + 1} of #{stops.size}", size: 11_f32)
      row << make_small_button("›", accessible_name: "Next stop", test_id: "materials-ramp-next") { select_stop(node, (index + 1) % stops.size) }
      if stops.size < Ramp::MAX_STOPS
        row << make_small_button("+ Stop", test_id: "materials-ramp-add") do
          boundaries = [0.0] + stops.map(&.position) + [1.0]
          slot = (0..stops.size).max_by { |i| boundaries[i + 1] - boundaries[i] }
          position = (boundaries[slot] + boundaries[slot + 1]) * 0.5
          updated = stops.dup.insert(slot, Ramp::Stop.new(position, ramp.sample(position)))
          commit_stops(node, updated, slot, "Add stop")
        end
      end
      if stops.size > 2
        row << make_small_button("Remove", test_id: "materials-ramp-remove") do
          updated = stops.dup
          updated.delete_at(index)
          commit_stops(node, updated, index.clamp(0, updated.size - 1), "Remove stop")
        end
      end
      row << make_small_button("Reverse", test_id: "materials-ramp-reverse") do
        reversed = stops.reverse.map { |stop| Ramp::Stop.new((1.0 - stop.position).round(10), stop.color) }
        commit_stops(node, reversed, stops.size - 1 - index, "Reverse ramp")
      end
      row
    end

    private def ramp_strip(node, ramp, index)
      strip = U::Widgets.panel(U::Style.new(layout: L::Style.new(height: L::Length.points(32_f32), shrink: 0_f32), clip: true))
      strip << U::Interactive.new
      strip << U::CursorHint.new(:hand)
      strip << U::Semantics.new(:slider, "Color stops", test_id: "materials-ramp-strip")
      state = strip[U::Interactive].state
      texture = ramp_image(ramp, index)
      strip << U::ContentPaint.new { |canvas, width, height| canvas.draw_image(texture, width, height) }
      original = ramp.stops.dup
      active = index
      start = nil.as(Float64?)
      state.on(:pointer_down) do |event|
        next unless pos = ramp_position(event)
        start = pos
        active = original.each_index.min_by { |i| (original[i].position - pos).abs }
        texture = ramp_image(ramp, active)
      end
      state.on(:pointer_move, button: nil) do |event|
        next unless (anchor = start) && (pos = ramp_position(event))
        old = original[active]
        lo = active == 0 ? 0.0 : original[active - 1].position + Ramp::MIN_GAP
        hi = active == original.size - 1 ? 1.0 : original[active + 1].position - Ramp::MIN_GAP
        position = (old.position + pos - anchor).round(4).clamp(lo.round(10), hi.round(10))
        next if ramp.stops[active].position == position
        ramp.stops[active] = Ramp::Stop.new(position, old.color)
        texture = ramp_image(ramp, active)
      end
      state.on(:pointer_up) do |event|
        next unless start
        start = nil
        event.defer do
          if original == ramp.stops
            select_stop(node, active)
          else
            commit_stops(node, ramp.stops, active, "Move stop")
          end
        end
      end
      state.on(:pointer_cancel) { |event| start = nil; event.defer { invalidate } }
      strip
    end

    private def ramp_position(event)
      return unless (point = event.local_position) && event.target_width > 0
      (point[0].to_f64 / event.target_width).clamp(0.0, 1.0)
    end

    # Composite linear RGBA over a checkerboard, then encode for the UI.
    private def ramp_image(ramp, active)
      width = 320
      height = 32
      pixels = Bytes.new(width * height * 4)
      width.times do |x|
        color = ramp.sample(x / (width - 1))
        height.times do |y|
          offset = (y * width + x) * 4
          bg = (x // 8 + y // 8).even? ? 0.12 : 0.35
          3.times do |component|
            linear = bg + (color[component] - bg) * color[3]
            pixels[offset + component] = (Garnet::Color.linear_to_srgb(linear.to_f32) * 255).round.clamp(0, 255).to_u8
          end
          pixels[offset + 3] = y < 24 ? 255_u8 : 0_u8
        end
      end
      ramp.stops.each_with_index do |stop, i|
        center = (stop.position * (width - 1)).round.to_i.clamp(4, width - 5)
        marker = i == active ? {255_u8, 169_u8, 87_u8} : {230_u8, 235_u8, 240_u8}
        12.times do |y|
          radius = {y, 4}.min
          (-radius..radius).each do |delta|
            offset = ((20 + y) * width + center + delta) * 4
            3.times { |component| pixels[offset + component] = delta.abs == radius || y == 11 ? 26_u8 : marker[component] }
            pixels[offset + 3] = 255_u8
          end
        end
      end
      G::TextureRegion.new(G::Texture.new(G::Image.new(width, height, pixels)))
    end
  end
end
