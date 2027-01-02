module Garnet::Editor
  class SoundMode
    @render_library = false
    @render_choice : String?
    @render_names = [] of String
    @render_problem : String?
    @render_summary : String?
    @render_stamp : UInt64?

    private def setup_render_library(commands)
      commands.register("sound.keep_last_play", "Keep last patch performance as editable preset", category: "Sound", mode: "sound",
        enabled: -> { can_preview_patch? && !!@last_play.try(&.ready?) }) { keep_last_play }
      commands.register("sound.next_render_preset", "Select next patch render preset", category: "Sound", mode: "sound",
        enabled: -> { sync_render_library; can_preview_patch?(mix: true) && @render_names.size > 1 }) { cycle_render_preset(1) }
      commands.register("sound.load_render_preset", "Load selected patch render preset", category: "Sound", mode: "sound",
        enabled: -> { usable_render_preset? }) { use_render_preset }
      commands.register("sound.preview_preset", "Preview selected patch render preset", category: "Sound", mode: "sound",
        enabled: -> { usable_render_preset? }) { preview_render_preset }
      commands.register("sound.mix_preset", "Play selected patch preset through mixer", category: "Sound", mode: "sound",
        enabled: -> { usable_render_preset?(mix: true) }) { preview_render_preset(mix: true) }
      commands.register("sound.render_preset", "Render selected patch preset to take", category: "Sound", mode: "sound",
        enabled: -> { take_available? && usable_render_preset? }) { use_render_preset(render: true) }
    end

    private def usable_render_preset?(*, mix = false)
      sync_render_library
      can_preview_patch?(mix: mix) && !!@render_choice && !@render_problem
    end

    private def render_library_snapshot
      sync_render_library
      {names: @render_names, selected: @render_choice, error: @render_problem}
    end

    private def sync_render_library
      file = current
      doc = file.document if file && file.kind == "soundpatch"
      stamp = {doc.try(&.object_id), doc.try(&.revision), @render_choice}.hash
      return if stamp == @render_stamp
      @render_stamp = stamp
      @render_problem = nil
      @render_summary = nil
      tree = doc.try(&.tree)
      presets = tree.try(&.["render_presets"]?).try(&.as_h)
      @render_names = presets.try(&.keys.sort!) || [] of String
      @render_choice = @render_names.first? unless @render_names.includes?(@render_choice)
      if tree && presets && (name = @render_choice)
        preset = PatchRenderPreset.parse(presets[name]).check(Audio::SoundPatch.from_json(tree))
        seconds = preset.frames / Audio::SAMPLE_RATE
        keys = preset.curves.values.sum(&.size)
        hits = preset.hits.values.sum(&.size)
        @render_summary = "#{seconds.round(4)} s · Keys #{keys} · Hits #{hits}"
      end
    rescue error : ArgumentError
      @render_problem = error.message
    end

    private def cycle_render_preset(direction)
      sync_render_library
      return unless index = @render_names.index(@render_choice)
      @render_choice = @render_names[(index + direction) % @render_names.size]
      @render_library = true
      @seen = nil
    end

    def preview_render_preset(*, output = true, mix = false)
      use_render_preset(render: true, preview: "preset", output: output, mix: mix)
    end

    private def use_render_preset(*, render = false, preview = nil, output = true, mix = false)
      return unless usable_render_preset?(mix: mix)
      file = current || return
      name = @render_choice || return
      reset_audition(file)
      return submit_patch_render(preview, output: output, mix: mix, preset_name: name) { |patch| patch.preset(name) } if render
      tree = file.document.tree
      preset = PatchRenderPreset.parse(tree["render_presets"][name])
      preset.check(Audio::SoundPatch.from_json(tree))
      stop
      @drafts.append(current_patch_draft)
      clip_loading("soundpatch", preset.stream_all?)
      @patch_values = preset.parameters
      @patch_window = nil
      @patch_event_lanes = nil
      @patch_axis = nil
      @editing_patch_frames = false
      @render_seconds = (preset.frames / Audio::SAMPLE_RATE).to_s
      @hit_lanes = preset.hits.to_h { |id, frames| {id, PatchHitLane.new(id, frames)} }
      @hit_trigger = @hit_lanes.keys.first?
      @render_lanes = preset.curves.transform_values do |keys|
        PatchLane.new(keys.map { |key| PatchLane::Key.new(**key) })
      end
      @render_control = @render_lanes.keys.first?
      @render_options = true
      @render_library = true
      @notice = "Loaded #{name}"
      @seen = nil
    rescue error
      problem(error)
    end

    private def store_render_preset(name, patch, duration, fields, *, update = false)
      file = current || return
      remember_hit_fields(fields)
      seconds = duration.try(&.buffer.text) || render_limit(patch)
      preset = PatchRenderPreset.capture(patch, @patch_values, @stream_all, seconds, render_hits, @render_lanes)
      write_render_preset(file, name, preset, @patch_revision, update)
    end

    private def keep_last_play
      return unless can_preview_patch?
      file = current || return
      reset_audition(file)
      play = @last_play || return
      sync_render_library
      index = (1..PatchRenderPreset::MAX_PRESETS).find { |i| !@render_names.includes?("Performance #{i}") }
      raise ArgumentError.new("Delete a preset to make room for this performance") unless index && @render_names.size < PatchRenderPreset::MAX_PRESETS
      revision = file.document.revision
      preset = PatchRenderPreset.from_performance(Audio::SoundPatch.from_json(file.document.tree), play)
      write_render_preset(file, "Performance #{index}", preset, revision, false)
      @render_library = true
    rescue error
      problem(error)
    end

    private def write_render_preset(file, name, preset, revision, update)
      op = update ? "update_render_preset" : "add_render_preset"
      file.document.apply_json([JSON.parse({op: op, name: name, value: preset.snapshot}.to_json)], expected_revision: revision)
      select_stored_preset(name)
    end

    private def rename_render_preset(old, name)
      file = current || return
      return if old == name
      raise ArgumentError.new("Enter a preset name") if name.empty?
      # Reuse the stored data, even if the working controls have since moved.
      value = file.document.tree["render_presets"][old]
      file.document.apply_json([
        JSON.parse({op: "remove_render_preset", name: old}.to_json),
        JSON.parse({op: "add_render_preset", name: name, value: value}.to_json),
      ], expected_revision: @patch_revision)
      select_stored_preset(name)
    end

    private def select_stored_preset(name)
      @render_choice = name
      @notice = "Stored #{name} · Save the patch to keep it"
      @seen = nil
    end

    private def render_library_panel(gui, patch, duration, fields)
      sync_render_library
      gui.column(shrink: 0, padding: 6, gap: 4, box: CARD) do
        if name = @render_choice
          gui.row(gap: 4, wrap: true, align: :center, shrink: 0) do
            gui.label(name, size: 12, color: PRIMARY)
            if @render_names.size > 1
              button(gui, "Previous", "previous-render-preset") { cycle_render_preset(-1) }
              button(gui, "Next", "next-render-preset") { cycle_render_preset(1) }
            end
          end
          if issue = @render_problem
            gui.label(issue, size: 11, color: PRIMARY)
          elsif summary = @render_summary
            gui.label(summary, size: 11, color: MUTED)
          end
          gui.row(gap: 4, wrap: true, shrink: 0) do
            unless @render_problem
              button(gui, "Preview", "preview-preset") { preview_render_preset } if can_preview_patch?
              button(gui, "Play in mix", "mix-preset") { preview_render_preset(mix: true) }
              button(gui, "Render", "render-preset", true) { use_render_preset(render: true) } if take_available?
              button(gui, "Load", "load-render-preset") { use_render_preset } if can_preview_patch?
            end
            button(gui, "Update", "update-render-preset") { store_render_preset(name, patch, duration, fields, update: true) }
            button(gui, "Delete", "delete-render-preset") { edit({op: "remove_render_preset", name: name}) }
          end
        end
        field = input(gui, "Render preset name", "") { }
        gui.row(gap: 4, wrap: true, shrink: 0) do
          button(gui, "Add preset", "save-render-preset") { store_render_preset(field.buffer.text.strip, patch, duration, fields) }
          if (selected = @render_choice) && !@render_problem
            button(gui, "Rename selected", "rename-render-preset") { rename_render_preset(selected, field.buffer.text.strip) }
          end
        end
      end
    end
  end
end
