module Garnet::Editor
  module AnimationInspector
    private def defaults_row(font, param, preview, cb) : Entity
      line = row(wrap: true)
      line << text_label(font, "Default #{param.to_json_any["default"]}", muted: true, size: 10_f32)
      name = param.name
      line << action_button(font, "Reset", variant: :quiet, test_id: "anim-reset:#{name}") do
        if eval = preview.evaluator
          case param.kind
          when .float? then eval.set_float(name, param.default_float)
          when .int?   then eval.set_int(name, param.default_int)
          when .bool?  then eval.set_bool(name, param.default_bool)
          end
          cb.on_param_changed.call
        end
      end
      line << action_button(font, "Use live", variant: :quiet, tooltip: "Save preview value as default", test_id: "anim-default:#{name}") do
        if params = preview.evaluator.try(&.parameters)
          updated = case param.kind
                    when .float? then param.copy_with(default_float: params.float(name))
                    when .int?   then param.copy_with(default_int: params.int(name))
                    else              param.copy_with(default_bool: params.bool(name))
                    end
          cb.apply_graph_ops.call([op("set_parameter", updated.to_json_any.as_h)])
        end
      end
      line
    end

    private def route_summary(font, layer, graph, selection, cb) : Entity
      section_card(font, "Transitions (#{layer.transitions.size})", cb) do |card|
        _, search = text_input(font, grow: 1_f32, name: "Find states", test_id: "anim-find-state") do |query|
          ids = layer.states.compact_map do |state|
            AnimationGraphProjection.node_id_for_state(graph, state.name) if state.name.downcase.includes?(query.strip.downcase)
          end
          selection.replace(nodes: ids)
          cb.on_param_changed.call
        end
        find = row
        find << text_label(font, "Find state", muted: true)
        find << search
        card << find
        card << text_label(font, "First matching rule wins", muted: true) unless layer.transitions.empty?
        if layer.transitions.empty?
          card << text_label(font, "Drag between state ports to connect.", muted: true)
        end
        layer.transitions.each_with_index do |rule, idx|
          edge = graph.edges.find { |candidate| AnimationGraphProjection.edge_endpoints(graph, candidate) == {rule.from, rule.to} } || next
          card << route_item(font, layer, rule, idx, cb.preview) { selection.replace(edges: [edge]) }
        end
      end
    end

    private def route_item(font, layer, rule, index, preview, &choose : ->) : Entity
      source = rule.from || "Any state"
      item = U::Widgets.button(style: U::Style.new(layout: L::Style.new(padding: 7_f32, gap: 4_f32, shrink: 0_f32), clip: true))
      style_button_entity(item, :default, false, nil, "#{source} to #{rule.to}", "anim-route:#{index}", &choose)
      title = row(gap: 6_f32)
      title << flex_label(font, source)
      title << icon_glyph(AnimationIcons::CHEVRON_RIGHT, size: 11_f32, color: ACCENT)
      title << flex_label(font, rule.to)
      item << title
      info = row(gap: 4_f32)
      info << flex_label(font, route_status(layer, rule, preview), color: MUTED, size: 11_f32)
      info << text_label(font, "#{rule.duration.round(3)} s", size: 11_f32, muted: true)
      item << info
      item
    end

    private def route_status(layer, rule, preview) : String
      eval = preview.evaluator || return "Waiting for preview"
      active = preview.active_state(layer.name) || return "Open parent to preview"
      active = active.partition('/').first
      return "Inactive source" if rule.from && rule.from != active
      return "Already active" if !rule.from && rule.to == active
      params = preview.displayed_parameters || eval.parameters
      if blocked = rule.conditions.find { |cond| !cond.satisfied?(params) }
        return "Waiting for #{blocked.parameter}" if blocked.op.trigger?
        operator = {"eq" => "=", "neq" => "!=", "gt" => ">", "gte" => ">=", "lt" => "<", "lte" => "<="}
        return "Waiting for #{blocked.parameter} #{operator[blocked.op.wire_name]} #{blocked.to_json_any["value"]?}"
      end
      if rule.has_exit_time
        return "Exit at #{rule.exit_time} cycles" if playback_phase(preview, layer, eval) < rule.exit_time
      end
      last_route_status(preview, layer, active, rule)
    end

    private def playback_phase(preview, layer, eval)
      preview.reviewed_clock(layer.name).try(&.normalized) || eval.normalized_time(layer.name)
    end

    private def last_route_status(preview, layer, active, rule)
      if decision = preview.trace_frame.try(&.decisions.find { |item| item.layer == layer.name && item.from == active && item.to == rule.to })
        return "Transition locked" if decision.reason == "blocked: locked"
      end
      "Ready"
    end

    private def transition_preview(box, font, layer, idx, cb) : Nil
      controls = row(wrap: true)
      controls << text_label(font, "Priority #{idx + 1}", muted: true)
      {"Earlier" => idx - 1, "Later" => idx + 1}.each do |title, destination|
        controls << action_button(font, title, enabled: (0...layer.transitions.size).includes?(destination), test_id: "anim-#{title}:#{idx}") do
          cb.apply_graph_ops.call([JSON.parse({op: "move_transition", layer: layer.name, index: idx, to_index: destination}.to_json)])
        end
      end
      box << controls
      preview = cb.preview
      sample = preview.audition
      amount = sample && sample[0] == layer.name && sample[1] == idx ? sample[2] : 0.0
      rule = layer.transitions[idx]
      transition_plot(box, font, layer, idx, rule, cb)
      phase = row(wrap: true)
      phase << text_label(font, "Start phase", muted: true)
      phase << number_box(font, preview.audition_phase || (rule.has_exit_time ? rule.exit_time : 0.0), "anim-source-phase:#{idx}") do |value|
        preview.audition = {layer.name, idx, amount}
        preview.audition_phase = value.clamp(0.0, 1.0)
        cb.on_param_changed.call
      end
      box << phase
      caption = row
      caption << text_label(font, "Preview fade", muted: true)
      caption << spacer
      caption << action_button(font, "Live", marked: sample.nil?, test_id: "anim-return-live:#{idx}") { preview.audition = nil; cb.on_param_changed.call }
      box << caption
      slider = U::Widgets.slider(amount.to_f32, step: 0.01_f32, style: U::Style.new(layout: L::Style.new(height: L::Length.points(22_f32), shrink: 0_f32)))
      slider << U::Semantics.new(:slider, "Preview fade", test_id: "anim-audition:#{idx}")
      state = slider[U::Interactive].state
      {U::EventKind::PointerDown, U::EventKind::PointerMove}.each do |kind|
        state.on(kind) do |event|
          if state.pressed? && event.local_position
            event.defer { preview.audition = {layer.name, idx, slider[U::Amount].value.to_f64} }
          end
        end
      end
      state.on(:pointer_up) { |event| event.defer { cb.on_param_changed.call } }
      box << slider
    end

    # The bracket edits duration. The two envelopes use the runtime easing
    # function and the vertical cursor follows the audition slider.
    private def transition_plot(box, font, layer, idx, rule, cb)
      preview = cb.preview
      seconds = rule.duration
      extent = {1.0, seconds * 1.5}.max
      pad = U::Widgets.panel(U::Style.new(layout: L::Style.new(height: L::Length.points(76_f32), shrink: 0_f32), background: INPUT_BG, clip: true))
      pad << U::ContentPaint.new do |canvas, width, _|
        span = {1.0, (width - 24) * seconds / extent}.max
        draw_envelopes(canvas, span, rule)
        canvas.fill(Garnet::Vector::Path.rect(9 + span, 5, 6, 66), MUTED)
        if sample = preview.audition
          if sample[0] == layer.name && sample[1] == idx
            canvas.fill(Garnet::Vector::Path.rect(12 + span * sample[2], 5, 2, 66), FG)
          end
        end
      end
      pad << U::Interactive.new
      pad << U::Semantics.new(:slider, "Drag fade length in seconds", test_id: "anim-overlap:#{idx}")
      input = pad[U::Interactive].state
      {U::EventKind::PointerDown, U::EventKind::PointerMove}.each do |kind|
        input.on(kind) do |event|
          if input.pressed? && (point = event.local_position) && event.target_width > 24
            seconds = (extent * ((point[0] - 12) / (event.target_width - 24)).clamp(0.0, 1.0)).round(3)
          end
        end
      end
      input.on(:pointer_up) do |event|
        event.defer do
          cb.apply_graph_ops.call([JSON.parse({op: "set_transition", layer: layer.name, index: idx, duration: seconds}.to_json)]) unless seconds == rule.duration
        end
      end
      box << text_label(font, "Drag overlap · #{seconds.round(3)} s", muted: true, size: 11_f32)
      box << pad
    end

    private def draw_envelopes(canvas, span, rule)
      {ACCENT, ACTIVE_GRN}.each_with_index do |color, lane|
        curve = Garnet::Vector::Path.build do |pen|
          41.times do |step|
            progress = step / 40.0
            amount = rule.amount(progress)
            x = 12 + span * progress
            y = 10 + (lane.zero? ? amount : 1 - amount) * 56
            step.zero? ? pen.move_to(x, y) : pen.line_to(x, y)
          end
        end
        canvas.stroke(curve, color, Garnet::Vector::Stroke.new(width: 2.0))
      end
    end

    private def edit_condition(box, font, cond, idx, cidx, rule, layer, cb) : Nil
      save = ->(changed : A::Condition) {
        conditions = rule.conditions.dup
        conditions[cidx] = changed
        cb.apply_graph_ops.call([JSON.parse({op: "set_transition", layer: layer.name, index: idx, conditions: conditions.map(&.to_json_any)}.to_json)])
      }
      line = row(gap: 2_f32, wrap: true)
      options = {"=" => "eq", "!=" => "neq"}
      options.merge!({"<" => "lt", "<=" => "lte", ">" => "gt", ">=" => "gte"}) if cond.bool_value.nil?
      options.each do |label, wire|
        line << action_button(font, label, marked: wire == cond.op.wire_name, test_id: "anim-op:#{idx}:#{cidx}:#{wire}") do
          save.call(cond.copy_with(op: A::ConditionOp.from_wire(wire)))
        end
      end
      id = "anim-condition:#{idx}:#{cidx}"
      if !cond.bool_value.nil?
        line << action_button(font, cond.bool_value.to_s, test_id: id) { save.call(cond.copy_with(bool_value: !cond.bool_value)) }
      elsif value = cond.int_value
        line << input_field(font, value.to_s, width: 70_f32, test_id: id) do |text|
          text.strip.to_i?.try { |number| save.call(cond.copy_with(int_value: number)) }
        end
      else
        line << number_box(font, cond.float_value || 0.0, id) { |number| save.call(cond.copy_with(float_value: number)) }
      end
      box << line
    end
  end
