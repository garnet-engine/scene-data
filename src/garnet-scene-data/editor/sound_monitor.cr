require "./sound_document"
require "./sound_pattern"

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
    @deadlines = {} of String => UInt64
    delegate repeating?, to: @mixer
    getter buses : Hash(String, Audio::Bus)
    getter tracks = [] of Track
    getter parameter_values = {} of String => Float64
    @preview = {} of String => Float32
    getter muted = Set(String).new
    getter solo : String?
    getter message = ""
    getter? playing = false
    getter? looping = false
    getter x = 0_f32
    getter y = 0_f32
    getter range = 18_f32
    getter obstruction = 0_f32
    getter transition_at : UInt64?
    getter revision = 0_u64
    @device : Audio::Device?
    @bank : Audio::SfxBankPlayer?
    getter player : Audio::AdaptiveMusicPlayer?
    @last_active = 0_u64
    @cooldown_until = 0_u64
    @clip : Audio::Sound?
    @clip_start = 0_u64
    @offset = 0
    @listener = Audio::Listener.new(Audio::Position.new(0, 0, 0), Audio::Position.new(1, 0, 0))

    def initialize(@config = Audio::MixerConfig.new)
      @mixer = AuditionMixer.new
      @buses = config.apply_to(@mixer)
    end

    def close
      stop
      @mixer.close
    end

    def stop
      @device.try(&.close)
      @device = nil
      @playing = false
      @player.try(&.stop)
      @player = nil
      @transition_at = nil
      @mixer.cancel_pattern
      @deadlines.clear
      @bank = nil
      @cooldown_until = 0_u64
      @clip = nil
      @tracks.each { |track| @mixer.stop(track.voice, notify: false) if @mixer.active?(track.voice) }
      @tracks.clear
      @mixer.drain_events
      @message = ""
      @revision &+= 1
    end

    def listen
      return if @device
      device = Audio::Device.new(capacity: 8192)
      @device = device
      device.pump(@mixer, target_frames: 4096)
      device.start
      @playing = true
    rescue ex
      stop
      raise ex
    end

    def advance
      device = @device || return
      device.pump(@mixer, target_frames: 4096)
      sweep
      # Allow delay and reverb to decay after a one-shot, then release the device.
      peak = meter("master")
      @last_active = @mixer.sample_clock unless @tracks.empty?
      tail = @mixer.sample_clock - @last_active
      if !repeating? && @tracks.empty? && @mixer.sample_clock >= @cooldown_until && tail > @mixer.sample_rate * 0.3 && ({peak.peak_left, peak.peak_right}.max < 0.0001 || tail > @mixer.sample_rate * 8)
        # Keep the bank's sequence and no-repeat history between triggers.
        device.close
        @device = nil
        @playing = false
        @message = ""
        @clip = nil
      end
      @revision &+= 1
    rescue ex : Audio::Error
      stop
      @message = ex.message || "Audio unavailable"
    end

    def sweep
      @mixer.drain_events
      @tracks.select! { |track| @mixer.active?(track.voice) }
      @transition_at = nil if @transition_at.try { |frame| @mixer.sample_clock >= frame }
    end

    def meter(name)
      return Audio::BusMeter.new if !playing? && @tracks.empty?
      @mixer.meter(@buses[name])
    end

    def toggle_loop
      @looping = !@looping
    end

    def playhead(sound : Audio::Sound) : Float32?
      return unless @clip.try(&.same?(sound))
      elapsed = @mixer.sample_clock - @clip_start
      queued = @device.try(&.queued_frames) || 0
      frames = @offset + {elapsed.to_i64 - queued, 0_i64}.max
      frames %= sound.frames if looping?
      (frames.to_f32 / sound.frames).clamp(0_f32, 1_f32)
    end

    def play_clip(sound : Audio::Sound, name : String, bus : String, fraction = 0_f32)
      stop
      voice = @mixer.play(sound, @buses[bus], loop_frames: @looping ? {0, sound.frames} : nil)
      @clip = sound
      @clip_start = @mixer.sample_clock
      @offset = (fraction.clamp(0_f32, 1_f32) * sound.frames).to_i.clamp(0, sound.frames - 1)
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

    def run_pattern(bank, sounds, group, parameters = {} of String => String, *,
                    count : Int32, interval : Float64, jitter : Float64 = 0.0,
                    after_clip : Bool = false, seed : Int64? = nil)
      unless (0..128).includes?(count) && (0.05..10.0).includes?(interval) && (0.0..0.9).includes?(jitter)
        raise ArgumentError.new("Invalid audition count, interval or jitter")
      end
      bank.groups[group].entries.each { |entry| sounds.fetch(entry.sound) { raise ArgumentError.new("Missing sound #{entry.sound}") } }
      stop
      clear_history
      @bank = Audio::SfxBankPlayer.new(bank, sounds, @mixer, @buses, seed: seed)
      timing = seed ? Random.new(seed) : Random.new
      scheduled = 0
      @mixer.start_pattern do
        result = trigger(bank, sounds, group, parameters)
        scheduled += 1
        if count.zero? || scheduled < count
          seconds = interval * (1.0 + jitter * (timing.rand * 2.0 - 1.0))
          delay = (seconds * @mixer.sample_rate).round.to_u64
          if after_clip && result
            clip = sounds[result.sound_id]
            delay += (clip.frames.to_f64 * @mixer.sample_rate / (clip.sample_rate.to_f64 * result.pitch)).ceil.to_u64
          end
          delay
        end
      end
    end

    private def remember(group, result : Audio::BankPlayResult?, skipped : String? = nil)
      @history_start = @mixer.sample_clock if @events.empty?
      @attempts &+= 1
      @skipped &+= 1 if skipped
      @events.shift if @events.size >= 32
      @events << SoundTrigger.new(@mixer.sample_clock, group, result.try(&.sound_id), result.try(&.gain), result.try(&.pitch), skipped)
      @revision &+= 1
    end

    def layer(sound : Audio::Sound, name : String, route : String)
      sweep
      voice = @mixer.play(sound, @buses[route])
      @tracks << Track.new(voice, name, route, 1_f32, 1_f32)
      @last_active = @mixer.sample_clock
      place
    end

    def trigger(bank, sounds, group, parameters = {} of String => String)
      stop if @clip
      sweep
      player = @bank ||= Audio::SfxBankPlayer.new(bank, sounds, @mixer, @buses)
      unless @mixer.voice_available?
        remember(group, nil, "Mixer full")
        @message = "Skipped · mixer full"
        return
      end
      result = player.trigger(group, parameters: parameters)
      unless result
        reason = (@deadlines[group]? || 0_u64) > @mixer.sample_clock ? "Cooldown" : "Group voice limit"
        remember(group, nil, reason)
        @message = "Skipped · #{reason}"
        return
      end
      deadline = @mixer.sample_clock + (bank.groups[group].cooldown_seconds * @mixer.sample_rate).round.to_u64
      @deadlines[group] = deadline
      @cooldown_until = {@cooldown_until, deadline}.max
      remember(group, result)
      name = bank.groups[group].bus
      route = @buses.has_key?(name) ? name : "master"
      @message = route == name ? "" : "Missing bus #{name} · using master"
      @tracks << Track.new(result.voice, result.sound_id, route, result.gain, result.pitch)
      @last_active = @mixer.sample_clock
      place
      result
    end

    def music(music, sounds, state)
      if player = @player
        rule = music.transition(player.source_state, state)
        @transition_at = player.transition_to(state)[0]
        sweep
        if (voice = player.accent_voice) && (name = rule.accent)
          @tracks << Track.new(voice, name, @tracks.first.bus, 1_f32, 1_f32)
        end
        @revision &+= 1
        return
      end
      stop
      route = @buses.has_key?(music.bus) ? music.bus : "master"
      @message = "Missing bus #{music.bus} · using master" unless route == music.bus
      player = Audio::AdaptiveMusicPlayer.new(music, sounds, @mixer, @buses[route])
      @player = player
      player.transition_to(state, quantize_bars: 0)
      player.start
      player.voices.each do |stem, voice|
        @tracks << Track.new(voice, stem, route, 1_f32, 1_f32)
      end
    end

    def place(@x : Float32 = @x, @y : Float32 = @y, @range : Float32 = @range, @obstruction : Float32 = @obstruction)
      gain, pan = spatial
      return if @player
      @tracks.each do |track|
        next unless @mixer.active?(track.voice)
        @mixer.gain(track.voice, gain * track.gain)
        @mixer.pan(track.voice, pan)
        @mixer.occlusion(track.voice, @obstruction)
      end
      @revision &+= 1
    end

    def spatial
      @listener.mix_at(Audio::Position.new(@x, @y, 0), @range)
    end

    def mute(name)
      @muted.delete(name) unless @muted.add?(name)
      balance
    end

    def isolate(name)
      @solo = @solo == name ? nil : name
      balance
    end

    # A solo must leave both its upstream sources and downstream returns audible.
    private def audible_routes
      solo = @solo || return @buses.keys.to_set
      sources = Set{solo}
      returns = Set{solo}
      @config.buses.size.times do
        @config.buses.each do |bus|
          targets = [bus.parent] + bus.sends.map(&.target)
          sources << bus.name if targets.any? { |target| sources.includes?(target) }
          returns.concat(targets) if returns.includes?(bus.name)
        end
      end
      sources | returns
    end

    def preview_gain(name, value)
      return if @muted.includes?(name) || !audible_routes.includes?(name)
      @mixer.gain(@buses[name], value)
    end

    def preview_parameter(name, value)
      snapshot = @config.parameter_snapshot(name, value)
      @parameter_values[name] = value.to_f64
      preview_mix(snapshot, @config.parameters[name].tween)
    end

    def preview_mix(snapshot, tween = Audio::Tween.linear(0.25))
      audible = audible_routes - @muted
      snapshot.bus_gains.each do |name, gain|
        @preview[name] = gain
        @mixer.set_bus_gain(@buses[name], gain, tween) if audible.includes?(name)
      end
      @revision &+= 1
    end

    def reset_mix
      @preview.clear
      @parameter_values.clear
      balance
    end

    def balance(config : Audio::MixerConfig)
      @config = config
      reset_mix
    end

    def balance
      config = @config
      audible = audible_routes - @muted
      @mixer.gain(@mixer.master, audible.includes?("master") ? (@preview["master"]? || config.master_gain) : 0_f32)
      config.buses.each do |strip|
        bus = @buses[strip.name]
        enabled = audible.includes?(strip.name)
        @mixer.gain(bus, enabled ? (@preview[strip.name]? || strip.gain) : 0_f32)
        strip.sends.each do |send|
          @mixer.set_send_gain(bus, @buses[send.target], enabled ? send.gain : 0_f32)
        end
      end
      @revision &+= 1
    end
  end
end
