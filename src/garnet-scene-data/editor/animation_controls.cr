module Garnet::Editor
  module AnimationInspector
    private def number_box(font, value, id, &submit : Float64 ->) : Entity
      input_field(font, value.round(5).to_s, width: 70_f32, test_id: id) do |text|
        if (number = text.strip.to_f64?) && number.finite?
          submit.call(number)
        end
      end
    end

    private def drive_button(font, path, cb) : Entity
      action_button(font, "Drive…", variant: :quiet, tooltip: "Animate another property from #{path}", test_id: "anim-drive:#{path}") { cb.on_drive.call(path) }
    end

    private def links_card(font, clip, time, cb) : Entity
      values = cb.preview.sampled_properties(clip, time)
      section_card(font, "Linked properties", cb) do |card|
        clip.links.each do |link|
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
          actions = row(wrap: true)
          actions << text_label(font, values[link.target].map(&.round(3)).join(", "), size: 11_f32)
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
    end
  end
end
