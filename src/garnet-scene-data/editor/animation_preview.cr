require "garnet-animation"
require "garnet-ui-timeline"
require "../animator"
require "./sandbox"
require "./asset_previewers"
require "./sandbox_gizmo"
require "./session"

module Garnet::Editor
  # Local sandbox preview controller for the Animation mode.
  #
  # Runs a throwaway `SandboxStage` with a single subject node (a picked 3D
  # model or a default shaded unit box) and a `SandboxGizmo`. Evaluates either
  # an `Animation::PropertyClip` or an `Animation::AnimationGraph` onto the
  # subject without ever running game code, records forward-crossed events into
  # a bounded log, and reports gizmo pose changes when recording is armed.
  class AnimationPreview
    alias A = Garnet::Animation
    alias TL = Garnet::UI::Timeline
    alias G = Garnet::Graphics
    alias S = Garnet::Scene::Components
    alias V = Garnet::Math::Vec3

    SUBJECT_ID     = "anim.subject"
    STAGE_FLOOR_ID = "anim.floor"
    EVENT_LIMIT    = 60
    SPEED_PRESETS  = [0.25, 0.5, 1.0, 1.5, 2.0]

    record LoggedEvent,
      time : Float64,
      name : String,
      source : String,
      payload : String?

    property direction = "down"
    property? onion_skin = false

    property onion_depth = 1
    property onion_opacity = 0.32_f32
    property? pixel_scale = false
    property audition_phase : Float64?
    getter contributions = [] of SceneData::PropertyMixer::Contribution
    getter mix_ns = 0_i64
    getter apply_ns = 0_i64
    getter? debugging = false

    def debugging=(value : Bool)
      @debugging = value
      @contributions.clear
    end

    def slice_sheet(sheet, fps)
      texture = sprite_region(0).try(&.texture) || raise ArgumentError.new("Load the sprite texture first")
      resource = texture.resource
      decoder = resource.decoder || raise ArgumentError.new("Texture has no CPU image decoder")
      source = resource.source.as?(Garnet::Content::Source) || raise ArgumentError.new("This texture requires a source image")
      image = source.open { |io| decoder.decode(io) }
      A::SpriteSequence.slice(sheet.texture, image.width, image.height, image.pixels.to_a, fps, image.row_stride)
    end

    def sprite_region(column : Int32, region : A::SpriteRect? = nil, row : Int32? = nil) : G::TextureRegion?
      entity = @stage.try(&.instance).try(&.[SUBJECT_ID]?) || return
      return if entity.dead?
      sprite = entity[S::Flipbook3D]? || return
      texture = sprite.texture || return
      if region
        u, v, w, h = region
        left = (u * texture.width).round.to_i.clamp(0, texture.width - 1)
        top = (v * texture.height).round.to_i.clamp(0, texture.height - 1)
        right = ((u + w) * texture.width).round.to_i.clamp(left + 1, texture.width)
        bottom = ((v + h) * texture.height).round.to_i.clamp(top + 1, texture.height)
        return G::TextureRegion.new(texture, left, top, right - left, bottom - top)
      end
      width = texture.width // sprite.columns
      height = texture.height // sprite.rows
      return if width <= 0 || height <= 0 || !column.in?(0...sprite.columns)
      row ||= sprite.row
      return unless row.in?(0...sprite.rows)
      G::TextureRegion.new(texture, column * width, row * height, width, height)
    end

    getter stage : SandboxStage?
    getter gizmo : SandboxGizmo
    property rig_library : SceneData::AnimationLibrary?
    getter rig = SceneData::RigPlayback.new
    getter model_asset : String? = nil
    getter inspector_pages = {} of String => Int32
    getter inspector_filters = {} of String => String
    property prop_query : String?
    property binding_node : String?
    property binding_types = Set(String).new
    @bound_nodes = {} of String => Hash(String, SceneData::Registry::Values)
    @bound_revision : Tuple(UInt64, UInt64, UInt64, String, UInt64, String?)?
    @binding_errors = Set(String).new

    def sync_bindings(document : SceneData::Document, revision : UInt64, reference : String, library_revision : UInt64 = 0_u64, &clips : -> Array(A::PropertyClip))
      return unless @stage
      key = {document.object_id, document.revision, revision, reference, library_revision, @animation_set}
      return if @bound_revision == key
      @bound_revision = key
      paths = clips.call.flat_map { |clip| SceneData::AnimationBinding.binding_paths(clip) }
      nodes = {} of String => Hash(String, SceneData::Registry::Values)
      paths.each do |path|
        target, component, _ = SceneData::AnimationBinding.resolve_track_path(path) || next
        next unless target && target.starts_with?('@')
        id = target.lchop
        next unless document.preview[id]?
        fields = nodes[id] ||= {} of String => SceneData::Registry::Values
        [component, SceneData::Transform3D::TYPE, "garnet.model3d", "garnet.flipbook3d", "garnet.billboard3d"].uniq.each do |type|
          next if type == SceneData::AnimatorData::TYPE
          document.raw_component_values(id, type).try { |values| fields[type] = values }
        end
      end
      return if nodes == @bound_nodes
      @bound_nodes = nodes
      rebuild_subject_on_stage
    end

    getter target_label : String? = nil
    getter target_components = {} of String => SceneData::Registry::Values
    getter? playing : Bool = false
    property? looping : Bool = true
    property? recording : Bool = false
    property speed : Float64 = 1.0
    getter evaluator : A::GraphEvaluator? = nil
    getter event_log = [] of LoggedEvent
    getter event_log_revision : UInt64 = 0_u64

    @last_tick : Time::Instant = Time.instant
    @last_scrub_time : Float64 = 0.0
    @last_applied_pose : SceneData::Transform3D = SceneData::Transform3D.new(position: V.new(0_f32, 0.6_f32, 0_f32))
    @staged_pose : SceneData::Transform3D? = nil
    @staged_properties = {} of Tuple(String, String) => Array(Float64)
    getter diagnostics = Set(String).new
    @rest_channels = {} of String => Array(Float64)
    @base_cache = {} of Tuple(UInt64, String) => SceneData::Registry::Values
    @subject_doc_revision : UInt64 = 0_u64
    @graph_revision_key : Tuple(String, UInt64, UInt64)? = nil
    @framed = false
    getter review_index : Int32?
    getter loop_range : Tuple(Float64, Float64)?

    def loop_range=(range : Tuple(Float64, Float64)?)
      if range && !(0 <= range[0] && range[1] - range[0] >= 0.001 && range[1].finite?)
        raise ArgumentError.new("Invalid preview range")
      end
      @loop_range = range
    end

    def review(index : Int32?) : Nil
      if index
        raise ArgumentError.new("Unknown trace frame") unless index >= 0 && @evaluator.try(&.history[index]?)
        pause
        @audition = nil
      end
      @review_index = index
    end

    def trace_frame : A::TraceFrame?
      frames = @evaluator.try(&.history) || return
      @review_index.try { |index| frames[index]? } || frames.last?
    end

    getter audition : Tuple(String, Int32, Float64)? = nil

    def audition=(value : Tuple(String, Int32, Float64)?) : Nil
      @review_index = nil if value
      pause if value
      @audition_phase = nil unless value
      @audition = value
    end

    def frame_subject : Nil
      @framed = false
      fit_subject
    end

    def fit_subject : Nil
      stage = @stage || return
      @framed = StagePreviewer.frame_loaded_bounds(stage, SUBJECT_ID) unless @framed
    end

    def reset_document : Nil
      @inspector_pages.clear
      @inspector_filters.clear
      @binding_node = nil
      @binding_types.clear
      @bound_revision = nil
      pause
      clear_events
      clear_staged_pose
      @last_scrub_time = 0.0
      @review_index = nil
      @loop_range = nil
      @direction = "down"
      @evaluator = nil
      @audition = nil
      @graph_revision_key = nil
      @recording = false
    end

    @subject_mesh_applied : Garnet::Entity? = nil
    @floor_mesh_applied : Garnet::Entity? = nil

    def initialize
      @gizmo = SandboxGizmo.new(SUBJECT_ID, tool: :move, space: :world)
    end

    # Ensures the sandbox stage is open and running inside *context*.
    def ensure_stage(context : Context) : SandboxStage?
      return @stage if @stage
      return unless context.workbench?
      return unless context.registry.schema?(SceneData::Transform3D::TYPE)

      stage = context.open_sandbox(floor: false, lighting: true, pawn: false)
      apply_studio_environment(stage)
      place_subject(stage)
      stage.start
      ensure_default_mesh(stage)
      stage.frame(SUBJECT_ID)
      @subject_doc_revision = stage.document.revision
      @framed = false
      @stage = stage
    rescue error : Exception
      context.close_sandbox(stage) if stage
      raise error
    end

    # Closes the sandbox stage when the mode shuts down.
    def close(context : Context) : Nil
      if stage = @stage
        context.close_sandbox(stage)
        @stage = nil
        @subject_mesh_applied = nil
        @floor_mesh_applied = nil
      end
    end

    # Replaces the preview subject's 3D model asset (`nil` restores the default box).
    def model_asset=(asset : String?) : String?
      return asset if @model_asset == asset
      @rig = SceneData::RigPlayback.new
      @model_asset = asset
      @target_label = asset ? File.basename(asset) : nil
      rebuild_subject_on_stage
      asset
    end

    # Loads a real scene node / prop target (its label, 3D model, and all
    # authored components) onto the sandbox subject so any of its component
    # properties can be inspected and animated.
    def load_target(
      label : String?,
      model : String?,
      components : Hash(String, SceneData::Registry::Values) = {} of String => SceneData::Registry::Values,
    ) : Nil
      @target_label = label
      @rig = SceneData::RigPlayback.new
      @model_asset = model
      @target_components = components.dup
      @staged_pose = nil
      @staged_properties.clear
      @rest_channels.clear
      @diagnostics.clear
      @base_cache.clear
      rebuild_subject_on_stage
    end

    # Adds a component schema to the sandbox target so its properties can be
    # previewed and animated live.
    def ensure_target_component(comp_id : String, registry : SceneData::Registry) : Nil
      return if comp_id == SceneData::Transform3D::TYPE || comp_id == SceneData::AnimatorData::TYPE
      return if @target_components.has_key?(comp_id)
      schema = registry.schema?(comp_id) || return
      defaults = SceneData::Registry::Values.new
      schema.fields.each do |field|
        if val = field.default
          defaults[field.key] = val
        end
      end
      return if schema.fields.any? { |field| field.required? && !defaults.has_key?(field.key) }
      @target_components[comp_id] = defaults
      rebuild_subject_on_stage
    end

    private def rebuild_subject_on_stage : Nil
      if stage = @stage
        @rest_channels.clear
        @diagnostics.clear
        @base_cache.clear
        @subject_mesh_applied = nil
        @floor_mesh_applied = nil
        @framed = false
        stage.clear
        place_subject(stage)
        stage.restart
        ensure_default_mesh(stage)
        stage.frame(SUBJECT_ID)
        @subject_doc_revision = stage.document.revision
      end
    end

    def play : Nil
      @review_index = nil
      @audition = nil
      @playing = true
      clear_staged_pose
      @last_tick = Time.instant
    end

    def pause : Nil
      @playing = false
    end

    def toggle_play : Nil
      @playing ? pause : play
    end

    def reset_time(playhead : TL::Playhead) : Nil
      playhead.time = 0.0
      @last_scrub_time = 0.0
      @staged_pose = nil
      @last_tick = Time.instant
    end

    # Whether the user posed the subject in the viewport or inspector without keying it yet.
    def staged_pose? : Bool
      !@staged_pose.nil? || !@staged_properties.empty?
    end

    def clear_staged_pose : Nil
      @staged_pose = nil
      @staged_properties.clear
    end

    # The subject's current transform (staged edit if present, otherwise sampled pose).
    def subject_transform : SceneData::Transform3D
      @staged_pose || read_subject_transform
    end

    # Applies a manual pose edit from the Inspector directly to the preview subject
    # and holds it until the user keys it, reverts, or scrubs to another time.
    def preview_pose_edit(pose : SceneData::Transform3D, *, stage_edit : Bool = true) : Nil
      @staged_pose = stage_edit ? pose : nil
      write_subject_pose(pose)
    end

    # Reads the live numeric channel values for any component property on the
    # preview subject (falling back to staged edits, target authored values, or
    # schema defaults).
    def live_property_floats(
      comp_id : String,
      field_key : String,
      kind : SceneData::FieldKind,
      field : SceneData::Field?,
      registry : SceneData::Registry,
    ) : Array(Float64)
      if staged = @staged_properties[{comp_id, field_key}]?
        return staged
      end
      return transform_channel_floats(field_key) if comp_id == SceneData::Transform3D::TYPE
      if vals = read_live_component_floats(comp_id, field_key, kind, registry)
        return vals
      end
      if vals = SceneData::AnimationBinding.json_to_floats(kind, @target_components[comp_id]?.try(&.[field_key]?))
        return vals
      end
      count = SceneData::AnimationBinding.channel_count(kind) || 1
      SceneData::AnimationBinding.json_to_floats(kind, field.try(&.default)) || Array(Float64).new(count, 0.0)
    end

    private def transform_channel_floats(key : String) : Array(Float64)
      xf = subject_transform
      case key
      when "position" then [xf.position.x.to_f64, xf.position.y.to_f64, xf.position.z.to_f64]
      when "rotation" then [xf.rotation.x.to_f64, xf.rotation.y.to_f64, xf.rotation.z.to_f64]
      when "scale"    then [xf.scale.x.to_f64, xf.scale.y.to_f64, xf.scale.z.to_f64]
      else                 [0.0]
      end
    end

    private def read_live_component_floats(
      comp_id : String,
      field_key : String,
      kind : SceneData::FieldKind,
      registry : SceneData::Registry,
    ) : Array(Float64)?
      stage = @stage || return
      entity = stage.instance.try(&.[SUBJECT_ID]?) || return
      return if entity.dead?
      live = registry.live_values(entity, comp_id) || return
      SceneData::AnimationBinding.json_to_floats(kind, live[field_key]?)
    end

    # Applies a manual edit to ANY component property directly onto the live
    # sandbox subject.
    def preview_property_edit(
      comp_id : String,
      field_key : String,
      values : Array(Float64),
      registry : SceneData::Registry,
      *,
      stage_edit : Bool = true,
    ) : Nil
      if stage_edit
        @staged_properties[{comp_id, field_key}] = values
      else
        @staged_properties.delete({comp_id, field_key})
      end
      if (stage = @stage) && (entity = stage.instance.try(&.[SUBJECT_ID]?)) && !entity.dead?
        SceneData::AnimationBinding.apply_samples(
          entity,
          {"#{comp_id}.#{field_key}" => values},
          registry,
          diagnostics: @diagnostics,
          base_cache: @base_cache,
          entities: target_entities(stage),
        )
      end
    end

    # Returns the existing track path matching *channel* (`"position"`, `"rotation"`, `"scale"`)
    # or the canonical `"garnet.transform3d.<channel>"`.
    def track_path_for(clip : A::PropertyClip, channel : String) : String
      existing_track_path(clip, channel) || "#{SceneData::Transform3D::TYPE}.#{channel}"
    end

    def clear_events : Nil
      return if @event_log.empty?
      @event_log.clear
      @event_log_revision &+= 1
    end

    def gizmo_tool=(tool : TransformTool) : TransformTool
      @gizmo.tool = tool
    end

    def gizmo_space=(space : TransformSpace) : TransformSpace
      @gizmo.space = space
    end

    # Advances clip preview for one editor frame, applies the sampled pose to
    # the sandbox subject, logs forward-crossed events, and returns recorded
    # pose tracks if the user committed a gizmo drag while recording.
    def tick_clip(clip : A::PropertyClip, playhead : TL::Playhead) : Hash(String, Array(Float64))?
      dt = consume_delta
      time_moved = (playhead.time - @last_scrub_time).abs > A::PropertyClip::TIME_EPSILON
      clear_staged_pose if time_moved
      if @playing && !@gizmo.dragging?
        @staged_pose = nil
        advance_clip_playhead(clip, playhead, dt)
      elsif playhead.time > @last_scrub_time + A::PropertyClip::TIME_EPSILON
        log_clip_events(clip.crossed_events(@last_scrub_time, playhead.time), clip.name)
      end
      @last_scrub_time = playhead.time

      recorded = detect_recorded_gizmo_pose(clip)
      @staged_pose = nil if recorded
      apply_clip_pose(clip, playhead.time) if @gizmo.custom || !@gizmo.dragging?
      recorded
    end

    # Captures the sandbox subject's current transform as `{path => values}` for
    # explicit "Key Pose" commands.
    def current_subject_pose(clip : A::PropertyClip) : Hash(String, Array(Float64))
      xf = subject_transform
      pos_path = track_path_for(clip, "position")
      rot_path = track_path_for(clip, "rotation")
      scl_path = track_path_for(clip, "scale")
      pose = {
        pos_path => [xf.position.x.to_f64, xf.position.y.to_f64, xf.position.z.to_f64],
        rot_path => [xf.rotation.x.to_f64, xf.rotation.y.to_f64, xf.rotation.z.to_f64],
        scl_path => [xf.scale.x.to_f64, xf.scale.y.to_f64, xf.scale.z.to_f64],
      }
      @staged_properties.each { |(id, key), values| pose["#{id}.#{key}"] = values }
      pose
    end

    # Ensures the `GraphEvaluator` matches *graph* (preserving matching parameter
    # values across edits) and advances it when playing.
    def tick_graph(
      graph_id : String,
      revision : UInt64,
      graph : A::AnimationGraph,
      library : SceneData::AnimationLibrary,
    ) : Nil
      clips = library.clips
      key = {graph_id, revision, library.revision}
      if @graph_revision_key != key || @evaluator.nil?
        @audition = nil
        rebuild_evaluator(graph, clips)
        @graph_revision_key = key
      end

      dt = consume_delta
      eval = @evaluator || return
      if @playing && dt > 0.0
        fired = eval.advance((dt * @speed).seconds)
        fired.each do |event|
          push_event(LoggedEvent.new(event.time, event_label(event), "#{event.layer}/#{event.state}", event.data.try(&.to_json) || event.payload))
        end
      end

      apply_graph_pose(eval, clips) unless @gizmo.dragging?
    end

    # Restarts the graph evaluator at initial states while keeping live parameters.
    getter animation_set : String?

    def animation_set=(name : String?)
      @animation_set = name
      @graph_revision_key = nil
    end

    def restart_graph(graph : A::AnimationGraph, library : SceneData::AnimationLibrary) : Nil
      @audition = nil
      clips = library.clips
      rebuild_evaluator(graph, clips)
      if eval = @evaluator
        apply_graph_pose(eval, clips)
      end
    end

    def active_state(layer_name : String) : String?
      eval = @evaluator || return
      return unless eval.graph.layers.any?(&.name.==(layer_name))
      if @review_index
        return trace_frame.try(&.poses.find(&.layer.==(layer_name))).try(&.state)
      end
      eval.current_state(layer_name)
    end

    def self.parameter_value(params : A::ParameterSet, param : A::ParameterDef)
      case param.kind
      when .float? then params.float(param.name)
      when .int?   then params.int(param.name)
      when .bool?  then params.bool(param.name)
      else              params.triggered?(param.name)
      end
    end

    def reviewed_clock(name : String) : A::LayerClock?
      trace_frame.try(&.clocks[name]?) if @review_index
    end

    def displayed_events : Array(LoggedEvent)
      return @event_log unless @review_index
      frame = trace_frame || return [] of LoggedEvent
      frame.events.map do |event|
        LoggedEvent.new(event.time, event_label(event), "#{event.layer}/#{event.state}", event.data.try(&.to_json) || event.payload)
      end
    end

    def displayed_parameters : A::ParameterSet?
      @review_index ? trace_frame.try(&.parameters) : @evaluator.try(&.parameters)
    end

    def outgoing_state(layer_name : String) : String?
      return reviewed_clock(layer_name).try(&.outgoing) if @review_index
      eval = @evaluator || return
      return unless eval.graph.layers.any?(&.name.==(layer_name))
      eval.outgoing_state(layer_name)
    end

    def transition_progress(layer_name : String) : Float64?
      eval = @evaluator || return
      return unless eval.graph.layers.any?(&.name.==(layer_name))
      return reviewed_clock(layer_name).try(&.progress) if @review_index
      eval.transition_progress(layer_name)
    end

    private def consume_delta : Float64
      now = Time.instant
      dt = (now - @last_tick).total_seconds.clamp(0.0, 0.1)
      @last_tick = now
      dt
    end

    private def advance_clip_playhead(clip : A::PropertyClip, playhead : TL::Playhead, dt : Float64) : Nil
      return if dt <= 0.0 || clip.duration <= 0.0
      if (range = @loop_range) && range[1] <= clip.duration
        playhead.time = advance_range(clip, range, playhead.time, dt * @speed)
        return
      end
      from = playhead.time
      next_time = from + dt * @speed
      loop_mode = @looping && clip.looping?
      if loop_mode
        log_clip_events(clip.crossed_events(from, next_time), clip.name)
        playhead.time = next_time % clip.duration
      elsif next_time >= clip.duration
        log_clip_events(clip.crossed_events(from, clip.duration), clip.name)
        playhead.time = clip.duration
        @playing = false
      else
        log_clip_events(clip.crossed_events(from, next_time), clip.name)
        playhead.time = next_time
      end
    end

    private def advance_range(clip, range, from, delta)
      start, finish = range
      from = start unless start <= from < finish
      remaining = delta
      while remaining >= finish - from
        log_clip_events(clip.crossed_events(from, finish), clip.name)
        remaining -= finish - from
        from = start
        unless @looping
          pause
          return finish
        end
      end
      log_clip_events(clip.crossed_events(from, from + remaining), clip.name)
      from + remaining
    end

    private def log_clip_events(events : Array(A::ClipEvent), clip_name : String) : Nil
      events.each do |event|
        push_event(LoggedEvent.new(event.time, event_label(event), clip_name, event.data.try(&.to_json) || event.payload))
      end
    end

    private def event_label(event)
      name = event.receiver.try { |receiver| "#{receiver} · #{event.name}" } || event.name
      event.phase == "point" ? name : "#{name} · #{event.phase}"
    end

    private def push_event(entry : LoggedEvent) : Nil
      @event_log << entry
      @event_log.shift if @event_log.size > EVENT_LIMIT
      @event_log_revision &+= 1
    end

    private def apply_studio_environment(stage : SandboxStage) : Nil
      return unless stage.registry.schema?("garnet.environment3d")
      stage.document.edit do |draft|
        draft.set(SandboxStage::ENVIRONMENT, "garnet.environment3d", "ambient",
          JSON::Any.new([JSON::Any.new(0.38), JSON::Any.new(0.42), JSON::Any.new(0.50), JSON::Any.new(1.0)]))
        draft.set(SandboxStage::ENVIRONMENT, "garnet.environment3d", "fog_color",
          JSON::Any.new([JSON::Any.new(0.13), JSON::Any.new(0.15), JSON::Any.new(0.19), JSON::Any.new(1.0)]))
      end
    rescue SceneData::Error
      nil
    end

    private def place_bound_nodes(stage)
      @binding_errors.clear
      @bound_nodes.each_with_index do |(id, components), index|
        stage.place(id: "anim_target_#{index}", name: id) do |draft, holder|
          components.each do |type, values|
            if type == SceneData::Transform3D::TYPE
              values.each { |key, value| draft.set(holder, type, key, value) }
            elsif stage.registry.schema?(type)
              draft.add_component(holder, type, values)
            end
          end
        end
      rescue error : SceneData::Error
        @binding_errors << "#{id} · #{error.message}"
      end
    end

    private def target_entities(stage)
      entities = stage.try(&.instance).try(&.entities) || return
      mapped = {} of String => Garnet::Entity
      @bound_nodes.each_key.with_index do |id, index|
        entities["anim_target_#{index}"]?.try { |entity| mapped[id] = entity }
      end
      mapped
    end

    private def place_subject(stage : SandboxStage) : Nil
      place_bound_nodes(stage)
      stage.place(id: STAGE_FLOOR_ID, position: V.new(0_f32, -0.05_f32, 0_f32), name: "Studio Floor") do |draft, holder|
        draft.set(holder, SceneData::Transform3D::TYPE, "sx", JSON::Any.new(28.0))
        draft.set(holder, SceneData::Transform3D::TYPE, "sy", JSON::Any.new(0.1))
        draft.set(holder, SceneData::Transform3D::TYPE, "sz", JSON::Any.new(28.0))
      end
      stage.place(id: SUBJECT_ID, position: V.new(0_f32, 0.6_f32, 0_f32), name: @target_label || "Subject") do |draft, holder|
        has_model = false
        @target_components.each do |comp_id, vals|
          next if comp_id == SceneData::Transform3D::TYPE || comp_id == SceneData::AnimatorData::TYPE
          next unless stage.registry.schema?(comp_id)
          has_model = true if comp_id == "garnet.model3d"
          draft.add_component(holder, comp_id, vals)
        end
        if !has_model && (asset = @model_asset) && stage.registry.schema?("garnet.model3d")
          draft.add_component(holder, "garnet.model3d", {"asset" => JSON::Any.new(asset)})
        end
      end
    end

    private def ensure_default_mesh(stage : SandboxStage) : Nil
      if floor_ent = stage.instance.try(&.[STAGE_FLOOR_ID]?)
        unless floor_ent.dead? || @floor_mesh_applied.try(&.same?(floor_ent))
          floor_mat = G::Material3D.new(tint: Garnet::Color.hex(0x282e38), casts_shadow: false)
          floor_ent << S::MeshDrawable3D.new(G::Mesh3D::UNIT_BOX, floor_mat)
          @floor_mesh_applied = floor_ent
        end
      end
      return if @model_asset
      entity = stage.instance.try(&.[SUBJECT_ID]?) || return
      return if entity.dead? || entity.has_component?(S::Flipbook3D) || @subject_mesh_applied.try(&.same?(entity))
      material = G::Material3D.new(tint: Garnet::Color.hex(0xf6b47c))
      entity << S::MeshDrawable3D.new(G::Mesh3D::UNIT_BOX, material)
      @subject_mesh_applied = entity
    end

    private def read_subject_transform : SceneData::Transform3D
      stage = @stage || return @last_applied_pose
      entity = stage.instance.try(&.[SUBJECT_ID]?)
      if entity && !entity.dead? && (xf = entity[S::Transform3D]?)
        return SceneData::Transform3D.from(xf)
      end
      @last_applied_pose
    end

    private def detect_recorded_gizmo_pose(clip : A::PropertyClip) : Hash(String, Array(Float64))?
      stage = @stage || return
      return if @gizmo.dragging? || stage.document.revision == @subject_doc_revision
      @subject_doc_revision = stage.document.revision

      current = read_subject_transform
      unless @recording
        @staged_pose = current
        return
      end

      recorded = diff_pose_channels(clip, @last_applied_pose, current)
      @last_applied_pose = current
      recorded.empty? ? nil : recorded
    end

    private def diff_pose_channels(
      clip : A::PropertyClip,
      prev : SceneData::Transform3D,
      current : SceneData::Transform3D,
    ) : Hash(String, Array(Float64))
      recorded = {} of String => Array(Float64)
      unless vec_close?(current.position, prev.position)
        path = existing_track_path(clip, "position") || "subject.position"
        recorded[path] = [current.position.x.to_f64, current.position.y.to_f64, current.position.z.to_f64]
      end
      unless vec_close?(current.rotation, prev.rotation)
        path = existing_track_path(clip, "rotation") || "subject.rotation"
        recorded[path] = [current.rotation.x.to_f64, current.rotation.y.to_f64, current.rotation.z.to_f64]
      end
      unless vec_close?(current.scale, prev.scale)
        path = existing_track_path(clip, "scale") || "subject.scale"
        recorded[path] = [current.scale.x.to_f64, current.scale.y.to_f64, current.scale.z.to_f64]
      end
      recorded
    end

    # A legacy clip can animate a single axis (such as a boat's vertical
    # position). Update those tracks so they cannot override the keyed pose.
    def expand_pose(clip : A::PropertyClip, pose : Hash(String, Array(Float64))) : Hash(String, Array(Float64))
      result = pose.dup
      {"position" => %w[x y z], "rotation" => %w[rx ry rz], "scale" => %w[sx sy sz]}.each do |channel, axes|
        path = pose.keys.find { |key| track_suffix?(key, channel) } || next
        values = pose[path]
        next unless values.size == 3
        scalar_paths = axes.map { |axis| existing_track_path(clip, axis) }
        next if scalar_paths.all?(Nil)
        grouped = clip.track?(path)
        result.delete(path) unless grouped
        scalar_paths.each_with_index do |scalar, index|
          next if grouped && !scalar
          result[scalar || "#{SceneData::Transform3D::TYPE}.#{axes[index]}"] = [values[index]]
        end
      end
      result
    end

    # Preview edits to a driver before the author commits a key.
    def sampled_properties(clip : A::PropertyClip, time : Float64) : Hash(String, Array(Float64))
      return clip.sample(time, wrap: false, diagnostics: @diagnostics) unless staged_pose?
      overrides = if @staged_pose
                    expand_pose(clip, current_subject_pose(clip))
                  else
                    @staged_properties.to_h { |(id, key), values| {"#{id}.#{key}", values} }
                  end
      clip.sample(time, wrap: false, overrides: overrides, diagnostics: @diagnostics)
    end

    @sprite_subject : Garnet::Entity?

    private def prepare_subject(stage, entity, held)
      if held.has_key?("garnet.flipbook3d.frame")
        if @subject_mesh_applied.try(&.same?(entity))
          entity.delete(S::MeshDrawable3D)
          @subject_mesh_applied = nil
        end
        unless entity.has_component?(S::Flipbook3D)
          entity << S::Billboard3D.new(false)
          @sprite_subject = entity
        end
      elsif @sprite_subject.try(&.same?(entity))
        entity.delete(S::Flipbook3D)
        entity.delete(S::Drawables3D)
        entity.delete(S::Billboard3D)
        @sprite_subject = nil
        ensure_default_mesh(stage)
      else
        ensure_default_mesh(stage)
      end
    end

    private def apply_clip_pose(clip : A::PropertyClip, time : Float64) : Nil
      @diagnostics.clear.concat(@binding_errors)
      sampled = sampled_properties(clip, time)
      stage = @stage
      if stage && (entity = stage.instance.try(&.[SUBJECT_ID]?)) && !entity.dead?
        held = SceneData::PropertyMixer.held_values(clip, time, direction)
        prepare_subject(stage, entity, held)
        @rig_library.try { |library| @rig.apply(entity, library, sampled, @diagnostics) }
        SceneData::AnimationBinding.apply_samples(
          entity,
          sampled,
          stage.registry,
          held: held,
          diagnostics: @diagnostics,
          base_cache: @base_cache,
          entities: target_entities(stage),
        )
        SceneData::PropertyMixer.place_props(entity, clip.sprite_pose(time, direction, wrap: false), target_entities(stage), @diagnostics, stage.camera)
        @last_applied_pose = read_subject_transform
      else
        @last_applied_pose = pose_from_samples(sampled)
      end
    end

    private def preview_layers(eval)
      layers = (@review_index ? trace_frame.try(&.poses.dup) : nil) || eval.evaluate
      if request = @audition
        name, index, progress = request
        if transition = eval.graph.region?(name).try(&.transitions[index]?)
          pose = eval.audition(name, transition, progress, source_phase: @audition_phase)
          if layer_idx = eval.graph.layers.index(&.name.==(name))
            layers[layer_idx] = pose
          else
            layers = [pose]
          end
        end
      end
      layers
    end

    private def apply_graph_pose(eval : A::GraphEvaluator, clips : Hash(String, A::PropertyClip)) : Nil
      stage = @stage
      layers = preview_layers(eval)
      @diagnostics.clear.concat(@binding_errors)
      subject = stage.try(&.instance).try(&.[SUBJECT_ID]?)
      @contributions.clear
      start = Time.instant if @debugging
      merged, held = SceneData::PropertyMixer.sample(layers, clips, direction, contributions: (@contributions if @debugging), diagnostics: @diagnostics, entities: target_entities(stage), rest: @rest_channels, entity: subject, registry: stage.try(&.registry), cache: @base_cache)
      if start
        now = Time.instant
        @mix_ns = (now - start).total_nanoseconds.to_i64
        start = now
      end
      if stage && (entity = stage.instance.try(&.[SUBJECT_ID]?)) && !entity.dead?
        prepare_subject(stage, entity, held)
        @rig_library.try { |library| @rig.graph(entity, library, eval.graph, layers, @diagnostics) }
        SceneData::AnimationBinding.apply_samples(
          entity,
          merged,
          stage.registry,
          held: held,
          diagnostics: @diagnostics,
          base_cache: @base_cache,
          entities: target_entities(stage),
        )
        SceneData::PropertyMixer.place_props(entity, SceneData::PropertyMixer.sprite(layers, clips, direction), target_entities(stage), @diagnostics, stage.camera)
        @last_applied_pose = read_subject_transform
      else
        @last_applied_pose = pose_from_samples(merged)
      end
      @apply_ns = (Time.instant - start).total_nanoseconds.to_i64 if start
    end

    private def pose_from_samples(sampled : Hash(String, Array(Float64))) : SceneData::Transform3D
      pose_and_flags_from_samples(sampled)[0]
    end

    private def pose_and_flags_from_samples(sampled : Hash(String, Array(Float64))) : Tuple(SceneData::Transform3D, Tuple(Bool, Bool, Bool))
      pos = V.new(0_f32, 0.6_f32, 0_f32)
      rot = V.new
      scl = V.one
      has_pos = false
      has_rot = false
      has_scl = false

      sampled.each do |path, values|
        next if values.size < 3
        if track_suffix?(path, "position")
          pos = V.new(values[0].to_f32, values[1].to_f32, values[2].to_f32)
          has_pos = true
        elsif track_suffix?(path, "rotation")
          rot = V.new(values[0].to_f32, values[1].to_f32, values[2].to_f32)
          has_rot = true
        elsif track_suffix?(path, "scale")
          scl = V.new(values[0].to_f32.clamp(0.01_f32, 1000_f32),
            values[1].to_f32.clamp(0.01_f32, 1000_f32),
            values[2].to_f32.clamp(0.01_f32, 1000_f32))
          has_scl = true
        end
      end

      {SceneData::Transform3D.new(pos, rot, scl), {has_pos, has_rot, has_scl}}
    end

    private def write_subject_pose(pose : SceneData::Transform3D) : Nil
      stage = @stage || return
      ensure_default_mesh(stage)
      @last_applied_pose = pose
      entity = stage.instance.try(&.[SUBJECT_ID]?) || return
      return if entity.dead?
      entity << pose.component
    end

    private def rebuild_evaluator(graph : A::AnimationGraph, clips : Hash(String, A::PropertyClip)) : Nil
      prev = @evaluator
      @review_index = nil
      @animation_set = nil unless graph.sets.has_key?(@animation_set || "")
      fresh = A::GraphEvaluator.new(graph, clips: clips, animation_set: @animation_set)
      fresh.record(180)
      if prev
        graph.parameters.each do |defn|
          old_def = prev.graph.parameters.find(&.name.==(defn.name))
          next unless old_def && old_def.kind == defn.kind
          case defn.kind
          when .float? then fresh.set_float(defn.name, prev.parameters.float(defn.name))
          when .bool?  then fresh.set_bool(defn.name, prev.parameters.bool(defn.name))
          when .int?   then fresh.set_int(defn.name, prev.parameters.int(defn.name))
          end
        end
      end
      @evaluator = fresh
    end

    private def existing_track_path(clip : A::PropertyClip, suffix : String) : String?
      clip.tracks.find { |track| track_suffix?(track.path, suffix) }.try(&.path)
    end

    private def track_suffix?(path : String, suffix : String) : Bool
      SceneData::AnimationBinding.resolve_track_path(path) == {nil, SceneData::Transform3D::TYPE, suffix}
    end

    private def vec_close?(left : V, right : V) : Bool
      (left.x - right.x).abs < 0.0005_f32 &&
        (left.y - right.y).abs < 0.0005_f32 &&
        (left.z - right.z).abs < 0.0005_f32
    end
  end
end
