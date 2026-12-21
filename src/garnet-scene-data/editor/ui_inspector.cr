module Garnet::Editor
  class UIBuilder
    @sections = Set{"Content", "Layout", "Appearance"}
    @body : Entity?
    @state = "normal"
    @local_size = false
    @tokens : String?

    private def panel
      @body || @properties
    end

    private def section(title, &)
      open = @sections.includes?(title)
      header = H.icon_label_button(context.font, open ? Icons::CHEVRON_DOWN : Icons::CHEVRON_RIGHT, title,
        height: 30_f32, icon_size: 10_f32, icon_color: H::MUTED, variant: :quiet, test_id: "ui-section:#{title}") do
        @sections.delete(title) unless @sections.add?(title)
        @seen = nil
      end
      header << U::FocusId.new("ui-section:#{title}")
      focus_box(header, H::INPUT_BG)
      @properties << header
      return unless open
      body = U::Widgets.panel(U::Style.new(layout: L::Style.new(min_width: 0, padding: 5, gap: 6, shrink: 0)))
      @properties << body
      @body = body
      yield
    ensure
      @body = nil
    end

    @mixed = Set(String).new

    private def selection_styles(root)
      @mixed.clear
      @selected_styles.clear
      return unless @multi.size > 1
      UIDocument.walk(root) do |item, _|
        if @multi.includes?(item["id"].as_s)
          @selected_styles[item["id"].as_s] = item["style"]?.try(&.as_h) || {} of String => JSON::Any
        end
      end
      styles = @selected_styles.values
      styles.each do |style|
        style.each_key { |key| @mixed << key if styles.any? { |other| other[key]? != style[key]? } }
      end
    end

    private def inspector(root, data)
      if trace = @canvas.trace
        trace_inspector(trace, root, data)
      elsif project = @component_project
        project_components(project, data)
      else
        widget_inspector(root, data)
      end
    end

    private def widget_inspector(root, data)
      selection_styles(root)
      node = UIDocument.find(root, @selected) || root
      id, kind = node["id"].as_s, node["type"].as_s
      label = @multi.size > 1 ? "#{@multi.size} layers" : kind.tr("_", " ").capitalize
      heading(@properties, label)
      review_issues
      section("Reading order") { reading_order(node) } if @review
      commands(root, node, id)
      if @multi.size > 1
        arrange_controls(root, id)
      else
        identity(node, id, data)
        section("Inspect") { inspect_layout(node, data) }
        content(node, kind)
      end
      motion_settings(node) if @motion_open && @multi.size <= 1 && node["motion"]?
      style_inspector(node, kind, id, data)
      if @multi.size <= 1
        section("Interaction") { behavior(node, root) }
        section("Accessibility") { semantics(node) } unless reading_order_open?
        section("Component") { component_editor(node, data) }
      end
      routes
      if @multi.size <= 1
        section("Bindings") do
          choose_model(data)
          bindings(node, kind)
        end
      end
      section("Shared style") { shared_style(node, data) } if @multi.size <= 1
      section("Theme") { theme_picker(data) }
    end

    private def identity(node, id, data)
      field("Widget ID", id, "id") do |value|
        edit({op: "update_node", id: id, values: {id: value}})
        select_node(value) unless @error
      end
      if @locked.includes?(id)
        @properties << button("Unlock to edit", "unlock") { toggle_lock(id) }
      end
      if node["type"].as_s == "instance"
        @properties << H.text_label(context.font, "Uses #{node["component"]}", color: H::ACCENT)
        picked_source(node, data)
      end
    end

    private def content(node, kind)
      definition = Catalog::ENTRIES[kind]? || return
      fields = definition.fields
      return if fields.empty?
      section("Content") do
        if kind == "collection"
          collection_content(node)
        else
          fields.each do |key|
            next if kind == "image" && key == "slice" # Edited with the crop rectangle.
            if property = definition.properties.find(&.key.==(key))
              project_property(node, property)
            else
              property_editor(node, key)
            end
          end
        end
        if binding = node["bind"]?.try(&.as_s)
          sample_editor(binding, "sample") unless binding.starts_with?("item.")
        end
      end
      locale_picker(node) if fields.includes?("locale_key")
    end

    private def project_property(node, property)
      typed_field(property, node[property.key]?, "property:#{property.key}") do |value|
        update(node, property.key, value)
      end
    end

    private def typed_field(property, override, control, baseline = property.default, &apply : JSON::Any? -> Nil)
      value = override || baseline
      target = baseline.to_s.presence || "empty"
      reset = H.icon_button(Icons::RESET, "Reset #{property.label} to #{target}", variant: :quiet,
        size: 18_f32, enabled: !!override, test_id: "ui-reset:#{control}") { apply.call(nil) }
      if property.kind.boolean? || property.kind.choice?
        line = H.row
        line << field_label(property.label, nil)
        line << typed_options(property, value, control, apply)
        line << H.spacer if property.kind.boolean?
        line << reset
        panel << line
      else
        field(property.label, value, control, reset: reset) do |text|
          apply.call(property.parse(text))
        end
      end
    end

    private def typed_options(property, value, control, apply)
      if property.kind.boolean?
        on = value.as_bool? || false
        return button(on ? "On" : "Off", control, on, :default) { apply.call(JSON::Any.new(!on)) }
      end
      row = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, grow: 1, basis: 0, min_width: 0, gap: 4, wrap: true)))
      property.choices.each do |option|
        active = value.as_s? == option
        row << button(option, "#{control}:#{option}", active, :default) { apply.call(JSON::Any.new(option)) }
      end
      row
    end

    private def update(node, key, value)
      edit({op: "update_node", id: node["id"], values: {key => value}})
    end

    private def warning_color(node, key)
      apply = ->(text : String) { update(node, key, text.strip.presence); nil }
      reset = H.icon_button(Icons::RESET, "Reset warning color to destructive", variant: :quiet,
        size: 18_f32, enabled: node.as_h.has_key?(key), test_id: "ui-reset:#{key}") { apply.call("") }
      field("Warning color", node[key]? || "destructive", key, reset: reset, &apply)
      tokens(key, apply) if @tokens == key
    end

    private def property_editor(node, key)
      label = key.tr("_", " ").capitalize
      case key
      when "warning_below_percent"
        field("Warn below (%)", node[key]?, key) { |text| update(node, key, text.presence.try(&.to_f)) }
      when "warning_color"
        warning_color(node, key)
      when "value", "divisor", "step", "minimum", "maximum", "row_height", "transition_ms"
        field(label, node[key]?, key) { |text| update(node, key, text.presence.try(&.to_f)) }
      when "crop"
        image_editor(node)
      when "selected", "columns"
        field(label, node[key]?, key) { |text| update(node, key, text.presence.try(&.to_i)) }
      when "checked", "multiline", "draggable", "descending", "initial_focus", "modal"
        on = node[key]?.try(&.as_bool) || false
        panel << button(label, key, on) { toggle_attribute(node, key, !on) }
      when "options", "items"
        field(label, node[key]?.try(&.as_a.join(" | ")), key) do |value|
          values = value.split('|').map(&.strip).reject(&.empty?)
          update(node, key, values)
        end
        panel << H.text_label(context.font, "Separate entries with |", size: 11_f32, muted: true)
      when "mask", "shape"
        geometry_picker(node, key)
      when "source"
        ref = @active_reference
        panel << button(node["source"].as_s, "pick-image") do
          context.pick_asset("Replace image", kinds: ["texture"]) do |image|
            update(node, key, image) if @active_reference == ref
            nil
          end
        end
      else attribute(node, key)
      end
    end

    private def toggle_attribute(node, key, enabled)
      if key == "multiline" && !enabled
        # Blur can commit new text in the same click as the toggle.
        id = node["id"].as_s
        latest = current.try { |file| UIDocument.find(working_tree(file.document.tree)["root"], id) } || return
        if latest["text"]?.try(&.as_s.includes?('\n'))
          return note("Remove line breaks before turning off Multiline", true)
        end
      end
      update(node, key, enabled)
    end

    private def behavior(node, root)
      destinations(root, node) if node["type"].as_s == "button"
      attribute(node, "tooltip")
      attribute(node, "bind_visible")
      attribute(node, "bind_enabled")
      property_editor(node, "initial_focus")
      parent = parent_of(root, node["id"].as_s)
      property_editor(node, "modal") if parent.try(&.["type"].as_s) == "stack"
      heading(panel, "Focus neighbors")
      %w[left right up down].each do |direction|
        focus = node["focus"]? || JSON.parse("{}")
        field(direction.capitalize, focus[direction]?, "focus:#{direction}") do |value|
          links = focus.as_h.dup
          value.empty? ? links.delete(direction) : (links[direction] = JSON::Any.new(value))
          update(node, "focus", links)
        end
      end
    end

    private def semantics(node)
      attribute(node, "accessible_name")
      field("Read order", node["reading_order"]?, "reading_order") do |value|
        text = value.strip.presence
        order = text.try(&.to_i?)
        raise ArgumentError.new("Use a whole number for reading order") if text && !order
        update(node, "reading_order", order)
      end
      attribute(node, "role")
      attribute(node, "test_id")
      if entry = @canvas.frame.try(&.accessibility.find { |item| item.entity[Garnet::Name]?.try(&.value) == node["id"].as_s })
        panel << H.text_label(context.font, "#{entry.role}  ·  #{entry.label || "Unnamed"}", muted: true)
      end
    end

    private def inspect_layout(node, data)
      id = node["id"].as_s
      if entry = @canvas.frame.try(&.elements.find { |item| item[1] == id })
        box = entry[3]
        panel << H.text_label(context.font, "#{box.width.round(1)} × #{box.height.round(1)}  at  #{box.x.round(1)}, #{box.y.round(1)}")
        panel << H.text_label(context.font, "Parent   #{parent_of(data["root"], id).try(&.["id"]) || "Device"}", muted: true)
        layout = entry[0][U::Style].layout
        if layout.absolute?
          panel << H.text_label(context.font, "#{layout.pin_right? ? "Right" : "Left"} #{layout.x.round(1)}   #{layout.pin_bottom? ? "Bottom" : "Top"} #{layout.y.round(1)}", muted: true)
        end
        geometry = entry[0][U::Box]
        edges = geometry.insets
        panel << H.text_label(context.font, "Writing direction   #{geometry.writing_direction}", muted: true)
        panel << H.text_label(context.font, "Insets   Left #{edges.left.round(1)}   Right #{edges.right.round(1)}", muted: true)
      else
        panel << H.text_label(context.font, "Outside the visible layout", muted: true)
      end
      explain_style(node, data, entry.try(&.[0]))
    end

    private def style_inspector(node, kind, id, data)
      style = node["style"]? || JSON.parse("{}")
      section("Layout") do
        if container?(kind)
          choices(style, id, "direction", %w[column row column_reverse row_reverse], kind == "row" ? "row" : "column")
          choices(style, id, "align", %w[start center end stretch], "stretch")
          choices(style, id, "justify", %w[start center end space_between space_around space_evenly], "start")
        end
        writing_direction_controls(style, id)
        sized_fields(node, style, id, data)
        style_switches(style, id, %w[wrap absolute clip])
      end
      if kind.in?("label", "rich_text", "button", "select", "tabs", "radio_group", "checkbox", "switch")
        section("Typography") { typography(style, id) }
      end
      section("Constraints") do
        %w[min_width max_width min_height max_height basis].each { |key| style_field(style, id, key) }
        %w[padding margin].each do |prop|
          heading(panel, prop.capitalize)
          %w[start end top right bottom left].each { |edge| style_field(style, id, "#{prop}_#{edge}") }
        end
      end
      section("Appearance") { appearance(node, id, style) }
      section("Edge borders") { edges(style, id) }
    end

    private def typography(style, id)
      names = U::Declarative::FontLibrary.names
      unless names.empty?
        text_options(style, id, "font_family", "Family", names.to_h { |name| {name, name} }, "")
      end
      text_options(style, id, "text_align", "Align", {"start" => "Start", "center" => "Center", "end" => "End"}, "start")
      text_options(style, id, "text_direction", "Reading", {"auto" => "Auto", "ltr" => "LTR", "rtl" => "RTL"}, "auto")
      text_options(style, id, "text_wrap", "Wrap", {"word" => "Words", "break_word" => "Break long words"}, "word")
      %w[line_height max_lines].each { |key| style_field(style, id, key) }
      panel << H.text_label(context.font, "Limit lines to show an ellipsis.", muted: true)
    end

    private def writing_direction_controls(style, id)
      text_options(style, id, "writing_direction", "Writing", {"inherit" => "Inherit", "ltr" => "LTR", "rtl" => "RTL"}, "inherit")
    end

    private def text_options(style, id, key, title, options, fallback)
      line = H.row(wrap: true)
      line << H.text_label(context.font, title, muted: true)
      current = style[key]?.try(&.as_s) || fallback
      options.each do |value, name|
        active = !@mixed.includes?(key) && current == value
        line << button(name, "#{key}:#{value}", active, :default) do
          edit({op: "set_style", id: id, values: {key => value}})
        end
      end
      if style[key]? || @mixed.includes?(key)
        line << H.icon_button(Icons::RESET, "Reset #{key.tr("_", " ")}", variant: :quiet, size: 18_f32, test_id: "ui-reset:#{key}") do
          edit({op: "set_style", id: id, values: {key => nil}})
        end
      end
      panel << line
    end

    private def sized_fields(node, style, id, data)
      local = @local_size && @multi.size <= 1
      active = local ? node["sizes"]?.try(&.[@device.downcase]?) || JSON.parse("{}") : style
      if @multi.size <= 1
        panel << button(local ? "Editing #{@device} overrides" : "All devices", "size-scope", local) { @local_size = !@local_size; @seen = nil }
      end
      rules = style_rules(node, data, nil)
      resolved = ->(key : String) {
        rules[key]?.try(&.reverse_each.find { |rule| local || rule.scope != "sizes" }).try(&.value.as_bool) || false
      }
      if resolved.call("absolute") || @mixed.includes?("absolute")
        pin_axis(id, active, local, "pin_right", resolved.call("pin_right"), "X", "Left", "Right")
        pin_axis(id, active, local, "pin_bottom", resolved.call("pin_bottom"), "Y", "Top", "Bottom")
        %w[x y].each { |key| style_field(active, id, key, local ? "sizes" : nil) }
      end
      %w[width height padding gap margin grow shrink].each { |key| style_field(active, id, key, local ? "sizes" : nil) }
    end

    private def pin_axis(id, active, local, key, reversed, axis, first, last)
      apply = ->(value : Bool?) {
        if local
          patch_variant(id, "sizes", @device.downcase, {key => JSON::Any.new(value)})
        else
          edit({op: "set_style", id: id, values: {key => value}})
        end
      }
      row = H.row
      row << H.text_label(context.font, "#{axis} from", muted: true)
      {first, last}.each do |edge|
        reverse = edge == last
        selected = !@mixed.includes?(key) && reversed == reverse
        row << button(edge, "pin:#{edge.downcase}", selected, :default) { apply.call(reverse) }
      end
      if active[key]? || @mixed.includes?(key)
        row << H.icon_button(Icons::RESET, "Reset #{axis} pin", variant: :quiet, size: 18_f32, test_id: "ui-reset:#{key}") { apply.call(nil) }
      end
      panel << row
    end

    private def appearance(node, id, style)
      if @multi.size > 1
        %w[background radius border border_color opacity foreground font_size].each { |key| style_field(style, id, key) }
        style_switches(style, id, %w[visible enabled])
        return
      end
      row = H.row(wrap: true)
      UICanvas::PAINT_STATES.each do |name|
        row << button(name.capitalize, "state:#{name}", @state == name) { @state = name; @seen = nil }
      end
      panel << row
      active = @state == "normal" ? style : node["states"]?.try(&.[@state]?) || JSON.parse("{}")
      %w[background radius border border_color opacity].each { |key| style_field(active, id, key, @state == "normal" ? nil : "states") }
      %w[foreground font_size].each { |key| style_field(style, id, key) } if @state == "normal"
      property_editor(node, "transition_ms")
      style_switches(style, id, %w[visible enabled])
    end

    private def style_switches(style, id, keys)
      row = H.row(wrap: true)
      keys.each do |key|
        on = style[key]?.try(&.as_bool)
        on = key.in?("visible", "enabled") if on.nil?
        row << button(@mixed.includes?(key) ? "#{key.capitalize} · Mixed" : key.capitalize, key, on && !@mixed.includes?(key)) { edit({op: "set_style", id: id, values: {key => !on}}) }
      end
      panel << row
    end

    private def style_field(style, id, key, group = nil)
      variant = group == "sizes" ? @device.downcase : @state
      apply = ->(text : String) {
        value = text.strip.presence
        value = value.to_f? || value if value && !key.in?("background", "foreground", "border_color")
        if group
          patch_variant(id, group, variant, {key => JSON.parse(value.to_json)})
        else
          edit({op: "set_style", id: id, values: {key => value}})
        end
        nil
      }
      style_input(key, style[key]?, id, apply, group, variant)
      tokens(key, apply) if @tokens == key
    end

    private def style_input(key, value, id, apply, group, variant)
      mixed = @mixed.includes?(key)
      unit = if @multi.size <= 1 && key.in?("width", "height")
               percent = value.to_s.ends_with?("%")
               label = value ? (percent ? "%" : "pt") : "Auto"
               button(label, "unit:#{key}") do
                 if converted = @canvas.converted_size(id, key, !percent && !!value)
                   apply.call(converted)
                 else
                   note("Frame the widget before changing units", true)
                 end
               end
             end
      drag = numeric_drag(key, value, id, group, variant)
      field(key.tr("_", " ").capitalize, mixed ? nil : value, key, unit, mixed, drag, &apply)
    end

    private def patch_variant(id, group, variant, changes)
      node = current.try { |file| UIDocument.find(working_tree(file.document.tree)["root"], id) } || return
      options = node[group]?.try(&.as_h.dup) || {} of String => JSON::Any
      patch = options[variant]?.try(&.as_h.dup) || {} of String => JSON::Any
      changes.each { |key, value| value.raw.nil? ? patch.delete(key) : (patch[key] = value) }
      patch.empty? ? options.delete(variant) : (options[variant] = JSON::Any.new(patch))
      update(node, group, options)
    end
  end
end

require "./ui_token_picker"
