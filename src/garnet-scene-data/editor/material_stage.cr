module Garnet::Editor
  class MaterialsMode
    private alias V3 = Garnet::Math::Vec3
    private alias M4 = Garnet::Math::Mat4
    @stage : Entity?
    @zoom = 1_f32

    private def build_stage(center : Entity) : Nil
      tools = make_row(wrap: true)
      tools << make_label("Live preview", size: 13_f32)
      tools << AnimationInspector.spacer
      tools << make_button("Selection", test_id: "materials-use-selection") { use_selection }
      tools << make_button("−", test_id: "materials-zoom-out") { @zoom = (@zoom * 0.85_f32).clamp(0.25_f32, 2_f32); update_stage }
      tools << make_button("+", test_id: "materials-zoom-in") { @zoom = (@zoom / 0.85_f32).clamp(0.25_f32, 2_f32); update_stage }
      tools << make_button("Reset camera", test_id: "materials-camera-reset") do
        @zoom = 1_f32
        @preview_pitch = 0.45_f32
        @preview_yaw = 0.6_f32
        orbit(0_f32, 0_f32)
      end
      center << tools
      panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 0_f32), clip: true))
      panel << U::Semantics.new(:image, "Material on a mesh. Drag to orbit", test_id: "materials-stage")
      panel << U::Interactive.new
      wire_orbit_drag(panel)
      center << panel
      @stage = panel
    end

    private def use_selection : Nil
      if (id = context.workspace.selection) && (entity = context.workspace.document.preview[id]?)
        mesh = entity[Garnet::Scene::Components::MeshDrawable3D]?.try(&.mesh)
        entity[Garnet::Scene::Components::Drawables3D]?.try &.each { |draw| mesh ||= draw.mesh }
        if mesh
          @custom_preview_mesh = mesh
          orbit(0_f32, 0_f32)
          return
        end
      end
      context.log("Select a mesh in Scenes to use it for preview")
    end

    private def update_stage : Nil
      stage = @stage || return
      material = @material || return
      mesh = @custom_preview_mesh || @plugin_shapes[@preview_shape]?.try(&.mesh) || D::MaterialAssets.preview_mesh(@preview_shape)
      center = mesh.bounds.center
      radius = (mesh.bounds.maximum - center).length.clamp(0.001_f32, 1e6_f32)
      distance = radius * 2.5_f32 / @zoom
      horizontal = ::Math.cos(@preview_pitch)
      eye = center + V3.new(::Math.sin(@preview_yaw)*horizontal, ::Math.sin(@preview_pitch), ::Math.cos(@preview_yaw)*horizontal) * distance
      view = M4.look_at(eye, center)
      rig = stage_environment
      debug = case @preview_debug_view
              when :albedo  then G::DebugView3D::Albedo
              when :normals then G::DebugView3D::Normals
              else               G::DebugView3D::Lit
              end
      stage << U::ContentPaint.new do |canvas, width, height|
        next if width < 1 || height < 1
        aspect = width/height
        projection = M4.perspective(0.75_f32/aspect.clamp(0.4_f32, 1_f32), aspect, radius*0.01_f32, distance + radius*3)
        target = G::RenderTarget.new(width.to_i, height.to_i)
        frame = G::Frame3D.new([G::Draw3D.new(mesh, material: material)], projection*view, target,
          Garnet::Color.srgb(0.105_f32, 0.122_f32, 0.15_f32), environment: rig, eye: eye, debug_view: debug)
        canvas.draw_view(frame, Garnet::Math::Rect.new(0_f32, 0_f32, width, height))
      end
    end

    private def stage_environment : G::Environment3D
      return G::Environment3D.new(Garnet::Color::WHITE) if @preview_lighting == :unlit
      dusk = @preview_lighting == :dusk
      sun = @preview_lighting == :outdoor_sun
      key = dusk ? Garnet::Color.new(1_f32, 0.42_f32, 0.18_f32) : Garnet::Color::WHITE
      ambient = dusk ? Garnet::Color.new(0.08_f32, 0.09_f32, 0.18_f32) : Garnet::Color.new(0.22_f32, 0.24_f32, 0.29_f32)
      G::Environment3D.new(ambient, [
        G::Light3D.directional(V3.new(-0.4_f32, sun ? 1_f32 : 0.65_f32, 0.7_f32), key, sun ? 4_f32 : 2.5_f32),
        G::Light3D.directional(V3.new(1_f32, 0.3_f32, -0.8_f32), Garnet::Color.new(0.65_f32, 0.8_f32, 1_f32), 1.6_f32),
      ])
    end
  end
end
