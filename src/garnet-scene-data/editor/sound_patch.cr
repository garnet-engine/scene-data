require "./sound_adsr"
require "./sound_patch_regions"
require "./sound_patch_drafts"
require "./sound_patch_scope"
require "./sound_patch_mapping"
require "./sound_patch_routing"

module Garnet::Editor
  class SoundMode
    private alias PG = Garnet::UIGraph
    getter patch_editor : PG::GraphEditor?
    @footprint : PatchFootprint?
    @show_patch_profile = false
    @patch_selection = 0_u64
    @patch_revision = 0_u64
    @patch_document : UInt64?
    @patch_tools : Entity?
    @fit_patch = false
    @signal_stamp : UInt64?
    @patch_values = {} of String => Float64
    @exposing_node : String?
    @control_input : String?
    @control_key : String?
    @mapping_input = false
    @mapping_source : String?
    @mapping_start : String?
    @mapping_end : String?
    @mapping_curve = "1"

    # Node positions, labels, comments and disconnected branches don't
    # change the signal, so organizing the canvas can leave a voice running.
    private def reset_audition(file)
      @footprint = nil
      @patch_clips.clear
      stamp = if file && file.kind == "soundpatch"
                patch = Audio::SoundPatch.from_json(file.document.tree)
                @footprint = PatchFootprint.new(patch)
                patch.nodes.each { |node| @patch_clips[node.id] = node if node.op.clip? }
                {file.document.object_id, context.assets.try(&.revision), patch.duration, patch.bus, patch.seed,
                 patch.program}.hash
              end
      return if stamp && stamp == @signal_stamp
      @signal_stamp = stamp
      @wire_from = nil
      @exposing_node = nil
      @routing_node = nil
      @patch_scope.try do |scope|
        scope.clear_trace
        @footprint.try { |graph| scope.sync(@selected, graph.scope_ports) }
      end
      @last_play = nil
      reset_patch_drafts
      resume_patch_drafts(file, stamp, patch) if file && stamp && patch
      return if file.try(&.kind.in?("mixer", "falloff"))
      cancel_stream_scan
      @monitor.stop
      @monitor.clear_history
      clear_clips
    end

    private def patch_style
      style = PG::EditorStyle.new
      style.background = TRACK
      style.grid = Color.hex(0x252a31)
      style.grid_major = Color.hex(0x313842)
      style.node_fill = Color.hex(0x282f38)
      style.node_border = Color.hex(0x505b68)
      style.category_colors = {"Control" => Color.hex(0x51416b), "Source" => Color.hex(0x345d56),
                               "Math" => Color.hex(0x414955), "Process" => Color.hex(0x3a5067), "Output" => Color.hex(0x794933)}
      style.category_colors["Subpatch"] = Color.hex(0x265972)
      style.category_colors["Trigger"] = Color.hex(0x704932)
      style.category_colors["Convert"] = Color.hex(0x355e6b)
      style.type_colors["trigger"] = PRIMARY
      style.type_colors["signal"] = SIGNAL
      style.selection = PRIMARY
      style.font_size = 13_f32
      style
    end

    private def mount_patch(file)
      document = file.document
      editor = @patch_editor
      if !editor || @patch_document != document.object_id
        @studio.children.to_a.each(&.kill!)
        @studio_scroll = nil
        tools = @patch_tools = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 8_f32, shrink: 0_f32)))
        editor = @patch_editor = PG::GraphEditor.new(PatchGraph.graph(document.tree), context.font, patch_style)
        editor.on_edit = ->(ops : Array(PG::Operation)) { edit_patch(ops) }
        editor.on_undo = -> { history(true); nil }
        editor.on_redo = -> { history(false); nil }
        @studio << tools
        @studio << editor.entity
        @fit_patch = true
        @patch_document = document.object_id
      elsif @patch_revision != document.revision
        editor.graph = PatchGraph.graph(document.tree)
      end
      @patch_revision = document.revision
      if (id = @selected) && !editor.selection.nodes.includes?(id)
        editor.select_items([id])
      end
      @patch_selection = editor.selection.revision
      toolbar = @patch_tools || return
      toolbar.children.to_a.each(&.kill!)
      build(toolbar) do |gui|
        gui.row(wrap: true, align: :center, gap: 6, grow: 1) do
          gui.label(File.basename(file.path), size: 14)
          gui.label("Unsaved", color: PRIMARY) if file.dirty?
          gui.spacer
          button(gui, "Scope", "patch-scope", !!@patch_scope) { toggle_patch_scope }
          button(gui, "Profile", "patch-profile", @show_patch_profile) { toggle_patch_profile }
          button(gui, "+ Node", "patch-add", true) { editor.open_search }
          button(gui, "Fit", "patch-fit") { editor.frame_all }
          button(gui, "Save", "save") { save }
        end
      end
    end

    private def sync_patch_selection
      editor = @patch_editor || return
      return unless @patch_document == current.try(&.document.object_id)
      if @fit_patch && (box = editor.entity[U::Box]?) && box.rect.width > 0
        editor.sync
        editor.frame_all
        @fit_patch = false
      end
      selection = editor.selection
      return if @patch_selection == selection.revision
      @patch_selection = selection.revision
      id = selection.nodes.first? || selection.edges.first?.try(&.to.node)
      @selected = id if id && editor.graph.node?(id)
    end

    private def edit_patch(ops) : Nil
      file = current || return
      editor = @patch_editor || return
      return unless @patch_document == file.document.object_id
      batch = JSON.parse(ops.to_json).as_a
      batch.each do |op|
        next unless op["op"] == "add_node" && op["type"] == "clip"
        next if op["properties"]?.try(&.["clip"]?)
        op.as_h["properties"] = JSON.parse({clip: clip_path}.to_json)
      end
      file.document.apply_json(batch, expected_revision: @patch_revision)
      editor.graph.apply_json(batch)
      @patch_revision = file.document.revision
      @notice = ""
      @seen = nil
    rescue ex
      problem(ex)
    end

    private def play_patch(file)
      patch = Audio::SoundPatch.from_json(file.document.tree)
      prepare_clips(patch.program.compact_map(&.clip).uniq!)
      @monitor.play_patch(patch, @loaded, @patch_values, streams: @clip_streams)
      sync_patch_scope
      @last_play = @monitor.patch_profile.try { |profile| PatchPerformance.new(profile, @patch_values.dup, @stream_all) }
      @seen = nil
    end

    def preview_patch_parameter(id : String, value : Float64)
      if source = @monitor.patch_source
        source.parameter(id, value, PatchPerformance::RAMP_FRAMES)
        @last_play.try(&.remember(id, value))
      else
        file = current || return
        return unless file.kind == "soundpatch"
        patch = Audio::SoundPatch.from_json(file.document.tree)
        node = patch.program.find { |item| item.id == id && item.live_parameter? }
        raise ArgumentError.new("Invalid patch control") unless node && node.values[1] <= value <= node.values[2]
      end
      @patch_values[id] = value.to_f64
    end

    # Schedule before opening the output device, which primes several blocks.
    # Subsequent hits leave pitch, oscillators and other voices in the patch alone.
    def fire_patch_trigger(id : String?, *, output = true)
      file = current
      raise ArgumentError.new("Select a Trigger node in a sound patch") unless file && file.kind == "soundpatch" && id
      patch = Audio::SoundPatch.from_json(file.document.tree)
      unless patch.program.any? { |node| node.id == id && node.live_trigger? }
        raise ArgumentError.new("Select a Trigger connected to the output")
      end
      reset_audition(file)
      starting = @monitor.patch_source.nil?
      play_patch(file) if starting
      if source = @monitor.patch_source
        source.trigger(id)
        @last_play.try(&.remember(id))
      end
      @monitor.listen if starting && output
      @notice = ""
    rescue error
      problem(error)
    end

    private def patch_controls(gui, data)
      patch = Audio::SoundPatch.from_json(data)
      @patch_scope.try { |scope| patch_scope_panel(gui, scope) }
      captured_hits_panel(gui, patch) if @captured_hits
      patch_profile_panel(gui) if @show_patch_profile
      active = patch.program
      if active.any?(&.clip)
        section(gui, "Clip loading")
        loading_controls(gui, "soundpatch", "patch")
        gui.label(size: 11, color: MUTED, revision: -> { @monitor.revision }) { patch_loading_label }
      end
      controls = active.select(&.live_parameter?)
      triggers = active.select(&.live_trigger?)
      section(gui, "Live audition") unless controls.empty? && triggers.empty?
      unless triggers.empty?
        gui.row(wrap: true, gap: 4, shrink: 0) do
          triggers.each do |node|
            label = data["nodes"][node.id]?.try(&.["title"]?).try(&.as_s) || node.id
            button(gui, "Fire #{label}", "patch-fire:#{node.id}", true) { fire_patch_trigger(node.id) }
          end
        end
      end
      unless controls.empty?
        controls.each do |node|
          value, low, high = node.values
          label = data["nodes"][node.id]?.try(&.["title"]?).try(&.as_s) || node.id
          slider(gui, label, "patch:#{node.id}", @patch_values.fetch(node.id, value), low, high, (high - low) / 1000, live: true) do |v|
            preview_patch_parameter(node.id, v.to_f64.clamp(low, high))
          end
        end
        button(gui, "Reset to patch defaults", "patch-reset") do
          controls.each { |node| preview_patch_parameter(node.id, node.values.first) }
          @patch_values.clear
          @seen = nil
        end
      end
      patch_render_controls(gui, patch, triggers, controls)
      unused_subpatches(gui, patch)
      section(gui, "Playback")
      input(gui, "Duration in seconds · 0 sustains", patch.duration.to_s) do |v|
        patch_number(v, patch.duration) { |number| edit({op: "set_duration", seconds: number}) }
      end
      gui.row(wrap: true, gap: 3, shrink: 0) do
        @monitor.buses.each_key do |bus|
          button(gui, bus, "patch-bus:#{bus}", bus == patch.bus) { edit({op: "set_bus", bus: bus}) }
        end
      end
      gui.label("Missing bus #{patch.bus} · playing on master", color: PRIMARY) unless @monitor.buses.has_key?(patch.bus)
      if node = patch.nodes.find { |item| item.id == @selected }
        patch_node(gui, data, patch, node)
      end
    end

    private def patch_number(text, previous, &)
      if (number = text.to_f64?) && number.finite?
        yield number unless number == previous
      else
        @notice = "Enter a finite number"
        @seen = nil
      end
    end

    private def trigger_hint(op, pin)
      return "Source trigger" if op.subpatch?
      return "Sample on play and each hit" if op.sample_hold?
      return pin.name == "reset" ? "Optional · resets before a hit" : "Waits for a hit" if op.routing?
      case pin.name
      when "start"          then "Starts on play"
      when "release"        then "Exit loop and play tail"
      when "note_off"       then "Holds until stopped"
      when "finish"         then "Optional · end the voice"
      when "stop", "cancel" then "Optional"
      else                       op.trigger_merge? || op.trigger_delay? ? "Connect a trigger" : "Starts on play"
      end
    end

    private def milliseconds_pin?(op, name)
      (op.adsr? && name.in?("attack", "decay", "release")) || (op.smooth? && name.in?("rise", "fall"))
    end

    private def patch_pin(gui, node, pin, index)
      id = node.id
      if pin.trigger
        gui.label("#{pin.name.tr("_", " ").capitalize} · #{trigger_hint(node.op, pin)}", color: MUTED)
      elsif node.op.trigger?
        enabled = node.values[index] >= 0.5
        button(gui, enabled ? "Fire on play · On" : "Fire on play · Off", "patch-on-play", enabled) do
          edit({op: "set_property", node: id, name: pin.name, value: enabled ? 0 : 1})
        end
      elsif milliseconds_pin?(node.op, pin.name)
        value = node.values[index]
        input(gui, "#{pin.name.capitalize} (ms)", (value * 1000).round(4).to_s) do |v|
          patch_number(v, value * 1000) { |milliseconds| edit({op: "set_property", node: id, name: pin.name, value: milliseconds / 1000}) }
        end
      elsif pin.max > 100 || node.op.subpatch? || node.op.parameter? || node.op.event?
        value = node.values[index]
        label = patch_value_label(node.op, pin.name)
        input(gui, label, value.to_s) do |v|
          patch_number(v, value) { |number| edit({op: "set_property", node: id, name: pin.name, value: number}) }
        end
      else
        slider(gui, pin.name.tr("_", " ").capitalize, "pin:#{pin.name}", node.values[index], pin.min, pin.max, pin.step) do |v|
          edit({op: "set_property", node: id, name: pin.name, value: v.to_f64.clamp(pin.min, pin.max)})
        end
      end
    end

    private def patch_value_label(op, name)
      return "A4 tuning (Hz)" if op.note_to_frequency? && name == "tuning"
      return "MIDI note" if op.note_to_frequency? && name == "note"
      return "#{name.capitalize} in seconds" if op.event?
      return name.tr("_", " ").capitalize unless op.clip?
      default = name.starts_with?("loop") ? "trim" : (name == "start_time" ? "start" : "end")
      "#{name.tr("_", " ").capitalize} (s) · 0 uses #{default}"
    end

    private def trigger_status(id)
      state = @monitor.patch_trigger_state(id)
      return "No hits" unless state && state[:last_frame]
      "#{state[:count]} fired  ·  Last frame #{state[:last_frame]}"
    end

    private def patch_clip_controls(gui, node)
      clip = node.clip || return
      gui.label(size: 12, color: MUTED, revision: -> { @monitor.revision }) do
        if @clip_streams.has_key?(clip)
          "Stream  ·  #{clip}"
        elsif @loaded.has_key?(clip)
          "PCM  ·  #{clip}"
        else
          clip
        end
      end
      button(gui, "Use selected clip", "patch-clip") { edit({op: "set_property", node: node.id, name: "clip", value: clip_path}) }
      patch_range_controls(gui, node)
    end

    private def patch_node_controls(gui, patch, node)
      return patch_router_controls(gui, node) if node.op.routing?
      if node.op.event?
        gui.label(size: 11, color: SIGNAL, revision: -> { @monitor.revision }) do
          trigger_status(node.id)
        end
        return
      end
      patch_clip_controls(gui, node) if node.op.clip?
      mapping_chart(gui, node) if node.op.map_range?
      envelope_controls(gui, patch, node) if node.op.envelope? || node.op.adsr?

      node.op.output_ports.each do |port, type|
        next unless type == "trigger"
        key = "#{node.id}.#{port}"
        gui.label(size: 11, color: SIGNAL, revision: -> { @monitor.revision }) do
          "#{port.capitalize}  ·  #{trigger_status(key)}"
        end
      end
    end

    private def can_map_input?
      graph = @footprint || return false
      !graph.map_sources.empty? && graph.map_inputs.has_key?(@selected)
    end

    private def toggle_patch_input(*, mapping = false)
      @wire_from = nil
      @routing_node = nil
      @exposing_node = @exposing_node == @selected && mapping == @mapping_input ? nil : @selected
      @mapping_input = mapping
      @mapping_source = nil
      select_control_input(nil)
    end

    private def select_control_input(name)
      @control_input = name
      @control_key = @mapping_start = @mapping_end = nil
      @mapping_curve = "1"
      @seen = nil
    end

    private def patch_input_controls(gui, patch, node)
      footprint = @footprint || return
      inputs = footprint.route_inputs[node.id]?
      names = footprint.free_inputs[node.id]?
      return unless inputs || names
      active = @exposing_node == node.id
      patch_input_actions(gui, node, inputs, names, active)
      patch_router_insert(gui, node, inputs) if inputs && @routing_node == node.id
      patch_input_form(gui, patch, node, footprint, names) if names && active
    end

    private def patch_input_actions(gui, node, inputs, names, active)
      gui.row(gap: 4, wrap: true, shrink: 0) do
        button(gui, "Expose input", "patch-expose", active && !@mapping_input) { toggle_patch_input } if names
        if can_map_input?
          button(gui, "Map parameter", "patch-map", active && @mapping_input) { toggle_patch_input(mapping: true) }
        end
        button(gui, "Route hits", "patch-route", @routing_node == node.id) { toggle_patch_route } if inputs
      end
    end

    private def patch_input_form(gui, patch, node, footprint, names)
      if @mapping_input
        return unless can_map_input?
        names = footprint.map_inputs[node.id]
      end
      name = names.find { |candidate| candidate == @control_input } || names.first
      pins = patch.pins(node.id)
      index = pins.index! { |pin| pin.name == name }
      pin = pins[index]
      graph = @patch_editor.try(&.graph) || return
      gui.column(padding: 8, gap: 5, shrink: 0, box: CARD) do
        gui.row(gap: 4, wrap: true, shrink: 0) do
          names.each do |item|
            button(gui, item.tr("_", " ").capitalize, "patch-input:#{item}", item == name) do
              select_control_input(item)
            end
          end
        end
        if @mapping_input
          patch_mapping_controls(gui, footprint, graph, node, pin)
        else
          patch_expose_controls(gui, patch, graph, node, pin, index)
        end
      end
    end

    private def patch_expose_controls(gui, patch, graph, node, pin, index)
      name = pin.name
      key = @control_key || graph.unique_id("#{node.id}_#{name}"[0, 120])
      if pin.trigger
        starts = PatchGraph.starts_on_play?(patch, node, name)
        gui.label(starts ? "Fires on play" : "Waits for a trigger", size: 11, color: MUTED)
      else
        gui.label("Default #{node.values[index]}  ·  #{pin.min} to #{pin.max}", size: 11, color: MUTED)
      end
      if node.definition
        gui.label("Replaces #{node.id}.#{name} in gameplay", size: 11, color: PRIMARY)
        gui.label("Update game code to use the new ID", size: 11, color: MUTED)
      end
      field = input(gui, "Gameplay ID", key, max_bytes: 128) { |value| @control_key = value }
      button(gui, pin.trigger ? "Create trigger" : "Create parameter", "patch-create-control", true) do
        apply_patch_control({op: "expose_input", node: node.id, name: name, id: field.buffer.text.strip})
      end
    end

    private def patch_mapping_controls(gui, footprint, graph, node, pin)
      sources = footprint.map_sources.keys.sort!
      index = sources.index(@mapping_source) || 0
      source = sources[index]
      bounds = footprint.map_sources[source]
      gui.label("Source parameter  ·  #{index + 1} of #{sources.size}", size: 11, color: MUTED)
      gui.row(gap: 4, align: :center, shrink: 0) do
        if sources.size > 1
          button(gui, "‹", "patch-map-prev") { choose_map_source(sources[index - 1]) }
        end
        gui.label(source, size: 12, color: SIGNAL, grow: 1, min_width: 0)
        if sources.size > 1
          button(gui, "›", "patch-map-next") { choose_map_source(sources[(index + 1) % sources.size]) }
        end
      end
      gui.label("Target range  ·  #{pin.min} to #{pin.max}", size: 11, color: MUTED)
      first = input(gui, "At minimum", @mapping_start || pin.min.to_s, caption: "At #{bounds[:minimum]}") { |v| @mapping_start = v }
      last = input(gui, "At maximum", @mapping_end || pin.max.to_s, caption: "At #{bounds[:maximum]}") { |v| @mapping_end = v }
      curve = input(gui, "Response curve", @mapping_curve, caption: "Curve  ·  1 linear, 0.1–8") { |v| @mapping_curve = v }
      gui.label(size: 11, color: SIGNAL) { mapping_preview(bounds, pin, first, last, curve) }
      gui.label("Replaces #{node.id}.#{pin.name} in gameplay", size: 11, color: PRIMARY) if node.definition
      button(gui, "Create mapping", "patch-apply-map", true) do
        id = graph.unique_id("#{node.id}_#{pin.name}_map"[0, 120])
        apply_patch_control({op: "map_input", node: node.id, name: pin.name, id: id, source: source,
                             output_min: map_number(first), output_max: map_number(last), curve: map_number(curve)})
      end
    end

    private def choose_map_source(source)
      @mapping_source = source
      @seen = nil
    end

    private def map_number(field)
      value = field.buffer.text.strip.to_f64?
      raise ArgumentError.new("Enter numeric endpoints and a curve from 0.1 to 8") unless value && value.finite?
      value
    end

    private def apply_patch_control(operation, *, focus_id = nil)
      file = current || return
      return unless file.kind == "soundpatch" && file.document.object_id == @patch_document
      op = JSON.parse(operation.to_json)
      file.document.apply_json([op], expected_revision: @patch_revision)
      @selected = focus_id if focus_id
      @routing_node = nil
      @exposing_node = nil
      @fit_patch = true
      @notice = ""
      @seen = nil
    end

    private def patch_node(gui, data, patch, node)
      id = node.id
      section(gui, "#{PatchGraph.node_title(node.op)}  ·  #{id}")
      title = data["nodes"][id]["title"]?.try(&.as_s) || ""
      input(gui, "Node label", title) { |v| edit({op: "set_title", node: id, title: v.presence}) unless title == v }
      if name = node.definition
        subpatch_inspector(gui, data, node, name)
      end
      patch_node_controls(gui, patch, node)
      patch_input_controls(gui, patch, node)
      patch.pins(node.id).each_with_index do |pin, index|
        source = node.inputs[index]
        if source >= 0
          upstream = patch.nodes[source].id
          port = node.source_port(index)
          origin = port == "out" ? upstream : "#{upstream}.#{port}"
          gui.row(wrap: true, gap: 4, shrink: 0) do
            button(gui, "#{pin.name.tr("_", " ").capitalize} ← #{origin}", "source:#{pin.name}") { choose_item(upstream) }
            button(gui, "Disconnect", "disconnect:#{pin.name}") { edit({op: "disconnect", to: [id, pin.name]}) }
          end
        else
          patch_pin(gui, node, pin, index)
        end
      end
      button(gui, "Remove node", "patch-remove") { edit({op: "remove_node", id: id}) } unless node.op.output?
    end

    private def toggle_patch_profile
      return unless current.try(&.kind) == "soundpatch"
      @show_patch_profile = !@show_patch_profile
      @seen = nil
    end

    private def reset_patch_profile
      @monitor.reset_patch_profile
      @seen = nil
    end

    private def patch_profile_panel(gui)
      graph = @footprint || return
      gui.column(padding: 8, gap: 5, shrink: 0, box: CARD) do
        gui.row(align: :center, wrap: true, gap: 4, shrink: 0) do
          gui.label("Patch profiler", size: 14)
          gui.spacer
          button(gui, "Reset", "patch-profile-reset") { reset_patch_profile }
        end
        gui.label("#{graph.active} active  ·  #{graph.expanded} / #{Audio::SoundPatch::LIMIT} expanded", size: 11, color: MUTED)
        gui.label(size: 12, revision: -> { @monitor.revision }) { patch_load_label }
        chart = gui.panel(height: 58, shrink: 0, box: CARD)
        chart << U::Semantics.new(:image, "Patch render time as a share of each audio block", test_id: "sound-patch-load")
        chart << U::ContentPaint.new { |canvas, width, height| paint_patch_load(canvas, width, height) }
        gui.label("Block time  ·  line at 100%", size: 11, color: MUTED)
        gui.label(size: 11, revision: -> { @monitor.revision }) { patch_worst_label }
        gui.label(size: 11, color: MUTED, revision: -> { @monitor.revision }) { patch_clip_label }
        if graph.operations.has_key?("clip")
          gui.label(size: 11, color: MUTED, revision: -> { @monitor.revision }) do
            if profile = @monitor.patch_profile
              "Streams  ·  #{profile.stream_count}  ·  #{profile.stream_buffer_bytes // 1024} KiB read-ahead"
            else
              "Stream buffers measured on play"
            end
          end
        end
        gui.label(size: 11, revision: -> { @monitor.revision }) do
          if counts = @monitor.patch_profile.try(&.device_counts)
            "Device underrun  ·  #{counts[:underrun_frames]} frames"
          else
            "Device counters unavailable"
          end
        end
        unless graph.instances.empty?
          section(gui, "Active instances  ·  nodes per sample")
          graph.instances.each { |id, count| profile_node(gui, id, "#{id}  ·  #{count}") }
        end
        unless graph.disconnected.empty?
          section(gui, "Outside output path")
          gui.row(gap: 4, shrink: 0, wrap: true) do
            graph.disconnected.each { |id| profile_node(gui, id, id) }
          end
        end
      end
    end

    private def profile_node(gui, id, label)
      button(gui, label, "patch-locate:#{id}", @selected == id) do
        choose_item(id)
        @patch_editor.try(&.frame_selection)
      end
    end

    private def patch_load_label
      profile = @monitor.patch_profile
      return "Play to measure render time" unless profile && profile.blocks > 0
      "#{(profile.mean_load * 100).round(1)}% avg  ·  #{profile.over_budget} / #{profile.blocks} over"
    end

    private def patch_worst_label
      block = @monitor.patch_profile.try(&.worst)
      return "No blocks measured" unless block
      "Peak #{(block.load * 100).round(1)}%  ·  #{block.elapsed_ms.round(3)} ms / #{block.frames} frames"
    end

    private def patch_loading_label
      if @loaded.empty? && @clip_streams.empty?
        return @stream_all ? "Stream each connected clip" : "Cache short hits · stream longer clips"
      end
      "Files  ·  #{@loaded.size} preloaded  ·  #{@clip_streams.size} streamed"
    end

    private def patch_clip_label
      profile = @monitor.patch_profile
      return "Clip memory measured on play" unless profile
      "PCM  ·  #{profile.clip_count} loaded  ·  #{(profile.clip_bytes / 1024).round(1)} KiB"
    end

    private def paint_patch_load(canvas, width, height)
      return unless width > 0 && height >= 1
      step = width / PatchProfile::HISTORY
      limit = height * 0.8
      quad(canvas, 0, height - limit, width, 1, MUTED)
      profile = @monitor.patch_profile || return
      x = width - step * profile.history.size
      profile.history.each do |block|
        bar = (block.load * limit).clamp(1.0, height.to_f64)
        quad(canvas, x, height - bar, step, bar, block.load > 1 ? PRIMARY : SIGNAL)
        x += step
      end
    end
  end
end
