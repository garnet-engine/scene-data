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

    private record StyleRule, name : String, value : JSON::Any, scope : String? = nil, variant : String? = nil

    @style_detail : String?
    @style_filter = ""
    @style_owner : Tuple(String?, String?, String)?

    # Keep the stack for each property in application order. A component's
    # expanded defaults include its inputs, variant and instance overrides.
    private def style_rules(node, data, state)
      rules = {} of String => Array(StyleRule)
      if name = node["class"]?.try(&.as_s)
        add_rules(rules, data["styles"]?.try(&.[name]?), "Style · #{name}")
      end
      if node["type"] == "instance"
        base = JSON::Any.new(node.as_h.reject("style", "class", "sizes", "states"))
        source = U::Declarative::Templates.new(data, @device.downcase).resolve(base)
        add_rules(rules, source["style"]?, "Component · #{node["component"]}")
      end
      add_rules(rules, node["style"]?, "Local", "style")
      add_variant_rules(rules, node, source, "sizes", @device.downcase, @device)
      if state && !(source || node)["type"].as_s.in?("image", "shape")
        add_variant_rules(rules, node, source, "states", state, state.capitalize)
      end
      rules
    end

    private def add_variant_rules(rules, node, source, group, variant, name)
      if options = node[group]?
        add_rules(rules, options[variant]?, name, group, variant)
      elsif source && (patch = source[group]?.try(&.[variant]?))
        add_rules(rules, patch, "Component · #{name}")
      end
    end

    private def add_rules(rules, style, name, scope = nil, variant = nil)
      style.try &.as_h.each do |key, value|
        (rules[key] ||= [] of StyleRule) << StyleRule.new(name, value, scope, variant)
      end
    end

    private def edit_paint_state(entity)
      return if @canvas.testing?
      @canvas.forced_state.try { |state| return state }
      return "disabled" if entity && !entity[U::Style].enabled?
      return "selected" if entity.try(&.[U::Checked]?.try(&.checked?))
      "normal"
    end

    private def explain_style(node, data, entity)
      id = node["id"].as_s
      owner = {@active_reference, @component, id}
      if owner != @style_owner
        @style_owner = owner
        @style_filter = ""
        @style_detail = nil
      end
      state = edit_paint_state(entity)
      rules = style_rules(node, data, state)
      return if rules.empty?
      heading(panel, state ? "Style sources" : "Base styles · Test follows input")
      style_search
      keys = rules.keys.sort_by! { |key| {-rules[key].size, key} }
      keys.select! { |key| matches_style?(key, rules[key]) } unless @style_filter.empty?
      panel << H.text_label(context.font, "No matching styles", muted: true) if keys.empty?
      keys.each { |key| source_row(id, key, rules[key]) }
    end

    private def style_search
      row = H.row
      _, input = H.text_input(context.font, @style_filter, grow: 1_f32, name: "Filter properties, values or sources", test_id: "ui-style-filter") do |value|
        @style_filter = value.strip
        @seen = nil
      end
      row << H.text_label(context.font, "Filter", muted: true)
      row << input
      row << H.icon_button(Icons::CLOSE_X, "Clear style filter", variant: :quiet, test_id: "ui-clear-style-filter") { @style_filter = ""; @seen = nil }
      panel << row
    end

    private def matches_style?(key, rules)
      term = @style_filter.downcase
      key.tr("_", " ").includes?(term.tr("_", " ")) ||
        rules.any? { |rule| rule.name.downcase.includes?(term) || style_value(key, rule.value).downcase.includes?(term) }
    end

    private def style_value(key, value)
      text = value.to_s
      token = U::ThemeAsset::KNOWN_TOKENS[text]? || return text
      resolved = case key
                 when "background", "border_color", "foreground" then @theme.color?(token).try(&.to_hex)
                 when "gap", "padding"                           then @theme.spacing(token)
                 when "radius"                                   then @theme.radius(token)
                 when "font_size"                                then @theme.font_size(token)
                 end
      resolved ? "#{text} · #{resolved.to_s.rchop(".0")}" : text
    end

    private def source_row(id, key, rules)
      current = rules.last
      open = @style_detail == key
      title = key.tr("_", " ").capitalize
      value = style_value(key, current.value)
      icon = open ? Icons::CHEVRON_DOWN : Icons::CHEVRON_RIGHT
      row = H.icon_label_button(context.font, icon, title, variant: :quiet, marked: open, height: 24_f32,
        icon_size: 10_f32, icon_color: H::MUTED, tooltip: "#{title} · #{value} · #{current.name}", test_id: "ui-source:#{key}") do
        @style_detail = open ? nil : key
        @seen = nil
      end
      style_chip(row, key, current)
      row << H.flex_label(context.font, value, size: 11_f32, color: H::MUTED)
      source = current.name.size > 19 ? "#{current.name[0, 18]}…" : current.name
      row << H.text_label(context.font, source, size: 11_f32, color: H::ACCENT)
      panel << row
      return unless open
      rules.reverse_each.with_index { |rule, index| rule_row(id, key, rule, index.zero?) }
    end

    private def style_chip(line, key, rule)
      if key.in?("background", "foreground", "border_color") && (color = swatch(key, rule.value.to_s))
        line << color_chip(color, 12_f32)
      end
    end

    private def rule_row(id, key, rule, winner)
      label = "#{rule.name} · #{style_value(key, rule.value)}"
      line = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center, gap: 5_f32, padding_left: 14_f32, shrink: 0_f32)))
      style_chip(line, key, rule)
      line << H.text_label(context.font, winner ? "Active" : "Overridden", muted: !winner, size: 11_f32)
      line << H.flex_label(context.font, label, size: 11_f32, color: winner ? H::FG : H::MUTED)
      if scope = rule.scope
        owner = @seen
        revision = @revision
        line << H.icon_button(Icons::RESET, "Reset #{key} in #{rule.name}", variant: :quiet, size: 20_f32,
          enabled: !@locked.includes?(id), test_id: "ui-source-reset:#{scope}:#{key}") do
          next unless owner == @seen && revision == current.try(&.document.revision)
          if variant = rule.variant
            patch_variant(id, scope, variant, {key => JSON::Any.new(nil)})
          else
            edit({op: "set_style", id: id, values: {key => nil}})
          end
        end
      end
      panel << line
    end
  end
end
