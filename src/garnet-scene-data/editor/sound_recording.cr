module Garnet::Editor
  class SoundMode
    private FADE_TIMES = {0, 5, 10, 25, 50, 100, 250, 500, 1000, 2000, 5000}

    @fade_menus = [] of Entity
    @extract_job : Job?
    @take_job : Job?
    @take_import : String?
    @take_name = ""

    private def setup_recording
      commands = context.commands
      commands.register("sound.record_mix", "Record audition master", category: "Sound", mode: "sound",
        enabled: -> { take_available? }) { start_take }
      commands.register("sound.record_bus", "Record selected bus post-fader", category: "Sound", mode: "sound",
        enabled: -> { can_record_bus? }) { start_take(@route) }
      commands.register("sound.record_bus_pre", "Record selected bus pre-fader", category: "Sound", mode: "sound",
        enabled: -> { can_record_bus? }) { start_take(@route, pre_fader: true) }
      commands.register("sound.edit_clip", "Edit clip or selection as a copy", category: "Sound", mode: "sound",
        enabled: -> { take_available? && !!@wave && !@scene_audition }) { extract_take }
      commands.register("sound.preview_take", "Preview edited take", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { preview_take }
      commands.register("sound.reverse_take", "Reverse take", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { edit_take(&.toggle_reverse) }
      commands.register("sound.fade_in", "Cycle take fade in", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { cycle_fade(true) }
      commands.register("sound.fade_out", "Cycle take fade out", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { cycle_fade(false) }
      commands.register("sound.end_take", "End mix recording", category: "Sound", mode: "sound",
        enabled: -> { !!@monitor.mixer.take.try(&.active?) }) { end_take }
      commands.register("sound.trim_take", "Toggle silence trimming", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { edit_take(&.toggle_trim) }
      commands.register("sound.normalize_take", "Toggle peak normalization", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { edit_take(&.toggle_normalize) }
      commands.register("sound.save_take", "Save take as WAV", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { export_take }
      commands.register("sound.discard_take", "Discard take", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { discard_take }
    end

    private def recording_snapshot
      @monitor.mixer.take.try do |take|
        take.snapshot.merge({previewing: @monitor.previewing_take?, name: @take_name, job: @take_job.try(&.id), importing: @take_import})
      end
    end

    private def take_available?
      !@monitor.mixer.take && !@extract_job
    end

    private def cancel_extract
      @extract_job.try(&.cancel)
      @extract_job = nil
      @seen = nil
    end

    private def extract_take
      return unless take_available?
      entry = selected_clip || return
      wave = @wave || return
      region = @region || Audio::StreamRegion.new(0, wave.frames)
      raise ArgumentError.new("Select up to 60 seconds to edit") if region.limit - region.first > SoundTake::LIMIT
      asset = entry.reference
      source = Content::FileSource.new(wave.path, revision: entry.revision.presence)
      job = context.jobs.submit("Extract · #{File.basename(entry.path)}", category: "audio") do |progress|
        SoundWave.extract(source, asset, region, progress)
      end
      @extract_job = job
      @notice = ""
      @seen = nil
      job.on_success do |take|
        if @extract_job == job && !job.cancel_requested? && @clip == asset
          @take_name = "edit_#{Time.utc.to_unix_ms}"
          @monitor.take = take
        else
          take.release
        end
      end
      job.on_failure { |error| problem(error) if @extract_job == job }
      job.on_finish do
        if @extract_job == job
          @extract_job = nil
          @seen = nil
        end
      end
    rescue error
      problem(error)
    end

    def preview_take(*, output = true)
      return unless editable_take?
      cancel_stream_scan
      @notice = ""
      @monitor.preview_take
      @monitor.listen if output
    rescue error
      problem(error)
    end

    private def can_record_bus?
      take_available? && current.try(&.kind) == "mixer" && @route != "master" && @monitor.buses.has_key?(@route)
    end

    private def start_take(bus : String? = nil, *, pre_fader = false)
      return unless take_available?
      return if bus && !can_record_bus?
      prefix = bus ? "stem_#{bus.gsub(/[^a-zA-Z0-9_-]/, "_")}" : "mix"
      @take_name = "#{prefix}_#{Time.utc.to_unix_ms}"
      @monitor.take = SoundTake.new(bus: bus, pre_fader: pre_fader)
      @notice = ""
      @seen = nil
    end

    private def end_take
      @monitor.mixer.finish_take(disarm: true)
      @seen = nil
    end

    private def editable_take?
      !!(@monitor.mixer.take.try { |take| !take.active? } && !@take_job && !@take_import)
    end

    private def edit_take(&)
      return unless editable_take?
      if take = @monitor.mixer.take
        @monitor.stop if @monitor.previewing_take?
        yield take
        @seen = nil
      end
    end

    private def discard_take
      edit_take do |take|
        take.release
        @monitor.take = nil
        @notice = ""
      end
    end

    private def export_take
      return unless editable_take?
      session = context.session || return
      take = @monitor.mixer.take || return
      name = @take_name.strip
      raise ArgumentError.new("Use letters, numbers, _ or - for the take name") unless name.matches?(/\A[a-zA-Z0-9_-]+\z/)
      id = "sound.#{name}"
      path = "audio/#{name}.wav"
      file = take_destination(session, id, path)
      Dir.mkdir_p(File.dirname(file))
      job = context.jobs.submit("Save take · #{name}", category: "audio") do |progress|
        write_take(take, File.dirname(file), progress)
      end
      @take_job = job
      @seen = nil
      job.on_success do |temp|
        publish_take(session, id, path, temp) unless job.cancel_requested?
      rescue error
        problem(error)
      ensure
        File.delete?(temp)
      end
      job.on_failure { |error| problem(error) }
      job.on_finish do
        @take_job = nil
        @seen = nil
      end
    rescue error
      problem(error)
    end

    private def take_destination(session, id, path)
      raise IO::Error.new("Wait for import to finish") if session.refreshing? || @pending
      raise IO::Error.new("Save project edits before importing a take") unless session.saved?
      file = session.project.local_asset_path(path)
      sidecar = file + Content::AssetDatabase::SIDECAR
      if session.database.entry?(id) || File.exists?(file) || File.exists?(sidecar) || File.symlink?(sidecar)
        raise IO::Error.new("Choose a different take name · #{path} is in use")
      end
      file
    end

    private def write_take(take, dir, progress)
      temp = File.tempfile(".garnet-take-", ".tmp", dir: dir)
      begin
        take.encode(temp, progress)
        temp.close
        temp.path
      rescue error
        temp.close unless temp.closed?
        File.delete?(temp.path)
        raise error
      end
    end

    private def publish_take(session, id, path, temp)
      return unless session.same?(context.session)
      file = take_destination(session, id, path)
      # Install a complete file without replacing a concurrent writer.
      File.link(temp, file)
      begin
        session.add_asset(id, "sound", path)
        @take_import = id
      rescue error
        File.delete?(file)
        raise error
      end
    end

    private def check_take_import
      id = @take_import || return
      session = context.session || return
      return if session.refreshing?
      @take_import = nil
      @seen = nil
      unless (entry = session.database.entry?(id)) && entry.kind == "sound" && entry.path == "audio/#{@take_name.strip}.wav"
        @notice = "Could not import #{id} · take retained"
        return
      end
      discard_take
      clear_wave
      @clip = entry.reference
      @notice = "Saved #{entry.path}"
    end

    private def record_button(gui)
      if @extract_job
        button(gui, "Cancel extraction", "cancel-extract") { cancel_extract }
      elsif take = @monitor.mixer.take
        button(gui, "End take", "end-take", true) { end_take } if take.active?
      else
        button(gui, "Record mix", "record-mix") { start_take }
      end
    end

    private def recording_status(gui)
      take = @monitor.mixer.take || return
      if take.active?
        gui.label(size: 12, color: PRIMARY) do
          take.frames == 0 ? "Armed · Play to record #{take.input_label}" : "Recording #{take.input_label} · #{take.duration} / 60 s · Peak #{level_text(take.peak)} dBFS"
        end
      elsif @take_job || @take_import
        gui.label("Saving #{@take_name}.wav…", size: 12, color: MUTED)
      else
        take_actions(gui, take)
      end
    end

    private def cycle_fade(attack)
      take = @monitor.mixer.take || return
      value = attack ? take.fade_in_ms : take.fade_out_ms
      set_fade(attack, FADE_TIMES.find { |duration| duration > value } || 0)
    end

    private def set_fade(attack, ms)
      edit_take do |take|
        take.fades(attack ? ms : take.fade_in_ms, attack ? take.fade_out_ms : ms)
      end
    end

    private def clear_fade_menus
      @fade_menus.each { |menu| menu.kill! unless menu.dead? }
      @fade_menus.clear
    end

    private def fade_menu(gui, attack, value)
      title = attack ? "Fade in" : "Fade out"
      key = attack ? "in" : "out"
      label = value == 0 ? "Off" : "#{value} ms"
      anchor = gui.button("#{title} · #{label} ▾", U::Semantics.new(:combo_box, title, test_id: "sound-fade-#{key}"),
        size: 12, padding: 5, shrink: 0)
      actions = FADE_TIMES.map do |duration|
        option = duration == 0 ? "Off" : "#{duration} ms"
        U::MenuAction.new(U::Label.new(option, context.font, 12_f32), -> { set_fade(attack, duration); nil })
      end
      @fade_menus << U::Widgets.dropdown_menu(context.workspace.view.entity, anchor, actions, width: 118_f32)
    end

    private def take_actions(gui, take)
      gui.row(align: :center, gap: 7, shrink: 0, wrap: true) do
        title = take.origin ? "Clip copy" : (take.full? ? "Take · 60 s limit reached" : "Take")
        title = "#{title} · #{take.input_label}" if take.bus
        gui.label(title, size: 12, color: PRIMARY)
        gui.label("#{take.duration} s  ·  Peak #{level_text(take.peak)} dBFS", size: 11, color: take.peak > 1 ? PRIMARY : MUTED)
        button(gui, "Trim silence", "trim-take", take.trim?) { edit_take(&.toggle_trim) }
        button(gui, "Normalize −1 dB", "normalize-take", take.normalize?) { edit_take(&.toggle_normalize) }
        button(gui, "Reverse", "reverse-take", take.reversed?) { edit_take(&.toggle_reverse) }
        fade_menu(gui, true, take.fade_in_ms)
        fade_menu(gui, false, take.fade_out_ms)
        button(gui, "Preview", "preview-take") { preview_take }
        gui.spacer
        field = U::TextField.new(@take_name, context.font, 12_f32)
        item = gui.add(U::Widgets.text_field(field), U::Semantics.new(:text_field, "Take name", test_id: "sound-take-name"),
          width: 165, height: 28, padding: 5, shrink: 0)
        item[U::Interactive].state.on(:blur) { |_| @take_name = field.buffer.text }
        button(gui, "Save WAV", "save-take", true) { @take_name = field.buffer.text; export_take }
        button(gui, "Discard", "discard-take") { discard_take }
      end
    end
  end
end
