require "weak_ref"
require "./transform3d"
require "garnet-audio-scene"

module Garnet::SceneData::SpatialAudio
  @[Garnet::SceneData::Component(id: "garnet.audio_loop3d", version: 1, label: "Audio Loop 3D", category: "Audio",
    description: "Loop a short sound within range of an audio listener")]
  struct Loop
    include Garnet::SceneData::Authored

    @[Garnet::SceneData::Property(asset: "sound", label: "Sound")]
    getter sound : String

    @[Garnet::SceneData::Property(asset: "falloff", label: "Distance profile")]
    getter falloff : String? = nil

    @[Garnet::SceneData::Property(min: 0.01, max: 10000.0, label: "Range")]
    getter range : Float32 = 18_f32

    @[Garnet::SceneData::Property(min: 0, max: 1, label: "Gain")]
    getter gain : Float32 = 1_f32

    @[Garnet::SceneData::Property(min: 0, max: 1, label: "Occlusion")]
    getter occlusion : Float32 = 0_f32

    def initialize(@sound, @falloff = nil, @range = 18_f32, @gain = 1_f32, @occlusion = 0_f32)
    end
  end

  # File-backed editor resolver. A new asset revision replaces the cached
  # value. Dragging a handle must not re-decode PCM on every pointer move.
  def self.register(registry : Garnet::SceneData::Registry) : Nil
    sounds = {} of String => Tuple(String, WeakRef(Audio::Sound))
    profiles = {} of String => Tuple(String, Audio::Falloff)
    sound = ->(id : String) { load_sound(registry, id, sounds) }
    falloff = ->(id : String) { load_profile(registry, id, profiles) }
    register(registry, sound, falloff)
  end

  private def self.resolve(registry, id, kind)
    db = registry.asset_database || raise ArgumentError.new("Spatial audio needs an asset database or project resolvers")
    entry = db.entry(id)
    raise ArgumentError.new("Expected a #{kind} asset") unless entry.kind == kind
    {db, entry}
  end

  private def self.load_sound(registry, id, cache)
    db, entry = resolve(registry, id, "sound")
    if (previous = cache[entry.guid]?) && previous[0] == entry.revision
      if clip = previous[1].value
        return clip
      end
    end
    value = Audio::Sound.load(db.source(id))
    cache[entry.guid] = {entry.revision, WeakRef(Audio::Sound).new(value)}
    value
  end

  private def self.load_profile(registry, id, cache)
    db, entry = resolve(registry, id, "falloff")
    if (previous = cache[entry.guid]?) && previous[0] == entry.revision
      return previous[1]
    end
    value = Audio::Falloff.load(db.source(id))
    cache[entry.guid] = {entry.revision, value}
    value
  end

  # Packaged games can use their own content store for both asset kinds.
  def self.register(registry : Garnet::SceneData::Registry, sound : Proc(String, Audio::Sound), falloff : Proc(String, Audio::Falloff)) : Nil
    registry.register(Loop, Audio::Scene::LoopSource) do |loop|
      profile = loop.falloff.try { |ref| falloff.call(ref) } || Audio::Falloff.new
      Audio::Scene::LoopSource.new(sound.call(loop.sound), range: loop.range.to_f64, gain: loop.gain, occlusion: loop.occlusion, falloff: profile)
    end
    listener = Garnet::SceneData::Schema.new("garnet.audio_listener3d", 1, [] of Garnet::SceneData::Field,
      label: "Audio Listener 3D", category: "Audio", description: "Listen at this transform with local positive X to the right")
    registry.register(listener, Audio::Scene::Listener) { |_| Audio::Scene::Listener.new }
  end
end
