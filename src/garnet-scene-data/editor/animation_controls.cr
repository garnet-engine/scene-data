module Garnet::Editor
  module AnimationInspector
    private def number_box(font, value, id, &submit : Float64 ->) : Entity
      input_field(font, value.round(5).to_s, width: 70_f32, test_id: id) do |text|
        number = text.strip.to_f64? || Garnet::Expression.compile(text, Garnet::Expression::Schema.new).float
        if number.finite?
          submit.call(number)
        end
      rescue Garnet::Expression::Error | ArgumentError | OverflowError | DivisionByZeroError
        nil
      end
    end

    private def drive_button(font, path, cb) : Entity
      action_button(font, "Drive…", variant: :quiet, tooltip: "Animate another property from #{path}", test_id: "anim-drive:#{path}") { cb.on_drive.call(path) }
    end

    private def formula_fields(card, font, link, cb)
      card << text_label(font, "Formula · v is the source value", muted: true, size: 11_f32)
      formula, field = text_input(font, link.formula || "v", grow: 1_f32, name: "Driver formula", test_id: "anim-formula:#{link.target}") { }
      line = row
      line << field
      card << line
      card << text_label(font, "Inputs · name=track, separated by commas", muted: true, size: 11_f32)
      bindings = link.inputs.join(", ") { |name, path| "#{name}=#{path}" }
      inputs, editor = text_input(font, bindings, grow: 1_f32, name: "Formula inputs", test_id: "anim-inputs:#{link.target}") { }
      actions = row
      actions << editor
      actions << action_button(font, "Apply", test_id: "anim-apply-formula:#{link.target}") do
        value = formula.buffer.text.strip
        edited = link.copy_with(formula: value == "v" ? nil : value.presence, inputs: parse_inputs(inputs.buffer.text))
        cb.apply_clip_ops.call([op("set_link", edited.to_json_any.as_h)])
      rescue error : ArgumentError
        cb.report.call(error)
      end
      card << actions
    end

    def parse_inputs(text : String)
      inputs = {} of String => String
      text.split(',').each do |pair|
        next if pair.strip.empty?
        name, _, path = pair.partition('=')
        name = name.strip
        raise ArgumentError.new("Use a unique name=track for every input") if path.strip.empty? || inputs.has_key?(name)
        inputs[name] = path.strip
      end
      inputs
    end

    private def links_card(font, clip, time, cb) : Entity
      values = cb.preview.sampled_properties(clip, time)
      section_card(font, "Linked properties", cb) do |card|
        inspector_page(card, font, "links", clip.links, cb, &.target).each do |link|
          card << text_label(font, link.target, color: ACCENT)
          card << text_label(font, "From #{link.source}", size: 11_f32, muted: true)
          line = row(wrap: true)
          line << text_label(font, "Scale")
          line << number_box(font, link.scale, "anim-scale:#{link.target}") do |scale|
            cb.apply_clip_ops.call([op("set_link", link.copy_with(scale: scale).to_json_any.as_h)])
          end
          line << text_label(font, "Offset")
          line << number_box(font, link.offset, "anim-offset:#{link.target}") do |offset|
            cb.apply_clip_ops.call([op("set_link", link.copy_with(offset: offset).to_json_any.as_h)])
          end
          card << line
          formula_fields(card, font, link, cb)
          response_fields(card, font, link, values[link.source]?.try(&.size) || 1, cb)
          actions = row(wrap: true)
          actions << text_label(font, values[link.target]?.try(&.map(&.round(3)).join(", ")) || "Unavailable", size: 11_f32)
          actions << spacer
          actions << drive_button(font, link.target, cb)
          actions << action_button(font, "Unlink", variant: :quiet) do
            cb.apply_clip_ops.call([JSON.parse({op: "remove_link", target: link.target}.to_json)])
          end
          card << actions
        end
      end
    end

    def held_key_op(path : String, time : Float64, value : JSON::Any, exists : Bool) : JSON::Any
      if exists
        JSON.parse({op: "set_keyframe", path: path, time: time, literal: value}.to_json)
      else
        JSON.parse({op: "add_track", path: path, keyframes: [{time: time, literal: value}]}.to_json)
      end
    end

    private def held_property(card, font, prop, track, field, time, preview, cb) : Nil
      return unless field
      value = track.try(&.held_value(time)) || preview.target_components[prop.component_id]?.try(&.[prop.field_key]?) || field.default
      line = row(wrap: true)
      line << text_label(font, prop.field_label, size: 11_f32, muted: track.nil?)
      line << spacer
      write = ->(val : JSON::Any) {
        begin
          field.validate(val, prop.path)
          cb.apply_clip_ops.call([held_key_op(prop.path, time, val, !track.nil?)])
        rescue error : SceneData::Error
          cb.report.call(error)
        end
      }
      if field.kind.boolean?
        line << action_button(font, value.try(&.as_bool?) ? "On" : "Off", marked: !!value.try(&.as_bool?), test_id: "anim-held:#{prop.path}") { write.call(JSON::Any.new(!value.try(&.as_bool?))) }
      elsif field.kind.enum?
        field.options.try &.each do |option|
          line << action_button(font, option, marked: value.try(&.as_s?) == option) { write.call(JSON::Any.new(option)) }
        end
      else
        line << held_input(font, prop, value, cb, write)
      end
      if value
        line << icon_button(AnimationIcons::KEYFRAME, "Key held value", size: 22_f32, test_id: "anim-key-prop:#{prop.path}") { write.call(value) }
      end
      if track
        line << icon_button(AnimationIcons::CLOSE_X, "Remove held track", size: 22_f32) do
          cb.apply_clip_ops.call([JSON.parse({op: "remove_track", path: track.path}.to_json)])
        end
      end
      card << line
    end

    private def held_input(font, prop, value, cb, write) : Entity
      raw = case prop.kind
            when .text?, .expression?, .asset?, .entity?, .persistent_ref?, .gameplay_tag? then true
            else                                                                                false
            end
      initial = value.try { |val| raw ? val.as_s? : val.to_json } || ""
      input_field(font, initial, placeholder: raw ? "Value" : "JSON", width: 124_f32, test_id: "anim-held:#{prop.path}") do |text|
        write.call(raw ? JSON::Any.new(text) : JSON.parse(text))
      rescue error : JSON::ParseException
        cb.report.call(error)
      end
    end

    private def key_timing(card, font, clip, path, key, cb) : Nil
      line = row(wrap: true)
      move = ->(time : Float64) {
        if time.in?(0.0..clip.duration)
          cb.apply_clip_ops.call([JSON.parse({op: "move_keys", keys: [{path: path, time: key.time}], offset: time - key.time}.to_json)])
          cb.jump_to.call(time)
        end
      }
      line << text_label(font, "Time (s)", muted: true)
      line << spacer
      line << number_box(font, key.time, "anim-key-time") { |time| move.call(time) }
      line << text_label(font, "Frame", muted: true)
      line << number_box(font, key.time * clip.frame_rate, "anim-key-frame") { |frame| move.call(frame.round / clip.frame_rate) }
      card << line
    end

    private def event_fields(card, font, clip, event, index, cb) : Nil
      save = ->(edited : A::ClipEvent) {
        events = clip.events.dup
        events[index] = edited
        cb.apply_clip_ops.call([op("set_events", {"events" => JSON::Any.new(events.map(&.to_json_any))})])
      }
      line = row(wrap: true)
      line << number_box(font, event.time, "anim-event-time:#{index}") { |time| save.call(event.copy_with(time: time)) }
      line << input_field(font, event.name, width: 130_f32, test_id: "anim-event-name:#{index}") { |name| save.call(event.copy_with(name: name.strip)) }
      card << line
      payload = row
      payload << text_label(font, "Payload", muted: true)
      _, field = text_input(font, event.payload || "", grow: 1_f32, name: "Event payload", test_id: "anim-event-data:#{index}") do |text|
        save.call(event.copy_with(payload: text.empty? ? nil : text))
      end
      payload << field
      card << payload
      timing = row(wrap: true)
      timing << text_label(font, "Length (s)", muted: true)
      timing << number_box(font, event.duration, "anim-window:#{index}") { |value| save.call(event.copy_with(duration: value)) }
      timing << input_field(font, event.receiver || "", placeholder: "Receiver", test_id: "anim-receiver:#{index}") do |text|
        save.call(event.copy_with(receiver: text.strip.presence))
      end
      card << timing
      cue_data_fields(card, font, event, index, cb, save)
    end

    private def cue_data_fields(card, font, event, index, cb, save)
      cb.registry.animation_cues.each do |(receiver, cue), handler|
        card << action_button(font, "#{receiver} · #{cue} (#{handler.type_name})", marked: receiver == event.receiver && cue == event.name) do
          next if receiver == event.receiver && cue == event.name
          save.call(event.copy_with(receiver: receiver, name: cue, data: handler.template || event.data))
        end
      end
      return if show_cue_template(card, font, event, index, cb, save)
      _, data = text_input(font, event.data.try(&.to_json) || "", grow: 1_f32, name: "Typed JSON", test_id: "anim-json:#{index}") do |text|
        save.call(event.copy_with(data: text.strip.empty? ? nil : JSON.parse(text)))
      rescue error : JSON::ParseException
        cb.report.call(error)
      end
      card << text_label(font, "Typed data · JSON", muted: true)
      card << data
    end

    private def show_cue_template(card, font, event, index, cb, save) : Bool
      if handler = cb.registry.animation_cues[{event.receiver || "", event.name}]?
        if template = handler.template
          current = event.data || template
          if current.raw.class == template.raw.class && editable_payload?(template)
            payload_fields(card, font, template, current, "Data", "anim-payload:#{index}", ->(value : JSON::Any) { save.call(event.copy_with(data: value)); nil })
            return true
          end
        end
      end
      false
    end

    private def editable_payload?(node : JSON::Any) : Bool
      case raw = node.raw
      when Hash                         then raw.values.all? { |child| editable_payload?(child) }
      when Int64, Float64, Bool, String then true
      else                                   false
      end
    end

    private def payload_fields(card : Entity, font : Garnet::Text::FontFamily, template : JSON::Any, value : JSON::Any,
                               label : String, id : String, write : Proc(JSON::Any, Nil)) : Nil
      if children = template.as_h?
        values = children.merge(value.as_h? || {} of String => JSON::Any)
        children.each do |key, child|
          path = label == "Data" ? key : "#{label}.#{key}"
          payload_fields(card, font, child, values[key], path, "#{id}:#{key}", ->(edited : JSON::Any) {
            write.call(JSON::Any.new(values.merge({key => edited})))
          })
        end
        return
      end
      line = row(wrap: true)
      line << text_label(font, label, muted: true)
      line << spacer
      payload_input(line, font, template, value, label, id, write)
      card << line
    end

    private def payload_input(line, font, template, value, label, id, write)
      case template.raw
      when Bool
        enabled = value.as_bool? || false
        line << action_button(font, enabled ? "On" : "Off", marked: enabled, test_id: id) { write.call(JSON::Any.new(!enabled)) }
      when String
        line << input_field(font, value.as_s? || "", placeholder: label, test_id: id) { |text| write.call(JSON::Any.new(text)) }
      when Int64
        line << input_field(font, value.to_s, placeholder: label, test_id: id) { |text| text.to_i64?.try { |integer| write.call(JSON::Any.new(integer)) } }
      when Float64
        line << number_box(font, value.as_f? || value.as_i64?.try(&.to_f64) || 0.0, id) { |number| write.call(JSON::Any.new(number)) }
      end
    end
  end
