require "garnet-ui-timeline"

module Garnet::Editor
  class UICanvas
    # Edit mode shows entrances at rest. Scrubbing never writes the source
    # document or triggers gameplay, even when viewing live component instances.
    def pose(id : String?, seconds : Float64, muted : Set(String)? = nil) : Nil
      return if testing?
      frame = @frame || return
      changed = false
      frame.elements.each do |entity, name, _, _|
        next unless player = entity[U::Motion]?.try(&.player)
        time = name == id ? seconds : (player.clip.trigger == "enter" ? player.clip.duration : 0.0)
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

    def project(clip : UI::MotionClip, settings = {} of String => T::Track)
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
      T::Document.new(T::Ruler.new(frame_rate: 60.0, duration: clip.duration), tracks, items)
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
        @motion_cursor.time = {@motion_cursor.time + (now - @motion_clock).total_seconds, @motion_end}.min
        if @motion_cursor.time >= @motion_end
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
      @canvas.pose(id, @motion_cursor.time, @motion_muted)
      @comparison.pose(id, @motion_cursor.time, @motion_muted) if @compare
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
        @motion_owner = owner
        @motion_cursor.time = 0.0
        @motion_selection.clear
        @motion_playing = false
      end
      if data = node["motion"]?
        clip = U::MotionClip.new(data)
        @motion_end = clip.duration
        @motion_cursor.time = clip.duration if changed && clip.trigger == "enter"
        @motion_settings.reject! { |key, _| !clip.tracks.has_key?(key) }
        motion_transport(node)
        motion_tracks(node, data)
        motion_graph(node, data, WidgetTimeline.project(clip, @motion_settings))
        inspect_motion_key
      else
        @motion_playing = false
        motion_presets(node)
      end
      show_motion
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

    private def motion_transport(node)
      line = H.row(wrap: true)
      line << button(@motion_playing ? "Pause" : "Play", "motion-play", @motion_playing, :primary) do
        @motion_cursor.time = 0.0 if @motion_cursor.time >= @motion_end
        @motion_clock = Time.instant
        @motion_playing = !@motion_playing
        @seen = nil
      end
      line << button("Start", "motion-start") { @motion_playing = false; @motion_cursor.time = 0.0; @seen = nil }
      label = H.text_label(context.font, "", muted: true)
      U.bind(label, U::Bind.text { "%.3f / %.3f s" % {@motion_cursor.time, @motion_end} })
      line << label
      line << H.spacer
      line << button("Keys", "motion-keys", !@motion_curves) { @motion_curves = false; @seen = nil }
      line << button("Curves", "motion-curves", @motion_curves) { @motion_curves = true; @seen = nil }
      line << button("Fit", "motion-fit") { @motion_view.try(&.frame_all) }
      line << button("Remove", "motion-remove") { save_motion(node, nil) }
      @motion_panel << line
    end

    private def motion_tracks(node, data)
      line = H.row(wrap: true)
      line << H.text_label(context.font, "Add key", muted: true)
      U::MotionClip::CHANNELS.each do |name|
        marked = !!data["tracks"][name]?
        line << button(name.tr("_", " ").capitalize, "motion-key:#{name}", marked) do
          add_motion_key(node, data.clone, name)
        end
      end
      @motion_panel << line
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
        start = name.starts_with?("scale") ? 0.9 : (name == "opacity" ? 0.0 : 12.0)
        tracks[name] = JSON::Any.new(motion_keys(name, start, @motion_end))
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
