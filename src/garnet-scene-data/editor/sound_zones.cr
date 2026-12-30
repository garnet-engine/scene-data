module Garnet::Editor
  class SoundMode
    @zone_name : String?
    @prior_source : Tuple(Float32, Float32, Float32)?
    @zone_player : Audio::ZonePlayback?
    @zone_point = Audio::Position.new(0, 0, 0)
    @zone_xz = false
    @zone_draft = ""

    private def mix_page(page)
      close_scene_audition
      reset_mix if page != @mix_page && (page == :zones || @mix_page == :zones)
      @zone_stage = nil if page != :zones
      restore_source if page != :zones
      @mix_page = page
      @seen = nil
    end

    private def selected_sound_ids
      if scene = @scene_audition
        return [scene.selected].compact
      end
      return [@zone_name].compact if @mix_page == :zones
      [@music_page == :playlist ? playlist_section.try(&.["name"].as_s) : @selected].compact
    end

    private def reveal_zone(session, entry, parts)
      return false unless entry.kind == "mixer"
      map = session.document(entry.reference).document.tree["acoustics"]? || return false
      return false unless map["zones"].as_h.has_key?(parts[2])
      return false unless open_asset(entry.reference)
      @zone_name = parts[2]
      mix_page(:zones)
      true
    end

    private def next_zone
      names = @monitor.config.acoustics.try(&.zones.keys) || return
      return if names.empty?
      @zone_name = names[((names.index(@zone_name) || -1) + 1) % names.size]
      @seen = nil
    end

    private def restore_source
      if source = @prior_source
        @monitor.place(source[0], source[1], obstruction: source[2])
        @prior_source = nil
      end
    end

    private def sync_zones
      unless @prior_source
        @prior_source = {@monitor.x, @monitor.y, @monitor.obstruction}
        @monitor.place(0_f32, 0_f32, obstruction: 0_f32)
      end
      return if @zone_player
      config = @monitor.config
      unless map = config.acoustics
        @zone_name = nil
        @zone_stage = nil
        return
      end
      zones = map.zones
      @zone_name = zones.keys.first? unless zones.has_key?(@zone_name)
      @zone_stage = nil if zones.empty?
      @zone_player = Audio::ZonePlayback.new(config)
      hear_position(@zone_point)
    end

    private def zone_listener
      Audio::Listener.new(@zone_point, Audio::Position.new(1, 0, 0))
    end

    private def hear_position(@zone_point : Audio::Position)
      @zone_player.try &.update({zone_listener}) { |state, tween| @monitor.preview_mix(state, tween) }
    end

    private def hear_zone_center
      return unless @mix_page == :zones
      if zone = @monitor.config.acoustics.try(&.zones[@zone_name]?)
        hear_position(zone.center)
      end
    end

    private def zone_snapshot
      return unless @mix_page == :zones
      point = @zone_point
      {selected: @zone_name, editing_3d: !!@zone_stage, listener: [point.x, point.y, point.z], weights: @monitor.config.acoustics.try(&.weights({zone_listener}))}
    end

    private def change_map(&)
      data = current.try(&.document.tree["acoustics"]?) || return
      yield data
      edit({op: "set_acoustics", value: data})
    end

    private def change_zone(name, &)
      change_map do |data|
        zone = data["zones"][name].as_h
        yield zone
      end
    end

    private def zone_panel(gui, config)
      section(gui, "Acoustic zones")
      unless map = config.acoustics
        gui.label("Choose the snapshot to hear outside every zone.", color: MUTED)
        if config.snapshots.size < 2
          gui.label("Capture two mixes in Channels to begin.", size: 12)
          button(gui, "Channels", "zone-channels") { mix_page(:channels) }
        else
          gui.row(wrap: true, gap: 5, shrink: 0) do
            config.snapshots.each_key do |name|
              button(gui, name, "zone-start:#{name}") { edit({op: "set_acoustics", value: {outside: name, zones: {} of String => JSON::Any}}) }
            end
          end
        end
        return
      end
      gui.row(wrap: true, gap: 5, align: :center, shrink: 0) do
        gui.label("Outside", size: 11, color: MUTED)
        config.snapshots.each_key do |key|
          button(gui, key, "outside:#{key}", key == map.outside) { change_map { |data| data.as_h["outside"] = JSON::Any.new(key) } }
        end
      end
      slider(gui, "Transition (ms)", "zone-time", map.transition_ms, 0, 5000, 10) do |value|
        change_map { |data| data.as_h["transition_ms"] = JSON::Any.new(value.to_f64) }
      end
      zone_view(gui, map)
      gui.row(gap: 4, wrap: true, align: :center, shrink: 0) do
        gui.label("Play through", size: 11, color: MUTED)
        @monitor.buses.each_key { |key| button(gui, key, "zone-route:#{key}", key == @route) { choose_item(key) } }
      end
      gui.row(wrap: true, gap: 5, shrink: 0) do
        map.zones.each do |name, zone|
          button(gui, "#{name}  ·  #{zone.snapshot}", "zone:#{name}", name == @zone_name) { @zone_name = name; @seen = nil }
        end
      end
      unless map.zones.empty?
        gui.row(wrap: true, gap: 4, shrink: 0) do
          button(gui, "Edit in 3D", "zone-3d") { open_zone_stage }
          button(gui, "View in Scenes", "view-zones") { view_scene_zones }
          button(gui, "Hide overlay", "hide-zones") { toggle_scene_zones } if @scene_zones
        end
      end
      field = input(gui, "New zone name", @zone_draft) { |text| @zone_draft = text }
      gui.row(wrap: true, gap: 5, shrink: 0) do
        {"Sphere" => true, "Box" => false}.each do |label, sphere|
          button(gui, "+ #{label} at listener", "add-zone:#{label}") { add_zone(field.buffer.text.strip, map, sphere) }
        end
        button(gui, "Disable zones", "disable-zones") { edit({op: "remove_acoustics"}) } if map.zones.empty?
      end
    end

    private def add_zone(name, map, sphere)
      zones = map.zones
      if name.empty?
        index = zones.size + 1
        while zones.has_key?("Zone #{index}")
          index += 1
        end
        name = "Zone #{index}"
      end
      raise ArgumentError.new("Choose a unique zone name") if zones.has_key?(name)
      snapshot = @monitor.config.snapshots.keys.find(&.!=(map.outside)) || map.outside
      size = Audio::Position.new(6, 4, 6) unless sphere
      zone = Audio::AcousticZone.new(snapshot, @zone_point, radius: sphere ? 6.0 : nil, half_size: size, fade: 1.0)
      change_map { |data| data["zones"].as_h[name] = zone.to_json_any }
      @zone_name = name
      @zone_draft = ""
    end

    private def zone_controls(gui, config)
      map = config.acoustics || return
      name = @zone_name || return
      zone = map.zones[name]? || return
      gui.label(name, size: 15, color: PRIMARY)
      section(gui, "Inside snapshot")
      gui.row(wrap: true, gap: 4, shrink: 0) do
        config.snapshots.each_key do |key|
          button(gui, key, "zone-mix:#{key}", key == zone.snapshot) { change_zone(name) { |data| data["snapshot"] = JSON::Any.new(key) } }
        end
      end
      button(gui, "Listen at center", "zone-center") { hear_zone_center }
      button(gui, "Move center to listener", "move-zone") do
        change_zone(name) { |data| data["center"] = JSON.parse([@zone_point.x, @zone_point.y, @zone_point.z].to_json) }
      end
      zone_vector(gui, name, "center", zone.center)
      if size = zone.half_size
        zone_vector(gui, name, "half_size", size)
      else
        zone_number(gui, name, "radius", zone.radius.to_s)
      end
      zone_number(gui, name, "fade", zone.fade.to_s)
      zone_number(gui, name, "priority", zone.priority.to_s)
      button(gui, "Remove zone", "remove-zone") { change_map(&.["zones"].as_h.delete(name)) }
    end

    private def zone_number(gui, name, key, original)
      input(gui, key.capitalize, original) do |text|
        next if text == original
        value = key == "priority" ? text.to_i?.try(&.to_i64) : text.to_f64?.try { |number| number if number.finite? }
        if value
          change_zone(name) { |data| data[key] = JSON::Any.new(value) }
        else
          @notice = "Invalid #{key}"
        end
      end
    end

    private def zone_vector(gui, name, key, point)
      original = [point.x, point.y, point.z].join(", ")
      input(gui, "#{key.tr("_", " ").capitalize}  ·  X, Y, Z", original) do |text|
        next if text == original
        values = text.split(',').map(&.strip.to_f64?)
        if values.size == 3 && values.all? { |v| v && v.finite? }
          change_zone(name) { |data| data[key] = JSON.parse(values.to_json) }
        else
          @notice = "Enter three finite coordinates"
        end
      end
    end
  end
