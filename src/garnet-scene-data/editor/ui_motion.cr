require "garnet-ui-timeline"

module Garnet::Editor
  class UICanvas
    # Edit mode shows entrances at rest. Scrubbing never writes the source
    # document or triggers gameplay, even when viewing live component instances.
    def motion_duration
      @frame.try(&.elements.max_of? { |entry| entry[0][U::Motion]?.try(&.player.clip.duration) || 0.0 }) || 0.0
    end

    def pose(id : String?, seconds : Float64, muted : Set(String)? = nil, *, together = false) : Nil
      return if testing?
      frame = @frame || return
      changed = false
      frame.elements.each do |entity, name, _, _|
        next unless player = entity[U::Motion]?.try(&.player)
        time = (name == id || together) ? seconds : (player.clip.trigger == "enter" ? player.clip.duration : 0.0)
        player.muted = name == id ? muted : nil
        player.seek(time)
        changed = true
      end
      layout if changed
    end
  end

  # Both timeline views edit the same curves. Only UIDocument owns undo.
  module WidgetTimeline
    extend self
    private alias T = UI::Timeline

    def project(clip : UI::MotionClip, settings = {} of String => T::Track, duration = clip.duration)
      tracks = [] of T::Track
      items = [] of T::Item
      clip.tracks.each do |name, curve|
        tracks << (settings[name]? || T::Track.new(name, name.tr("_", " ").capitalize, curve: true))
        curve.keys.each_with_index do |key, index|
          items << T::Item.new("#{name}:#{index}", :key, name, key.time,
            value: key.value, interpolation: key.interpolation, tangent_mode: key.tangent_mode,
            in_slope: key.in_slope, out_slope: key.out_slope, in_weight: key.in_weight, out_weight: key.out_weight)
        end
      end
      T::Document.new(T::Ruler.new(frame_rate: 60.0, duration: duration), tracks, items)
    end

    def change(doc : T::Document, ops : Array(T::Operation))
      draft = T::Document.new(doc.ruler, doc.tracks, doc.items)
      draft.apply(ops)
      tracks = {} of String => JSON::Any
      draft.tracks.each do |track|
        curve = draft.curve(track.id)
        tracks[track.id] = curve.to_json_any unless curve.empty?
      end
      JSON::Any.new(tracks)
    end
  end

  class UIBuilder
    private alias MT = U::Timeline
    @motion_panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(gap: 4, min_width: 0, shrink: 0, display: false), clip: true))
    @motion_open = false
    @motion_curves = false
    @motion_all = false
    @motion_reverse = false
    @motion_layout = false
    @clip_end = 0.0
    @motion_playing = false
    @motion_inspector : Entity?
    @motion_inspected : UInt64?
    @motion_clock = Time.instant
    @motion_owner : Tuple(String?, String?, String)?
    @motion_end = 0.0
    @motion_cursor = MT::Playhead.new
    @motion_selection = MT::Selection.new
    @motion_revision = 0_u64
    @motion_settings = {} of String => MT::Track
    @motion_muted = Set(String).new
    @motion_view : (MT::TimelineView | MT::CurveEditor)?

    private def toggle_motion
      @flow_open = false
      @motion_open = !@motion_open
      @seen = nil
    end

    private def advance_motion
      return if @canvas.testing?
      return unless @motion_open && @motion_end > 0
      now = Time.instant
      if @motion_cursor.scrubbing?
        @seen = nil if @motion_playing
        @motion_playing = false
      elsif @motion_playing
        delta = (now - @motion_clock).total_seconds
        @motion_cursor.time = (@motion_cursor.time + (@motion_reverse ? -delta : delta)).clamp(0.0, @motion_end)
        if @motion_cursor.time == (@motion_reverse ? 0.0 : @motion_end)
          @motion_playing = false
          @seen = nil
        end
      end
      @motion_clock = now
      inspect_motion_key
      return if @motion_cursor.revision == @motion_revision
      show_motion
    end

    private def show_motion
      @motion_revision = @motion_cursor.revision
      id = @motion_end > 0 ? @selected : nil
      preview_views.each { |_, canvas| canvas.pose(id, @motion_cursor.time, @motion_muted, together: @motion_all && !!id) }
    end

    private def motion_panel(screen)
      node = UIDocument.find(screen, @selected) if screen && @motion_open && !@canvas.testing? && @multi.size <= 1
      @motion_view = nil
      @motion_end = 0.0
      @motion_panel.children.to_a.each &.kill!
      @motion_panel << @motion_panel[U::Style].with_display(!!node)
      unless node
        @motion_playing = false
        show_motion if @motion_owner
        @motion_owner = nil
        return
      end
      owner = {@active_reference, @component, node["id"].as_s}
      changed = owner != @motion_owner
      if changed
        @motion_settings.clear
        @motion_muted.clear
        @motion_all = false unless @motion_owner
        @motion_layout = false
        @motion_owner = owner
        @motion_cursor.time = 0.0 unless @motion_all
        @motion_selection.clear
        @motion_playing = false
      end
      if data = node["motion"]?
        clip = U::MotionClip.new(data)
        motion_duration(clip, changed)
        @motion_settings.reject! { |key, _| !clip.tracks.has_key?(key) }
        motion_transport(node)
        motion_tracks(node, data)
        motion_graph(node, data, WidgetTimeline.project(clip, @motion_settings, @motion_end))
        inspect_motion_key
      else
        @motion_playing = false
        motion_presets(node)
      end
      show_motion
    end

    private def motion_duration(clip, changed)
      @clip_end = @motion_end = clip.duration
      if @motion_all
        preview_views.each { |_, view| @motion_end = {@motion_end, view.motion_duration}.max }
      elsif changed && clip.trigger == "enter"
        @motion_cursor.time = clip.duration
      end
      @motion_cursor.time = @motion_end if @motion_cursor.time > @motion_end
    end

    private def motion_settings(node)
      data = node["motion"]
      trigger = data["trigger"]?.try(&.as_s) || "enter"
      heading(@properties, "Motion trigger")
      actions = H.row(wrap: true)
      choices = %w[enter manual]
      choices += %w[hover press focus] if node["type"].as_s.in?("button", "switch", "checkbox", "slider", "text_field", "select", "instance")
      choices << "selected" if node["bind_selected"]? || node["type"].as_s.in?("checkbox", "switch", "instance")
      choices.each do |name|
        actions << button(name.capitalize, "motion-trigger:#{name}", trigger == name) do
          changed = data.clone
          changed.as_h["trigger"] = JSON::Any.new(name)
          save_motion(node, changed, nil)
        end
      end
      @properties << actions
      motion_fill(node, data) if data["tracks"]["fill"]?
      motion_flags(node, data)
      box = U::Widgets.panel(U::Style.new(layout: L::Style.new(min_width: 0, gap: 4, shrink: 0)))
      @properties << box
      @motion_inspector = box
    end

    # Update just this inspector during selection changes. Recreating the
    # timeline here would release pointer capture during a key drag.
    private def inspect_motion_key
      box = @motion_inspector || return
      graph = @motion_view || return
      return if @motion_inspected == @motion_selection.revision
      @motion_inspected = @motion_selection.revision
      box.children.to_a.each &.kill!
      return unless @motion_selection.size == 1
      key = graph.document.item?(@motion_selection.ids.first) || return
      return if graph.document.locked?(key.track)
      heading(box, "#{key.track}  ·  Selected key")
      @body = box
      begin
        field("Seconds", key.time, "key-time") { |text| change_key(graph, key, "time", text) }
        field("Value", key.value, "key-value") { |text| change_key(graph, key, "value", text) }
      ensure
        @body = nil
      end
    end

    private def change_key(graph, key, property, text)
      return unless @motion_view == graph
      value = text.empty? ? 0.0 : text.to_f
      raise ArgumentError.new("Enter a finite number") unless value.finite?
      op = MT::Operation::SetItem.new(key.id, {property => JSON::Any.new(value)})
      graph.on_edit.try(&.call([op] of MT::Operation))
      @motion_cursor.time = value if property == "time" && !@error
    end

    private def motion_fill(node, data)
      apply = ->(text : String) {
        changed = data.clone
        if color = text.strip.presence
          changed.as_h["fill_color"] = JSON::Any.new(color)
        else
          changed.as_h.delete("fill_color")
        end
        save_motion(node, changed)
        nil
      }
      field("Fill target", data["fill_color"]? || "accent", "fill_color", &apply)
      tokens("fill_color", apply) if @tokens == "fill_color"
    end

    private def motion_flags(node, data)
      preview = @canvas.preview_data || return
      flags = preview.kinds.merge(preview.item_fields[node["id"].as_s]? || {} of String => String)
      flags = flags.select { |_, type| type == "boolean" }
      return if flags.empty?
      section("Animate on flag") do
        line = H.row(wrap: true)
        flags.each_key do |name|
          line << button(name, "motion-flag:#{name}", node["bind_motion"]?.try(&.as_s) == name) do
            changed = data.clone
            changed.as_h["trigger"] = JSON::Any.new("flag")
            save_motion(node, changed, JSON::Any.new(name))
          end
        end
        panel << line
        if key = node["bind_motion"]?.try(&.as_s)
          sample_editor(key, "motion-flag") unless key.starts_with?("item.")
        end
      end
    end

    private def motion_presets(node)
      line = H.row(wrap: true)
      line << H.text_label(context.font, "Animate  ·  #{node["id"]}", muted: true)
      {"Fade" => {"opacity" => 0.0}, "Rise" => {"y" => 24.0, "opacity" => 0.0},
       "Slide" => {"x" => -48.0}, "Pop" => {"scale_x" => 0.87, "scale_y" => 0.87}}.each do |title, properties|
        line << button(title, "motion:#{title}") do
          tracks = properties.to_h { |key, from| {key, motion_keys(key, from, 0.25)} }
          update(node, "motion", {trigger: "enter", tracks: tracks})
          @motion_cursor.time = 0.25
        end
      end
      @motion_panel << line
    end

    private def motion_keys(name, from, duration)
      finish = name.in?("x", "y", "rotation") ? 0.0 : 1.0
      [Animation::CurveKey.new(0.0, from).to_json_any, Animation::CurveKey.new(duration, finish).to_json_any]
    end

    # Reserve both padding and a rounding margin for fractional glyph
    # advances. Otherwise two-word labels wrap inside the fixed-height bar.
    private def motion_button(text, key, marked = false, &action : ->)
      control = button(text, key, marked, &action)
      width = control[U::Caption].label.paragraph(1024_f32).width.ceil + 14
      style = control[U::Style]
      control << style.with_layout(style.layout.with_spacing(width: width))
      control << U::BoxStyle.new(fill: H::INPUT_BG, radius: 3_f32) if marked
      control
    end

    private def motion_transport(node)
      line = H.row(wrap: true)
      line << H.icon_button(Icons::JUMP_START, "Jump to start", test_id: "ui-motion-start") do
        @motion_playing = false
        @motion_cursor.time = 0.0
        @seen = nil
      end
      line << H.icon_button(@motion_playing ? Icons::PAUSE : Icons::PLAY, @motion_playing ? "Pause" : "Play",
        color: H::ACCENT, test_id: "ui-motion-play") do
        unless @motion_playing
          @motion_reverse = false
          @motion_cursor.time = 0.0 if @motion_cursor.time >= @motion_end
        end
        @motion_clock = Time.instant
        @motion_playing = !@motion_playing
        @seen = nil
      end
      line << H.icon_button(Icons::JUMP_END, "Jump to end", test_id: "ui-motion-end") do
        @motion_playing = false
        @motion_cursor.time = @motion_end
        @seen = nil
      end
      line << motion_button("Reverse", "motion-reverse", @motion_playing && @motion_reverse) do
        @motion_reverse = !(@motion_playing && @motion_reverse)
        @motion_cursor.time = @motion_end if @motion_reverse && @motion_cursor.time.zero?
        @motion_clock = Time.instant
        @motion_playing = true
        @seen = nil
      end
      line << motion_button("All widgets", "motion-all", @motion_all) do
        @motion_playing = false
        @motion_all = !@motion_all
        @seen = nil
      end
      label = H.text_label(context.font, "", muted: true)
      U.bind(label, U::Bind.text { "%.3f / %.3f s" % {@motion_cursor.time, @motion_end} })
      line << label
      line << H.spacer
      line << motion_button("Keys", "motion-keys", !@motion_curves) { @motion_curves = false; @seen = nil }
      line << motion_button("Curves", "motion-curves", @motion_curves) { @motion_curves = true; @seen = nil }
      line << motion_button("Fit", "motion-fit") { @motion_view.try(&.frame_all) }
      line << motion_button("Remove", "motion-remove") { save_motion(node, nil) }
      @motion_panel << line
    end

    private def motion_tracks(node, data)
      line = H.row(wrap: true)
      line << motion_button("Visual", "motion-transform", !@motion_layout) { @motion_layout = false; @seen = nil }
      line << motion_button("Layout", "motion-layout", @motion_layout) { @motion_layout = true; @seen = nil }
      line << H.text_label(context.font, "Add key", muted: true)
      U::MotionClip::CHANNELS.each do |name|
        next unless @motion_layout == U::MotionClip::LAYOUT.includes?(name)
        marked = !!data["tracks"][name]?
        line << motion_button(name.tr("_", " ").capitalize, "motion-key:#{name}", marked) do
          add_motion_key(node, data.clone, name)
        end
      end
      @motion_panel << line
    end

    # A new layout curve finishes at the current measured size. The group
    # ruler may be longer than this widget's own entrance.
    private def initial_motion_keys(node, name)
      unless U::MotionClip::LAYOUT.includes?(name)
        start = name.starts_with?("scale") ? 0.9 : (name.in?("opacity", "fill") ? 0.0 : 12.0)
        return motion_keys(name, start, @clip_end)
      end
      entry = @canvas.frame.try(&.elements.find { |item| item[1] == node["id"].as_s })
      raise ArgumentError.new("Select a visible widget") unless entry
      widget = entry[0]
      layout = widget[U::Style].layout
      size = case name
             when "width"  then widget[U::Box].rect.width
             when "height" then widget[U::Box].rect.height
             when "gap"    then layout.gap
             else               layout.padding
             end.to_f64
      [Animation::CurveKey.new(0.0, size * 0.75).to_json_any, Animation::CurveKey.new(@clip_end, size).to_json_any]
    end

    private def add_motion_key(node, data, name)
      return note("Unlock this track to edit it", true) if @motion_settings[name]?.try(&.locked)
      tracks = data["tracks"].as_h
      time = @motion_cursor.time
      if keys = tracks[name]?
        curve = Animation::Curve.from_json_any(keys)
        index = curve.keys.index { |key| (key.time - time).abs < 0.00001 }
        unless index
          keys.as_a << Animation::CurveKey.new(time, curve.sample(time)).to_json_any
          keys.as_a.sort_by! { |key| key["time"].raw.as(Int64 | Float64).to_f }
          index = keys.as_a.index! { |key| key["time"].raw.as(Int64 | Float64).to_f == time }
        end
      else
        tracks[name] = JSON::Any.new(initial_motion_keys(node, name))
        index = 0
      end
      @motion_selection.set(["#{name}:#{index}"])
      save_motion(node, data)
    end

    private def motion_graph(node, data, doc)
      @motion_selection.prune(doc)
      update_mutes(doc)
      graph = if @motion_curves
                MT::CurveEditor.new(doc, context.font, selection: @motion_selection, playhead: @motion_cursor, palette: H::TIMELINE_PALETTE)
              else
                MT::TimelineView.new(doc, context.font, selection: @motion_selection, playhead: @motion_cursor,
                  header_width: 156.0, show_toolbar: false, palette: H::TIMELINE_PALETTE)
              end
      @motion_view = graph
      graph.on_edit = ->(ops : Array(MT::Operation)) { motion_edit(node, data, doc, ops) }
      graph.on_undo = -> { history(true); nil }
      graph.on_redo = -> { history(false); nil }
      graph.frame_all
      host = U::Widgets.panel(U::Style.new(layout: L::Style.new(height: 162, min_width: 0), clip: true))
      host << graph.entity
      @motion_panel << host
    end

    private def update_mutes(doc)
      @motion_muted.clear
      doc.tracks.each { |track| @motion_muted << track.id unless doc.active?(track.id) }
    end

    private def motion_edit(node, source, doc, ops) : Nil
      if ops.all?(MT::Operation::SetTrack)
        @motion_inspected = nil
        doc.apply(ops)
        @motion_settings = doc.tracks.to_h { |track| {track.id, track} }
        update_mutes(doc)
        show_motion
        return
      end
      data = source.clone
      tracks = WidgetTimeline.change(doc, ops)
      data.as_h["tracks"] = tracks
      save_motion(node, tracks.as_h.empty? ? nil : data)
    rescue error
      problem(error)
    end

    private def save_motion(node, data, flag = node["bind_motion"]?)
      @motion_playing = false
      edit({op: "update_node", id: node["id"], values: {motion: data, bind_motion: data ? flag : nil}})
    end
  end
end
