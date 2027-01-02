require "../animation_assets"
require "./modes"
require "./sound_patch_document"
require "./sound_bus_trim"

module Garnet::Editor
  @[Plugin(id: "sound.documents")]
  class SoundDocuments < DocumentPlugin
    KINDS = %w[mixer sfxbank music soundpatch falloff]

    def register(documents : SceneData::DocumentRegistry) : Nil
      KINDS.each { |kind| documents.register(SoundDocumentType.new(kind)) }
    end
  end

  module MixWeights
    def self.parse(value : JSON::Any)
      values = value.as_h? || raise ArgumentError.new("Expected snapshot names and weights")
      values.transform_values do |weight|
        weight.as_f? || weight.as_i64?.try(&.to_f64) || raise ArgumentError.new("Expected numeric snapshot weights")
      end
    end
  end

  # Paths are relative to this mixer. A zone, parameter or bus may itself
  # have the same name as a snapshot, so only rewrite these leaf values.
  module SnapshotLinks
    def self.index(data)
      links = {} of String => Array(Array(String))
      data["parameters"]?.try &.as_h.each do |id, parameter|
        %w[from to].each do |field|
          (links[parameter[field].as_s] ||= [] of Array(String)) << ["parameters", id, field]
        end
      end
      if map = data["acoustics"]?
        (links[map["outside"].as_s] ||= [] of Array(String)) << ["acoustics", "outside"]
        map["zones"].as_h.each do |id, zone|
          (links[zone["snapshot"].as_s] ||= [] of Array(String)) << ["acoustics", "zones", id, "snapshot"]
        end
      end
      links
    end

    def self.redirect(data, source, destination)
      index(data)[source]?.try &.each do |path|
        parent = path[0...-1].reduce(data) { |node, key| node[key] }
        parent.as_h[path.last] = JSON::Any.new(destination)
      end
    end
  end

  class SoundDocumentType < SceneData::DocumentType
    getter kind : String

    def initialize(@kind : String)
    end

    def extensions : Array(String)
      [".#{kind}.json"]
    end

    def open(registry : SceneData::Registry, source : String | JSON::Any) : SceneData::AssetDocument
      SoundDocument.new(kind, source.is_a?(String) ? JSON.parse(source) : source)
    rescue error : JSON::ParseException
      raise SceneData::Error.new(error.message || "Invalid audio asset", code: "invalid_json")
    end

    def create_blank(registry : SceneData::Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : SceneData::AssetDocument
      case kind
      when "falloff"    then open(registry, Audio::Falloff.new.to_json_any)
      when "soundpatch" then open(registry, PatchGraph.starter)
      when "mixer"
        buses = %w[music sfx ambience dialogue].map { |name| Audio::BusConfig.new(name) }
        open(registry, Audio::MixerConfig.new(buses: buses).to_json_any)
      when "sfxbank"
        open(registry, Audio::SfxBank.new.to_json_any)
      else
        sound = options["sound"]?.try(&.as_s?) || raise SceneData::Error.new("Select a sound for the first stem")
        stem = Audio::MusicStem.new("Main", sound)
        state = Audio::MusicState.new("Default", {"Main" => 1_f32})
        open(registry, Audio::AdaptiveMusic.new(120.0, stems: [stem], states: {"Default" => state}, initial_state: "Default").to_json_any)
      end
    end

    def document_schema(registry : SceneData::Registry, subschema : String? = nil) : JSON::Any
      case kind
      when "falloff"
        unit = {type: "number", minimum: 0, maximum: 1}
        JSON.parse({type: "object", required: %w[format version inner], properties: {
          format: {const: Audio::Falloff::FORMAT}, version: {const: 1}, inner: {type: "number", minimum: 0, exclusiveMaximum: 1},
          curve: {type: "object", required: %w[early late], properties: {early: unit, late: unit, influence: unit}},
        }}.to_json)
      when "soundpatch" then PatchGraph.schema
      when "mixer"
        JSON.parse({type: "object", required: ["version"], properties: {version: {const: 1}, max_real_clips: clip_budget_schema, buses: {type: "array", items: {type: "object", properties: {clip_priority: clip_priority_schema}}}, master_gain: {type: "number", minimum: 0, maximum: 1}, master_effects: {type: "array"}, rack_presets: {type: "object", additionalProperties: chain_schema}, snapshots: {type: "object"}, parameters: {type: "object"}, acoustics: acoustic_schema}}.to_json)
      when "sfxbank"
        JSON.parse({type: "object", required: %w[format version groups], properties: {format: {const: "garnet-sfx-bank-v1"}, version: {const: 1}, groups: {type: "object", additionalProperties: {type: "object", properties: {mode: selection_schema, avoid_last: avoidance_schema, pattern: pattern_schema, max_voices: {type: "integer", minimum: 1}, voice_policy: voice_policy_schema, voice_release_ms: voice_release_schema}}}}}.to_json)
      else
        JSON.parse({type: "object", required: %w[format version stems states initial_state], properties: {format: {const: "garnet-adaptive-music-v1"}, version: {const: 1}, stems: {type: "array", minItems: 1}, states: {type: "object"}, initial_state: {type: "string"}, transitions: {type: "array", items: transition_schema}, playlist: playlist_schema}}.to_json)
      end
    end

    private def acoustic_schema
      vector = {type: "array", minItems: 3, maxItems: 3, items: {type: "number"}}
      positive = {type: "number", exclusiveMinimum: 0}
      {type: "object", required: %w[outside zones], properties: {
        outside: {type: "string"}, transition_ms: {type: "number", minimum: 0, maximum: 60000},
        zones: {type: "object", additionalProperties: {type: "object", required: %w[snapshot center],
                                                       oneOf: [{required: ["radius"]}, {required: ["half_size"]}],
                                                       properties: {snapshot: {type: "string"}, center: vector, radius: positive,
                                                                    half_size: {type: "array", minItems: 3, maxItems: 3, items: positive},
                                                                    priority: {type: "integer"}, fade: {type: "number", minimum: 0, description: "Inward blend distance, bounded by radius or smallest half size"}}}},
      }}
    end

    private def selection_schema
      {type: "string", enum: Audio::SelectionMode.values.map(&.wire_name), default: "weighted_no_repeat"}
    end

    private def avoidance_schema
      {type: "integer", minimum: 1, maximum: Int32::MAX, default: 1, description: "Recent entries excluded in shuffle and weighted_no_repeat, limited to one less than the entry count"}
    end

    private def voice_policy_schema
      {type: "string", enum: Audio::SfxGroup::VOICE_POLICIES, default: "reject", description: "How a full variation group handles its next trigger"}
    end

    private def voice_release_schema
      {type: "number", minimum: 0, maximum: 60000, description: "Fade duration in milliseconds for the outgoing voice. Zero stops immediately."}
    end

    private def pattern_schema
      {type: "object", properties: {
        count: {type: "integer", minimum: 0, maximum: 128, description: "Zero repeats until stopped"},
        interval: {type: "number", minimum: 0, maximum: 10, description: "Seconds, minimum 0.05 unless after_clip"},
        after_clip: {type: "boolean"}, delay: {type: "number", minimum: 0, maximum: 10},
        jitter: {type: "number", minimum: 0, maximum: 0.9}, seed: {type: "integer"},
        dynamics: {type: "object", required: ["interval"], properties: {
          interval: {type: "number", minimum: 0, maximum: 10, description: "Seconds at full intensity, minimum 0.05 unless after_clip"},
          gain_from: {type: "number", minimum: 0, maximum: 1}, gain_to: {type: "number", minimum: 0, maximum: 1},
          pitch_from: {type: "number", minimum: 0.1, maximum: 4}, pitch_to: {type: "number", minimum: 0.1, maximum: 4},
          curve: {enum: Audio::BankDynamics::CURVES.keys},
        }},
      }}
    end

    private def playlist_schema
      text = {type: "string", minLength: 1}
      positive = {type: "number", exclusiveMinimum: 0}
      {type: "object", required: ["sections"], properties: {
        loop: {type: "boolean"}, sections: {type: "array", minItems: 1, maxItems: Audio::MusicPlaylist::MAX_SECTIONS,
                                            items: {type: "object", required: %w[name sound bpm], properties: {
                                              name: text, sound: text, bpm: positive, entry_beats: {type: "number", minimum: 0}, length_beats: positive,
                                              fade_beats: {type: "number", minimum: 0, description: "Overlap in outgoing beats. Zero cuts."}, curve: {enum: Audio::MusicTransition::CURVES},
                                            }}},
      }}
    end

    private def transition_schema
      {type: "object", required: %w[from to], properties: {
        from: {type: "string"}, to: {type: "string"}, grid: {enum: Audio::MusicTransition::GRIDS},
        count: {type: "integer", minimum: 1, maximum: 1024}, curve: {enum: Audio::MusicTransition::CURVES},
        fade_beats: {type: "number", minimum: 0}, lead_beats: {type: "number", minimum: 0},
        accent: {type: "string"}, anchor: {type: "string"},
      }}
    end

    private def snapshot_control_schema(props, action)
      unit = {type: "number", minimum: 0, maximum: 1}
      text = {type: "string"}
      props.as_h["name"] = JSON.parse(text.to_json)
      props.as_h["control"] = JSON.parse({oneOf: [
        {type: "object", required: %w[kind bus], properties: {kind: {const: "gain"}, bus: text}},
        {type: "object", required: %w[kind bus target], properties: {kind: {const: "send"}, bus: text, target: text}},
        {type: "object", required: %w[kind bus index type param], properties: {kind: {const: "insert"}, bus: text, index: {type: "integer", minimum: 0}, type: text, param: text}},
      ]}.to_json)
      if action == "set_snapshot_value"
        props.as_h["value"] = JSON.parse({type: %w[number null], description: "Save this value or pass null to exclude the control and its curve."}.to_json)
        return
      end
      props.as_h["curve"] = JSON.parse({description: "Bézier handle heights at 1/3 and 2/3 of the fade. Pass null to inherit the transition easing.", oneOf: [
        {type: "null"}, {type: "object", required: %w[early late], properties: {early: unit, late: unit, influence: unit}},
      ]}.to_json)
    end

    private def sound_operations
      case kind
      when "falloff"    then {"set_inner" => %w[value], "set_curve" => %w[value], "reset_curve" => [] of String}
      when "soundpatch" then PatchGraph.operations
      when "mixer"
        {"set_clip_budget" => %w[value], "remove_clip_budget" => [] of String, "set_clip_priority" => %w[bus value], "set_acoustics" => %w[value], "remove_acoustics" => [] of String, "set_snapshot_curve" => %w[name control curve], "set_snapshot_value" => %w[name control value], "set_parameter" => %w[name from to], "remove_parameter" => %w[name], "set_duck" => %w[bus source], "remove_duck" => %w[bus],
         "add_bus" => %w[name], "group_buses" => %w[name buses], "trim_buses" => %w[buses db], "remove_bus" => %w[bus], "set_gain" => %w[bus gain], "set_parent" => %w[bus parent],
         "set_send" => %w[bus target gain], "remove_send" => %w[bus target], "capture_snapshot" => %w[name], "capture_blend" => %w[name weights],
         "rename_snapshot" => %w[name to], "duplicate_snapshot" => %w[name to], "remove_snapshot" => %w[name], "recall_snapshot" => %w[name], "add_effect" => %w[bus effect],
         "capture_rack_preset" => %w[bus name], "update_rack_preset" => %w[bus name], "remove_rack_preset" => %w[name],
         "apply_rack_preset" => %w[bus name], "insert_effects" => %w[bus effects],
         "set_effect" => %w[bus index effect], "remove_effect" => %w[bus index], "move_effect" => %w[bus index to]}
      when "sfxbank"
        {"set_group" => %w[name value], "remove_group" => %w[name], "set_selection" => %w[name mode], "set_voice_policy" => %w[name policy], "set_pattern" => %w[name value], "remove_pattern" => %w[name]}
      else
        {"set_playlist" => %w[value], "remove_playlist" => [] of String, "set_transition" => %w[value], "remove_transition" => %w[from to], "set_bus" => %w[bus], "set_tempo" => %w[bpm beats_per_bar], "set_stem" => %w[name value], "remove_stem" => %w[name],
         "set_state" => %w[name value], "remove_state" => %w[name], "set_initial_state" => %w[name]}
      end
    end

    private def clip_budget_schema
      {type: "integer", minimum: 1, maximum: Int32::MAX, description: "Maximum simultaneous audible PCM clips. Other clips continue silently."}
    end

    private def clip_priority_schema
      {type: "integer", minimum: Int32::MIN, maximum: Int32::MAX, description: "Higher priorities claim audible slots first. Defaults to zero."}
    end

    private def chain_schema
      {type: "array", minItems: 1, items: {type: "object", required: ["type"], properties: {
        type: {type: "string"}, params: {type: "object"}, bypassed: {type: "boolean"},
      }}}
    end

    private def rack_operation_schema(props, action)
      props.as_h["name"] = JSON.parse(%({"type":"string","minLength":1})) unless action == "insert_effects"
      return if action == "remove_rack_preset"
      props.as_h["bus"] = JSON.parse(%({"type":"string","minLength":1}))
      return unless action.in?("apply_rack_preset", "insert_effects")
      props.as_h["index"] = JSON.parse({type: "integer", minimum: 0, description: "Insert before this zero-based slot. Omit to append."}.to_json)
      props.as_h["effects"] = JSON.parse(chain_schema.to_json) if action == "insert_effects"
    end

    private def snapshot_name_schema(props, action)
      props.as_h["name"] = JSON.parse({type: "string", minLength: 1, description: "Existing snapshot name"}.to_json)
      if action == "remove_snapshot"
        props.as_h["replacement"] = JSON.parse({type: "string", minLength: 1, description: "Redirect mixer references to another existing snapshot before removal"}.to_json)
      else
        props.as_h["to"] = JSON.parse({type: "string", minLength: 1, description: "Unused snapshot name. Only rename redirects mixer references."}.to_json)
      end
    end

    private def mixer_operations(schema)
      schema["items"]["oneOf"].as_a.each do |variant|
        props = variant["properties"]
        case action = props["op"]["const"].as_s
        when "capture_rack_preset", "update_rack_preset", "remove_rack_preset", "apply_rack_preset", "insert_effects"
          rack_operation_schema(props, action)
        when "trim_buses"
          props.as_h["buses"] = JSON.parse({type: "array", minItems: 1, uniqueItems: true, items: {type: "string", minLength: 1}}.to_json)
          props.as_h["db"] = JSON.parse({type: "number", minimum: -96, maximum: 96, description: "Relative fader change in dB. No resulting gain may exceed unity."}.to_json)
          props.as_h["snapshots"] = JSON.parse({type: "boolean", default: false, description: "Also trim existing gains for these buses in every snapshot"}.to_json)
        when "group_buses"
          props.as_h["name"] = JSON.parse({type: "string", minLength: 1, description: "New group bus name"}.to_json)
          props.as_h["buses"] = JSON.parse({type: "array", minItems: 1, uniqueItems: true, items: {type: "string", minLength: 1}, description: "Existing buses with a common parent"}.to_json)
        when "rename_snapshot", "duplicate_snapshot", "remove_snapshot"
          snapshot_name_schema(props, action)
        when "capture_blend"
          props.as_h["name"] = JSON.parse({type: "string", minLength: 1, description: "New snapshot name"}.to_json)
          props.as_h["weights"] = JSON.parse({type: "object", minProperties: 1, additionalProperties: {type: "number", minimum: 0}, description: "Relative snapshot weights with a positive total"}.to_json)
        when "set_clip_budget"   then props.as_h["value"] = JSON.parse(clip_budget_schema.to_json)
        when "set_clip_priority" then props.as_h["value"] = JSON.parse(clip_priority_schema.to_json)
        when "set_acoustics"     then props.as_h["value"] = JSON.parse(acoustic_schema.to_json)
        end
        snapshot_control_schema(props, action) if action.in?("set_snapshot_curve", "set_snapshot_value")
        if props["op"]["const"].as_s == "capture_snapshot"
          props.as_h["scope"] = JSON.parse({type: "string", description: "Bus name for a single strip. Omit to keep the previous scope or capture the whole mix."}.to_json)
        end
        next unless props["op"]["const"].as_s == "set_parameter"
        props.as_h["curve"] = JSON.parse({enum: Audio::MixParameter::CURVES.keys}.to_json)
        props.as_h["transition_ms"] = JSON.parse({type: "number", minimum: 0, maximum: 60000}.to_json)
      end
    end

    private def patch_operations(schema)
      schema["items"]["oneOf"].as_a.each do |variant|
        props = variant["properties"]
        action = props["op"]["const"].as_s
        if action == "insert_router"
          props.as_h["node"] = JSON.parse({type: "string", description: "Receiving patch node"}.to_json)
          props.as_h["name"] = JSON.parse({type: "string", description: "Wired trigger input from audition.patch_graph.route_inputs"}.to_json)
          props.as_h["id"] = JSON.parse({type: "string", pattern: "^[a-zA-Z0-9_:-]{1,128}$", description: "New router node ID"}.to_json)
          props.as_h["type"] = JSON.parse({enum: PatchGraph::ROUTERS.keys}.to_json)
        end
        if action.in?("expose_input", "map_input")
          props.as_h["node"] = JSON.parse({type: "string", description: "Receiving patch node"}.to_json)
          inputs = action == "map_input" ? "map_inputs" : "free_inputs"
          props.as_h["name"] = JSON.parse({type: "string", description: "Unwired input from audition.patch_graph.#{inputs}"}.to_json)
          description = action == "map_input" ? "New map_range node ID" : "New parameter or trigger ID for gameplay"
          props.as_h["id"] = JSON.parse({type: "string", pattern: "^[a-zA-Z0-9_:-]{1,128}$", description: description}.to_json)
        end
        if action == "map_input"
          props.as_h["source"] = JSON.parse({type: "string", description: "Parameter ID from audition.patch_graph.map_sources"}.to_json)
          props.as_h["output_min"] = JSON.parse({type: "number", description: "Destination value at the source minimum, within the input limits"}.to_json)
          props.as_h["output_max"] = JSON.parse({type: "number", description: "Destination value at the source maximum, within the input limits"}.to_json)
          props.as_h["curve"] = JSON.parse({type: "number", minimum: 0.1, maximum: 8, default: 1}.to_json)
        end
        next unless action.ends_with?("_render_preset")
        props.as_h["name"] = JSON.parse({type: "string", minLength: 1, maxLength: 64}.to_json)
        props.as_h["value"] = JSON.parse(PatchRenderPreset.schema.to_json) unless action == "remove_render_preset"
      end
    end

    def operations_schema(registry : SceneData::Registry) : JSON::Any
      ops = sound_operations
      ops["replace_document"] = %w[value]
      variants = ops.map { |op, keys| {type: "object", required: ["op"] + keys, properties: {op: {const: op}}} }
      schema = JSON.parse({type: "array", items: {oneOf: variants}}.to_json)
      if kind == "falloff"
        properties = document_schema(registry)["properties"]
        schema["items"]["oneOf"].as_a.each do |variant|
          props = variant["properties"]
          case props["op"]["const"].as_s
          when "set_inner" then props.as_h["value"] = properties["inner"]
          when "set_curve" then props.as_h["value"] = properties["curve"]
          end
        end
      end
      patch_operations(schema) if kind == "soundpatch"
      mixer_operations(schema) if kind == "mixer"
      if kind.in?("music", "sfxbank")
        schema["items"]["oneOf"].as_a.each do |variant|
          props = variant["properties"]
          if props["op"]["const"].as_s == "set_selection"
            props.as_h["name"] = JSON.parse({type: "string", minLength: 1}.to_json)
            props.as_h["mode"] = JSON.parse(selection_schema.to_json)
            props.as_h["avoid_last"] = JSON.parse(avoidance_schema.to_json)
          end
          if props["op"]["const"].as_s == "set_voice_policy"
            props.as_h["name"] = JSON.parse({type: "string", minLength: 1}.to_json)
            props.as_h["policy"] = JSON.parse(voice_policy_schema.to_json)
            props.as_h["release_ms"] = JSON.parse(voice_release_schema.to_json)
          end
          props.as_h["value"] = JSON.parse(playlist_schema.to_json) if props["op"]["const"].as_s == "set_playlist"
          props.as_h["value"] = JSON.parse(pattern_schema.to_json) if props["op"]["const"].as_s == "set_pattern"
          props.as_h["value"] = JSON.parse(transition_schema.to_json) if props["op"]["const"].as_s == "set_transition"
        end
      end
      schema
    end
  end

  # Keep the source tree, including author metadata unknown to the player.
  # Round-trip every proposed edit through the same parsers as the game.
  class SoundDocument < SceneData::SnapshotAssetDocument
    getter kind : String
    @data : JSON::Any

    def initialize(@kind : String, value : JSON::Any)
      @data = value.clone
      validate
    end

    def tree : JSON::Any
      @data.clone
    end

    protected def restore(tree : JSON::Any) : Nil
      @data = tree
    end

    def validate : Nil
      check(@data)
    end

    private def check(draft, previous : JSON::Any? = nil)
      case kind
      when "falloff"    then Audio::Falloff.from_json(draft)
      when "soundpatch" then PatchGraph.check(draft, previous)
      when "mixer"
        check_mixer(Audio::MixerConfig.from_json(draft))
        check_presets(draft, previous)
      when "sfxbank" then check_bank(draft)
      when "music"   then Audio::AdaptiveMusic.from_json(draft)
      else                raise ArgumentError.new("Unknown sound document #{kind}")
      end
    rescue ex : ArgumentError | Audio::Error | KeyError | TypeCastError | OverflowError
      raise SceneData::Error.new(ex.message || "Invalid #{kind}", code: "invalid_value")
    end

    private def check_bank(draft)
      draft["groups"].as_h
      Audio::SfxBank.from_json(draft).groups.each_value do |group|
        raise ArgumentError.new("Group gain must be in 0..1") unless (0..1).includes?(group.gain)
        raise ArgumentError.new("Group pitch must be positive") unless group.pitch > 0
        if group.mode.switch? && (!group.switch_parameter.try(&.presence) || group.switch_cases.empty?)
          raise ArgumentError.new("A switch needs a parameter and at least one case")
        end
        group.entries.each do |entry|
          raise ArgumentError.new("Choose a variation sound") if entry.sound.strip.empty?
          raise ArgumentError.new("Weight and pitch must be positive") unless entry.weight > 0 && entry.pitch > 0
          raise ArgumentError.new("Clip gain must be in 0..1") unless (0..1).includes?(entry.gain)
        end
      end
    end

    # Presets are author metadata. Validate new chains with the same insert
    # constructors as the player without rebuilding dormant DSP on fader edits.
    private def check_presets(draft, previous)
      stored = previous.try(&.["rack_presets"]?)
      draft["rack_presets"]?.try &.as_h.each do |key, chain|
        next if stored.try(&.[key]?) == chain
        raise ArgumentError.new("Invalid rack preset name") if key.empty? || key != key.strip
        raise ArgumentError.new("Empty rack preset #{key}") if chain.as_a.empty?
        chain.as_a.each { |item| Audio::EffectConfig.from_json_any(item).instantiate }
      end
    end

    private def check_mixer(config)
      # Applying to an offline mixer checks parent order, DSP settings and
      # feedback through sends without touching the active audio device.
      mixer = Audio::Mixer.new
      buses = config.apply_to(mixer)
      raise ArgumentError.new("Bus names cannot be empty") if buses.keys.any?(&.strip.empty?)
      config.snapshots.each_value do |snapshot|
        snapshot.bus_gains.each_key do |bus|
          raise ArgumentError.new("Snapshot #{snapshot.name} references missing bus #{bus}") unless buses.has_key?(bus)
        end
      end
    ensure
      mixer.try(&.close)
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      check_revision(expected_revision)
      draft = tree
      operations.each do |op|
        check_operation_revision(op.as_h)
        if op["op"].as_s == "replace_document"
          draft = op["value"].clone
        else
          edit(draft, op.clone)
        end
      end
      if kind == "mixer" && operations.any? { |op| op["op"].as_s == "set_parent" }
        order_parents(list(draft, "buses"))
      end
      return [] of JSON::Any if draft == @data
      check(draft, @data)
      inverse = JSON.parse({op: "replace_document", value: @data}.to_json)
      record(@data)
      @data = draft
      [inverse]
    rescue ex : ArgumentError | KeyError | TypeCastError | IndexError | OverflowError
      raise SceneData::Error.new(ex.message || "Invalid audio edit", code: "invalid_value")
    end

    private def name(op)
      op["name"].as_s.strip.presence || raise ArgumentError.new("Enter a name")
    end

    private def edit(draft, op)
      case kind
      when "falloff"
        case op["op"].as_s
        when "set_inner"   then draft.as_h["inner"] = op["value"]
        when "set_curve"   then draft.as_h["curve"] = op["value"]
        when "reset_curve" then draft.as_h.delete("curve")
        else                    raise ArgumentError.new("Unknown distance profile operation")
        end
      when "soundpatch" then PatchGraph.apply(draft, op)
      when "mixer"      then edit_mixer(draft, op)
      when "sfxbank"    then edit_bank(draft, op)
      when "music"      then edit_music(draft, op)
      end
    end

    private def edit_named(draft, op, type)
      collection = draft["#{type}s"].as_h
      key = name(op)
      case op["op"].as_s
      when "set_#{type}"
        value = op["value"]
        value.as_h["name"] = JSON::Any.new(key)
        collection[key] = value
      when "remove_#{type}"
        collection.delete(key) || raise ArgumentError.new("Unknown #{type} #{key}")
      else raise ArgumentError.new("Unknown #{kind} operation")
      end
    end

    private def edit_bank(draft, op)
      case op["op"].as_s
      when "set_selection"
        group = draft["groups"][name(op)].as_h
        group["mode"] = JSON::Any.new(Audio::SelectionMode.from_wire(op["mode"].as_s).wire_name)
        op["avoid_last"]?.try { |count| group["avoid_last"] = count }
      when "set_voice_policy"
        group = draft["groups"][name(op)].as_h
        group["voice_policy"] = op["policy"]
        op["release_ms"]?.try { |duration| group["voice_release_ms"] = duration }
      when "set_pattern"
        draft["groups"][name(op)].as_h["pattern"] = op["value"]
      when "remove_pattern"
        draft["groups"][name(op)].as_h.delete("pattern") || raise ArgumentError.new("No pattern on this group")
      else
        edit_named(draft, op, "group")
      end
    end

    private def edit_music(draft, op)
      case op["op"].as_s
      when "set_transition", "remove_transition"
        edit_transition(draft, op)
      when "set_playlist"    then draft.as_h["playlist"] = op["value"]
      when "remove_playlist" then draft.as_h.delete("playlist")
      when "remove_state"
        key = name(op)
        edit_named(draft, op, "state")
        draft["transitions"]?.try(&.as_a.reject! { |rule| rule["from"].as_s == key || rule["to"].as_s == key })
      when "set_bus"
        target = op["bus"].as_s.strip.presence || raise ArgumentError.new("Choose a music bus")
        draft.as_h["bus"] = JSON::Any.new(target)
      when "set_tempo"
        draft.as_h["bpm"] = op["bpm"]
        draft.as_h["beats_per_bar"] = op["beats_per_bar"]
      when "set_initial_state"
        draft.as_h["initial_state"] = JSON::Any.new(name(op))
      when "set_stem", "remove_stem"
        edit_stem(draft, op)
      else edit_named(draft, op, "state")
      end
    end

    private def edit_stem(draft, op)
      stems = draft["stems"].as_a
      key = name(op)
      index = stems.index { |item| item["name"].as_s == key }
      if op["op"].as_s == "remove_stem"
        stems.delete_at(index || raise ArgumentError.new("Unknown stem #{key}"))
        draft["states"].as_h.each_value { |state| state["stem_gains"]?.try(&.as_h.delete(key)) }
      else
        value = op["value"]
        value.as_h["name"] = JSON::Any.new(key)
        if index
          stems[index] = value
        else
          stems << value
        end
      end
    end

    private def edit_transition(draft, op)
      rules = list(draft, "transitions")
      remove = op["op"].as_s == "remove_transition"
      value = remove ? op : op["value"]
      from, to = value["from"].as_s, value["to"].as_s
      index = rules.index { |item| item["from"].as_s == from && item["to"].as_s == to }
      if remove
        rules.delete_at(index || raise ArgumentError.new("Unknown transition #{from} → #{to}"))
      elsif index
        rules[index] = value
      else
        rules << value
      end
    end

    private def list(obj, key)
      (obj.as_h[key] ||= JSON::Any.new([] of JSON::Any)).as_a
    end

    private def bus(draft, key)
      list(draft, "buses").find { |item| item["name"].as_s == key } || raise ArgumentError.new("Unknown bus #{key}")
    end

    private def set_gain(draft, key, gain)
      level = gain.as_f? || gain.as_i64.to_f64
      raise ArgumentError.new("Gain must be in 0..1") unless (0..1).includes?(level)
      if key == "master"
        draft.as_h["master_gain"] = gain
      else
        bus(draft, key).as_h["gain"] = gain
      end
    end

    private def bus_parent(strip)
      strip["parent"]?.try(&.as_s) || "master"
    end

    # The player creates parents first. Pull only the missing ancestors
    # forward, after the entire batch has settled, keeping the raw records.
    private def order_parents(strips)
      by_name = strips.to_h { |strip| {strip["name"].as_s, strip} }
      raise ArgumentError.new("Duplicate bus name") unless by_name.size == strips.size
      ordered = [] of JSON::Any
      placed = Set{"master"}
      strips.each do |strip|
        key = strip["name"].as_s
        raise ArgumentError.new("Duplicate bus master") if key == "master"
        next if placed.includes?(key)
        chain = [] of JSON::Any
        until placed.includes?(key)
          item = by_name.delete(key) || raise ArgumentError.new("Unknown parent or routing cycle at #{key}")
          chain << item
          key = bus_parent(item)
        end
        chain.reverse_each do |ancestor|
          placed << ancestor["name"].as_s
          ordered << ancestor
        end
      end
      strips.replace(ordered)
    end

    private def add_bus(draft, op, action)
      if action == "group_buses"
        group_buses(draft, name(op), op["buses"].as_a.map(&.as_s))
      else
        list(draft, "buses") << Audio::BusConfig.new(name(op), bus_parent(op)).to_json_any
      end
    end

    private def group_buses(draft, name, members)
      names = members.to_set
      raise ArgumentError.new("Choose distinct buses to group") if names.empty? || names.size != members.size
      strips = list(draft, "buses")
      selected = strips.select { |strip| names.includes?(strip["name"].as_s) }
      raise ArgumentError.new("Unknown group member") unless selected.size == names.size
      parent = bus_parent(selected.first)
      raise ArgumentError.new("Group members must share an output") unless selected.all? { |strip| bus_parent(strip) == parent }
      strips.insert(strips.index!(selected.first), Audio::BusConfig.new(name, parent).to_json_any)
      selected.each { |strip| strip.as_h["parent"] = JSON::Any.new(name) }
    end

    private def edit_mixer(draft, op)
      action = op["op"].as_s
      case action
      when "capture_rack_preset", "update_rack_preset", "remove_rack_preset", "apply_rack_preset", "insert_effects"
        edit_rack_preset(draft, op, action)
      when "trim_buses" then BusTrim.apply(draft, op)
      when "group_buses", "add_bus"
        add_bus(draft, op, action)
      when "set_clip_budget"                          then draft.as_h["max_real_clips"] = op["value"]
      when "remove_clip_budget"                       then draft.as_h.delete("max_real_clips")
      when "set_acoustics"                            then draft.as_h["acoustics"] = op["value"]
      when "remove_acoustics"                         then draft.as_h.delete("acoustics")
      when "set_snapshot_curve", "set_snapshot_value" then edit_snapshot_control(draft["snapshots"][name(op)], op)
      when "set_parameter", "remove_parameter"        then parameter(draft, op)
      when "set_duck", "remove_duck"                  then duck(draft, op)
      when "capture_snapshot", "capture_blend", "recall_snapshot", "remove_snapshot", "rename_snapshot", "duplicate_snapshot"
        snapshot(draft, op)
      else edit_strip(draft, op, op["bus"].as_s)
      end
    end

    private def parameter(draft, op)
      parameters = (draft.as_h["parameters"] ||= JSON.parse("{}")).as_h
      key = name(op)
      if op["op"].as_s == "set_parameter"
        parameters[key] = Audio::MixParameter.from_json_any(op).to_json_any
      else
        parameters.delete(key) || raise ArgumentError.new("Unknown parameter #{key}")
      end
    end

    private def duck(draft, op)
      target = bus(draft, op["bus"].as_s).as_h
      if op["op"].as_s == "set_duck"
        target["duck"] = Audio::DuckConfig.from_json_any(op).to_json_any
      else
        target.delete("duck")
      end
    end

    private def edit_strip(draft, op, key)
      case op["op"].as_s
      when "set_clip_priority" then bus(draft, key).as_h["clip_priority"] = op["value"]
      when "set_gain"          then set_gain(draft, key, op["gain"])
      when "remove_bus"
        list(draft, "buses").delete(bus(draft, key))
        draft["snapshots"]?.try &.as_h.each_value do |snap|
          if snap["scope"]?.try(&.as_s) == key
            raise ArgumentError.new("Remove snapshot #{snap["name"]} before removing #{key}")
          end
          snap["bus_gains"]?.try(&.as_h.delete(key))
          snap["gain_curves"]?.try(&.as_h.delete(key))
          snap["inserts"]?.try(&.as_a.reject! { |entry| entry["bus"].as_s == key })
          snap["sends"]?.try(&.as_a.reject! { |entry| entry["bus"].as_s == key || entry["target"].as_s == key })
        end
      when "set_parent"
        bus(draft, key).as_h["parent"] = op["parent"]
      when "set_send", "remove_send"
        edit_send(draft, op, key)
      else
        effects = rack(draft, key)
        order = (0...effects.size).to_a
        edit_effects(effects, op)
        remap_inserts(draft, key, order, op) unless op["op"].as_s == "add_effect"
      end
    end

    private def rack(draft, key)
      key == "master" ? list(draft, "master_effects") : list(bus(draft, key), "effects")
    end

    private def edit_rack_preset(draft, op, action)
      if action == "insert_effects"
        return insert_chain(draft, op, op["effects"].as_a)
      end
      presets = (draft.as_h["rack_presets"] ||= JSON.parse("{}")).as_h
      key = name(op)
      if action == "capture_rack_preset"
        raise ArgumentError.new("Use Update to overwrite #{key}") if presets.has_key?(key)
      elsif !presets.has_key?(key)
        raise ArgumentError.new("Unknown rack preset #{key}")
      end
      case action
      when "remove_rack_preset"
        presets.delete(key)
        draft.as_h.delete("rack_presets") if presets.empty?
      when "apply_rack_preset"
        insert_chain(draft, op, presets[key].as_a)
      else
        presets[key] = JSON::Any.new(rack(draft, op["bus"].as_s)).clone
      end
    end

    private def insert_chain(draft, op, chain)
      raise ArgumentError.new("Choose at least one insert") if chain.empty?
      key = op["bus"].as_s
      effects = rack(draft, key)
      index = op["index"]?.try(&.as_i) || effects.size
      raise ArgumentError.new("Invalid insert position") unless (0..effects.size).includes?(index)
      # Shift only the existing targets. Never copy a source bus's automation.
      draft["snapshots"]?.try &.as_h.each_value do |snap|
        snap["inserts"]?.try &.as_a.each do |entry|
          next unless entry["bus"].as_s == key && entry["index"].as_i >= index
          entry.as_h["index"] = JSON::Any.new(entry["index"].as_i64 + chain.size)
        end
      end
      effects.insert_all(index, chain.map(&.clone))
    end

    private def edit_send(draft, op, key)
      sends = list(bus(draft, key), "sends")
      target = op["target"].as_s
      if op["op"].as_s == "remove_send"
        sends.reject! { |route| route["target"].as_s == target }
        draft["snapshots"]?.try &.as_h.each_value do |snap|
          snap["sends"]?.try(&.as_a.reject! { |entry| entry["bus"].as_s == key && entry["target"].as_s == target })
        end
      else
        gain = op["gain"].as_f? || op["gain"].as_i64.to_f64
        route = Audio::SendConfig.new(target, gain.to_f32, op["pre_fader"]?.try(&.as_bool) || false).to_json_any
        if index = sends.index { |item| item["target"].as_s == target }
          sends[index].as_h.merge!(route.as_h)
        else
          sends << route
        end
      end
    end

    # Follow the actual insert through rack edits, including identical adjacent effects.
    private def remap_inserts(draft, key, order, op)
      index = op["index"].as_i
      case op["op"].as_s
      when "remove_effect" then order.delete_at(index)
      when "move_effect"   then order.insert(op["to"].as_i, order.delete_at(index))
      end
      effects = rack(draft, key)
      draft["snapshots"]?.try &.as_h.each_value do |snap|
        snap["inserts"]?.try &.as_a.reject! do |entry|
          next false unless entry["bus"].as_s == key
          slot = order.index(entry["index"].as_i)
          next true unless slot && effects[slot]["type"] == entry["type"]
          entry.as_h["index"] = JSON::Any.new(slot.to_i64)
          false
        end
      end
    end

    private def edit_effects(effects, op)
      if op["op"].as_s == "add_effect"
        effects << op["effect"]
        return
      end
      index = op["index"].as_i
      raise ArgumentError.new("Missing effect") unless 0 <= index < effects.size
      case op["op"].as_s
      when "remove_effect" then effects.delete_at(index)
      when "set_effect"    then effects[index] = op["effect"]
      when "move_effect"
        target = op["to"].as_i
        raise ArgumentError.new("Invalid effect position") unless 0 <= target < effects.size
        effects.insert(target, effects.delete_at(index))
      else raise ArgumentError.new("Unknown mixer operation")
      end
    end

    private def recall_snapshot(draft, snapshot)
      snapshot["bus_gains"]?.try &.as_h.each { |id, gain| set_gain(draft, id, gain) }
      snapshot["sends"]?.try &.as_a.each do |entry|
        routes = list(bus(draft, entry["bus"].as_s), "sends")
        route = routes.find! { |item| item["target"] == entry["target"] }
        route.as_h["gain"] = entry["gain"]
      end
      snapshot["inserts"]?.try &.as_a.each do |entry|
        effect = rack(draft, entry["bus"].as_s)[entry["index"].as_i]
        params = (effect.as_h["params"] ||= JSON.parse("{}"))
        params.as_h[entry["param"].as_s] = entry["value"]
      end
    end

    private def edit_snapshot_control(snap, op)
      control = op["control"]
      bus = control["bus"].as_s
      case control["kind"].as_s
      when "gain"
        edit_snapshot_gain(snap, op, bus)
      when "send"
        identity = JSON.parse({bus: bus, target: control["target"].as_s}.to_json)
        edit_snapshot_entry(snap, op, "sends", "gain", identity)
      when "insert"
        identity = JSON.parse({bus: bus, index: control["index"].as_i, type: control["type"].as_s, param: control["param"].as_s}.to_json)
        edit_snapshot_entry(snap, op, "inserts", "value", identity)
      else
        raise ArgumentError.new("Expected a gain, send or insert")
      end
    end

    # After membership changes, Update should refresh exactly the remaining
    # controls, even when the snapshot used to cover a whole strip.
    private def fix_snapshot_selection(snap)
      snap.as_h.delete("scope")
      snap.as_h["fixed_controls"] = JSON::Any.new(true)
    end

    private def edit_snapshot_gain(snap, op, bus)
      gains = (snap.as_h["bus_gains"] ||= JSON.parse("{}")).as_h
      if op["op"].as_s == "set_snapshot_curve"
        raise ArgumentError.new("Gain missing from snapshot") unless gains.has_key?(bus)
        fields = (snap.as_h["gain_curves"] ||= JSON.parse("{}")).as_h
        update_curve(fields, bus, op["curve"])
      elsif op["value"].raw.nil?
        raise ArgumentError.new("Gain missing from snapshot") unless gains.delete(bus)
        snap["gain_curves"]?.try(&.as_h.delete(bus))
        fix_snapshot_selection(snap)
      else
        fix_snapshot_selection(snap) unless gains.has_key?(bus)
        gains[bus] = op["value"]
      end
      snap.as_h.delete("gain_curves") if snap["gain_curves"]?.try(&.as_h.empty?)
    end

    private def edit_snapshot_entry(snap, op, section, key, identity)
      entries = list(snap, section)
      entry = entries.find { |candidate| identity.as_h.all? { |field, value| candidate[field] == value } }
      if op["op"].as_s == "set_snapshot_curve"
        raise ArgumentError.new("Control missing from snapshot") unless entry
        update_curve(entry.as_h, "curve", op["curve"])
      elsif op["value"].raw.nil?
        raise ArgumentError.new("Control missing from snapshot") unless entry
        entries.delete(entry)
        fix_snapshot_selection(snap)
      elsif entry
        entry.as_h[key] = op["value"]
      else
        identity.as_h[key] = op["value"]
        entries << identity
        fix_snapshot_selection(snap)
      end
    end

    private def update_curve(fields, key, value)
      if value.raw.nil?
        fields.delete(key)
      else
        fields[key] = Audio::MixCurve.from_json_any(value).to_json_any
      end
    end

    private def capture_snapshot(config, key, scope, fixed)
      snap = config.capture_snapshot(key)
      if scope
        raise ArgumentError.new("Unknown strip #{scope}") unless snap.bus_gains.has_key?(scope)
        snap.bus_gains.select! { |bus, _| bus == scope }
        snap.sends.select! { |route, _| route.bus == scope }
        snap.inserts.select! { |insert, _| insert.bus == scope }
      elsif fixed
        # A blend can cover a subset of the controls on several strips.
        # Update the surviving targets without taking over unrelated automation.
        previous = config.snapshots[key]
        snap.bus_gains.select! { |bus, _| previous.bus_gains.has_key?(bus) }
        snap.sends.select! { |send, _| previous.sends.has_key?(send) }
        snap.inserts.select! { |insert, _| previous.inserts.has_key?(insert) }
      end
      config.snapshots[key]?.try &.curves.each do |target, curve|
        case target
        in String              then snap.curves[target] = curve if snap.bus_gains.has_key?(target)
        in Audio::SendTarget   then snap.curves[target] = curve if snap.sends.has_key?(target)
        in Audio::InsertTarget then snap.curves[target] = curve if snap.inserts.has_key?(target)
        end
      end
      data = snap.to_json_any
      data.as_h["scope"] = JSON::Any.new(scope) if scope
      data.as_h["fixed_controls"] = JSON::Any.new(true) if fixed && !scope
      data
    end

    private def copy_or_rename_snapshot(draft, snaps, key, op)
      saved = snaps[key]? || raise ArgumentError.new("Unknown snapshot #{key}")
      target = op["to"].as_s.strip.presence || raise ArgumentError.new("Enter a snapshot name")
      raise ArgumentError.new("Snapshot #{target} already exists") if snaps.has_key?(target)
      if op["op"].as_s == "rename_snapshot"
        snaps.transform_keys! { |id| id == key ? target : id }
        SnapshotLinks.redirect(draft, key, target)
      else
        snaps[target] = saved.clone
      end
      snaps[target].as_h["name"] = JSON::Any.new(target)
    end

    private def snapshot(draft, op)
      snaps = (draft.as_h["snapshots"] ||= JSON.parse("{}")).as_h
      key = name(op)
      case op["op"].as_s
      when "capture_snapshot"
        scope = op["scope"]?.try(&.as_s) || snaps[key]?.try(&.["scope"]?).try(&.as_s)
        fixed = snaps[key]?.try(&.["fixed_controls"]?).try(&.as_bool)
        snaps[key] = capture_snapshot(Audio::MixerConfig.from_json(draft), key, scope, fixed)
      when "capture_blend"
        raise ArgumentError.new("Snapshot #{key} already exists") if snaps.has_key?(key)
        target = Audio::MixerConfig.from_json(draft).blend(MixWeights.parse(op["weights"]))
        data = target.copy_with(name: key).to_json_any
        data.as_h["fixed_controls"] = JSON::Any.new(true)
        snaps[key] = data
      when "recall_snapshot"
        recall_snapshot(draft, snaps[key])
      when "rename_snapshot", "duplicate_snapshot"
        copy_or_rename_snapshot(draft, snaps, key, op)
      when "remove_snapshot"
        snaps.delete(key) || raise ArgumentError.new("Unknown snapshot #{key}")
        if replacement = op["replacement"]?
          target = replacement.as_s.strip
          raise ArgumentError.new("Choose another existing snapshot") unless snaps.has_key?(target)
          SnapshotLinks.redirect(draft, key, target)
        end
      end
    end
  end
end
