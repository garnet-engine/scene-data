require "./ui_document"
require "./ui_preview_data"

module Garnet::Editor
  # A separate UI root keeps game layout units, focus and pointer capture
  # independent of Workshop. Both picking and outlines use its actual frame.
  class UICanvas
    include UI::KeyInputHandler

    private alias V = Garnet::Vector
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias Point = Tuple(Float32, Float32)
    private ACCENT = Color.hex(0xf6b47c)
    private GUIDE  = Color.hex(0x62cacf)
    getter entity : Entity
    getter? testing = false
    getter? guides = false
    getter frame : U::Frame?
    property pixel_overlay : Graphics::Texture?
    property pixel_picker : Proc(Tuple(Int32, Int32)?, Nil)?
    property pixel_marker : Tuple(Int32, Int32)?
    getter action : String?
    property selected : String?
    property selected_layers = Set(String).new
    @root : U::Root?
    @router = U::Router.new
    @width = 960_f32
    @height = 540_f32
    @scale = 1_f32
    @zoom = 1_f32
    @offset = {0_f32, 0_f32}
    @pan = {0_f32, 0_f32}
    @pan_start : Point?
    @resize : L::Rect?
    @horizontal = false
    @vertical = false
    @size : Point?
    @press : Point?

    def initialize(@select : Proc(String, Garnet::Input::Modifiers, Nil), @commit : Proc(String, Hash(String, JSON::Any), Nil), *, @reference : Bool = false)
      @entity = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32,
        min_height: 0_f32, min_width: 0_f32), background: Color.hex(0x15191e), clip: true))
      @entity << U::ContentPaint.new { |canvas, width, height| paint(canvas, width, height) }
      @entity << U::Semantics.new(:image, "UI canvas", test_id: @reference ? "ui-comparison" : "ui-canvas")
      @entity << U::Interactive.new
      @entity << U::KeyInputHost.new(self)
      input = @entity[U::Interactive].state
      input.on(:pointer_down, button: nil) do |event|
        if p = event.local_position
          if event.button.middle? || event.modifiers.alt?
            @pan_start = {p[0] - @pan[0], p[1] - @pan[1]}
          elsif event.button.left?
            press(p, event.modifiers)
          end
        end
      end
      input.on(:pointer_move, button: nil) { |event| event.local_position.try { |point| move(point) } }
      input.on(:pointer_up, button: nil) { |event| event.defer { release } }
      input.on(:pointer_cancel, button: nil) do |_|
        @trace.try(&.stop_playthrough("Slider gesture cancelled")) if @trace.try(&.drag)
        @router.blur
        cancel
      end
      @entity << U::WheelHandler.event do |wheel|
        if testing?
          route_wheel(wheel)
        else
          zoom(wheel.delta_y.positive? ? 1.1_f32 : 0.91_f32)
        end
        {wheel.delta_x, wheel.delta_y}
      end
    end

    @cursor = {0_f32, 0_f32}

    def clear_pixel_tools
      @pixel_overlay = nil
      @pixel_picker = nil
      @pixel_marker = nil
    end

    def close
      clear_pixel_tools
      cancel
      @trace = nil
      @page_paths.clear
      @router.close
      @root.try(&.close)
      @preview_data = nil
      @root = nil
      @frame = nil
      @focus_routes = nil
      @action = nil
    end

    @writing_direction = L::WritingDirection::LTR
    property? reduced_motion = false
    property? safe_area = false
    property device_insets : U::ContentInsets = U::ContentInsets::ZERO
    property? expanded_text = false
    property text_percent = 100
    property forced_state : String?
    PAINT_STATES = %w[normal hover pressed focus selected disabled]
    getter preview_data : UIPreviewData?
    @issues = [] of Tuple(String, String)
    getter? focus_map = false
    setter preview_clock : Proc(Time::Instant) = -> { Time.instant }
    @last_tick = Time.instant

    def toggle_focus
      @focus_map = !@focus_map
    end

    def mount(tree : JSON::Any?, theme : U::Theme, context : Context, samples : Hash(String, String), device : String, catalogs : UILocales? = nil, locale : String? = nil, direction : L::WritingDirection? = nil)
      close
      @guide_font = context.font
      @routes.clear
      @issues.clear
      @router = U::Router.new
      return unless tree
      doc = U::Declarative::Document.from_any(tree, size_class: device.downcase)
      schema = U::Declarative::ModelSchema.find(doc.model_name)
      @issues.concat(doc.binding_issues)
      # Keep invalid drafts inspectable. Only this isolated preview uses
      # synthetic targets, and the full contract is enforced on save.
      catalogs.try(&.errors.each { |message| @issues << {doc.root.id, message} })
      root = expanded_text? || locale || @forced_state || @text_percent != 100 ? preview_root(doc.root, catalogs, locale, theme, doc.model_name) : doc.root
      preview = @preview_data = UIPreviewData.new(samples, context, schema, expanded_text?, catalogs.try(&.widgets), locale)
      preview.collect(root)
      ctx = U::Declarative::MountContext.new(context.font, theme, values: preview.values, model: preview.model,
        locale: locale, writing_direction: direction,
        textures: preview.textures, reduced_motion: reduced_motion?, on_action: ->(id : String) { preview_command(id) })
      # The host controls the leading edge of a fixed-width screen. Keep it
      # in sync with the document even after incremental style updates.
      @writing_direction = ctx.writing_direction || L::WritingDirection::LTR
      doc = preview.preview_document(root, ctx)
      @issues.concat(preview.issues)
      node, _scope = doc.instantiate(ctx)
      index_pages(node) unless testing?
      edges = safe_insets
      host = U::Widgets.panel(U::Style.new(layout: L::Style.new(align: :start,
        padding_left: edges.left, padding_top: edges.top, padding_right: edges.right, padding_bottom: edges.bottom), clip: true))
      host << node
      @root = U::Root.new(host, theme)
      @last_tick = @preview_clock.call
      layout
      pose(nil, 0.0) unless testing?
      audit(doc.root)
    end

    # Templates have already resolved variants, slots and input substitutions.
    # Only the derived tree changes. IDs, binding keys and rich tags stay intact.
    private def preview_root(spec, catalogs, locale, theme, model_name)
      tree = JSON::Any.new(spec.attributes).clone
      UIDocument.walk(tree) do |node, _|
        if (state = @forced_state) && node["id"].as_s == @selected
          force_state(node, state)
        end
        if catalogs && locale
          catalogs.translate(node, locale, @issues)
          catalogs.widgets.try(&.translate_attributes(node.as_h, model_name, locale, @issues)) if model_name
        end
        if @text_percent != 100
          style = node.as_h["style"] ||= JSON::Any.new({} of String => JSON::Any)
          size = U::Declarative::StyleSpec.from_any(style).resolved_font_size(theme)
          style.as_h["font_size"] = JSON::Any.new({size.to_f64 * @text_percent / 100, 4096.0}.min)
        end
        next unless expanded_text?
        %w[text markup tooltip empty_text loading_text error_text].each do |prop|
          if text = node[prop]?.try(&.as_s)
            node.as_h[prop] = JSON::Any.new(Localization.pseudo(text))
          end
        end
        %w[options items].each do |prop|
          node[prop]?.try(&.as_a.map! { |text| JSON::Any.new(Localization.pseudo(text.as_s)) })
        end
      end
      U::Declarative::NodeSpec.from_any(tree)
    end

    # The runtime paints the state on top of the resolved device style. Route
    # every interaction to the chosen paint, even for a checked or disabled
    # widget. Merging paint into layout would also change border geometry.
    private def force_state(node, state)
      states = node.as_h.delete("states") || return
      patch = states[state]? || return
      node.as_h["states"] = JSON::Any.new(PAINT_STATES.to_h { |name| {name, patch} })
      node.as_h.delete("transition_ms")
    end

    @static_issues = 0

    def patch_widget(id, patch, theme)
      return false if expanded_text? || testing? || @text_percent != 100
      frame = @frame || return false
      node = frame.elements.find(&.[1].==(id)).try(&.[0]) || return false
      if patch.is_a?(String)
        label = node[U::Caption]?.try(&.label) || return false
        node << U::Caption.new(label.with_text(patch))
      else
        style = node[U::Style]
        updated = patch.to_ui_style(theme, style.layout.direction)
        node << style.with_layout(updated.layout)
      end
      layout
      @issues.pop(@issues.size - @static_issues)
      audit_bounds
      true
    end

    private def safe_insets
      safe_area? ? @device_insets : U::ContentInsets::ZERO
    end

    def safe_bounds
      edges = safe_insets
      L::Rect.new(edges.left, edges.top, @width - edges.horizontal, @height - edges.vertical)
    end

    def advance
      return if @trace.try(&.timed?)
      advance_to(@preview_clock.call)
    end

    private def advance_to(now)
      delta = now - @last_tick
      @last_tick = now
      return unless testing? && (root = @root) && root.needs_frame?
      root.advance(delta)
      layout
    end

    def accepts_text? : Bool
      testing? && !@trace.try(&.replay) && @router.editing_text?
    end

    def insert_text(value : String) : Bool
      return false unless accepts_text? && @router.text_input(value)
      stop_recording_text
      layout
      true
    end

    def paste_text(value : String) : Bool
      insert_text(value)
    end

    def copy_selection(&write : String ->) : Bool
      accepts_text? && @router.copy_text(&write)
    end

    def cut_selection(&write : String ->) : Bool
      return false unless accepts_text? && @router.cut_text(&write)
      stop_recording_text
      layout
      true
    end

    property pixel_scale = 1_f32

    def device(width, height)
      @width, @height = width.to_f32, height.to_f32
      fit
      layout
    end

    def fit
      @zoom = 1_f32
      @pan = {0_f32, 0_f32}
    end

    def zoom(factor)
      @zoom = (@zoom * factor).clamp(0.25_f32, 6_f32)
    end

    @viewport = {0_f32, 0_f32}

    def frame_selection
      box = selection || return
      width, height = @viewport
      return if width <= 32 || height <= 32 || box.width <= 0 || box.height <= 0
      scale = {(width - 32) / @width, (height - 32) / @height}.min
      @zoom = ({width / box.width, height / box.height}.min * 0.78_f32 / scale).clamp(0.25_f32, 6_f32)
      @pan = {((@width - box.width) / 2 - box.x) * scale * @zoom, ((@height - box.height) / 2 - box.y) * scale * @zoom}
    end

    def toggle_guides
      @guides = !@guides
    end

    def toggle_test
      cancel
      toggle_trace if @trace
      @router.blur
      @testing = !@testing
      @entity << U::RequestFocus.new if testing?
      layout
      @action = nil
    end

    private def layout(slider_move = false, scroll = nil, key = nil, drop = nil)
      return unless root = @root
      clear_pixel_tools
      profile = @trace.try(&.pending_profile(slider_move || !scroll.nil? || !key.nil?))
      at = @preview_clock.call if profile
      start = Time.instant if profile
      frame = root.layout(@width, @height, pixel_scale: @pixel_scale, writing_direction: @writing_direction, trace: profile)
      duration = Time.instant - start if start
      @router.present(frame)
      @trace.try(&.record(duration, root.layout_stats, @router.focused_id, frame, @preview_data, profile, at, scroll, key, drop)) if duration && profile && at
      @frame = frame
      @focus_routes = nil
    end

    private def edit_key(stroke)
      if accepts_text? && (command = U::TextCommand.parse?(stroke.key.to_s)) && @router.text_command(command, stroke.shift?)
        stop_recording_text
        layout
        return true
      end
      false
    end

    def handle_key(stroke : U::KeyStroke) : Bool
      return false if stroke.release? || stroke.primary?
      if stroke.key.escape? && (picker = @pixel_picker)
        picker.call(nil)
        return true
      end
      return false unless testing?
      test_key(stroke)
    end

    private def test_key(stroke)
      return true if @trace.try(&.replay)
      return true if edit_key(stroke)
      if stroke.key.escape?
        back_or_exit
        layout
        return true
      end
      key = stroke.key.tab? && stroke.shift? ? "Shift+Tab" : stroke.key.to_s
      return false unless UIPlaythrough::NAVIGATION_KEYS.includes?(key) || UIPlaythrough::ACTIVATION_KEYS.includes?(key)
      handled = route_preview_key(key)
      layout(key: handled ? key : nil)
      handled || !stroke.key.tab?
    end

    private def back_or_exit
      @trace.try(&.stop_playthrough("Use a Back button while recording")) if @trace.try(&.recording)
      toggle_test unless @router.escape
    end

    private def local(point)
      {(point[0] - @offset[0]) / @scale, (point[1] - @offset[1]) / @scale}
    end

    private def selected_entry
      @frame.try(&.elements.find { |entry| entry[1] == @selected })
    end

    private def selection
      selected_entry.try(&.[3])
    end

    # Only the free edges move. Resolve pins from the device preview so
    # classes and size overrides use the same handles as inline styles.
    private def resize_pins(entry)
      layout = entry[0][U::Style].layout
      layout.absolute? ? {layout.pin_right?, layout.pin_bottom?} : {false, false}
    end

    @drag_pins = {false, false}

    private def press(point, modifiers)
      return unless frame = @frame
      x, y = @cursor = local(point)
      if testing?
        begin_slider(frame, x, y)
        route_move(frame, down: true)
      elsif picker = @pixel_picker
        picker.call({x.floor.to_i, y.floor.to_i}) if 0 <= x < @width && 0 <= y < @height
      else
        edit_press(frame, x, y, modifiers)
      end
    end

    private def edit_press(frame, x, y, modifiers)
      if (selected = selected_entry) && handle?(selected, x, y, modifiers)
        resize_peers(frame)
        @resize = selected[3]
        @press = {x, y}
      elsif x.in?(0_f32..@width) && y.in?(0_f32..@height)
        target = frame.elements.reverse_each.find do |entry|
          rect = entry[3]
          x >= rect.x && y >= rect.y && x <= rect.x + rect.width && y <= rect.y + rect.height
        end
        @select.call(target[1], modifiers) if target
      end
    end

    private def near_edge?(start, size, reverse, cursor)
      (start + (reverse ? 0 : size) - cursor).abs * @scale < 7
    end

    private def handle?(entry, x, y, modifiers)
      return false if modifiers.shift? || modifiers.control? || modifiers.super?
      return false if @reference || @selected_layers.size > 1
      box = entry[3]
      @drag_pins = resize_pins(entry)
      edge_x = near_edge?(box.x, box.width, @drag_pins[0], x)
      edge_y = near_edge?(box.y, box.height, @drag_pins[1], y)
      @horizontal = edge_x && (edge_y || (box.y + box.height / 2 - y).abs * @scale < 7)
      @vertical = edge_y && (edge_x || (box.x + box.width / 2 - x).abs * @scale < 7)
      @horizontal || @vertical
    end

    private def move(point)
      @cursor = local(point)
      if start = @pan_start
        @pan = {point[0] - start[0], point[1] - start[1]}
      elsif testing?
        @frame.try { |frame| route_move(frame) }
      elsif (box = @resize) && (origin = @press)
        dx, dy = @cursor[0] - origin[0], @cursor[1] - origin[1]
        @snap_x = @snap_y = nil
        w = @horizontal && dx.abs > 0.01_f32 ? snap(box, dx, true, @drag_pins[0]) : box.width
        h = @vertical && dy.abs > 0.01_f32 ? snap(box, dy, false, @drag_pins[1]) : box.height
        @size = {w, h}
      end
    end

    private def release
      if testing? && !@pan_start && !@trace.try(&.replay)
        drop = UIPlaythrough::Drop.snapshot(@router.drag, @preview_data.try(&.collection_ids)) if @trace.try(&.recording)
        @router.up
        layout(drop: drop)
        if (trace = @trace) && (drag = trace.drag)
          finish_slider(trace, drag)
        end
      elsif (size = @size) && (id = selected)
        commit_resize(id, size)
      end
      cancel
    end

    private def commit_resize(id, size)
      frame = @frame || return
      box = @resize || return
      entry = frame.elements.find { |row| row[1] == id } || return
      node = entry[0]
      layout = node[U::Style].layout
      changes = {} of String => JSON::Any
      changes["width"] = length(node, layout.width, size[0], true, frame) if size[0] != box.width
      changes["height"] = length(node, layout.height, size[1], false, frame) if size[1] != box.height
      @commit.call(id, changes) unless changes.empty?
    end

    # Convert from the actual laid-out dimension, including flex and constraints.
    def converted_size(id, key, percent)
      frame = @frame || return
      entry = frame.elements.find { |row| row[1] == id } || return
      horizontal = key == "width"
      bounds = frame.box(entry[0])
      value = horizontal ? bounds.width : bounds.height
      return value.round(3).to_s unless percent
      span = parent_span(entry[0], horizontal, frame)
      "#{(value * 100 / span).round(3)}%" if span > 0
    end

    private def length(node, length, value, horizontal, frame)
      unless length.try(&.percent?)
        return value == value.round ? JSON::Any.new(value.to_i64) : JSON::Any.new(value.to_f64)
      end
      span = parent_span(node, horizontal, frame)
      return JSON::Any.new("#{length.try(&.value)}%") unless span > 0
      JSON::Any.new("#{(value * 100 / span).round(3)}%")
    end

    private def parent_span(node, horizontal, frame)
      # Detached preview nodes have no ECS World parent. Use the authored
      # tree in this frame and the device viewport for its outermost node.
      parent = frame.elements.find(&.[0].children.includes?(node)).try(&.[0])
      return content_span(parent, frame.box(parent), horizontal) if parent
      horizontal ? safe_bounds.width : safe_bounds.height
    end

    private def content_span(parent, bounds, horizontal)
      insets = parent[U::Box].insets
      horizontal ? bounds.width - insets.horizontal : bounds.height - insets.vertical
    end

    private def cancel
      @pan_start = @size = @press = nil
      @resize = nil
      @snap_x = @snap_y = nil
      @peers.clear
    end

    private def paint_baselines(canvas, x, y)
      id = @selected || return
      text_guides(id).each do |left, baseline, length|
        next unless length > 0
        canvas.fill(V::Path.rect(x + left * @scale, y + baseline * @scale, length * @scale, 1_f32), ACCENT)
      end
    end

    private def paint(canvas, width, height)
      return unless (frame = @frame) && width > 32 && height > 32
      @viewport = {width, height}
      @scale = {(width - 32) / @width, (height - 32) / @height}.min * @zoom
      x = (width - @width * @scale) / 2 + @pan[0]
      y = (height - @height * @scale) / 2 + @pan[1]
      @offset = {x, y}
      bounds = V::Path.rect(x, y, @width * @scale, @height * @scale)
      canvas.fill(bounds, Color.hex(0x292f37))
      canvas.save do
        canvas.translate(x, y)
        canvas.scale(@scale, @scale)
        canvas.draw(frame.drawing)
        if overlay = @pixel_overlay
          canvas.draw_image(Graphics::TextureRegion.new(overlay), @width, @height)
        end
      end
      canvas.stroke(bounds, Color.hex(0x485260), V::Stroke.new(width: 1))
      if safe_area?
        safe = safe_bounds
        canvas.stroke(V::Path.rect(x + safe.x * @scale, y + safe.y * @scale, safe.width * @scale, safe.height * @scale), GUIDE, V::Stroke.new(width: 1))
      end
      paint_focus(canvas, frame, x, y) if focus_map?
      return if testing?
      if guides?
        paint_baselines(canvas, x, y)
        frame.elements.each do |entry|
          r = entry[3]
          canvas.stroke(V::Path.rect(x + r.x * @scale, y + r.y * @scale, r.width * @scale, r.height * @scale), GUIDE, V::Stroke.new(width: 1))
        end
      end
      paint_selection(canvas, frame, x, y)
      if point = @pixel_marker
        marker = V::Path.rect(x + (point[0] + 0.5_f32) * @scale - 6, y + (point[1] + 0.5_f32) * @scale - 6, 12, 12)
        canvas.stroke(marker, Color.hex(0x15191e), V::Stroke.new(width: 3))
        canvas.stroke(marker, GUIDE, V::Stroke.new(width: 1.5))
      end
    end

    private def paint_selection(canvas, frame, x, y)
      if @selected_layers.size > 1
        frame.elements.each do |_, id, _, rect|
          next if id == @selected || !@selected_layers.includes?(id)
          canvas.stroke(V::Path.rect(x + rect.x * @scale, y + rect.y * @scale,
            rect.width * @scale, rect.height * @scale), ACCENT, V::Stroke.new(width: 1))
        end
      end
      entry = selected_entry || return
      box = entry[3]
      right, bottom = resize_pins(entry)
      w, h = @size || {box.width, box.height}
      left = x + (box.x + (right ? box.width - w : 0_f32)) * @scale
      top = y + (box.y + (bottom ? box.height - h : 0_f32)) * @scale
      canvas.stroke(V::Path.rect(left, top, w * @scale, h * @scale), ACCENT, V::Stroke.new(width: 1.5))
      return if @reference || @selected_layers.size > 1
      paint_snap(canvas, x, y, left, top, w * @scale, h * @scale)
      fx = right ? 0_f32 : 1_f32
      fy = bottom ? 0_f32 : 1_f32
      { {fx, fy}, {fx, 0.5_f32}, {0.5_f32, fy} }.each do |horizontal, vertical|
        canvas.fill(V::Path.rect(left + w * @scale * horizontal - 4, top + h * @scale * vertical - 4, 8, 8), ACCENT)
      end
    end
  end
end

require "./ui_snap"
