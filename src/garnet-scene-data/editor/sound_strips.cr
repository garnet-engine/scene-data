require "./sound_racks"
require "./sound_dynamics"
require "./sound_equalizer"

module Garnet::Editor
  class SoundMode
    private INSERTS = Audio::EffectConfig::CONTROLS
    private OPTIONS = {
      "biquad"     => {"mode", %w[low_pass high_pass band_pass notch peaking low_shelf high_shelf]},
      "distortion" => {"kind", %w[soft_clip hard_clip foldback bit_crush]},
      "waveshaper" => {"oversample", %w[x2 x4 none]},
    }

    private def mixer_panel(gui, editable)
      unless editable
        section(gui, "Clip audition")
        gui.label("Choose a bus to hear the pinned clip. Open a mixer to edit its processing.", color: MUTED)
      end
      config = @monitor.config
      unless @monitor.solos.empty?
        gui.row(gap: 6, align: :center, wrap: true, shrink: 0) do
          selection = @monitor.solos.join(" + ")
          selection = "#{@monitor.solos.size} buses" if selection.size > 44
          gui.label("Solo  ·  #{selection}", color: SIGNAL, size: 12)
          gui.spacer
          button(gui, "Clear solos", "clear-solos") { clear_solos }
        end
      end
      if editable
        mix_navigation(gui)
        case @mix_page
        when :zones      then return zone_panel(gui, config)
        when :routing    then return routing_panel(gui, config)
        when :automation then return automation_panel(gui, config)
        end
      end
      trim_panel(gui, config) if editable && !@trim_buses.empty?
      strip(gui, "master", "Output", config.master_gain, config.master_effects, editable)
      config.buses.each do |bus|
        strip(gui, bus.name, "→ #{bus.parent}", bus.gain, bus.effects, editable)
      end
      return unless editable
      snapshot_panel(gui, config)
    end

    @trim_buses = [] of String
    @trim_snapshots = false

    private def clear_trim
      @trim_buses.clear
      @trim_snapshots = false
      @seen = nil
    end

    private def toggle_trim_bus(name)
      @trim_buses << name unless @trim_buses.delete(name)
      @trim_snapshots = false if @trim_buses.empty?
      mix_page(:channels) unless @mix_page == :channels
      @seen = nil
    end

    private def trim_snapshot
      return if @trim_buses.empty?
      trim = BusTrim.new(@monitor.config, @trim_buses, @trim_snapshots)
      {buses: @trim_buses, gains: trim.gains, max_db: trim.boost_limit,
       snapshots: @trim_snapshots, affected_snapshots: trim.snapshots.keys}
    end

    private def trim_panel(gui, config)
      trim = BusTrim.new(config, @trim_buses, @trim_snapshots)
      gui.column(shrink: 0, padding: 8, gap: 4, box: CARD) do
        gui.row(gap: 6, align: :center, wrap: true, shrink: 0) do
          names = @trim_buses.join(" + ")
          names = "#{@trim_buses.size} selected" if names.size > 36
          gui.label("Linked trim  ·  #{names}", color: SIGNAL, size: 12)
          gui.spacer
          unless config.snapshots.empty?
            label = @trim_snapshots ? "Including #{trim.snapshots.size} snapshots" : "Include snapshots"
            button(gui, label, "trim-snapshots", @trim_snapshots) do
              @trim_snapshots = !@trim_snapshots
              @seen = nil
            end
          end
          button(gui, "Clear", "clear-trim") { clear_trim }
        end
        upper = {12.0, (trim.max_db * 10).floor / 10}.min
        slider(gui, "Trim (dB)", "trim", 0.0, -12.0, upper, 0.1, control: trim) { |db| apply_trim(db.to_f64.round(1)) }
        gui.row(gap: 6, align: :center, wrap: true, shrink: 0) do
          gui.label("Max boost  #{trim.boost_limit} dB", size: 11, color: MUTED)
          field = input(gui, "Trim dB", "", caption: "Exact dB", min_width: 88) { |_| }
          button(gui, "Apply", "apply-trim") do
            db = field.buffer.text.strip.to_f64?
            raise ArgumentError.new("Enter a finite dB change") unless db && db.finite?
            apply_trim(db)
          end
        end
      end
    end

    private def apply_trim(db)
      edit({op: "trim_buses", buses: @trim_buses, db: db, snapshots: @trim_snapshots})
    end

    private def snapshot_panel(gui, config)
      section(gui, "Mix snapshots")
      config.snapshots.each do |name, snapshot|
        gui.row(wrap: true, gap: 5, align: :center, shrink: 0) do
          gui.label(name)
          scope = snapshot.bus_gains.size == 1 ? snapshot.bus_gains.keys.first : "#{snapshot.bus_gains.size} gains"
          gui.label("#{scope} · #{snapshot.sends.size} sends · #{snapshot.inserts.size} controls", size: 11, color: MUTED)
          gui.spacer
          button(gui, "Edit & curves (#{snapshot.curves.size})", "curves:#{name}", @curve_snapshot == name) do
            open_snapshot(@curve_snapshot == name ? nil : name)
          end
          button(gui, "Preview", "listen:#{name}") { @monitor.preview_mix(snapshot) }
          button(gui, "Recall", "recall:#{name}") { edit({op: "recall_snapshot", name: name}) }
          button(gui, "Update", "update:#{name}") { edit({op: "capture_snapshot", name: name}) }
          if links = @snapshot_links[name]?
            button(gui, "Uses (#{links.size})", "uses:#{name}") { open_snapshot(name) }
          else
            button(gui, "Remove", "delete-snapshot:#{name}") { edit({op: "remove_snapshot", name: name}) }
          end
        end
        snapshot_curves(gui, name, snapshot) if @curve_snapshot == name
      end
      field = input(gui, "Bus or snapshot name", "") { |_| }
      gui.row(wrap: true, gap: 6, shrink: 0) do
        button(gui, "+ Bus", "add-bus") { edit({op: "add_bus", name: field.buffer.text}) }
        button(gui, "Capture mix", "capture") do
          name = field.buffer.text.strip
          raise ArgumentError.new("Use Update to overwrite this snapshot") if config.snapshots.has_key?(name)
          edit({op: "capture_snapshot", name: name})
        end
        button(gui, "Capture #{@route}", "capture-strip") do
          name = field.buffer.text.strip
          raise ArgumentError.new("Use Update to overwrite this snapshot") if config.snapshots.has_key?(name)
          edit({op: "capture_snapshot", name: name, scope: @route})
        end
      end
    end

    private def strip(gui, name, destination, level, effects, editable)
      selected = @route == name
      gui.column(shrink: 0, padding: 8, gap: 4, box: CARD) do
        gui.row(gap: 6, align: :center, shrink: 0, wrap: true) do
          button(gui, name, "bus:#{name}", selected) { editable ? choose_item(name) : (@route = name) }
          gui.label(strip_destination(name, destination), color: MUTED, size: 11)
          gui.spacer
          arm_controls(gui, name) if editable && take_available?
          if editable
            button(gui, "Trim", "trim:#{name}", @trim_buses.includes?(name)) { toggle_trim_bus(name) }
          end
          button(gui, "Mute", "mute:#{name}", @monitor.muted.includes?(name)) { mute(name) }
          solo_buttons(gui, name)
          gui.label(size: 11, width: 66, revision: -> { @monitor.revision }) { db_label(name) }
        end
        meter(gui, name)
        if editable
          slider(gui, "Gain", "gain:#{name}", level, control: name) { |value| edit({op: "set_gain", bus: name, gain: value}) }
        end
        unless effects.empty?
          gui.label(effects.join("  →  ") { |effect| effect.bypassed ? "(#{effect.type})" : effect.type }, color: MUTED, size: 11)
        end
      end
    end

    private def strip_destination(name, destination)
      path = case @monitor.mixer.solo_path(@monitor.buses[name])
             when :source   then "Feeds solo"
             when :return   then "Return"
             when :through  then "Through"
             when :excluded then "Excluded"
             end
      path ? "#{destination}  ·  #{path}" : destination
    end

    private def solo_buttons(gui, name)
      included = @monitor.solos.includes?(name)
      button(gui, included || @monitor.solos.empty? ? "Solo" : "+ Solo", "solo:#{name}", included) { toggle_solo(name) }
      if !@monitor.solos.empty? && (!included || @monitor.solos.size > 1)
        button(gui, "Only", "solo-only:#{name}") { solo(name) }
      end
    end

    @group_members = [] of String
    @group_name = ""

    # Signal and sidechain edges both constrain the runtime processing order.
    # A new output cannot feed back into this strip, even through a detector.
    private def routing_options(strip)
      buses = @monitor.config.buses
      inputs = Hash(String, Array(String)).new { |map, key| map[key] = [] of String }
      buses.each do |bus|
        inputs[bus.parent] << bus.name
        bus.sends.each { |send| inputs[send.target] << bus.name }
        bus.duck.try { |duck| inputs[bus.name] << duck.source }
      end
      blocked = Set(String).new
      pending = [strip.name]
      while key = pending.pop?
        pending.concat(inputs[key]) if blocked.add?(key)
      end
      outputs = ["master"]
      siblings = [] of String
      buses.each do |bus|
        outputs << bus.name unless blocked.includes?(bus.name)
        siblings << bus.name if bus.parent == strip.parent && bus.name != strip.name
      end
      {bus: strip.name, parent: strip.parent, outputs: outputs, siblings: siblings}
    end

    private def start_bus_group
      @group_members = [@route]
      @group_name = ""
      @seen = nil
    end

    private def bus_group_controls(gui, options)
      section(gui, "Group with #{options[:bus]}  →  #{options[:parent]}")
      field = input(gui, "Group name", @group_name) { |text| @group_name = text }
      gui.row(wrap: true, gap: 4, shrink: 0) do
        options[:siblings].each do |name|
          button(gui, name, "group-member:#{name}", @group_members.includes?(name)) do
            @group_name = field.buffer.text
            @group_members << name unless @group_members.delete(name)
            @seen = nil
          end
        end
      end
      gui.row(wrap: true, gap: 4, shrink: 0) do
        button(gui, "Create group", "create-group") do
          @group_name = field.buffer.text.strip
          edit({op: "group_buses", name: @group_name, buses: @group_members})
          choose_item(@group_name) if @notice.empty?
        end
        button(gui, "Cancel", "cancel-group") do
          @group_members.clear
          @seen = nil
        end
      end
    end

    private def strip_controls(gui)
      key = @route
      config = @monitor.config
      strip = config.buses.find { |bus| bus.name == key }
      gui.label(key, size: 15, color: PRIMARY)
      if strip && take_available?
        gui.row(wrap: true, gap: 4, shrink: 0) do
          button(gui, "Record post-fader", "record-bus") { start_take(key) }
          button(gui, "Record pre-fader", "record-bus-pre") { start_take(key, pre_fader: true) }
        end
      end
      clip_controls(gui, config.max_real_clips, strip)
      if strip
        section(gui, "Output")
        options = routing_options(strip)
        gui.row(wrap: true, gap: 4, shrink: 0) do
          options[:outputs].each do |parent|
            button(gui, parent, "parent:#{parent}", strip.parent == parent) { edit({op: "set_parent", bus: key, parent: parent}) }
          end
        end
        if @group_members.empty?
          button(gui, "Group buses…", "group-buses") { start_bus_group }
        else
          bus_group_controls(gui, options)
        end
        send_panel(gui, strip, options[:outputs])
        duck_controls(gui, strip)
      end
      rack = strip ? strip.effects : config.master_effects
      rack_toolbar(gui, key, rack)
      rack.each_with_index do |effect, index|
        effect_controls(gui, key, effect, index)
      end
      gui.row(wrap: true, gap: 4, shrink: 0) do
        INSERTS.each_key do |type|
          button(gui, "+ #{type.tr("_", " ")}", "insert:#{type}") { edit({op: "add_effect", bus: key, effect: {type: type}}) }
        end
      end
      button(gui, "Remove bus", "remove-bus") { edit({op: "remove_bus", bus: key}) } if strip
    end

    private def clip_integer(raw, previous, &)
      if value = raw.strip.to_i?
        yield value unless value == previous
      else
        @notice = "Enter a whole number"
        @seen = nil
      end
    end

    private def clip_controls(gui, limit, strip)
      if strip
        input(gui, "Clip priority · higher plays first", strip.clip_priority.to_s) do |raw|
          clip_integer(raw, strip.clip_priority) { |priority| edit({op: "set_clip_priority", bus: strip.name, value: priority}) }
        end
        gui.label("Set a clip limit on master to use priorities.", size: 11, color: MUTED) unless limit
        return
      end
      section(gui, "Audible clips")
      gui.row(wrap: true, gap: 4, shrink: 0) do
        button(gui, "Off", "budget-off", limit.nil?) { edit({op: "remove_clip_budget"}) if limit }
        [8, 16, 32, 64].each do |count|
          button(gui, count.to_s, "budget-#{count}", limit == count) { edit({op: "set_clip_budget", value: count}) unless limit == count }
        end
      end
      if limit
        input(gui, "Custom limit", limit.to_s) do |raw|
          clip_integer(raw, limit) { |count| edit({op: "set_clip_budget", value: count}) }
        end
        gui.label(size: 11, color: MUTED, revision: -> { @monitor.revision }) { "#{@monitor.mixer.virtual_voice_count} virtual · still advancing" }
      end
      gui.label("Streams and patches play separately.", size: 11, color: MUTED)
    end

    private def send_panel(gui, strip, outputs)
      section(gui, "Aux sends")
      strip.sends.each do |route|
        target = route.target
        gui.row(gap: 5, align: :center, wrap: true, shrink: 0) do
          gui.label(target)
          button(gui, route.pre_fader ? "Pre" : "Post", "tap:#{target}") do
            edit({op: "set_send", bus: strip.name, target: target, gain: route.gain, pre_fader: !route.pre_fader})
          end
          button(gui, "Remove", "remove-send:#{target}") { edit({op: "remove_send", bus: strip.name, target: target}) }
        end
        slider(gui, "Level", "send:#{target}", route.gain, control: Audio::SendTarget.new(strip.name, target)) do |v|
          edit({op: "set_send", bus: strip.name, target: target, gain: v, pre_fader: route.pre_fader})
        end
      end
      gui.row(wrap: true, gap: 4, shrink: 0) do
        outputs.each do |name|
          next if name.in?(strip.parent, "master") || strip.sends.any?(&.target.==(name))
          button(gui, "+ #{name}", "send:#{name}") { edit({op: "set_send", bus: strip.name, target: name, gain: 0.25}) }
        end
      end
    end

    private def effect_controls(gui, key, effect, index)
      gui.column(shrink: 0, gap: 4, padding: 6, box: CARD) do
        gui.label("#{index + 1}  ·  #{effect.type.tr("_", " ").capitalize}")
        gui.row(wrap: true, gap: 4, shrink: 0) do
          button(gui, effect.bypassed ? "Enable" : "Bypass", "bypass:#{index}", effect.bypassed) do
            edit({op: "set_effect", bus: key, index: index, effect: effect.copy_with(bypassed: !effect.bypassed).to_json_any})
          end
          if index > 0
            button(gui, "Up", "up:#{index}") { edit({op: "move_effect", bus: key, index: index, to: index - 1}) }
          end
          button(gui, "Copy", "copy-effect:#{index}") { copy_chain(index) }
          button(gui, "Remove", "remove-effect:#{index}") { edit({op: "remove_effect", bus: key, index: index}) }
        end
        effect_options(gui, key, effect, index)
        filter_plot(gui, key, effect, index) if effect.type.in?("eq", "biquad")
        if processor = @monitor.mixer.effects(@monitor.buses[key])[index].as?(Audio::DynamicsEffect)
          dynamics_panel(gui, key, effect, index, processor)
        end
        INSERTS[effect.type]?.try &.each do |name, default, low, high|
          raw = effect.params[name]?
          value = raw.try(&.as_f?) || raw.try(&.as_i64?.try(&.to_f64)) || default
          step = name == "bit_depth" || name.ends_with?("_hz") ? 1.0 : 0.01
          live = Audio::EffectConfig.live_control?(effect.type, name)
          target = live ? Audio::InsertTarget.new(key, index, effect.type, name) : nil
          slider(gui, name.tr("_", " ").capitalize, "effect:#{index}:#{name}", value, low, high, step, control: target) do |v|
            set_param(key, effect, index, name, JSON::Any.new(v.to_f64))
          end
        end
      end
    end

    private def effect_options(gui, key, effect, index)
      name, choices = OPTIONS[effect.type]? || return
      current = effect.params[name]?.try(&.as_s?) || choices.first
      gui.row(wrap: true, gap: 4, shrink: 0) do
        choices.each do |option|
          button(gui, option.tr("_", " "), "option:#{index}:#{option}", option == current) do
            set_param(key, effect, index, name, JSON::Any.new(option))
          end
        end
      end
    end

    private def limit_insert_control(type, name, value)
      _, _, low, high = INSERTS[type].find! { |row| row[0] == name }
      value.clamp(low, high)
    end

    private def set_param(key, effect, index, name, value)
      item = effect.to_json_any.clone
      item["params"].as_h[name] = value
      edit({op: "set_effect", bus: key, index: index, effect: item})
    end
  end
end