end

module Garnet::Editor
  class SoundMode
    private alias ZonePath = Garnet::Vector::Path
    private ZONE_HEIGHT = 258_f32

    private def vertical(point)
      @zone_xz ? point.z : point.y
    end

    private def zone_view(gui, map)
      gui.row(align: :center, gap: 5, wrap: true, shrink: 0) do
        gui.label("Drag the listener", color: MUTED, size: 12)
        gui.spacer
        button(gui, "XY", "zone-xy", !@zone_xz) { @zone_xz = false; @seen = nil }
        button(gui, "XZ", "zone-xz", @zone_xz) { @zone_xz = true; @seen = nil }
        button(gui, "Origin", "zone-origin") { hear_position(Audio::Position.new(0, 0, 0)) }
      end
      zones = map.zones
      span = 10.0
      zones.each_value do |zone|
        size = zone.half_size
        dx = size ? size.x : zone.radius.as(Float64)
        dy = size ? vertical(size) : zone.radius.as(Float64)
        span = {span, zone.center.x.abs + dx, vertical(zone.center).abs + dy}.max
      end
      pad = gui.panel(height: ZONE_HEIGHT, shrink: 0, box: CARD)
      pad << U::Interactive.new
      pad << U::Semantics.new(:slider, "Move acoustic listener", test_id: "sound-zone-map")
      pad << U::ContentPaint.new do |canvas, width, height|
        draw_zones(canvas, width, height, span, zones)
      end
      zone_input(pad, span)
      gui.label(color: SIGNAL, size: 12) do
        p = @zone_point
        "Listener   #{p.x.round(2)},  #{p.y.round(2)},  #{p.z.round(2)}"
      end
      gui.label(size: 12) do
        map.weights({zone_listener}).select { |_, amount| amount > 0 }.join("   ·   ") { |key, value| "#{key} #{(100 * value).round(1)}%" }
      end
    end

    private def zone_input(pad, span)
      state = pad[U::Interactive].state
      {U::EventKind::PointerDown, U::EventKind::PointerMove}.each do |kind|
        state.on(kind) do |event|
          next unless kind.pointer_down? || state.pressed?
          point = event.local_position || next
          width = event.target_width
          next unless width > 0
          scale = {width, ZONE_HEIGHT}.min * 0.44 / span
          x = (point[0].clamp(0_f32, width) - width / 2) / scale
          y = (point[1].clamp(0_f32, ZONE_HEIGHT) - ZONE_HEIGHT / 2) / scale
          pos = @zone_xz ? Audio::Position.new(x, @zone_point.y, y) : Audio::Position.new(x, y, @zone_point.z)
          event.defer { hear_position(pos); nil }
        end
      end
    end

    private def draw_zones(canvas, width, height, span, zones)
      scale = {width, height}.min * 0.44 / span
      return unless scale > 0
      quad(canvas, width / 2, 0, 1, height, TRACK)
      quad(canvas, 0, height / 2, width, 1, TRACK)
      zones.each do |name, zone|
        x = width / 2 + zone.center.x * scale
        y = height / 2 + vertical(zone.center) * scale
        selected = name == @zone_name
        zone_outline(canvas, zone, x, y, scale, 0.0, selected ? PRIMARY : MUTED)
        zone_outline(canvas, zone, x, y, scale, zone.fade, MUTED) if selected && zone.fade > 0
      end
      x = (width / 2 + @zone_point.x * scale).clamp(0.0, width.to_f64)
      y = (height / 2 + vertical(@zone_point) * scale).clamp(0.0, height.to_f64)
      canvas.fill(ZonePath.circle(x, y, 5), SIGNAL)
    end

    private def zone_outline(canvas, zone, x, y, scale, inset, color)
      if size = zone.half_size
        dx, dy = (size.x - inset) * scale, (vertical(size) - inset) * scale
        return unless dx > 0 && dy > 0
        path = ZonePath.rect(x - dx, y - dy, dx * 2, dy * 2)
      else
        radius = (zone.radius.as(Float64) - inset) * scale
        return unless radius > 0
        path = ZonePath.circle(x, y, radius)
      end
      canvas.stroke(path, color, Garnet::Vector::Stroke.new(width: 1.5))
    end
  end
end
