require "json"
require "garnet-animation"
require "garnet-model"
require "garnet-scene"
require "./registry"
require "./transform3d"
require "./animation_assets"
require "./property_trace"

module Garnet::SceneData
  # Describes one animatable property discovered from a registered `Schema`
  # (built-in or custom game component).
  record AnimatableProperty,
    component_id : String,
    component_label : String,
    field_key : String,
    field_label : String,
    kind : FieldKind,
    channels : Int32,
    default_values : Array(Float64),
    minimum : Float64?,
    maximum : Float64? do
    def path(child_node : String? = nil) : String
      base = "#{component_id}.#{field_key}"
      child_node ? "#{child_node}/#{base}" : base
    end

    def display_label : String
      "#{component_label} › #{field_label}"
    end
  end

  # Generic schema-driven bridge between `Animation::PropertyClip` track paths
  # and live ECS components registered in `SceneData::Registry`.
  #
  # Track path syntax:
  # - `"<component_id>.<field_key>"` (e.g. `"garnet.transform3d.position"`,
  #   `"garnet.light3d.intensity"`, `"my_game.lantern.glow"`)
  # - `"<child_node>/<component_id>.<field_key>"` to animate a child node
  # - Legacy `"subject.position"` / `"subject.rotation"` / `"subject.scale"`
  #   aliases automatically resolve to `"garnet.transform3d.*"`
  module AnimationBinding
    extend self

    alias S = Garnet::Scene::Components
    alias V = Garnet::Math::Vec3

    # Returns the numeric channel count of *kind*, or `nil` if *kind* is not animatable.
    def channel_count(kind : FieldKind) : Int32?
      case kind
      when .number?, .integer?, .boolean?, .time_span? then 1
      when .vector2?, .i_vec2?                         then 2
      when .vector3?, .vec3d?                          then 3
      when .vector4?, .rect?, .color?, .quaternion?    then 4
      end
    end

    # Returns all animatable properties defined on *schema*.
    def animatable_properties(schema : Schema) : Array(AnimatableProperty)
      return transform3d_properties(schema) if schema.id == Transform3D::TYPE
      comp_label = schema.label || schema.id
      result = [] of AnimatableProperty
      schema.fields.each do |field|
        next if field.read_only?
        count = channel_count(field.kind) || 0
        defaults = json_to_floats(field.kind, field.default) || default_floats(field.kind, count)
        field_label = field.label || field.key.gsub('_', ' ').split.map(&.capitalize).join(' ')
        result << AnimatableProperty.new(
          component_id: schema.id,
          component_label: comp_label,
          field_key: field.key,
          field_label: field_label,
          kind: field.kind,
          channels: count,
          default_values: defaults,
          minimum: field.minimum,
          maximum: field.maximum,
        )
      end
      result
    end

    private def transform3d_properties(schema : Schema) : Array(AnimatableProperty)
      comp_label = schema.label || "Transform 3D"
      [
        AnimatableProperty.new(Transform3D::TYPE, comp_label, "position", "Position", FieldKind::Vector3, 3, [0.0, 0.0, 0.0], nil, nil),
        AnimatableProperty.new(Transform3D::TYPE, comp_label, "rotation", "Rotation", FieldKind::Vector3, 3, [0.0, 0.0, 0.0], nil, nil),
        AnimatableProperty.new(Transform3D::TYPE, comp_label, "scale", "Scale", FieldKind::Vector3, 3, [1.0, 1.0, 1.0], 0.01, 1000.0),
      ]
    end

    # Include dependencies that do not have their own keyed track.
    def binding_paths(clip : Garnet::Animation::PropertyClip) : Array(String)
      paths = clip.tracks.map(&.path)
      clip.links.each do |link|
        paths << link.target << link.source
        paths.concat(link.inputs.values)
      end
      clip.sprite.try &.attachments.each_key { |id| paths << "#{id}/garnet.transform3d.position" if id.starts_with?('@') }
      paths.uniq!
    end

    # Returns all animatable properties across every schema registered in *registry*
    # (built-in and custom user components), excluding `garnet.animator` itself.
    def all_animatable_properties(registry : Registry) : Array(AnimatableProperty)
      props = [] of AnimatableProperty
      registry.schemas.each do |schema|
        next if schema.id == AnimatorData::TYPE
        props.concat(animatable_properties(schema))
      end
      props.sort_by! { |prop| {prop.component_id == Transform3D::TYPE ? 0 : 1, prop.component_label, prop.field_label} }
      props
    end

    # Converts a serialized JSON field value into numeric track channel values.
    def json_to_floats(kind : FieldKind, value : JSON::Any?) : Array(Float64)?
      return unless value
      return bool_to_floats(value) if kind.boolean?
      return scalar_to_floats(value) if kind.number? || kind.integer? || kind.time_span?
      return vector_to_floats(kind, value) if channel_count(kind)
      nil
    end

    private def bool_to_floats(value : JSON::Any) : Array(Float64)?
      flag = value.as_bool?
      flag.nil? ? nil : [flag ? 1.0 : 0.0]
    end

    private def scalar_to_floats(value : JSON::Any) : Array(Float64)?
      num = value.as_f? || value.as_i64?.try(&.to_f64)
      num ? [num] : nil
    end

    private def vector_to_floats(kind : FieldKind, value : JSON::Any) : Array(Float64)?
      arr = value.as_a? || return
      nums = arr.compact_map { |item| item.as_f? || item.as_i64?.try(&.to_f64) }
      return if nums.empty?
      nums << 1.0 if kind.color? && nums.size == 3
      nums
    end

    # Converts sampled numeric track values back into a validated JSON value for *kind*.
    def floats_to_json(kind : FieldKind, values : Array(Float64), minimum : Float64? = nil,
                       maximum : Float64? = nil) : JSON::Any
      case kind
      when .boolean?, .integer?, .number?, .time_span?
        scalar_to_json(kind, values.first? || 0.0, minimum, maximum)
      when .color?      then color_to_json(values)
      when .quaternion? then quaternion_to_json(values)
      when .i_vec2?     then int_vec_to_json(values, 2, minimum, maximum)
      else                   float_vec_to_json(values, channel_count(kind) || values.size, minimum, maximum)
      end
    end

    private def scalar_to_json(kind : FieldKind, raw : Float64, minimum : Float64?, maximum : Float64?) : JSON::Any
      return JSON::Any.new(raw >= 0.5) if kind.boolean?
      clamped = clamp_value(raw, minimum, maximum)
      kind.integer? ? JSON::Any.new(clamped.round.to_i64) : JSON::Any.new(clamped)
    end

    private def color_to_json(values : Array(Float64)) : JSON::Any
      JSON::Any.new((0...4).map do |idx|
        fallback = idx == 3 ? 1.0 : 0.0
        JSON::Any.new((values[idx]? || fallback).clamp(0.0, 1.0))
      end)
    end

    private def quaternion_to_json(values : Array(Float64)) : JSON::Any
      x, y, z, w = values[0]? || 0.0, values[1]? || 0.0, values[2]? || 0.0, values[3]? || 1.0
      len = ::Math.sqrt(x * x + y * y + z * z + w * w)
      x, y, z, w = len < 1e-6 ? {0.0, 0.0, 0.0, 1.0} : {x / len, y / len, z / len, w / len}
      JSON::Any.new([JSON::Any.new(x), JSON::Any.new(y), JSON::Any.new(z), JSON::Any.new(w)])
    end

    private def int_vec_to_json(values : Array(Float64), count : Int32, minimum : Float64?, maximum : Float64?) : JSON::Any
      JSON::Any.new((0...count).map { |idx| JSON::Any.new(clamp_value(values[idx]? || 0.0, minimum, maximum).round.to_i64) })
    end

    private def float_vec_to_json(values : Array(Float64), count : Int32, minimum : Float64?, maximum : Float64?) : JSON::Any
      JSON::Any.new((0...count).map { |idx| JSON::Any.new(clamp_value(values[idx]? || 0.0, minimum, maximum)) })
    end

    # Resolves a track path into `{child_node?, component_id, field_key}`.
    def resolve_track_path(path : String) : Tuple(String?, String, String)?
      child : String? = nil
      rest = path
      if slash = path.rindex('/')
        child = path[0...slash]
        rest = path[(slash + 1)..]
      end

      case rest
      when "position", "subject.position" then return {child, Transform3D::TYPE, "position"}
      when "rotation", "subject.rotation" then return {child, Transform3D::TYPE, "rotation"}
      when "scale", "subject.scale"       then return {child, Transform3D::TYPE, "scale"}
      end

      dot = rest.rindex('.') || return
      comp_id = rest[0...dot]
      field_key = rest[(dot + 1)..]
      return if comp_id.empty? || field_key.empty?
      {child, comp_id, field_key}
    end

    # A clip can be reused across registries. Keep unresolved tracks intact
    # and report them to the author instead of silently dropping them.
    def issues(clip : Garnet::Animation::PropertyClip, registry : Registry) : Array(String)
      arities = clip.tracks.to_h { |track| {track.path, track.held? ? 0 : track.arity} }
      clip.links.each { |link| arities[link.target] = link.output_size(arities[link.source]) }
      arities.compact_map do |path, arity|
        next if path.starts_with?('$')
        issue = binding_issue(path, arity, registry)
        issue ? "#{path} · #{issue}" : nil
      end
    end

    private def binding_issue(path, arity, registry) : String?
      _, id, key = resolve_track_path(path) || return "Unknown path"
      return transform_issue(key, arity) if id == Transform3D::TYPE
      schema = registry.schema?(id) || return "Unknown component"
      field = schema.fields.find(&.key.==(key)) || return "Unknown field"
      return "Read only" if field.read_only? || id == AnimatorData::TYPE || !registry.live_editable?(id)
      "Wrong channel count" if arity > 0 && channel_count(field.kind) != arity
    end

    private def transform_issue(key, arity) : String?
      return if arity == 3 && key.in?("position", "rotation", "scale")
      return if arity == 1 && key.in?("x", "y", "z", "rx", "ry", "rz", "sx", "sy", "sz")
      "Invalid transform channel"
    end

    # Human-readable short label for a track path using *registry* schemas when available.
    def display_label(path : String, registry : Registry? = nil) : String
      resolved = resolve_track_path(path) || return path
      child, comp_id, field_key = resolved
      comp_label = comp_id
      field_label = field_key
      if reg = registry
        if schema = reg.schema?(comp_id)
          comp_label = schema.label || comp_id
          if field = schema.fields.find(&.key.==(field_key))
            field_label = field.label || field_key
          end
        end
      end
      prefix = child ? "#{child}/" : ""
      "#{prefix}#{comp_label}.#{field_label}"
    end

    def base_channels(root : Garnet::Entity, path : String, registry : Registry, cache, entities = nil) : Array(Float64)?
      child, id, key = resolve_track_path(path) || return
      target = resolve_target(root, child, nil, entities)
      return if target.nil? || target.dead?
      schema = registry.schema?(id) || return
      values = cache[{target.id.to_u64, id}] ||= read_base_values(target, schema, registry)
      if id == Transform3D::TYPE
        keys = case key
               when "position" then Transform3D::POSITION
               when "rotation" then Transform3D::ROTATION
               when "scale"    then Transform3D::SCALE
               end
        return keys.map { |k| values[k].as_f } if keys
      end
      field = schema.fields.find(&.key.==(key)) || return
      json_to_floats(field.kind, values[key]?)
    end

    # Applies sampled track values `{track_path => Array(Float64)}` to *root*
    # (and matching child entities when paths include `"child/..."`).
    #
    # Uses a zero-allocation fast path for `garnet.transform3d` and falls back
    # to generic `Registry` schema binding for every other built-in or custom
    # component.
    def apply_samples(
      root : Garnet::Entity,
      samples : Hash(String, Array(Float64)),
      registry : Registry,
      *,
      diagnostics : Set(String)? = nil,
      held : Hash(String, JSON::Any) = {} of String => JSON::Any,
      children : Hash(String, Garnet::Entity)? = nil,
      base_cache : Hash(Tuple(UInt64, String), Registry::Values)? = nil,
      entities : Hash(String, Garnet::Entity)? = nil,
    ) : Nil
      return if root.dead? || (samples.empty? && held.empty?)
      if issues = diagnostics
        samples.each { |path, values| check_binding(root, path, values.size, registry, children, entities, issues) }
        held.each_key { |path| check_binding(root, path, 0, registry, children, entities, issues) }
      end
      grouped = {} of Tuple(Garnet::Entity, String) => Hash(String, Array(Float64))

      samples.each do |path, values|
        next if path.starts_with?('$')
        resolved = resolve_track_path(path) || next
        child_name, comp_id, field_key = resolved
        target = resolve_target(root, child_name, children, entities)
        next if target.nil? || target.dead?
        key = {target, comp_id}
        bucket = grouped[key] ||= {} of String => Array(Float64)
        bucket[field_key] = values
      end

      literals = group_literals(root, children, held, grouped, entities)

      grouped.each do |(target, comp_id), fields|
        if comp_id == Transform3D::TYPE
          apply_transform3d(target, fields)
        else
          apply_generic_component(target, comp_id, fields, registry, base_cache, entities, literals[{target, comp_id}]?, diagnostics)
        end
      end
    end

    private def check_binding(root, path, arity, registry, children, entities, issues)
      return if path.starts_with?('$')
      if issue = binding_issue(path, arity, registry)
        issues << "#{path} · #{issue}"
      elsif child = resolve_track_path(path).try(&.[0])
        target = resolve_target(root, child, children, entities)
        issues << "#{path} · Missing target #{child}" if target.nil? || target.dead?
      end
    end

    private def group_literals(root, children, held, grouped, entities)
      literals = {} of Tuple(Garnet::Entity, String) => Registry::Values
      held.each do |path, value|
        child, component, field = resolve_track_path(path) || next
        target = resolve_target(root, child, children, entities)
        next if target.nil? || target.dead?
        key = {target, component}
        grouped[key] ||= {} of String => Array(Float64)
        (literals[key] ||= Registry::Values.new)[field] = value
      end
      literals
    end

    private def apply_transform3d(entity : Garnet::Entity, fields : Hash(String, Array(Float64))) : Nil
      current = if existing = entity[S::Transform3D]?
                  Transform3D.from(existing)
                else
                  Transform3D.new
                end
      px, py, pz = current.position.x, current.position.y, current.position.z
      rx, ry, rz = current.rotation.x, current.rotation.y, current.rotation.z
      sx, sy, sz = current.scale.x, current.scale.y, current.scale.z
      if vals = fields["position"]?
        px, py, pz = vals[0].to_f32, vals[1].to_f32, vals[2].to_f32 if vals.size >= 3
      end
      if vals = fields["rotation"]?
        rx, ry, rz = vals[0].to_f32, vals[1].to_f32, vals[2].to_f32 if vals.size >= 3
      end
      if vals = fields["scale"]?
        if vals.size >= 3
          sx, sy, sz = vals[0].to_f32, vals[1].to_f32, vals[2].to_f32
        end
      end
      fields["x"]?.try(&.first?).try { |val| px = val.to_f32 }
      fields["y"]?.try(&.first?).try { |val| py = val.to_f32 }
      fields["z"]?.try(&.first?).try { |val| pz = val.to_f32 }
      fields["rx"]?.try(&.first?).try { |val| rx = val.to_f32 }
      fields["ry"]?.try(&.first?).try { |val| ry = val.to_f32 }
      fields["rz"]?.try(&.first?).try { |val| rz = val.to_f32 }
      fields["sx"]?.try(&.first?).try { |val| sx = val.to_f32 }
      fields["sy"]?.try(&.first?).try { |val| sy = val.to_f32 }
      fields["sz"]?.try(&.first?).try { |val| sz = val.to_f32 }
      entity << Transform3D.new(
        V.new(px, py, pz),
        V.new(rx, ry, rz),
        V.new(sx.clamp(0.01_f32, 1000_f32), sy.clamp(0.01_f32, 1000_f32), sz.clamp(0.01_f32, 1000_f32)),
      ).component
    end

    private def apply_generic_component(
      entity : Garnet::Entity,
      comp_id : String,
      fields : Hash(String, Array(Float64)),
      registry : Registry,
      base_cache : Hash(Tuple(UInt64, String), Registry::Values)?,
      entities : Hash(String, Garnet::Entity)?,
      literals : Registry::Values?,
      diagnostics : Set(String)?,
    ) : Nil
      return if comp_id == AnimatorData::TYPE
      schema = registry.schema?(comp_id) || return
      cache_key = {entity.id.to_u64, comp_id}
      base = if cache = base_cache
               cache[cache_key] ||= read_base_values(entity, schema, registry)
             else
               read_base_values(entity, schema, registry)
             end
      values = (registry.live_values(entity, comp_id) || base).dup
      changed = false
      literals.try &.each do |name, value|
        info = schema.fields.find(&.key.==(name)) || next
        next if info.read_only?
        values[name] = value
        changed = true
      end
      fields.each do |field_key, nums|
        info = schema.fields.find(&.key.==(field_key)) || next
        next if info.read_only? || channel_count(info.kind) != nums.size
        values[field_key] = floats_to_json(info.kind, nums, info.minimum, info.maximum)
        changed = true
      end
      return unless changed
      write_component(registry, entity, comp_id, values, entities, diagnostics)
    end

    private def write_component(registry, entity, comp_id, values, entities, diagnostics)
      unless registry.apply_live_entity(entity, comp_id, values, entities || {} of String => Garnet::Entity)
        diagnostics.try(&.add("#{comp_id} · Cannot apply live values"))
      end
    rescue ex : Error | ArgumentError | KeyError
      diagnostics.try(&.add("#{comp_id} · #{ex.message}"))
    end

    private def read_base_values(entity : Garnet::Entity, schema : Schema, registry : Registry) : Registry::Values
      if live = registry.live_values(entity, schema.id)
        return live
      end
      defaults = Registry::Values.new
      schema.fields.each do |field|
        if val = field.default
          defaults[field.key] = val
        end
      end
      defaults
    end

    # @id is absolute within the owning scene. Legacy short names only
    # resolve when unambiguous, with exact descendant IDs taking precedence.
    def resolve_target(root, child, children, entities) : Garnet::Entity?
      return root unless child
      return children[child] if children && children.has_key?(child)
      if child.starts_with?('@')
        id = child.lchop
        return entities[id]? if entities
        owner = root[SceneNode]? || return
        branch = root
        while (parent = branch.parent) && parent[SceneNode]?.try(&.scene) == owner.scene
          branch = parent
        end
        return branch if branch[SceneNode]?.try(&.id) == id
        return find_child(branch, id, owner.scene)
      end
      find_child(root, child)
    end

    private def find_child(root, name, serial = nil) : Garnet::Entity?
      pending = root.children.to_a.dup
      match = nil
      multiple = false
      while child = pending.pop?
        pending.concat(child.children.to_a)
        node = child[SceneNode]? || next
        next if serial && node.scene != serial
        return child if node.id == name
        next if serial || !node.id.ends_with?(".#{name}")
        multiple = true if match
        match = child
      end
      multiple ? nil : match
    end

    private def default_floats(kind : FieldKind, count : Int32) : Array(Float64)
      case kind
      when .color?      then [1.0, 1.0, 1.0, 1.0]
      when .quaternion? then [0.0, 0.0, 0.0, 1.0]
      else                   Array(Float64).new(count, 0.0)
      end
    end

    private def clamp_value(value : Float64, minimum : Float64?, maximum : Float64?) : Float64
      result = value
      result = minimum if minimum && result < minimum
      result = maximum if maximum && result > maximum
      result
    end
  end

  # Runtime library of animation clips (`.anim.json`) and state machines
  # (`.animgraph.json`) published from the project's asset library for both
  # editor Preview and standalone built games.
  class AnimationLibrary
    alias A = Garnet::Animation

    getter clips = {} of String => A::PropertyClip
    @registered_rigs = {} of String => Model::RigMotion
    @loaded_rigs = {} of String => Model::RigMotion?
    @rig_root : String?
    @rig_failures = {} of String => String
    @rig_source : Proc(String, String?)?

    def register_rig(reference : String, asset : Model::Asset) : Nil
      @registered_rigs[reference] = Model::RigMotion.new(asset)
      @revision &+= 1
    end

    def rig_source(@rig_root : String? = nil, &resolve : String -> String?) : Nil
      @rig_failures.clear
      @loaded_rigs.clear
      @rig_source = resolve
      @revision &+= 1
    end

    def rig?(reference : String) : Model::RigMotion?
      if rig = @registered_rigs[reference]?
        return rig
      end
      if message = @rig_failures[reference]?
        raise ArgumentError.new(message)
      end
      @loaded_rigs.fetch(reference) do
        @loaded_rigs[reference] = load_rig(reference)
      rescue error : Exception
        message = @rig_failures[reference] = error.message || "Unreadable rig #{reference}"
        raise ArgumentError.new(message)
      end
    end

    def self.rig_resource(root : String, path : String) : String
      file = File.realpath(path)
      relative = Path[file].relative_to(Path[root])
      raise ArgumentError.new("Model resource outside project") if relative.absolute? || relative.parts.first? == ".."
      file
    end

    private def load_rig(reference : String) : Model::RigMotion?
      {% if Garnet.has_constant?(:GLTF) %}
        path = @rig_source.try(&.call(reference)) || return
        base = File.realpath(File.dirname(path))
        root = File.realpath(@rig_root || base)
        path = AnimationLibrary.rig_resource(root, path)
        decoder = {% if Garnet::Graphics.has_constant?(:STBDecoder) %}Garnet::Graphics::STBDecoder.new{% else %}nil{% end %}
        asset = Garnet::GLTF.load(Garnet::Content::FileSource.new(path),
          resolve: ->(uri : String) : Garnet::Content::Source {
            file = AnimationLibrary.rig_resource(root, File.expand_path(uri, base))
            Garnet::Content::FileSource.new(file)
          }, decoder: decoder)
        Model::RigMotion.new(asset)
      {% else %}
        nil
      {% end %}
    end

    getter graphs = {} of String => A::AnimationGraph
    getter revision : UInt64 = 0_u64

    def clear : Nil
      @rig_failures.clear
      @registered_rigs.clear
      @loaded_rigs.clear
      @clips.clear
      @graphs.clear
      @revision &+= 1
    end

    def register_clip(reference : String, clip : A::PropertyClip, *, path : String? = nil) : Nil
      @clips[reference] = clip
      @clips[clip.name] ||= clip
      if path
        @clips[path] = clip
        @clips[File.basename(path, ".anim.json")] ||= clip
      end
      @revision &+= 1
    end

    def register_graph(reference : String, graph : A::AnimationGraph, *, path : String? = nil) : Nil
      @graphs[reference] = graph
      @graphs[path] = graph if path
      @revision &+= 1
    end

    def clip?(reference : String) : A::PropertyClip?
      return if reference.empty?
      @clips[reference]?
    end

    def graph?(reference : String) : A::AnimationGraph?
      return if reference.empty?
      @graphs[reference]?
    end

    # Rebuild aliases without clearing project rigs. Open editor documents
    # already contain validated, immutable clips and graphs.
    def replace_documents(&) : Nil
      @clips.clear
      @graphs.clear
      @revision &+= 1
      yield
    end

    # Replaces all clips and graphs from `{reference => {json, path?}}` maps.
    def publish(
      clip_sources : Hash(String, Tuple(String, String?)),
      graph_sources : Hash(String, Tuple(String, String?)),
    ) : Hash(String, String)
      errors = {} of String => String
      @clips.clear
      @graphs.clear
      clip_sources.each do |ref, (json, path)|
        register_clip(ref, A::PropertyClip.from_json(json), path: path)
      rescue ex : Exception
        errors[ref] = ex.message || ex.class.name
      end
      graph_sources.each do |ref, (json, path)|
        register_graph(ref, A::AnimationGraph.from_json(json), path: path)
      rescue ex : Exception
        errors[ref] = ex.message || ex.class.name
      end
      @revision &+= 1
      errors
    end
  end

  # Register typed receivers with project schemas. Sandbox previews only validate.
  class Registry
    alias AnimationCue = Garnet::Animation::FiredEvent
    record CueHandler, type_name : String, invoke : Proc(Garnet::Entity?, AnimationCue, String?), template : JSON::Any?

    # Derive defaults only for types with an unambiguous editor. Other payloads
    # can supply a validated example or stay in the structured JSON editor.
    def self.cue_template(type : T.class) : JSON::Any? forall T
      {% if T == Bool %}
        JSON::Any.new(false)
      {% elsif T == String %}
        JSON::Any.new("")
      {% elsif T < Int %}
        JSON::Any.new(0_i64)
      {% elsif T < Float %}
        JSON::Any.new(0.0)
      {% elsif T < NamedTuple %}
        fields = {} of String => JSON::Any
        {% for key, value in T %}
          fields[{{ key.stringify }}] = cue_template({{ value }}) || return nil
        {% end %}
        JSON::Any.new(fields)
      {% else %}
        nil
      {% end %}
    end

    getter animation_cues = {} of Tuple(String, String) => CueHandler

    def on_animation_cue(receiver : String, name : String, type : T.class, *, example : T? = nil, &handle : Garnet::Entity, AnimationCue, T ->) : Nil forall T
      key = {receiver, name}
      raise ArgumentError.new("Empty cue name or receiver") if receiver.strip.empty? || name.strip.empty?
      raise ArgumentError.new("Duplicate animation cue #{receiver}.#{name}") if @animation_cues.has_key?(key)
      invoke = ->(entity : Garnet::Entity?, event : AnimationCue) {
        begin
          value = T.from_json(event.data.to_json)
        rescue ex : JSON::ParseException | TypeCastError | ArgumentError | OverflowError
          "#{receiver}.#{name} expected #{type.name} · #{ex.message}"
        else
          handle.call(entity, event, value) if entity
          nil
        end
      }
      template = example.nil? ? Registry.cue_template(type) : JSON.parse(example.to_json)
      @animation_cues[key] = CueHandler.new(type.name, invoke, template)
    end

    def route_animation_cue(event : AnimationCue, entity : Garnet::Entity? = nil) : String?
      receiver = event.receiver || return
      handler = @animation_cues[{receiver, event.name}]? || return "Unknown animation cue #{receiver}.#{event.name}"
      handler.invoke.call(entity, event)
    end
  end

  # The sandbox and the game consume the same clock, layer samples and joint masks.
  class RigPlayback
    getter pose : Model::Pose?
    @player : Model::GraphPlayer?
    @revision = 0_u64

    def apply(entity, library, samples, diagnostics)
      return unless entity[Scene::Components::Model3D]?
      if samples.any? { |path, _| path.starts_with?(Model::RigMotion::PREFIX) }
        publish(entity, library, diagnostics) { |rig| rig.pose(samples) }
      else
        release(entity, library, diagnostics)
      end
    end

    private def release(entity, library, diagnostics)
      return unless @pose
      publish(entity, library, diagnostics, &.rest)
      @pose = nil
      @player = nil
    end

    private def has_motion?(samples, library)
      samples.any? { |sample| library.clip?(sample.clip).try { |clip| Model::RigMotion.rigged?(clip) } }
    end

    def graph(entity, library, graph, layers, diagnostics)
      return unless entity[Scene::Components::Model3D]?
      active = layers.any? do |layer|
        has_motion?(layer.to_samples, library) || layer.from_samples.try { |samples| has_motion?(samples, library) }
      end
      return release(entity, library, diagnostics) unless active
      publish(entity, library, diagnostics) do |rig|
        player = @player
        unless player && player.asset.same?(rig.asset) && player.graph.same?(graph) && @revision == library.revision
          @player = player = Model::GraphPlayer.new(rig.asset, graph, motions: library.clips)
          @revision = library.revision
        end
        player.evaluate_raw_pose(layers)
      end
    end

    def preview_pose(entity, library, pose : Model::Pose, diagnostics)
      publish(entity, library, diagnostics) { |_| pose }
    end

    private def publish(entity, library, diagnostics, &)
      model = entity[Scene::Components::Model3D]? || return
      rig = library.rig?(model.asset) || raise ArgumentError.new("No skeleton for #{model.asset}")
      @pose = pose = yield rig
      draws = pose.draws
      return if draws.empty?
      unless model.scale == 1_f32 && model.casts_shadow?
        scale = Math::Mat4.identity.scale(model.scale, model.scale, model.scale)
        draws = draws.map do |draw|
          material = model.casts_shadow? ? draw.material : without_shadow(draw.material)
          Graphics::Draw3D.new(draw.mesh, scale * draw.transform, material: material, surface: draw.surface,
            skin: draw.skin, highlighted: draw.highlighted?, morph_weights: draw.morph_weights)
        end
      end
      entity << Scene::Components::Drawables3D.new(draws)
    rescue ex : ArgumentError | IO::Error | KeyError
      diagnostics << (ex.message || "Invalid skeleton")
    end

    private def without_shadow(m : Garnet::Graphics::Material3D) : Garnet::Graphics::Material3D
      return m unless m.casts_shadow?
      Garnet::Graphics::Material3D.new(
        m.tint, m.texture, m.sampler, m.alpha, m.cutoff, m.unlit?, m.double_sided?,
        region: m.region, program: m.program, parameters: m.parameters, casts_shadow: false,
        physical: m.physical, outline_pixels: m.outline_pixels, outline_distance: m.outline_distance,
        soft_depth: m.soft_depth, reads_scene_depth: m.reads_scene_depth?, depth_write: m.depth_write?,
        receives_planar_reflection: m.receives_planar_reflection?, uv_set: m.uv_set,
        lightmap: m.lightmap, vertex: m.vertex,
      )
    end
  end

  # Mutable runtime state held by an Animator ECS component.
  class AnimatorState
    getter rig = RigPlayback.new
    alias A = Garnet::Animation

    property? playing : Bool
    property time : Float64 = 0.0
    getter recent_events = [] of A::FiredEvent
    property direction : String = "down"
    property animation_set : String?
    property overrides = {} of String => String
    property trace_capacity = 0
    property evaluator : A::GraphEvaluator? = nil
    getter pending_floats = {} of String => Float64
    getter pending_bools = {} of String => Bool
    getter pending_ints = {} of String => Int32
    getter pending_triggers = [] of String
    property loaded_revision : UInt64 = 0_u64
    property loaded_source : Tuple(String, String, String?)? = nil
    getter diagnostics = Set(String).new
    getter rest_channels = {} of String => Array(Float64)
    getter base_cache = {} of Tuple(UInt64, String) => Registry::Values

    def initialize(@playing : Bool = true)
    end
  end

  # Preview and gameplay share the same blend, layer and held-value policy.
  module PropertyMixer
    extend self
    alias A = Garnet::Animation

    def held_values(clip : A::PropertyClip, time : Float64, direction : String = "down") : Registry::Values
      held = clip.held_values(time, wrap: false)
      pose = clip.sprite_pose(time, direction, wrap: false) || return held
      held["garnet.flipbook3d.texture_asset"] = JSON::Any.new(pose.texture)
      held["garnet.flipbook3d.columns"] = JSON::Any.new(pose.columns.to_i64)
      held["garnet.flipbook3d.rows"] = JSON::Any.new(pose.rows.to_i64)
      held["garnet.flipbook3d.row"] = JSON::Any.new(pose.row.to_i64)
      held["garnet.flipbook3d.frame"] = JSON::Any.new(pose.frame.column.to_i64)
      held["garnet.flipbook3d.pivot_x"] = JSON::Any.new(pose.pivot[0])
      held["garnet.flipbook3d.pivot_y"] = JSON::Any.new(pose.pivot[1])
      crop = pose.frame.region || {0.0, 0.0, 0.0, 0.0}
      %w[x y width height].each_with_index { |key, index| held["garnet.flipbook3d.crop_#{key}"] = JSON::Any.new(crop[index]) }
      held["garnet.flipbook3d.playing"] = JSON::Any.new(false)
      held["garnet.flipbook3d.flip_x"] = JSON::Any.new(pose.mirror)
      held
    end

    # Resolve the same held sprite as the mixer, including transition switch
    # points and higher layer overrides.
    def sprite(layers, clips, direction)
      layers.reverse_each do |layer|
        next if layer.weight < 0.5_f32 || influence(layer, "garnet.flipbook3d.frame") < 0.5
        group = layer.blend_alpha < layer.switch_at ? (layer.from_samples || layer.to_samples) : layer.to_samples
        sample = group.max_by?(&.weight) || next
        clip = clips[sample.clip]? || next
        return clip.sprite_pose(sample.time, direction, wrap: false) if clip.sprite
      end
      nil
    end

    # @ targets are scene IDs. Plain names are rig endpoints supplied by
    # gameplay (e.g. a rope mesh), sampled with SpritePose#attachment.
    def place_props(entity, pose, entities, diagnostics, camera = nil)
      return unless pose && pose.attachments.any? { |id, _| id.starts_with?('@') }
      sprite = entity[Scene::Components::Flipbook3D]? || return
      camera ||= entity.world.try(&.first?(Scene::Components::Camera3D)).try(&.first)
      scene = Scene.new
      frame = scene.drawable_transform_3d(entity, camera)
      pose.attachments.each do |key, name|
        next unless key.starts_with?('@')
        target = AnimationBinding.resolve_target(entity, key, nil, entities)
        if !target || target.dead? || !target[Scene::Components::Transform3D]? || ancestor?(entity, target)
          diagnostics << "Invalid prop #{key}"
          next
        end
        point = pose.attachment(key, sprite.width, sprite.height)
        unless point
          diagnostics << "#{key} · no #{name} on frame #{pose.index + 1}"
          next
        end
        position = frame.transform_point(Math::Vec3.new(point[0].to_f32, point[1].to_f32, 0))
        if parent = target.parent
          inverse = scene.world_transform_3d(parent).inverse_affine_3d?
          unless inverse
            diagnostics << "#{key} · singular parent"
            next
          end
          position = inverse.transform_point(position)
        end
        target.mut(Scene::Components::Transform3D).position = position
      end
    end

    private def ancestor?(entity, target)
      while entity
        return true if entity.same?(target)
        entity = entity.parent
      end
      false
    end

    # Optional snapshots for the inspector. Do not retain any history in
    # normal gameplay. Property weights are namespaced separately from bones.
    record Contribution, layer : String, path : String, before : Array(Float64), after : Array(Float64), weight : Float64

    private def influence(layer, path)
      factor = layer.mask.try(&.weights["property:#{path}"]?) || 1_f32
      layer.weight.to_f64 * factor
    end

    def sample(layers : Array(A::LayerEvaluation), clips : Hash(String, A::PropertyClip), direction : String = "down", *, contributions : Array(Contribution)? = nil, diagnostics : Set(String)? = nil, entities : Hash(String, Garnet::Entity)? = nil, rest = {} of String => Array(Float64), entity : Garnet::Entity? = nil, registry : Registry? = nil, cache = {} of Tuple(UInt64, String) => Registry::Values) : Tuple(Hash(String, Array(Float64)), Registry::Values)
      merged = rest.dup
      active = Set(String).new
      held = Registry::Values.new
      layers.each do |layer_eval|
        layer_samples, coverage = sample_layer(layer_eval, clips, diagnostics)
        mix_held(layer_eval, clips, held, direction)
        layer_samples.each do |path, vals|
          next if path.starts_with?('$')
          active << path
          base = rest[path]? || (AnimationBinding.base_channels(entity, path, registry, cache, entities) if entity && registry)
          base = Array.new(vals.size, 0.0) unless base && base.size == vals.size
          rest[path] = base
          previous = merged[path]? || base
          next unless previous.size == vals.size
          weight = influence(layer_eval, path)
          merged[path] = Array.new(vals.size) do |idx|
            delta = layer_eval.additive ? vals[idx] : vals[idx] - previous[idx] * coverage[path]
            previous[idx] + weight * delta
          end
          contributions.try(&.push(Contribution.new(layer_eval.layer, path, previous, merged[path], weight)))
        end
      end
      # Restore a disappearing channel once, then release it to gameplay.
      rest.reject! { |path, _| !active.includes?(path) }
      {merged, held}
    end

    private def mix_held(layer_eval, clips, held, direction)
      if layer_eval.weight >= 0.5_f32
        group = layer_eval.blend_alpha < layer_eval.switch_at ? (layer_eval.from_samples || layer_eval.to_samples) : layer_eval.to_samples
        if dominant = group.max_by?(&.weight)
          if clip = clips[dominant.clip]?
            held_values(clip, dominant.time, direction).each do |path, value|
              held[path] = value if influence(layer_eval, path) >= 0.5
            end
          end
        end
      end
    end

    private def sample_layer(layer, clips, diagnostics)
      sums = {} of String => Array(Float64)
      coverage = Hash(String, Float64).new(0.0)
      alpha = layer.from_samples ? layer.blend_alpha.to_f64 : 1.0
      layer.from_samples.try { |group| accumulate(group, clips, 1.0 - alpha, sums, coverage, diagnostics) }
      accumulate(layer.to_samples, clips, alpha, sums, coverage, diagnostics)
      {sums, coverage}
    end

    private def accumulate(samples, clips, factor, sums, coverage, diagnostics)
      samples.each do |sample|
        weight = factor * sample.weight
        next unless weight > 0
        clip = clips[sample.clip]? || next
        clip.sample(sample.time, wrap: false, diagnostics: diagnostics).each do |path, values|
          sum = sums[path] ||= Array.new(values.size, 0.0)
          next unless sum.size == values.size
          values.each_with_index { |value, index| sum[index] += weight * value }
          coverage[path] += weight
        end
      end
    end
  end

  # Live ECS component driving an animation clip or state machine on an entity
  # (and its children) in both Scenes Preview and built standalone games.
  struct Animator < Garnet::Component
    alias A = Garnet::Animation

    getter clip : String
    getter graph : String
    getter? autoplay : Bool
    getter speed : Float32
    getter? loop : Bool
    getter state : AnimatorState

    def initialize(
      @clip : String = "",
      @graph : String = "",
      @autoplay : Bool = true,
      @speed : Float32 = 1.0_f32,
      @loop : Bool = true,
      state : AnimatorState? = nil,
    )
      @state = state || AnimatorState.new(@autoplay)
    end

    def playing? : Bool
      @state.playing?
    end

    def time : Float64
      @state.time
    end

    def face(direction : String)
      @state.direction = direction
    end

    def override_motions(slots : Hash(String, String))
      @state.overrides = slots.dup
      @state.loaded_source = nil
    end

    def record(capacity : Int32) : Nil
      raise ArgumentError.new("Invalid trace capacity") if capacity < 0
      @state.trace_capacity = capacity
      @state.evaluator.try(&.record(capacity))
    end

    def recent_events : Array(A::FiredEvent)
      @state.recent_events
    end

    def evaluator : A::GraphEvaluator?
      @state.evaluator
    end

    def play : Nil
      @state.playing = true
    end

    def pause : Nil
      @state.playing = false
    end

    def stop : Nil
      @state.playing = false
      @state.time = 0.0
    end

    def set_float(name : String, value : Float64) : Nil
      @state.pending_floats[name] = value
      @state.evaluator.try &.set_float(name, value)
    end

    def set_bool(name : String, value : Bool) : Nil
      @state.pending_bools[name] = value
      @state.evaluator.try &.set_bool(name, value)
    end

    def set_int(name : String, value : Int32) : Nil
      @state.pending_ints[name] = value
      @state.evaluator.try &.set_int(name, value)
    end

    def fire_trigger(name : String) : Nil
      @state.pending_triggers << name
      @state.evaluator.try &.fire_trigger(name)
    end

    def active_state(layer : String = "base") : String?
      @state.evaluator.try &.current_state(layer)
    end

    # Advances the animator by *dt* seconds and writes sampled tracks to *entity*.
    protected def step(
      entity : Garnet::Entity,
      dt : Float64,
      library : AnimationLibrary,
      registry : Registry,
      entities : Hash(String, Garnet::Entity)? = nil,
    ) : Nil
      @state.recent_events.clear
      return unless @state.playing? && dt > 0.0
      @state.diagnostics.clear
      scaled_dt = dt * @speed.to_f64
      return if scaled_dt <= 0.0

      if !@graph.empty?
        step_graph(entity, scaled_dt, library, registry, entities)
      elsif !@clip.empty?
        step_clip(entity, scaled_dt, library, registry, entities)
      end
    end

    private def step_clip(
      entity : Garnet::Entity,
      dt : Float64,
      library : AnimationLibrary,
      registry : Registry,
      entities : Hash(String, Garnet::Entity)?,
    ) : Nil
      clip_data = library.clip?(@clip) || return
      prev = @state.time
      next_time = prev + dt
      looping = @loop && clip_data.looping?
      end_time = looping ? next_time : next_time.clamp(0.0, clip_data.duration)
      emit_clip_events(clip_data.crossed_events(prev, end_time))
      @state.time = looping ? end_time % clip_data.duration : end_time
      @state.playing = false if !looping && end_time >= clip_data.duration
      samples = clip_data.sample(@state.time, wrap: false, diagnostics: @state.diagnostics)
      @state.rig.apply(entity, library, samples, @state.diagnostics)
      AnimationBinding.apply_samples(entity, samples, registry, base_cache: @state.base_cache, diagnostics: @state.diagnostics, entities: entities,
        held: PropertyMixer.held_values(clip_data, @state.time, @state.direction))
      if clip_data.sprite.try(&.attachments.empty?) == false
        PropertyMixer.place_props(entity, clip_data.sprite_pose(@state.time, @state.direction, wrap: false), entities, @state.diagnostics)
      end
    end

    private def step_graph(
      entity : Garnet::Entity,
      dt : Float64,
      library : AnimationLibrary,
      registry : Registry,
      entities : Hash(String, Garnet::Entity)?,
    ) : Nil
      graph_data = library.graph?(@graph) || return
      source_key = {@graph, @clip, @state.animation_set}
      if (name = @state.animation_set) && !graph_data.sets.has_key?(name)
        @state.diagnostics << "Unknown animation set #{name}"
        return
      end
      if @state.evaluator.nil? || @state.loaded_revision != library.revision || @state.loaded_source != source_key
        rebuild_evaluator(graph_data, library)
        @state.loaded_revision = library.revision
        @state.loaded_source = source_key
      end
      eval = @state.evaluator || return
      flush_pending_parameters(eval)
      eval.advance(dt.seconds).each { |fired| @state.recent_events << fired }
      layers = eval.evaluate
      @state.rig.graph(entity, library, graph_data, layers, @state.diagnostics)
      samples, held = PropertyMixer.sample(layers, library.clips, @state.direction, diagnostics: @state.diagnostics, entities: entities, rest: @state.rest_channels, entity: entity, registry: registry, cache: @state.base_cache)
      AnimationBinding.apply_samples(entity, samples, registry, base_cache: @state.base_cache, diagnostics: @state.diagnostics, entities: entities, held: held)
      PropertyMixer.place_props(entity, PropertyMixer.sprite(layers, library.clips, @state.direction), entities, @state.diagnostics)
    end

    private def rebuild_evaluator(graph_data : A::AnimationGraph, library : AnimationLibrary) : Nil
      fresh = A::GraphEvaluator.new(graph_data, clips: library.clips, overrides: @state.overrides, animation_set: @state.animation_set)
      fresh.record(@state.trace_capacity)
      if prev = @state.evaluator
        graph_data.parameters.each do |defn|
          next unless prev.graph.parameters.any? { |old| old.name == defn.name && old.kind == defn.kind }
          case defn.kind
          when .float? then fresh.set_float(defn.name, prev.parameters.float(defn.name))
          when .bool?  then fresh.set_bool(defn.name, prev.parameters.bool(defn.name))
          when .int?   then fresh.set_int(defn.name, prev.parameters.int(defn.name))
          end
        end
      end
      @state.evaluator = fresh
    end

    private def flush_pending_parameters(eval : A::GraphEvaluator) : Nil
      @state.pending_floats.each { |name, val| eval.set_float(name, val) }
      @state.pending_bools.each { |name, val| eval.set_bool(name, val) }
      @state.pending_ints.each { |name, val| eval.set_int(name, val) }
      @state.pending_triggers.each { |name| eval.fire_trigger(name) }
      @state.pending_floats.clear
      @state.pending_bools.clear
      @state.pending_ints.clear
      @state.pending_triggers.clear
    end

    private def emit_clip_events(events : Array(A::ClipEvent)) : Nil
      events.each do |event|
        @state.recent_events << A::FiredEvent.from_event("clip", @clip, event)
      end
    end
  end

  # Authored schema for `garnet.animator`, attaching a clip (`.anim.json`) or
  # state machine (`.animgraph.json`) from the asset library onto any scene node.
  @[Component(id: "garnet.animator", version: 1, label: "Animator", category: "Animation",
    description: "Plays an animation clip (.anim.json) or state machine (.animgraph.json) on this node and its children")]
  struct AnimatorData
    include Authored

    TYPE = "garnet.animator"

    @[Property(asset: "anim", label: "Clip", doc: "Single animation clip (.anim.json) to play")]
    getter clip : String? = nil

    @[Property(asset: "animgraph", label: "State Machine", doc: "Animation state machine (.animgraph.json); overrides Clip when set")]
    getter graph : String? = nil

    @[Property(label: "Animation set")]
    getter animation_set : String = ""

    @[Property(label: "Autoplay")]
    getter? autoplay : Bool = true

    @[Property(min: 0.0, max: 10.0, step: 0.1, label: "Speed")]
    getter speed : Float32 = 1.0_f32

    @[Property(label: "Loop")]
    getter? loop : Bool = true

    @[Property(label: "Sprite direction")]
    getter direction : String = "down"

    def initialize(@clip = nil, @graph = nil, @autoplay = true, @speed = 1.0_f32, @loop = true, @direction = "down", @animation_set = "")
    end

    def component : Animator
      Animator.new(clip || "", graph || "", autoplay?, speed, loop?).tap do |animator|
        animator.face(direction)
        animator.state.animation_set = animation_set.presence
      end
    end

    def self.register(registry : Registry) : Nil
      return if registry.schema?(TYPE)
      registry.register(AnimatorData, Animator, live: true) { |data| data.component }
    end
  end

  # Runtime ECS plugin that advances all `Animator` components each frame using
  # the world's `AnimationLibrary` and `SceneData::Registry`.
  class AnimatorPlugin
    include Garnet::Plugin

    @registry : Registry?

    def initialize(@registry : Registry? = nil)
    end

    def build(world : Garnet::World) : Nil
      world.resource(AnimationLibrary) { AnimationLibrary.new }
      explicit_registry = @registry
      world.schedule.add(:update, order: -20, name: "garnet.animator.update") do |active_world, delta|
        dt = delta.to_f64
        next if dt <= 0.0
        library = active_world.resource?(AnimationLibrary) || next
        registry = explicit_registry || active_world.resource?(Registry) || next
        entities = {% if Garnet::SceneData.has_constant?(:SceneManager) %}
                     active_world.resource?(SceneManager).try(&.instance).try(&.entities)
                   {% else %}
                     nil
                   {% end %}
        trace = active_world.resource?(PropertyTrace) if active_world.schedule.boundary_probe
        active_world.query(Animator) do |entity, animator|
          trace.try(&.between_animators)
          animator.step(entity, dt, library, registry, entities)
          trace.try(&.animated(animator, library))
          animator.recent_events.each do |event|
            break if entity.dead?
            registry.route_animation_cue(event, entity).try { |issue| animator.state.diagnostics << issue }
          end
        end
      end
    end
  end
end