end

module Garnet::Editor
  module AnimationInspector
    # Bound the number of live text fields and callbacks independently
    # of the number of channels. Store the filter per open clip.
    def inspector_page(card, font, kind, entries, cb, &)
      size = 8
      return entries if entries.size <= size
      pages = cb.preview.inspector_pages
      filters = cb.preview.inspector_filters
      query = filters.fetch(kind, "")
      filtered = query.empty? ? entries : entries.select { |item| (yield item).downcase.includes?(query) }
      last = {0, (filtered.size - 1) // size}.max
      page = pages.fetch(kind, 0).clamp(0, last)
      card << input_field(font, query, placeholder: "Find #{kind}…", width: 168_f32, test_id: "anim-find-#{kind}") do |text|
        filters[kind] = text.downcase.strip
        pages[kind] = 0
        cb.on_param_changed.call
      end
      line = row
      line << action_button(font, "‹", enabled: page > 0, test_id: "anim-prev-#{kind}") { pages[kind] = page - 1; cb.on_param_changed.call }
      line << flex_label(font, "#{page + 1} / #{last + 1} · #{filtered.size}")
      line << action_button(font, "›", enabled: page < last, test_id: "anim-next-#{kind}") { pages[kind] = page + 1; cb.on_param_changed.call }
      card << line
      filtered[page * size, size]
    end

    private def drivers_card(font, clip, time, cb)
      section_card(font, "Drivers", cb) do |card|
        drivers = clip.tracks.select { |track| track.path.starts_with?('$') && !track.path.starts_with?(Model::RigMotion::PREFIX) }
        inspector_page(card, font, "drivers", drivers, cb, &.path).each do |track|
          line = row(wrap: true)
          line << input_field(font, track.path.lchop, width: 100_f32) do |name|
            cb.apply_clip_ops.call([JSON.parse({op: "rename_track", path: track.path, to: "$#{name.strip}"}.to_json)])
          end
          values = track.sample(time)
          values.each_with_index do |number, index|
            line << number_box(font, number, "anim-driver:#{track.path}:#{index}") do |value|
              edited = values.dup
              edited[index] = value
              key = track.keyframe?(time) || A::PropertyKeyframe.new(time, edited)
              fields = key.copy_with(values: edited).to_json_any.as_h
              fields["path"] = JSON::Any.new(track.path)
              cb.apply_clip_ops.call([op("set_keyframe", fields)])
            end
          end
          line << drive_button(font, track.path, cb)
          card << line
        end
      end
    end

    private def tangent_fields(card, font, ref, key, cb)
      return unless key.curve?
      key.values.each_index do |index|
        tangent = key.tangent(index)
        card << text_label(font, "Channel #{index + 1} · slope / weight", muted: true)
        {"In" => {tangent.in_slope, tangent.in_weight}, "Out" => {tangent.out_slope, tangent.out_weight}}.each do |side, pair|
          line = row
          line << text_label(font, side, muted: true)
          line << spacer
          %w[slope weight].each_with_index do |part, i|
            field = "#{side.downcase}_#{part}"
            line << number_box(font, pair[i], "anim-#{field}:#{index}") do |value|
              fields = JSON.parse({keys: [ref.to_json_any], mode: "free", component: index}.to_json).as_h
              fields[field] = JSON::Any.new(value)
              cb.apply_clip_ops.call([op("set_tangents", fields)])
            end
          end
          card << line
        end
      end
    end
  end
end

module Garnet::Editor
  module AnimationInspector
    private def response_fields(card, font, link, count, cb)
      save = ->(edited : A::PropertyLink) {
        cb.apply_clip_ops.call([op("set_link", edited.to_json_any.as_h)])
      }
      if link.channel
        channels = row(wrap: true)
        channels << text_label(font, "Channel", muted: true)
        count.times do |index|
          channels << action_button(font, %w[X Y Z W][index]? || (index + 1).to_s, marked: link.channel == index) do
            save.call(link.copy_with(channel: index))
          end
        end
        card << channels
      end
      limits = row(wrap: true)
      {"Min" => link.minimum, "Max" => link.maximum}.each do |name, bound|
        limits << text_label(font, name, muted: true)
        limits << input_field(font, bound.try(&.to_s) || "", width: 68_f32, placeholder: "None", test_id: "anim-#{name}:#{link.target}") do |text|
          value = text.strip.empty? ? nil : text.to_f64
          save.call(name == "Min" ? link.copy_with(minimum: value) : link.copy_with(maximum: value))
        rescue error : ArgumentError
          cb.report.call(error)
        end
      end
      card << limits
      response_curve(card, font, link, save, cb)
    end

    private def response_curve(card, font, link, save, cb)
      curve = link.response
      line = row
      line << text_label(font, "Response", muted: true)
      line << spacer
      line << action_button(font, curve ? "Remove curve" : "Add curve", test_id: "anim-response:#{link.target}") do
        fresh = A::Curve.new([A::CurveKey.new(0.0, 0.0), A::CurveKey.new(1.0, 1.0)]) unless curve
        save.call(link.copy_with(response: fresh))
      end
      card << line
      return unless curve
      card << text_label(font, "Input / output", muted: true)
      update = ->(keys : Array(A::CurveKey)) {
        begin
          save.call(link.copy_with(response: A::Curve.new(keys.sort_by(&.time))))
        rescue error : ArgumentError
          cb.report.call(error)
        end
      }
      curve.keys.each_with_index do |key, index|
        line = row
        line << number_box(font, key.time, "anim-response-x:#{index}:#{link.target}") do |time|
          keys = curve.keys.dup
          keys[index] = key.copy_with(time: time)
          update.call(keys)
        end
        line << number_box(font, key.value, "anim-response-y:#{index}:#{link.target}") do |value|
          keys = curve.keys.dup
          keys[index] = key.copy_with(value: value)
          update.call(keys)
        end
        if right = curve.keys[index + 1]?
          line << icon_button(AnimationIcons::PLUS, "Insert point", size: 21_f32) do
            time = (key.time + right.time) / 2
            update.call(curve.keys + [A::CurveKey.new(time, curve.sample(time))])
          end
        end
        if curve.keys.size > 2
          line << icon_button(AnimationIcons::CLOSE_X, "Remove point", size: 21_f32) { update.call(curve.keys.reject(&.time.==(key.time))) }
        end
        card << line
      end
    end
  end
end
