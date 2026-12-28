require "../material_assets"

module Garnet::Editor::MaterialPreviewShadows
  private alias G = Garnet::Graphics
  private alias M = Garnet::Math::Mat4
  private alias V = Garnet::Math::Vec3

  private FLOOR = G::Material3D.new(Garnet::Color.new(0.19, 0.20, 0.22), double_sided: false, casts_shadow: false)
  private CARD  = G::Material3D.new(double_sided: true)

  # The preview mesh is in its original coordinate space. Fit the light
  # to its bounds, independent of camera orbit, zoom and viewport size.
  def self.apply(mode : Symbol, draws : Array(G::Draw3D), rig : G::Environment3D, center : V, radius : Float32) : G::Shadow3D?
    return if mode == :off
    light = rig.lights.find(&.directional?) || return
    axis = light.vector
    up = axis.y.abs > 0.99_f32 ? V.new(0, 0, 1) : V.new(0, 1, 0)
    view = M.look_at(axis * (4 * radius), V.new, up).translate(-center.x, -center.y, -center.z)
    projection = M.orthographic(2.5_f32 * radius, 2.5_f32 * radius, 0_f32, 8 * radius)
    case mode
    when :split
      # A half-width card lives only in the light pass. No visible geometry
      # obscures the surface, even when it cannot cast its own shadow.
      camera = view.inverse? || return
      pose = camera.translate(-1.2_f32 * radius, 1.2_f32 * radius, -2 * radius)
        .scale(1.2_f32 * radius, 2.4_f32 * radius, 1_f32)
      caster = G::Draw3D.new(G::Mesh3D::PLANE, pose, material: CARD)
    when :ground
      caster = draws.first
      y = caster.mesh.bounds.minimum.y - 0.01_f32 * radius
      pose = M.identity.translate(center.x, y, center.z).scale(3 * radius, 1_f32, 3 * radius)
      draws << G::Draw3D.new(Garnet::SceneData::MaterialAssets.preview_mesh(:plane), pose, material: FLOOR)
      return if !caster.material.casts_shadow? || caster.material.alpha.translucent?
    else
      return
    end
    G::Shadow3D.new(projection * view, G::RenderTarget.new(512, 512), [caster], filtered: true)
  end
end
