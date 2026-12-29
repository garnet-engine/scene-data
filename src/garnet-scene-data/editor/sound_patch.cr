module Garnet::Editor
  class SoundMode
    private alias PG = Garnet::UIGraph
    getter patch_editor : PG::GraphEditor?
    @patch_selection = 0_u64
    @patch_revision = 0_u64
    @patch_document : UInt64?
    @patch_tools : Entity?
    @fit_patch = false
    @signal_stamp : UInt64?
    @patch_values = {} of String => Float64

    # Node positions, labels, comments and disconnected branches don't
    # change the signal, so organizing the canvas can leave a voice running.
    private def reset_audition(file)
      stamp = if file && file.kind == "soundpatch"
                patch = Audio::SoundPatch.from_json(file.document.tree)
                {file.document.object_id, context.assets.try(&.revision), patch.duration, patch.bus, patch.seed,
                 patch.program}.hash
              end
      return if stamp && stamp == @signal_stamp
      @signal_stamp = stamp
      @patch_values.clear
      return if file.try(&.kind) == "mixer"
      @monitor.stop
      @monitor.clear_history
      @loaded.clear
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
      patch.program.each { |node| node.clip.try { |name| load_clip(name) } }
      @monitor.play_patch(patch, @loaded, @patch_values)
    end

    def preview_patch_parameter(id : String, value : Float64)
      if source = @monitor.patch_source
        source.parameter(id, value, 240)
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
      @monitor.patch_source.try(&.trigger(id))
      @monitor.listen if starting && output
      @notice = ""
    rescue error
      problem(error)
    end

    private def patch_controls(gui, data)
      patch = Audio::SoundPatch.from_json(data)
      active = patch.program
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
      case pin.name
      when "start"          then "Starts on play"
      when "stop", "cancel" then "Optional"
      else                       op.trigger_merge? || op.trigger_delay? ? "Connect a trigger" : "Starts on play"
      end
    end

    private def patch_pin(gui, node, pin, index)
      id = node.id
      if pin.trigger
        gui.label("#{pin.name.capitalize} · #{trigger_hint(node.op, pin)}", color: MUTED)
      elsif node.op.trigger?
        enabled = node.values[index] >= 0.5
        button(gui, enabled ? "Fire on play · On" : "Fire on play · Off", "patch-on-play", enabled) do
          edit({op: "set_property", node: id, name: pin.name, value: enabled ? 0 : 1})
        end
      elsif pin.max > 100 || node.op.subpatch? || node.op.parameter? || node.op.event?
        value = node.values[index]
        label = node.op.event? ? "#{pin.name.capitalize} in seconds" : pin.name.capitalize
        input(gui, label, value.to_s) do |v|
          patch_number(v, value) { |number| edit({op: "set_property", node: id, name: pin.name, value: number}) }
        end
      else
        slider(gui, pin.name.capitalize, "pin:#{pin.name}", node.values[index], pin.min, pin.max, pin.step) do |v|
          edit({op: "set_property", node: id, name: pin.name, value: v.to_f64.clamp(pin.min, pin.max)})
        end
      end
    end

    private def trigger_status(id)
      state = @monitor.patch_triggers[id]?
      return "No hits" unless state && state[:last_frame]
      "#{state[:count]} fired  ·  Last frame #{state[:last_frame]}"
    end

    private def patch_node(gui, data, patch, node)
      id = node.id
      section(gui, "#{node.op}  ·  #{id}")
      title = data["nodes"][id]["title"]?.try(&.as_s) || ""
      input(gui, "Node label", title) { |v| edit({op: "set_title", node: id, title: v.presence}) unless title == v }
      if name = node.definition
        subpatch_inspector(gui, data, node, name)
      end
      if node.op.event?
        gui.label(size: 11, color: SIGNAL, revision: -> { @monitor.revision }) do
          trigger_status(id)
        end
      end
      if clip = node.clip
        gui.label(clip, color: MUTED)
        button(gui, "Use selected clip", "patch-clip") { edit({op: "set_property", node: id, name: "clip", value: clip_path}) }
      end
      patch.pins(node.id).each_with_index do |pin, index|
        source = node.inputs[index]
        if source >= 0
          upstream = patch.nodes[source].id
          gui.row(wrap: true, gap: 4, shrink: 0) do
            button(gui, "#{pin.name.capitalize} ← #{upstream}", "source:#{pin.name}") { choose_item(upstream) }
            button(gui, "Disconnect", "disconnect:#{pin.name}") { edit({op: "disconnect", to: [id, pin.name]}) }
          end
        else
          patch_pin(gui, node, pin, index)
        end
      end
      button(gui, "Remove node", "patch-remove") { edit({op: "remove_node", id: id}) } unless node.op.output?
    end
  end
end
