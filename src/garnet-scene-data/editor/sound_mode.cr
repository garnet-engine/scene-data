require "./sound_monitor"
require "./sound_wave"

module Garnet::Editor
  @[Mode(id: "sound", title: "Sound", order: 21)]
  class SoundMode < EditorMode
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias Entry = Content::AssetDatabase::Entry
    private alias D = Garnet::SceneData

    private class PlaybackScope < U::Scope
      def initialize(@active : Proc(Bool))
        super()
      end

      protected def needs_frame? : Bool
        !closed? && @active.call
      end
    end

    getter monitor = SoundMonitor.new
    getter reference : String?
    getter selected : String?
    getter clip : String?
    getter mix : String?
    @pending : String?
    @finishing_take = false
    @seen : UInt64?
    @catalog_stamp : UInt64?
    @wave : SoundWave?
    @detail : SoundWave?
    @wave_job : Job?
    @region : Audio::StreamRegion?
    @mix_stamp : UInt64?
    @document_stamp : UInt64?
    @query = ""
    @route = "master"
    @notice = ""
    @root : Entity?
    @loaded = {} of String => Audio::Sound
    private PANELS = [:library, :studio, :inspector]
    @library = U::Widgets.scroll_view(L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 0_f32, min_width: 0_f32, gap: 5_f32, padding: 9_f32))
    @studio = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, grow: 1_f32, basis: 0_f32, min_height: 0_f32, min_width: 0_f32)))
    @studio_scroll : Entity?

    private def studio_scroll
      @studio_scroll ||= begin
        @studio.children.to_a.each(&.kill!)
        @patch_editor = nil
        panel = U::Widgets.scroll_view(L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 0_f32, min_width: 0_f32, gap: 8_f32, padding: 12_f32))
        @studio << panel
        panel
      end
    end

    @inspector = U::Widgets.scroll_view(L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 0_f32, min_width: 0_f32, gap: 7_f32, padding: 10_f32))
    @transport = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 8_f32, gap: 4_f32, shrink: 0_f32)))
    @docks : U::DockLayout?
    @pending_layout : JSON::Any?
    @switch = ""
    @draft_pattern = Audio::BankPattern.new
    @saved_pattern : Audio::BankPattern?
    @pattern_key : Tuple(String?, String?)?
    @show_pattern = false
    @pattern_intensity = 0.0
    @name = ""

    def setup : Nil
      (SoundDocuments::KINDS + ["sound"]).each do |kind|
        context.contributions.open_with(kind, "Open in Sound") do |ref|
          context.switch_mode("sound") if open_asset(ref)
        end
      end
      setup_sound_scene
      setup_analyzer
      setup_racks
      setup_recording
      setup_accents
      setup_section_wave
      setup_patch_regions
      commands = context.commands
      setup_patch_scope(commands)
      commands.register("sound.patch_route", "Insert a router on a connected trigger input", category: "Sound", mode: "sound",
        enabled: -> { !!@footprint.try(&.route_inputs.has_key?(@selected)) }) { toggle_patch_route }
      commands.register("sound.patch_expose", "Expose a patch input as a parameter or trigger", category: "Sound", mode: "sound",
        enabled: -> { !!@footprint.try(&.free_inputs.has_key?(@selected)) }) { toggle_patch_input }
      commands.register("sound.patch_map", "Map an existing parameter to a patch input", category: "Sound", mode: "sound",
        enabled: -> { can_map_input? }) { toggle_patch_input(mapping: true) }
      commands.register("sound.patch_add", "Add sound patch node", category: "Sound", mode: "sound") { @patch_editor.try(&.open_search) }
      commands.register("sound.patch_adsr", "Convert selected envelope to ADSR with a release trigger", category: "Sound", mode: "sound") { add_note_off(convert: true) }
      commands.register("sound.patch_trigger", "Fire selected patch trigger", category: "Sound", mode: "sound") { fire_patch_trigger(@selected) }
      commands.register("sound.patch_refresh", "Refresh selected subpatch from source", category: "Sound", mode: "sound") { refresh_subpatch }
      commands.register("sound.patch_profile", "Toggle sound patch profiler", category: "Sound", mode: "sound") { toggle_patch_profile }
      commands.register("sound.patch_reset_profile", "Reset sound patch measurements", category: "Sound", mode: "sound") { reset_patch_profile }
      commands.register("sound.patch_auto", "Auto-load short patch clips and stream longer clips", category: "Sound", mode: "sound") { clip_loading("soundpatch", false) }
      commands.register("sound.patch_stream", "Stream all patch clips during audition", category: "Sound", mode: "sound") { clip_loading("soundpatch", true) }
      commands.register("sound.patch_fit", "Frame sound patch", category: "Sound", mode: "sound") { @patch_editor.try(&.frame_all) }
      commands.register("sound.play", "Audition selection", category: "Sound", mode: "sound") { audition }
      commands.register("sound.waveform", "Analyze pinned clip", category: "Sound", mode: "sound") { selected_clip.try { |entry| waveform(entry) } }
      commands.register("sound.zoom_region", "Zoom to audition region", category: "Sound", mode: "sound") { zoom_region }
      commands.register("sound.show_clip", "Show entire waveform", category: "Sound", mode: "sound") { show_clip }
      commands.register("sound.clear_region", "Clear audition region", category: "Sound", mode: "sound") { clear_region }
      commands.register("sound.layer_pcm", "Layer full clip as PCM on selected bus", category: "Sound", mode: "sound") { layer(pcm: true) }
      commands.register("sound.layer", "Layer clip on selected bus", category: "Sound", mode: "sound") { layer }
      commands.register("sound.zones", "Show acoustic zones", category: "Sound", mode: "sound") { mix_page(:zones) if current.try(&.kind) == "mixer" }
      commands.register("sound.zone_center", "Audition selected zone center", category: "Sound", mode: "sound") { hear_zone_center }
      commands.register("sound.duplicate_snapshot", "Duplicate selected mixer snapshot", category: "Sound", mode: "sound",
        enabled: -> { editing_snapshot? }) { duplicate_selected_snapshot }
      commands.register("sound.next_snapshot", "Edit next mixer snapshot", category: "Sound", mode: "sound",
        enabled: -> { rack_editable? && !@monitor.config.snapshots.empty? }) { next_snapshot }
      commands.register("sound.mix_automation", "Show mixer automation and snapshot blends", category: "Sound", mode: "sound",
        enabled: -> { current.try(&.kind) == "mixer" }) { mix_page(:automation) }
      commands.register("sound.preview_blend", "Replay snapshot blend", category: "Sound", mode: "sound",
        enabled: -> { current.try(&.kind) == "mixer" && !!@blend }) { replay_blend }
      commands.register("sound.reset_mix", "Reset mix audition", category: "Sound", mode: "sound") { reset_mix }
      commands.register("sound.transitions", "Show music transitions", category: "Sound", mode: "sound") do
        music_page(:transitions) if current.try(&.kind) == "music"
      end
      commands.register("sound.playlist", "Show music playlist", category: "Sound", mode: "sound") do
        music_page(:playlist) if current.try(&.kind) == "music"
      end
      commands.register("sound.play_playlist", "Play music playlist", category: "Sound", mode: "sound") { audition_playlist }
      commands.register("sound.cancel_jump", "Cancel playlist jump", category: "Sound", mode: "sound") { @monitor.playlist.try(&.cancel_jump) }
      %w[beat bar end].each do |grid|
        commands.register("sound.queue_#{grid}", "Cue selected section on #{grid}", category: "Sound", mode: "sound") { queue_section(grid) }
      end
      {0, 50, 100}.each do |percent|
        commands.register("sound.intensity_#{percent}", "Audition pattern at #{percent}% intensity", category: "Sound", mode: "sound") do
          if @draft_pattern.dynamics
            preview_intensity(percent / 100.0)
            @show_pattern = true
            @seen = nil
          end
        end
      end
      setup_voice_policies
      setup_bank_selection
      commands.register("sound.apply_pattern", "Apply timing to variation group", category: "Sound", mode: "sound") { apply_pattern }
      commands.register("sound.reset_pattern", "Revert audition timing", category: "Sound", mode: "sound") { revert_pattern }
      commands.register("sound.bank_auto", "Auto-load short variations and stream longer clips", category: "Sound", mode: "sound") { clip_loading("sfxbank", false) }
      commands.register("sound.bank_stream", "Stream all variations during audition", category: "Sound", mode: "sound") { clip_loading("sfxbank", true) }
      commands.register("sound.repeat", "Run variation pattern", category: "Sound", mode: "sound") { audition(pattern: true) }
      commands.register("sound.stop", "Stop audition", category: "Sound", mode: "sound") { stop(disarm: true) }
      commands.register("sound.loop", "Toggle clip loop", category: "Sound", mode: "sound") { toggle_loop }
      commands.register("sound.next", "Select next bus, group, state, section, node or emitter", category: "Sound", mode: "sound") { select_next }
      commands.register("sound.mute", "Mute audition bus", category: "Sound", mode: "sound") { mute(@route) }
      commands.register("sound.toggle_trim_bus", "Add or remove selected strip from linked trim", category: "Sound", mode: "sound",
        enabled: -> { rack_editable? }) { toggle_trim_bus(@route) }
      commands.register("sound.clear_trim", "Clear linked trim selection", category: "Sound", mode: "sound",
        enabled: -> { rack_editable? && !@trim_buses.empty? }) { clear_trim }
      commands.register("sound.group_buses", "Group selected bus with siblings", category: "Sound", mode: "sound",
        enabled: -> { rack_editable? && @route != "master" }) { start_bus_group }
      commands.register("sound.solo", "Solo only this bus or release it", category: "Sound", mode: "sound") { solo(@route) }
      commands.register("sound.toggle_solo", "Add or remove this bus from solo", category: "Sound", mode: "sound") { toggle_solo(@route) }
      commands.register("sound.clear_solos", "Clear mixer solos", category: "Sound", mode: "sound",
        enabled: -> { !@monitor.solos.empty? }) { clear_solos }
      SoundDocuments::KINDS.each do |kind|
        commands.register("sound.new_#{kind}", "New #{title(kind)}", category: "Sound", mode: "sound") { create(kind) }
      end
    end

    def view : Entity
      @root ||= begin
        root = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, min_height: 0_f32)))
        scope = PlaybackScope.new(-> { @monitor.playing? || @finishing_take })
        scope.on_frame { |_| @monitor.advance }
        scope.on_close do
          clear_fade_menus
          clear_wave
          stop(disarm: true)
        end
        root << U::Retained.new(scope)
        panels = [U::DockPanel.new(:library, U::Label.new("Sound library", context.font, 14_f32), @library),
                  U::DockPanel.new(:studio, U::Label.new("Studio", context.font, 14_f32), @studio),
                  U::DockPanel.new(:inspector, U::Label.new("Inspector", context.font, 14_f32), @inspector)]
        docks = U::DockLayout.new(panels, underlined_tabs: true)
        left, center, right = PANELS.map { |id| U::DockStackState.new([id], id) }
        docks.restore(U::DockSplitState.new(left, U::DockSplitState.new(center, right, 0.68_f32), 0.21_f32))
        @docks = docks
        @pending_layout.try { |layout| restore_layout_state(layout) }
        root << docks.entity
        root << @transport
        root
      end
    end

    def layout_state : JSON::Any?
      @docks.try { |docks| context.workspace.dock_json(docks.snapshot) } || @pending_layout
    end

    def layout_signature : UInt64
      @docks.try(&.layout_signature) || 0_u64
    end

    def restore_layout_state(state : JSON::Any) : Nil
      if docks = @docks
        docks.restore(context.workspace.read_dock(state, ids: PANELS))
        @pending_layout = nil
      else
        @pending_layout = state
      end
    rescue error
      context.report(error)
    end

    def deactivated : Nil
      @capturing_hits.try(&.cancel)
      @captured_hits = nil
      clear_fade_menus
      @monitor.analyze(nil)
      @zone_stage.try(&.cancel)
      close_scene_audition
      stop(disarm: true)
      clear_wave
      clear_clips
      reset_mix
    end

    def activated : Nil
      @catalog_stamp = nil
      @seen = nil
    end

    private def current : EditableFile?
      ref = @reference || return
      context.session.try(&.open_document?(ref))
    end

    private def mix_file
      ref = @mix || return
      context.session.try(&.open_document?(ref))
    end

    private def entries(kind)
      context.assets.try(&.entries(kind)) || [] of Entry
    end

    private def title(kind)
      case kind
      when "falloff"    then "Distance profile"
      when "soundpatch" then "Sound patch"
      when "mixer"      then "Mixer"
      when "music"      then "Adaptive music"
      when "sfxbank"    then "Variation bank"
      else                   "Clips"
      end
    end

    def open_asset(ref : String) : Bool
      session = context.session || return false
      entry = session.database.entry?(ref) || return false
      return false unless entry.kind == "sound" || SoundDocuments::KINDS.includes?(entry.kind)
      file = session.document(entry.reference) unless entry.kind == "sound"
      @capturing_hits.try(&.cancel)
      close_scene_audition
      stop(keep_profile: false)
      park_patch_drafts
      @document_stamp = nil
      @footprint = nil
      clear_clips
      @monitor.clear_history
      reset_mix
      clear_wave
      @selected = nil
      @render_choice = nil
      @render_library = false
      @last_play = nil
      @switch = ""
      restore_source
      @zone_stage = nil
      @mix_page = :channels
      @show_presets = false
      @zone_name = nil
      @zone_point = Audio::Position.new(0, 0, 0)
      @show_patch_profile = false
      @exposing_node = nil
      @routing_node = nil
      @patch_scope = nil
      @curve_snapshot = nil
      @curve_target = nil
      @music_page = :stems
      @section_index = 0
      @section_snap = "free"
      @transition_source = "*"
      @all_targets = false
      @reference = entry.reference
      @stream_all = false
      open_patch_drafts(file)
      sync_distance(file)
      select_mix(entry.reference) if entry.kind == "mixer"
      @clip = entry.reference if entry.kind == "sound"
      @selected = file && file.kind == "music" ? Audio::AdaptiveMusic.from_json(file.document.tree).initial_state : choices(file).first?
      sync_pattern(file)
      @seen = nil
      true
    rescue ex
      problem(ex)
      false
    end

    private def choices(file)
      return [] of String unless file
      data = file.document.tree
      case file.kind
      when "mixer"      then ["master"] + Audio::MixerConfig.from_json(data).buses.map(&.name)
      when "falloff"    then ["distance"]
      when "soundpatch" then data["nodes"].as_h.keys
      when "music"      then data["states"].as_h.keys
      else                   data["groups"]?.try(&.as_h.keys) || [] of String
      end
    end

    private def select_next
      return next_scene_loop if @scene_audition
      return next_zone if @mix_page == :zones
      if @music_page == :playlist
        list = current.try(&.document.tree["playlist"]?) || return
        count = list["sections"].as_a.size
        choose_section((@section_index + 1) % count)
        return
      end
      ids = choices(current)
      return if ids.empty?
      choose_item(ids[((ids.index(@selected) || -1) + 1) % ids.size])
    end

    def choose_item(id : String)
      cancel_stream_scan if current.try(&.kind) == "sfxbank"
      @monitor.stop if @monitor.repeating?
      @group_members.clear
      @selected = id
      sync_patch_scope
      @patch_editor.try(&.select_items([id])) if current.try(&.kind) == "soundpatch"
      sync_pattern(current)
      @route = id if current.try(&.kind) == "mixer"
      @switch = ""
      @seen = nil
    end

    private def choose_defaults
      session = context.session || return
      if pending = @pending
        return if session.refreshing?
        @pending = nil
        @notice = "" if open_asset(pending)
      end
      catalog = {session.database.object_id, session.database.revision}.hash
      return if catalog == @catalog_stamp
      @catalog_stamp = catalog
      @measured_streams.clear
      clear_clips
      clear_wave
      @clip = entries("sound").first?.try(&.reference) unless @clip.try { |id| session.database.entry?(id) }
      choose_mix(session)
      return if @reference.try { |id| session.database.entry?(id) }
      @reference = nil
      first = (SoundDocuments::KINDS + ["sound"]).each.compact_map { |kind| entries(kind).first? }.first?
      open_asset(first.reference) if first
    end

    # A bus name belongs to its mixer. Never start an armed recording on
    # an identically named strip from another file.
    private def select_mix(reference)
      return if reference == @mix
      @monitor.finish_take(disarm: true) if @monitor.mixer.takes.any?(&.bus)
      @armed_buses.clear
      clear_trim
      clear_solos unless @monitor.solos.empty?
      open_snapshot(nil)
      @mix = reference
      @mix_stamp = nil
    end

    private def choose_mix(session)
      if @mix && !session.database.entry?(@mix.to_s)
        select_mix(nil)
      end
      if !@mix && (first_mix = entries("mixer").first?)
        select_mix(session.document(first_mix.reference).reference)
      end
    rescue ex
      problem(ex)
    end

    private def sync_mixer_document
      mixer = mix_file
      stamp = {mixer.try(&.reference), mixer.try(&.document.revision), mixer.try(&.document.object_id)}.hash
      if stamp != @mix_stamp
        tree = mixer.try(&.document.tree)
        config = tree ? Audio::MixerConfig.from_json(tree) : Audio::MixerConfig.new
        sync_mix(config)
        @snapshot_links = tree ? SnapshotLinks.index(tree) : {} of String => Array(Array(String))
        @snapshot_replacement = nil
        open_snapshot(nil) unless config.snapshots.has_key?(@curve_snapshot)
        @mix_stamp = stamp
      end
    end

    def refresh : Nil
      check_take_import
      choose_defaults
      file = current
      sync_mixer_document
      revision = {@reference, file.try(&.document.object_id), file.try(&.document.revision), context.assets.try(&.revision)}.hash
      if @document_stamp != revision
        @group_members.clear
        reset_audition(file)
        sync_distance(file)
        ids = choices(file)
        @selected = ids.first? unless ids.includes?(@selected)
        @route = @selected || "master" if file.try(&.kind) == "mixer"
        sync_pattern(file)
        @document_stamp = revision
      end
      sync_scene_audition if @scene_audition
      sync_zones if @mix_page == :zones
      sync_patch_selection if file.try(&.kind) == "soundpatch"
      sync_patch_scope
      @finishing_take = !!@monitor.mixer.take.try(&.finishing?)
      scope_live = !!@monitor.monitored_patch.try(&.probe)
      key = {scope_live, !!@patch_window, @finishing_take, armed_take?, !!@monitor.patch_preview, @monitor.dry_preview?, @last_play.try(&.ready?), revision, @mix_stamp, file.try(&.dirty?), @clip, @selected, @notice, @query, @route, @monitor.mixer.take.try(&.active?)}.hash
      return if @seen == key
      @seen = key
      rebuild(file)
    rescue ex
      problem(ex)
    end

    # The comparison excludes only controls the live mixer can update in place.
    private def rack_shape(rack)
      rack.map do |effect|
        params = effect.params.dup
        effect.each_control { |name, _, _, _| params.delete(name) }
        effect.copy_with(params: params)
      end
    end

    private def mix_shape(config)
      buses = config.buses.map do |bus|
        routes = bus.sends.map(&.copy_with(gain: 0_f32))
        bus.copy_with(gain: 0_f32, clip_priority: 0, sends: routes, effects: rack_shape(bus.effects))
      end
      {rack_shape(config.master_effects), buses}
    end

    private def sync_mix(config)
      @zone_player = nil
      clear_blend
      previous = @monitor.config
      # A fader or snapshot is live. Structural edits rebuild the DSP graph.
      if mix_shape(previous) == mix_shape(config)
        @monitor.balance(config)
      else
        fresh = SoundMonitor.new(config)
        fresh.place(@monitor.x, @monitor.y, @monitor.range, @monitor.obstruction, @monitor.falloff)
        fresh.toggle_loop if @monitor.looping?
        @monitor.muted.each { |name| fresh.mute(name) if fresh.buses.has_key?(name) }
        fresh.solos = @monitor.solos.select { |name| fresh.buses.has_key?(name) }
        cancel_stream_scan
        if probe = @monitor.analyzer
          fresh.analyze(fresh.buses.has_key?(probe.bus) ? probe.bus : "master", post_fader: probe.post_fader?)
        end
        @monitor.close
        fresh.takes = @monitor.mixer.takes
        @armed_buses.reject! { |name, _| !fresh.buses.has_key?(name) }
        if @monitor.mixer.take && !fresh.mixer.take
          @notice = "Recording cancelled · bus removed"
        end
        @trim_buses.reject! { |name| !fresh.buses.has_key?(name) }
        @trim_snapshots = false if @trim_buses.empty?
        @monitor = fresh
        @route = "master" unless fresh.buses.has_key?(@route)
      end
      @scene_audition.try(&.reset_environment(@monitor))
    end

    private def problem(error)
      @notice = error.message || "Sound operation failed"
      context.report(error)
    end

    private def edit(operation)
      file = current || return
      file.document.apply_json([JSON.parse(operation.to_json)])
      @notice = ""
      @seen = nil
    rescue ex
      @monitor.balance
      problem(ex)
    end

    private def create(kind)
      session = context.session || return
      raise ArgumentError.new("Wait for import to finish") if session.refreshing? || @pending
      name = @name.strip.presence || kind
      raise ArgumentError.new("Use letters, numbers, _ or - for the asset name") unless name.matches?(/\A[a-zA-Z0-9_-]+\z/)
      opts = {} of String => JSON::Any
      if kind == "music"
        entry = selected_clip || raise ArgumentError.new("Select a clip for the first stem")
        opts["sound"] = JSON::Any.new(Path[entry.path].relative_to(Path["audio"]).to_posix.to_s)
      end
      id = "#{kind}.#{name}"
      raise ArgumentError.new("Choose another name for #{id}") if session.database.entry?(id)
      session.create_document(id, kind, "audio/#{name}.#{kind}.json", opts)
      @pending = id
      @name = ""
      @notice = "Importing #{name}…"
    rescue ex
      problem(ex)
    end

    def history(undo : Bool) : Bool
      if file = current
        undo ? file.document.undo : file.document.redo
      end
      true
    end

    def history_state : {Bool, Bool}?
      doc = current.try(&.document)
      {doc.try(&.can_undo?) || false, doc.try(&.can_redo?) || false}
    end

    def history_document : String?
      current.try(&.reference)
    end

    def save : Bool
      if file = current
        file.save
        @notice = "Saved #{File.basename(file.path)}"
      end
      true
    rescue ex
      problem(ex)
      true
    end

    private def live_controls
      state = @monitor.config.capture_snapshot("Audition")
      state.inserts.each_key do |key|
        insert = @monitor.mixer.effects(@monitor.buses[key.bus])[key.index]
        state.inserts[key] = insert.control_value(key.param)
      end
      @monitor.buses.each do |name, bus|
        state.bus_gains[name] = @monitor.mixer.gain(bus)
        @monitor.mixer.sends(bus).each do |route|
          target = @monitor.buses.key_for(route.to_bus)
          state.sends[Audio::SendTarget.new(name, target)] = route.gain
        end
      end
      state.to_json_any
    end

    private def clip_snapshot
      {loading: @stream_all ? "stream" : "auto", streams: @clip_streams.keys, preloaded: @loaded.keys}
    end

    private def pattern_snapshot(bank)
      group = selected_bank_group if bank
      triggers = @monitor.events.map do |item|
        {frame: item.frame, group: item.group, clip: item.clip, entry_index: item.entry_index, gain: item.gain, pitch: item.pitch, skipped: item.skipped, voice: item.voice, replaced_voice: item.replaced_voice}
      end
      point = @draft_pattern.at(@pattern_intensity)
      clips = bank ? clip_snapshot : {loading: "auto", streams: [] of String, preloaded: [] of String}
      clips.merge({
        selection_mode: group.try(&.mode.wire_name), avoid_last: group.try(&.avoid_last), repeat_window: group.try(&.repeat_window),
        max_voices: group.try(&.max_voices), voice_policy: group.try(&.voice_policy), voice_release_ms: group.try(&.voice_release_ms),
        measurement_job: bank ? @stream_job.try(&.id) : nil, error: @monitor.run.try(&.error),
        intensity: @pattern_intensity, dynamics: @draft_pattern.dynamics.try(&.to_json_any),
        effective: {interval: point.interval, gain: point.gain, pitch: point.pitch},
        next_frame: @monitor.repeating? ? @monitor.run.try(&.next_frame) : nil,
        repeating: @monitor.repeating?, count: @draft_pattern.count, interval: @draft_pattern.interval, jitter: @draft_pattern.jitter,
        after_clip: @draft_pattern.after_clip, delay: @draft_pattern.delay, fixed_seed: !@draft_pattern.seed.nil?, seed: @draft_pattern.seed,
        saved: @saved_pattern.try(&.to_json_any), running: @monitor.repeating? ? @monitor.run.try(&.pattern.to_json_any) : nil, sample_rate: @monitor.mixer.sample_rate, start_frame: @monitor.history_start,
        attempts: @monitor.attempts, skipped: @monitor.skipped, triggers: triggers,
      })
    end

    def mode_state : JSON::Any
      file = current
      levels = @monitor.buses.keys.to_h do |name|
        meter = @monitor.meter(name)
        bus = @monitor.buses[name]
        {name, {gain: @monitor.mixer.gain(bus), duck_gain: @monitor.mixer.duck_gain(bus),
                peak: [meter.peak_left, meter.peak_right], rms: [meter.rms_left, meter.rms_right],
                dynamics: dynamics_snapshot(bus)}}
      end
      voices = @monitor.tracks.map do |track|
        virtual = @monitor.mixer.active?(track.voice) && @monitor.mixer.virtual?(track.voice)
        {clip: track.name, bus: track.bus, pitch: track.pitch, virtual: virtual}
      end
      kind = file.try(&.kind)
      patch_draft = @drafts.snapshot if kind == "soundpatch"
      patch_clips = clip_snapshot.merge({region: patch_range_snapshot}) if kind == "soundpatch"
      pattern = pattern_snapshot(kind == "sfxbank")
      if kind == "mixer" && (strip = @monitor.config.buses.find { |item| item.name == @route })
        routing = routing_options(strip)
      end
      trim = trim_snapshot if kind == "mixer"
      JSON.parse({document: @reference, kind: file.try(&.kind) || "sound", revision: file.try(&.document.revision),
                  ids: selected_sound_ids, music_page: file.try(&.kind) == "music" ? @music_page.to_s : nil, mixer: @mix, clip: @clip, scene_zones: @scene_zones, audition: {armed_buses: @armed_buses, extract_job: @extract_job.try(&.id), patch_preview: @monitor.patch_preview_snapshot, patch_automation: render_curve_snapshot, patch_view: patch_view_snapshot, patch_draft: patch_draft, patch_hits: @hit_lanes.transform_values(&.snapshot), captured_hits: @captured_hits.try(&.snapshot(capture_destination)), hit_trigger: @hit_trigger, render_presets: render_library_snapshot, patch_render_job: @patch_render_job.try(&.id), last_play: @last_play.try(&.snapshot), recording: recording_snapshot, analyzer: @monitor.analyzer.try(&.snapshot), scene: @scene_audition.try(&.snapshot(@monitor)), acoustics: zone_snapshot, spatial: spatial_snapshot, music_job: file.try(&.kind) == "music" ? @stream_job.try(&.id) : nil, wave_job: @wave_job.try(&.id), waveform: wave_snapshot, section_snap: section_grid ? @section_snap : nil, region: @region.try { |region| {first: region.first, limit: region.limit} }, patch_clips: patch_clips, patch_graph: @footprint.try(&.snapshot), patch_scope: @patch_scope.try(&.snapshot(@monitor.monitored_patch)), patch_profile: @monitor.patch_profile.try(&.snapshot), patch_parameters: @patch_values, patch_triggers: @monitor.patch_triggers, patch_frame: @monitor.patch_source.try(&.frame), playing: @monitor.playing?, music: music_snapshot, accent_cache: accent_cache, playlist: playlist_snapshot, pattern: pattern, parameters: @monitor.parameter_values, blend: @blend.try(&.snapshot),
                                                                                                                                                                             max_real_clips: @monitor.config.max_real_clips, virtual_clips: @monitor.mixer.virtual_voice_count, voices: voices, muted: @monitor.muted.to_a, solo: @monitor.solo, solos: @monitor.solos, solo_paths: @monitor.solo_paths, routing: routing, trim: trim, snapshot_editor: snapshot_editor_state, meters: levels, controls: live_controls, message: @notice.presence || @monitor.message}}.to_json)
    end

    def attachment_sources : Array(AttachmentSource)
      [AttachmentSource.new(:file) { attachment(false) }, AttachmentSource.new(:selection) { attachment(true) }]
    end

    private def clip_attachment
      entry = selected_clip || raise ArgumentError.new("Select a clip first")
      data = {kind: entry.kind, path: entry.path, asset: entry.reference}.to_json
      ModeAttachment.new(File.basename(entry.path), data, target: ModeAttachment.link("sound", [entry.reference]))
    end

    private def attachment(selection)
      if selection && (audition = @scene_audition)
        return scene_attachment(audition)
      end
      file = current || return clip_attachment
      parts = [file.reference]
      data = file.document.tree
      if selection && @mix_page == :zones
        key = @zone_name || raise ArgumentError.new("Select a zone first")
        parts << "zones" << key
        data = data["acoustics"]["zones"][key]
      elsif selection && @music_page == :playlist
        section = playlist_section || raise ArgumentError.new("Select a playlist section")
        parts << "playlist" << section["name"].as_s
        data = section
      elsif selection
        id = @selected || raise ArgumentError.new("Select a bus, group, music state or patch node")
        parts << id
        data = selected_sound_data(file.kind, data, id)
      end
      ModeAttachment.new(parts.last, data.to_json, source_path: file.path, target: ModeAttachment.link("sound", parts))
    end

    private def selected_sound_data(kind, data, id)
      case kind
      when "falloff" then data
      when "soundpatch"
        edges = data["edges"].as_a.select { |edge| edge["from"][0].as_s == id || edge["to"][0].as_s == id }
        patch_attachment(data, id, edges)
      when "music"
        selected = data["states"][id].clone
        selected.as_h["transitions"] = JSON::Any.new((data["transitions"]?.try(&.as_a) || [] of JSON::Any).select do |rule|
          rule["from"].as_s.in?(id, "*") || rule["to"].as_s.in?(id, "*")
        end)
        selected
      when "mixer" then id == "master" ? JSON.parse({gain: data["master_gain"]?, effects: data["master_effects"]?}.to_json) : data["buses"].as_a.find! { |b| b["name"].as_s == id }
      else              data["groups"][id]
      end
    end

    private def reveal_section(session, entry, parts)
      return false unless entry.kind == "music" && parts[1] == "playlist"
      list = session.document(entry.reference).document.tree["playlist"]? || return false
      index = list["sections"].as_a.index { |item| item["name"].as_s == parts[2] } || return false
      return false unless open_asset(parts.first)
      music_page(:playlist)
      choose_section(index)
      true
    end

    def reveal_reference(parts : Array(String)) : Bool
      return false unless 1 <= parts.size <= 3
      session = context.session || return false
      entry = session.database.entry?(parts.first) || return false
      if parts.size == 3
        return parts[1] == "zones" ? reveal_zone(session, entry, parts) : reveal_section(session, entry, parts)
      end
      if id = parts[1]?
        return false unless SoundDocuments::KINDS.includes?(entry.kind) && choices(session.document(entry.reference)).includes?(id)
      end
      return false unless open_asset(parts.first)
      choose_item(id) if id
      true
    rescue D::Error | IO::Error
      false
    end
  end
end

require "./sound_panels"
require "./sound_analyzer"
require "./sound_recording"
require "./sound_scene"
