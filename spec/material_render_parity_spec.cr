# Requires a macOS session with OpenGL and Metal plus a built shader tool.
{% if flag?(:material_gpu) && flag?(:darwin) %}
  require "spec"
  require "garnet-renderer-metal"
  require "garnet-renderer-gl"
  require "garnet-platform-glfw"
  require "../src/garnet-scene-data/standard_3d"
  require "../src/garnet-scene-data/editor/material_view"

  private module MaterialPixelSpec
    alias G = Garnet::Graphics
    alias SD = Garnet::SceneData

    # Each graph outputs red on a white ambient mesh. Terrain has no
    # alpha port, so exercise instance tint alpha on that domain instead.
    def self.baked_registry(domain)
      doc = SD::MaterialGraphDocument.blank(domain)
      port = domain.in?("sprite", "post", "unlit") ? "color" : "base_color"
      red = domain == "terrain_layer" ? 2.0 / 3.0 : 1.0
      ops = JSON.parse(<<-JSON).as_a
        [
          {"op":"set_domain","blend":"cutout","double_sided":true},
          {"op":"set_input","node":"out","port":"#{port}","value":[#{red},0.0,0.0]}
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
      program, defaults = live.material_programs[SD::MaterialAssets::PREFIX + result.id]
      packed = SD::MaterialProgram.dump(result, program, defaults)
      player = SD::Registry.new
      schema = SD::MaterialProgram.load(packed, player)
      {player, schema}
    end

    def self.sample(renderer, material)
      matrix = Garnet::Math::Mat4
      transform = matrix.identity.translate(-1_f32, 1_f32, -2_f32).scale(2_f32, 2_f32, 1_f32)
      draw = G::Draw3D.new(G::Mesh3D::PLANE, transform, material: material)
      frame = G::Frame3D.new([draw], matrix.orthographic(2_f32, 2_f32, 0.1_f32, 10_f32),
        G::RenderTarget.new(16, 16), Garnet::Color.new(0_f32, 0_f32, 1_f32), environment: G::Environment3D.new(Garnet::Color::WHITE))
      image = renderer.readback(renderer.render(frame))
      offset = image.row_stride * 8 + 8 * 4
      Array(Int32).new(3) { |i| image.pixels[offset + i].to_i }
    end

    def self.check(gl, metal, domain)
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
        actual = sample(metal, material)
        {"OpenGL" => rgb, "Metal" => actual}.each do |backend, pixel|
          unless pixel.zip(target).all? { |pair| (pair[0] - pair[1]).abs <= 1 }
            fail "#{backend} #{domain} #{mode} expected #{target}, got #{pixel}"
          end
        end
      end
    end
  end

  describe "Baked material render state" do
    it "draws each graph as a mesh with cutout, opaque, blend and additive on OpenGL and Metal" do
      Garnet::Platform::GLFWHost.open(32, 32, "Material parity", visible: false) do |_host|
        gl = Garnet::OpenGL::Renderer.new
        begin
          metal = Garnet::Metal::Renderer.new
          begin
            %w[unlit surface sprite decal post terrain_layer].each { |domain| MaterialPixelSpec.check(gl, metal, domain) }
          ensure
            metal.close
          end
        ensure
          gl.close
        end
      end
    end
  end
{% end %}