end

module Garnet::Editor
  module AnimationInspector
    private def parameter_filter(container, font, param, cb)
      line = row(wrap: true)
      line << text_label(font, "Half-life (s)", muted: true)
      line << number_box(font, param.half_life, "anim-half-life:#{param.name}") do |value|
        cb.apply_graph_ops.call([op("set_parameter", param.copy_with(half_life: value).to_json_any.as_h)])
      end
      line << text_label(font, "Period", muted: true)
      line << number_box(font, param.period, "anim-period:#{param.name}") do |value|
        cb.apply_graph_ops.call([op("set_parameter", param.copy_with(period: value).to_json_any.as_h)])
      end
      container << line
    end

    private def lifecycle_fields(card, font, state, layer, cb)
      {"on_enter" => state.on_enter, "on_exit" => state.on_exit}.each do |key, value|
        line = row
        line << text_label(font, key == "on_enter" ? "On enter" : "On exit", muted: true)
        line << spacer
        line << input_field(font, value || "", placeholder: "Event name", test_id: "anim-#{key}") do |text|
          fields = state.to_json_any.as_h
          fields["layer"] = JSON::Any.new(layer.name)
          fields[key] = JSON::Any.new(text.strip.presence)
          cb.apply_graph_ops.call([op("set_state", fields)])
        end
        card << line
      end
    end

    private def transition_choices(box, font, layer, idx, rule, cb, commit)
      line = row(wrap: true)
      line << text_label(font, "Priority", muted: true)
      line << number_box(font, rule.priority.to_f64, "anim-priority:#{idx}") { |v| commit.call("priority", JSON::Any.new(v.clamp(-10000.0, 10000.0).to_i64)) }
      box << line
      line = row(wrap: true)
      line << text_label(font, "Sprite switch", muted: true)
      {"Start" => 0.0, "Half" => 0.5, "End" => 1.0}.each do |name, value|
        line << action_button(font, name, marked: rule.switch_at == value) { commit.call("switch_at", JSON::Any.new(value)) }
      end
      box << line
      library = cb.preview.rig_library || return
      source = rule.from || return
      contacts = [source, rule.to].map do |name|
        motion = layer.state(name).motion
        id = motion.clip || motion.reference_clip || return
        clip = library.clip?(id) || return
        clip.markers.map(&.name)
      end
      common = contacts.first & contacts.last
      return if common.empty?
      line = row(wrap: true)
      line << text_label(font, "Shared contacts", muted: true)
      common.each { |name| line << action_button(font, name, marked: rule.sync_marker == name) { commit.call("sync_marker", JSON::Any.new(name)) } }
      box << line
    end

    private def transition_settings(box, font, layer, idx, rule, cb)
      commit = ->(key : String, value : JSON::Any) {
        cb.apply_graph_ops.call([op("set_transition", {"layer" => JSON::Any.new(layer.name), "index" => JSON::Any.new(idx.to_i64), key => value})])
      }
      line = row(wrap: true)
      line << text_label(font, "Start offset", muted: true)
      line << number_box(font, rule.offset, "anim-offset:#{idx}") { |v| commit.call("offset", JSON::Any.new(v)) }
      line << action_button(font, "Sync phase", marked: rule.sync_phase) { commit.call("sync_phase", JSON::Any.new(!rule.sync_phase)) }
      line << action_button(font, "Interruptible", marked: rule.interruptible) { commit.call("interruptible", JSON::Any.new(!rule.interruptible)) }
      box << line
      contact = row
      contact << text_label(font, "Sync marker", muted: true)
      _, input = text_input(font, rule.sync_marker || "", grow: 1_f32, name: "Shared marker name", test_id: "anim-sync-marker:#{idx}") do |name|
        commit.call("sync_marker", JSON::Any.new(name.strip.presence)) unless name.strip.presence == rule.sync_marker
      end
      contact << input
      box << contact
      transition_choices(box, font, layer, idx, rule, cb, commit)
      easing = row(wrap: true)
      {"Linear" => "linear", "In" => "ease_in", "Out" => "ease_out", "In / Out" => "ease_in_out"}.each do |title, value|
        easing << action_button(font, title, marked: rule.easing == value, test_id: "anim-fade-#{value}:#{idx}") { commit.call("easing", JSON::Any.new(value)) }
      end
      box << easing
    end
  end
