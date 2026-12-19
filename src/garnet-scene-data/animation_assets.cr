require "json"
require "garnet-animation"
require "./asset_document"

module Garnet::SceneData
  # Reading operation fields, shared by the animation document kinds.
  module AnimationFields
    extend self

    def object(item : JSON::Any) : Hash(String, JSON::Any)
      item.as_h? || raise Error.new("Operation must be a JSON object", code: "invalid_json")
    end

    def string(obj : Hash(String, JSON::Any), key : String) : String
      val = obj[key]? || raise Error.new("Missing #{key}", code: "missing_property", path: key)
      val.as_s? || raise Error.new("#{key} must be a string", code: "invalid_value", path: key)
    end

    def float(obj : Hash(String, JSON::Any), key : String) : Float64
      val = obj[key]? || raise Error.new("Missing #{key}", code: "missing_property", path: key)
      number(val, key)
    end

    def float?(obj : Hash(String, JSON::Any), key : String) : Float64?
      obj[key]?.try { |val| val.raw.nil? ? nil : number(val, key) }
    end

    def number(val : JSON::Any, key : String) : Float64
      result = val.as_f? || val.as_i64?.try(&.to_f64) || raise Error.new("#{key} must be a number", code: "invalid_value", path: key)
      raise Error.new("#{key} must be finite", code: "invalid_value", path: key) unless result.finite?
      result
    end

    def int(obj : Hash(String, JSON::Any), key : String) : Int32
      val = obj[key]? || raise Error.new("Missing #{key}", code: "missing_property", path: key)
      val.as_i? || raise Error.new("#{key} must be an integer", code: "invalid_value", path: key)
    end

    def bool(obj : Hash(String, JSON::Any), key : String) : Bool
      val = obj[key]? || raise Error.new("Missing #{key}", code: "missing_property", path: key)
      raw = val.as_bool?
      raise Error.new("#{key} must be a boolean", code: "invalid_value", path: key) if raw.nil?
      raw
    end

    def array(obj : Hash(String, JSON::Any), key : String) : Array(JSON::Any)
      val = obj[key]? || raise Error.new("Missing #{key}", code: "missing_property", path: key)
      val.as_a? || raise Error.new("#{key} must be an array", code: "invalid_value", path: key)
    end

    def schema(title : String, ops : Enumerable(String)) : JSON::Any
      JSON.parse({
        "$schema" => "https://json-schema.org/draft/2020-12/schema",
        "title"   => title,
        "type"    => "array",
        "items"   => {
          "type"       => "object",
          "required"   => ["op"],
          "properties" => {"op" => {"enum" => ops.to_a}, "revision" => {"type" => "integer", "minimum" => 0}},
        },
      }.to_json)
    end
  end

  # Undo, redo and revision guards for the animation documents, which
  # use track-level history for retiming and snapshots for general edits.
  abstract class SnapshotAssetDocument < AssetDocument
    HISTORY_LIMIT = 200

    getter revision : UInt64 = 0_u64
    private alias Snapshot = JSON::Any | Animation::PropertyTrack
    @undo = [] of Snapshot
    @redo = [] of Snapshot

    # Replaces the document's value with the one *tree* holds.
    protected abstract def restore(tree : JSON::Any) : Nil

    def undo : Bool
      replay(@undo, @redo)
    end

    def redo : Bool
      replay(@redo, @undo)
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    protected def check_revision(expected : UInt64?) : Nil
      return unless expected && expected != @revision
      raise Error.new("#{kind} document revision has changed", code: "revision_conflict",
        expected: expected.to_s, actual: @revision.to_s)
    end

    # Runs one operation's revision guard (an op may carry `revision`).
    protected def check_operation_revision(obj : Hash(String, JSON::Any)) : Nil
      if rev = obj["revision"]?.try(&.as_i?)
        check_revision(rev.to_u64)
      end
    end

    protected def record(before : Snapshot) : Nil
      @undo << before
      @undo.shift if @undo.size > HISTORY_LIMIT
      @redo.clear
      @revision += 1
    end

    protected def swap_track(track : Animation::PropertyTrack) : Animation::PropertyTrack
      raise Error.new("Track history requires a clip", code: "invalid_value")
    end

    private def replay(from : Array(Snapshot), into : Array(Snapshot)) : Bool
      snapshot = from.last? || return false
      if snapshot.is_a?(Animation::PropertyTrack)
        into << swap_track(snapshot)
      else
        previous = tree
        restore(snapshot)
        into << previous
      end
      from.pop
      @revision += 1
      true
    end
  end

  # An editable `.anim.json` property/bone curve clip (`kind: "anim"`, an
  # `Animation::PropertyClip`). Each `#apply_json` batch is atomic and one
  # undo step. Operations:
  #
  # | `op` | Fields |
  # | --- | --- |
  # | `set_name`, `set_duration`, `set_loop` | `name`, `duration`, `loop` |
  # | `add_track` | `path`, `keyframes` |
  # | `set_track` | `path`, `keyframes` (replaces the track's keys; adds the track if missing) |
  # | `rename_track` | `path`, `to` |
  # | `remove_track` | `path` |
  # | `set_keyframe` | `path`, `time`, `values`, optional `easing`, `control`, `tangents` |
  # | `remove_keyframe` | `path`, `time` |
  # | `set_pose_key` | `time`, `values` (`{path: [numbers]}`), optional `easing`: keys several tracks at once |
  # | `remove_keys`, `move_keys`, `scale_keys` | `keys` (`[{path, time}]`), `offset`; `factor`, optional `pivot` |
  # | `set_easing` | `keys`, `easing`, optional `control` |
  # | `set_tangents` | `keys`, `mode`, optional `component`, `in_slope`, `out_slope`, `in_weight`, `out_weight` |
  # | `paste_keys` | `clipboard` (from `Animation::ClipEdits.copy_keys`), `time` |
  # | `add_event`, `remove_event` | `time`, `name`, optional `payload` |
  # | `set_events` | `events` (replaces them all) |
  # | `add_marker`, `remove_marker` | `name`, `time` |
  # | `set_marker` | `name`, optional `time`, `to` (a new name) |
  # | `set_markers` | `markers` |
  # | `replace_document` | `value` |
  class AnimClipDocument < SnapshotAssetDocument
    KIND       = "anim"
    OPERATIONS = %w[set_name set_duration set_loop set_frame_rate set_sprite set_link remove_link add_track set_track rename_track rebind_target remove_track set_keyframe
      remove_keyframe set_pose_key remove_keys move_keys scale_keys arrange_keys transform_values splice_time set_easing set_tangents paste_keys add_event
      remove_event set_events add_marker remove_marker set_marker set_markers replace_document]

    private alias F = AnimationFields
    private alias A = Animation

    getter clip : A::PropertyClip

    def initialize(source : String | JSON::Any)
      @clip = begin
        A::PropertyClip.from_json(source)
      rescue ex : ArgumentError | JSON::ParseException
        raise Error.new(ex.message || "Invalid animation clip", code: "invalid_value")
      end
    end

    def self.blank(name : String = "clip", duration : Float64 = 1.0, looping : Bool = true) : self
      new(A::PropertyClip.new(name, duration, looping: looping).to_json_any)
    end

    # The operations that turn clip *from* into clip *to*: whole tracks,
    # events and markers that differ, so an editor that edits a copy of the
    # clip stores the result as one batch.
    def self.operations(from : A::PropertyClip, to : A::PropertyClip) : Array(JSON::Any)
      ops = [] of JSON::Any
      op = ->(name : String, fields : Hash(String, JSON::Any)) { ops << JSON::Any.new({"op" => JSON::Any.new(name)}.merge(fields)) }
      op.call("set_name", {"name" => JSON::Any.new(to.name)}) unless from.name == to.name
      op.call("set_duration", {"duration" => JSON::Any.new(to.duration)}) unless from.duration == to.duration
      op.call("set_loop", {"loop" => JSON::Any.new(to.looping?)}) unless from.looping? == to.looping?
      op.call("set_frame_rate", {"frame_rate" => JSON::Any.new(to.frame_rate)}) unless from.frame_rate == to.frame_rate
      if from.links != to.links || from.sprite != to.sprite
        return [JSON::Any.new({"op" => JSON::Any.new("replace_document"), "value" => to.to_json_any})]
      end
      previous = from.tracks.to_h { |track| {track.path, track} }
      current = to.tracks.map(&.path).to_set
      previous.each_key do |path|
        op.call("remove_track", {"path" => JSON::Any.new(path)}) unless current.includes?(path)
      end
      to.tracks.each do |track|
        old = previous[track.path]?
        next if track.same?(old)
        value = track.to_json_any
        next if old.try(&.to_json_any) == value
        op.call("set_track", {"path" => JSON::Any.new(track.path), "keyframes" => value["keyframes"]})
      end
      unless from.events.map(&.to_json_any) == to.events.map(&.to_json_any)
        op.call("set_events", {"events" => JSON::Any.new(to.events.map(&.to_json_any))})
      end
      unless from.markers.map(&.to_json_any) == to.markers.map(&.to_json_any)
        op.call("set_markers", {"markers" => JSON::Any.new(to.markers.map(&.to_json_any))})
      end
      ops
    end

    def kind : String
      KIND
    end

    def tree : JSON::Any
      @clip.to_json_any
    end

    def validate : Nil
      A::PropertyClip.from_json(tree)
    rescue ex : ArgumentError
      raise Error.new(ex.message || "Invalid animation clip", code: "invalid_value")
    end

    def metadata : Hash(String, JSON::Any)
      {
        "name"     => JSON::Any.new(@clip.name),
        "duration" => JSON::Any.new(@clip.duration),
        "loop"     => JSON::Any.new(@clip.looping?),
        "tracks"   => JSON::Any.new(@clip.tracks.map { |track| JSON::Any.new(track.path) }),
        "events"   => JSON::Any.new(@clip.events.size.to_i64),
        "markers"  => JSON::Any.new(@clip.markers.map { |marker| JSON::Any.new(marker.name) }),
      }
    end

    # Local drags don't need a serialized replace_document inverse. Keep
    # the original immutable track and share every other channel.

    def retime(ref : A::KeyRef, offset : Float64)
      track = @clip.track?(ref.path) || raise ArgumentError.new("Missing track")
      @clip = A::ClipEdits.move_keys(@clip, [ref], offset)
      record(track)
    end

    protected def swap_track(track : A::PropertyTrack) : A::PropertyTrack
      old = @clip.track?(track.path) || raise ArgumentError.new("Missing track")
      @clip = @clip.with(tracks: @clip.tracks.map { |item| item.same?(old) ? track : item })
      old
    end

    # Compare immutable tracks independently. Returning the last modified
    # key to its saved time must not serialize every other key to prove
    # the file is clean. Metadata includes mutable sprite and driver data.
    record SavedClip, metadata : JSON::Any, tracks : Array(A::PropertyTrack)

    def saved_clip : SavedClip
      SavedClip.new(clip_metadata, @clip.tracks.dup)
    end

    def changed_from?(saved : SavedClip) : Bool
      return true unless saved.tracks.size == @clip.tracks.size
      @clip.tracks.each_with_index do |track, index|
        old = saved.tracks[index]
        next if old.same?(track)
        return true unless old.path == track.path && old.keyframes == track.keyframes
      end
      saved.metadata != clip_metadata
    end

    private def clip_metadata
      attributes = @clip.with(tracks: [] of A::PropertyTrack, links: [] of A::PropertyLink).to_json_any
      attributes.as_h["links"] = JSON::Any.new(@clip.links.map(&.to_json_any))
      attributes
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      check_revision(expected_revision)
      before = tree
      clip = @clip
      operations.each_with_index do |item, index|
        clip = apply_one(clip, item)
      rescue ex : ArgumentError | JSON::ParseException
        raise Error.new(ex.message || "Invalid animation clip operation", code: "invalid_value", path: "operations.#{index}")
      end
      @clip = clip
      record(before)
      [JSON::Any.new({"op" => JSON::Any.new("replace_document"), "value" => before})]
    end

    protected def restore(tree : JSON::Any) : Nil
      @clip = A::PropertyClip.from_json(tree)
    end

    private def apply_one(clip : A::PropertyClip, item : JSON::Any) : A::PropertyClip
      obj = F.object(item)
      check_operation_revision(obj)
      op = obj["op"]?.try(&.as_s?) || raise Error.new("Operation requires op", code: "missing_property", path: "op")
      timing_op(clip, op, obj) || meta_op(clip, op, obj) || track_op(clip, op, obj) || key_op(clip, op, obj) || keys_op(clip, op, obj) ||
        event_op(clip, op, obj) || marker_op(clip, op, obj) ||
        raise Error.new("Unknown anim operation #{op}", code: "invalid_value", path: "op", actual: op)
    end

    private def timing_op(clip, op, obj)
      case op
      when "arrange_keys"     then A::ClipEdits.arrange(clip, keys(clip, obj), F.string(obj, "mode"))
      when "transform_values" then A::ClipEdits.transform_values(clip, keys(clip, obj), F.float(obj, "scale"), F.float(obj, "offset"))
      when "splice_time"      then A::ClipEdits.splice(clip, F.float(obj, "time"), F.float(obj, "delta"))
      end
    end

    private def set_sheet(clip, obj)
      raw = obj["sprite"]? || raise ArgumentError.new("Expected sprite or null")
      sprite = A::SpriteSequence.from_json(raw.to_json) unless raw.raw.nil?
      clip.with(sprite: sprite)
    end

    private def meta_op(clip : A::PropertyClip, op : String, obj : Hash(String, JSON::Any)) : A::PropertyClip?
      case op
      when "set_sprite"     then set_sheet(clip, obj)
      when "set_frame_rate" then clip.with(frame_rate: F.float(obj, "frame_rate"))
      when "set_link"
        link = A::PropertyLink.from_json_any(JSON::Any.new(obj))
        clip.with(links: clip.links.reject(&.target.==(link.target)) + [link])
      when "remove_link"
        target = F.string(obj, "target")
        clip.with(links: clip.links.reject(&.target.==(target)))
      when "set_name"         then clip.with(name: F.string(obj, "name"))
      when "set_duration"     then clip.with(duration: F.float(obj, "duration"))
      when "set_loop"         then clip.with(looping: F.bool(obj, "loop"))
      when "rebind_target"    then rebind(clip, F.string(obj, "from"), F.string(obj, "to"))
      when "replace_document" then A::PropertyClip.from_json(obj["value"]? || raise Error.new("replace_document requires value", code: "missing_property", path: "value"))
      end
    end

    # Rename an entire scene target atomically, including derived properties
    # and every formula input. Only exact IDs match, never a child or prefix.
    private def rebind(clip, from, to)
      remap = ->(path : String) do
        target, _, property = path.rpartition('/')
        target == "@#{from}" ? "@#{to}/#{property}" : path
      end
      tracks = clip.tracks.map { |track| A::PropertyTrack.new(remap.call(track.path), track.keyframes) }
      links = clip.links.map do |link|
        link.copy_with(source: remap.call(link.source), target: remap.call(link.target), inputs: link.inputs.transform_values { |value| remap.call(value) })
      end
      sheet = clip.sprite
      if sheet && sheet.attachments.has_key?("@#{from}")
        raise Error.new("Prop already attached", code: "duplicate", path: "to") if sheet.attachments.has_key?("@#{to}")
        sheet = A::SpriteSequence.from_json(sheet.to_json)
        sheet.attachments["@#{to}"] = sheet.attachments.delete("@#{from}") || raise ArgumentError.new("Missing attachment")
        return clip.with(tracks: tracks, links: links, sprite: sheet)
      end
      raise Error.new("No bindings for #{from}", code: "unknown_entity", path: "from") if tracks.map(&.path) == clip.tracks.map(&.path) && links == clip.links
      clip.with(tracks: tracks, links: links)
    end

    private def track_op(clip : A::PropertyClip, op : String, obj : Hash(String, JSON::Any)) : A::PropertyClip?
      case op
      when "add_track"
        track = A::PropertyTrack.from_json_any(JSON::Any.new(obj))
        raise Error.new("Track #{track.path} already exists", code: "duplicate", path: "tracks") if clip.track?(track.path)
        clip.with(tracks: clip.tracks + [track])
      when "set_track"
        track = A::PropertyTrack.from_json_any(JSON::Any.new(obj))
        tracks = clip.tracks.dup
        if index = tracks.index(&.path.==(track.path))
          tracks[index] = track
        else
          tracks << track
        end
        clip.with(tracks: tracks)
      when "rename_track"
        path, to = F.string(obj, "path"), F.string(obj, "to")
        track = require_track(clip, path)
        raise Error.new("Track #{to} already exists", code: "duplicate", path: "to") if path != to && clip.track?(to)
        links = clip.links.map do |link|
          inputs = link.inputs.transform_values { |value| value == path ? to : value }
          link.copy_with(source: link.source == path ? to : link.source, inputs: inputs)
        end
        clip.with(links: links, tracks: clip.tracks.map { |entry| entry.path == path ? A::PropertyTrack.new(to, track.keyframes) : entry })
      when "remove_track"
        path = F.string(obj, "path")
        require_track(clip, path)
        clip.with(tracks: clip.tracks.reject(&.path.==(path)))
      end
    end

    private def key_op(clip : A::PropertyClip, op : String, obj : Hash(String, JSON::Any)) : A::PropertyClip?
      case op
      when "set_keyframe"
        path = F.string(obj, "path")
        require_track(clip, path)
        A::ClipEdits.set_keyframe(clip, path, A::PropertyKeyframe.from_json_any(JSON::Any.new(obj)))
      when "remove_keyframe"
        path = F.string(obj, "path")
        time = F.float(obj, "time")
        require_key(clip, path, time)
        A::ClipEdits.remove_keys(clip, [A::KeyRef.new(path, time)])
      when "set_pose_key" then set_pose_key(clip, obj)
      when "remove_keys"  then A::ClipEdits.remove_keys(clip, keys(clip, obj))
      when "move_keys"    then A::ClipEdits.move_keys(clip, keys(clip, obj), F.float(obj, "offset"))
      when "scale_keys"   then A::ClipEdits.scale_keys(clip, keys(clip, obj), F.float(obj, "factor"), F.float?(obj, "pivot") || 0.0)
      when "set_easing"   then set_easing(clip, obj)
      when "set_tangents" then set_tangents(clip, obj)
      when "paste_keys"
        A::ClipEdits.paste_keys(clip, obj["clipboard"]? || raise(Error.new("paste_keys requires clipboard", code: "missing_property", path: "clipboard")),
          F.float(obj, "time"))[0]
      end
    end

    private def keys_op(clip : A::PropertyClip, op : String, obj : Hash(String, JSON::Any)) : A::PropertyClip?
      case op
      when "remove_keys"  then A::ClipEdits.remove_keys(clip, keys(clip, obj))
      when "move_keys"    then A::ClipEdits.move_keys(clip, keys(clip, obj), F.float(obj, "offset"))
      when "scale_keys"   then A::ClipEdits.scale_keys(clip, keys(clip, obj), F.float(obj, "factor"), F.float?(obj, "pivot") || 0.0)
      when "set_easing"   then set_easing(clip, obj)
      when "set_tangents" then set_tangents(clip, obj)
      end
    end

    private def event_op(clip : A::PropertyClip, op : String, obj : Hash(String, JSON::Any)) : A::PropertyClip?
      case op
      when "add_event" then clip.with(events: clip.events + [A::ClipEvent.from_json_any(JSON::Any.new(obj))])
      when "remove_event"
        name, time = F.string(obj, "name"), F.float(obj, "time")
        index = clip.events.index { |event| event.name == name && (event.time - time).abs < A::PropertyClip::TIME_EPSILON } ||
                raise Error.new("Unknown event #{name} at #{time}", code: "unknown_property", path: "events",
                  domain: KIND, domain_code: "unknown_event")
        events = clip.events.dup
        events.delete_at(index)
        clip.with(events: events)
      when "set_events" then clip.with(events: F.array(obj, "events").map { |entry| A::ClipEvent.from_json_any(entry) })
      end
    end

    private def marker_op(clip : A::PropertyClip, op : String, obj : Hash(String, JSON::Any)) : A::PropertyClip?
      case op
      when "add_marker"
        marker = A::ClipMarker.from_json_any(JSON::Any.new(obj))
        raise Error.new("Marker #{marker.name} already exists", code: "duplicate", path: "markers") if clip.marker_time(marker.name)
        clip.with(markers: clip.markers + [marker])
      when "remove_marker"
        name = F.string(obj, "name")
        require_marker(clip, name)
        clip.with(markers: clip.markers.reject(&.name.==(name)))
      when "set_marker"
        name = F.string(obj, "name")
        marker = require_marker(clip, name)
        updated = A::ClipMarker.new(F.float?(obj, "time") || marker.time, obj["to"]?.try(&.as_s?) || name)
        clip.with(markers: clip.markers.map { |entry| entry.name == name ? updated : entry })
      when "set_markers" then clip.with(markers: F.array(obj, "markers").map { |entry| A::ClipMarker.from_json_any(entry) })
      end
    end

    private def set_pose_key(clip : A::PropertyClip, obj : Hash(String, JSON::Any)) : A::PropertyClip
      time = F.float(obj, "time")
      easing = obj["easing"]?.try(&.as_s?)
      values = obj["values"]?.try(&.as_h?) || raise Error.new("set_pose_key requires a values object", code: "missing_property", path: "values")
      values.each do |path, raw|
        numbers = (raw.as_a? || raise Error.new("#{path} values must be an array", code: "invalid_value", path: "values.#{path}"))
          .map { |val| F.number(val, "values.#{path}") }
        existing = clip.track?(path).try(&.keyframe?(time))
        frame = existing ? existing.copy_with(values: numbers) : A::PropertyKeyframe.new(time, numbers, easing || "curve")
        frame = frame.copy_with(easing: easing) if easing
        clip = A::ClipEdits.set_keyframe(clip, path, frame)
      end
      clip
    end

    private def set_easing(clip : A::PropertyClip, obj : Hash(String, JSON::Any)) : A::PropertyClip
      control = obj["control"]?.try(&.as_a?).try(&.map { |val| F.number(val, "control") })
      A::ClipEdits.set_easing(clip, keys(clip, obj), F.string(obj, "easing"), control)
    end

    private def set_tangents(clip : A::PropertyClip, obj : Hash(String, JSON::Any)) : A::PropertyClip
      raw = F.string(obj, "mode")
      mode = A::TangentMode.parse?(raw) || raise Error.new("Unknown tangent mode #{raw}", code: "invalid_value", path: "mode",
        expected: A::TangentMode.names.map(&.underscore).join(", "), actual: raw)
      A::ClipEdits.set_tangents(clip, keys(clip, obj), mode, component: obj["component"]?.try(&.as_i?),
        in_slope: F.float?(obj, "in_slope"), out_slope: F.float?(obj, "out_slope"),
        in_weight: F.float?(obj, "in_weight"), out_weight: F.float?(obj, "out_weight"))
    end

    private def keys(clip : A::PropertyClip, obj : Hash(String, JSON::Any)) : Array(A::KeyRef)
      F.array(obj, "keys").map_with_index do |entry, index|
        ref = begin
          A::KeyRef.from_json_any(entry)
        rescue ex : ArgumentError
          raise Error.new(ex.message || "Invalid key", code: "invalid_value", path: "keys.#{index}")
        end
        require_key(clip, ref.path, ref.time)
        ref
      end
    end

    private def require_track(clip : A::PropertyClip, path : String) : A::PropertyTrack
      clip.track?(path) || raise Error.new("Unknown track #{path}", code: "unknown_property", path: "tracks", actual: path,
        domain: KIND, domain_code: "unknown_track")
    end

    private def require_key(clip : A::PropertyClip, path : String, time : Float64) : A::PropertyKeyframe
      require_track(clip, path).keyframe?(time) ||
        raise Error.new("No keyframe at #{time} on #{path}", code: "unknown_property", path: "time", actual: time.to_s,
          domain: KIND, domain_code: "unknown_key")
    end

    private def require_marker(clip : A::PropertyClip, name : String) : A::ClipMarker
      clip.markers.find(&.name.==(name)) ||
        raise Error.new("Unknown marker #{name}", code: "unknown_property", path: "markers", actual: name,
          domain: KIND, domain_code: "unknown_marker")
    end
  end

  # `DocumentType` registering `.anim.json` clip assets (`kind: "anim"`).
  class AnimClipDocumentType < DocumentType
    def kind : String
      AnimClipDocument::KIND
    end

    def extensions : Array(String)
      [".anim.json"]
    end

    def open(registry : Registry, source : String | JSON::Any) : AssetDocument
      AnimClipDocument.new(source)
    end

    def create_blank(registry : Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : AssetDocument
      # A bake supplies a complete, validated document to the normal
      # atomic creation and import path.
      if source = options["source_clip"]?
        return AnimClipDocument.new(source)
      end
      name = options["name"]?.try(&.as_s?) || "clip"
      duration = options["duration"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) } || 1.0
      looping = options["loop"]?.try(&.as_bool?) != false
      AnimClipDocument.blank(name, duration, looping)
    end

    def importer(registry : Registry) : Content::Importer?
      Content::LoaderImporter(Animation::PropertyClip).new(kind, extensions) do |source, _|
        Animation::PropertyClip.from_json(source.open(&.gets_to_end))
      end
    end

    def error_codes : Hash(String, String)
      {
        "unknown_track"  => "A track path the clip doesn't have",
        "unknown_key"    => "No keyframe at that time on the track",
        "unknown_event"  => "No event with that name at that time",
        "unknown_marker" => "A marker name the clip doesn't have",
      }
    end

    def document_schema(registry : Registry, subschema : String? = nil) : JSON::Any
      JSON.parse(<<-JSON)
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "title": "Garnet animation clip asset",
          "type": "object",
          "required": ["version", "name", "duration", "tracks", "events"],
          "properties": {
            "version": {"const": 1},
            "name": {"type": "string"},
            "duration": {"type": "number", "exclusiveMinimum": 0},
            "loop": {"type": "boolean"},
            "frame_rate": {"type": "number", "minimum": 1, "maximum": 1000},
            "sprite": {
              "type": "object",
              "required": ["texture", "columns", "rows", "frames", "directions"],
              "properties": {
                "texture": {"type": "string"},
                "columns": {"type": "integer", "minimum": 1, "maximum": 32},
                "rows": {"type": "integer", "minimum": 1, "maximum": 32},
                "frames": {"type": "array", "minItems": 1, "items": {"type": "object", "required": ["column", "duration"]}},
                "directions": {"type": "object", "additionalProperties": {"type": "object", "required": ["row"]}}
              }
            },
            "links": {"type": "array", "items": {"type": "object", "required": ["source", "target"]}},
            "tracks": {"type": "array", "items": {"type": "object", "required": ["path", "keyframes"]}},
            "events": {"type": "array", "items": {"type": "object", "required": ["time", "name"]}},
            "markers": {"type": "array", "items": {"type": "object", "required": ["time", "name"]}}
          }
        }
        JSON
    end

    def operations_schema(registry : Registry) : JSON::Any
      AnimationFields.schema("Garnet animation clip operations", AnimClipDocument::OPERATIONS)
    end
  end

  # An editable `.animgraph.json` layered animation state machine with blend
  # spaces (`kind: "animgraph"`, an `Animation::AnimationGraph`). Each
  # `#apply_json` batch is atomic and one undo step. Operations:
  #
  # | `op` | Fields |
  # | --- | --- |
  # | `set_parameter` | `name`, `kind` (`float`, `bool`, `int`, `trigger`), optional `default` |
  # | `rename_parameter` | `name`, `to` (conditions and blend spaces follow) |
  # | `remove_parameter` | `name` |
  # | `add_layer` | a layer (`name`, `initial_state`, `states`, …) |
  # | `set_layer` | `name`, optional `weight`, `additive`, `to` (a new name) |
  # | `set_layer_mask` | `layer`, `mask` (or null) |
  # | `remove_layer` | `name` |
  # | `set_state` | `layer`, `name`, `motion`, optional `events`, `position` (kept when left out) |
  # | `rename_state` | `layer`, `name`, `to` (transitions and the initial state follow) |
  # | `set_initial_state` | `layer`, `state` |
  # | `set_graph_node_position` | `layer`, `state`, `position` (`[x, y]`) |
  # | `remove_state` | `layer`, `name` (its transitions go too) |
  # | `add_transition` | `layer`, `from` (omit for any state), `to`, `duration`, `conditions`, `has_exit_time`, `exit_time` |
  # | `set_transition` | `layer`, `index`, then the fields to change |
  # | `remove_transition` | `layer`, `index` |
  # | `replace_document` | `value` |
  class AnimGraphDocument < SnapshotAssetDocument
    KIND       = "animgraph"
    OPERATIONS = %w[set_machine remove_machine set_animation_set remove_animation_set set_parameter rename_parameter remove_parameter add_layer set_layer set_layer_mask remove_layer
      set_state rename_state set_initial_state set_graph_node_position remove_state add_transition set_transition
      move_transition remove_transition replace_document]
    TRANSITION_FIELDS = %w[from to duration conditions has_exit_time exit_time easing offset interruptible sync_phase sync_marker priority switch_at]

    private alias F = AnimationFields
    private alias A = Animation

    getter graph : A::AnimationGraph

    def initialize(source : String | JSON::Any)
      @graph = begin
        A::AnimationGraph.from_json(source)
      rescue ex : ArgumentError | JSON::ParseException
        raise Error.new(ex.message || "Invalid animation graph", code: "invalid_value")
      end
    end

    def self.blank(initial_clip : String = "idle") : self
      layer = A::GraphLayer.new("base", "idle", [A::StateNode.new("idle", A::StateMotion.clip(initial_clip), position: {0.0, 0.0})])
      new(A::AnimationGraph.new([] of A::ParameterDef, [layer]).to_json_any)
    end

    def kind : String
      KIND
    end

    def tree : JSON::Any
      @graph.to_json_any
    end

    def validate : Nil
      A::AnimationGraph.from_json(tree)
    rescue ex : ArgumentError
      raise Error.new(ex.message || "Invalid animation graph", code: "invalid_value")
    end

    def metadata : Hash(String, JSON::Any)
      {
        "parameters" => JSON::Any.new(@graph.parameters.map { |param| JSON::Any.new(param.name) }),
        "layers"     => JSON::Any.new(@graph.layers.map { |layer| JSON::Any.new(layer.name) }),
      }
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      check_revision(expected_revision)
      before = tree
      draft = before.as_h.transform_values(&.itself)
      operations.each_with_index do |item, index|
        draft = apply_one(draft, item)
        # Each step must still be a valid graph, so errors name their operation.
        A::AnimationGraph.from_json(JSON::Any.new(draft))
      rescue ex : ArgumentError
        raise Error.new(ex.message || "Invalid animation graph operation", code: "invalid_value", path: "operations.#{index}")
      end
      @graph = A::AnimationGraph.from_json(JSON::Any.new(draft))
      record(before)
      [JSON::Any.new({"op" => JSON::Any.new("replace_document"), "value" => before})]
    end

    protected def restore(tree : JSON::Any) : Nil
      @graph = A::AnimationGraph.from_json(tree)
    end

    # Operations edit the graph's JSON tree; the batch is parsed (and so
    # validated) after every step.
    private def apply_one(draft : Hash(String, JSON::Any), item : JSON::Any) : Hash(String, JSON::Any)
      obj = F.object(item)
      check_operation_revision(obj)
      op = obj["op"]?.try(&.as_s?) || raise Error.new("Operation requires op", code: "missing_property", path: "op")
      return replace(obj) if op == "replace_document"
      params = list(draft, "parameters")
      layers = list(draft, "layers")
      machines = list(draft, "machines")
      regions = machines.any?(&.["name"].==(obj["layer"]?)) ? machines : layers
      if parameter_op(op, obj, params, layers)
        if op == "rename_parameter"
          machines.map! { |region| rename_parameter_in(region, F.string(obj, "name"), F.string(obj, "to")) }
        end
      elsif !template_op(op, obj, draft, machines)
        layer_op(op, obj, layers) || state_op(op, obj, regions) || transition_op(op, obj, regions) ||
          raise Error.new("Unknown animgraph operation #{op}", code: "invalid_value", path: "op", actual: op)
      end
      draft["parameters"] = JSON::Any.new(params)
      draft["layers"] = JSON::Any.new(layers)
      draft["machines"] = JSON::Any.new(machines)
      draft
    end

    private def template_op(op, obj, draft, machines) : Bool
      case op
      when "set_machine"
        machine = A::GraphLayer.from_json_any(JSON::Any.new(obj))
        index = machines.index(&.["name"].==(machine.name))
        if index
          machines[index] = machine.to_json_any
        else
          machines << machine.to_json_any
        end
      when "remove_machine"
        machines.delete_at(find(machines, F.string(obj, "name"), "machines", "unknown_machine"))
      when "set_animation_set", "remove_animation_set"
        sets = draft["sets"]?.try(&.as_h.dup) || {} of String => JSON::Any
        name = F.string(obj, "name")
        if op == "remove_animation_set"
          sets.delete(name)
        else
          sets[name] = JSON::Any.new(F.object(obj["overrides"]? || JSON::Any.new(nil)))
        end
        draft["sets"] = JSON::Any.new(sets)
      else
        return false
      end
      true
    end

    private def replace(obj : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      value = obj["value"]? || raise Error.new("replace_document requires value", code: "missing_property", path: "value")
      A::AnimationGraph.from_json(value).to_json_any.as_h.transform_values(&.itself)
    end

    private def parameter_op(op : String, obj : Hash(String, JSON::Any), params : Array(JSON::Any), layers : Array(JSON::Any)) : Bool
      case op
      when "set_parameter"
        defn = A::ParameterDef.from_json_any(JSON::Any.new(obj)).to_json_any
        if index = params.index { |param| param["name"] == defn["name"] }
          params[index] = defn
        else
          params << defn
        end
      when "rename_parameter"
        name, to = F.string(obj, "name"), F.string(obj, "to")
        index = find(params, name, "parameters", "unknown_parameter")
        raise Error.new("Parameter #{to} already exists", code: "duplicate", path: "to") if name != to && params.any?(&.["name"].==(to))
        params[index] = with_field(params[index], "name", JSON::Any.new(to))
        layers.map! { |layer| rename_parameter_in(layer, name, to) }
      when "remove_parameter"
        params.delete_at(find(params, F.string(obj, "name"), "parameters", "unknown_parameter"))
      else
        return false
      end
      true
    end

    private def layer_op(op : String, obj : Hash(String, JSON::Any), layers : Array(JSON::Any)) : Bool
      case op
      when "add_layer"
        layer = A::GraphLayer.from_json_any(JSON::Any.new(obj)).to_json_any
        raise Error.new("Layer #{layer["name"]} already exists", code: "duplicate", path: "layers") if layers.any?(&.["name"].==(layer["name"]))
        layers << layer
      when "set_layer"
        index = find(layers, F.string(obj, "name"), "layers", "unknown_layer")
        layer = layers[index].as_h.dup
        F.float?(obj, "weight").try { |weight| layer["weight"] = JSON::Any.new(weight) }
        obj["additive"]?.try { |raw| layer["additive"] = JSON::Any.new(F.bool(obj, "additive")) unless raw.raw.nil? }
        if to = obj["to"]?.try(&.as_s?)
          raise Error.new("Layer #{to} already exists", code: "duplicate", path: "to") if layers.any? { |other| other["name"] == to && other != layers[index] }
          layer["name"] = JSON::Any.new(to)
        end
        layers[index] = JSON::Any.new(layer)
      when "set_layer_mask"
        index = find(layers, F.string(obj, "layer"), "layers", "unknown_layer")
        mask = obj["mask"]?.try { |val| val.raw.nil? ? nil : A::BoneMask.from_json_any(val).to_json_any }
        layer = layers[index].as_h.dup
        mask ? (layer["mask"] = mask) : layer.delete("mask")
        layers[index] = JSON::Any.new(layer)
      when "remove_layer"
        layers.delete_at(find(layers, F.string(obj, "name"), "layers", "unknown_layer"))
      else
        return false
      end
      true
    end

    private def state_op(op : String, obj : Hash(String, JSON::Any), layers : Array(JSON::Any)) : Bool
      case op
      when "set_state"
        edit_layer(layers, obj) do |layer|
          states = list(layer, "states")
          name = F.string(obj, "name")
          if index = states.index(&.["name"].==(name))
            merged = states[index].as_h.merge(obj)
            states[index] = A::StateNode.from_json_any(JSON::Any.new(merged)).to_json_any
          else
            states << A::StateNode.from_json_any(JSON::Any.new(obj)).to_json_any
          end
          layer["states"] = JSON::Any.new(states)
        end
      when "rename_state" then rename_state(obj, layers)
      when "set_initial_state"
        edit_layer(layers, obj) do |layer|
          state = F.string(obj, "state")
          find(list(layer, "states"), state, "state", "unknown_state")
          layer["initial_state"] = JSON::Any.new(state)
        end
      when "set_graph_node_position" then position_state(obj, layers)
      when "remove_state"
        name = F.string(obj, "name")
        edit_layer(layers, obj) do |layer|
          states = list(layer, "states")
          states.delete_at(find(states, name, "states", "unknown_state"))
          layer["states"] = JSON::Any.new(states)
          layer["transitions"] = JSON::Any.new(list(layer, "transitions").reject { |entry| entry["from"]? == name || entry["to"]? == name })
        end
      else
        return false
      end
      true
    end

    private def rename_state(obj : Hash(String, JSON::Any), layers : Array(JSON::Any)) : Nil
      name, to = F.string(obj, "name"), F.string(obj, "to")
      edit_layer(layers, obj) do |layer|
        states = list(layer, "states")
        index = find(states, name, "states", "unknown_state")
        raise Error.new("State #{to} already exists", code: "duplicate", path: "to") if name != to && states.any?(&.["name"].==(to))
        states[index] = with_field(states[index], "name", JSON::Any.new(to))
        layer["states"] = JSON::Any.new(states)
        layer["initial_state"] = JSON::Any.new(to) if layer["initial_state"] == name
        layer["transitions"] = JSON::Any.new(list(layer, "transitions").map do |transition|
          fields = transition.as_h.dup
          fields["from"] = JSON::Any.new(to) if fields["from"]? == name
          fields["to"] = JSON::Any.new(to) if fields["to"]? == name
          JSON::Any.new(fields)
        end)
      end
    end

    private def position_state(obj : Hash(String, JSON::Any), layers : Array(JSON::Any)) : Nil
      edit_layer(layers, obj) do |layer|
        states = list(layer, "states")
        index = find(states, F.string(obj, "state"), "state", "unknown_state")
        pair = F.array(obj, "position")
        raise Error.new("position needs two numbers", code: "invalid_value", path: "position") unless pair.size == 2
        states[index] = with_field(states[index], "position", JSON::Any.new(pair.map { |val| JSON::Any.new(F.number(val, "position")) }))
        layer["states"] = JSON::Any.new(states)
      end
    end

    private def transition_op(op : String, obj : Hash(String, JSON::Any), layers : Array(JSON::Any)) : Bool
      case op
      when "add_transition"
        edit_layer(layers, obj) do |layer|
          layer["transitions"] = JSON::Any.new(list(layer, "transitions") << A::Transition.from_json_any(JSON::Any.new(obj)).to_json_any)
        end
      when "set_transition"
        edit_layer(layers, obj) do |layer|
          transitions = list(layer, "transitions")
          index = transition_index(obj, transitions)
          fields = transitions[index].as_h.dup
          TRANSITION_FIELDS.each do |key|
            next unless value = obj[key]?
            value.raw.nil? ? fields.delete(key) : (fields[key] = value)
          end
          transitions[index] = A::Transition.from_json_any(JSON::Any.new(fields)).to_json_any
          layer["transitions"] = JSON::Any.new(transitions)
        end
      when "move_transition"
        edit_layer(layers, obj) do |layer|
          transitions = list(layer, "transitions")
          index = transition_index(obj, transitions)
          dest = F.int(obj, "to_index")
          raise Error.new("Invalid priority", code: "out_of_range") unless 0 <= dest < transitions.size
          transition = transitions.delete_at(index)
          transitions.insert(dest, transition)
          layer["transitions"] = JSON::Any.new(transitions)
        end
      when "remove_transition"
        edit_layer(layers, obj) do |layer|
          transitions = list(layer, "transitions")
          transitions.delete_at(transition_index(obj, transitions))
          layer["transitions"] = JSON::Any.new(transitions)
        end
      else
        return false
      end
      true
    end

    private def transition_index(obj : Hash(String, JSON::Any), transitions : Array(JSON::Any)) : Int32
      index = F.int(obj, "index")
      unless 0 <= index < transitions.size
        raise Error.new("Transition index #{index} out of range", code: "out_of_range", path: "index",
          expected: "0...#{transitions.size}", actual: index.to_s)
      end
      index
    end

    private def edit_layer(layers : Array(JSON::Any), obj : Hash(String, JSON::Any), & : Hash(String, JSON::Any) ->) : Nil
      index = find(layers, F.string(obj, "layer"), "layer", "unknown_layer")
      layer = layers[index].as_h.dup
      yield layer
      layers[index] = JSON::Any.new(layer)
    end

    private def rename_parameter_in(layer : JSON::Any, from : String, to : String) : JSON::Any
      rename = ->(node : JSON::Any, key : String) do
        fields = node.as_h.dup
        fields[key] = JSON::Any.new(to) if fields[key]? == from
        JSON::Any.new(fields)
      end
      fields = layer.as_h.dup
      fields["transitions"] = JSON::Any.new(list(fields, "transitions").map do |transition|
        conditions = (transition["conditions"]?.try(&.as_a?) || [] of JSON::Any).map { |cond| rename.call(cond, "parameter") }
        with_field(transition, "conditions", JSON::Any.new(conditions))
      end)
      fields["states"] = JSON::Any.new(list(fields, "states").map do |state|
        motion = state["motion"]
        motion = rename.call(motion, "parameter")
        motion = rename.call(motion, "parameter_x")
        motion = rename.call(motion, "parameter_y")
        if weights = motion["weights"]?
          motion = with_field(motion, "weights", JSON::Any.new(weights.as_a.map { |weight| weight == from ? JSON::Any.new(to) : weight }))
        end
        with_field(state, "motion", motion)
      end)
      JSON::Any.new(fields)
    end

    private def list(owner : Hash(String, JSON::Any), key : String) : Array(JSON::Any)
      owner[key]?.try(&.as_a?).try(&.dup) || [] of JSON::Any
    end

    private def with_field(node : JSON::Any, key : String, value : JSON::Any) : JSON::Any
      fields = node.as_h.dup
      fields[key] = value
      JSON::Any.new(fields)
    end

    private def find(entries : Array(JSON::Any), name : String, path : String, domain_code : String) : Int32
      entries.index(&.["name"]?.==(name)) ||
        raise Error.new("Unknown #{path.chomp('s')} #{name}", code: "unknown_property", path: path, actual: name,
          domain: KIND, domain_code: domain_code)
    end
  end

  # `DocumentType` registering `.animgraph.json` assets (`kind: "animgraph"`).
  class AnimGraphDocumentType < DocumentType
    def kind : String
      AnimGraphDocument::KIND
    end

    def extensions : Array(String)
      [".animgraph.json"]
    end

    def open(registry : Registry, source : String | JSON::Any) : AssetDocument
      AnimGraphDocument.new(source)
    end

    def create_blank(registry : Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : AssetDocument
      AnimGraphDocument.blank(options["clip"]?.try(&.as_s?) || "idle")
    end

    def importer(registry : Registry) : Content::Importer?
      Content::LoaderImporter(Animation::AnimationGraph).new(kind, extensions) do |source, _|
        Animation::AnimationGraph.from_json(source.open(&.gets_to_end))
      end
    end

    def error_codes : Hash(String, String)
      {
        "unknown_parameter" => "A parameter name the graph doesn't have",
        "unknown_layer"     => "A layer name the graph doesn't have",
        "unknown_state"     => "A state name the layer doesn't have",
      }
    end

    def document_schema(registry : Registry, subschema : String? = nil) : JSON::Any
      JSON.parse(<<-JSON)
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "title": "Garnet animation graph asset",
          "type": "object",
          "required": ["version", "parameters", "layers"],
          "properties": {
            "version": {"const": 1},
            "parameters": {"type": "array", "items": {"type": "object", "required": ["name", "kind"]}},
            "layers": {"type": "array", "items": {"type": "object", "required": ["name", "initial_state", "states"]}}
          }
        }
        JSON
    end

    def operations_schema(registry : Registry) : JSON::Any
      AnimationFields.schema("Garnet animation graph operations", AnimGraphDocument::OPERATIONS)
    end
  end
end
