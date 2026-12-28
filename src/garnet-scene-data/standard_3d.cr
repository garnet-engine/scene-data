require "./transform3d"
require "./triggers"
require "./shader_materials"
require "./material_assets"

module Garnet::SceneData
  # Standard authored 3D scene components covering cameras, lighting, fog,
  # cascaded shadows, SSAO, edge lines, planar reflections, and post-processing.
  module Standard3D
    alias G = Garnet::Graphics
    alias S = Garnet::Scene::Components
    alias V = Garnet::Math::Vec3

    enum LightKind
      Directional
      Point
      Spot
    end

    @[Component(id: "garnet.visibility", version: 1, label: "Visibility", category: "Core",
      description: "Toggle whether this entity and its subtree are rendered")]
    struct Visibility
      include Authored

      @[Property(label: "Visible")]
      getter? visible : Bool = true

      def initialize(@visible = true)
      end
    end

    @[Component(id: "garnet.billboard3d", version: 1, label: "Billboard 3D", category: "Rendering",
      description: "Face this entity toward the active 3D camera")]
    struct Billboard3D
      include Authored

      @[Property(label: "Upright Only")]
      getter? upright : Bool = true

      def initialize(@upright = true)
      end
    end

    @[Component(id: "garnet.world_ui3d", version: 1, label: "World UI", category: "Rendering",
      description: "Place a UI screen in the scene. Add Billboard 3D to face the camera.")]
    struct WorldPanel < Garnet::Component
      include Authored

      @[Property(asset: "ui", label: "Screen")]
      getter screen : String?

      @[Property(min: 16, max: 4096, label: "Pixel Width")]
      getter pixel_width : Int32 = 512

      @[Property(min: 16, max: 4096, label: "Pixel Height")]
      getter pixel_height : Int32 = 256

      @[Property(min: 0.01, max: 1000.0, label: "World Width")]
      getter world_width : Float32 = 2_f32

      @[Property(label: "Interactive")]
      getter? interactive : Bool = true

      @[Property(label: "Double Sided")]
      getter? double_sided : Bool = false

      def initialize(@screen = nil, @pixel_width = 512, @pixel_height = 256, @world_width = 2_f32,
                     @interactive = true, @double_sided = false)
      end
    end

    @[Component(id: "garnet.camera3d", version: 1, label: "Camera 3D", category: "Camera",
      description: "3D perspective or orthographic camera projection")]
    struct Camera3D
      include Authored

      @[Property(label: "Orthographic")]
      getter? orthographic : Bool = false

      @[Property(min: 10.0, max: 120.0, label: "FOV (deg)")]
      getter fov_degrees : Float32 = 42.0_f32

      @[Property(min: 0.5, max: 200.0, label: "Ortho Height")]
      getter ortho_height : Float32 = 10.0_f32

      @[Property(min: 0.01, max: 50.0, label: "Near Clip")]
      getter near : Float32 = 0.25_f32

      @[Property(min: 1.0, max: 2000.0, label: "Far Clip")]
      getter far : Float32 = 200.0_f32

      def initialize(@orthographic = false, @fov_degrees = 42.0_f32, @ortho_height = 10.0_f32,
                     @near = 0.25_f32, @far = 200.0_f32)
      end

      def component : S::Camera3D
        far_safe = {far, near + 0.5_f32}.max
        if orthographic?
          S::Camera3D.orthographic(ortho_height, near: near, far: far_safe)
        else
          S::Camera3D.perspective((fov_degrees * ::Math::PI / 180.0).to_f32, near: near, far: far_safe)
        end
      end
    end

    @[Component(id: "garnet.screen_camera3d", version: 1, label: "Screen Camera 3D", category: "Camera",
      description: "Marks a Camera 3D entity to render directly to the screen through Scene::Plugin")]
    struct ScreenCamera3D
      include Authored

      @[Property(label: "Active")]
      getter? active : Bool = true

      @[Property(min: -100.0, max: 100.0, label: "Priority")]
      getter priority : Int32 = 0

      @[Property(min: -1000.0, max: 1000.0, label: "Render Layer")]
      getter layer : Int32 = Garnet::Scene::RenderQueue::WORLD

      @[Property(label: "Clear Color")]
      getter clear_color : Garnet::Color?

      def initialize(@active = true, @priority = 0, @layer = Garnet::Scene::RenderQueue::WORLD,
                     @clear_color = nil)
      end

      def component : S::ScreenCamera3D
        S::ScreenCamera3D.new(active: active?, priority: priority, layer: layer, clear_color: clear_color)
      end
    end

    @[Component(id: "garnet.scene3d_root", version: 1, label: "Scene 3D Root", category: "Core",
      description: "Marks a root entity for 3D scene extraction by ScreenCamera3D")]
    struct Scene3DRoot
      include Authored

      @[Property(min: 1.0, max: 65535.0, label: "Layer Mask")]
      getter layers : UInt32 = 1_u32

      def initialize(@layers = 1_u32)
      end

      def component : S::Scene3DRoot
        S::Scene3DRoot.new(layers)
      end
    end

    @[Component(id: "garnet.light3d", version: 1, label: "Light 3D", category: "Lighting",
      description: "Directional sun, point lantern, or spotlight source")]
    struct Light3D
      include Authored

      @[Property(label: "Kind")]
      getter kind : LightKind = LightKind::Point

      @[Property(label: "Color")]
      getter color : Garnet::Color = Garnet::Color.new(1.0_f32, 0.94_f32, 0.82_f32, 1.0_f32)

      @[Property(min: 0.0, max: 10.0, label: "Intensity")]
      getter intensity : Float32 = 1.2_f32

      @[Property(min: 0.1, max: 200.0, label: "Range")]
      getter range : Float32 = 8.0_f32

      @[Property(label: "Direction")]
      getter direction : V = V.new(0.45_f32, 0.85_f32, 0.40_f32)

      @[Property(min: 1.0, max: 80.0, label: "Inner Cone °")]
      getter inner_degrees : Float32 = 18.0_f32

      @[Property(min: 2.0, max: 85.0, label: "Outer Cone °")]
      getter outer_degrees : Float32 = 32.0_f32

      def initialize(@kind = LightKind::Point,
                     @color = Garnet::Color.new(1.0_f32, 0.94_f32, 0.82_f32, 1.0_f32),
                     @intensity = 1.2_f32, @range = 8.0_f32,
                     @direction = V.new(0.45_f32, 0.85_f32, 0.40_f32),
                     @inner_degrees = 18.0_f32, @outer_degrees = 32.0_f32)
      end

      def component : S::Light3D
        dir = direction.normalized? || V.new(0.0_f32, 1.0_f32, 0.0_f32)
        light = case kind
                in .directional?
                  G::Light3D.directional(dir, color, intensity)
                in .point?
                  G::Light3D.point(V.new, range, color, intensity)
                in .spot?
                  inner_rad = (inner_degrees * ::Math::PI / 180.0).to_f32
                  outer_rad = ({outer_degrees, inner_degrees + 1.0_f32}.max.clamp(2.0_f32, 85.0_f32) * ::Math::PI / 180.0).to_f32
                  G::Light3D.spot(V.new, dir, range, inner: inner_rad, outer: outer_rad, color: color, intensity: intensity)
                end
        S::Light3D.new(light)
      end
    end

    @[Component(id: "garnet.environment3d", version: 1, label: "Environment & Fog", category: "Lighting",
      description: "Scene ambient lighting, distance atmospheric fog, and ground-hugging mist")]
    struct Environment3D
      include Authored

      @[Property(label: "Ambient Color")]
      getter ambient : Garnet::Color = Garnet::Color.new(0.32_f32, 0.36_f32, 0.44_f32, 1.0_f32)

      @[Property(label: "Distance Fog")]
      getter? fog_enabled : Bool = true

      @[Property(label: "Fog Color")]
      getter fog_color : Garnet::Color = Garnet::Color.new(0.68_f32, 0.78_f32, 0.86_f32, 1.0_f32)

      @[Property(min: 0.0, max: 0.25, label: "Fog Density")]
      getter fog_density : Float32 = 0.012_f32

      @[Property(min: -20.0, max: 50.0, label: "Fog Height")]
      getter fog_height : Float32 = 4.0_f32

      @[Property(min: 0.0, max: 2.0, label: "Fog Falloff")]
      getter fog_falloff : Float32 = 0.08_f32

      @[Property(min: 0.0, max: 2.0, label: "Sun Scatter")]
      getter fog_scatter : Float32 = 0.25_f32

      @[Property(min: 0.0, max: 0.95, label: "Scatter Anisotropy")]
      getter fog_anisotropy : Float32 = 0.65_f32

      @[Property(label: "Ground Mist")]
      getter? ground_fog_enabled : Bool = false

      @[Property(label: "Mist Color")]
      getter ground_fog_color : Garnet::Color = Garnet::Color.new(0.76_f32, 0.86_f32, 0.90_f32, 1.0_f32)

      @[Property(min: 0.0, max: 0.25, label: "Mist Density")]
      getter ground_fog_density : Float32 = 0.018_f32

      @[Property(min: -10.0, max: 30.0, label: "Mist Height")]
      getter ground_fog_height : Float32 = 0.8_f32

      @[Property(min: 0.0, max: 4.0, label: "Mist Falloff")]
      getter ground_fog_falloff : Float32 = 0.65_f32

      @[Property(asset: "texture", label: "Environment Map (IBL)")]
      getter environment_map : String?

      @[Property(min: 0.0, max: 4.0, label: "Specular IBL Intensity")]
      getter specular_intensity : Float32 = 0.85_f32

      @[Property(min: 0.0, max: 4.0, label: "Diffuse Probe Intensity")]
      getter diffuse_probe_intensity : Float32 = 0.55_f32

      @[Property(label: "Hemisphere Bounce Probe")]
      getter? hemisphere_enabled : Bool = false

      @[Property(label: "Sky Irradiance")]
      getter sky_color : Garnet::Color = Garnet::Color.new(0.42_f32, 0.64_f32, 0.92_f32, 1.0_f32)

      @[Property(label: "Horizon Irradiance")]
      getter horizon_color : Garnet::Color = Garnet::Color.new(0.86_f32, 0.84_f32, 0.78_f32, 1.0_f32)

      @[Property(label: "Ground Bounce")]
      getter ground_color : Garnet::Color = Garnet::Color.new(0.46_f32, 0.38_f32, 0.28_f32, 1.0_f32)

      def initialize(@ambient = Garnet::Color.new(0.32_f32, 0.36_f32, 0.44_f32, 1.0_f32),
                     @fog_enabled = true,
                     @fog_color = Garnet::Color.new(0.68_f32, 0.78_f32, 0.86_f32, 1.0_f32),
                     @fog_density = 0.012_f32, @fog_height = 4.0_f32, @fog_falloff = 0.08_f32,
                     @fog_scatter = 0.25_f32, @fog_anisotropy = 0.65_f32,
                     @ground_fog_enabled = false,
                     @ground_fog_color = Garnet::Color.new(0.76_f32, 0.86_f32, 0.90_f32, 1.0_f32),
                     @ground_fog_density = 0.018_f32, @ground_fog_height = 0.8_f32,
                     @ground_fog_falloff = 0.65_f32,
                     @environment_map = nil, @specular_intensity = 0.85_f32,
                     @diffuse_probe_intensity = 0.55_f32, @hemisphere_enabled = false,
                     @sky_color = Garnet::Color.new(0.42_f32, 0.64_f32, 0.92_f32, 1.0_f32),
                     @horizon_color = Garnet::Color.new(0.86_f32, 0.84_f32, 0.78_f32, 1.0_f32),
                     @ground_color = Garnet::Color.new(0.46_f32, 0.38_f32, 0.28_f32, 1.0_f32))
      end

      def component(resolver : Proc(String, G::Texture?)? = nil) : S::Environment3D
        fog = fog_enabled? && fog_density > 0 ? G::Fog3D.new(fog_color, fog_density, fog_height, fog_falloff,
          scatter: fog_scatter, anisotropy: fog_anisotropy) : nil
        ground = ground_fog_enabled? && ground_fog_density > 0 ? G::Fog3D.new(ground_fog_color,
          ground_fog_density, ground_fog_height, ground_fog_falloff) : nil
        env_tex = (id = environment_map) ? resolver.try(&.call(id)) : nil
        spec_env = env_tex && specular_intensity > 0 ? G::SpecularEnvironment3D.new(env_tex.with_mipmaps, specular_intensity) : nil
        S::Environment3D.new(G::Environment3D.new(ambient, [] of G::Light3D, fog, ground,
          diffuse_probe: resolve_diffuse_probe(env_tex), specular_environment: spec_env))
      end

      private def resolve_diffuse_probe(env_tex : G::Texture?) : G::DiffuseProbe3D?
        return unless diffuse_probe_intensity > 0
        if hemisphere_enabled?
          G::DiffuseProbe3D.hemisphere(sky_color, horizon_color, ground_color, intensity: diffuse_probe_intensity)
        elsif env_tex
          G::DiffuseProbe3D.from_texture(env_tex, intensity: diffuse_probe_intensity)
        end
      end
    end

    @[Component(id: "garnet.shadows3d", version: 1, label: "Cascaded Shadows", category: "Lighting",
      description: "2- or 3-cascade directional shadow maps with texel snapping")]
    struct CascadedShadow3D
      include Authored

      @[Property(min: 256.0, max: 4096.0, label: "Resolution")]
      getter resolution : Int32 = 1024

      @[Property(min: 2.0, max: 3.0, label: "Cascades")]
      getter cascades : Int32 = 3

      @[Property(min: 0.0, max: 1.0, label: "PSSM Lambda")]
      getter lambda : Float32 = 0.65_f32

      @[Property(min: 10.0, max: 250.0, label: "Max Distance")]
      getter max_distance : Float32 = 55.0_f32

      @[Property(min: 0.0, max: 0.02, label: "Depth Bias")]
      getter bias : Float32 = 0.0014_f32

      @[Property(min: 0.0, max: 1.0, label: "Strength")]
      getter strength : Float32 = 0.92_f32

      @[Property(label: "Soft Filtered")]
      getter? filtered : Bool = true

      @[Property(min: 0.0, max: 0.5, label: "Cascade Blend")]
      getter blend : Float32 = 0.15_f32

      @[Property(min: 0.0, max: 100.0, label: "Depth Padding")]
      getter depth_padding : Float32 = 20.0_f32

      def initialize(@resolution = 1024, @cascades = 3, @lambda = 0.65_f32,
                     @max_distance = 55.0_f32, @bias = 0.0014_f32, @strength = 0.92_f32,
                     @filtered = true, @blend = 0.15_f32, @depth_padding = 20.0_f32)
      end

      def component : S::CascadedShadow3D
        S::CascadedShadow3D.new(
          resolution: resolution.clamp(256, 4096),
          cascades: cascades.clamp(2, 3),
          lambda: lambda.clamp(0_f32, 1_f32),
          max_distance: max_distance,
          bias: bias,
          strength: strength.clamp(0_f32, 1_f32),
          filtered: filtered?,
          blend: blend.clamp(0_f32, 0.5_f32),
          depth_padding: depth_padding,
        )
      end
    end

    @[Component(id: "garnet.ssao3d", version: 1, label: "SSAO (GTAO)", category: "Effects",
      description: "Screen-space horizon ambient occlusion with bilateral blur")]
    struct SSAO3D
      include Authored

      @[Property(min: 0.1, max: 5.0, label: "Radius")]
      getter radius : Float32 = 0.85_f32

      @[Property(min: 0.0, max: 2.0, label: "Intensity")]
      getter intensity : Float32 = 0.55_f32

      @[Property(min: 0.0, max: 0.5, label: "Bias")]
      getter bias : Float32 = 0.04_f32

      @[Property(min: 0.0, max: 200.0, label: "Fade Distance")]
      getter distance : Float32 = 60.0_f32

      @[Property(min: 4.0, max: 32.0, label: "Samples")]
      getter samples : Int32 = 8

      def initialize(@radius = 0.85_f32, @intensity = 0.55_f32, @bias = 0.04_f32,
                     @distance = 60.0_f32, @samples = 8)
      end

      def component : S::SSAO3D
        S::SSAO3D.new(G::SSAO3D.new(radius, intensity, bias, distance, samples.clamp(4, 32)))
      end
    end

    @[Component(id: "garnet.edges3d", version: 1, label: "Ink Edges 3D", category: "Effects",
      description: "Screen-space contour and crease ink lines over opaque geometry")]
    struct Edges3D
      include Authored

      @[Property(label: "Line Color")]
      getter color : Garnet::Color = Garnet::Color.new(0.08_f32, 0.08_f32, 0.10_f32, 0.85_f32)

      @[Property(min: 0.0, max: 6.0, label: "Contour px")]
      getter contour_pixels : Float32 = 1.2_f32

      @[Property(min: 0.0, max: 6.0, label: "Crease px")]
      getter crease_pixels : Float32 = 0.8_f32

      @[Property(min: 5.0, max: 175.0, label: "Crease Angle °")]
      getter crease_angle : Float32 = 45.0_f32

      @[Property(min: 0.001, max: 0.5, label: "Depth Step")]
      getter depth_step : Float32 = 0.015_f32

      @[Property(min: 0.0, max: 200.0, label: "Fade Distance")]
      getter distance : Float32 = 0.0_f32

      def initialize(@color = Garnet::Color.new(0.08_f32, 0.08_f32, 0.10_f32, 0.85_f32),
                     @contour_pixels = 1.2_f32, @crease_pixels = 0.8_f32,
                     @crease_angle = 45.0_f32, @depth_step = 0.015_f32, @distance = 0.0_f32)
      end

      def component : S::Edges3D
        S::Edges3D.new(G::Edges3D.new(color, contour_pixels, crease_pixels, crease_angle, depth_step, distance))
      end
    end

    @[Component(id: "garnet.planar_reflection3d", version: 1, label: "Planar Reflection", category: "Effects",
      description: "Mirrored reflection pass clipped above a horizontal plane (e.g. water)")]
    struct PlanarReflection3D
      include Authored

      @[Property(min: -50.0, max: 50.0, label: "Plane Y")]
      getter water_y : Float32 = 0.0_f32

      @[Property(min: 64.0, max: 2048.0, label: "Width")]
      getter width : Int32 = 512

      @[Property(min: 64.0, max: 2048.0, label: "Height")]
      getter height : Int32 = 288

      def initialize(@water_y = 0.0_f32, @width = 512, @height = 288)
      end

      def component : S::PlanarReflection3D
        S::PlanarReflection3D.new(G::ClipPlane3D.above_y(water_y), width.clamp(64, 2048), height.clamp(64, 2048))
      end
    end

    @[Component(id: "garnet.sky_material3d", version: 1, label: "Sky Material", category: "Camera",
      description: "Draw a material behind the 3D scene before camera effects")]
    struct SkyMaterial3D
      include Authored
      ID = "garnet.sky_material3d"

      @[Property(label: "Material", asset: "material")]
      getter material : String? = nil

      @[Property(label: "Enabled")]
      getter? enabled : Bool = true

      def initialize(@material = nil, @enabled = true)
      end
    end

    @[Component(id: "garnet.camera_material3d", version: 1, label: "Camera Material", category: "Camera",
      description: "Filter the combined 3D camera image after lens effects and antialiasing")]
    struct CameraMaterial3D
      include Authored
      ID = "garnet.camera_material3d"

      @[Property(label: "Material", asset: "material")]
      getter material : String? = nil

      @[Property(label: "Enabled")]
      getter? enabled : Bool = true

      def initialize(@material = nil, @enabled = true)
      end
    end

    @[Component(id: "garnet.post_process3d", version: 1, label: "Post-Processing", category: "Camera",
      description: "Per-camera lens & film effects (HDR Bloom, Bokeh DoF, Tone Mapping, 3D Color LUT, Skybox)")]
    struct PostProcess3D
      include Authored

      @[Property(label: "HDR Bloom")]
      getter? bloom_enabled : Bool = true

      @[Property(min: 0.1, max: 4.0, label: "Bloom Threshold")]
      getter bloom_threshold : Float32 = 0.92_f32

      @[Property(min: 0.0, max: 2.0, label: "Bloom Knee")]
      getter bloom_knee : Float32 = 0.45_f32

      @[Property(min: 0.0, max: 3.0, label: "Bloom Intensity")]
      getter bloom_intensity : Float32 = 0.42_f32

      @[Property(min: 0.5, max: 12.0, label: "Bloom Radius")]
      getter bloom_radius : Float32 = 3.2_f32

      @[Property(min: 1.0, max: 6.0, label: "Bloom Levels")]
      getter bloom_levels : Int32 = 4

      @[Property(label: "Depth of Field")]
      getter? dof_enabled : Bool = true

      @[Property(min: 1.0, max: 120.0, label: "Focus Distance")]
      getter dof_focus_distance : Float32 = 16.0_f32

      @[Property(min: 0.5, max: 60.0, label: "Focus Range")]
      getter dof_focus_range : Float32 = 6.5_f32

      @[Property(min: 0.0, max: 24.0, label: "Near Bokeh px")]
      getter dof_near_radius : Float32 = 4.5_f32

      @[Property(min: 0.0, max: 24.0, label: "Far Bokeh px")]
      getter dof_far_radius : Float32 = 7.5_f32

      @[Property(label: "Tone Map")]
      getter? tone_map_enabled : Bool = true

      @[Property(label: "Tone Map Mode")]
      getter tone_map_mode : G::ToneMap::Mode = G::ToneMap::Mode::ACES

      @[Property(min: 0.2, max: 4.0, label: "Exposure")]
      getter exposure : Float32 = 1.0_f32

      @[Property(asset: "lut", label: "Color LUT")]
      getter lut : String?

      @[Property(min: 0.0, max: 1.0, label: "LUT Intensity")]
      getter lut_intensity : Float32 = 0.34_f32

      @[Property(label: "Vignette")]
      getter? vignette_enabled : Bool = false

      @[Property(min: 0.0, max: 2.0, label: "Vignette Intensity")]
      getter vignette_intensity : Float32 = 0.25_f32

      @[Property(min: 0.05, max: 1.5, label: "Vignette Smoothness")]
      getter vignette_smoothness : Float32 = 0.5_f32

      @[Property(min: 0.2, max: 2.0, label: "Vignette Roundness")]
      getter vignette_roundness : Float32 = 1.0_f32

      @[Property(label: "FXAA")]
      getter? antialias : Bool = false

      @[Property(asset: "texture", label: "Skybox")]
      getter skybox : String?

      @[Property(label: "Skybox Tint")]
      getter skybox_tint : Garnet::Color = Garnet::Color::WHITE

      def initialize(@bloom_enabled = true, @bloom_threshold = 0.92_f32, @bloom_knee = 0.45_f32,
                     @bloom_intensity = 0.42_f32, @bloom_radius = 3.2_f32, @bloom_levels = 4,
                     @dof_enabled = true, @dof_focus_distance = 16.0_f32, @dof_focus_range = 6.5_f32,
                     @dof_near_radius = 4.5_f32, @dof_far_radius = 7.5_f32,
                     @tone_map_enabled = true, @tone_map_mode = G::ToneMap::Mode::ACES, @exposure = 1.0_f32,
                     @lut = nil, @lut_intensity = 0.34_f32,
                     @vignette_enabled = false, @vignette_intensity = 0.25_f32,
                     @vignette_smoothness = 0.5_f32, @vignette_roundness = 1.0_f32,
                     @antialias = false, @skybox = nil, @skybox_tint = Garnet::Color::WHITE)
      end

      def component(resolver : Proc(String, G::Texture?)? = nil) : S::PostProcess3D
        bloom = bloom_enabled? ? G::Bloom.new(
          threshold: bloom_threshold, knee: bloom_knee, intensity: bloom_intensity,
          levels: bloom_levels.clamp(1, 6), radius: bloom_radius) : nil
        dof = dof_enabled? ? S::DepthOfFieldConfig.new(
          dof_focus_distance, dof_focus_range, dof_near_radius, dof_far_radius) : nil
        tone = tone_map_enabled? ? G::ToneMap.new(exposure: exposure, mode: tone_map_mode) : nil
        lut_tex = (id = lut) ? resolver.try(&.call(id)) : nil
        color_lut = lut_tex ? G::ColorLUT.new(lut_tex, lut_intensity.clamp(0_f32, 1_f32)) : nil
        vignette = vignette_enabled? ? G::Vignette.new(
          intensity: vignette_intensity, smoothness: vignette_smoothness, roundness: vignette_roundness) : nil
        aa = antialias? ? G::Antialias.new : nil
        sky_tex = (id = skybox) ? resolver.try(&.call(id)) : nil
        S::PostProcess3D.new(bloom: bloom, depth_of_field: dof, tone_map: tone,
          color_lut: color_lut, vignette: vignette, antialias: aa,
          skybox: sky_tex, skybox_tint: skybox_tint)
      end
    end

    @[Component(id: "garnet.unit_box3d", version: 1, label: "Unit Box 3D", category: "Rendering",
      description: "Centered box for a Fog Volume or surface material. Set its dimensions with Transform 3D.")]
    struct UnitBox3D
      include Authored

      @[Property(label: "Fallback tint")]
      getter tint : Garnet::Color = Garnet::Color::WHITE

      def initialize(@tint = Garnet::Color::WHITE)
      end

      def component : S::MeshDrawable3D
        S::MeshDrawable3D.new(G::Mesh3D::UNIT_BOX, G::Material3D.new(tint))
      end
    end

    @[Component(id: "garnet.decal3d", version: 1, label: "Projected Decal", category: "Rendering",
      description: "Scene-depth PBR projected box decal (Albedo+Alpha, Normal, ORM, angle & depth fade)")]
    struct Decal3D
      include Authored

      @[Property(asset: "texture", label: "Albedo")]
      getter albedo : String?

      @[Property(asset: "texture", label: "Normal Map")]
      getter normal_map : String?

      @[Property(asset: "texture", label: "ORM Map")]
      getter orm_map : String?

      @[Property(asset: "texture", label: "Occlusion Map")]
      getter occlusion_map : String?

      @[Property(asset: "texture", label: "Emissive Map")]
      getter emissive_map : String?

      @[Property(label: "Size")]
      getter size : Garnet::Math::Vec3 = Garnet::Math::Vec3.new(1_f32, 1_f32, 1_f32)

      @[Property(label: "Tint")]
      getter tint : Garnet::Color = Garnet::Color::WHITE

      @[Property(min: 0.0, max: 1.0, label: "Opacity")]
      getter opacity : Float32 = 1.0_f32

      @[Property(min: 0.0, max: 1.0, label: "Metallic")]
      getter metallic : Float32 = 0.0_f32

      @[Property(min: 0.0, max: 1.0, label: "Roughness")]
      getter roughness : Float32 = 0.8_f32

      @[Property(min: 0.0, max: 4.0, label: "Normal Scale")]
      getter normal_scale : Float32 = 1.0_f32

      @[Property(min: 0.0, max: 1.0, label: "Occlusion Strength")]
      getter occlusion_strength : Float32 = 1.0_f32

      @[Property(label: "Emission")]
      getter emission : Garnet::Color = Garnet::Color::BLACK

      @[Property(min: 0.0, max: 0.99, label: "Angle Cutoff")]
      getter angle_cutoff : Float32 = 0.25_f32

      @[Property(min: 0.0, max: 1.0, label: "Angle Fade")]
      getter angle_fade : Float32 = 0.2_f32

      @[Property(min: 0.0, max: 0.5, label: "Depth Fade")]
      getter depth_fade : Float32 = 0.15_f32

      @[Property(min: 0.0, max: 0.5, label: "Edge Fade")]
      getter edge_fade : Float32 = 0.05_f32

      @[Property(label: "ORM Packed")]
      getter? orm_packed : Bool = true

      @[Property(label: "Unlit")]
      getter? unlit : Bool = false

      @[Property(label: "Sort Order")]
      getter sort_order : Int32 = 0

      def initialize(@albedo = nil, @normal_map = nil, @orm_map = nil, @occlusion_map = nil, @emissive_map = nil,
                     @size = Garnet::Math::Vec3.new(1_f32, 1_f32, 1_f32), @tint = Garnet::Color::WHITE,
                     @opacity = 1.0_f32, @metallic = 0.0_f32, @roughness = 0.8_f32,
                     @normal_scale = 1.0_f32, @occlusion_strength = 1.0_f32, @emission = Garnet::Color::BLACK,
                     @angle_cutoff = 0.25_f32, @angle_fade = 0.2_f32, @depth_fade = 0.15_f32, @edge_fade = 0.05_f32,
                     @orm_packed = true, @unlit = false, @sort_order = 0)
      end

      def component(resolver : Proc(String, G::Texture?)? = nil) : S::Decal3D
        S::Decal3D.new(
          resolve_tex(albedo, resolver),
          normal_map: resolve_tex(normal_map, resolver),
          orm_map: resolve_tex(orm_map, resolver),
          occlusion_map: resolve_tex(occlusion_map, resolver),
          emissive_map: resolve_tex(emissive_map, resolver),
          size: size, tint: tint, opacity: opacity, metallic: metallic, roughness: roughness,
          normal_scale: normal_scale, occlusion_strength: occlusion_strength, emission: emission,
          angle_cutoff: angle_cutoff, angle_fade: angle_fade, depth_fade: depth_fade, edge_fade: edge_fade,
          orm_packed: orm_packed?, unlit: unlit?, sort_order: sort_order
        )
      end

      private def resolve_tex(id : String?, resolver : Proc(String, G::Texture?)?) : G::Texture?
        id ? resolver.try(&.call(id)) : nil
      end
    end

    # Registers all standard 3D scene, lighting, effect, and trigger schemas.
    def self.register(registry : Registry, *,
                      texture_resolver : Proc(String, G::Texture?)? = nil) : Nil
      Transform3D.register(registry)
      Triggers.register(registry)
      registry.register(UnitBox3D, S::MeshDrawable3D, live: true) { |box| box.component }
      registry.register(Visibility, S::Visibility, live: true) { |v| S::Visibility.new(v.visible?) }
      registry.register(WorldPanel, live: true)
      registry.register(Billboard3D, S::Billboard3D, live: true) { |b| S::Billboard3D.new(b.upright?) }
      registry.register(Camera3D, S::Camera3D, live: true) { |c| c.component }
      registry.register(ScreenCamera3D, S::ScreenCamera3D, live: true) { |c| c.component }
      registry.register(Scene3DRoot, S::Scene3DRoot, live: true) { |r| r.component }
      registry.register(Light3D, S::Light3D, live: true) { |l| l.component }
      registry.register(Environment3D, S::Environment3D, live: true) { |e| e.component(texture_resolver) }
      registry.register(CascadedShadow3D, S::CascadedShadow3D, live: true) { |s| s.component }
      registry.register(SSAO3D, S::SSAO3D, live: true) { |s| s.component }
      registry.register(Edges3D, S::Edges3D, live: true) { |e| e.component }
      registry.register(PlanarReflection3D, S::PlanarReflection3D, live: true) { |r| r.component }
      registry.register(SkyMaterial3D, S::SkyMaterial3D, live: true) { |p| S::SkyMaterial3D.new(p.material || "", p.enabled?) }
      registry.register(CameraMaterial3D, S::PostProcessRef3D, live: true) { |p| S::PostProcessRef3D.new(p.material || "", p.enabled?) }
      registry.register(PostProcess3D, S::PostProcess3D, live: true) { |p| p.component(texture_resolver) }
      registry.register(Decal3D, S::Decal3D, live: true) { |d| d.component(texture_resolver) }
      ShaderMaterials.register_builtin(registry)
      MaterialAssets.register(registry, texture_resolver: texture_resolver)
    end
  end
end
