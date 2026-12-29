require "./sound_document"

module Garnet::Editor
  # Audition through the runtime mixer. Opening a document never opens an
  # audio device. The monitor also supports deterministic offline rendering.
  class SoundMonitor
    record Track, voice : Audio::Voice, name : String, bus : String, gain : Float32, pitch : Float32
    getter config : Audio::MixerConfig
    getter mixer : Audio::Mixer
    getter buses : Hash(String, Audio::Bus)
    getter tracks = [] of Track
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
    @music : Audio::AdaptiveMusicPlayer?
    @last_active = 0_u64
    @cooldown_until = 0_u64
    @clip : Audio::Sound?
    @clip_start = 0_u64
    @offset = 0
    @listener = Audio::Listener.new(Audio::Position.new(0, 0, 0), Audio::Position.new(1, 0, 0))

    def initialize(@config = Audio::MixerConfig.new)
      @mixer = Audio::Mixer.new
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
      @music.try(&.stop)
      @music = nil
      @transition_at = nil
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
      if @tracks.empty? && @mixer.sample_clock >= @cooldown_until && tail > @mixer.sample_rate * 0.3 && ({peak.peak_left, peak.peak_right}.max < 0.0001 || tail > @mixer.sample_rate * 8)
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

    def trigger(bank, sounds, group, parameters = {} of String => String)
      stop if @clip
      sweep
      player = @bank ||= Audio::SfxBankPlayer.new(bank, sounds, @mixer, @buses)
      result = player.trigger(group, parameters: parameters)
      unless result
        @message = "Skipped · cooldown or voice limit"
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

    def music(music, sounds, state)
      if player = @music
        @transition_at = player.transition_to(state)[0]
        return
      end
      stop
      route = @buses.has_key?(music.bus) ? music.bus : "master"
      @message = "Missing bus #{music.bus} · using master" unless route == music.bus
      player = Audio::AdaptiveMusicPlayer.new(music, sounds, @mixer, @buses[route])
      @music = player
      player.transition_to(state, quantize_bars: 0)
      player.start
      player.voices.each do |stem, voice|
        @tracks << Track.new(voice, stem, route, 1_f32, 1_f32)
      end
    end

    def place(@x : Float32 = @x, @y : Float32 = @y, @range : Float32 = @range, @obstruction : Float32 = @obstruction)
      gain, pan = spatial
      return if @music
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

    def balance(@config : Audio::MixerConfig = @config)
      audible = audible_routes - @muted
      @mixer.gain(@mixer.master, audible.includes?("master") ? config.master_gain : 0_f32)
      config.buses.each do |strip|
        bus = @buses[strip.name]
        enabled = audible.includes?(strip.name)
        @mixer.gain(bus, enabled ? strip.gain : 0_f32)
        strip.sends.each do |send|
          @mixer.set_send_gain(bus, @buses[send.target], enabled ? send.gain : 0_f32)
        end
      end
      @revision &+= 1
    end
  end
end