end

module Garnet::Editor
  module AnimationInspector
    private def trace_card(font, preview, cb)
      section_card(font, "Playback history", cb) do |card|
        eval = preview.evaluator || next
        frame = preview.trace_frame || next
        index = preview.review_index || eval.history.size - 1
        nav = row(wrap: true)
        nav << text_label(font, "#{frame.time.round(3)} s", color: ACCENT)
        nav << spacer
        {"Prev" => index - 1, "Next" => index + 1}.each do |title, dest|
          nav << action_button(font, title, enabled: dest.in?(0...eval.history.size), test_id: "anim-history-#{title}") do
            preview.review(dest)
            cb.on_param_changed.call
          end
        end
        nav << action_button(font, "Live", marked: preview.review_index.nil?) { preview.review(nil); cb.on_param_changed.call }
        card << nav
        card << text_label(font, "Graph update · #{(frame.advance_ns / 1000.0).round(1)} µs", muted: true)
        frame.events.each do |event|
          card << text_label(font, "#{event.layer} · #{event.name} (#{event.phase})", color: ACCENT)
        end
        frame.poses.each do |pose|
          card << text_label(font, "#{pose.layer} / #{pose.state}", muted: true)
          pose.to_samples.each do |sample|
            card << text_label(font, "#{sample.clip} · #{(100 * sample.weight).round(1)}% · #{sample.time.round(3)} s", size: 11_f32)
          end
        end
        frame.decisions.each do |decision|
          card << text_label(font, "#{decision.from} → #{decision.to} · #{decision.reason}", size: 11_f32, muted: !decision.taken?)
        end
      end
    end

    private def preview_range(card, font, clip, cb)
      line = row(wrap: true)
      range = cb.preview.loop_range || {0.0, clip.duration}
      line << text_label(font, "Preview", muted: true)
      %w[In Out].each_with_index do |title, index|
        line << number_box(font, range[index], "anim-range-#{title}") do |value|
          if value.in?(0.0..clip.duration)
            cb.preview.loop_range = index == 0 ? {value, range[1]} : {range[0], value}
            cb.on_param_changed.call
          end
        rescue error : ArgumentError
          cb.report.call(error)
        end
      end
      line << action_button(font, "Full", enabled: !cb.preview.loop_range.nil?) do
        cb.preview.loop_range = nil
        cb.on_param_changed.call
      end
      card << line
    end
  end
end
