require "garnet-animation"
require "garnet-ui-timeline"
require "../animator"
require "./sandbox"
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

    getter stage : SandboxStage?
    getter gizmo : SandboxGizmo
    getter model_asset : String? = nil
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
    @base_cache = {} of Tuple(UInt64, String) => SceneData::Registry::Values
    @subject_doc_revision : UInt64 = 0_u64
    @graph_revision_key : Tuple(String, UInt64)? = nil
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
      @stage = stage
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
      @model_asset = model
      @target_components = components.dup
      @staged_pose = nil
      @staged_properties.clear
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
      @target_components[comp_id] = defaults
      rebuild_subject_on_stage
    end

    private def rebuild_subject_on_stage : Nil
      if stage = @stage
        @base_cache.clear
        @subject_mesh_applied = nil
        @floor_mesh_applied = nil
        stage.clear
        place_subject(stage)
        stage.restart
        ensure_default_mesh(stage)
        stage.frame(SUBJECT_ID)
        @subject_doc_revision = stage.document.revision
      end
    end

    def play : Nil
      @playing = true
      @staged_pose = nil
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
          base_cache: @base_cache,
          entities: stage.instance.try(&.entities),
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
      @staged_pose = nil if time_moved
      if @playing && !@gizmo.dragging?
        @staged_pose = nil
        advance_clip_playhead(clip, playhead, dt)
      elsif playhead.time > @last_scrub_time + A::PropertyClip::TIME_EPSILON
        log_clip_events(clip.crossed_events(@last_scrub_time, playhead.time), clip.name)
      end
      @last_scrub_time = playhead.time

      recorded = detect_recorded_gizmo_pose(clip)
      @staged_pose = nil if recorded
      if staged = @staged_pose
        write_subject_pose(staged) unless @gizmo.dragging?
      elsif !@gizmo.dragging?
        apply_clip_pose(clip, playhead.time)
      end
      recorded
    end

    # Captures the sandbox subject's current transform as `{path => values}` for
    # explicit "Key Pose" commands.
    def current_subject_pose(clip : A::PropertyClip) : Hash(String, Array(Float64))
      xf = subject_transform
      pos_path = track_path_for(clip, "position")
      rot_path = track_path_for(clip, "rotation")
      scl_path = track_path_for(clip, "scale")
      {
        pos_path => [xf.position.x.to_f64, xf.position.y.to_f64, xf.position.z.to_f64],
        rot_path => [xf.rotation.x.to_f64, xf.rotation.y.to_f64, xf.rotation.z.to_f64],
        scl_path => [xf.scale.x.to_f64, xf.scale.y.to_f64, xf.scale.z.to_f64],
      }
    end

    # Ensures the `GraphEvaluator` matches *graph* (preserving matching parameter
    # values across edits) and advances it when playing.
    def tick_graph(
      graph_id : String,
      revision : UInt64,
      graph : A::AnimationGraph,
      session : ProjectSession?,
    ) : Nil
      clips = load_project_clips(session)
      key = {graph_id, revision}
      if @graph_revision_key != key || @evaluator.nil?
        rebuild_evaluator(graph, clips)
        @graph_revision_key = key
      end

      dt = consume_delta
      eval = @evaluator || return
      if @playing && dt > 0.0
        fired = eval.advance((dt * @speed).seconds)
        fired.each do |event|
          push_event(LoggedEvent.new(event.time, event.name, "#{event.layer}/#{event.state}", event.payload))
        end
      end

      apply_graph_pose(eval, clips) unless @gizmo.dragging?
    end

    # Restarts the graph evaluator at initial states while keeping live parameters.
    def restart_graph(graph : A::AnimationGraph, session : ProjectSession?) : Nil
      clips = load_project_clips(session)
      rebuild_evaluator(graph, clips)
      if eval = @evaluator
        apply_graph_pose(eval, clips)
      end
    end

    def active_state(layer_name : String) : String?
      eval = @evaluator || return
      return unless eval.graph.layers.any?(&.name.==(layer_name))
      eval.current_state(layer_name)
    end

    def outgoing_state(layer_name : String) : String?
      eval = @evaluator || return
      return unless eval.graph.layers.any?(&.name.==(layer_name))
      eval.outgoing_state(layer_name)
    end

    def transition_progress(layer_name : String) : Float64?
      eval = @evaluator || return
      return unless eval.graph.layers.any?(&.name.==(layer_name))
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

    private def log_clip_events(events : Array(A::ClipEvent), clip_name : String) : Nil
      events.each do |event|
        push_event(LoggedEvent.new(event.time, event.name, clip_name, event.payload))
      end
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

    private def place_subject(stage : SandboxStage) : Nil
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
      return if entity.dead? || @subject_mesh_applied.try(&.same?(entity))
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

    private def apply_clip_pose(clip : A::PropertyClip, time : Float64) : Nil
      sampled = clip.sample(time)
      stage = @stage
      if stage && (entity = stage.instance.try(&.[SUBJECT_ID]?)) && !entity.dead?
        ensure_default_mesh(stage)
        SceneData::AnimationBinding.apply_samples(
          entity,
          sampled,
          stage.registry,
          base_cache: @base_cache,
          entities: stage.instance.try(&.entities),
        )
        @last_applied_pose = read_subject_transform
      else
        @last_applied_pose = pose_from_samples(sampled)
      end
    end

    private def apply_graph_pose(eval : A::GraphEvaluator, clips : Hash(String, A::PropertyClip)) : Nil
      stage = @stage
      merged = sample_graph_tracks(eval, clips)
      if stage && (entity = stage.instance.try(&.[SUBJECT_ID]?)) && !entity.dead?
        ensure_default_mesh(stage)
        SceneData::AnimationBinding.apply_samples(
          entity,
          merged,
          stage.registry,
          base_cache: @base_cache,
          entities: stage.instance.try(&.entities),
        )
        @last_applied_pose = read_subject_transform
      else
        @last_applied_pose = pose_from_samples(merged)
      end
    end

    private def sample_graph_tracks(eval : A::GraphEvaluator, clips : Hash(String, A::PropertyClip)) : Hash(String, Array(Float64))
      merged = {} of String => Array(Float64)
      eval.evaluate.each do |layer_eval|
        next if layer_eval.weight <= 0.0_f32
        layer_samples = sample_graph_layer(layer_eval, clips)
        w = layer_eval.weight.to_f64
        layer_samples.each do |path, vals|
          if existing = merged[path]?
            if existing.size == vals.size
              merged[path] = existing.each_with_index.map do |cur, idx|
                layer_eval.additive ? (cur + vals[idx] * w) : (cur + (vals[idx] - cur) * w)
              end.to_a
            end
          else
            merged[path] = vals
          end
        end
      end
      merged
    end

    private def sample_graph_layer(layer_eval : A::LayerEvaluation, clips : Hash(String, A::PropertyClip)) : Hash(String, Array(Float64))
      to_map = blend_clip_track_samples(layer_eval.to_samples, clips)
      from_samples = layer_eval.from_samples
      return to_map unless from_samples
      from_map = blend_clip_track_samples(from_samples, clips)
      alpha = layer_eval.blend_alpha.to_f64
      keys = (from_map.keys + to_map.keys).uniq!
      result = {} of String => Array(Float64)
      keys.each do |path|
        a = from_map[path]?
        b = to_map[path]?
        if a && b && a.size == b.size
          result[path] = a.each_with_index.map { |from_val, idx| from_val + (b[idx] - from_val) * alpha }.to_a
        elsif b
          result[path] = b
        elsif a
          result[path] = a
        end
      end
      result
    end

    private def blend_clip_track_samples(samples : Array(A::ClipSample), clips : Hash(String, A::PropertyClip)) : Hash(String, Array(Float64))
      accum = {} of String => Array(Float64)
      weights = {} of String => Float64
      samples.each do |sample|
        next if sample.weight <= 0.0_f32
        clip = clips[sample.clip]? || next
        w = sample.weight.to_f64
        clip.sample(sample.time).each do |path, vals|
          if sum = accum[path]?
            if sum.size == vals.size
              vals.each_with_index { |val, idx| sum[idx] += val * w }
              weights[path] += w
            end
          else
            accum[path] = vals.map { |val| val * w }
            weights[path] = w
          end
        end
      end
      result = {} of String => Array(Float64)
      accum.each do |path, sum|
        w = weights[path]
        result[path] = w > 1e-6 ? sum.map { |val| val / w } : sum
      end
      result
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
      durations = {} of String => Float64
      clips.each { |name, clip| durations[name] = clip.duration }
      fresh = A::GraphEvaluator.new(graph, durations)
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

    private def load_project_clips(session : ProjectSession?) : Hash(String, A::PropertyClip)
      clips = {} of String => A::PropertyClip
      return clips unless session
      session.database.entries(SceneData::AnimClipDocument::KIND).each do |entry|
        clip = read_clip_for_entry(session, entry) || next
        clips[entry.reference] = clip
        clips[clip.name] ||= clip
        clips[File.basename(entry.path, ".anim.json")] ||= clip
      end
      clips
    end

    private def read_clip_for_entry(session : ProjectSession, entry : Content::AssetDatabase::Entry) : A::PropertyClip?
      if open_file = session.open_document?(entry.reference)
        doc = open_file.document
        return doc.clip if doc.is_a?(SceneData::AnimClipDocument)
      end
      full_path = File.join(session.database.root, entry.path)
      return unless File.file?(full_path)
      A::PropertyClip.from_json(File.read(full_path))
    rescue ArgumentError | JSON::ParseException | IO::Error
      nil
    end

    private def existing_track_path(clip : A::PropertyClip, suffix : String) : String?
      clip.tracks.find { |track| track_suffix?(track.path, suffix) }.try(&.path)
    end

    private def track_suffix?(path : String, suffix : String) : Bool
      path == suffix || path.ends_with?(".#{suffix}") || path.ends_with?("/#{suffix}")
    end

    private def vec_close?(left : V, right : V) : Bool
      (left.x - right.x).abs < 0.0005_f32 &&
        (left.y - right.y).abs < 0.0005_f32 &&
        (left.z - right.z).abs < 0.0005_f32
    end
  end
end
