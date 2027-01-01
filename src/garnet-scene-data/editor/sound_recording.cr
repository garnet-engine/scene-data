require "./sound_patch_render"
require "./sound_take_analysis"
require "./sound_stems"
require "./sound_take_editor"

module Garnet::Editor
  class SoundMode
    private FADE_TIMES = {0, 5, 10, 25, 50, 100, 250, 500, 1000, 2000, 5000}

    @fade_menus = [] of Entity
    @extract_job : Job?
    @take_job : Job?
    private record TakeImport, files : Array(NamedTuple(id: String, path: String)), pin : String, keep : Bool
    @take_import : TakeImport?
    @take_name = ""

    private def setup_recording
      commands = context.commands
      setup_patch_render(commands)
      setup_stems(commands)
      setup_take_editor(commands)
      setup_take_analysis(commands)
      commands.register("sound.record_mix", "Record audition master", category: "Sound", mode: "sound",
        enabled: -> { can_record_mix? }) { start_take }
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
        enabled: -> { editable_take? }) { trim_takes }
      commands.register("sound.normalize_take", "Toggle peak normalization", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { normalize_takes }
      commands.register("sound.save_take", "Save take as WAV", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { export_take }
      commands.register("sound.save_sum", "Save combined stems as a WAV copy", category: "Sound", mode: "sound",
        enabled: -> { can_save_sum? }) { export_take(copy: true) }
      commands.register("sound.save_take_range", "Save selected take range as a WAV copy", category: "Sound", mode: "sound",
        enabled: -> { editable_take? && !!@take_region }) { export_take(copy: true, region: @take_region) }
      commands.register("sound.discard_take", "Discard take", category: "Sound", mode: "sound",
        enabled: -> { editable_take? }) { discard_take }
    end

    private def recording_snapshot
      @monitor.mixer.take.try do |take|
        take.snapshot.merge(take_editor_state).merge(take_analysis_state).merge({stems: multitrack? ? stem_snapshots : nil, selected_stem: @stem_index, previewing: @monitor.previewing_take?, name: @take_name, job: @take_job.try(&.id), importing: @take_import.try(&.pin)})
      end
    end

    private def take_available?
      !@monitor.mixer.take && !@extract_job && !@patch_render_job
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
      raise ArgumentError.new("Select up to #{SoundTake::MINUTES} minutes to edit") if region.limit - region.first > SoundTake::LIMIT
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

    def preview_take(*, output = true, region : Audio::StreamRegion? = nil, kind : TakePreview::Kind = :once)
      return unless editable_take?
      cancel_stream_scan
      @notice = ""
      @monitor.preview_take(@stem_index, region, kind: kind, sum: @stem_sum ? sum_indices : nil)
      @monitor.listen if output
    rescue error
      problem(error)
    end

    private def can_record_mix?
      take_available? && !@monitor.dry_preview?
    end

    private def can_record_bus?
      can_record_mix? && current.try(&.kind) == "mixer" && @route != "master" && @monitor.buses.has_key?(@route)
    end

    private def start_take(bus : String? = nil, *, pre_fader = false)
      return unless can_record_mix?
      return if bus && !can_record_bus?
      prefix = bus ? "stem_#{bus.gsub(/[^a-zA-Z0-9_-]/, "_")}" : "mix"
      @take_name = "#{prefix}_#{Time.utc.to_unix_ms}"
      @monitor.take = SoundTake.new(bus: bus, pre_fader: pre_fader)
      @notice = ""
      @seen = nil
    end

    private def end_take
      @monitor.finish_take(disarm: true)
      @seen = nil
    end

    private def editable_take?
      !!(@monitor.mixer.take.try { |take| !take.active? && !take.finishing? } && !@analysis_job && !@take_job && !@take_import)
    end

    private def edit_take(&)
      return unless editable_take?
      @monitor.stop if @monitor.previewing_take?
      before = take_history_entry
      @monitor.mixer.takes.each { |track| yield track }
      finish_take_edit(before)
      @seen = nil
    end

    def close_takes
      @monitor.stop(disarm: true)
      @monitor.mixer.takes.each(&.release)
      @monitor.take = nil
    end

    private def discard_take
      return unless editable_take?
      @monitor.stop if @monitor.previewing_take?
      @monitor.mixer.takes.each(&.release)
      clear_take_analysis
      @sum_excluded.clear
      @take_tool = nil
      @take_undo.clear
      @take_redo.clear
      @take_region = nil
      @take_view = nil
      @seen = nil
      @stem_index = 0
      @monitor.take = nil
      @notice = ""
    end

    private def can_save_sum?
      editable_take? && !!@stem_sum.try(&.clipped_frames.zero?)
    end

    private def take_file(name)
      {id: "sound.#{name}", path: "audio/#{name}.wav"}
    end

    private def copy_file(region)
      name = if @stem_sum
               "#{@take_name.strip}_sum"
             else
               File.basename(take_files[@stem_index][:path], ".wav")
             end
      name += "_#{region.first}-#{region.limit}" if region
      take_file(name)
    end

    private def export_take(*, copy = false, region : Audio::StreamRegion? = nil)
      return unless editable_take?
      return if copy && !region && !can_save_sum?
      session = context.session || return
      name = @take_name.strip
      raise ArgumentError.new("Use letters, numbers, _ or - for the take name") unless name.matches?(/\A[a-zA-Z0-9_-]+\z/)
      files = copy ? [copy_file(region)] : take_files
      plan = TakeImport.new(files, files[copy ? 0 : @stem_index][:id], copy)
      streams = if copy
                  [@monitor.take_source(@stem_index, region, @stem_sum ? sum_indices : nil)]
                else
                  @monitor.mixer.takes.map(&.source)
                end
      save_streams(session, plan, streams)
    rescue error
      problem(error)
    end

    private def save_streams(session, plan, streams)
      files = plan.files
      paths = files.map { |file| take_destination(session, file[:id], file[:path]) }
      dir = File.dirname(paths.first)
      Dir.mkdir_p(dir)
      job = context.jobs.submit("Save take · #{plan.pin}", category: "audio") do |progress|
        write_takes(streams, dir, progress)
      end
      @take_job = job
      @seen = nil
      job.on_success do |temps|
        publish_takes(session, plan, temps) unless job.cancel_requested?
      rescue error
        problem(error)
      ensure
        temps.each { |temp| File.delete?(temp) }
      end
      job.on_failure { |error| problem(error) }
      job.on_finish do
        streams.clear
        @take_job = nil
        @seen = nil
      end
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

    private def write_take(take, dir, progress, index, total)
      temp = File.tempfile(".garnet-take-", ".tmp", dir: dir)
      begin
        take.encode(temp, progress, index, total)
        temp.close
        temp.path
      rescue error
        temp.close unless temp.closed?
        File.delete?(temp.path)
        raise error
      end
    end

    private def write_takes(streams, dir, progress)
      temps = [] of String
      begin
        streams.each_with_index { |stream, index| temps << write_take(stream, dir, progress, index, streams.size) }
        temps
      rescue error
        temps.each { |temp| File.delete?(temp) }
        raise error
      end
    end

    private def publish_takes(session, plan, temps)
      return unless session.same?(context.session)
      files = plan.files
      # Recheck after encoding, then install without replacing concurrent writers.
      destinations = files.map { |file| take_destination(session, file[:id], file[:path]) }
      installed = [] of String
      begin
        destinations.each_with_index do |file, index|
          File.link(temps[index], file)
          installed << file
        end
        session.add_assets(files.map { |file| {file[:id], "sound", file[:path]} })
        @take_import = plan
      rescue error
        installed.each { |path| File.delete?(path) }
        raise error
      end
    end

    private def check_take_import
      plan = @take_import || return
      session = context.session || return
      return if session.refreshing?
      @take_import = nil
      @seen = nil
      files = plan.files
      files.each do |file|
        entry = session.database.entry?(file[:id])
        unless entry && entry.kind == "sound" && entry.path == file[:path]
          @notice = "Could not import #{file[:id]} · take retained"
          return
        end
      end
      discard_take unless plan.keep
      clear_wave
      @clip = plan.pin
      @notice = files.size == 1 ? "Saved #{files.first[:path]}" : "Saved #{files.size} stems"
    end

    private def record_button(gui)
      if job = @patch_render_job
        button(gui, "Cancel render", "cancel-patch-render") { job.cancel }
      elsif @extract_job
        button(gui, "Cancel extraction", "cancel-extract") { cancel_extract }
      elsif take = @monitor.mixer.take
        button(gui, "End take", "end-take", true) { end_take } if take.active?
      elsif @monitor.dry_preview?
        gui.label("Dry preview", size: 11, color: SIGNAL)
      elsif @armed_buses.empty?
        button(gui, "Record mix", "record-mix") { start_take }
      else
        button(gui, "Record armed (#{@armed_buses.size})", "record-stems", true) { record_stems }
        button(gui, "Disarm all", "clear-arms") { clear_arms }
      end
    end

    private def capture_label(take)
      tracks = @monitor.mixer.takes
      label = multitrack? ? "#{tracks.size} stems" : take.input_label
      return "Armed · Play to record #{label}" if take.frames == 0
      String.build do |text|
        text << "Recording #{label} · #{take.duration} / #{SoundTake::MINUTES} min · Peak #{level_text(tracks.max_of(&.peak))} dBFS"
        if (writer = take.writer) && (pending = writer.pending) * 2 >= writer.capacity
          text << " · Write buffer #{pending * 100 // writer.capacity}% full"
        end
        if (missed = take.underrun_frames) && missed > 0
          text << " · Playback underrun #{missed} frames"
        end
      end
    end

    private def recording_status(gui)
      if rendering = @patch_render_job
        gui.label(size: 12, color: MUTED) { "Rendering patch · #{(rendering.fraction * 100).to_i}%" }
        return
      end
      take = @monitor.mixer.take || return
      if take.active?
        gui.label(size: 12, color: PRIMARY) { capture_label(take) }
      elsif take.finishing?
        gui.label("Finishing recording…", size: 12, color: MUTED)
      elsif job = @analysis_job
        gui.row(align: :center, gap: 7, shrink: 0) do
          gui.label(size: 12, color: MUTED) { "Measuring take · #{(job.fraction * 100).to_i}%" }
          button(gui, "Cancel", "cancel-measurement") { job.cancel }
        end
      elsif @take_job || @take_import
        gui.label("Saving #{@take_name}…", size: 12, color: MUTED)
      else
        recording_warnings(gui, take)
        take_actions(gui, take)
      end
    end

    private def recording_warnings(gui, take)
      if error = take.storage_error
        gui.label("Recording stopped · Kept #{take.duration} s on all tracks · #{error}", size: 12, color: PRIMARY)
      elsif take.full? && !take.origin && multitrack?
        gui.label("Recording stopped at #{SoundTake::MINUTES} minutes", size: 12, color: PRIMARY)
      end
      if (missed = take.underrun_frames) && missed > 0
        gui.label("Playback underrun · #{missed} frames · Check the take with Preview", size: 12, color: PRIMARY)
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

    private def take_edits(gui, take)
      title = if take.origin
                "Clip copy"
              elsif take.asset
                if start = take.patch_first
                  "Patch · frames #{start}–#{start + take.frames - 1}"
                else
                  "Rendered patch"
                end
              elsif take.full?
                "Take · #{SoundTake::MINUTES} min limit reached"
              else
                "Take"
              end
      unless multitrack?
        title = "#{title} · #{take.input_label}" if take.bus
        gui.label(title, size: 12, color: PRIMARY)
        gui.label("Original peak #{level_text(take.peak)} dBFS", size: 11, color: take.peak > 1 ? PRIMARY : MUTED)
      end
      gui.label("#{take.duration} s", size: 11, color: MUTED)
      button(gui, "Measure", "measure-take") { measure_take } unless @take_reports
      button(gui, "Trim silence", "trim-take", take.trim?) { trim_takes }
      button(gui, "Normalize −1 dB", "normalize-take", take.normalize?) { normalize_takes }
      button(gui, "Reverse", "reverse-take", take.reversed?) { edit_take(&.toggle_reverse) }
      fade_menu(gui, true, take.fade_in_ms)
      fade_menu(gui, false, take.fade_out_ms)
      button(gui, "Preview", "preview-take") { preview_take } unless multitrack?
    end

    private def take_actions(gui, take)
      stem_selector(gui) if multitrack?
      take_timeline(gui, @monitor.mixer.takes[@stem_index])
      take_analysis_controls(gui, take)
      gui.row(align: :center, gap: 7, shrink: 0, wrap: true) do
        take_edits(gui, take)
        gui.spacer
        if take.asset && !take.origin && !context.session.try(&.saved?)
          gui.label("Save project edits before importing WAV", size: 11, color: MUTED)
        end
        gui.label("File prefix", size: 11, color: MUTED) if multitrack?
        field = U::TextField.new(@take_name, context.font, 12_f32)
        item = gui.add(U::Widgets.text_field(field), U::Semantics.new(:text_field, "Take name", test_id: "sound-take-name"),
          width: 165, height: 28, padding: 5, shrink: 0)
        item[U::Interactive].state.on(:blur) { |_| @take_name = field.buffer.text }
        if can_save_sum?
          button(gui, "Save sum WAV", "save-sum", true) { @take_name = field.buffer.text; export_take(copy: true) }
        end
        if region = @take_region
          button(gui, "Save range WAV", "save-take-range") { @take_name = field.buffer.text; export_take(copy: true, region: region) }
        end
        button(gui, multitrack? ? "Save all WAVs" : "Save WAV", "save-take", !@stem_sum) { @take_name = field.buffer.text; export_take }
        button(gui, "Discard", "discard-take") { discard_take }
      end
    end
  end
end
