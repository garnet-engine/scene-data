module Garnet::Editor
  class UIBuilder
    private alias Icons = AnimationIcons

    private def button(text, key, marked = false, variant = :quiet, enabled = true, &block : ->)
      H.action_button(context.font, text, marked: marked, variant: variant, enabled: enabled, test_id: "ui-#{key}", &block)
    end

    private def heading(panel, text)
      panel << H.library_heading(context.font, text)
    end

    private def toolbar(file)
      DEVICES.each do |name, size|
        @tools << button(name, "device:#{name}", @device == name) do
          @device = name
          @canvas.device(*size)
        end
      end
      @tools << H.spacer
      @tools << H.icon_button(Icons::ZOOM_OUT, "Zoom out", variant: :quiet, test_id: "ui-zoom-out") { @canvas.zoom(0.8_f32) }
      @tools << button("Fit", "fit") { @canvas.fit }
      @tools << H.icon_button(Icons::ZOOM_IN, "Zoom in", variant: :quiet, test_id: "ui-zoom-in") { @canvas.zoom(1.25_f32) }
      @tools << H.icon_button(Icons::FIT_SEL, "Frame selected widget", variant: :quiet, test_id: "ui-frame") { @canvas.frame_selection }
      @tools << H.divider
      @tools << button("Guides", "guides", @canvas.guides?) { @canvas.toggle_guides }
      @tools << button(@canvas.testing? ? "Edit" : "Test", "test", @canvas.testing?, :primary, !!file) { @canvas.toggle_test }
    end

    private def status(file)
      font = context.font
      dimensions = DEVICES[@device].join(" × ")
      @footer << H.text_label(font, dimensions, muted: true)
      hint = if @canvas.testing?
               @canvas.action.try { |id| "Action · #{id}" } || "Click the canvas to test navigation"
             elsif file
               "Alt-drag to pan · Drag handles to resize"
             else
               "Create a screen or theme to begin"
             end
      @footer << H.flex_label(font, (@canvas.action ? hint : @notice.presence || hint), color: @error ? Color.hex(0xf57c73) : H::MUTED, size: 11_f32)
      @footer << button(file.try(&.dirty?) ? "Save *" : "Save", "save", false, :default, !!file) { save }
    end

    private def library(database, root)
      font = context.font
      heading(@library, "Project UI")
      unless database
        @library << H.text_label(font, "Open a project to create UI.", muted: true)
        return
      end
      name, field = H.text_input(font, grow: 1_f32, name: "New asset name", test_id: "ui-name") { |value| create("ui", value) }
      line = H.row(wrap: true)
      line << field
      line << button("+ Screen", "new", false, :primary) { create("ui", name.buffer.text) }
      line << button("+ Theme", "new-theme", false, :default) { create("theme", name.buffer.text) }
      @library << line
      %w[ui theme].each do |kind|
        database.entries(kind).each do |entry|
          line = H.row
          title = File.basename(entry.path, ".#{kind}.json")
          title += " *" if context.session.try(&.open_document?(entry.reference)).try(&.dirty?)
          line << item(title, kind, "asset:#{entry.reference}", entry.reference == active_reference) { open_asset(entry.reference) }
          @library << line
        end
      end
      return unless root
      heading(@library, "Widgets")
      palette = H.row(wrap: true)
      U::Declarative::VALID_TYPES.each do |kind|
        source = button(kind.tr("_", " ").capitalize, "add:#{kind}", false, :default) { add(root, kind) }
        source << draggable("ui-type", kind)
        palette << source
      end
      @library << palette
      heading(@library, "Layers")
      hierarchy(root, 0)
    end

    private def item(name, detail, key, selected, &block : ->)
      entity = U::Widgets.button(style: U::Style.new(layout: L::Style.new(direction: :row, align: :center, gap: 4_f32,
        height: L::Length.points(26_f32), grow: 1_f32, padding: 4_f32, min_width: 0_f32), clip: true))
      entity << Button.new
      entity << Quiet.new
      entity << U::Current.new if selected
      entity << U::Semantics.new(:button, name, test_id: "ui-#{key}")
      entity << U::CursorHint.new(:hand)
      if detail.in?("ui", "theme")
        icon = detail == "ui" ? Icons::DOPESHEET : Icons::PARAMETERS
        entity << H.icon_glyph(icon, size: 14_f32, color: selected ? H::ACCENT : H::MUTED)
      end
      entity << H.flex_label(context.font, name, size: 12_f32, color: selected ? H::ACCENT : H::FG)
      entity << H.text_label(context.font, detail, size: 10_f32, muted: true)
      entity[U::Interactive].state.on(:click) { |event| event.defer { block.call } }
      entity
    end

    private def draggable(kind, id)
      U::Draggable.new(-> { U::DragPayload.new(kind, [id], id).as(U::DragPayload?) })
    end

    private def hierarchy(node, depth)
      id, type = node["id"].as_s, node["type"].as_s
      line = H.row(gap: 2_f32)
      indent = {depth, 6}.min * 10_f32
      line << U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(indent)))) if depth > 0
      children = node["children"]?.try(&.as_a)
      if children && !children.empty?
        icon = @collapsed.includes?(id) ? Icons::CHEVRON_RIGHT : Icons::CHEVRON_DOWN
        line << H.icon_button(icon, "Toggle #{id}", size: 18_f32, variant: :quiet, test_id: "ui-fold:#{id}") do
          @collapsed.add(id) unless @collapsed.delete(id)
          @seen = nil
        end
      end
      entry = item(id, type, "node:#{id}", id == @selected) { select_node(id) }
      entry << draggable("ui-node", id) if depth > 0
      if CONTAINERS.includes?(type)
        entry << U::Droppable.new(%w[ui-node ui-type])
        entry[U::Interactive].state.on(:drop) do |event|
          if payload = event.payload
            event.defer do
              if payload.kind == "ui-type"
                current.try { |file| add(file.document.tree["root"], payload.items.first, id) }
              else
                edit({op: "move_node", id: payload.items.first, parent: id})
              end
              @collapsed.delete(id)
            end
          end
        end
      end
      line << entry
      @library << line
      children.try(&.each { |child| hierarchy(child, depth + 1) }) unless @collapsed.includes?(id)
    end

    private def parent_of(root, id)
      UIDocument.walk(root) do |node, _|
        return node if node["children"]?.try(&.as_a.any? { |child| child["id"].as_s == id })
      end
      nil
    end

    private def add(root, kind, destination = nil, copy : JSON::Any? = nil)
      if destination.nil?
        chosen = UIDocument.find(root, @selected) || root
        container = CONTAINERS.includes?(chosen["type"].as_s) ? chosen : parent_of(root, @selected)
        return note("Select a container", true) unless container
        destination = container["id"].as_s
      end
      node = copy.try(&.clone) || default_node(kind)
      used = Set(String).new
      UIDocument.walk(root) { |child, _| used << child["id"].as_s }
      UIDocument.walk(node) do |child, _|
        base = child["id"].as_s
        id = base
        i = 1
        while used.includes?(id)
          i += 1
          id = "#{base}_#{i}"
        end
        used << id
        child.as_h["id"] = JSON::Any.new(id)
        child.as_h.delete("test_id") if copy
      end
      edit({op: "add_node", parent: destination, node: node})
      unless @error
        @collapsed.delete(destination)
        select_node(node["id"].as_s)
      end
    end

    private def default_node(kind)
      case kind
      when "label"     then JSON.parse({id: kind, type: kind, text: "Label", style: {font_size: 18}}.to_json)
      when "rich_text" then JSON.parse({id: kind, type: kind, markup: "Rich text"}.to_json)
      when "button" then JSON.parse({id: kind, type: kind, text: "Button", action: "confirm", style: {
        height: 40, padding: 8, radius: 5, background: "primary", foreground: "primary_foreground", align: "center", justify: "center",
      }}.to_json)
      when "progress" then JSON.parse({id: kind, type: kind, value: 0.5, style: {height: 18, width: 180}}.to_json)
      when "spacer"   then JSON.parse({id: kind, type: kind, style: {grow: 1}}.to_json)
      else                 JSON.parse({id: kind, type: kind, style: {padding: 12, gap: 8, background: "surface"}, children: [] of String}.to_json)
      end
    end

    private def field(name, value, key, &apply : String ->)
      line = H.row
      label = U::Widgets.label(U::Label.new(name, context.font, 12_f32, H::MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(92_f32)), clip: true))
      line << label
      if key.starts_with?("colors:") || key.in?("background", "foreground", "border_color")
        color = swatch(key, value.to_s)
        chip = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(18_f32), height: L::Length.points(18_f32))))
        chip << U::BoxStyle.new(fill: color, radius: 4_f32, border: H::CARD_EDGE)
        line << chip
      end
      text = value.to_s
      input, editor = H.text_input(context.font, text, grow: 1_f32, name: name, test_id: "ui-field:#{key}") { |_| flush_field }
      editor << U::FocusId.new("ui-field:#{key}")
      owner = @active_reference
      commit = -> {
        current_text = input.buffer.text
        if text != current_text && owner == @active_reference
          @error = false
          apply.call(current_text)
          @invalid_field = @error
          text = current_text unless @error
        end
        nil
      }
      state = editor[U::Interactive].state
      state.on(:focus) { |_| @pending_field = commit }
      state.on(:blur) do |event|
        @pending_field = nil if @pending_field == commit
        event.defer { commit.call }
      end
      line << editor
      @properties << line
    end

    private def swatch(key, value)
      token = value.empty? && key.starts_with?("colors:") ? key.lchop("colors:") : value
      if name = U::ThemeAsset::KNOWN_TOKENS[token]?
        @theme.color?(name)
      else
        Text::RichText.parse_hex_color(token)
      end
    end

    private def inspector(root, data)
      node = UIDocument.find(root, @selected) || root
      id = node["id"].as_s
      type = node["type"].as_s
      heading(@properties, type.tr("_", " ").capitalize)
      @properties << H.text_label(context.font, "Clear a field to restore its default", muted: true, size: 11_f32)
      commands(root, node, id)
      field("Widget ID", id, "id") do |value|
        edit({op: "update_node", id: id, values: {id: value}})
        select_node(value) unless @error
      end
      if type.in?("label", "rich_text", "button")
        attribute(node, type == "rich_text" ? "markup" : "text")
        attribute(node, "locale_key")
        attribute(node, "bind")
        if binding = node["bind"]?.try(&.as_s)
          field("Sample", @samples[binding]?, "sample") { |value| @samples[binding] = value }
        end
        attribute(node, "action") if type == "button"
      elsif type == "progress"
        field("Value", node["value"]?, "value") { |text| edit({op: "update_node", id: id, values: {value: text.to_f? || -1}}) }
      end
      attribute(node, "test_id")
      style_inspector(node, type, id)
      theme_picker(data)
    end

    private def style_inspector(node, type, id)
      style = node["style"]? || JSON.parse("{}")
      heading(@properties, "Layout")
      if CONTAINERS.includes?(type)
        choices(style, id, "direction", %w[column row column_reverse row_reverse], type == "row" ? "row" : "column")
        choices(style, id, "align", %w[start center end stretch], "stretch")
        choices(style, id, "justify", %w[start center end space_between space_around space_evenly], "start")
      end
      %w[width height padding gap margin grow shrink].each { |key| style_field(style, id, key) }
      heading(@properties, "Appearance")
      %w[background foreground radius border border_color font_size].each { |key| style_field(style, id, key) }
      line = H.row(wrap: true)
      %w[visible enabled clip].each do |key|
        on = style[key]?.try(&.as_bool?) != false
        on = false if key == "clip" && !style[key]?
        line << button(key.capitalize, key, on, :default) { edit({op: "set_style", id: id, values: {key => !on}}) }
      end
      @properties << line
    end

    private def theme_picker(data)
      heading(@properties, "Screen theme")
      picker = H.row(wrap: true)
      picker << button("Default", "default-theme", !data["theme"]?) { edit({op: "set_theme", value: nil}) }
      context.assets.try(&.entries("theme").each do |entry|
        picker << button(entry.reference, "theme:#{entry.reference}", data["theme"]?.try(&.as_s) == entry.reference) { edit({op: "set_theme", value: entry.reference}) }
      end)
      @properties << picker
    end

    private def choices(style, id, key, options, fallback)
      @properties << H.text_label(context.font, key.capitalize, muted: true)
      line = H.row(wrap: true)
      options.each do |value|
        active = (style[key]?.try(&.as_s?) || fallback) == value
        line << button(value.tr("_", " ").capitalize, "#{key}:#{value}", active, :default) { edit({op: "set_style", id: id, values: {key => value}}) }
      end
      @properties << line
    end

    private def commands(root, node, id)
      row = H.row(wrap: true)
      parent = parent_of(root, id)
      if parent
        nodes = parent["children"].as_a
        index = nodes.index!(node)
        {"Up" => -1, "Down" => 1}.each do |name, delta|
          offset = index + delta
          row << button(name, name.downcase, false, :default, offset.in?(0...nodes.size)) do
            edit({op: "move_node", id: id, parent: parent["id"], index: offset})
          end
        end
      end
      row << button("Copy", "copy") { @clipboard = node.clone; note("Copied #{id}") }
      row << button("Paste", "paste", false, :default, !!@clipboard) { add(root, "", copy: @clipboard) }
      row << button("Delete", "delete", false, :danger, !!parent) { edit({op: "remove_node", id: id}) }
      @properties << row
    end

    private def attribute(node, key)
      field(key.tr("_", " ").capitalize, node[key]?, key) do |value|
        edit({op: "update_node", id: node["id"], values: {key => value.presence}})
      end
    end

    private def style_field(style, id, key)
      field(key.tr("_", " ").capitalize, style[key]?, key) do |text|
        value = text.strip.presence
        if value && !key.in?("background", "foreground", "border_color")
          value = value.to_f? || value
        end
        edit({op: "set_style", id: id, values: {key => value}})
      end
    end

    private def theme_inspector(data)
      heading(@properties, "Base theme")
      line = H.row
      %w[dark light].each do |base|
        line << button(base.capitalize, base, (data["base"]?.try(&.as_s?) || "dark") == base) { edit({op: "set_base", value: base}) }
      end
      @properties << line
      {"colors" => %w[background foreground surface muted primary primary_foreground accent border input ring destructive popover],
       "spacing" => %w[xs sm md lg xl], "radii" => %w[none sm md lg pill], "typography" => %w[xs sm md lg xl]}.each do |group, keys|
        heading(@properties, group.capitalize)
        keys.each do |key|
          field(key.tr("_", " ").capitalize, data[group]?.try(&.[key]?), "#{group}:#{key}") do |text|
            value = text.strip.presence
            edit({op: "set_token", group: group, name: key, value: group == "colors" ? value : value.try(&.to_f?) || value})
          end
        end
      end
    end
  end
end
