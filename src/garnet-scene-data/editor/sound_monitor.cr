require "./sound_document"
require "./sound_take_loop"
require "./sound_pattern"
require "./sound_patch_profile"

module Garnet::Editor
  # Audition through the runtime mixer. Opening a document never opens an
  # audio device. The monitor also supports deterministic offline rendering.
  class SoundMonitor
    record Track, voice : Audio::Voice, name : String, bus : String, gain : Float32, pitch : Float32
    getter config : Audio::MixerConfig
    getter mixer : AuditionMixer
    getter events = [] of SoundTrigger
    getter attempts = 0_u64
    getter skipped = 0_u64
    getter history_start = 0_u64
    getter run : Audio::BankPlayback?
    getter buses : Hash(String, Audio::Bus)
    getter tracks = [] of Track
    getter parameter_values = {} of String => Float64
    @preview = {} of String => Float32
    @preview_sends = {} of Audio::SendTarget => Float32
    getter muted = Set(String).new
    getter solos = [] of String
    @message = ""
    @stream_error : String?
    getter? playing = false
    getter? looping = false
    getter x = 0_f32
    getter y = 0_f32
    getter range = 18_f32
    getter falloff = Audio::Falloff.new
    getter obstruction = 0_f32
    getter transition_at : UInt64?
    getter music_rule : Audio::MusicTransition?
    getter music_from : String?
    getter revision = 0_u64
    @device : Audio::Device?
    @dry_output : Audio::Mixer?
    getter take_preview : TakePreview?
    property patch_view_job : Job?
    record PatchPreview, source : PatchSequence?, kind : String, preset : String?, bus : String? = nil, start : UInt64 = 0_u64,
      take : SoundTake? = nil, passage : TakePreview? = nil, comparison : PatchComparison? = nil do
      def first
        comparison.try(&.first) || take.try(&.patch_first) || 0_i64
      end

      def frames
        comparison.try(&.frames.to_i64) || take.try(&.frames.to_i64) || source.try(&.duration) || 0_i64
      end

      def duration
        frames unless comparison || passage.try(&.kind.loop?)
      end

      def label
        if pair = comparison
          return "Difference · A − B" if pair.difference?
          return pair.use_b? ? "B · Draft #{pair.b}" : "A · Draft #{pair.a}"
        end
        case kind
        when "view"      then "Patch view"
        when "loop_view" then "Looping view"
        when "last_play" then "Last performance"
        when "preset"    then "Preset · #{preset}"
        else                  "Render settings"
        end
      end
    end

    getter patch_preview : PatchPreview?
    @bank : Audio::SfxBankPlayer?
    getter playlist : Audio::PlaylistSource?
    @playlist_streams : Hash(String, Audio::MusicStream)?
    getter player : Audio::AdaptiveMusicPlayer?
    getter patch_source : Audio::PatchSource?
    getter patch_profile : PatchProfile?
    @last_triggers = {} of String => NamedTuple(count: Int64, last_frame: Int64?)

    @last_active = 0_u64
    @cooldown_until = 0_u64
    @clip : Audio::Sound?
    @stream_path : String?
    @stream_region : Audio::StreamRegion?
    @clip_start = 0_u64
    @offset = 0_i64
    @listener = Audio::Listener.new(Audio::Position.new(0, 0, 0), Audio::Position.new(1, 0, 0))

    def initialize(@config = Audio::MixerConfig.new)
      @mixer = AuditionMixer.new
      @buses = config.apply_to(@mixer)
    end

    def message
      @stream_error || @run.try(&.error) || @message
    end

    def close
      stop
      @mixer.close
    end

    def stop(*, keep_profile = false, disarm = false)
      @patch_view_job.try(&.cancel)
      @patch_view_job = nil
      @patch_profile = nil unless keep_profile
      sample_patch_device
      @analyzer.try(&.finish)
      finish_take(disarm: disarm)
      @device.try(&.close)
      @device = nil
      @dry_output.try(&.close)
      @dry_output = nil
      @take_preview = nil
      @playing = false
      @scene_playing = false
      @scene_voices.clear
      @player.try(&.stop)
      @player = nil
      @playlist = nil
      @playlist_streams = nil
      @patch_source = nil
      @last_triggers.clear
      @transition_at = nil
      @music_rule = nil
      @music_from = nil
      @run.try(&.stop)
      @run = nil
      @bank = nil
      @cooldown_until = 0_u64
      @clip = nil
      @stream_path = nil
      @stream_region = nil
      @tracks.each { |track| @mixer.stop(track.voice, notify: false) if @mixer.active?(track.voice) }
      @tracks.clear
      clear_patch_preview
      @mixer.drain_events
      @message = ""
      @stream_error = nil
      @revision &+= 1
    end

    def take=(take : SoundTake?)
      self.takes = take ? [take] : [] of SoundTake
    end

    def takes=(takes : Array(SoundTake))
      @mixer.attach_takes(takes, @buses)
      @device.try { |device| buffer_take(device) }
    end

    private def buffer_take(device)
      return unless (take = @mixer.take) && take.active?
      @mixer.buffer_recording
      take.observe_output(device.stats, reset: true)
    end

    def finish_take(*, disarm = false)
      if (take = @mixer.take) && take.active? && (device = @device)
        take.observe_output(device.stats)
      end
      @mixer.finish_take(disarm: disarm)
    end

    def take_source(index, region, sum : Array(Int32)?) : TakeStream
      if sum
        StemSum.new(sum.map { |i| @mixer.takes[i].source(region) })
      else
        @mixer.takes[index]?.try(&.source(region)) || raise ArgumentError.new("No take to preview")
      end
    end

    # A recording has already passed through the rack. Use a dry
    # output so previewing it cannot apply the same processing twice.
    def preview_take(index = 0, region : Audio::StreamRegion? = nil, *, kind : TakePreview::Kind = :once, sum : Array(Int32)? = nil)
      source = take_source(index, region, sum)
      preview = TakePreview.new(source, kind)
      play_dry(preview)
      @take_preview = preview
    end

    def preview_patch(source : PatchSequence, kind : String, preset : String?, *, mix = false)
      unless mix
        play_dry(source)
        @patch_preview = PatchPreview.new(source, kind, preset)
        return
      end
      stop
      route = route_patch(source.voice.patch.bus, source, preset || "Patch")
      @patch_profile = source.voice.as?(ProfiledPatchSource).try(&.profile)
      @patch_preview = PatchPreview.new(source, kind, preset, route, @mixer.sample_clock)
    rescue error
      source.close
      stop
      raise error
    end

    def preview_patch_view(take : SoundTake, looping : Bool, bus : String? = nil)
      source = TakePreview.new(take.source, looping ? TakePreview::Kind::Loop : TakePreview::Kind::Once)
      if bus
        stop
        route = route_patch(bus, source, "Patch view")
      else
        play_dry(source)
      end
      @patch_preview = PatchPreview.new(nil, looping ? "loop_view" : "view", nil, route, output_mixer.sample_clock, take, source)
    rescue error
      take.release
      raise error
    end

    def preview_comparison(pair : PatchComparison, bus : String?)
      if bus
        stop
        route = route_patch(bus, pair, "Patch A/B")
      else
        play_dry(pair)
      end
      @patch_preview = PatchPreview.new(nil, "comparison", nil, route, output_mixer.sample_clock, comparison: pair)
    rescue error
      pair.close
      stop
      raise error
    end

    # Both outputs can read temporary passage storage. Release it only
    # after the voice has stopped or its final buffer has drained.
    private def clear_patch_preview
      @patch_preview.try(&.take).try(&.release)
      @patch_preview = nil
    end

    def dry_preview?
      !!@dry_output
    end

    private def play_dry(source)
      stop
      dry = Audio::Mixer.new
      @dry_output = dry
      dry.play_source(source)
    rescue error
      source.close
      stop
      raise error
    end

    def patch_preview_snapshot
      return unless preview = @patch_preview
      {kind: preview.kind, preset: preview.preset, bus: preview.bus, position: patch_preview_position,
       first: preview.first, frames: preview.frames, loop: preview.duration.nil?, sample_rate: Audio::SAMPLE_RATE,
       comparison: preview.comparison.try(&.snapshot)}
    end

    def patch_preview_position
      return unless preview = @patch_preview
      elapsed = (output_mixer.sample_clock - preview.start).to_i64
      heard = elapsed - (@device.try(&.queued_frames) || 0)
      return {heard, 0_i64}.max % preview.frames if preview.comparison
      preview.passage.try(&.position(heard)) || heard.clamp(0_i64, preview.frames)
    end

    def patch_playhead
      return unless preview = @patch_preview
      return unless preview.kind == "options" || preview.take || preview.comparison
      patch_preview_position.try { |position| position + preview.first }
    end

    def output_mixer : Audio::Mixer
      @dry_output || @mixer
    end

    def take_position
      return unless dry = @dry_output
      heard = dry.sample_clock.to_i64 - (@device.try(&.queued_frames) || 0)
      @take_preview.try(&.position(heard))
    end

    def previewing_take?
      !!@take_preview
    end

    def listen
      return if @device
      device = Audio::Device.new(capacity: 8192)
      @device = device
      buffer_take(device)
      device.pump(output_mixer, target_frames: 4096)
      device.start
      sample_patch_device
      @playing = true
    rescue ex
      stop
      raise ex
    end

    def advance
      device = @device || return
      take = @mixer.take
      recording = take.try(&.active?)
      device.pump(output_mixer, target_frames: 4096)
      take.try(&.observe_output(device.stats)) if recording
      if dry = @dry_output
        # Keep the device alive until the last rendered frames have drained.
        if error = dry.drain_events.find(&.error).try(&.error)
          label = @patch_preview ? "Patch" : "Take"
          stop
          @message = "#{label} preview failed · #{error}"
        elsif duration = @patch_preview.try(&.duration) || @take_preview.try(&.duration)
          stop if dry.sample_clock.to_i64 - device.queued_frames >= duration
        end
        @revision &+= 1
        return
      end
      advance_mix(device)
      @revision &+= 1
    rescue ex : Audio::Error
      stop
      @message = ex.message || "Audio unavailable"
    end

    private def advance_mix(device)
      sample_patch_device
      sweep
      # Allow delay and reverb to decay after a one-shot, then release the device.
      peak = meter("master")
      @last_active = @mixer.sample_clock unless @tracks.empty?
      tail = @mixer.sample_clock - @last_active
      if !scene_playing? && !repeating? && @tracks.empty? && @mixer.sample_clock >= @cooldown_until && tail > @mixer.sample_rate * 0.3 && ({peak.peak_left, peak.peak_right}.max < 0.0001 || tail > @mixer.sample_rate * 8)
        # Keep the bank's sequence and no-repeat history between triggers.
        device.close
        @mixer.finish_take
        @analyzer.try(&.finish)
        @device = nil
        @playing = false
        @message = ""
        @clip = nil
        @stream_path = nil
        @stream_region = nil
      end
    end

    def sweep
      @mixer.drain_events.each do |event|
        @stream_error = "Stream error · #{event.error}" if event.error
      end
      # Stems are infinite loops. A missing voice leaves the state machine
      # unable to restore the mix, so release the other stems and allow retry.
      if (player = @player) && (lost = player.voices.find { |_, voice| !@mixer.active?(voice) })
        error = @stream_error || "Music stem ended unexpectedly · #{lost[0]}"
        stop
        @stream_error = error
        return
      end
      @tracks.select! { |track| @mixer.active?(track.voice) }
      if @tracks.empty?
        @playlist = nil
        @playlist_streams = nil
        finish_patch
      end
      @transition_at = nil if @transition_at.try { |frame| @mixer.sample_clock >= frame }
    end

    private def finish_patch
      if preview = @patch_preview
        # The dry output drains separately. Mixed voices can leave the
        # mixer before the device plays their final buffer.
        # A vanished loop has no final position to wait for.
        return unless preview.bus && (@stream_error || preview.duration.nil? || patch_preview_position == preview.frames)
      end
      return unless @patch_preview || @patch_source
      if source = monitored_patch
        @last_triggers = source.trigger_state
      end
      @patch_source = nil
      clear_patch_preview
      @revision &+= 1
    end

    def meter(name)
      if dry = @dry_output
        return name == "master" ? dry.meter(dry.master) : Audio::BusMeter.new
      end
      return Audio::BusMeter.new if !playing? && @tracks.empty?
      @mixer.meter(@buses[name])
    end

    def toggle_loop
      @looping = !@looping
    end

    def playhead(sound : Audio::Sound) : Float32?
      return unless @clip.try(&.same?(sound))
      frames = @offset + elapsed_frames
      frames %= sound.frames if looping?
      (frames.to_f32 / sound.frames).clamp(0_f32, 1_f32)
    end

    private def elapsed_frames
      elapsed = @mixer.sample_clock - @clip_start
      queued = @device.try(&.queued_frames) || 0
      {elapsed.to_i64 - queued, 0_i64}.max
    end

    def stream_position(path, frames)
      if list = @playlist
        item = list.current
        return if list.finished? || @playlist_streams.try(&.[item.sound]?.try(&.path)) != path
        beat = @mixer.sample_rate * 60.0 / item.bpm
        return (item.entry_beats * beat).round.to_i64 + list.position
      end
      return unless @stream_path == path
      first = @stream_region.try(&.first) || 0_i64
      limit = @stream_region.try(&.limit) || frames
      position = @offset + elapsed_frames
      looping? ? first + (position - first) % (limit - first) : {position, limit}.min
    end

    def play_stream(path : String, name : String, bus : String, region : Audio::StreamRegion? = nil,
                    *, layer = false, start : Int64? = nil)
      layer && !@dry_output ? sweep : stop
      voice = @mixer.play_stream(path, @buses[bus], loop: !layer && @looping, region: region)
      @tracks << Track.new(voice, name, bus, 1_f32, 1_f32)
      unless layer
        @stream_path = path
        @stream_region = region
        @clip_start = @mixer.sample_clock
        @offset = start || region.try(&.first) || 0_i64
        @mixer.seek(voice, start) if start && start != (region.try(&.first) || 0_i64)
      end
      @last_active = @mixer.sample_clock
      place
    end

    private def sample_patch_device
      profile = @patch_profile || return
      device = @device || return
      profile.device = device.stats
    end

    def reset_patch_profile
      sample_patch_device
      @patch_profile.try(&.reset)
      @revision &+= 1
    end

    def monitored_patch
      @patch_source || @patch_preview.try(&.source).try(&.voice)
    end

    def patch_trigger_state(name)
      if source = monitored_patch
        return source.trigger_state(name)
      end
      @last_triggers[name]?
    end

    def patch_triggers
      monitored_patch.try(&.trigger_state) || @last_triggers
    end

    def play_patch(patch, sounds, values, *, streams = {} of String => Audio::MusicStream)
      stop
      source = ProfiledPatchSource.new(patch, sounds, @mixer.sample_rate, streams)
      values.each { |id, value| source.parameter(id, value) }
      route_patch(patch.bus, source, "Patch")
      @patch_source = source
      @patch_profile = source.profile
    end

    private def route_patch(bus, source, label)
      route = @buses.has_key?(bus) ? bus : "master"
      voice = @mixer.play_source(source, bus: @buses[route])
      @tracks << Track.new(voice, label, route, 1_f32, 1_f32)
      @last_active = @mixer.sample_clock
      route
    end

    def play_clip(sound : Audio::Sound, name : String, bus : String, fraction = 0_f32)
      stop
      voice = @mixer.play(sound, @buses[bus], loop_frames: @looping ? {0, sound.frames} : nil)
      @clip = sound
      @clip_start = @mixer.sample_clock
      @offset = (fraction.clamp(0_f32, 1_f32) * sound.frames).to_i64.clamp(0_i64, sound.frames.to_i64 - 1)
      @mixer.seek(voice, @offset) if @offset > 0
      @tracks << Track.new(voice, name, bus, 1_f32, 1_f32)
      @last_active = @mixer.sample_clock
      place
    end

    def clear_history
      @events.clear
      @attempts = @skipped = 0_u64
      @history_start = @mixer.sample_clock
      @revision &+= 1
    end

    def repeating? : Bool
      @run.try(&.repeating?) || false
    end

    def run_pattern(bank, sounds, group, parameters = {} of String => String, *,
                    settings : Audio::BankPattern, intensity : Float64 = 0.0,
                    streams = {} of String => Audio::MusicStream)
      settings.validate
      stop
      clear_history
      @history_start = @mixer.sample_clock
      player = @bank = Audio::SfxBankPlayer.new(bank, sounds, @mixer, @buses, streams: streams)
      observer = ->(event : Audio::BankAttempt) do
        sweep
        record_trigger(bank, event.group, event.result, event.skipped)
        nil
      end
      @run = player.start_pattern(group, settings, parameters: parameters, observer: observer, intensity: intensity)
    end

    private def remember(group, result : Audio::BankPlayResult?, skipped : String? = nil)
      @history_start = @mixer.sample_clock if @events.empty? && !@run
      @attempts &+= 1
      @skipped &+= 1 if skipped
      @events.shift if @events.size >= 32
      @events << SoundTrigger.new(@mixer.sample_clock, group, result.try(&.sound_id), result.try(&.gain), result.try(&.pitch), skipped,
        result.try(&.voice.serial), result.try(&.replaced).try(&.serial), result.try(&.entry_index))
      @revision &+= 1
    end

    def layer(sound : Audio::Sound, name : String, route : String)
      stop if @dry_output
      sweep
      voice = @mixer.play(sound, @buses[route])
      @tracks << Track.new(voice, name, route, 1_f32, 1_f32)
      @last_active = @mixer.sample_clock
      place
    end

    def trigger(bank, sounds, group, parameters = {} of String => String, *,
                streams = {} of String => Audio::MusicStream)
      stop if @clip || @stream_path || @dry_output || @run.try(&.error) || @stream_error
      sweep
      player = @bank ||= Audio::SfxBankPlayer.new(bank, sounds, @mixer, @buses, streams: streams)
      result = player.trigger(group, parameters: parameters)
      sweep if result.try(&.replaced)
      record_trigger(bank, group, result, player.last_skip)
      result
    end

    private def record_trigger(bank, group, result, skipped)
      remember(group, result, skipped)
      unless result
        @message = "Skipped · #{skipped}"
        return
      end
      deadline = @mixer.sample_clock + (bank.groups[group].cooldown_seconds * @mixer.sample_rate).round.to_u64
      @cooldown_until = {@cooldown_until, deadline}.max
      name = bank.groups[group].bus
      route = @buses.has_key?(name) ? name : "master"
      @message = route == name ? "" : "Missing bus #{name} · using master"
      @tracks << Track.new(result.voice, result.sound_id, route, result.gain, result.pitch)
      @last_active = @mixer.sample_clock
      place
    end

    def play_playlist(music, streams, index)
      stop
      list = music.playlist || raise ArgumentError.new("Add a section first")
      route = @buses.has_key?(music.bus) ? music.bus : "master"
      source = Audio::PlaylistSource.new(list, streams, @mixer.sample_rate, beats_per_bar: music.beats_per_bar, start: index)
      voice = @mixer.play_source(source, bus: @buses[route])
      @playlist = source
      @playlist_streams = streams
      @tracks << Track.new(voice, "Playlist", route, 1_f32, 1_f32)
      @last_active = @mixer.sample_clock
    rescue ex
      source.try(&.close)
      raise ex
    end

    def music(music, sounds, state, *, streams = {} of String => Audio::MusicStream, accent_stream : Audio::MusicStream? = nil)
      if player = @player
        source = player.source_state
        rule = player.music.transition(source, state)
        @transition_at = player.transition_to(state, accent_stream: accent_stream)[0]
        @music_from = source
        @music_rule = rule
        @stream_error = nil
        sweep
        if @player && (voice = player.accent_voice) && (name = rule.accent)
          @tracks << Track.new(voice, name, @tracks.first.bus, 1_f32, 1_f32)
        end
        @revision &+= 1
        return
      end
      stop
      route = @buses.has_key?(music.bus) ? music.bus : "master"
      @message = "Missing bus #{music.bus} · using master" unless route == music.bus
      player = Audio::AdaptiveMusicPlayer.new(music, sounds, @mixer, @buses[route], streams: streams)
      @player = player
      player.transition_to(state, quantize_bars: 0)
      player.start
      player.voices.each do |stem, voice|
        @tracks << Track.new(voice, stem, route, 1_f32, 1_f32)
      end
    end

    def place(@x : Float32 = @x, @y : Float32 = @y, @range : Float32 = @range, @obstruction : Float32 = @obstruction, @falloff : Audio::Falloff = @falloff)
      gain, pan = spatial
      return if scene_playing? || @player || @playlist || @patch_source || @patch_preview
      @tracks.each do |track|
        next unless @mixer.active?(track.voice)
        @mixer.gain(track.voice, gain * track.gain)
        @mixer.pan(track.voice, pan)
        @mixer.occlusion(track.voice, @obstruction)
      end
      @revision &+= 1
    end

    def spatial
      @listener.mix_at(Audio::Position.new(@x, @y, 0), @range, @falloff)
    end

    def mute(name)
      @muted.delete(name) unless @muted.add?(name)
      balance
    end

    def solo
      @solos.first?
    end

    def isolate(name)
      self.solos = @solos == [name] ? [] of String : [name]
    end

    def solos=(names : Array(String))
      raise ArgumentError.new("Choose each bus once") unless names.uniq.size == names.size
      handles = names.map { |name| @buses[name]? || raise ArgumentError.new("Unknown bus #{name}") }
      @mixer.solo(handles)
      @solos = names.dup
      @revision &+= 1
    end

    def solo_paths
      @buses.transform_values { |bus| @mixer.solo_path(bus).to_s }
    end

    def preview_control(control, value)
      case control
      when BusTrim
        factor = control.factor(value.to_f64.round(1))
        control.gains.each do |name, base|
          # Returning to zero or cancelling restores any snapshot audition.
          preview_gain(name, factor == 1 ? (@preview[name]? || base) : base * factor)
        end
      when String
        preview_gain(control, value)
      when Audio::SendTarget
        return if @muted.includes?(control.bus)
        @mixer.set_send_gain(@buses[control.bus], @buses[control.target], value)
      when Audio::InsertTarget
        state = Audio::MixerSnapshot.new("Drag", {} of String => Float32, inserts: {control => value.to_f64})
        @mixer.apply_controls(state, @buses, Audio::Tween.instant)
      end
      @revision &+= 1
    end

    def preview_gain(name, value)
      return if @muted.includes?(name)
      @mixer.gain(@buses[name], value)
    end

    def preview_parameter(name, value)
      snapshot = @config.parameter_snapshot(name, value)
      @parameter_values[name] = value.to_f64
      preview_mix(snapshot, @config.parameters[name].tween)
    end

    def preview_mix(snapshot, tween = Audio::Tween.linear(0.25))
      @preview.merge!(snapshot.bus_gains)
      @preview_sends.merge!(snapshot.sends)
      state = snapshot.copy_with(bus_gains: snapshot.bus_gains.reject { |name, _| @muted.includes?(name) },
        sends: snapshot.sends.reject { |key, _| @muted.includes?(key.bus) })
      @mixer.apply_snapshot(state, @buses, tween)
      @revision &+= 1
    end

    def reset_mix
      @preview.clear
      @preview_sends.clear
      @mixer.apply_snapshot(@config.capture_snapshot("Base"), @buses, Audio::Tween.instant)
      @parameter_values.clear
      balance
    end

    def balance(config : Audio::MixerConfig)
      @mixer.max_real_clips = config.max_real_clips if config.max_real_clips != @config.max_real_clips
      config.buses.each { |strip| @mixer.clip_priority(@buses[strip.name], strip.clip_priority) }
      @config = config
      reset_mix
    end

    def balance
      config = @config
      @mixer.gain(@mixer.master, @muted.includes?("master") ? 0_f32 : (@preview["master"]? || config.master_gain))
      config.buses.each do |strip|
        bus = @buses[strip.name]
        enabled = !@muted.includes?(strip.name)
        @mixer.gain(bus, enabled ? (@preview[strip.name]? || strip.gain) : 0_f32)
        strip.sends.each do |send|
          level = @preview_sends[Audio::SendTarget.new(strip.name, send.target)]? || send.gain
          @mixer.set_send_gain(bus, @buses[send.target], enabled ? level : 0_f32)
        end
      end
      @revision &+= 1
    end
  end
end
