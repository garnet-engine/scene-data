{% skip_file unless flag?(:darwin) && (flag?(:garnet_backend_metal) || flag?(:garnet_metal)) %}

require "spec"
require "../src/garnet-scene-data/editor/host"

private def solid_drawing(width : Int32, height : Int32, color : Garnet::Color) : Garnet::Graphics::Drawing
  Garnet::Graphics::Drawing.record do |canvas|
    canvas.scale(width.to_f32, height.to_f32)
    canvas.draw_mesh(
      Garnet::Graphics::Drawing.quad,
      Garnet::Graphics::Material.new(Garnet::Graphics::TextureRegion.new(Garnet::Graphics::Drawing.white), tint: color),
    )
  end
end

describe Garnet::Editor::MetalLayerPresenter do
  it "presents via Garnet::Metal::Renderer through Host.open_window" do
    options = Garnet::Platform::WindowOptions.new(
      width: 128, height: 96, title: "Metal Surface Spec", visible: false,
      graphics_api: Garnet::Platform::GraphicsAPI::Metal,
    )
    Garnet::Editor::Host.open_window(options) do |window|
      fb_w, fb_h = window.framebuffer_size
      scale = window.content_scale[0].to_f64
      fb_w.should be > 0
      fb_h.should be > 0

      window.sync_metal_layer(fb_w, fb_h, scale)
      window.sync_metal_layer(fb_w, fb_h, scale)

      presenter = Garnet::Editor::MetalLayerPresenter.new(window.native_handles.metal_layer)
      renderer = Garnet::Metal::Renderer.new
      begin
        drawing = solid_drawing(fb_w, fb_h, Garnet::Color.new(0.8_f32, 0.2_f32, 0.1_f32, 1.0_f32))
        image = renderer.with_frame_targets do
          tex = renderer.render(drawing, Garnet::Graphics::RenderTarget.new(fb_w, fb_h), samples: 1)
          presenter.present(renderer, tex)
          renderer.readback(tex)
        end
        image.width.should eq fb_w
        image.height.should eq fb_h
        center = ((fb_h // 2) * fb_w + (fb_w // 2)) * 4
        image.bytes[center].should be > 150_u8
        image.bytes[center + 2].should be < 80_u8
      ensure
        renderer.close
      end
    end
  end

  it "drives Metal rendering and capture through Host::RenderThread" do
    options = Garnet::Platform::WindowOptions.new(
      width: 128, height: 96, title: "Metal RenderThread Spec", visible: false,
      graphics_api: Garnet::Platform::GraphicsAPI::Metal,
    )
    Garnet::Editor::Host.open_window(options) do |window|
      fb_w, fb_h = window.framebuffer_size
      window.sync_metal_layer(fb_w, fb_h, window.content_scale[0].to_f64)

      thread = Garnet::Editor::Host::RenderThread.new(window)
      begin
        thread.gpu_timings.should_not be_nil
        thread.frame_profiler.should_not be_nil

        scene_drawing = solid_drawing(64, 64, Garnet::Color.new(0.1_f32, 0.7_f32, 0.2_f32, 1.0_f32))
        ui_drawing = solid_drawing(fb_w, fb_h, Garnet::Color.new(0.2_f32, 0.3_f32, 0.9_f32, 1.0_f32))

        thread.request_capture
        thread.submit(ui_drawing, fb_w, fb_h, Garnet::Editor::Host::ViewportJob.new(scene_drawing, 64, 64))

        captured : Garnet::Graphics::Image? = nil
        deadline = Time.instant + 10.seconds
        while captured.nil? && Time.instant < deadline
          window.poll_events
          captured = thread.take_capture
          sleep 5.milliseconds if captured.nil?
        end

        image = captured.should_not be_nil
        image.width.should eq fb_w
        image.height.should eq fb_h
        center = ((fb_h // 2) * fb_w + (fb_w // 2)) * 4
        image.bytes[center + 2].should be > 180_u8
        image.bytes[center].should be < 100_u8

        tex, _ = thread.latest_scene_tex(true)
        tex.should_not be_nil
        thread.scene_jobs_rendered.should eq 1_u64
        thread.frames_rendered.should be >= 1_u64
      ensure
        thread.stop
      end
    end
  end
end
