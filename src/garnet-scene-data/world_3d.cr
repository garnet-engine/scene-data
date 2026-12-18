require "./standard_3d"
require "./animator"

module Garnet::SceneData
  # Built-in trigger action that blends the scene's `AtmospherePresets3D` to a
  # named mood (e.g. "morning", "golden_hour", "lantern_dusk").
  @[Action(slot: Triggers::EVENT, id: "garnet.set_mood", version: 1,
    label: "Set Atmosphere Mood", category: "Atmosphere",
    description: "Blend lighting, fog, and post-processing to a named AtmospherePresets3D mood")]
  struct SetMoodTriggerAction
    include Authored

    @[Property(label: "Mood")]
    getter mood : String

    @[Property(label: "Instant")]
    getter? instant : Bool = false

    def initialize(@mood, @instant = false)
    end

    def call(event : TriggerEvent) : Nil
      if w = event.world
        w.resource?(Garnet::Scene::AtmosphereController).try &.set_mood(w, mood, instant: instant?)
      end
    end
  end

  # Built-in trigger action that cycles `AtmospherePresets3D` to the next mood.
  @[Action(slot: Triggers::EVENT, id: "garnet.cycle_mood", version: 1,
    label: "Cycle Atmosphere Mood", category: "Atmosphere",
    description: "Advance to the next preset in AtmospherePresets3D")]
  struct CycleMoodTriggerAction
    include Authored

    @[Property(label: "Instant")]
    getter? instant : Bool = false

    def initialize(@instant = false)
    end

    def call(event : TriggerEvent) : Nil
      if w = event.world
        w.resource?(Garnet::Scene::AtmosphereController).try &.cycle_mood(w, instant: instant?)
      end
    end
  end

  # Authored `SceneData` schemas for modular 3D world, terrain, water, foliage,
  # particles, light shafts, flipbook sprites, atmosphere presets, walk
  # surfaces, character movement, camera follow, models, and floating popups.
  #
  # Colliders (`garnet.collider3d`) are physics components, registered by
  # `garnet-physics3d-scene/scene_data`.
  module World3D
    alias G = Garnet::Graphics
    alias S = Garnet::Scene::Components
    alias V = Garnet::Math::Vec3

    @[Component(id: "garnet.terrain3d", version: 1, label: "Terrain 3D", category: "World",
      description: "Heightfield terrain with optional 4-layer RGBA splatmap material")]
    struct Terrain3D
      include Authored

      @[Property(min: 2.0, max: 4096.0, label: "Width")]
      getter width : Float32 = 64.0_f32

      @[Property(min: 2.0, max: 4096.0, label: "Depth")]
      getter depth : Float32 = 64.0_f32

      @[Property(min: 0.0, max: 500.0, label: "Height Scale")]
      getter height_scale : Float32 = 1.0_f32

      @[Property(min: -500.0, max: 500.0, label: "Height Offset")]
      getter height_offset : Float32 = 0.0_f32

      @[Property(min: 2.0, max: 512.0, label: "Columns")]
      getter columns : Int32 = 32

      @[Property(min: 2.0, max: 512.0, label: "Rows")]
      getter rows : Int32 = 32

      @[Property(label: "Heights")]
      getter heights : Array(Float32) = [] of Float32

      @[Property(asset: "texture", label: "Heightmap")]
      getter heightmap_asset : String? = nil

      @[Property(asset: "texture", label: "Terrain Atlas")]
      getter atlas_asset : String? = nil

      @[Property(asset: "texture", label: "Splat Map")]
      getter splat_asset : String? = nil

      @[Property(asset: "texture", label: "Normal Atlas")]
      getter normal_atlas_asset : String? = nil

      @[Property(min: 0.0, max: 3.0, label: "Normal Scale")]
      getter normal_scale : Float32 = 0.85_f32

      @[Property(min: 0.01, max: 10.0, label: "Tile Scale")]
      getter tile_scale : Float32 = 0.22_f32

      @[Property(min: 0.0, max: 1.0, label: "Cliff Slope")]
      getter cliff_slope : Float32 = 0.28_f32

      @[Property(label: "Water Level")]
      getter water_y : Float32? = nil

      @[Property(label: "Tint")]
      getter tint : Garnet::Color = Garnet::Color::WHITE

      def initialize(@width = 64.0_f32, @depth = 64.0_f32, @height_scale = 1.0_f32, @height_offset = 0.0_f32,
                     @columns = 32, @rows = 32, @heights = [] of Float32,
                     @heightmap_asset = nil, @atlas_asset = nil, @splat_asset = nil,
                     @normal_atlas_asset = nil, @normal_scale = 0.85_f32,
                     @tile_scale = 0.22_f32, @cliff_slope = 0.28_f32, @water_y = nil,
                     @tint = Garnet::Color::WHITE)
      end

      def component(resolver : Proc(String, G::Texture?)? = nil) : S::Terrain3D
        atlas = atlas_asset.try { |id| resolver.try(&.call(id)) }
        splat = splat_asset.try { |id| resolver.try(&.call(id)) }
        normal_atlas = normal_atlas_asset.try { |id| resolver.try(&.call(id)) }
        S::Terrain3D.new(
          width: width, depth: depth, height_scale: height_scale, height_offset: height_offset,
          columns: columns, rows: rows, heights: heights,
          heightmap_asset: heightmap_asset, atlas_texture: atlas, splat_texture: splat,
          normal_atlas_texture: normal_atlas,
          atlas_asset: atlas_asset, splat_asset: splat_asset,
          normal_atlas_asset: normal_atlas_asset, normal_scale: normal_scale,
          tile_scale: tile_scale, cliff_slope: cliff_slope, water_y: water_y, tint: tint,
        )
      end
    end

    @[Component(id: "garnet.water_plane3d", version: 1, label: "Water Plane 3D", category: "World",
      description: "Stylized Gerstner water surface with depth absorption, foam, and planar reflection")]
    struct WaterPlane3D
      include Authored

      @[Property(min: 1.0, max: 4096.0, label: "Width")]
      getter width : Float32 = 120.0_f32

      @[Property(min: 1.0, max: 4096.0, label: "Depth")]
      getter depth : Float32 = 120.0_f32

      @[Property(min: 1.0, max: 256.0, label: "Subdivisions")]
      getter subdivisions : Int32 = 32

      @[Property(label: "Shallow Color")]
      getter shallow_color : Garnet::Color = Garnet::Color.srgb(0.18_f32, 0.68_f32, 0.64_f32)

      @[Property(label: "Deep Color")]
      getter deep_color : Garnet::Color = Garnet::Color.srgb(0.04_f32, 0.20_f32, 0.34_f32)

      @[Property(min: 0.0, max: 5.0, label: "Wave Scale")]
      getter wave_scale : Float32 = 1.0_f32

      @[Property(min: 0.0, max: 10.0, label: "Foam Distance")]
      getter foam_distance : Float32 = 0.85_f32

      @[Property(min: 0.0, max: 1.0, label: "Reflection")]
      getter reflection_strength : Float32 = 0.65_f32

      @[Property(min: 0.2, max: 30.0, label: "Clarity")]
      getter clarity : Float32 = 3.2_f32

      def initialize(@width = 120.0_f32, @depth = 120.0_f32, @subdivisions = 32,
                     @shallow_color = Garnet::Color.srgb(0.18_f32, 0.68_f32, 0.64_f32),
                     @deep_color = Garnet::Color.srgb(0.04_f32, 0.20_f32, 0.34_f32),
                     @wave_scale = 1.0_f32, @foam_distance = 0.85_f32,
                     @reflection_strength = 0.65_f32, @clarity = 3.2_f32)
      end

      def component : S::WaterPlane3D
        S::WaterPlane3D.new(width, depth, subdivisions, shallow_color, deep_color,
          wave_scale, foam_distance, reflection_strength, clarity)
      end
    end

    @[Component(id: "garnet.foliage_field3d", version: 1, label: "Foliage Field 3D", category: "World",
      description: "Wind-animated grass, canopy, or seaweed field that auto-excludes solid colliders")]
    struct FoliageField3D
      include Authored

      @[Property(label: "Mode")]
      getter mode : G::Materials3D::FoliageMode = G::Materials3D::FoliageMode::Grass

      @[Property(min: 1.0, max: 1024.0, label: "Width")]
      getter width : Float32 = 40.0_f32

      @[Property(min: 1.0, max: 1024.0, label: "Depth")]
      getter depth : Float32 = 40.0_f32

      @[Property(min: 1.0, max: 30000.0, label: "Count")]
      getter count : Int32 = 300

      @[Property(min: 0.0, max: 1000000.0, label: "Seed")]
      getter seed : Int32 = 1337

      @[Property(min: 0.05, max: 10.0, label: "Blade Width")]
      getter blade_width : Float32 = 0.55_f32

      @[Property(min: 0.05, max: 10.0, label: "Blade Height")]
      getter blade_height : Float32 = 0.65_f32

      @[Property(label: "Min Y")]
      getter min_y : Float32 = -1000.0_f32

      @[Property(label: "Max Y")]
      getter max_y : Float32 = 1000.0_f32

      @[Property(min: 0.0, max: 1.0, label: "Max Slope")]
      getter max_slope : Float32 = 0.65_f32

      @[Property(label: "Exclude Colliders")]
      getter? exclude_colliders : Bool = true

      @[Property(min: 0.0, max: 5.0, label: "Collider Padding")]
      getter collider_padding : Float32 = 0.35_f32

      @[Property(min: 0.0, max: 4.0, label: "Wind Sway")]
      getter sway_amplitude : Float32 = 1.0_f32

      @[Property(min: 0.0, max: 1.0, label: "Translucency")]
      getter translucency : Float32 = 0.35_f32

      @[Property(label: "Tint")]
      getter tint : Garnet::Color = Garnet::Color.srgb(0.42_f32, 0.72_f32, 0.34_f32)

      @[Property(asset: "texture", label: "Texture")]
      getter texture_asset : String? = nil

      @[Property(min: 0.0, max: 1.0, label: "Min Grass Weight")]
      getter min_grass_weight : Float32 = 0.0_f32

      def initialize(@mode = G::Materials3D::FoliageMode::Grass, @width = 40.0_f32, @depth = 40.0_f32,
                     @count = 300, @seed = 1337, @blade_width = 0.55_f32, @blade_height = 0.65_f32,
                     @min_y = -1000.0_f32, @max_y = 1000.0_f32, @max_slope = 0.65_f32,
                     @exclude_colliders = true, @collider_padding = 0.35_f32,
                     @sway_amplitude = 1.0_f32, @translucency = 0.35_f32,
                     @tint = Garnet::Color.srgb(0.42_f32, 0.72_f32, 0.34_f32), @texture_asset = nil,
                     @min_grass_weight = 0.0_f32)
      end

      def component(resolver : Proc(String, G::Texture?)? = nil) : S::FoliageField3D
        tex = texture_asset.try { |id| resolver.try(&.call(id)) }
        S::FoliageField3D.new(mode, width, depth, count, seed.to_u32, blade_width, blade_height,
          min_y, max_y, max_slope, exclude_colliders?, collider_padding, sway_amplitude,
          translucency, tint, tex, texture_asset, min_grass_weight)
      end
    end

    @[Component(id: "garnet.particle_emitter3d", version: 1, label: "Particle Emitter 3D", category: "Effects",
      description: "Animated campfire flame, spark, smoke, or ember emitter")]
    struct ParticleEmitter3D
      include Authored

      @[Property(label: "Style")]
      getter kind : G::Materials3D::FireParticleKind = G::Materials3D::FireParticleKind::Flame

      @[Property(min: 1.0, max: 64.0, label: "Count")]
      getter count : Int32 = 10

      @[Property(min: 0.0, max: 10.0, label: "Spawn Radius")]
      getter spawn_radius : Float32 = 0.35_f32

      @[Property(min: 0.1, max: 20.0, label: "Rise Height")]
      getter rise_height : Float32 = 1.8_f32

      @[Property(min: 0.05, max: 10.0, label: "Speed")]
      getter speed : Float32 = 1.0_f32

      @[Property(min: 0.05, max: 8.0, label: "Size")]
      getter size : Float32 = 0.65_f32

      @[Property(min: 0.0, max: 4.0, label: "Intensity")]
      getter intensity : Float32 = 1.1_f32

      @[Property(label: "Tint")]
      getter tint : Garnet::Color = Garnet::Color::WHITE

      @[Property(min: 0.0, max: 100000.0, label: "Seed")]
      getter seed : Int32 = 42

      @[Property(label: "Emitting")]
      getter? emitting : Bool = true

      def initialize(@kind = G::Materials3D::FireParticleKind::Flame, @count = 10,
                     @spawn_radius = 0.35_f32, @rise_height = 1.8_f32, @speed = 1.0_f32,
                     @size = 0.65_f32, @intensity = 1.1_f32, @tint = Garnet::Color::WHITE,
                     @seed = 42, @emitting = true)
      end

      def component : S::ParticleEmitter3D
        S::ParticleEmitter3D.new(kind, count, spawn_radius, rise_height, speed, size,
          intensity, tint, seed.to_u32, emitting?)
      end
    end

    @[Component(id: "garnet.light_shaft3d", version: 1, label: "Light Shaft 3D", category: "Effects",
      description: "Volumetric additive god-ray ribbons with dust motes")]
    struct LightShaft3D
      include Authored

      @[Property(min: 0.2, max: 30.0, label: "Width")]
      getter width : Float32 = 2.6_f32

      @[Property(min: 0.5, max: 80.0, label: "Height")]
      getter height : Float32 = 12.0_f32

      @[Property(min: 1.0, max: 8.0, label: "Ribbons")]
      getter count : Int32 = 3

      @[Property(min: -1.5, max: 1.5, label: "Tilt X")]
      getter tilt_x : Float32 = 0.25_f32

      @[Property(min: -1.5, max: 1.5, label: "Tilt Z")]
      getter tilt_z : Float32 = 0.15_f32

      @[Property(label: "Tint")]
      getter tint : Garnet::Color = Garnet::Color.srgb(1.0_f32, 0.90_f32, 0.68_f32)

      @[Property(min: 0.0, max: 2.0, label: "Intensity")]
      getter intensity : Float32 = 0.24_f32

      @[Property(min: 0.0, max: 1.0, label: "Dust")]
      getter dust_strength : Float32 = 0.35_f32

      @[Property(min: 0.0, max: 100000.0, label: "Seed")]
      getter seed : Int32 = 7

      def initialize(@width = 2.6_f32, @height = 12.0_f32, @count = 3,
                     @tilt_x = 0.25_f32, @tilt_z = 0.15_f32,
                     @tint = Garnet::Color.srgb(1.0_f32, 0.90_f32, 0.68_f32),
                     @intensity = 0.24_f32, @dust_strength = 0.35_f32, @seed = 7)
      end

      def component : S::LightShaft3D
        S::LightShaft3D.new(width, height, count, tilt_x, tilt_z, tint, intensity, dust_strength, seed.to_u32)
      end
    end

    @[Component(id: "garnet.flipbook3d", version: 1, label: "Flipbook Sprite 3D", category: "Rendering",
      description: "Animated lit HD-2D sprite sheet with directional rows and shadow casting")]
    struct Flipbook3D
      include Authored

      @[Property(asset: "texture", label: "Sheet Texture")]
      getter texture_asset : String? = nil

      @[Property(min: 1.0, max: 32.0, label: "Columns")]
      getter columns : Int32 = 4

      @[Property(min: 1.0, max: 32.0, label: "Rows")]
      getter rows : Int32 = 4

      @[Property(min: 0.0, max: 31.0, label: "Row")]
      getter row : Int32 = 0

      @[Property(min: 0.0, max: 31.0, label: "Frame")]
      getter frame : Int32 = 0

      @[Property(label: "Pivot X")]
      getter pivot_x : Float32 = 0.5_f32

      @[Property(label: "Pivot Y")]
      getter pivot_y : Float32 = 1_f32

      @[Property(min: 0.0, max: 1.0, label: "Crop X")]
      getter crop_x : Float32 = 0_f32

      @[Property(min: 0.0, max: 1.0, label: "Crop Y")]
      getter crop_y : Float32 = 0_f32

      @[Property(min: 0.0, max: 1.0, label: "Crop Width")]
      getter crop_width : Float32 = 0_f32

      @[Property(min: 0.0, max: 1.0, label: "Crop Height")]
      getter crop_height : Float32 = 0_f32

      @[Property(min: 0.0, max: 60.0, label: "FPS")]
      getter fps : Float32 = 8.0_f32

      @[Property(min: 0.1, max: 20.0, label: "Width")]
      getter width : Float32 = 1.4_f32

      @[Property(min: 0.1, max: 20.0, label: "Height")]
      getter height : Float32 = 1.8_f32

      @[Property(label: "Playing")]
      getter? playing : Bool = true

      @[Property(label: "Flip X")]
      getter? flip_x : Bool = false

      @[Property(label: "Cast Shadow")]
      getter? casts_shadow : Bool = true

      @[Property(label: "Tint")]
      getter tint : Garnet::Color = Garnet::Color::WHITE

      @[Property(min: 0.0, max: 31.0, label: "Down Row")]
      getter down_row : Int32 = 0

      @[Property(min: 0.0, max: 31.0, label: "Up Row")]
      getter up_row : Int32 = 1

      @[Property(min: 0.0, max: 31.0, label: "Left Row")]
      getter left_row : Int32 = 2

      @[Property(min: 0.0, max: 31.0, label: "Right Row")]
      getter right_row : Int32 = 3

      def initialize(@texture_asset = nil, @columns = 4, @rows = 4, @row = 0, @fps = 8.0_f32,
                     @width = 1.4_f32, @height = 1.8_f32, @playing = true, @flip_x = false,
                     @casts_shadow = true, @tint = Garnet::Color::WHITE,
                     @down_row = 0, @up_row = 1, @left_row = 2, @right_row = 3,
                     @frame = 0, @pivot_x = 0.5_f32, @pivot_y = 1_f32,
                     @crop_x = 0_f32, @crop_y = 0_f32, @crop_width = 0_f32, @crop_height = 0_f32)
      end

      def self.from(sprite : S::Flipbook3D) : self
        new(sprite.texture_asset, sprite.columns, sprite.rows, sprite.row, sprite.fps, sprite.width, sprite.height,
          sprite.playing?, sprite.flip_x?, sprite.casts_shadow?, sprite.tint, sprite.down_row, sprite.up_row,
          sprite.left_row, sprite.right_row, sprite.frame, sprite.pivot_x, sprite.pivot_y,
          sprite.crop_x, sprite.crop_y, sprite.crop_width, sprite.crop_height)
      end

      def component(resolver : Proc(String, G::Texture?)? = nil) : S::Flipbook3D
        tex = texture_asset.try { |id| resolver.try(&.call(id)) }
        S::Flipbook3D.new(columns, rows, row, frame, fps, 0_f32, width, height, playing?, flip_x?,
          casts_shadow?, tint, tex, texture_asset, down_row, up_row, left_row, right_row, pivot_x, pivot_y,
          crop_x, crop_y, crop_width, crop_height)
      end
    end

    @[Component(id: "garnet.contact_shadow3d", version: 1, label: "Contact Shadow 3D", category: "Rendering",
      description: "Grounded soft shadow disc beneath a sprite or character")]
    struct ContactShadow3D
      include Authored

      @[Property(min: 0.05, max: 10.0, label: "Radius")]
      getter radius : Float32 = 0.55_f32

      @[Property(min: 0.0, max: 1.0, label: "Opacity")]
      getter opacity : Float32 = 0.42_f32

      @[Property(min: -1.0, max: 2.0, label: "Y Offset")]
      getter y_offset : Float32 = 0.02_f32

      def initialize(@radius = 0.55_f32, @opacity = 0.42_f32, @y_offset = 0.02_f32)
      end

      def component : S::ContactShadow3D
        S::ContactShadow3D.new(radius, opacity, y_offset)
      end
    end

    # Nested authored record describing one atmosphere/mood preset.
    struct AtmospherePresetRecord
      include Authored

      @[Property(label: "Name")]
      getter name : String = "morning"

      @[Property(label: "Sun Direction")]
      getter sun_direction : V = V.new(0.45_f32, 0.85_f32, 0.40_f32)

      @[Property(label: "Sun Color")]
      getter sun_color : Garnet::Color = Garnet::Color.srgb(1.0_f32, 0.96_f32, 0.88_f32)

      @[Property(min: 0.0, max: 10.0, label: "Sun Intensity")]
      getter sun_intensity : Float32 = 1.25_f32

      @[Property(label: "Ambient Color")]
      getter ambient_color : Garnet::Color = Garnet::Color.srgb(0.32_f32, 0.36_f32, 0.44_f32)

      @[Property(label: "Fog Color")]
      getter fog_color : Garnet::Color = Garnet::Color.srgb(0.68_f32, 0.78_f32, 0.86_f32)

      @[Property(min: 0.0, max: 0.25, label: "Fog Density")]
      getter fog_density : Float32 = 0.012_f32

      @[Property(min: -20.0, max: 50.0, label: "Fog Height")]
      getter fog_height : Float32 = 4.0_f32

      @[Property(min: 0.2, max: 4.0, label: "Exposure")]
      getter exposure : Float32 = 1.0_f32

      @[Property(label: "Skybox Tint")]
      getter skybox_tint : Garnet::Color = Garnet::Color::WHITE

      @[Property(asset: "lut", label: "Color LUT")]
      getter lut_asset : String? = nil

      @[Property(min: 0.0, max: 1.0, label: "LUT Intensity")]
      getter lut_intensity : Float32 = 0.34_f32

      def initialize(@name = "morning",
                     @sun_direction = V.new(0.45_f32, 0.85_f32, 0.40_f32),
                     @sun_color = Garnet::Color.srgb(1.0_f32, 0.96_f32, 0.88_f32),
                     @sun_intensity = 1.25_f32,
                     @ambient_color = Garnet::Color.srgb(0.32_f32, 0.36_f32, 0.44_f32),
                     @fog_color = Garnet::Color.srgb(0.68_f32, 0.78_f32, 0.86_f32),
                     @fog_density = 0.012_f32, @fog_height = 4.0_f32,
                     @exposure = 1.0_f32, @skybox_tint = Garnet::Color::WHITE,
                     @lut_asset = nil, @lut_intensity = 0.34_f32)
      end

      def to_preset : S::AtmospherePreset
        S::AtmospherePreset.new(name, sun_direction, sun_color, sun_intensity, ambient_color,
          fog_color, fog_density, fog_height, exposure, skybox_tint, lut_asset, lut_intensity)
      end
    end

    @[Component(id: "garnet.atmosphere_presets3d", version: 1, label: "Atmosphere Presets", category: "Lighting",
      description: "Named time-of-day / mood presets blended by Atmosphere3DPlugin")]
    struct AtmospherePresets3D
      include Authored

      @[Property(label: "Active Mood")]
      getter active : String = ""

      @[Property(min: 0.0, max: 10.0, label: "Blend Seconds")]
      getter blend_seconds : Float32 = 0.8_f32

      @[Property(label: "Presets")]
      getter presets : Array(AtmospherePresetRecord) = [] of AtmospherePresetRecord

      def initialize(@active = "", @blend_seconds = 0.8_f32,
                     @presets = [] of AtmospherePresetRecord)
      end

      def component : S::AtmospherePresets3D
        S::AtmospherePresets3D.new(presets.map(&.to_preset), active, blend_seconds)
      end
    end

    @[Component(id: "garnet.walk_surface3d", version: 1, label: "Walk Surface 3D", category: "Physics",
      description: "Elevated walkable deck, pier, bridge, or sloped ramp")]
    struct WalkSurface3D
      include Authored

      @[Property(min: 0.2, max: 200.0, label: "Width")]
      getter width : Float32 = 4.0_f32

      @[Property(min: 0.2, max: 200.0, label: "Depth")]
      getter depth : Float32 = 4.0_f32

      @[Property(min: -100.0, max: 100.0, label: "Surface Y")]
      getter surface_y : Float32 = 0.0_f32

      @[Property(min: -4.0, max: 4.0, label: "Slope Z")]
      getter slope_z : Float32 = 0.0_f32

      @[Property(min: 0.05, max: 10.0, label: "Step Height")]
      getter step_height : Float32 = 1.4_f32

      def initialize(@width = 4.0_f32, @depth = 4.0_f32, @surface_y = 0.0_f32,
                     @slope_z = 0.0_f32, @step_height = 1.4_f32)
      end

      def component : S::WalkSurface3D
        S::WalkSurface3D.new(width, depth, surface_y, slope_z, step_height)
      end
    end

    @[Component(id: "garnet.character_controller3d", version: 1, label: "Character Controller 3D", category: "Gameplay",
      description: "Player-controlled 3D character movement with collision sliding and ground snapping")]
    struct CharacterController3D
      include Authored

      @[Property(min: 0.1, max: 50.0, label: "Move Speed")]
      getter move_speed : Float32 = 7.5_f32

      @[Property(min: 0.1, max: 80.0, label: "Sprint Speed")]
      getter sprint_speed : Float32 = 11.5_f32

      @[Property(min: 0.1, max: 5.0, label: "Radius")]
      getter radius : Float32 = 0.45_f32

      @[Property(min: 1.0, max: 100.0, label: "Acceleration")]
      getter acceleration : Float32 = 18.0_f32

      @[Property(label: "Input Enabled")]
      getter? input_enabled : Bool = true

      # Standing height, feet to head: the character's capsule for
      # height-aware movement once `CollisionWorld3D#step_clearance` is set.
      @[Property(min: 0.2, max: 10.0, label: "Height")]
      getter height : Float32 = 1.8_f32

      def initialize(@move_speed = 7.5_f32, @sprint_speed = 11.5_f32, @radius = 0.45_f32,
                     @acceleration = 18.0_f32, @input_enabled = true, @height = 1.8_f32)
      end

      def component : S::CharacterController3D
        S::CharacterController3D.new(move_speed, sprint_speed, radius, acceleration, input_enabled?, height: height)
      end
    end

    @[Component(id: "garnet.camera_follow3d", version: 1, label: "Camera Follow 3D", category: "Camera",
      description: "Smooth 3D camera rig tracking a target entity or active character")]
    struct CameraFollow3D
      include Authored

      @[Property(label: "Target")]
      getter target : EntityReference(S::Transform3D)? = nil

      @[Property(label: "Offset")]
      getter offset : V = V.new(0_f32, 14.0_f32, 24.0_f32)

      @[Property(label: "Look Offset")]
      getter look_offset : V = V.new(0_f32, 1.2_f32, 0_f32)

      @[Property(min: 0.0, max: 40.0, label: "Smoothing")]
      getter smoothing : Float32 = 8.0_f32

      @[Property(label: "Fixed Pitch (rad)")]
      getter pitch : Float32? = nil

      @[Property(min: -6.3, max: 6.3, label: "Yaw (rad)")]
      getter yaw : Float32 = 0.0_f32

      @[Property(label: "Spring Arm")]
      getter? spring_arm : Bool = false

      def initialize(@target = nil,
                     @offset = V.new(0_f32, 14.0_f32, 24.0_f32),
                     @look_offset = V.new(0_f32, 1.2_f32, 0_f32),
                     @smoothing = 8.0_f32, @pitch = nil, @yaw = 0.0_f32, @spring_arm = false)
      end

      def component : S::CameraFollow3D
        S::CameraFollow3D.new(target.try(&.entity?), offset, look_offset, smoothing, pitch, yaw, spring_arm?)
      end
    end

    @[Component(id: "garnet.model3d", version: 1, label: "Model 3D", category: "Rendering",
      description: "External 3D model asset (.glb/.gltf) with optional animation clip")]
    struct Model3D
      include Authored

      @[Property(asset: "model", label: "Model Asset")]
      getter asset : String = ""

      @[Property(label: "Clip")]
      getter clip : String = ""

      @[Property(label: "Loop")]
      getter? loop : Bool = true

      @[Property(min: 0.01, max: 100.0, label: "Scale")]
      getter scale : Float32 = 1.0_f32

      @[Property(label: "Cast Shadow")]
      getter? casts_shadow : Bool = true

      def initialize(@asset = "", @clip = "", @loop = true, @scale = 1.0_f32, @casts_shadow = true)
      end

      def component : S::Model3D
        S::Model3D.new(asset, clip, loop?, scale, casts_shadow?)
      end
    end

    @[Component(id: "garnet.lod_settings3d", version: 1, label: "LOD Settings 3D", category: "Rendering",
      description: "Scene-root automatic LOD quality and distant-object crushing policy")]
    struct LODSettings3D
      include Authored

      @[Property(min: 0.1, max: 4.0, label: "LOD Bias")]
      getter lod_bias : Float32 = 1.0_f32

      @[Property(min: 0, max: 5, label: "Min LOD")]
      getter min_lod : Int32 = 0

      @[Property(min: 0.0, max: 0.5, label: "Cull Screen Fraction")]
      getter cull_fraction : Float32 = 0.008_f32

      @[Property(min: 0, max: 4, label: "Shadow LOD Bias")]
      getter shadow_lod_bias : Int32 = 1

      @[Property(min: 0.0, max: 0.5, label: "Shadow Cull Fraction")]
      getter shadow_cull_fraction : Float32 = 0.02_f32

      def initialize(@lod_bias = 1.0_f32, @min_lod = 0, @cull_fraction = 0.008_f32,
                     @shadow_lod_bias = 1, @shadow_cull_fraction = 0.02_f32)
      end

      def component : S::LODSettings3D
        S::LODSettings3D.new(lod_bias, min_lod: min_lod, cull_fraction: cull_fraction,
          shadow_lod_bias: shadow_lod_bias, shadow_cull_fraction: shadow_cull_fraction)
      end
    end

    @[Component(id: "garnet.floating_popup", version: 1, label: "Floating Popup", category: "UI",
      description: "Temporary rising text callout in 3D space")]
    struct FloatingPopup
      include Authored

      @[Property(label: "Text")]
      getter text : String = ""

      @[Property(label: "Color")]
      getter color : Garnet::Color = Garnet::Color::WHITE

      @[Property(min: 0.1, max: 30.0, label: "Lifetime")]
      getter lifetime : Float32 = 1.2_f32

      @[Property(min: -10.0, max: 20.0, label: "Rise Speed")]
      getter rise_speed : Float32 = 1.4_f32

      @[Property(label: "Offset")]
      getter offset : V = V.new(0_f32, 1.8_f32, 0_f32)

      def initialize(@text = "", @color = Garnet::Color::WHITE, @lifetime = 1.2_f32,
                     @rise_speed = 1.4_f32, @offset = V.new(0_f32, 1.8_f32, 0_f32))
      end

      def component : S::FloatingPopup
        S::FloatingPopup.new(text, color, lifetime, 0_f32, rise_speed, offset)
      end
    end

    # Registers all Phase 3 modular 3D world, visual, physics, movement, and
    # atmosphere schemas plus built-in mood actions.
    def self.register(registry : Registry, *,
                      texture_resolver : Proc(String, G::Texture?)? = nil) : Nil
      registry.register(Terrain3D, S::Terrain3D, live: true) { |t| t.component(texture_resolver) }
      registry.register(WaterPlane3D, S::WaterPlane3D, live: true) { |w| w.component }
      registry.register(FoliageField3D, S::FoliageField3D, live: true) { |f| f.component(texture_resolver) }
      registry.register(ParticleEmitter3D, S::ParticleEmitter3D, live: true) { |p| p.component }
      registry.register(LightShaft3D, S::LightShaft3D, live: true) { |l| l.component }
      registry.register(Flipbook3D.scene_binding, S::Flipbook3D, live: true, read_back: ->Flipbook3D.from(S::Flipbook3D)) { |f| f.component(texture_resolver) }
      registry.register(ContactShadow3D, S::ContactShadow3D, live: true) { |c| c.component }
      registry.register(AtmospherePresets3D, S::AtmospherePresets3D, live: true) { |a| a.component }
      registry.register(WalkSurface3D, S::WalkSurface3D, live: true) { |w| w.component }
      registry.register(CharacterController3D, S::CharacterController3D, live: true) { |c| c.component }
      registry.register(CameraFollow3D, S::CameraFollow3D, live: true) { |c| c.component }
      registry.register(Model3D, S::Model3D, live: true) { |m| m.component }
      registry.register(LODSettings3D, S::LODSettings3D, live: true) { |l| l.component }
      registry.register(FloatingPopup, S::FloatingPopup, live: true) { |p| p.component }
      AnimatorData.register(registry)
      registry.register_action(SetMoodTriggerAction) unless registry.action_schema?("garnet.set_mood")
      registry.register_action(CycleMoodTriggerAction) unless registry.action_schema?("garnet.cycle_mood")
    end
  end
end
