require "../garnet-scene-data"
require "garnet-scene"

module Garnet::SceneData
  # Standard authored 2D scene components: a node's 2D transform, a sprite
  # (a texture or a tinted rectangle) and a 2D camera.
  #
  # 2D scenes use logical units with y growing downwards, like `Scene`'s
  # 2D drawing.
  module Standard2D
    alias G = Garnet::Graphics
    alias S = Garnet::Scene::Components

    DEGREES = (::Math::PI / 180).to_f32

    @[Component(id: "garnet.transform2d", version: 1, label: "Transform 2D", category: "Core",
      description: "Position, rotation and scale in 2D (y grows downwards)")]
    struct Transform2D
      include Authored

      @[Property(min: -1_000_000.0, max: 1_000_000.0, label: "X")]
      getter x : Float32 = 0_f32

      @[Property(min: -1_000_000.0, max: 1_000_000.0, label: "Y")]
      getter y : Float32 = 0_f32

      @[Property(min: -36000.0, max: 36000.0, label: "Angle °")]
      getter angle : Float32 = 0_f32

      @[Property(min: -1000.0, max: 1000.0, label: "Scale X")]
      getter scale_x : Float32 = 1_f32

      @[Property(min: -1000.0, max: 1000.0, label: "Scale Y")]
      getter scale_y : Float32 = 1_f32

      def initialize(@x = 0_f32, @y = 0_f32, @angle = 0_f32, @scale_x = 1_f32, @scale_y = 1_f32)
      end

      # A copy with the given fields changed.
      def copy_with(x = @x, y = @y, angle = @angle, scale_x = @scale_x, scale_y = @scale_y) : self
        self.class.new(x, y, angle, scale_x, scale_y)
      end

      def_equals @x, @y, @angle, @scale_x, @scale_y

      def component : S::Transform
        S::Transform.new(x, y, angle * DEGREES, scale_x, scale_y)
      end

      # The authored value of a live transform.
      def self.from(live : S::Transform) : self
        new(live.x.round(4), live.y.round(4), (live.angle / DEGREES).round(4), live.scale_x.round(4), live.scale_y.round(4))
      end
    end

    @[Component(id: "garnet.sprite2d", version: 1, label: "Sprite 2D", category: "Rendering",
      description: "A texture, or a tinted rectangle without one, drawn at this node")]
    struct Sprite2D
      include Authored

      @[Property(asset: "texture", label: "Texture")]
      getter texture : String?

      @[Property(min: 0.0, max: 100_000.0, label: "Width")]
      getter width : Float32 = 1_f32

      @[Property(min: 0.0, max: 100_000.0, label: "Height")]
      getter height : Float32 = 1_f32

      # The point of the rectangle at the node's position, as fractions of
      # its size (0.5, 0.5 is the center).
      @[Property(min: -10.0, max: 10.0, label: "Anchor X")]
      getter anchor_x : Float32 = 0.5_f32

      @[Property(min: -10.0, max: 10.0, label: "Anchor Y")]
      getter anchor_y : Float32 = 0.5_f32

      @[Property(label: "Tint")]
      getter tint : Garnet::Color = Garnet::Color::WHITE

      @[Property(label: "Flip X")]
      getter? flip_x : Bool = false

      @[Property(label: "Flip Y")]
      getter? flip_y : Bool = false

      def initialize(@texture = nil, @width = 1_f32, @height = 1_f32, @anchor_x = 0.5_f32, @anchor_y = 0.5_f32,
                     @tint = Garnet::Color::WHITE, @flip_x = false, @flip_y = false)
      end

      def component(resolver : Proc(String, G::Texture?)? = nil) : G::Components::Sprite
        texture = self.texture.try { |id| resolver.try(&.call(id)) } || G::Drawing.white
        G::Components::Sprite.new(G::TextureRegion.new(texture), width, height, anchor_x, anchor_y, tint,
          flip_x: flip_x?, flip_y: flip_y?)
      end
    end

    @[Component(id: "garnet.camera2d", version: 1, label: "Camera 2D", category: "Camera",
      description: "Shows the 2D world around this node, or a fitted rectangle of it")]
    struct Camera2D
      include Authored

      @[Property(min: 0.01, max: 1000.0, label: "Zoom")]
      getter zoom : Float32 = 1_f32

      @[Property(min: -36000.0, max: 36000.0, label: "Rotation °")]
      getter rotation : Float32 = 0_f32

      @[Property(label: "Clear")]
      getter? clear : Bool = true

      @[Property(label: "Clear Color")]
      getter clear_color : Garnet::Color = Garnet::Color.new(0_f32, 0_f32, 0_f32, 1_f32)

      @[Property(min: -1000.0, max: 1000.0, label: "Priority")]
      getter priority : Int32 = 0

      # A world rectangle to frame instead of following the node; a zero
      # width or height turns fitting off.
      @[Property(min: -1_000_000.0, max: 1_000_000.0, label: "Fit X")]
      getter fit_x : Float32 = 0_f32

      @[Property(min: -1_000_000.0, max: 1_000_000.0, label: "Fit Y")]
      getter fit_y : Float32 = 0_f32

      @[Property(min: 0.0, max: 1_000_000.0, label: "Fit Width")]
      getter fit_width : Float32 = 0_f32

      @[Property(min: 0.0, max: 1_000_000.0, label: "Fit Height")]
      getter fit_height : Float32 = 0_f32

      @[Property(label: "Pixel Aligned")]
      getter? pixel_aligned : Bool = false

      def initialize(@zoom = 1_f32, @rotation = 0_f32, @clear = true, @clear_color = Garnet::Color.new(0_f32, 0_f32, 0_f32, 1_f32),
                     @priority = 0, @fit_x = 0_f32, @fit_y = 0_f32, @fit_width = 0_f32, @fit_height = 0_f32,
                     @pixel_aligned = false)
      end

      # The world rectangle the camera frames, or nil when it follows its node.
      def fit : Tuple(Float32, Float32, Float32, Float32)?
        {fit_x, fit_y, fit_width, fit_height} if fit_width > 0 && fit_height > 0
      end

      def component : S::Camera2D
        S::Camera2D.new(zoom, rotation * DEGREES, clear_color: clear? ? clear_color : nil, priority: priority,
          pixel_aligned: pixel_aligned?, fit: fit)
      end
    end

    @[Component(id: "garnet.material2d", version: 1, label: "Sprite Material", category: "Rendering",
      description: "Shade this sprite with a baked canvas material, keeping its texture region and tint")]
    struct SpriteMaterial
      include Authored
      ID = "garnet.material2d"

      @[Property(label: "Material", asset: "material")]
      getter material : String? = nil

      def initialize(@material = nil)
      end
    end

    @[Component(id: "garnet.post_process2d", version: 1, label: "Post Process 2D", category: "Rendering",
      description: "Filter this node and its children together, after existing effects and before masking")]
    struct PostProcess
      include Authored
      ID = "garnet.post_process2d"

      @[Property(label: "Material", asset: "material")]
      getter material : String? = nil

      def initialize(@material = nil)
      end
    end

    # Registers the standard 2D schemas. *texture_resolver* finds a sprite's
    # texture asset; without one (or for an unknown id) sprites draw white.
    def self.register(registry : Registry, *, texture_resolver : Proc(String, G::Texture?)? = nil) : Nil
      registry.register(Transform2D.scene_binding, S::Transform, live: true,
        read_back: ->(live : S::Transform) { Transform2D.from(live) }) { |value| value.component }
      registry.register(Sprite2D, G::Components::Sprite, live: true) { |value| value.component(texture_resolver) }
      registry.register(SpriteMaterial, S::MaterialRef2D, live: true) { |value| S::MaterialRef2D.new(value.material || "") }
      registry.register(PostProcess, S::PostProcessRef2D, live: true) { |value| S::PostProcessRef2D.new(value.material || "") }
      registry.register(Camera2D, S::Camera2D, live: true) { |value| value.component }
    end
  end
end
