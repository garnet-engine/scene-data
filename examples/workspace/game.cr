require "garnet-ui-glfw"
require "garnet-platform-glfw"
require "garnet-renderer-gl"
require "garnet-text-harfbuzz"
require "garnet-scene-data/inspector"
require "harfbuzz/testing"
require "./project"

# The Signal Workshop player. Workshop's Play builds this with `garnet build`
# and starts it with the project launch contract (see
# `Garnet::Editor::BuildJob`); `garnet run` starts it on the saved startup scene.
alias G = Garnet::Graphics
alias U = Garnet::UI
alias Scene = Garnet::Scene
alias Transform3D = Garnet::Scene::Components::Transform3D

begin
  font = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  family = Garnet::Text::FontFamily.new([font.as(Garnet::Text::Font)])
  project = ENV["GARNET_PROJECT"]? || __DIR__
  registry, database = WorkshopProject.open(family, File.join(project, "scenes"))
  id = ENV["GARNET_SCENE"]? || "workshop.main"
  source = File.read(ENV["GARNET_SCENE_SOURCE"]? || database.source(id).path)
  document = Garnet::SceneData::Document.new(registry, source)
  world = Garnet::World.new
  root = document.preview.root
  world.adopt(root)
  if socket = ENV["GARNET_INSPECTOR"]?
    world.add_plugin(Garnet::Inspector.new(registry: registry, document: document, unix: socket))
  end
  if restore = ENV["GARNET_RESTORE"]?
    skipped = registry.restore(world, JSON.parse(File.read(restore)))
    STDERR.puts "Restored player state (skipped #{skipped.join(", ")})" unless skipped.empty?
  end
  hud = nil.as(U::Root?)
  hud_node = nil.as(Garnet::Entity?)
  fallback = Garnet::Entity.new.tap do |entity|
    entity << Scene::Components::Camera3D.orthographic(4_f32)
    entity << Transform3D.new(Garnet::Math::Mat4.identity.translate(0_f32, 2_f32, 8_f32))
    world.adopt(entity)
  end
  smoke = ENV["GARNET_GAME_SMOKE"]? == "1"
  router = U::Router.new
  scene = Scene.new
  hidden = smoke || ENV["GARNET_GAME_HIDDEN"]? == "1"
  Garnet::Platform::GLFWHost.open(960, 640, "Signal Workshop", visible: !hidden) do |host|
    renderer = Garnet::OpenGL::Renderer.new
    input = U::GLFWInput.new(host.window, router)
    frames = 0
    clock = Time.instant
    begin
      until host.closed?
        host.poll_events
        w, h = host.window.size
        width, height = host.framebuffer_size
        next if w <= 0 || h <= 0 || width <= 0 || height <= 0
        now = Time.instant
        # The inspector applies editor edits at the end of this frame.
        world.frame((now - clock).total_seconds.to_f32.clamp(0_f32, 0.05_f32))
        clock = now
        # A structural edit to a detached preview replaces its root.
        unless document.preview.root.same?(root)
          root.kill! if root.world
          root = document.preview.root
          world.adopt(root) unless root.world
        end
        instance = document.preview
        if (node = instance["hud"]?) != hud_node
          hud.try &.close
          hud_node = node
          hud = node.try { |entity| U::Root.new(entity) }
        end
        camera = instance["camera"]? || fallback
        frame = hud.try(&.layout(w.to_f32, h.to_f32))
        target = G::RenderTarget.new(width, height)
        view = scene.extract_3d(instance.root, camera, target, Garnet::Color.new(0.04_f32, 0.06_f32, 0.09_f32, 1_f32))
        renderer.with_frame_targets do
          drawing = G::Drawing.record do |canvas|
            canvas.draw_view(view, Garnet::Math::Rect.new(0_f32, 0_f32, width.to_f32, height.to_f32))
            if frame
              canvas.scale(width.to_f32 / w, height.to_f32 / h)
              canvas.draw(frame.drawing)
            end
          end
          image = renderer.render(drawing, target, samples: 1)
          renderer.present(image, width, height)
        end
        host.swap_buffers
        input.present(frame) if frame
        renderer.collect
        if smoke
          frames += 1
          if frames == 1 && (rotor = instance["rotor"]?) && (button = instance["spin"]?)
            before = rotor[Transform3D].matrix
            raise "Game action did not turn the rotor" unless router.activate(button) && rotor[Transform3D].matrix != before
          end
          break if frames == 3
        end
      end
    ensure
      input.close
      renderer.close
    end
  end
  if smoke
    name = JSON.parse(source)["root"]["name"]?.try(&.as_s?) || id
    puts "Player loaded #{id} (#{name}) and presented three frames"
  end
ensure
  router.try &.close
  hud.try &.close
  world.try &.close
end
