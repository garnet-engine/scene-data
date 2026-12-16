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
      section_card(font, "Transitions · first match wins") do |card|
        if layer.transitions.empty?
          card << text_label(font, "Drag between state ports to connect.", muted: true)
        end
        layer.transitions.each_with_index do |rule, idx|
          edge = graph.edges.find { |candidate| AnimationGraphProjection.edge_endpoints(graph, candidate) == {rule.from, rule.to} } || next
          label = "#{idx + 1}   #{rule.from || "Any"} -> #{rule.to}"
          card << action_button(font, label, variant: :quiet, test_id: "anim-route:#{idx}") { selection.replace(edges: [edge]) }
          card << text_label(font, route_status(layer, rule, cb.preview), muted: true, size: 11_f32)
        end
      end
    end

    private def route_status(layer, rule, preview) : String
      eval = preview.evaluator || return "Waiting for preview"
      active = preview.active_state(layer.name)
      return "Inactive source" if rule.from && rule.from != active
      return "Already active" if !rule.from && rule.to == active
      if blocked = rule.conditions.find { |cond| !cond.satisfied?(eval.parameters) }
        return "Waiting for #{blocked.parameter}" if blocked.op.trigger?
        operator = {"eq" => "=", "neq" => "!=", "gt" => ">", "gte" => ">=", "lt" => "<", "lte" => "<="}
        return "Waiting for #{blocked.parameter} #{operator[blocked.op.wire_name]} #{blocked.to_json_any["value"]?}"
      end
      return "Exit at #{rule.exit_time} cycles" if rule.has_exit_time
      "Ready · #{rule.duration.round(3)}s fade"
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
