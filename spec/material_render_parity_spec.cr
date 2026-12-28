# Compare baked draws with OpenGL as the reference. Vulkan can also run on
# macOS via MoltenVK. All paths require the installed shader compiler.
{% if flag?(:material_gpu) && (flag?(:darwin) || flag?(:win32) || flag?(:material_vulkan)) %}
  require "spec"
  require "garnet-graphics-testing"
  {% if flag?(:material_vulkan) %}
    require "garnet-renderer-vulkan"
    private alias PeerRenderer = Garnet::Vulkan::Renderer
  {% elsif flag?(:win32) %}
    require "garnet-renderer-d3d12"
    private alias PeerRenderer = Garnet::D3D12::Renderer
  {% else %}
    require "garnet-renderer-metal"
    private alias PeerRenderer = Garnet::Metal::Renderer
  {% end %}
  require "garnet-renderer-gl"
  require "garnet-platform-glfw"
  require "garnet-particles"
  require "../src/garnet-scene-data/standard_3d"
  require "../src/garnet-scene-data/editor/material_view"
  require "../src/garnet-scene-data/editor/material_preview_shadows"

  private module MaterialPixelSpec
    alias G = Garnet::Graphics
    alias SD = Garnet::SceneData

    # Each graph outputs red on a white ambient mesh. Terrain has no
    # alpha port, so exercise instance tint alpha on that domain instead.
    def self.baked_registry(domain)
      doc = SD::MaterialGraphDocument.blank(domain)
      port = domain.in?("sprite", "post", "unlit") ? "color" : "base_color"
      ops = JSON.parse(<<-JSON).as_a
        [
          {"op":"set_domain","blend":"cutout","double_sided":true},
          {"op":"set_input","node":"out","port":"#{port}","value":[1.0,0.0,0.0]}
        ]
        JSON
      unless domain == "terrain_layer"
        alpha = domain == "decal" ? "opacity" : "alpha"
        ops << JSON.parse({op: "set_input", node: "out", port: alpha, value: 0.25}.to_json)
      end
      doc.apply_json(ops)
      result = SD::MaterialGraphCompiler.compile(doc, id: "alpha_#{domain}")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      packed = SD::MaterialProgram.dump(result, live)
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(packed, player)
      {player, schema}
    end

    def self.check_canvas(gl, peer, domain)
      doc = SD::MaterialGraphDocument.blank(domain)
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"set_domain","blend":"blend"},
          {"op":"add_node","type":"scene_color","id":"source"},
          {"op":"connect","from":["source","rgb"],"to":["out","color"]},
          {"op":"expose_parameter","node":"out","port":"alpha","name":"opacity"}
        ]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "canvas_#{domain}")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      if domain == "post"
        {live, player}.each { |registry| check_camera(gl, peer, registry, schema) }
      end
      texture = G::Texture.new(G::Image.new(1, 1, Bytes[255, 0, 0, 128]))
      {gl, peer}.each do |renderer|
        {"blend" => 64, "cutout" => 0, "opaque" => 255}.each do |mode, expected|
          values = JSON.parse({opacity: 0.5, alpha: mode}.to_json).as_h
          target = G::RenderTarget.new(8, 8)
          region = G::TextureRegion.new(texture)
          if domain == "post"
            pass = SD::MaterialAssets.canvas_pass(player, schema, values)
            drawing = G::Drawing.record do |canvas|
              canvas.effects(G::EffectChain.new([pass] of G::ImageEffect)) { canvas.draw_image(region, 8, 8) }
            end
            image = renderer.readback(renderer.render(drawing, target, samples: 1))
          else
            draw = SD::MaterialAssets.canvas_draw(player, schema, values, G::Testing.quad, region)
            image = renderer.readback(renderer.render([draw], target))
            {live, player}.each do |registry|
              check_vfx_sprite(renderer, registry, schema, values, texture, expected)
            end
          end
          pixel = Array(Int32).new(4) { |i| image.pixels[4 * image.row_stride + 16 + i].to_i }
          target = [expected, 0, 0, expected]
          unless pixel.zip(target).all? { |pair| (pair[0] - pair[1]).abs <= 1 }
            fail "#{renderer.class} #{domain} #{mode} expected #{target}, got #{pixel}"
          end
        end
      end
    end

    private def self.check_vfx_sprite(renderer, registry, schema, values, texture, expected)
      library = Garnet::Scene::MaterialLibrary2D.new
      library["glow"] = Garnet::Scene::Material2D.new(SD::MaterialAssets.canvas_pass(registry, schema, values))
      emitter = Garnet::Particles::EmitterSpec.new("mist", sprite_material: "glow", texture: "atlas")
      inst = Garnet::Particles::EffectSpec.new(emitters: [emitter]).instantiate
      zero = Garnet::Math::Vec3.new(0_f32, 0_f32, 0_f32)
      inst.emitter_states.first[1] << Garnet::Particles::Particle.new(zero, zero, 1_f32, size: 1_f32)
      drawing = inst.to_drawing(origin_x: 4_f32, origin_y: 4_f32, pixels_per_unit: 8_f32,
        textures: {"atlas" => texture}, materials: library)
      image = renderer.readback(renderer.render(drawing, G::RenderTarget.new(8, 8), samples: 1))
      offset = 4 * image.row_stride + 16
      image.pixels[offset].to_i.should be_close(expected, 1)
      image.pixels[offset + 3].to_i.should be_close(expected, 1)
    end

    # An opaque red-tinted object disappears into green fog. A blended
    # object preserves the blue background, and an additive object at
    # full extinction contributes no scattered light of its own.
    def self.check_fog(gl, peer)
      dense = G::Fog3D.new(Garnet::Color.new(0, 1, 0), 4_f32)
      air = G::Environment3D.new(Garnet::Color::WHITE, fog: dense)
      ground = G::Environment3D.new(Garnet::Color::WHITE, ground_fog: dense)
      clear = G::Environment3D.new(Garnet::Color::WHITE)
      %w[surface unlit terrain_layer decal].each do |domain|
        doc = SD::MaterialGraphDocument.blank(domain)
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"set_domain","double_sided":true},
           {"op":"expose_parameter","node":"out","port":"fog","name":"mist","range":[0,1],"default":1}]
          JSON
        live = SD::Registry.new
        result = SD::MaterialGraphCompiler.compile(doc, id: "fog_#{domain}")
        Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
        fail result.diagnostics.to_json unless result.ok?
        player = SD::Registry.new
        schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
        {live, player}.each do |registry|
          values = JSON.parse(%({"tint":[1,0,0,1],"alpha":"opaque","mist":1})).as_h
          mat = SD::MaterialAssets.build(registry, schema, values)
          {gl, peer}.each do |renderer|
            sample(renderer, mat, environment: air).should eq([0, 255, 0])
            sample(renderer, mat, environment: ground).should eq([0, 255, 0])
            next unless domain == "unlit"
            sample(renderer, mat, environment: clear).should eq([255, 0, 0])
            check_fog_blends(renderer, registry, schema, air)
          end
        end
      end
    end

    def self.check_fog_mask(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_domain","double_sided":true,"precision":"half"},
         {"op":"add_node","type":"vertex_color","id":"paint"},
         {"op":"connect","from":["paint","a"],"to":["out","fog"]}]
        JSON
      live = SD::Registry.new
      result = SD::MaterialGraphCompiler.compile(doc, id: "painted_fog")
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      values = JSON.parse(%({"tint":[1,0,0,1]})).as_h
      material = SD::MaterialAssets.build(player, schema, values)
      plane = G::Mesh3D::PLANE
      colors = G::Stream(Float32).new([1_f32, 1_f32, 1_f32, 0_f32] * 2 + [1_f32] * 8)
      mesh = G::Mesh3D.new(plane.positions, plane.indices, plane.uvs, colors: colors)
      matrix = Garnet::Math::Mat4
      transform = matrix.identity.translate(-1_f32, 1_f32, -2_f32).scale(2_f32, 2_f32, 1_f32)
      ground = G::Fog3D.new(Garnet::Color.new(0, 1, 0), 0.4_f32, 0_f32, 6_f32)
      frame = G::Frame3D.new([G::Draw3D.new(mesh, transform, material: material)],
        matrix.orthographic(2_f32, 2_f32, 0.1_f32, 10_f32), G::RenderTarget.new(16, 16),
        environment: G::Environment3D.new(ground_fog: ground))
      {gl, peer}.each do |renderer|
        image = renderer.readback(renderer.render(frame))
        # Fog is negligible at the top. At the bottom it is dense enough
        # that each pixel's green channel equals the painted weight.
        {2, 13}.each do |x|
          image.pixels[image.row_stride + 4*x + 1].should eq(0)
          image.pixels[14*image.row_stride + 4*x + 1].to_i.should be_close(255*(x + 0.5)/16, 1)
        end
      end
    end

    private def self.check_fog_blends(renderer, registry, schema, air)
      {"blend" => [0, 128, 127], "additive" => [0, 0, 255], "opaque" => [128, 128, 0]}.each do |mode, expected|
        weight = mode == "opaque" ? 0.5 : 1.0
        values = JSON.parse({tint: [1.0, 0, 0, 0.5], alpha: mode, mist: weight}.to_json).as_h
        mat = SD::MaterialAssets.build(registry, schema, values)
        actual = sample(renderer, mat, environment: air)
        unless actual.zip(expected).all? { |a, b| (a - b).abs <= 1 }
          fail "#{renderer.class} fog #{mode} expected #{expected}, got #{actual}"
        end
      end
    end

    def self.check_sky(gl, peer)
      live = SD::Registry.new
      template = {"template" => JSON::Any.new("sky")}
      doc = SD::MaterialGraphDocumentType.new.create_blank(live, template).as(SD::MaterialGraphDocument)
      result = SD::MaterialGraphCompiler.compile(doc, id: "sky_preset")
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      player.data_schema(schema).fields.map(&.key).should_not contain("mgSkyBasis")
      world = Garnet::World.new
      library = world.resource(Garnet::Scene::MaterialLibrary2D) { Garnet::Scene::MaterialLibrary2D.new }
      root = world.spawn(Garnet::Scene::Components::Scene3DRoot.new)
      scene = Garnet::Scene.new
      target = G::RenderTarget.new(16, 16)
      rect = Garnet::Math::Rect.new(0_f32, 0_f32, 16_f32, 16_f32)
      values = JSON.parse(%({"horizon":[1,0,0,1],"zenith":[0,0,1,1],"falloff":0.4})).as_h
      {live, player}.each do |registry|
        library["sky"] = Garnet::Scene::Material2D.new(SD::MaterialAssets.canvas_pass(registry, schema, values))
        camera = world.spawn(Garnet::Scene::Components::Camera3D.perspective(1.6_f32), Garnet::Scene::Components::SkyMaterial3D.new("sky"))
        {0_f32, 1.57_f32}.each do |pitch|
          rotation = Garnet::Math::Quaternion.axis_angle(Garnet::Math::Vec3.new(1, 0, 0), pitch)
          camera << Garnet::Scene::Components::Transform3D.new(rotation: rotation)
          drawing = G::Drawing.record { |canvas| scene.draw_3d(canvas, root, camera, target, rect, Garnet::Color::BLACK) }
          {gl, peer}.each do |renderer|
            image = renderer.readback(renderer.render(drawing, target, samples: 1))
            image.pixels[image.row_stride + 8 * 4 + 2].to_i.should be_close(255, 1)
            channel = pitch.zero? ? 0 : 2
            image.pixels[image.row_stride * 14 + 8 * 4 + channel].to_i.should be_close(255, 1)
          end
        end
      end
    ensure
      world.try &.close
    end

    def self.check_camera(gl, peer, registry, schema)
      world = Garnet::World.new
      world.add_plugin(Garnet::Scene::Plugin.new)
      world.resource(Garnet::Scene::Screen).resize(8_f32, 8_f32)
      library = world.resource(Garnet::Scene::MaterialLibrary2D) { Garnet::Scene::MaterialLibrary2D.new }
      values = JSON.parse({opacity: 0.5, alpha: "blend"}.to_json).as_h
      library["film"] = Garnet::Scene::Material2D.new(SD::MaterialAssets.canvas_pass(registry, schema, values))
      root = world.spawn(Garnet::Scene::Components::Scene3DRoot.new)
      camera = world.spawn(Garnet::Scene::Components::Camera3D.perspective(1_f32))
      scene = Garnet::Scene.new
      target = G::RenderTarget.new(8, 8)
      rect = Garnet::Math::Rect.new(0_f32, 0_f32, 8_f32, 8_f32)
      {true => 128, false => 255}.each do |enabled, expected|
        camera << Garnet::Scene::Components::PostProcessRef3D.new("film", enabled: enabled)
        drawing = G::Drawing.record do |canvas|
          scene.draw_3d(canvas, root, camera, target, rect, Garnet::Color.new(0, 1, 0, 1))
        end
        {gl, peer}.each do |renderer|
          image = renderer.readback(renderer.render(drawing, target, samples: 1))
          pixel = Array(Int32).new(4) { |i| image.pixels[4 * image.row_stride + 16 + i].to_i }
          unless pixel.zip([0, expected, 0, expected]).all? { |pair| (pair[0] - pair[1]).abs <= 1 }
            fail "#{renderer.class} camera enabled=#{enabled} expected green and alpha #{expected}, got #{pixel}"
          end
        end
      end
      # An opaque pass would turn the other half black if evaluated over
      # the destination instead of in camera-local coordinates.
      opaque = JSON.parse({opacity: 1.0, alpha: "opaque"}.to_json).as_h
      library["film"] = Garnet::Scene::Material2D.new(SD::MaterialAssets.canvas_pass(registry, schema, opaque))
      camera << Garnet::Scene::Components::PostProcessRef3D.new("film")
      camera << Garnet::Scene::Components::ScreenCamera3D.new(viewport: {0.5, 0, 0.5, 1}, clear_color: Garnet::Color.new(0, 1, 0, 1))
      world.frame(1_f32 / 60_f32)
      split = world.resource(Garnet::Scene::RenderQueue).compose
      {gl, peer}.each do |renderer|
        image = renderer.readback(renderer.render(split, target, samples: 1))
        offset = 4 * image.row_stride
        image.pixels[offset + 8 + 3].should eq(0)
        image.pixels[offset + 24 + 1].should eq(255)
      end
    ensure
      world.try &.close
    end

    def self.check_screen_inputs(gl, peer, mode)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json([JSON.parse(%({"op":"set_domain","blend":"blend","double_sided":true}))])
      if mode.in?("depth", "both")
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_node","type":"depth_fade","id":"fade"},
           {"op":"connect","from":["fade","out"],"to":["out","alpha"]}]
          JSON
      end
      unless mode == "depth"
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_node","type":"scene_color","id":"scene"},
           {"op":"connect","from":["scene","rgb"],"to":["out","color"]}]
          JSON
        if mode.in?("flip", "both")
          doc.apply_json(JSON.parse(<<-JSON).as_a)
            [{"op":"add_node","type":"screen_uv","id":"screen"},
             {"op":"add_node","type":"uv_tiling_offset","id":"flip","inputs":{"tiling":[1,-1],"offset":[0,1]}},
             {"op":"connect","from":["screen","uv"],"to":["flip","uv"]},
             {"op":"connect","from":["flip","out"],"to":["scene","uv"]}]
            JSON
        end
      end
      result = SD::MaterialGraphCompiler.compile(doc, id: "screen_#{mode}")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      blue = G::Texture.new(G::Image.new(1, 1, Bytes[0, 0, 255, 255]))
      {live, player}.each do |registry|
        material = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new).with_texture(blue)
        material.reads_scene_color?.should eq(mode != "depth")
        material.reads_scene_depth?.should eq(mode.in?("depth", "both"))
        {gl, peer}.each { |renderer| screen_pixels(renderer, material, mode) }
      end
    end

    private def self.screen_pixels(renderer, material, mode)
      matrix = Garnet::Math::Mat4
      plane = G::Mesh3D::PLANE
      top = matrix.identity.translate(-1_f32, 1_f32, -2.5_f32).scale(2_f32, 1_f32, 1_f32)
      bottom = matrix.identity.translate(-1_f32, 0_f32, -4_f32).scale(2_f32, 1_f32, 1_f32)
      glass = matrix.identity.translate(-1_f32, 1_f32, -2_f32).scale(2_f32, 2_f32, 1_f32)
      red = G::Material3D.new(Garnet::Color.new(1_f32, 0_f32, 0_f32), unlit: true)
      green = G::Material3D.new(Garnet::Color.new(0_f32, 1_f32, 0_f32), unlit: true)
      draws = [G::Draw3D.new(plane, top, material: red), G::Draw3D.new(plane, bottom, material: green),
               G::Draw3D.new(plane, glass, material: material)]
      target = G::RenderTarget.new(24, 16)
      camera = matrix.orthographic(2_f32, 2_f32, 0.1_f32, 10_f32)
      image = renderer.readback(renderer.render(G::Frame3D.new(draws, camera, target)))
      actual = [4, 12].map { |y| Array(Int32).new(3) { |i| image.pixels[y * image.row_stride + 48 + i].to_i } }
      expected = case mode
                 # Half lifetime, radial mask, background at 0.5 and 2 units.
                 when "particle" then [[255, 36, 36], [56, 255, 56]]
                 when "depth"    then [[255, 128, 128], [255, 255, 255]]
                 when "flip"     then [[0, 255, 0], [255, 0, 0]]
                 when "both"     then [[128, 128, 0], [255, 0, 0]]
                 else                 [[255, 0, 0], [0, 255, 0]]
                 end
      actual.flatten.zip(expected.flatten).each do |pixel, value|
        pixel.should be_close(value, 2), "#{renderer.class} #{mode} got #{actual} vs #{expected}"
      end
    end

    def self.check_sprite_normal(gl, peer)
      doc = SD::MaterialGraphDocument.blank("sprite")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"add_node","type":"normal_sample","id":"bump","inputs":{"texture":"stone"}},
         {"op":"connect","from":["bump","normal"],"to":["out","normal"]},
         {"op":"expose_parameter","node":"out","port":"light_direction","name":"sun","default":[1,0,0]},
         {"op":"set_input","node":"out","port":"light_color","value":[1,0,0]},
         {"op":"set_input","node":"out","port":"ambient","value":[0,0.25,0]},
         {"op":"set_input","node":"out","port":"emission","value":[0,0,0.5]}]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "sprite_lighting")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      normal = G::Texture.new(G::Image.new(1, 1, Bytes[255, 128, 128, 255], color_space: G::ColorSpace::Linear))
      {live, player}.each do |registry|
        registry.material_textures = ->(id : String) { normal if id == "stone" }
        {1 => 255, -1 => 0, 0 => 0}.each do |dir, red|
          values = JSON.parse({sun: [dir, 0, 0]}.to_json).as_h
          material = SD::MaterialAssets.build(registry, schema, values)
          draw = SD::MaterialAssets.canvas_draw(registry, schema, values, G::Testing.quad, G::TextureRegion.new(G::Drawing.white))
          {gl, peer}.each do |renderer|
            image = renderer.readback(renderer.render([draw], G::RenderTarget.new(8, 8)))
            canvas = Array(Int32).new(3) { |i| image.pixels[4 * image.row_stride + 16 + i].to_i }
            {canvas, sample(renderer, material)}.each do |pixel|
              pixel[0].should be_close(red, 1)
              pixel[1].should be_close(64, 1)
              pixel[2].should be_close(128, 1)
            end
          end
        end
      end
    end

    # Each sampler targets a different cell in a shared, unpadded atlas.
    # A missing texture binding, a flipped row or a neighboring texel changes RGB.
    def self.check_atlas(gl, peer)
      doc = SD::MaterialGraphDocument.blank("sprite")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"set_domain","double_sided":true},
          {"op":"add_node","id":"bank","type":"texture_param","inputs":{"texture":"atlas"}},
          {"op":"add_node","id":"sheet","type":"array_sample","inputs":{"columns":3,"rows":2,"index":1}},
          {"op":"add_node","id":"cloud","type":"volume_sample","inputs":{"columns":3,"rows":2,"uvw":[0,1,0.5]}},
          {"op":"add_node","id":"sky","type":"cube_sample","inputs":{"direction":[0,0,-1]}},
          {"op":"connect","from":["bank","texture"],"to":["sheet","texture"]},
          {"op":"connect","from":["bank","texture"],"to":["cloud","texture"]},
          {"op":"connect","from":["bank","texture"],"to":["sky","texture"]},
          {"op":"add_node","id":"combine","type":"make_vec3"},
          {"op":"connect","from":["sheet","r"],"to":["combine","x"]},
          {"op":"connect","from":["cloud","g"],"to":["combine","y"]},
          {"op":"connect","from":["sky","b"],"to":["combine","z"]},
          {"op":"connect","from":["combine","out"],"to":["out","color"]}
        ]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "atlas_sprite")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      atlas = G::Texture.new(G::Image.new(3, 2, Bytes[
        0, 0, 0, 255, 255, 0, 0, 255, 0, 255, 0, 255,
        0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255,
      ], color_space: :linear))
      player.material_textures = ->(id : String) { atlas if id == "atlas" }
      draw = SD::MaterialAssets.canvas_draw(player, schema, SD::Registry::Values.new, G::Testing.quad, G::TextureRegion.new(G::Drawing.white))
      {gl, peer}.each do |renderer|
        image = renderer.readback(renderer.render([draw], G::RenderTarget.new(8, 8)))
        pixel = image.bytes[4 * image.row_stride + 16, 4]
        pixel[0].should eq(255)
        pixel[1].to_i.should be_close(128, 1)
        pixel[2].should eq(0)
        pixel[3].should eq(255)
      end
    end

    def self.check_aux(gl, peer)
      doc = SD::MaterialGraphDocument.blank("sprite")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"texture_sample","id":"t"},
          {"op":"expose_parameter","node":"t","port":"texture","name":"overlay","default":"foam"},
          {"op":"connect","from":["t","rgb"],"to":["out","color"]},
          {"op":"add_node","type":"time","id":"clock"},
          {"op":"connect","from":["clock","time"],"to":["out","alpha"]}
        ]
        JSON
      check_overlay(gl, peer, SD::MaterialGraphCompiler.compile(doc, id: "overlay_sprite"))
      doc.apply_json([JSON.parse(%({"op":"collapse_to_function","nodes":["t"],"path":"layer"}))])
      functions = {"layer" => SD::MaterialFunctionDocument.new(doc.collapsed_functions["layer"])}
      check_overlay(gl, peer, SD::MaterialGraphCompiler.compile(doc, id: "overlay_sprite", functions: functions))
    end

    def self.check_overlay(gl, peer, result)
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      green = G::Texture.new(G::Image.new(1, 1, Bytes[0, 128, 0, 128], color_space: G::ColorSpace::Linear, alpha_mode: G::AlphaMode::Premultiplied))
      player.material_textures = ->(id : String) { green if id == "foam" }
      values = JSON.parse(%({"tint":[1,1,1,0.5]})).as_h
      draw = SD::MaterialAssets.canvas_draw(player, schema, values, G::Testing.quad, G::TextureRegion.new(G::Drawing.white), time: 0.5_f32)
      {gl, peer}.each do |renderer|
        image = renderer.readback(renderer.render([draw], G::RenderTarget.new(8, 8)))
        pixel = Array(Int32).new(4) { |i| image.pixels[4 * image.row_stride + 16 + i].to_i }
        pixel.should eq([0, 64, 0, 64])
      end
      check_scene(gl, peer, player, schema)
    end

    def self.check_scene(gl, peer, player, schema)
      SD::Standard2D.register(player)
      player.asset("foam", "texture")
      world = Garnet::World.new
      library = world.resource(Garnet::Scene::MaterialLibrary2D) { Garnet::Scene::MaterialLibrary2D.new }
      sources = {"glow" => {version: 1, schema: schema, schema_version: 1, value: {tint: [1, 1, 1, 0.5]}}.to_json}
      failures = SD::MaterialAssets.publish(player, sources, Garnet::Scene::MaterialLibrary3D.new, library)
      failures.should be_empty
      instance = player.build(<<-JSON)
        {"version":1,"root":{"id":"hero","components":[
          {"type":"garnet.sprite2d","version":1,"values":{"width":8,"height":8,"anchor_x":0,"anchor_y":0}},
          {"type":"garnet.material2d","version":1,"values":{"material":"glow"}}]}}
        JSON
      world.adopt(instance.root)
      scene = Garnet::Scene.new
      [32, 64].each do |expected|
        library.advance(0.25)
        drawing = scene.extract(instance.root)
        {gl, peer}.each do |renderer|
          image = renderer.readback(renderer.render(drawing, G::RenderTarget.new(8, 8), samples: 1))
          pixel = Array(Int32).new(4) { |i| image.pixels[4 * image.row_stride + 16 + i].to_i }
          pixel.should eq([0, expected, 0, expected])
        end
      end
    ensure
      world.try &.close
    end

    def self.check_extracted_binding(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"mul","id":"brightness"},
          {"op":"expose_parameter","node":"brightness","port":"a","name":"gain","default":0.0},
          {"op":"rename_parameter","name":"gain","to":"intensity"},
          {"op":"connect","from":["brightness","out"],"to":["out","color"]}
        ]
        JSON
      functions = {} of String => SD::MaterialFunctionDocument
      2.times do |step|
        if step == 1
          doc.apply_json([JSON.parse(%({"op":"collapse_to_function","nodes":["brightness"],"path":"fade"}))])
          functions["fade"] = SD::MaterialFunctionDocument.new(doc.collapsed_functions["fade"])
        end
        result = SD::MaterialGraphCompiler.compile(doc, functions: functions)
        scratch = SD::Registry.new
        Garnet::Editor::MaterialBuild.compile(result, scratch, ENV["GARNET_HOME"])
        fail result.diagnostics.to_json unless result.ok?
        [0, 255].each do |level|
          values = SD::Registry::Values.new
          values["gain"] = JSON::Any.new(1.0) if level == 255
          material = SD::MaterialAssets.build(scratch, SD::MaterialAssets::PREFIX + result.id, values)
          sample(gl, material).should eq([level, level, level])
          sample(peer, material).should eq([level, level, level])
        end
      end
    end

    def self.check_wide_call(gl, peer)
      fn = SD::MaterialFunctionDocument.blank("Packed")
      ops = [] of JSON::Any
      %w[a b c].each { |name| ops << JSON.parse({op: "add_input", name: name}.to_json) }
      ops.concat(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_input","name":"paint","type":"Color"},
          {"op":"add_output","name":"spare"},
          {"op":"add_output","name":"tint","type":"Color"},
          {"op":"add_node","type":"function_input","id":"paint","inputs":{"name":"paint","data_type":"Color"}},
          {"op":"add_node","type":"function_output","id":"tint","inputs":{"name":"tint","data_type":"Color"}},
          {"op":"connect","from":["paint","value"],"to":["tint","value"]}
        ]
        JSON
      fn.apply_json(ops)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"function_call","id":"pack","inputs":{"function":"packed","in_4":[0,1,0,1]}},
          {"op":"connect","from":["pack","out_2"],"to":["out","color"]}
        ]
        JSON
      functions = {"packed" => fn}
      final = SD::MaterialGraphCompiler.compile(doc, functions: functions)
      channel = SD::MaterialGraphCompiler.compile_output(doc, "pack", "out_2", channel: 1, functions: functions)
      [{final, [0, 255, 0]}, {channel, [255, 255, 255]}].each do |result, expected|
        scratch = SD::Registry.new
        Garnet::Editor::MaterialBuild.compile(result, scratch, ENV["GARNET_HOME"])
        fail result.diagnostics.to_json unless result.ok?
        material = SD::MaterialAssets.build(scratch, SD::MaterialAssets::PREFIX + result.id, SD::Registry::Values.new)
        sample(gl, material).should eq(expected)
        sample(peer, material).should eq(expected)
      end
    end

    def self.check_function_inputs(gl, peer)
      fn = SD::MaterialFunctionDocument.blank("Brightness")
      fn.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"set_input","node":"in_0","port":"name","value":"intensity"},
          {"op":"set_input","node":"in_0","port":"default","value":1.0}
        ]
        JSON
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"function_call","id":"brightness","inputs":{"function":"gain"}},
          {"op":"connect","from":["brightness","out_0"],"to":["out","color"]}
        ]
        JSON
      [0.0, nil].each do |value|
        doc.apply_json([JSON.parse({op: "set_input", node: "brightness", port: "in_0", value: value}.to_json)])
        result = SD::MaterialGraphCompiler.compile(doc, functions: {"gain" => fn})
        scratch = SD::Registry.new
        Garnet::Editor::MaterialBuild.compile(result, scratch, ENV["GARNET_HOME"])
        fail result.diagnostics.to_json unless result.ok?
        material = SD::MaterialAssets.build(scratch, SD::MaterialAssets::PREFIX + result.id, SD::Registry::Values.new)
        expected = value.nil? ? [255, 255, 255] : [0, 0, 0]
        sample(gl, material).should eq(expected)
        sample(peer, material).should eq(expected)
      end
    end

    def self.check_output(gl, peer)
      doc = SD::MaterialGraphDocument.blank("surface")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"color","id":"paint","inputs":{"value":[1,0,0,1]}},
          {"op":"add_node","type":"bool","id":"mask","inputs":{"value":false}},
          {"op":"add_node","type":"swizzle","id":"reorder","inputs":{"mask":"Bgrw"}},
          {"op":"connect","from":["paint","rgba"],"to":["reorder","in"]},
          {"op":"add_node","type":"rgb_to_hsv","id":"encode","inputs":{"rgb":[1,0,0]}},
          {"op":"add_node","type":"normalize","id":"down","inputs":{"in":[0,-3,0]}},
          {"op":"add_node","type":"reflect","id":"bounce"},
          {"op":"connect","from":["down","out"],"to":["bounce","i"]},
          {"op":"add_node","type":"refract","id":"tir","inputs":{"i":[1,0,0],"eta":1.5}},
          {"op":"add_node","type":"function_call","id":"unfinished"}
        ]
        JSON
      targets = {
        {"reorder", "out", nil} => [0, 0, 255],
        {"encode", "hsv", nil}  => [0, 255, 255],
        {"bounce", "out", nil}  => [0, 255, 0],
        {"tir", "out", nil}     => [0, 0, 0],
        {"paint", "rgb", nil}   => [255, 0, 0],
        {"paint", "a", nil}     => [255, 255, 255],
        {"mask", "value", nil}  => [0, 0, 0],
        {"paint", "rgba", 0}    => [255, 255, 255],
        {"paint", "rgba", 1}    => [0, 0, 0],
        {"paint", "rgba", 3}    => [255, 255, 255],
      }
      targets.each do |socket, expected|
        thumbnail = SD::MaterialGraphPreview.render_node(doc, socket[0], port: socket[1], size: 1, channel: socket[2])
        Array(Int32).new(3) { |i| thumbnail.pixels[i].to_i }.should eq(expected)
        result = SD::MaterialGraphCompiler.compile_output(doc, socket[0], socket[1], channel: socket[2])
        scratch = SD::Registry.new
        Garnet::Editor::MaterialBuild.compile(result, scratch, ENV["GARNET_HOME"])
        fail result.diagnostics.to_json unless result.ok?
        material = SD::MaterialAssets.build(scratch, SD::MaterialAssets::PREFIX + result.id, SD::Registry::Values.new)
        sample(gl, material).should eq(expected)
        sample(peer, material).should eq(expected)
      end
    end

    def self.check_spaces(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"object_pos","id":"local"},
          {"op":"add_node","type":"step","id":"half","inputs":{"edge":0.25}},
          {"op":"connect","from":["local","xyz"],"to":["half","x"]},
          {"op":"add_node","type":"transform_dir","id":"forward","inputs":{"dir":[1,0,0]}},
          {"op":"add_node","type":"transform_dir","id":"inverse","inputs":{"space":"world_to_tangent","dir":[1,0,0]}},
          {"op":"add_node","type":"transform_dir","id":"roundtrip","inputs":{"space":"world_to_tangent"}},
          {"op":"connect","from":["forward","out"],"to":["roundtrip","dir"]},
          {"op":"add_node","type":"vec3","id":"view","inputs":{"value":[0,1,0]}},
          {"op":"add_node","type":"uv_parallax","id":"parallax","inputs":{"height":1,"depth":1}},
          {"op":"connect","from":["view","value"],"to":["parallax","view"]},
          {"op":"add_node","type":"step","id":"offset","inputs":{"edge":0.25}},
          {"op":"connect","from":["parallax","out"],"to":["offset","x"]}
        ]
        JSON
      plane = G::Mesh3D::PLANE
      normals = G::Stream(Float32).new([0_f32, 0_f32, 1_f32] * 4)
      # Tangent runs up and the mirrored bitangent runs right.
      tangents = G::Stream(Float32).new([0_f32, 1_f32, 0_f32, -1_f32] * 4)
      rotated = G::Mesh3D.new(plane.positions, plane.indices, plane.uvs, normals, tangents: tangents)
      derived = G::Mesh3D.new(plane.positions, plane.indices, plane.uvs, normals)
      collapsed = G::Mesh3D.new(plane.positions, plane.indices, G::Stream(Float32).new([0_f32] * 8), normals)
      expected = {
        "half"      => [255, 255, 255],
        "forward"   => [0, 255, 0],
        "inverse"   => [0, 255, 0],
        "roundtrip" => [255, 0, 0],
        "offset"    => [0, 0, 0],
      }
      expected.each do |id, rgb|
        result = SD::MaterialGraphCompiler.compile_output(doc, id, "out")
        scratch = SD::Registry.new
        Garnet::Editor::MaterialBuild.compile(result, scratch, ENV["GARNET_HOME"])
        fail result.diagnostics.to_json unless result.ok?
        material = SD::MaterialAssets.build(scratch, SD::MaterialAssets::PREFIX + result.id, SD::Registry::Values.new)
        {gl, peer}.each do |renderer|
          sample(renderer, material, rotated).should eq(rgb)
          if id == "forward"
            sample(renderer, material, derived).should eq([255, 0, 0])
            sample(renderer, material, collapsed).should eq([255, 0, 0])
          end
        end
      end
    end

    def self.check_occlusion(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"vec2","id":"start","inputs":{"value":[0.625,0.5]}},
          {"op":"add_node","type":"vec3","id":"eye","inputs":{"value":[1,0,1]}},
          {"op":"add_node","type":"parallax_occlusion","id":"trace","inputs":{"depth":0.25,"channel":"g"}},
          {"op":"expose_parameter","node":"trace","port":"texture","name":"relief","default":"ridge"},
          {"op":"connect","from":["start","value"],"to":["trace","uv"]},
          {"op":"connect","from":["eye","value"],"to":["trace","view"]},
          {"op":"add_node","type":"make_vec3","id":"result"},
          {"op":"connect","from":["trace","out"],"to":["result","x"]},
          {"op":"connect","from":["trace","hit_depth"],"to":["result","y"]},
          {"op":"connect","from":["result","out"],"to":["out","color"]}
        ]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "relief_surface")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      ridge = G::Texture.new(G::Image.new(4, 1, Bytes[0, 255, 0, 255, 0, 255, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255]))
      flat = G::Texture.new(G::Image.new(1, 1, Bytes[0, 64, 0, 255]))
      player.material_textures = ->(id : String) { {"ridge" => ridge, "flat" => flat}[id]? }
      plane = G::Mesh3D::PLANE
      normals = G::Stream(Float32).new([0_f32, 0_f32, 1_f32] * 4)
      mesh = G::Mesh3D.new(plane.positions, plane.indices, plane.uvs, normals)
      # Red is displaced U. Green is normalized depth. The ramp intersects
      # at 0.5, while a uniform 64/255 height hits between two layers.
      {"ridge" => [128, 128, 0], "flat" => [112, 191, 0]}.each do |id, expected|
        values = SD::Registry::Values.new
        values["relief"] = JSON::Any.new(id) unless id == "ridge"
        material = SD::MaterialAssets.build(player, schema, values)
        {gl, peer}.each do |renderer|
          rgb = sample(renderer, material, mesh)
          rgb.zip(expected).each { |actual, target| actual.should be_close(target, 1) }
        end
      end
    end

    def self.check_noise(gl, peer)
      doc = SD::MaterialGraphDocument.blank("sprite")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"vec2","id":"coords","inputs":{"value":[-0.125,1.375]}},
          {"op":"add_node","type":"float","id":"variation","inputs":{"value":-17}},
          {"op":"add_node","type":"noise_value","id":"smooth","inputs":{"scale":3.25,"octaves":3}},
          {"op":"add_node","type":"noise_perlin","id":"grain","inputs":{"pattern":"tile","scale":3.25,"octaves":4,"gain":0.65}},
          {"op":"add_node","type":"noise_voronoi","id":"cells","inputs":{"pattern":"tile","scale":5}},
          {"op":"add_node","type":"make_vec3","id":"result"},
          {"op":"connect","from":["smooth","out"],"to":["result","x"]},
          {"op":"connect","from":["grain","out"],"to":["result","y"]},
          {"op":"connect","from":["cells","distance"],"to":["result","z"]},
          {"op":"connect","from":["result","out"],"to":["out","color"]}
        ]
        JSON
      %w[smooth grain cells].each do |id|
        doc.apply_json([
          JSON.parse({op: "connect", from: ["coords", "value"], to: [id, "uv"]}.to_json),
          JSON.parse({op: "connect", from: ["variation", "value"], to: [id, "seed"]}.to_json),
        ])
      end
      check_sprite_preview(gl, peer, doc, "cell_patterns", "result")
    end

    # The offset moves the plane from the center to the right quarter.
    # Zooming in changes the projection of that same world-space offset.
    def self.check_displaced_passes(renderer, material, mesh = G::Mesh3D::PLANE)
      matrix = Garnet::Math::Mat4
      pose = matrix.identity.translate(-0.25_f32, 0.5_f32, -2_f32).scale(0.5_f32, 1_f32, 1_f32)
      draw = G::Draw3D.new(mesh, pose, material: material, highlighted: true)
      camera = matrix.orthographic(2_f32, 2_f32, 0.1_f32, 10_f32)
      frame = G::Frame3D.new([draw], camera, G::RenderTarget.new(16, 16), outline: G::Outline3D.new(Garnet::Color::WHITE))
      frame.previous_view_projection = matrix.orthographic(4_f32, 4_f32, 0.1_f32, 10_f32)
      passes = {
        albedo:   G::Frame3D.new([draw], camera, frame.target, debug_view: :albedo),
        mask:     frame.outline_mask || fail("Missing outline mask"),
        depth:    frame.depth_frame,
        shadow:   G::Shadow3D.new(camera, G::RenderTarget.new(16, 16), [draw]).frames.first,
        velocity: frame.velocity_frame(G::RenderTarget.new(16, 16)),
      }
      passes.each do |pass, view|
        image = renderer.readback(renderer.render(view))
        pixels = image.pixels.to_a
        clear = pixels[0, 4]
        row = 8 * image.row_stride
        pixels[row + 8 * 4, 4].should eq(clear), "#{pass} still covers the undisplaced center"
        pixels[row + 12 * 4, 4].should_not eq(clear), "#{pass} missed the displaced plane"
        if pass == :velocity
          # Pixel 12.5 moves from NDC 0.28125 to 0.5625, or 0.140625 in UV.
          pixels[row + 12 * 4].to_i.should be_close(0.140625 * 255, 1)
        end
      end
    end

    def self.check_animated_velocity(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"time","id":"clock"},
          {"op":"add_node","type":"vertex_interpolator","id":"pulse"},
          {"op":"connect","from":["clock","sin_time"],"to":["pulse","in"]},
          {"op":"connect","from":["pulse","out"],"to":["out","color"]},
          {"op":"add_node","type":"make_vec3","id":"slide"},
          {"op":"connect","from":["clock","time"],"to":["slide","x"]},
          {"op":"connect","from":["slide","out"],"to":["out","world_offset"]}
        ]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "clock_shift")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      matrix = Garnet::Math::Mat4
      camera = matrix.orthographic(2_f32, 2_f32, 0.1_f32, 10_f32)
      target = G::RenderTarget.new(16, 16)
      pose = matrix.identity.translate(-0.25_f32, 0.5_f32, -2_f32).scale(0.5_f32, 1_f32, 1_f32)
      {live, player}.each do |registry|
        material = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new)
        draw = G::Draw3D.new(G::Mesh3D::PLANE, pose, material: material)
        frame = G::Frame3D.new([draw], camera, target, environment: G::Environment3D.new(time: 0.5_f32))
        {gl, peer}.each do |renderer|
          # Half a world unit across a two-unit view is a quarter UV.
          {0_f32, 0.25_f32, 0.5_f32}.each do |previous|
            velocity = frame.velocity_frame(target, previous_time: previous)
            image = renderer.readback(renderer.render(velocity))
            pixel = image.row_stride * 8 + 12 * 4
            image.pixels[pixel + 3].should eq(255)
            image.pixels[pixel].to_i.should be_close((0.5 - previous) * 0.5 * 255, 1)
          end
        end
      end
    end

    # On the plane U is either zero or one at each corner. Interpolating U²
    # gives U at the center, while squaring interpolated U gives about 0.25.
    def self.check_interpolator(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_domain","double_sided":true},
         {"op":"add_node","type":"uv_coords","id":"texcoord"},
         {"op":"add_node","type":"mul","id":"square"},
         {"op":"connect","from":["texcoord","uv"],"to":["square","a"]},
         {"op":"connect","from":["texcoord","uv"],"to":["square","b"]},
         {"op":"add_node","type":"vertex_interpolator","id":"smooth"},
         {"op":"connect","from":["square","out"],"to":["smooth","in"]},
         {"op":"add_node","type":"step","id":"threshold","inputs":{"edge":0.4}},
         {"op":"connect","from":["smooth","out"],"to":["threshold","x"]},
         {"op":"connect","from":["threshold","out"],"to":["out","color"]}]
        JSON
      check_interpolated_pixels(gl, peer, doc, [255, 255, 255])
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_input","node":"smooth","port":"stage","value":"pixel"}]
        JSON
      check_interpolated_pixels(gl, peer, doc, [0, 0, 0])
    end

    def self.check_interpolated_pixels(gl, peer, doc, expected)
      result = SD::MaterialGraphCompiler.compile(doc, id: "interpolated")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      {live, player}.each do |registry|
        material = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new)
        sample(gl, material).should eq(expected)
        sample(peer, material).should eq(expected)
      end
    end

    def self.check_vertex_offset(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"make_vec3","id":"slide"},
          {"op":"expose_parameter","node":"slide","port":"x","name":"travel","default":0.0},
          {"op":"connect","from":["slide","out"],"to":["out","world_offset"]},
          {"op":"set_input","node":"out","port":"color","value":[1,0,0]}
        ]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "shift")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      packed = SD::MaterialProgram.dump(result, live)
      player = SD::Registry.new
      incomplete = JSON.parse(packed)
      incomplete.as_h.delete("vertex")
      expect_raises(ArgumentError, /Missing vertex/) { SD::MaterialProgram.load(incomplete.to_json, player) }
      schema = SD::MaterialProgram.load(packed, player)
      {live, player}.each do |registry|
        values = SD::Registry::Values.new
        centered = SD::MaterialAssets.build(registry, schema, values)
        centered.vertex.try(&.name).should eq("shiftVertex")
        values["travel"] = JSON::Any.new(3.0)
        shifted = SD::MaterialAssets.build(registry, schema, values)
        values["travel"] = JSON::Any.new(0.5)
        moved = SD::MaterialAssets.build(registry, schema, values)
        {gl, peer}.each do |renderer|
          check_displaced_passes(renderer, moved)
          sample(renderer, centered).should eq([255, 0, 0])
          sample(renderer, shifted).should eq([0, 0, 255])
        end
      end
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"add_node","type":"vertex_interpolator","id":"through","inputs":{"in":[1,0,0,1]}},
         {"op":"connect","from":["through","out"],"to":["out","color"]}]
        JSON
      extended = SD::MaterialGraphCompiler.compile(doc, id: "shift")
      Garnet::Editor::MaterialBuild.compile(extended, live, ENV["GARNET_HOME"])
      fail extended.diagnostics.to_json unless extended.ok?
      SD::MaterialProgram.load(SD::MaterialProgram.dump(extended, live), player)
      displaced = SD::MaterialAssets.build(player, schema, {"travel" => JSON::Any.new(0.5)})
      check_displaced_passes(gl, displaced)
      check_displaced_passes(peer, displaced)
      doc.apply_json([JSON.parse(%({"op":"remove_node","id":"through"}))])
      doc.apply_json([JSON.parse(%({"op":"disconnect","to":["out","world_offset"]}))])
      flat = SD::MaterialGraphCompiler.compile(doc, id: "shift")
      SD::MaterialProgram.source_key(flat).should_not eq(SD::MaterialProgram.source_key(result))
      Garnet::Editor::MaterialBuild.compile(flat, live, ENV["GARNET_HOME"])
      fail flat.diagnostics.to_json unless flat.ok?
      SD::MaterialProgram.load(SD::MaterialProgram.dump(flat, live), player)
      SD::MaterialAssets.build(player, schema, SD::Registry::Values.new).vertex.should be_nil
    end

    # 0.9999 rounds to one in FP16. Compare two Floor nodes fed by
    # the same uniform in one draw. The green channel always uses Full.
    def self.check_precision(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_domain","double_sided":true,"precision":"tier","quality_mode":"both","preview_quality":"low"},
         {"op":"add_node","type":"float","id":"level","inputs":{"value":0.9999}},
         {"op":"expose_parameter","node":"level","port":"value","name":"level"},
         {"op":"add_node","type":"floor","id":"tier"},
         {"op":"add_node","type":"floor","id":"reference","inputs":{"precision":"full"}},
         {"op":"connect","from":["level","value"],"to":["tier","x"]},
         {"op":"connect","from":["level","value"],"to":["reference","x"]},
         {"op":"add_node","type":"make_vec3","id":"channels","inputs":{"z":0.5}},
         {"op":"connect","from":["tier","out"],"to":["channels","x"]},
         {"op":"connect","from":["reference","out"],"to":["channels","y"]},
         {"op":"connect","from":["channels","out"],"to":["out","color"]}]
        JSON
      low = SD::MaterialGraphCompiler.compile(doc, id: "precision_test")
      high = low.alternate || fail "Missing high quality"
      mobile = SD::Registry.new
      desktop = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(low, mobile, ENV["GARNET_HOME"])
      Garnet::Editor::MaterialBuild.compile(high, desktop, ENV["GARNET_HOME"])
      fail low.diagnostics.to_json unless low.ok?
      fail high.diagnostics.to_json unless high.ok?
      bundle = SD::MaterialProgram.dump(low, mobile, alternate: desktop)
      %w[low high].each do |tier|
        player = SD::Registry.new
        player.material_quality = tier
        schema = SD::MaterialProgram.load(bundle, player)
        {player, tier == "low" ? mobile : desktop}.each do |registry|
          material = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new)
          sample(gl, material).should eq([0, 0, 128])
          pixel = sample(peer, material)
          {% if flag?(:material_vulkan) %}
            # Vulkan uses Full for both tiers, including on MoltenVK.
            pixel.should eq([0, 0, 128])
          {% elsif flag?(:win32) %}
            # HLSL min16float also permits the driver to retain full precision.
            allowed = [[0, 0, 128]]
            allowed << [255, 0, 128] if tier == "low"
            allowed.should contain(pixel)
          {% else %}
            pixel.should eq(tier == "low" ? [255, 0, 128] : [0, 0, 128])
          {% end %}
        end
      end
    end

    def self.check_domain_channels(gl, peer, domain)
      doc = SD::MaterialGraphDocument.blank(domain)
      ops = JSON.parse(<<-JSON).as_a
        [{"op":"set_domain","double_sided":true},
         {"op":"set_input","node":"out","port":"base_color","value":[0.25,0.18,0.1]},
         {"op":"expose_parameter","node":"out","port":"normal","name":"axis","default":[0,0,1]},
         {"op":"expose_parameter","node":"out","port":"metallic","name":"metalness","default":0.0},
         {"op":"expose_parameter","node":"out","port":"roughness","name":"grain","default":0.6},
         {"op":"expose_parameter","node":"out","port":"receive_shadow","name":"shade","default":1.0},
         {"op":"expose_parameter","node":"out","port":"coat","name":"finish","default":0.0},
         {"op":"expose_parameter","node":"out","port":"coat_roughness","name":"blur","default":0.35},
         {"op":"expose_parameter","node":"out","port":"coat_normal","name":"polish","default":[0,0,0]}]
        JSON
      if domain == "terrain_layer"
        ops.concat(JSON.parse(<<-JSON).as_a)
          [{"op":"add_node","type":"texture_sample","id":"heightmap","inputs":{"texture":"cliffs"}},
           {"op":"connect","from":["heightmap","r"],"to":["out","height"]}]
          JSON
      end
      doc.apply_json(ops)
      result = SD::MaterialGraphCompiler.compile(doc, id: "lit_#{domain}")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      sun = G::Light3D.directional(Garnet::Math::Vec3.new(0.25_f32, 0_f32, 1_f32), Garnet::Color::WHITE)
      light = G::Environment3D.new(Garnet::Color.new(0_f32, 0_f32, 0_f32), [sun])
      {live, player}.each do |registry|
        height = G::Texture.new(G::Image.new(1, 1, Bytes[0, 255, 255, 255], color_space: G::ColorSpace::Linear))
        registry.material_textures = ->(id : String) { height if id == "cliffs" }
        original = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new)
        {gl, peer}.each do |renderer|
          reference = sample(renderer, original, environment: light)
          reference.first.should be > 5
          build = ->(json : String) { SD::MaterialAssets.build(registry, schema, JSON.parse(json).as_h) }
          sample(renderer, original, environment: light, shadow: lighting_shadow).should eq([0, 0, 0])
          sample(renderer, original, environment: G::Environment3D.new(Garnet::Color::BLACK, [sun, sun]), shadow: lighting_shadow).should eq(reference)
          ignored = build.call(%({"shade":0}))
          sample(renderer, ignored, environment: light, shadow: lighting_shadow).should eq(reference)
          partial = build.call(%({"shade":0.5}))
          sample(renderer, partial, environment: light, shadow: lighting_shadow).first.should be_close(reference.first / 2, 1)
          coated = build.call(%({"finish":1}))
          highlight = sample(renderer, coated, environment: light)
          highlight.first.should be > reference.first + 3
          sample(renderer, coated, environment: light, shadow: lighting_shadow).should eq([0, 0, 0])
          half = build.call(%({"finish":0.5}))
          sample(renderer, half, environment: light).first.should be_close((reference.first + highlight.first) / 2, 1)
          rough = build.call(%({"finish":1,"blur":0.95}))
          sample(renderer, rough, environment: light).first.should be < highlight.first - 3
          turned = build.call(%({"finish":1,"polish":[0,0,-1]}))
          sample(renderer, turned, environment: light).first.should be < highlight.first - 3
          [{axis: [0, 0, -1]}, {metalness: 1.0}, {grain: 0.95}].each do |change|
            modified = SD::MaterialAssets.build(registry, schema, JSON.parse(change.to_json).as_h)
            rgb = sample(renderer, modified, environment: light)
            (reference.first - rgb.first).abs.should be > 2, "#{renderer.class} #{domain} #{change} gave #{rgb} vs #{reference}"
          end
          if domain == "terrain_layer"
            plane = G::Mesh3D::PLANE
            # Height zero along -X moves right. An unbound white sampler would move left.
            normals = G::Stream(Float32).new([-1_f32, 0_f32, 0_f32] * 4)
            check_displaced_passes(renderer, original, G::Mesh3D.new(plane.positions, plane.indices, plane.uvs, normals))
          end
        end
      end
    end

    # Exercise the nested 3D pass used by the editor's UI, including its
    # shadow target lifetime, before reading the final composited pixels.
    private def self.preview_pixels(renderer, frame)
      drawing = G::Drawing.record do |canvas|
        canvas.draw_view(frame, Garnet::Math::Rect.new(0_f32, 0_f32, 64_f32, 64_f32))
      end
      renderer.readback(renderer.render(drawing, frame.target, samples: 1))
    end

    def self.check_debug_channels(gl, peer)
      doc = SD::MaterialGraphDocument.blank("surface")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_domain","double_sided":true},
         {"op":"set_input","node":"out","port":"base_color","value":[1,0,0]},
         {"op":"set_input","node":"out","port":"normal","value":[1,0,0]},
         {"op":"set_input","node":"out","port":"metallic","value":0.75},
         {"op":"set_input","node":"out","port":"ao","value":0.5},
         {"op":"set_input","node":"out","port":"emission","value":[0,1,0]},
         {"op":"expose_parameter","node":"out","port":"roughness","name":"width","default":0.9},
         {"op":"expose_parameter","node":"out","port":"alpha","name":"coverage","default":1.0}]
        JSON
      expected = {:roughness => [64, 64, 64], :metallic => [191, 191, 191], :occlusion => [128, 128, 128],
                  :emission => [0, 255, 0], :albedo => [128, 0, 0], :normals => [255, 128, 128], :uvs => [135, 135, 51]}
      expected.each do |view, rgb|
        result = SD::MaterialGraphCompiler.compile_debug(doc, view)
        scratch = SD::Registry.new
        Garnet::Editor::MaterialBuild.compile(result, scratch, ENV["GARNET_HOME"])
        fail result.diagnostics.to_json unless result.ok?
        schema = SD::MaterialAssets::PREFIX + result.id
        values = JSON.parse(%({"width":0.25,"tint":[0.5,0.5,0.5,1]})).as_h
        surface = SD::MaterialAssets.build(scratch, schema, values)
        masked = SD::MaterialAssets.build(scratch, schema, JSON.parse(%({"alpha":"cutout","coverage":0.1})).as_h)
        {gl, peer}.each do |renderer|
          pixel = sample(renderer, surface)
          fail "#{renderer.class} #{view}: #{pixel}" unless pixel.zip(rgb).all? { |a, b| (a - b).abs <= 1 }
          sample(renderer, masked).should eq([0, 0, 255])
        end
      end
    end

    def self.check_preview_shadows(gl, peer)
      matrix = Garnet::Math::Mat4
      vec = Garnet::Math::Vec3
      doc = SD::MaterialGraphDocument.blank("surface")
      doc.apply_json([JSON.parse(%({"op":"set_domain","double_sided":true}))])
      result = SD::MaterialGraphCompiler.compile(doc, id: "shadow_preview")
      registry = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, registry, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, registry), player)
      material = SD::MaterialAssets.build(player, schema, SD::Registry::Values.new)
      sun = G::Light3D.directional(vec.new(0_f32, 0_f32, 1_f32))
      rig = G::Environment3D.new(Garnet::Color::BLACK, [sun])
      eye = vec.new(0_f32, 0_f32, 3_f32)
      camera = matrix.orthographic(2_f32, 2_f32, 0.1_f32, 10_f32) * matrix.look_at(eye, vec.new)
      draws = [G::Draw3D.new(SD::MaterialAssets.preview_mesh(:quad), material: material)]
      shadow = Garnet::Editor::MaterialPreviewShadows.apply(:split, draws, rig, vec.new, 1.415_f32)
      draws.size.should eq(1)
      frame = G::Frame3D.new(draws, camera, G::RenderTarget.new(64, 64), Garnet::Color::BLACK, environment: rig, eye: eye, shadow: shadow)
      {gl, peer}.each do |renderer|
        image = preview_pixels(renderer, frame)
        image.pixels[32 * image.row_stride + 16 * 4].should eq(0)
        image.pixels[32 * image.row_stride + 48 * 4].should be > 30
        check_ground(renderer)
      end
    end

    private def self.check_ground(renderer)
      vec = Garnet::Math::Vec3
      matrix = Garnet::Math::Mat4
      sun = G::Light3D.directional(vec.new(-1_f32, 1_f32, 0.25_f32))
      rig = G::Environment3D.new(Garnet::Color::BLACK, [sun])
      eye = vec.new(0_f32, 3_f32, 3_f32)
      camera = matrix.orthographic(4_f32, 4_f32, 0.1_f32, 10_f32) * matrix.look_at(eye, vec.new)
      lit, shaded = {false, true}.map do |casts|
        draws = [G::Draw3D.new(G::Mesh3D::UNIT_BOX, material: G::Material3D.new(casts_shadow: casts))]
        shadow = Garnet::Editor::MaterialPreviewShadows.apply(:ground, draws, rig, vec.new, 0.87_f32)
        draws.size.should eq(2)
        frame = G::Frame3D.new(draws, camera, G::RenderTarget.new(64, 64), Garnet::Color::BLACK, environment: rig, eye: eye, shadow: shadow)
        preview_pixels(renderer, frame)
      end
      # The projected box shadow falls on the floor to the right of the box.
      darker = 0
      64.times do |y|
        (42...60).each do |x|
          offset = y * lit.row_stride + x * 4
          darker += 1 if lit.pixels[offset].to_i - shaded.pixels[offset] > 10
        end
      end
      darker.should be > 20
    end

    def self.check_custom_lighting(gl, peer)
      doc = SD::MaterialGraphDocument.blank("surface")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_domain","double_sided":true},
         {"op":"set_input","node":"out","port":"base_color","value":[1,1,1]},
         {"op":"add_node","type":"scene_light","id":"light"},
         {"op":"add_node","type":"dot","id":"axis","inputs":{"b":[1,0,0]}},
         {"op":"connect","from":["light","direction"],"to":["axis","a"]},
         {"op":"add_node","type":"step","id":"band","inputs":{"edge":0.5}},
         {"op":"connect","from":["axis","out"],"to":["band","x"]},
         {"op":"add_node","type":"sum_lights","id":"sun"},
         {"op":"connect","from":["band","out"],"to":["sun","response"]},
         {"op":"connect","from":["sun","rgb"],"to":["out","diffuse_light"]}]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "custom_lighting")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      vec = Garnet::Math::Vec3
      black = Garnet::Color.new(0_f32, 0_f32, 0_f32)
      red = Garnet::Color.new(1_f32, 0_f32, 0_f32)
      green = Garnet::Color.new(0_f32, 1_f32, 0_f32)
      right = vec.new(1_f32, 0_f32, 0_f32)
      pos = vec.new(2_f32, 0_f32, -2_f32)
      sun = G::Light3D.directional(right, red)
      rejected = G::Light3D.directional(-right, green)
      point = G::Light3D.point(pos, 4_f32, green)
      away = G::Light3D.spot(pos, right, 5_f32, inner: 0.25, outer: 0.5, color: green)
      {live, player}.each do |registry|
        material = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new)
        {gl, peer}.each do |renderer|
          sample(renderer, material, environment: G::Environment3D.new(black)).should eq([0, 0, 0])
          shadow = lighting_shadow
          lit = G::Environment3D.new(black, [sun, G::Light3D.directional(right, green)])
          sample(renderer, material, environment: lit, shadow: shadow).should eq([0, 255, 0])
          excluded = G::Environment3D.new(black, [rejected, sun, away, G::Light3D.point(pos, 1_f32, green)])
          sample(renderer, material, environment: excluded).should eq([255, 0, 0])
          mixed = G::Environment3D.new(black, [sun, point])
          rgb = sample(renderer, material, environment: mixed)
          rgb[0].should eq(255)
          rgb[1].should be_close(64, 6)
          rgb[2].should eq(0)
        end
      end
    end

    # A blocker in the directional light's view covers the receiver.
    # It should shadow only the first directional light in the frame.
    private def self.lighting_shadow
      matrix = Garnet::Math::Mat4
      camera = matrix.orthographic(2_f32, 2_f32, 0.1_f32, 10_f32)
      pose = matrix.identity.translate(-1_f32, 1_f32, -1_f32).scale(2_f32, 2_f32, 1_f32)
      blocker = G::Draw3D.new(G::Mesh3D::PLANE, pose, material: G::Material3D.new(double_sided: true))
      G::Shadow3D.new(camera, G::RenderTarget.new(64, 64), [blocker])
    end

    def self.check_ramp(gl, peer)
      doc = SD::MaterialGraphDocument.blank("sprite")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_node","type":"color_ramp","id":"palette","inputs":{"factor":0.625,"interpolation":"smooth","stops":[[0,1,0,0,1],[0.5,0,1,0,1],[1,0,0,1,1]]}},
          {"op":"connect","from":["palette","out"],"to":["out","color"]},
          {"op":"connect","from":["palette","alpha"],"to":["out","alpha"]}
        ]
        JSON
      check_sprite_preview(gl, peer, doc, "palette", "palette")
    end

    def self.check_deep_preview(gl, peer)
      doc = SD::MaterialGraphDocument.blank("sprite")
      ops = [JSON.parse(%({"op":"add_node","type":"float","id":"seed","inputs":{"value":0.125}}))]
      source = ["seed", "value"]
      128.times do |i|
        id = "add#{i}"
        ops << JSON.parse({op: "add_node", type: "add", id: id, inputs: {b: 1.0 / 256}}.to_json)
        ops << JSON.parse({op: "connect", from: source, to: [id, "a"]}.to_json)
        source = [id, "out"]
      end
      ops << JSON.parse(%({"op":"add_node","type":"color_ramp","id":"ramp","inputs":{"stops":[[0,0,0,1,1],[1,1,0,0,1]]}}))
      ops << JSON.parse({op: "connect", from: source, to: ["ramp", "factor"]}.to_json)
      ops << JSON.parse(%({"op":"connect","from":["ramp","out"],"to":["out","color"]}))
      doc.apply_json(ops)
      check_sprite_preview(gl, peer, doc, "deep_preview", "ramp")
    end

    private def self.check_sprite_preview(gl, peer, doc, id, node)
      result = SD::MaterialGraphCompiler.compile(doc, id: id)
      result.canvas_slang.should_not be_nil
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      material = SD::MaterialAssets.build(player, schema, SD::Registry::Values.new)
      preview = SD::MaterialGraphPreview.render_node(doc, node, size: 1).bytes
      {gl, peer}.each do |renderer|
        sample(renderer, material).each_with_index do |value, i|
          linear = Garnet::Color.srgb_to_linear(preview[i] / 255.0)
          value.should be_close(linear * 255, 2)
        end
      end
    end

    def self.check_mesh_samplers(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json([JSON.parse(%({"op":"set_domain","double_sided":true}))])
      previous = ["t0", "r"]
      5.times do |i|
        doc.apply_json([JSON.parse(%({"op":"add_node","id":"t#{i}","type":"texture_sample","inputs":{"texture":"white"}}))])
        next if i == 0
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_node","id":"mul#{i}","type":"mul"},
           {"op":"connect","from":#{previous.to_json},"to":["mul#{i}","a"]},
           {"op":"connect","from":["t#{i}","r"],"to":["mul#{i}","b"]}]
          JSON
        previous = ["mul#{i}", "out"]
      end
      doc.apply_json([JSON.parse(%({"op":"connect","from":#{previous.to_json},"to":["out","color"]}))])
      result = SD::MaterialGraphCompiler.compile(doc, id: "many_colors")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      gray = G::Texture.new(G::Image.new(1, 1, Bytes[128, 128, 128, 255], color_space: :srgb))
      player.material_textures = ->(id : String) { {"gray" => gray, "white" => G::Drawing.white}[id]? }
      # Moving the same override across all five slots must produce the
      # same midtone. Missing bindings give white and double decoding darkens it.
      result.textures.size.should eq(5)
      {gl, peer}.each do |renderer|
        samples = result.textures.map do |tex|
          material = SD::MaterialAssets.build(player, schema, {tex.name => JSON::Any.new("gray")})
          sample(renderer, material).first
        end
        (1..254).includes?(samples.first).should be_true
        samples.each { |red| red.should be_close(samples.first, 1) }
      end
    end

    def self.check_quality(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_domain","quality_mode":"both","double_sided":true},
         {"op":"add_node","type":"quality_branch","id":"detail","inputs":{"high":[0,1,0,1],"low":[1,0,0,1]}},
         {"op":"connect","from":["detail","out"],"to":["out","color"]}]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "adaptive")
      live = SD::Registry.new
      scratch = SD::Registry.new
      other = result.alternate || fail "Missing low quality shader"
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      Garnet::Editor::MaterialBuild.compile(other, scratch, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      fail other.diagnostics.to_json unless other.ok?
      packed = SD::MaterialProgram.dump(result, live, alternate: scratch)
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(packed, player)
      %w[desktop mobile high low high].each do |quality|
        player.material_quality = quality
        material = SD::MaterialAssets.build(player, schema, SD::Registry::Values.new)
        expected = quality.in?("mobile", "low") ? [255, 0, 0] : [0, 255, 0]
        sample(gl, material).should eq(expected)
        sample(peer, material).should eq(expected)
      end
    end

    def self.check_layers(gl, peer)
      doc = SD::MaterialGraphDocument.blank
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_domain","double_sided":true},
         {"op":"set_input","node":"out","port":"base_color","value":[1,0,0]},
         {"op":"add_layer","id":"moss"},
         {"op":"set_input","node":"moss","port":"base_color_b","value":[0,1,0]},
         {"op":"set_input","node":"moss","port":"height_b","value":0.5},
         {"op":"set_input","node":"moss","port":"height_strength","value":1.0},
         {"op":"expose_parameter","node":"moss","port":"mask","name":"coverage","default":0.5},
         {"op":"add_layer","id":"snow"},
         {"op":"set_input","node":"snow","port":"base_color_b","value":[0,0,1]},
         {"op":"set_input","node":"snow","port":"mask","value":0.25}]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "cliff")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      {live, player}.each do |registry|
        {0.0 => [191, 0, 64], 0.5 => [0, 191, 64]}.each do |coverage, expected|
          material = SD::MaterialAssets.build(registry, schema, {"coverage" => JSON::Any.new(coverage)})
          {gl, peer}.each do |renderer|
            sample(renderer, material).zip(expected) { |value, target| value.should be_close(target, 1) }
          end
        end
      end
      doc.apply_json([JSON.parse(%({"op":"set_domain","instance_layers":true}))])
      check_instance_layers(doc, gl, peer)
      check_layer_sources(doc, gl, peer)
      check_full_stack(doc, gl, peer)
    end

    def self.check_layer_sources(original, gl, peer)
      doc = SD::MaterialGraphDocument.new(original.to_json)
      doc.apply_json([JSON.parse(%({"op":"set_input","node":"moss","port":"layer_source","value":"full"}))])
      result = SD::MaterialGraphCompiler.compile(doc, id: "swappable")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      standard = SD::MaterialAssets::STANDARD
      sources = {
        "gold" => {version: 1, schema: standard, value: {tint: [1,1,0,1]}}.to_json,
        "paint" => {version: 1, schema: standard, value: {base: "gold", texture: "red"}}.to_json,
        "rock" => {version: 1, schema: schema, value: {mgLayerAsset_moss: "gold"}}.to_json,
        "brick" => {version: 1, schema: schema, value: {base: "rock", mgLayerAsset_moss: "paint"}}.to_json,
        "top" => {version: 1, schema: schema, value: {base: "rock", mgLayerOrder_moss: 2}}.to_json,
        "off" => {version: 1, schema: schema, value: {base: "rock", mgLayerAsset_moss: nil}}.to_json,
      }
      red = G::Texture.new(G::Image.new(1, 1, Bytes[255,0,0,255], color_space: :linear))
      {live, player}.each do |registry|
        SD::MaterialAssets.register(registry)
        registry.asset("red", "texture")
        registry.material_textures = ->(id : String) { red if id == "red" }
        resolver = SD::MaterialAssets::Resolver.new(registry, sources)
        {"rock" => [191,191,64], "brick" => [191,0,64], "top" => [255,255,0], "off" => [0,191,64]}.each do |id, expected|
          material = resolver.material(id)
          {gl, peer}.each do |renderer|
            actual = sample(renderer, material)
            actual.zip(expected) { |value, target| value.should be_close(target, 1), "#{renderer.class} #{id} got #{actual} vs #{expected}" }
          end
        end
      end
    end

    def self.check_instance_layers(doc, gl, peer)
      result = SD::MaterialGraphCompiler.compile(doc, id: "layered_cliff")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      cases = {
        %({})                                                        => [0, 191, 64],
        %({"mgLayerOrder_moss":1,"mgLayerOrder_snow":0})             => [0, 255, 0],
        %({"mgLayerOrder_moss":1})                                   => [0, 191, 64],
        %({"mgLayerEnabled_moss":false})                             => [191, 0, 64],
        %({"mgLayerEnabled_moss":false,"mgLayerEnabled_snow":false}) => [255, 0, 0],
      }
      {live, player}.each do |registry|
        cases.each do |overrides, expected|
          material = SD::MaterialAssets.build(registry, schema, JSON.parse(overrides).as_h)
          {gl, peer}.each do |renderer|
            sample(renderer, material).zip(expected) { |value, target| value.should be_close(target, 1) }
          end
        end
      end
    end

    # Pull the bottom layer all the way through a full stack, then send
    # the top layer back through it. Every intermediate overlay is opaque.
    def self.check_full_stack(doc, gl, peer)
      6.times do |index|
        doc.apply_json(JSON.parse(<<-JSON).as_a)
          [{"op":"add_layer","id":"coat#{index}"},
           {"op":"set_input","node":"coat#{index}","port":"mask","value":1.0},
           {"op":"set_input","node":"coat#{index}","port":"base_color_b","value":[1,0,#{index == 5 ? 1 : 0}]}]
          JSON
      end
      result = SD::MaterialGraphCompiler.compile(doc, id: "full_stack")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      cases = {
        %({})                        => [255, 0, 255],
        %({"mgLayerOrder_moss":8})   => [0, 255, 0],
        %({"mgLayerOrder_coat5":-1}) => [255, 0, 0],
      }
      cases.each do |overrides, expected|
        material = SD::MaterialAssets.build(player, schema, JSON.parse(overrides).as_h)
        {gl, peer}.each do |renderer|
          sample(renderer, material).zip(expected) { |value, target| value.should be_close(target, 1) }
        end
      end
    end

    def self.check_switch(gl, peer)
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"add_static_switch","id":"wet","keyword":"USE_WET","default":true},
          {"op":"set_input","node":"wet","port":"true_val","value":[1,0,0,1]},
          {"op":"set_input","node":"wet","port":"false_val","value":[0,1,0,1]},
          {"op":"connect","from":["wet","out"],"to":["out","color"]}
        ]
        JSON
      [true, false].each do |enabled|
        doc.apply_json([JSON.parse({op: "set_input", node: "wet", port: "default", value: enabled}.to_json)])
        result = SD::MaterialGraphCompiler.compile(doc, id: "wet_#{enabled}")
        live = SD::Registry.new
        Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
        fail result.diagnostics.to_json unless result.ok?
        player = SD::Registry.new
        schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
        material = SD::MaterialAssets.build(player, schema, SD::Registry::Values.new)
        expected = enabled ? [255, 0, 0] : [0, 255, 0]
        thumbnail = SD::MaterialGraphPreview.render_node(doc, "wet", size: 1)
        Array(Int32).new(3) { |i| thumbnail.pixels[i].to_i }.should eq(expected)
        sample(gl, material).should eq(expected)
        sample(peer, material).should eq(expected)
      end
    end

    def self.sample(renderer, material, mesh = G::Mesh3D::PLANE, *, environment = G::Environment3D.new(Garnet::Color::WHITE), shadow = nil)
      matrix = Garnet::Math::Mat4
      transform = matrix.identity.translate(-1_f32, 1_f32, -2_f32).scale(2_f32, 2_f32, 1_f32)
      draw = G::Draw3D.new(mesh, transform, material: material)
      frame = G::Frame3D.new([draw], matrix.orthographic(2_f32, 2_f32, 0.1_f32, 10_f32),
        G::RenderTarget.new(16, 16), Garnet::Color.new(0_f32, 0_f32, 1_f32), environment: environment, shadow: shadow)
      image = renderer.readback(renderer.render(frame))
      offset = image.row_stride * 8 + 8 * 4
      Array(Int32).new(3) { |i| image.pixels[offset + i].to_i }
    end

    # The left and right billboards sample different flipbook tiles and
    # have distinct ages and colors. Both masks must stay centered.
    def self.check_vfx(gl, peer, effects)
      emitter = Garnet::Particles::EmitterSpec.new("mist", material: "soft", tiles_x: 2)
      inst = Garnet::Particles::EffectSpec.new(emitters: [emitter]).instantiate
      list = inst.emitter_states.first[1]
      {Garnet::Color.new(1, 0, 0, 1), Garnet::Color.new(0, 1, 0, 0.5)}.each_with_index do |color, index|
        position = Garnet::Math::Vec3.new(index - 0.5_f32, 0_f32, -2_f32)
        part = Garnet::Particles::Particle.new(position, Garnet::Math::Vec3.new(0_f32, 0_f32, 0_f32), 1_f32, size: 1_f32, color: color)
        part.age = 0.25_f32 + index * 0.5_f32
        part.frame_index = index
        list << part
      end
      draws = inst.to_draws_3d(materials: effects)
      draws.size.should eq(1)
      projection = Garnet::Math::Mat4.orthographic(2_f32, 1_f32, 0.1_f32, 10_f32)
      frame = G::Frame3D.new(draws, projection, G::RenderTarget.new(32, 16), Garnet::Color::BLACK)
      {gl, peer}.each do |renderer|
        image = renderer.readback(renderer.render(frame))
        offset = image.row_stride * 8
        image.pixels[offset + 8 * 4].to_i.should be_close(174, 2)
        image.pixels[offset + 24 * 4 + 1].to_i.should be_close(29, 2)
      end
    end

    def self.check_particles(gl, peer)
      live = SD::Registry.new
      template = {"template" => JSON::Any.new("soft_particle")}
      preset = SD::MaterialGraphDocumentType.new.create_blank(live, template).as(SD::MaterialGraphDocument)
      soft = SD::MaterialGraphCompiler.compile(preset, id: "particle_preset")
      Garnet::Editor::MaterialBuild.compile(soft, live, ENV["GARNET_HOME"])
      fail soft.diagnostics.to_json unless soft.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(soft, live), player)
      player.data_schema(schema).fields.map(&.key).should_not contain("mgParticleState")
      values = JSON.parse(%({"particle_color":[1,1,1],"softness":1.0})).as_h
      {live, player}.each do |registry|
        effects = Garnet::Scene::MaterialLibrary3D.new
        effects["soft"] = SD::MaterialAssets.build(registry, schema, values)
        check_vfx(gl, peer, effects)
        material = effects.apply(Garnet::Scene::Components::MaterialRef3D.new("soft"), 0, G::Materials3D.fire_particle(age: 0.5))
        material.reads_scene_depth?.should be_true
        material.double_sided?.should be_true
        material.depth_write?.should be_false
        {gl, peer}.each { |renderer| screen_pixels(renderer, material, "particle") }
      end
      doc = SD::MaterialGraphDocument.blank("unlit")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_domain","double_sided":true},
         {"op":"add_node","type":"particle_info","id":"p"},
         {"op":"connect","from":["p","age"],"to":["out","world_offset"]},
         {"op":"connect","from":["p","remaining"],"to":["out","color"]}]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "particle_age")
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      {live, player}.each do |registry|
        library = Garnet::Scene::MaterialLibrary3D.new
        library["life"] = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new)
        ref = Garnet::Scene::Components::MaterialRef3D.new("life")
        {0.5_f32 => 128, 0_f32 => 255}.each do |age, expected|
          native = G::Materials3D.fire_particle(age: age, intensity: 0, seed: 0)
          particle = library.apply(ref, 0, native)
          {gl, peer}.each do |renderer|
            sample(renderer, particle).should eq([expected] * 3)
          end
        end
      end
    end

    def self.check_terrain_preset(gl, peer)
      live = SD::Registry.new
      template = {"template" => JSON::Any.new("terrain_blend")}
      doc = SD::MaterialGraphDocumentType.new.create_blank(live, template).as(SD::MaterialGraphDocument)
      result = SD::MaterialGraphCompiler.compile(doc, id: "terrain_preset")
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      fields = player.data_schema(schema).fields
      fields.find!(&.key.==("layer_roughness")).label.should eq("Roughness · sand, grass, earth, rock")
      fields.map(&.key).should_not contain("mgTerrainState")
      # The preview uses the four-corner blend, even without a terrain.
      values = JSON.parse(%({"double_sided":true,"layer_sand":[1,0,0],"layer_grass":[1,0,0],"layer_earth":[1,0,0],"layer_rock":[1,0,0]})).as_h
      material = SD::MaterialAssets.build(player, schema, values)
      {gl, peer}.each do |renderer|
        sample(renderer, material).should eq([255, 0, 0])
      end
    end

    def self.check_terrain(gl, peer)
      doc = SD::MaterialGraphDocument.blank("terrain_layer")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"set_domain","double_sided":true},
         {"op":"add_node","type":"terrain_splat","id":"paint"},
         {"op":"add_node","type":"terrain_blend","id":"layers",
          "inputs":{"sand":[1,0,0],"grass":[0,1,0],"earth":[0,0,1],"rock":[1,1,0],"values":[0.5,0.5,0.5,0.5]}},
         {"op":"connect","from":["paint","weights"],"to":["layers","weights"]},
         {"op":"connect","from":["layers","rgb"],"to":["out","base_color"]},
         {"op":"connect","from":["layers","value"],"to":["out","height"]}]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "painted_ground")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      world = Garnet::World.new
      world.add_plugin(Garnet::Scene::Terrain3DPlugin.new)
      tile = world.create
      library = Garnet::Scene::MaterialLibrary3D.new
      ref = Garnet::Scene::Components::MaterialRef3D.new("ground")
      # Green and blue cover three quarters. The remaining quarter is
      # rock (yellow), regardless of the splat texture's alpha.
      texture = G::Texture.new(G::Image.new(1, 1, Bytes[0, 128, 64, 255], color_space: G::ColorSpace::Linear))
      tile << Garnet::Scene::Components::Terrain3D.new(columns: 2, rows: 2, splat_texture: texture, cliff_slope: 1_f32)
      world.frame(0.016_f32)
      {live, player}.each do |registry|
        library["ground"] = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new)
        material = library.apply(ref, 0, G::Material3D.new, tile)
        {gl, peer}.each do |renderer|
          rgb = sample(renderer, material)
          rgb.zip([63, 191, 64]).each do |pixel, expected|
            pixel.should be_close(expected, 2), "#{renderer.class} terrain weights got #{rgb}"
          end
        end
      end
    end

    def self.check_volume(gl, peer)
      live = SD::Registry.new
      template = {"template" => JSON::Any.new("fog_volume")}
      graph = SD::MaterialGraphDocumentType.new.create_blank(live, template).as(SD::MaterialGraphDocument)
      result = SD::MaterialGraphCompiler.compile(graph, id: "local_mist")
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      values = JSON.parse(%({"fog_density":0.69314718,"fog_color":[1,0,0]})).as_h
      {live, player}.each do |registry|
        fog = SD::MaterialAssets.build(registry, schema, values)
        {gl, peer}.each do |renderer|
          # Each world unit transmits half of the blue background.
          volume_pixels(renderer, fog, -2_f32, 1_f32, 0.5)
          volume_pixels(renderer, fog, -2_f32, 2_f32, 0.25)
          # The near plane is inside the volume.
          volume_pixels(renderer, fog, -0.1_f32, 2_f32, 0.5)
          volume_pixels(renderer, fog, -0.05_f32, 0.05_f32, 1.0)
        end
      end
      check_volume_map(gl, peer)
    end

    # A density ramp from zero to one has integral 1/2 along the whole
    # ray and 3/8 along the near half. A single sample cannot satisfy both.
    private def self.check_volume_map(gl, peer)
      graph = SD::MaterialGraphDocument.blank("volume")
      graph.apply_json(JSON.parse(<<-JSON).as_a)
        [
          {"op":"set_domain","quality_mode":"low"},
          {"op":"add_node","id":"p","type":"volume_uvw"},
          {"op":"add_node","id":"map","type":"volume_sample","inputs":{"texture":"ramp","columns":2,"rows":1}},
          {"op":"connect","from":["p","out"],"to":["map","uvw"]},
          {"op":"connect","from":["map","r"],"to":["out","density"]},
          {"op":"set_input","node":"out","port":"base_color","value":[0,0,0]},
          {"op":"set_input","node":"out","port":"emission","value":[1,0,0]}
        ]
        JSON
      live = SD::Registry.new
      result = SD::MaterialGraphCompiler.compile(graph, id: "mapped_mist")
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      atlas = G::Texture.new(G::Image.new(2, 1, Bytes[0, 0, 0, 255, 255, 0, 0, 255], color_space: :linear))
      player.material_textures = ->(id : String) { atlas if id == "ramp" }
      fog = SD::MaterialAssets.build(player, schema, SD::Registry::Values.new)
      {gl, peer}.each do |renderer|
        volume_pixels(renderer, fog, -2_f32, 1_f32, Math.exp(-0.5), Math.exp(-0.375))
      end
    end

    private def self.volume_pixels(renderer, material, z, thickness, transmission, partial = nil)
      matrix = Garnet::Math::Mat4
      blue = Garnet::Color.new(0_f32, 0_f32, 1_f32)
      box = matrix.identity.translate(0_f32, 0_f32, z).scale(1_f32, 1_f32, thickness)
      draws = [G::Draw3D.new(G::Mesh3D::UNIT_BOX, box, material: material)]
      if z < -1
        # Opaque geometry cuts off the left half of the fog at its midpoint.
        wall = matrix.identity.translate(-1_f32, 1_f32, z).scale(1_f32, 2_f32, 1_f32)
        draws << G::Draw3D.new(G::Mesh3D::PLANE, wall, material: G::Material3D.new(blue, unlit: true))
      end
      frame = G::Frame3D.new(draws, matrix.orthographic(2_f32, 2_f32, 0.1_f32, 10_f32),
        G::RenderTarget.new(32, 32), blue, environment: G::Environment3D.new(Garnet::Color::WHITE))
      image = renderer.readback(renderer.render(frame))
      left = partial || (z < -1 ? Math.sqrt(transmission) : transmission)
      {4 => 1.0, 12 => left, 20 => transmission}.each do |x, t|
        actual = Array(Int32).new(3) { |i| image.pixels[16 * image.row_stride + x * 4 + i].to_i }
        expected = [(255 * (1 - t)).round.to_i, 0, (255 * t).round.to_i]
        actual.zip(expected).each do |pixel, value|
          pixel.should be_close(value, 2), "#{renderer.class} fog at #{x} z=#{z} thickness=#{thickness} got #{actual} vs #{expected}"
        end
      end
    end

    def self.check_projector(gl, peer)
      registry, schema = baked_registry("decal")
      registry.data_schema(schema).fields.map(&.key).should_not contain("mgDecalProjector")
      shared = SD::MaterialAssets.build(registry, schema, SD::Registry::Values.new)
      # 25% graph opacity at 50% projector strength.
      projected_pixels(gl, peer, shared, [32, 0, 223])

      doc = SD::MaterialGraphDocument.blank("decal")
      doc.apply_json(JSON.parse(<<-JSON).as_a)
        [{"op":"add_node","type":"uv_coords","id":"coords"},
         {"op":"connect","from":["coords","uv"],"to":["out","base_color"]},
         {"op":"expose_parameter","node":"out","port":"opacity","name":"strength","default":0.25}]
        JSON
      result = SD::MaterialGraphCompiler.compile(doc, id: "projected_uv")
      live = SD::Registry.new
      Garnet::Editor::MaterialBuild.compile(result, live, ENV["GARNET_HOME"])
      fail result.diagnostics.to_json unless result.ok?
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(SD::MaterialProgram.dump(result, live), player)
      {live, player}.each do |registry|
        material = SD::MaterialAssets.build(registry, schema, {"strength" => JSON::Any.new(1.0)})
        # Pixel (12, 16) on the 16-pixel projector is at UV (4.5, 8.5) / 16.
        projected_pixels(gl, peer, material, [36, 68, 128])
      end
    end

    private def self.projected_pixels(gl, peer, shared, inside)
      library = Garnet::Scene::MaterialLibrary3D.new
      library["ink"] = shared
      ref = Garnet::Scene::Components::MaterialRef3D.new("ink")
      matrix = Garnet::Math::Mat4
      box = matrix.identity.translate(0_f32, 0_f32, -2_f32)
      material = library.apply_decal(ref, G::Materials3D.projected_decal(box, opacity: 0.5))
      (material.program == shared.program).should be_true
      blue = G::Material3D.new(Garnet::Color.new(0_f32, 0_f32, 1_f32), unlit: true)
      receiver = matrix.identity.translate(-1_f32, 1_f32, -2_f32).scale(1_f32, 2_f32, 1_f32)
      behind = matrix.identity.translate(0_f32, 1_f32, -3_f32).scale(1_f32, 2_f32, 1_f32)
      draws = [G::Draw3D.new(G::Mesh3D::PLANE, receiver, material: blue),
               G::Draw3D.new(G::Mesh3D::PLANE, behind, material: blue),
               G::Draw3D.new(G::Mesh3D::UNIT_BOX, box, material: material)]
      {gl, peer}.each do |renderer|
        frame = G::Frame3D.new(draws, matrix.orthographic(2_f32, 2_f32, 0.1_f32, 10_f32),
          G::RenderTarget.new(32, 32), environment: G::Environment3D.new(Garnet::Color::WHITE))
        image = renderer.readback(renderer.render(frame))
        # Reject the receiver behind the box and the area to its left.
        {12 => inside, 20 => [0, 0, 255], 4 => [0, 0, 255]}.each do |x, expected|
          actual = Array(Int32).new(3) { |i| image.pixels[16 * image.row_stride + x * 4 + i].to_i }
          actual.zip(expected).each do |pixel, value|
            pixel.should be_close(value, 2), "#{renderer.class} projected decal at #{x} got #{actual} vs #{expected}"
          end
        end
      end
    end

    def self.check(gl, peer, domain)
      registry, schema = baked_registry(domain)
      expected = {
        "cutout"   => [0, 0, 255],
        "opaque"   => [255, 0, 0],
        "blend"    => [64, 0, 191],
        "additive" => [64, 0, 255],
      }
      expected.each do |mode, target|
        values = SD::Registry::Values.new
        values["alpha"] = JSON::Any.new(mode) unless mode == "cutout"
        values["tint"] = JSON.parse("[1,1,1,0.25]") if domain == "terrain_layer"
        material = SD::MaterialAssets.build(registry, schema, values)
        rgb = sample(gl, material)
        actual = sample(peer, material)
        {gl.class.name => rgb, peer.class.name => actual}.each do |backend, pixel|
          unless pixel.zip(target).all? { |pair| (pair[0] - pair[1]).abs <= 1 }
            fail "#{backend} #{domain} #{mode} expected #{target}, got #{pixel}"
          end
        end
      end
    end
  end

  describe "Baked material render state" do
    it "checks mesh, sprite and post-chain output on OpenGL and #{PeerRenderer.name}" do
      Garnet::Platform::GLFWHost.open(32, 32, "Material parity", visible: false) do |_host|
        gl = Garnet::OpenGL::Renderer.new
        begin
          peer = PeerRenderer.new
          begin
            MaterialPixelSpec.check_atlas(gl, peer)
            MaterialPixelSpec.check_particles(gl, peer)
            MaterialPixelSpec.check_terrain_preset(gl, peer)
            MaterialPixelSpec.check_terrain(gl, peer)
            MaterialPixelSpec.check_volume(gl, peer)
            MaterialPixelSpec.check_projector(gl, peer)
            %w[scene flip depth both].each { |mode| MaterialPixelSpec.check_screen_inputs(gl, peer, mode) }
            %w[terrain_layer decal surface].each { |domain| MaterialPixelSpec.check_domain_channels(gl, peer, domain) }
            %w[sprite post].each { |domain| MaterialPixelSpec.check_canvas(gl, peer, domain) }
            MaterialPixelSpec.check_sky(gl, peer)
            MaterialPixelSpec.check_fog(gl, peer)
            MaterialPixelSpec.check_fog_mask(gl, peer)
            MaterialPixelSpec.check_sprite_normal(gl, peer)
            MaterialPixelSpec.check_aux(gl, peer)
            MaterialPixelSpec.check_layers(gl, peer)
            MaterialPixelSpec.check_quality(gl, peer)
            MaterialPixelSpec.check_mesh_samplers(gl, peer)
            MaterialPixelSpec.check_switch(gl, peer)
            MaterialPixelSpec.check_output(gl, peer)
            MaterialPixelSpec.check_spaces(gl, peer)
            MaterialPixelSpec.check_occlusion(gl, peer)
            MaterialPixelSpec.check_interpolator(gl, peer)
            MaterialPixelSpec.check_vertex_offset(gl, peer)
            MaterialPixelSpec.check_animated_velocity(gl, peer)
            MaterialPixelSpec.check_precision(gl, peer)
            MaterialPixelSpec.check_custom_lighting(gl, peer)
            MaterialPixelSpec.check_debug_channels(gl, peer)
            MaterialPixelSpec.check_preview_shadows(gl, peer)
            MaterialPixelSpec.check_ramp(gl, peer)
            MaterialPixelSpec.check_deep_preview(gl, peer)
            MaterialPixelSpec.check_noise(gl, peer)
            MaterialPixelSpec.check_function_inputs(gl, peer)
            MaterialPixelSpec.check_extracted_binding(gl, peer)
            MaterialPixelSpec.check_wide_call(gl, peer)
            %w[unlit surface sprite decal post terrain_layer].each { |domain| MaterialPixelSpec.check(gl, peer, domain) }
          ensure
            peer.close
          end
        ensure
          gl.close
        end
      end
    end
  end
{% end %}
