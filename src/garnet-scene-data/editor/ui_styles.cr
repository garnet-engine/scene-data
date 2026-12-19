module Garnet::Editor
  class UIBuilder
    private def edges(style, id)
      %w[left top right bottom].each do |side|
        key = "border_#{side}"
        edge = style[key]?
        field("#{side.capitalize} width", edge.try(&.["width"]?), key) do |text|
          value = text.empty? ? nil : {width: text.to_f, color: edge.try(&.["color"].as_s) || "border"}
          edit({op: "set_style", id: id, values: {key => value}})
        end
        next unless edge
        field("Color", edge["color"], "#{key}_color") do |text|
          edit({op: "set_style", id: id, values: {key => {width: edge["width"], color: text.presence || "border"}}})
        end
      end
    end

    private def shared_style(node, data)
      active = node["class"]?.try(&.as_s)
      styles = data["styles"]?.try(&.as_h) || {} of String => JSON::Any
      styles.each_key do |name|
        panel << button(name, "class:#{name}", name == active) { update(node, "class", name) }
      end
      if active
        panel << button("Detach style", "detach-style") { change_class(node, active, :detach) }
        if node["style"]?
          panel << button("Reset local overrides", "reset-style") { update(node, "style", nil) }
          panel << button("Apply overrides to #{active}", "publish-style") { change_class(node, active, :publish) }
        end
      elsif node["style"]? && !@component
        panel << button("Create style from layer", "make-style") { change_class(node, node["id"].as_s, :create) }
      end
    end

    private def change_class(node, name, operation)
      file = current || return
      data = file.document.tree
      id = node["id"].as_s
      return note("Unlock #{id} to edit it", true) if @locked.includes?(id)
      layer = UIDocument.find(working_tree(data)["root"], id) || return
      styles = data.as_h["styles"] ||= JSON.parse("{}")
      return note("Style #{name} already exists", true) if operation == :create && styles[name]?
      inherited = styles[name]?.try(&.as_h) || {} of String => JSON::Any
      value = JSON::Any.new(inherited.merge(layer["style"]?.try(&.as_h) || {} of String => JSON::Any))
      if operation == :detach
        layer.as_h["style"] = value
        layer.as_h.delete("class")
      else
        styles.as_h[name] = value
        layer.as_h["class"] = JSON::Any.new(name)
        layer.as_h.delete("style")
      end
      replace_screen(file, data)
      note("")
    rescue error
      problem(error)
    end

    private def explain_style(node, data)
      sources = {} of String => String
      if name = node["class"]?.try(&.as_s)
        data["styles"][name].as_h.each { |key, value| sources[key] = "#{value}  ·  #{name}" }
      end
      node["style"]?.try(&.as_h.each { |key, value| sources[key] = "#{value}  ·  Local" })
      node["sizes"]?.try(&.[@device.downcase]?).try(&.as_h.each { |key, value| sources[key] = "#{value}  ·  #{@device}" })
      sources.each { |key, info| panel << H.text_label(context.font, "#{key}   #{info}", muted: true) }
    end
  end
end
