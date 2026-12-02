require "garnet-scene-data/editor/viewport"
require "garnet-scene-data/ui_actions"
require "garnet-scene-data/material_assets"

module WorkshopProject
  alias D = Garnet::SceneData
  alias E = Garnet::Editor
  alias G = Garnet::Graphics
  alias U = Garnet::UI
  alias L = Garnet::Layout
  alias S = Garnet::Scene::Components
  alias V = Garnet::Math::Vec3
  alias M = Garnet::Math::Mat4

  DEFAULT_SCENE   = {{ read_file("#{__DIR__}/scenes/workshop.json") }}
  BEACON_SCENE    = {{ read_file("#{__DIR__}/scenes/beacon.json") }}
  BEACON_ID       = "workshop.beacon"
  MESH_TYPE       = "workshop.mesh"
  VISIBILITY_TYPE = "workshop.visibility"

  # How shiny a mesh's material is.
  enum Finish
    Matte
    Satin
    Gloss

    def roughness : Float32
      case self
      in .matte? then 0.75_f32
      in .satin? then 0.45_f32
      in .gloss? then 0.2_f32
      end
    end
  end

  # Configuration of a mesh drawable. The `r`, `g` and `b` keys keep version 1 documents valid.
  @[D::Component(id: MESH_TYPE, version: 1)]
  struct MeshSetup
    include D::Authored

    @[D::Property(asset: "mesh")]
    getter mesh : String = "Block"
    @[D::Property(key: "r", min: 0, max: 1)]
    getter red : Float32 = 0.5_f32
    @[D::Property(key: "g", min: 0, max: 1)]
    getter green : Float32 = 0.5_f32
    @[D::Property(key: "b", min: 0, max: 1)]
    getter blue : Float32 = 0.5_f32
    @[D::Property]
    getter emission : Garnet::Color = Garnet::Color::BLACK
    @[D::Property]
    getter finish : Finish = Finish::Matte

    def initialize(@mesh = "Block", @red = 0.5_f32, @green = 0.5_f32, @blue = 0.5_f32,
                   @emission = Garnet::Color::BLACK, @finish = Finish::Matte)
    end
  end

  @[D::Component(id: VISIBILITY_TYPE, version: 1)]
  struct VisibilitySetup
    include D::Authored

    @[D::Property]
    getter visible : Bool = true

    def initialize(@visible = true)
    end
  end

  @[D::Component(id: "workshop.turn", version: 1)]
  struct Turn
    include D::Authored

    @[D::Property]
    getter target : D::EntityReference(S::Transform3D)

    def initialize(@target)
    end
  end

  MESH = MeshSetup.scene_binding

  private def self.mesh(sides : Int32, *, offset = 0_f32, radius = 0.5_f32) : G::Mesh3D
    positions = [] of Float32
    normals = [] of Float32
    indices = [] of UInt32
    add = ->(vertices : Array(V), normal : V) do
      start = (positions.size // 3).to_u32
      vertices.each do |vertex|
        positions.concat([vertex.x, vertex.y, vertex.z])
        normals.concat([normal.x, normal.y, normal.z])
      end
      (vertices.size - 2).times { |i| indices.concat([start, start + i.to_u32 + 1, start + i.to_u32 + 2]) }
    end
    ring = Array(V).new(sides) do |i|
      angle = offset + (2 * ::Math::PI * i / sides).to_f32
      V.new(::Math.cos(angle) * radius, 0_f32, ::Math.sin(angle) * radius)
    end
    up = V.new(0_f32, 0.5_f32, 0_f32)
    sides.times do |i|
      a, b = ring[i], ring[(i + 1) % sides]
      add.call([a - up, a + up, b + up, b - up], (a + b).normalized)
    end
    add.call(ring.reverse.map { |p| p + up }, V.new(0_f32, 1_f32, 0_f32))
    add.call(ring.map { |p| p - up }, V.new(0_f32, -1_f32, 0_f32))
    G::Mesh3D.new(G::Stream(Float32).new(positions), G::Stream(UInt32).new(indices),
      normals: G::Stream(Float32).new(normals))
  end

  GEOMETRY = {"Block"    => mesh(4, offset: (::Math::PI / 4).to_f32, radius: 0.5_f32 * ::Math.sqrt(2_f32)),
              "Cylinder" => mesh(16)}

  # Builds the workshop registry. With *embedded_assets*, the beacon scene
  # compiled into the executable is registered too; a project session
  # registers scenes from the asset database instead.
  def self.registry(font : Garnet::Text::FontFamily, *, embedded_assets = true) : D::Registry
    registry = base_registry(font)
    registry.scene_asset(BEACON_ID, BEACON_SCENE) if embedded_assets
    registry
  end

  # Builds the workshop registry over the asset database in *directory*.
  #
  # `beacon.json` and `workshop.json` are tracked by sidecars as the scenes
  # `workshop.beacon` and `workshop.main`, so the database knows which scenes
  # place the beacon.
  def self.open(font : Garnet::Text::FontFamily, directory : String = "#{__DIR__}/scenes") : Tuple(D::Registry, Garnet::Content::AssetDatabase)
    registry = base_registry(font)
    database = Garnet::Content::AssetDatabase.new(directory)
    database.register(D::SceneImporter.new(registry))
    database.scan
    registry.asset_database = database
    registry.scene_assets(database)
    {registry, database}
  end

  private def self.base_registry(font : Garnet::Text::FontFamily) : D::Registry
    registry = D::Registry.new
    E::Transform.register(registry)
    D::UIActions.register(registry)
    D::MaterialAssets.register(registry)
    registry.register(VisibilitySetup, S::Visibility) { |setup| S::Visibility.new(setup.visible) }
    GEOMETRY.each_key { |id| registry.asset(id, "mesh") }
    registry.register(MeshSetup, S::MeshDrawable3D) do |setup|
      material = G::Material3D.new(tint: Garnet::Color.new(setup.red, setup.green, setup.blue, 1_f32),
        physical: G::PhysicalMaterial3D.new(roughness: setup.finish.roughness, emission: setup.emission))
      S::MeshDrawable3D.new(GEOMETRY[setup.mesh], material)
    end
    registry.action(D::UIActions::CLICK, Turn) do |_event, arguments|
      if target = arguments.target.entity?
        target << S::Transform3D.new(target[S::Transform3D].matrix.rotate_y((::Math::PI / 3).to_f32))
      end
    end
    registry.factory("workshop.environment") do |root|
      key = G::Light3D.directional(V.new(0.55_f32, 0.85_f32, 0.4_f32), intensity: 1.05_f32)
      fill = G::Light3D.directional(V.new(-0.6_f32, 0.28_f32, -0.3_f32), intensity: 0.3_f32)
      root << S::Environment3D.new(G::Environment3D.new(Garnet::Color.new(0.24_f32, 0.27_f32, 0.33_f32, 1_f32), [key, fill]))
    end
    registry.factory("workshop.camera") { |entity| entity << S::Camera3D.perspective(0.83_f32) }
    registry.factory("workshop.hud") do |entity|
      entity << U::Style.new(layout: L::Style.new(direction: :row, padding: 14_f32))
    end
    registry.factory("workshop.button") do |entity|
      entity << U::Style.new(layout: L::Style.new(height: L::Length.points(29), width: L::Length.points(112), padding: 5_f32),
        background: Garnet::Color.new(0.095_f32, 0.15_f32, 0.22_f32, 1_f32))
      entity << U::Caption.new(U::Label.new("Turn rotor", font, 13_f32))
      entity << U::Interactive.new
      entity << U::Semantics.new(:button, "Turn rotor")
      D::UIActions.connect(entity)
    end
    registry
  end
end
