module Garnet::Editor
  class UIBuilder
    private alias Icons = AnimationIcons

    private def button(text, key, marked = false, variant = :quiet, enabled = true, &block : ->)
      id = "ui-#{key}"
      control = H.action_button(context.font, text, marked: marked, variant: variant, enabled: enabled, test_id: id, &block)
      control << U::FocusId.new(id)
      control
    end

    private def heading(panel, text)
      panel << H.library_heading(context.font, text)
    end

    # Custom fills override the normal button style, including its focus ring.
    private def focus_box(control, fill, edge = nil)
      state = control[U::Interactive].state
      control << U::Bind.apply(-> { state.focused? }, -> { state.revision }) do |node, focused|
        ring = focused ? U::Border.new(1_f32, :primary) : edge
        node << U::BoxStyle.new(fill: fill, radius: 3_f32, border: ring)
      end
    end

    private def toolbar(file, screen, revision)
      refresh_grid
      @flow_open = false unless screen
      @canvas_pair.try { |pair| pair << pair[U::Style].with_display(!@flow_open) }
      @flow_panel << @flow_panel[U::Style].with_display(@flow_open)
      return flow_tools(screen, revision) if @flow_open && screen
      DEVICES.each_key do |name|
        @tools << button(name, "device:#{name}", @device == name) do
          choose_device(name)
        end
      end
      @tools << H.spacer
      @tools << H.icon_button(Icons::ZOOM_OUT, "Zoom out", variant: :quiet, test_id: "ui-zoom-out") { @canvas.zoom(0.8_f32) }
      @tools << button("Fit", "fit") { preview_views.each { |_, canvas| canvas.fit } }
      @tools << H.icon_button(Icons::ZOOM_IN, "Zoom in", variant: :quiet, test_id: "ui-zoom-in") { @canvas.zoom(1.25_f32) }
      @tools << H.icon_button(Icons::FIT_SEL, "Frame selected widget", variant: :quiet, test_id: "ui-frame") { @canvas.frame_selection }
      @tools << H.divider
      @tools << button("Guides", "guides", @canvas.guides?) { @canvas.toggle_guides }
      if @canvas.testing?
        @tools << button("Trace", "trace", !!@canvas.trace, enabled: !!screen) { toggle_trace }
      else
        @tools << button("Flow", "flow", enabled: !!screen) { toggle_flow }
        @tools << button("Motion", "motion", @motion_open, enabled: !!file) { toggle_motion }
      end
      @tools << button("Review", "review", @review) do
        @review = !@review
        device_grid(false) unless @review
        @seen = nil
      end
      @tools << button(@canvas.testing? ? "Edit" : "Test", "test", @canvas.testing?, :primary, !!file) { @canvas.toggle_test }
    end

    private def status_hint(file)
      if @flow_open
        "Drag to connect · Double-click to edit"
      elsif @canvas.testing?
        @canvas.action.try { |id| "Action · #{id}" } || "Click the canvas to test navigation"
      elsif @multi.size > 1
        "#{@multi.size} selected · Shift for range · Ctrl or Cmd to toggle"
      elsif file
        "Alt-drag to pan · Drag handles to resize"
      else
        "Create a screen or theme to begin"
      end
    end

    private def status(file)
      font = context.font
      dimensions = preview_dimensions.join(" × ")
      dimensions += "  ·  #{comparison_name}" if comparison_name
      @footer << H.text_label(font, dimensions, muted: true)
      hint = status_hint(file)
      @footer << H.flex_label(font, (@canvas.action ? hint : @notice.presence || hint), color: @error ? Color.hex(0xf57c73) : H::MUTED, size: 11_f32)
      if !@review && issue_count > 0
        @footer << button("Issues (#{issue_count})", "show-issues") { show_issues }
      end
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
      project_assets(database)
      return unless root
      heading(@library, "Widgets")
      palette(root)
      layers(root)
    end

    private def item(name, detail, key, selected, &block : U::Event ->)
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
      entity[U::Interactive].state.on(:click) { |event| event.defer { block.call(event) } }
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
      entry = item(id, type, "node:#{id}", id == @selected || @multi.includes?(id)) { |event| choose_layer(id, event.modifiers) }
      entry << U::FocusId.new("ui-node:#{id}")
      layer_drop_target(entry, id, depth, container?(type))
      line << entry
      layer_action(id, node, line)
      line
    end

    private def parent_of(root, id)
      UIDocument.walk(root) do |node, _|
        return node if node["children"]?.try(&.as_a.any? { |child| child["id"].as_s == id })
      end
      nil
    end

    private def add_image(destination, index)
      owner = @active_reference
      context.pick_asset("UI image", kinds: ["texture"]) do |ref|
        if current && owner == @active_reference
          image = JSON.parse({type: "image", id: "image", source: ref, style: {width: 96, height: 96}}.to_json)
          add(working_tree(current.as(EditableFile).document.tree)["root"], "", destination, image, index)
        end
        nil
      end
    end

    private def add(root, kind, destination = nil, copy : JSON::Any? = nil, index : Int32? = nil)
      return add_image(destination, index) if kind == "image" && !copy
      if destination.nil?
        chosen = UIDocument.find(root, @selected) || root
        container = container?(chosen["type"].as_s) ? chosen : parent_of(root, @selected)
        return note("Select a container", true) unless container
        destination = container["id"].as_s
      end
      node = copy.try(&.clone) || default_node(kind)
      used = Set(String).new
      UIDocument.walk(root) { |child, _| used << child["id"].as_s }
      renamed = {} of String => String
      UIDocument.walk(node) do |child, _|
        base = child["id"].as_s
        id = base
        i = 1
        while used.includes?(id)
          i += 1
          id = "#{base}_#{i}"
        end
        used << id
        renamed[base] = id
        child.as_h["id"] = JSON::Any.new(id)
        child.as_h.delete("test_id") if copy
      end
      remap_links(node, renamed)
      operation = {op: "add_node", parent: destination, node: node}
      edit(index ? operation.merge({index: index}) : operation)
      unless @error
        @collapsed.delete(destination)
        select_node(node["id"].as_s)
      end
    end

    private def remap_links(root, renamed)
      UIDocument.walk(root) do |child, _|
        %w[navigate start].each do |key|
          if (ref = child[key]?) && (target = renamed[ref.as_s]?)
            child.as_h[key] = JSON::Any.new(target)
          end
        end
        child["focus"]?.try(&.as_h.transform_values! { |ref| JSON::Any.new(renamed[ref.as_s]? || ref.as_s) })
      end
    end

    private def default_node(kind)
      if definition = Catalog::ENTRIES[kind]?
        unless definition.properties.empty?
          return JSON.parse({id: kind, type: kind, style: {width: 120, height: 96}}.to_json)
        end
      end
      case kind
      when "label"     then JSON.parse({id: kind, type: kind, text: "Label", style: {font_size: 18}}.to_json)
      when "rich_text" then JSON.parse({id: kind, type: kind, markup: "Rich text"}.to_json)
      when "button" then JSON.parse({id: kind, type: kind, text: "Button", action: "confirm", style: {
        height: 40, padding: 8, radius: 5, background: "primary", foreground: "primary_foreground", align: "center", justify: "center",
      }}.to_json)
      when "progress" then JSON.parse({id: kind, type: kind, value: 0.5, style: {height: 18, width: 180}}.to_json)
      when "spacer"   then JSON.parse({id: kind, type: kind, style: {grow: 1}}.to_json)
      else                 control_node(kind)
      end
    end

    private def control_node(kind)
      case kind
      when "checkbox", "switch", "text_field"
        JSON.parse({id: kind, type: kind, text: kind.tr("_", " ").capitalize, style: {height: 36, padding: 6, background: "surface"}}.to_json)
      when "slider"
        JSON.parse({id: kind, type: kind, value: 0.5, style: {height: 32, width: 180}}.to_json)
      when "select", "radio_group"
        JSON.parse({id: kind, type: kind, options: ["First", "Second"], style: {height: kind == "select" ? 32 : 64}}.to_json)
      when "collection"
        key = @canvas.preview_data.try(&.schema).try(&.collections.keys.first?) || "items"
        JSON.parse({id: kind, type: kind, bind: key, row_height: 44, style: {height: 220},
                    children: [{id: "item_title", type: "label", bind: "item.name", style: {padding: 8}}]}.to_json)
      when "list"
        JSON.parse({id: kind, type: kind, items: ["First", "Second", "Third"], row_height: 28, style: {height: 140}}.to_json)
      when "stack" then menu_template
      when "tabs"
        pages = %w[first second].map { |id| {id: id, type: "column", style: {padding: 6, gap: 4}} }
        JSON.parse({id: kind, type: kind, options: ["First", "Second"], children: pages, style: {height: 180}}.to_json)
      else
        JSON.parse({id: kind, type: kind, style: {padding: 12, gap: 8, background: "surface"}, children: [] of String}.to_json)
      end
    end

    private def field_label(name, drag)
      label = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, align: :center,
        width: L::Length.points(92_f32), height: L::Length.points(26_f32), gap: 3_f32), clip: true))
      label << H.flex_label(context.font, name, color: H::MUTED, size: 12_f32)
      label << H.icon_glyph(Icons::RESIZE_HORIZONTAL, size: 12_f32, color: H::MUTED) if drag
      label
    end

    private def field(name, value, key, unit : Entity? = nil, mixed = false, drag : StyleDrag? = nil, *,
                      reset : Entity? = nil, multiline_height : Float32? = nil, font = context.font, &apply : String ->)
      line = H.row
      label = field_label(key == "accessible_name" ? "Name" : name, drag)
      line << label
      field_swatch(line, key, value)
      text = value.to_s
      input, editor = H.text_input(font, text, grow: 1_f32, name: name, test_id: "ui-field:#{key}",
        multiline_height: multiline_height) { |_| flush_field }
      drag_label(label, input, drag, name) if drag
      editor << U::FocusId.new("ui-field:#{key}")
      bind_field(editor, input, key, text, apply)
      expanded = multiline_height && multiline_height > 27_f32
      if expanded
        line << H.flex_label(context.font, "Shift+Enter for new line", size: 11_f32, color: H::MUTED)
      else
        line << editor
      end
      line << unit if unit
      line << H.text_label(context.font, "Mixed", muted: true) if mixed
      reset ||= field_reset(name, key, text, mixed, apply)
      if reset
        reset << U::FocusId.new("ui-reset:#{key}")
        line << reset
      end
      panel << line
      if expanded
        body = H.row
        body << editor
        panel << body
      end
    end

    private def bind_field(editor, input, key, text, apply)
      owner = {@active_reference, @component}
      state = editor[U::Interactive].state
      commit = -> {
        current_text = input.buffer.text
        if text != current_text && owner == {@active_reference, @component}
          @error = false
          begin
            apply.call(current_text)
          rescue ex : ArgumentError | OverflowError
            problem(ex)
          end
          @invalid_field = @error
          unless @error
            text = current_text
            @field_inputs[state] = {key, text, input} if @field_inputs.has_key?(state)
          end
        end
        nil
      }
      @field_inputs[state] = {key, text, input}
      @field_commits[state] = commit
      state.on(:blur) { |event| event.defer { commit.call } }
    end

    private def field_reset(name, key, text, mixed, apply)
      return if key == "id" || (text.empty? && !mixed)
      H.icon_button(Icons::RESET, "Reset #{name}", variant: :quiet, size: 18_f32, test_id: "ui-reset:#{key}") { apply.call("") }
    end

    private def color_chip(color, size = 18_f32)
      chip = U::Widgets.panel(U::Style.new(layout: L::Style.new(width: L::Length.points(size), height: L::Length.points(size), shrink: 0_f32)))
      chip << U::BoxStyle.new(fill: color, radius: 4_f32, border: H::CARD_EDGE)
      chip
    end

    private def field_swatch(line, key, value)
      if key.in?("padding", "gap", "radius", "font_size")
        control = H.icon_button(Icons::PARAMETERS, "Choose #{key.tr("_", " ")} token", size: 18_f32, marked: @tokens == key, variant: :quiet, test_id: "ui-swatch:#{key}") { toggle_tokens(key) }
        control << U::FocusId.new("ui-swatch:#{key}")
        line << control
        return
      end
      if key.starts_with?("colors:") || key.in?("background", "foreground", "border_color", "warning_color", "fill_color")
        color = swatch(key, value.to_s)
        chip = color_chip(color)
        unless key.starts_with?("colors:")
          chip << U::Interactive.new
          chip << U::FocusId.new("ui-swatch:#{key}")
          focus_box(chip, color, H::CARD_EDGE)
          chip << U::Semantics.new(:button, "Choose color token", test_id: "ui-swatch:#{key}")
          chip[U::Interactive].state.on(:click) { |event| event.defer { toggle_tokens(key) } }
        end
        line << chip
      end
    end

    private def toggle_tokens(key)
      @tokens = @tokens == key ? nil : key
      @seen = nil
    end

    private def swatch(key, value)
      token = value.empty? && key.starts_with?("colors:") ? key.lchop("colors:") : value
      if name = U::ThemeAsset::KNOWN_TOKENS[token]?
        @theme.color?(name)
      else
        Text::RichText.parse_hex_color(token)
      end
    end

    private def choices(style, id, key, options, fallback)
      panel << H.text_label(context.font, key.capitalize, muted: true)
      line = H.row(wrap: true)
      options.each do |value|
        active = !@mixed.includes?(key) && (style[key]?.try(&.as_s?) || fallback) == value
        line << button(value.tr("_", " ").capitalize, "#{key}:#{value}", active, :default) { edit({op: "set_style", id: id, values: {key => value}}) }
      end
      panel << line
    end

    private def order_buttons(row, parent, id)
      siblings = parent["children"].as_a.map(&.["id"].as_s)
      targets = @multi.size > 1 ? @multi : Set{id}
      indices = siblings.each_index.select { |i| targets.includes?(siblings[i]) }.to_a
      movable = indices.size == targets.size && targets.none? { |key| @locked.includes?(key) }
      {"Up" => -1, "Down" => 1}.each do |name, delta|
        enabled = movable && indices.all? { |i| (i + delta).in?(0...siblings.size) }
        row << button(name, name.downcase, false, :default, enabled) do
          shift_layers(parent["id"], siblings, indices, delta)
        end
      end
    end

    private def shift_layers(parent, siblings, indices, delta)
      file = current || return
      # Move the leading edge first so untouched indices stay valid.
      order = delta > 0 ? indices.reverse : indices
      ops = order.map { |i| JSON.parse({op: "move_node", id: siblings[i], parent: parent, index: i + delta}.to_json) }
      apply_edits(file, ops)
      note("")
    rescue error
      problem(error)
    end

    private def commands(root, node, id)
      row = H.row(wrap: true)
      parent = parent_of(root, id)
      order_buttons(row, parent, id) if parent
      if @multi.size > 1
        row << button("Group", "group-layers") { group_layers(root) }
        row << button("Delete selected", "remove-layers") { remove_layers }
        panel << row
        return
      end
      row << button("Copy", "copy") { @clipboard = node.clone; note("Copied #{id}") }
      row << button("Paste", "paste", false, :default, !!@clipboard) { add(root, "", copy: @clipboard) }
      row << button("Delete", "delete", false, :danger, !!parent) { edit({op: "remove_node", id: id}) }
      panel << row
    end

    private def attribute(node, key)
      attribute_field(node, key, key.tr("_", " ").capitalize, key) do |value|
        edit({op: "update_node", id: node["id"], values: {key => value.presence}})
      end
    end

    private def attribute_field(node, key, name, control, &apply : String ->)
      height = caption_height(node, key)
      font = height ? caption_font(node) : context.font
      field(name, node[key]?, control, multiline_height: height, font: font, &apply)
    end

    private def caption_height(node, key)
      return 104_f32 if key == "markup"
      return unless key == "text"
      return if node["type"]? == "text_field" && node["multiline"]? != true
      # Short control captions keep the same footprint as other properties.
      text = node[key]?.try(&.as_s?) || ""
      text.includes?('\n') || node["type"]? == "label" ? 58_f32 : 27_f32
    end

    # Keep markup in the editor face and fill gaps from the caption's project fonts.
    private def caption_font(node)
      name = node["style"]?.try(&.["font_family"]?).try(&.as_s?) || return context.font
      return context.font unless U::Declarative::FontLibrary.names.includes?(name)
      extra = U::Declarative::FontLibrary.fetch(name).regular
      Text::FontFamily.new((context.font.fonts + extra.fonts).uniq.first(64))
    end

    private def theme_inspector(data)
      heading(panel, "Base theme")
      line = H.row
      %w[dark light].each do |base|
        line << button(base.capitalize, base, (data["base"]?.try(&.as_s?) || "dark") == base) { edit({op: "set_base", value: base}) }
      end
      panel << line
      {"colors" => %w[background foreground surface muted primary primary_foreground accent border input ring destructive popover],
       "spacing" => %w[xs sm md lg xl], "radii" => %w[none sm md lg pill], "typography" => %w[xs sm md lg xl]}.each do |group, keys|
        heading(panel, group.capitalize)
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

require "./ui_asset_search"
