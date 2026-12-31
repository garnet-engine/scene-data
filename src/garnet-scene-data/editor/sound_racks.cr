module Garnet::Editor
  class SoundMode
    # Private to this Sound session. Keep authored data, not a live DSP
    # instance or a reference back to the source mixer.
    @copied_chain = [] of JSON::Any
    @show_presets = false

    private def setup_racks
      commands = context.commands
      commands.register("sound.rack_presets", "Toggle insert chain presets", category: "Sound", mode: "sound",
        enabled: -> { rack_editable? }) { toggle_presets }
      commands.register("sound.copy_chain", "Copy selected bus insert chain", category: "Sound", mode: "sound",
        enabled: -> { rack_editable? && !selected_rack.empty? }) { copy_chain }
      commands.register("sound.paste_chain", "Append copied inserts to selected bus", category: "Sound", mode: "sound",
        enabled: -> { rack_editable? && !@copied_chain.empty? }) { paste_chain }
    end

    private def rack_editable?
      @scene_audition.nil? && @mix_page != :zones && current.try(&.kind) == "mixer"
    end

    private def selected_rack
      config = @monitor.config
      return config.master_effects if @route == "master"
      config.buses.find { |bus| bus.name == @route }.try(&.effects) || [] of Audio::EffectConfig
    end

    private def toggle_presets
      @show_presets = !@show_presets
      @seen = nil
    end

    private def copy_chain(index = nil)
      file = current || return
      strip = selected_sound_data("mixer", file.document.tree, @route)
      chain = strip["effects"]?.try(&.as_a) || return
      return if chain.empty?
      @copied_chain = index ? [chain[index]] : chain
      @notice = "Copied #{chain_title(@copied_chain)}"
      @seen = nil
    end

    private def paste_chain(index = nil)
      return if @copied_chain.empty?
      if index
        edit({op: "insert_effects", bus: @route, effects: @copied_chain, index: index})
      else
        edit({op: "insert_effects", bus: @route, effects: @copied_chain})
      end
    end

    private def chain_title(chain)
      chain.join(" → ") do |item|
        title = item["type"].as_s.tr("_", " ").capitalize
        item["bypassed"]?.try(&.as_bool?) ? "(#{title})" : title
      end
    end

    private def rack_toolbar(gui, key, rack)
      gui.row(wrap: true, align: :center, gap: 4, shrink: 0) do
        section(gui, "Insert chain")
        gui.spacer
        button(gui, "Copy all", "copy-chain") { copy_chain } unless rack.empty?
        button(gui, "Presets", "rack-presets", @show_presets) { toggle_presets }
      end
      unless @copied_chain.empty?
        gui.row(wrap: true, align: :center, gap: 4, shrink: 0) do
          button(gui, "Paste (#{@copied_chain.size})", "paste-chain") { paste_chain }
          button(gui, "Paste first", "prepend-chain") { paste_chain(0) } unless rack.empty?
          button(gui, "Clear copy", "clear-chain") { @copied_chain.clear; @seen = nil }
        end
        gui.label(chain_title(@copied_chain), size: 11, color: MUTED)
      end
      rack_library(gui, key, rack) if @show_presets
    end

    private def rack_library(gui, key, rack)
      file = current || return
      presets = file.document.tree["rack_presets"]?.try(&.as_h) || {} of String => JSON::Any
      gui.column(shrink: 0, padding: 6, gap: 4, box: CARD) do
        if rack.empty?
          gui.label("Add inserts to save a new preset.", size: 11, color: MUTED)
        else
          field = input(gui, "Preset name", "") { |_| }
          button(gui, "Save chain", "save-rack") { edit({op: "capture_rack_preset", bus: key, name: field.buffer.text}) }
        end
        presets.each do |name, chain|
          gui.label(name, color: PRIMARY)
          gui.label(chain_title(chain.as_a), size: 11, color: MUTED)
          gui.row(shrink: 0, wrap: true, gap: 4) do
            button(gui, "Append", "apply-rack:#{name}") { edit({op: "apply_rack_preset", bus: key, name: name}) }
            unless rack.empty?
              button(gui, "Prepend", "prepend-rack:#{name}") { edit({op: "apply_rack_preset", bus: key, name: name, index: 0}) }
              button(gui, "Update", "update-rack:#{name}") { edit({op: "update_rack_preset", bus: key, name: name}) }
            end
            button(gui, "Delete", "delete-rack:#{name}") { edit({op: "remove_rack_preset", name: name}) }
          end
        end
      end
    end
  end
end
