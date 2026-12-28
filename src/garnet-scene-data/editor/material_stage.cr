require "./material_preview_shadows"

module Garnet::Editor
  class MaterialsMode
    private alias V3 = Garnet::Math::Vec3
    private alias M4 = Garnet::Math::Mat4
    @stage : Entity?
    @base_stage : Entity?
    @base_material : G::Material3D?
    @side_by_side = false

    private def comparison_mode
      return "side_by_side" if @side_by_side
      @compare_base ? "base" : "current"
    end

    private def toggle_comparison
      return unless @instance_base
      @compare_base = false
      @side_by_side = !@side_by_side
      @docks.try(&.select(:workbench))
      @gpu_size = nil
      invalidate
    end

    @zoom = 1_f32

    @canvas_schema : String?
    @canvas_preview = true
    @canvas_region : G::TextureRegion?
    @canvas_chart : G::TextureRegion?
    @screen_backdrop : G::Material3D?

    private def canvas_preview? : Bool
      @canvas_preview && !@canvas_schema.nil?
    end

    private def sync_canvas_preview(file) : Nil
      @canvas_schema = nil
      return if @preview_output
      return unless file && (session = context.session)
      schema = case file.kind
               when D::MaterialGraphDocument::KIND then D::MaterialAssets::PREFIX + file.reference
               when D::MaterialAssets::KIND        then file.as(DataFile).document.schema.id
               else                                     return
               end
      @canvas_schema = schema if session.registry.material_canvases.has_key?(schema)
    end

    private def add_canvas_controls(panel) : Nil
      row = make_row(wrap: true)
      row << make_small_button("Test image", marked: @canvas_region.nil?, test_id: "materials-chart") do
        @canvas_region = nil
        @preview_panel_key = nil
        invalidate
      end
      row << make_small_button("Selected sprite", marked: !@canvas_region.nil?, test_id: "materials-sprite") do
        if (id = context.workspace.selection) && (entity = context.workspace.document.preview[id]?) && (sprite = entity[G::Components::Sprite]?)
          @canvas_region = sprite.region
          @preview_panel_key = nil
          invalidate
        else
          context.log("Select a sprite in Scenes to preview its texture")
        end
      end
      panel << row
    end

    # A linear RGB ramp with an alpha gradient and alternating blue bands,
    # so channel, transparency and UV changes are visible without an asset.
    private def canvas_chart
      @canvas_chart ||= begin
        pixels = Bytes.new(128 * 128 * 4)
        128.times do |y|
          128.times do |x|
            i = (128 * y + x) * 4
            pixels[i] = (2 * x).to_u8
            pixels[i + 1] = (2 * y).to_u8
            pixels[i + 2] = ((x // 16 + y // 16).even? ? 242 : 36).to_u8
            pixels[i + 3] = (x + y).to_u8
          end
        end
        G::TextureRegion.new(G::Texture.new(G::Image.new(128, 128, pixels, color_space: G::ColorSpace::Linear)))
      end
    end

    private def paint_canvas_preview(session, values, picture = @picture)
      return unless picture
      schema = @canvas_schema || return
      region = @canvas_region || canvas_chart
      draw = D::MaterialAssets.canvas_draw(session.registry, schema, values, G::Drawing::QUAD, region, time: @preview_time)
      primitive = G::MeshPrimitive.new(draw)
      pass = draw.material.effect.as(G::CanvasShaderPass)
      sampled_at = @preview_time
      picture << U::ContentPaint.new do |canvas, width, height|
        if sampled_at != @preview_time
          sampled_at = @preview_time
          effect = D::MaterialAssets.canvas_pass_at_time(pass, sampled_at)
          draw.material = G::Material.new(region, draw.material.sampler, draw.material.tint, effect: effect)
          primitive = G::MeshPrimitive.new(draw)
        end
        scale = {width / region.width, height / region.height}.min
        w, h = region.width * scale, region.height * scale
        canvas.save do
          canvas.translate((width - w) / 2, (height - h) / 2)
          canvas.scale(w, h)
          canvas.draw(primitive)
        end
      end
    rescue error : ArgumentError
      picture << U::ContentPaint.new { |_, _, _| nil } if picture
      context.report(error)
    end

    private def build_stage(center : Entity) : Nil
      @base_stage = nil
      tools = make_row(wrap: true)
      if @compare_base && (parent = @last_chain[1]?)
        tools << make_label("Previewing base · #{parent}", size: 13_f32, test_id: "materials-comparing")
      else
        tools << make_label(@side_by_side ? "Compare" : "Live preview", size: 13_f32)
      end
      tools << AnimationInspector.spacer
      camera_controls(tools) unless canvas_preview?
      center << tools
      if @side_by_side
        pair = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :row, grow: 1_f32,
          gap: 6_f32, basis: 0_f32, min_height: 0_f32, min_width: 0_f32)))
        @base_stage = comparison_column(pair, "Base", "materials-base-stage")
        @stage = comparison_column(pair, "Instance", "materials-stage")
        center << pair
      else
        center << (panel = stage_panel("materials-stage", "Material"))
        @stage = panel
      end
    end

    private def comparison_column(pair, title, id)
      column = U::Widgets.panel(U::Style.new(layout: L::Style.new(direction: :column, grow: 1_f32,
        basis: 0_f32, min_height: 0_f32, min_width: 0_f32), clip: true))
      column << make_label(title, size: 11_f32, muted: true)
      panel = stage_panel(id, title)
      column << panel
      pair << column
      panel
    end

    private def camera_controls(tools)
      tools << make_button("Selection", test_id: "materials-use-selection") { use_selection }
      tools << make_button("-", test_id: "materials-zoom-out") { @zoom = (@zoom * 0.85_f32).clamp(0.25_f32, 2_f32); update_stage }
      tools << make_button("+", test_id: "materials-zoom-in") { @zoom = (@zoom / 0.85_f32).clamp(0.25_f32, 2_f32); update_stage }
      tools << make_button("Reset camera", test_id: "materials-camera-reset") do
        @zoom = 1_f32
        @preview_pitch = 0.45_f32
        @preview_yaw = 0.6_f32
        orbit(0_f32, 0_f32)
      end
    end

    private def stage_panel(id, title)
      panel = U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32, basis: 0_f32, min_height: 0_f32), clip: true))
      label = canvas_preview? ? "#{title} canvas" : "#{title} on a mesh. Drag to orbit"
      panel << U::Semantics.new(:image, label, test_id: id)
      unless canvas_preview?
        panel << U::Interactive.new
        wire_orbit_drag(panel)
      end
      panel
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
      return if canvas_preview?
      stage = @stage || return
      material = @material || return
      paint_mesh_stage(stage, material, true)
      if @preview_debug_view != :lit && (picture = @picture) && picture != stage
        paint_mesh_stage(picture, material, false)
      end
      if @side_by_side && (parent = @base_stage) && (base = @base_material)
        paint_mesh_stage(parent, base, false)
      end
    end

    private def stage_debug_view
      case @output_preview ? :lit : @preview_debug_view
      when :albedo     then G::DebugView3D::Albedo
      when :normals    then G::DebugView3D::Normals
      when :roughness  then G::DebugView3D::Roughness
      when :metallic   then G::DebugView3D::Metallic
      when :uvs        then G::DebugView3D::UVs
      when :occlusion  then G::DebugView3D::Occlusion
      when :emission   then G::DebugView3D::Emission
      when :complexity then G::DebugView3D::ShaderComplexity
      else                  G::DebugView3D::Lit
      end
    end

    private def paint_mesh_stage(stage, material, primary)
      stage << mesh_paint(material, primary)
    end

    private def mesh_paint(material, primary)
      mesh = @custom_preview_mesh || @plugin_shapes[@preview_shape]?.try(&.mesh) || D::MaterialAssets.preview_mesh(@preview_shape)
      mesh = G::Mesh3D::UNIT_BOX if @preview_domain == "volume"
      center = mesh.bounds.center
      radius = (mesh.bounds.maximum - center).length.clamp(0.001_f32, 1e6_f32)
      distance = radius * 2.5_f32 / @zoom
      horizontal = ::Math.cos(@preview_pitch)
      eye = center + V3.new(::Math.sin(@preview_yaw)*horizontal, ::Math.sin(@preview_pitch), ::Math.cos(@preview_yaw)*horizontal) * distance
      view = M4.look_at(eye, center)
      rig = stage_environment(center, radius)
      debug = stage_debug_view
      subjects = [G::Draw3D.new(mesh, material: material)]
      shadow = if debug.lit? && !@output_preview
                 MaterialPreviewShadows.apply(@preview_shadow, subjects, rig, center, radius)
               end
      U::ContentPaint.new do |canvas, width, height|
        next if width < 1 || height < 1
        rig = stage_environment(center, radius) if rig.time != @preview_time
        aspect = width/height
        fov = 0.75_f32/aspect.clamp(0.4_f32, 1_f32)
        projection = M4.perspective(fov, aspect, radius*0.01_f32, distance + radius*3)
        target = G::RenderTarget.new(width.to_i, height.to_i)
        draws = subjects
        if show_backdrop?(debug, material)
          draws = subjects + [backdrop_draw(view, distance + radius * 1.2_f32, fov, aspect)]
        end
        frame = G::Frame3D.new(draws, projection*view, target,
          Garnet::Color.srgb(0.105_f32, 0.122_f32, 0.15_f32), environment: rig, eye: eye, shadow: shadow, debug_view: debug)
        if primary
          @gpu_size = {target.width, target.height}
          frame.profile_label = @gpu_capture.try(&.label)
        end
        canvas.draw_view(frame, Garnet::Math::Rect.new(0_f32, 0_f32, width, height))
      end
    end

    private def show_backdrop?(debug, material)
      return false unless debug.lit?
      material.reads_scene_color? || material.reads_scene_depth?
    end

    private def backdrop_draw(view, depth, fov, aspect)
      h = depth * ::Math.tan(fov * 0.5_f32)
      w = h * aspect
      camera = view.inverse? || M4.identity
      transform = camera.translate(-w, h, -depth).scale(2 * w, 2 * h, 1_f32)
      G::Draw3D.new(G::Mesh3D::PLANE, transform, material: screen_backdrop)
    end

    # An asymmetric grid makes both small distortions and UV flips visible.
    private def screen_backdrop
      @screen_backdrop ||= begin
        pixels = Bytes.new(192 * 192 * 4)
        192.times do |y|
          192.times do |x|
            rgb = if (108...120).includes?(x)
                    {244_u8, 165_u8, 87_u8}
                  elsif x % 24 == 0 || y % 24 == 0
                    {145_u8, 182_u8, 192_u8}
                  elsif y < 96
                    {58_u8, 100_u8, 126_u8}
                  else
                    {31_u8, 50_u8, 70_u8}
                  end
            i = (192 * y + x) * 4
            pixels[i], pixels[i + 1], pixels[i + 2] = rgb
            pixels[i + 3] = 255_u8
          end
        end
        G::Material3D.new(texture: G::Texture.new(G::Image.new(192, 192, pixels)), unlit: true, casts_shadow: false)
      end
    end

    private def stage_environment(center, radius) : G::Environment3D
      # Normalize distances to the selected mesh. Zoom changes the path
      # through the mist while imported meshes retain comparable coverage.
      if @preview_fog
        fog = G::Fog3D.new(Garnet::Color.new(0.48, 0.64, 0.82), 0.21_f32 / radius)
        ground = G::Fog3D.new(Garnet::Color.new(0.78, 0.83, 0.86), 0.25_f32 / radius,
          center.y - 0.55_f32 * radius, 2.5_f32 / radius)
      end
      return G::Environment3D.new(Garnet::Color::WHITE, fog: fog, ground_fog: ground, time: @preview_time) if @preview_lighting == :unlit
      dusk = @preview_lighting == :dusk
      sun = @preview_lighting == :outdoor_sun
      key = dusk ? Garnet::Color.new(1_f32, 0.42_f32, 0.18_f32) : Garnet::Color::WHITE
      ambient = dusk ? Garnet::Color.new(0.08_f32, 0.09_f32, 0.18_f32) : Garnet::Color.new(0.22_f32, 0.24_f32, 0.29_f32)
      G::Environment3D.new(ambient, [
        G::Light3D.directional(V3.new(-0.4_f32, sun ? 1_f32 : 0.65_f32, 0.7_f32), key, sun ? 4_f32 : 2.5_f32),
        G::Light3D.directional(V3.new(1_f32, 0.3_f32, -0.8_f32), Garnet::Color.new(0.65_f32, 0.8_f32, 1_f32), 1.6_f32),
      ], fog: fog, ground_fog: ground, time: @preview_time)
    end

    # Record a fresh view at the chosen resolution without resizing the dock
    # or adding a second labelled pass to an active timing measurement.
    def capture_preview(reference : String, size : Int32, &deliver : Bytes | String, JSON::Any -> Nil) : Nil
      file = capture_file(reference)
      raise ArgumentError.new("Capture size must be 16 to 1024") unless (16..1024).includes?(size)
      drawing = capture_drawing(size)
      metadata = capture_metadata(file, size)
      context.workspace.request_render_capture(UIPixelCapture.new(drawing, size, size)) do |result|
        deliver.call(result.is_a?(String) ? result : capture_png(result), metadata)
      end
    end

    private def capture_file(reference)
      workspace = context.workspace
      raise ArgumentError.new("Viewport capture requires the editor window") unless workspace.screenshot_provider
      raise ArgumentError.new("Switch to Materials first") unless workspace.mode == "materials"
      file = current_editable || raise ArgumentError.new("Open a material or shader first")
      raise ArgumentError.new("Capture must match the open asset") unless reference == file.reference
      raise ArgumentError.new("Return to the material output first") if @preview_output
      raise ArgumentError.new("Wait for the preview to refresh") unless @seen == compute_signature(file)
      file
    end

    private def capture_metadata(file, size)
      JSON.parse({asset: file.reference, source: "viewport", revision: file.asset_document.revision,
                  width: size, height: size, comparison: comparison_mode, time: @preview_time,
                  shape: canvas_preview? ? "canvas" : (@custom_preview_mesh ? "selection" : @preview_shape.to_s),
                  lighting: canvas_preview? ? nil : @preview_lighting.to_s,
                  debug_view: canvas_preview? ? "canvas" : @preview_debug_view.to_s}.to_json)
    end

    # Render targets use linear premultiplied RGBA. PNG expects straight
    # alpha and sRGB. Keep the original readback untouched for pixel review.
    private def capture_png(image)
      return D::MaterialAssets.encode_png(image) if image.color_space.srgb? && image.alpha_mode.straight?
      pixels = image.bytes.dup
      srgb = StaticArray(UInt8, 256).new { |i| G::MipChain.encode_srgb(i / 255_f32) }
      image.height.times do |y|
        image.width.times do |x|
          offset = y * image.row_stride + x * 4
          alpha = image.alpha_mode.premultiplied? ? pixels[offset + 3] : 255_u8
          3.times do |i|
            byte = pixels[offset + i]
            pixels[offset + i] = if alpha == 0
                                   0_u8
                                 elsif alpha == 255 && image.color_space.linear?
                                   srgb[byte]
                                 else
                                   linear = image.color_space.linear? ? byte / 255_f32 : G::MipChain.decode_srgb(byte)
                                   G::MipChain.encode_srgb(linear * 255 / alpha)
                                 end
          end
        end
      end
      D::MaterialAssets.encode_png(G::Image.new(image.width, image.height, pixels, image.row_stride))
    end

    private def capture_drawing(size)
      raise ArgumentError.new("Compile the current shader first") unless gpu_program_ready?
      material = @material || raise ArgumentError.new("No material to capture")
      paint = if canvas_preview?
                @picture.try(&.[U::ContentPaint]?) || raise ArgumentError.new("No live canvas to capture")
              else
                mesh_paint(material, false)
              end
      drawing = G::Drawing.record { |canvas| paint.draw.call(canvas, size.to_f32, size.to_f32) }
      raise ArgumentError.new("The preview is empty") if drawing.empty?
      drawing
    end

    private def save_preview_png
      session = context.session || return
      reference = @open_reference || raise ArgumentError.new("Open a material or shader first")
      path = File.join(session.project.root, ".garnet", "material-previews", "preview-#{Random::Secure.hex(8)}.png")
      capture_preview(reference, 1024) do |result, _|
        context.workspace.command do
          raise ArgumentError.new(result) if result.is_a?(String)
          Dir.mkdir_p(File.dirname(path))
          Editor.write_atomic(path, &.write(result))
          context.log("Saved material preview to #{path}")
        end
      end
    end
  end
end
