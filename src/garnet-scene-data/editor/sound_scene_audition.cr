module Garnet::Editor
  # Read only the authored scene. Querying the editor World would include
  # other documents, temporary render stages and the running preview.
  class SceneAudition
    record Source, id : String, clip : String?, position : Audio::Position, sound : Audio::Sound,
      range : Float64, falloff : Audio::Falloff, gain : Float32, occlusion : Float32 do
      def snapshot
        {id: id, clip: clip, position: [position.x, position.y, position.z], range: range, gain: gain, occlusion: occlusion, falloff: falloff.to_json_any}
      end
    end

    getter sources = {} of String => Source
    getter ears = {} of String => Audio::Listener
    getter stage = ZoneStage.new
    getter selected : String?
    getter? solo = false
    @probe : Audio::Listener?
    @stamp : Tuple(UInt64, UInt64, UInt64)?
    @environment : Audio::ZonePlayback?

    def initialize
      @stage.tool = :listen
    end

    def refresh(doc)
      instance = doc.preview
      stamp = {doc.object_id, doc.revision, instance.serial}
      return false if @stamp == stamp
      if @stamp.try(&.[0]) != stamp[0]
        @selected = nil
        @probe = nil
        @solo = false
      end
      @stage.cancel
      @sources.clear
      @ears.clear
      read(doc, instance)
      @stamp = stamp
      unless @sources.has_key?(@selected)
        @solo = false
        @selected = @sources.keys.first?
      end
      @stage.frame
      true
    end

    private def read(doc, instance)
      {% if Garnet::SceneData.has_constant?(:SpatialAudio) %}
        scene = Garnet::Scene.new
        instance.ids.each do |id|
          entity = instance[id]
          next if entity.dead? || !entity.enabled?
          if source = entity[Audio::Scene::LoopSource]?
            position = Audio::Position.from(scene.world_position_3d(entity))
            clip = doc.raw_component_values(id, Workspace::AUDIO_LOOP_COMPONENT).try(&.["sound"]?.try(&.as_s?))
            @sources[id] = Source.new(id, clip, position, source.sound, source.range, source.falloff, source.gain, source.occlusion)
          end
          if entity[Audio::Scene::Listener]?
            matrix = scene.world_transform_3d(entity)
            right = matrix.transform(1_f32, 0_f32, 0_f32, 0_f32)
            @ears[id] = Audio::Listener.new(scene.world_position_3d(entity), Audio::Position.new(right[0], right[1], right[2]))
          end
        end
      {% end %}
    end

    def source
      @sources[@selected]?
    end

    def select(id)
      return unless @sources.has_key?(id)
      @selected = id
      @stage.frame
    end

    def next_source
      keys = @sources.keys
      self.select(keys[((keys.index(@selected) || -1) + 1) % keys.size]) unless keys.empty?
    end

    def toggle_solo
      @solo = !@solo if source
    end

    def listeners
      if probe = @probe
        [probe]
      else
        @ears.values
      end
    end

    def move(point : Audio::Position?)
      @probe = point.try { |pos| Audio::Listener.new(pos, Audio::Position.new(1, 0, 0)) }
    end

    def listener_label
      return "Free listener" if @probe
      return "No listener · click to place one" if @ears.empty?
      @ears.size == 1 ? "Listener · #{@ears.keys.first}" : "#{@ears.size} scene listeners"
    end

    def reset_environment(monitor)
      @environment = nil
      update(monitor)
    end

    def update(monitor)
      ears = listeners
      if monitor.config.acoustics
        player = @environment ||= Audio::ZonePlayback.new(monitor.config)
        player.update(ears) { |state, tween| monitor.preview_mix(state, tween) }
      end
      return unless monitor.scene_playing?
      @sources.empty? ? monitor.stop : monitor.update_loops(self, ears)
    end

    def snapshot(monitor)
      ears = listeners
      {selected: @selected, solo: @solo, active: monitor.scene_playing?, free_listener: !!@probe,
       listeners: ears.map { |ear| {position: [ear.position.x, ear.position.y, ear.position.z], right: [ear.right.x, ear.right.y, ear.right.z]} },
       weights: monitor.config.acoustics.try(&.weights(ears)), sources: @sources.values.map(&.snapshot)}
    end
  end

  class SoundMonitor
    getter? scene_playing = false
    @scene_voices = {} of String => Tuple(Audio::Sound, Audio::Voice)

    def play_scene(audition : SceneAudition)
      raise ArgumentError.new("Place a 3D loop in the open scene first") if audition.sources.empty?
      stop
      @scene_playing = true
      audition.update(self)
    end

    # Reconcile before starting voices so an emitter leaving range frees
    # its slot for another on the same move. Keep in-range loops in phase.
    def update_loops(scene, listeners)
      targets = {} of String => Tuple(Float32, Float32)
      scene.sources.each do |id, source|
        next if scene.solo? && scene.selected != id
        level, pan = Audio.mix_at(listeners, source.position, source.range, source.falloff)
        gain = level * source.gain
        targets[id] = {gain, pan} if gain > 0
      end
      @scene_voices.reject! do |id, pair|
        sound, voice = pair
        if @mixer.active?(voice)
          next false if targets.has_key?(id) && sound.same?(scene.sources[id].sound)
          @mixer.stop(voice, notify: false)
        end
        true
      end
      @tracks.clear
      route = @buses.has_key?("ambience") ? "ambience" : "master"
      targets.each do |id, (gain, pan)|
        source = scene.sources[id]
        if pair = @scene_voices[id]?
          voice = pair[1]
          @mixer.gain(voice, gain)
          @mixer.pan(voice, pan)
        else
          next unless @mixer.voice_available?
          voice = @mixer.play(source.sound, @buses[route], gain: gain, pan: pan, loop_frames: {0, source.sound.frames})
          @scene_voices[id] = {source.sound, voice}
        end
        @mixer.occlusion(voice, source.occlusion)
        @tracks << Track.new(voice, id, route, gain, 1_f32)
      end
      @revision &+= 1
    end
  end
