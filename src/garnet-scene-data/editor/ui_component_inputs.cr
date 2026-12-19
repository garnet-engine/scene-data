module Garnet::Editor
  class UIBuilder
    private alias Contract = U::Declarative::ComponentInputs
    @exposing : Tuple(String, String, String)?

    # Read fresh data on commit. A text field may blur after a different
    # control has already posted an edit to the same screen.
    private def change_definition(name, id, &)
      file = current || return
      return note("Unlock #{id} to edit it", true) if @locked.includes?(id)
      data = file.document.tree
      definition = data["components"][name]
      yield definition, data
      Contract.new(definition, data)
      replace_screen(file, data)
      note("")
    rescue error
      problem(error)
    end

    private def input_source(name, node, data)
      id = node["id"].as_s
      source = data["components"][name]
      inputs = source["inputs"]?.try(&.as_h) || {} of String => JSON::Any
      linked = Set(String).new
      inputs.each do |key, spec|
        spec["targets"].as_a.each do |target|
          next unless target["id"].as_s == id
          prop = target["field"].as_s
          linked << prop
          linked_input(name, id, key, spec["type"].as_s, prop, target)
        end
      end
      choices = Contract.fields(node, data).reject { |prop, _| linked.includes?(prop) }
      return if choices.empty?
      selected = @exposing
      expanded = selected && selected[0] == name && selected[1] == id
      panel << button(expanded ? "Cancel" : "Expose property", "expose", !!expanded) do
        @exposing = expanded ? nil : {name, id, ""}
        @seen = nil
      end
      return unless expanded && selected
      if kind = choices[selected[2]]?
        input_name(name, id, selected[2], kind, inputs)
      else
        row = H.row(wrap: true)
        choices.each_key do |prop|
          row << button(prop, "expose:#{prop}") { @exposing = {name, id, prop}; @seen = nil }
        end
        panel << row
      end
    end

    private def linked_input(name, id, key, kind, prop, target)
      heading(panel, "#{prop}  ←  #{key}")
      if kind == "string" || target["format"]?
        field("Format", target["format"]?, "format:#{prop}") do |text|
          change_definition(name, id) do |definition, _|
            item = definition["inputs"][key]["targets"].as_a.find! { |entry| entry["id"].as_s == id && entry["field"].as_s == prop }
            text.empty? ? item.as_h.delete("format") : (item.as_h["format"] = JSON::Any.new(text))
          end
        end
      end
      panel << button("Unlink #{prop}", "unlink:#{prop}") do
        change_definition(name, id) do |definition, _|
          inputs = definition["inputs"].as_h
          targets = inputs[key]["targets"].as_a
          targets.reject! { |entry| entry["id"].as_s == id && entry["field"].as_s == prop }
          inputs.delete(key) if targets.empty?
        end
      end
    end

    private def input_name(name, id, prop, kind, inputs)
      heading(panel, "#{prop}  ·  #{kind}")
      field("New input", nil, "expose-name") do |text|
        key = text.strip
        raise ArgumentError.new("Choose a unique input name") if key.empty? || inputs.has_key?(key)
        connect_input(name, id, prop, key, kind)
      end
      row = H.row(wrap: true)
      inputs.each do |key, spec|
        next unless spec["type"].as_s == kind
        row << button("Use #{key}", "connect:#{key}") { connect_input(name, id, prop, key, kind) }
      end
      panel << row unless row.children.empty?
    end

    private def connect_input(name, id, prop, key, kind)
      change_definition(name, id) do |definition, _|
        inputs = definition.as_h["inputs"] ||= JSON.parse("{}")
        spec = inputs.as_h[key] ||= JSON.parse({type: kind, targets: [] of String}.to_json)
        spec["targets"].as_a << JSON.parse({id: id, field: prop}.to_json)
      end
      @exposing = nil unless @error
    end

    private def instance_inputs(node, definition)
      inputs = definition["inputs"]?.try(&.as_h) || return
      return if inputs.empty?
      heading(panel, "Inputs")
      inputs.each do |key, spec|
        value = node["props"]?.try(&.[key]?)
        if spec["type"].as_s == "boolean"
          row = H.row(wrap: true)
          row << H.text_label(context.font, key, muted: true)
          {"Inherit" => nil, "On" => true, "Off" => false}.each do |label, flag|
            row << button(label, "prop:#{key}:#{label}", flag == value.try(&.raw)) { set_input(node, key, flag) }
          end
          panel << row
        else
          field(key, value || spec["default"]?, "prop:#{key}") do |text|
            input = text.presence
            set_input(node, key, spec["type"].as_s == "number" ? input.try(&.to_f) : input)
          end
        end
      end
    end

    private def set_input(node, key, value)
      id = node["id"].as_s
      data = current.try(&.document.tree) || return
      target = UIDocument.find(working_tree(data)["root"], id) || return
      props = target["props"]?.try(&.as_h.dup) || {} of String => JSON::Any
      value.nil? ? props.delete(key) : (props[key] = JSON::Any.new(value))
      update(target, "props", props.empty? ? nil : props)
    end
  end
end