end

module Garnet::Editor
  class ZoneStage
    def draw_audition(viewport, canvas, width, height, map, scene)
      return unless width > 1 && height > 1
      source = scene.source || return
      view = render(viewport, canvas, width, height, map, nil, source.position.to_vec3, source.range.to_f32)
      @handles.clear
      viewport.draw_loop_range(canvas, view, source)
      scene.sources.each_value do |item|
        dot(canvas, view, item.position.to_vec3, item.id == source.id ? GOLD : Color::WHITE, false)
      end
      scene.listeners.each { |ear| dot(canvas, view, ear.position.to_vec3, TEAL, true) }
    end
  end

  class WorkshopViewport
    def draw_loop_range(canvas, view, source)
      center = source.position.to_vec3
      color = Garnet::Color.new(1_f32, 0.76_f32, 0.35_f32, 0.8_f32)
      3.times { |axis| draw_ring_3d(canvas, view, center, source.range.to_f32, axis, color, 1.5_f32) }
    end
  end

  class SoundMode
    getter scene_audition : SceneAudition?

    private def scene_attachment(audition)
      source = audition.source || raise ArgumentError.new("Select an emitter first")
      scene = context.session.try(&.active_id) || "current"
      target = ModeAttachment.link("scenes", [scene, source.id])
      ModeAttachment.new("Audio loop · #{source.id}", source.snapshot.to_json, target: target)
    end

    private def setup_scene_audition
      commands = context.commands
      commands.register("sound.scene_loops", "Toggle scene loop audition", category: "Sound", mode: "sound",
        enabled: -> { can_audition_scene? }) { toggle_scene_audition }
      commands.register("sound.scene_solo", "Isolate selected scene loop", category: "Sound", mode: "sound",
        enabled: -> { !!@scene_audition.try(&.source) }) { solo_scene_loop }
      commands.register("sound.scene_center", "Listen at selected emitter", category: "Sound", mode: "sound",
        enabled: -> { !!@scene_audition.try(&.source) }) { move_scene_listener(@scene_audition.try(&.source.try(&.position))) }
      commands.register("sound.show_emitter", "Show selected loop in Scenes", category: "Sound", mode: "sound",
        enabled: -> { !!@scene_audition.try(&.source) }) { show_scene_emitter }
      commands.register("sound.scene_listeners", "Restore authored listeners", category: "Sound", mode: "sound",
        enabled: -> { !!@scene_audition }) { move_scene_listener(nil) }
    end

    private def can_audition_scene?
      !!(context.workbench.as?(Workspace) && context.registry.schema?(Workspace::AUDIO_LOOP_COMPONENT))
    end

    private def toggle_scene_audition
      return close_scene_audition if @scene_audition
      if ref = @mix || @clip
        return unless @reference == ref || open_asset(ref)
      end
      stop
      mix_page(:channels)
      clear_wave
      @scene_audition = SceneAudition.new
      sync_scene_audition
    end

    private def close_scene_audition
      return unless scene = @scene_audition
      scene.stage.cancel
      @scene_audition = nil
      stop
      reset_mix
    end

    private def sync_scene_audition
      scene = @scene_audition || return
      if scene.refresh(context.document)
        @seen = nil
        scene.update(@monitor)
      end
    end

    private def next_scene_loop
      scene = @scene_audition || return
      scene.next_source
      scene.update(@monitor)
      @seen = nil
    end

    private def solo_scene_loop
      scene = @scene_audition || return
      scene.toggle_solo
      scene.update(@monitor)
      @seen = nil
    end

    private def move_scene_listener(point)
      scene = @scene_audition || return
      scene.move(point)
      scene.update(@monitor)
    end

    private def scene_inspector(gui, scene)
      section(gui, "Emitters  ·  #{scene.sources.size}")
      scene.sources.each_key do |id|
        button(gui, id, "emitter:#{id}", scene.selected == id) do
          scene.select(id)
          scene.update(@monitor)
          @seen = nil
        end
      end
      return unless source = scene.source
      section(gui, "Selected loop")
      if clip = source.clip
        gui.label("Clip  #{clip}", size: 12)
      end
      gui.label(scene.stage.coordinates(source.position), size: 12)
      gui.label("Range  #{source.range.round(2)}   ·   Gain  #{source.gain.round(2)}", size: 12)
      gui.label("Occlusion  #{(100 * source.occlusion).round}%", size: 12)
      gui.label(size: 12, color: SIGNAL) do
        level, pan = Audio.mix_at(scene.listeners, source.position, source.range, source.falloff)
        "Source  #{level_text(level * source.gain)} dB   ·   Pan  #{pan.round(2)}"
      end
      button(gui, "Show in Scenes", "show-emitter") { show_scene_emitter }
    end

    private def show_scene_emitter
      source = @scene_audition.try(&.source) || return
      workspace = context.workspace
      return unless workspace.document.preview[source.id]?
      workspace.reveal_nodes([source.id])
      workspace.viewport.view2d = false
      context.switch_mode("scenes")
      workspace.viewport.frame_selection
    end

    private def mount_scene_audition(scene)
      @studio.children.to_a.each(&.kill!)
      @studio_scroll = nil
      @patch_editor = nil
      stage = scene.stage
      tools = U::Widgets.panel(U::Style.new(layout: L::Style.new(padding: 8_f32, gap: 5_f32, shrink: 0_f32)))
      @studio << tools
      build(tools) do |gui|
        gui.row(wrap: true, align: :center, gap: 6, shrink: 0) do
          button(gui, "‹ Back", "scene-back") { close_scene_audition }
          gui.label("Scene Loops", size: 14)
          gui.spacer
          if scene.source
            button(gui, "Solo", "scene-solo", scene.solo?) { solo_scene_loop }
            button(gui, "Next", "scene-next") { next_scene_loop } if scene.sources.size > 1
            button(gui, "Frame", "scene-frame") { stage.frame }
          end
        end
        if scene.source
          gui.row(wrap: true, align: :center, gap: 6, shrink: 0) do
            gui.label(size: 12, color: SIGNAL) { scene.listener_label }
            gui.spacer
            button(gui, "At emitter", "scene-center") { move_scene_listener(scene.source.try(&.position)) }
            button(gui, "Restore", "scene-restore") { move_scene_listener(nil) }
          end
        else
          gui.label("Place a 3D loop in the open scene to hear it here.", color: MUTED)
        end
      end
      return unless scene.source
      pad = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 0_f32, min_width: 0_f32), clip: true))
      @studio << pad
      pad << U::Interactive.new
      pad << U::Semantics.new(:slider, "Move audition listener", test_id: "sound-scene-stage")
      pad << U::ContentPaint.new do |canvas, width, height|
        stage.draw_audition(context.workspace.viewport, canvas, width, height, @monitor.config.acoustics, scene)
      end
      stage.bind_input(pad, ->(position : Audio::Position) { move_scene_listener(position); nil })
      build(@studio) do |gui|
        gui.label("Click to listen  ·  Right-drag to orbit  ·  Scroll to zoom", color: MUTED, size: 12, padding: 6, shrink: 0)
      end
    end
  end
end
