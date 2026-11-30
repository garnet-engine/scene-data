require "garnet-content"
require "garnet-ui-glfw"
require "garnet-platform-glfw"
require "garnet-renderer-gl"
require "./project"

alias GameUI = Garnet::UI
alias GameGraphics = Garnet::Graphics

verify = ARGV.delete("--verify")
if project_scene = ARGV.shift?
  main = File.read(project_scene)
  gate = File.read(ARGV.shift? || raise "Pass the reusable gate scene after the project scene")
else
  executable = Process.executable_path || raise "Could not locate the game bundle"
  resources = File.expand_path("../Resources", File.dirname(executable))
  manifest = File.open(File.join(resources, "manifest.json")) { |io| Garnet::Content::Manifest.from_json(io) }
  assets = manifest.resolve(File.join(resources, "assets"), ["example.main"])
  main = assets["example.main"].open(&.gets_to_end)
  gate = assets["example.gate_scene"].open(&.gets_to_end)
end

registry = GateProject.registry(gate)
instance = registry.build(main)
world = Garnet::World.new
world.adopt(instance.root)
view = GameUI::Root.new(instance.root)
router = GameUI::Router.new
begin
  if verify
    GateProject.refresh(world)
    router.present(view.layout(480_f32, 200_f32))
    widths = %w(west east).map do |name|
      target = instance["#{name}/gate"]
      raise "Standalone click did not activate" unless router.activate(instance["#{name}/button"])
      raise "Standalone click did not resolve its gate" unless target[GateProject::GateState].activations == 1
      target[GateProject::Gate].width
    end
    puts "Loaded scene and activated both instance-local actions. Gate widths #{widths.join(", ")}"
  else
    Garnet::Platform::GLFWHost.open(480, 240, "Gate Scene") do |host|
      renderer = Garnet::OpenGL::Renderer.new
      input = GameUI::GLFWInput.new(host.window, router)
      begin
        until host.closed?
          host.poll_events
          width, height = host.framebuffer_size
          w, h = host.window.size
          next unless width > 0 && height > 0 && w > 0 && h > 0
          GateProject.refresh(world)
          frame = view.layout(w.to_f32, h.to_f32)
          drawing = GameGraphics::Drawing.record do |canvas|
            canvas.scale(width.to_f32 / w, height.to_f32 / h)
            canvas.draw(frame.drawing)
          end
          result = renderer.render(drawing, GameGraphics::RenderTarget.new(width, height), samples: 1)
          renderer.present(result, width, height)
          host.swap_buffers
          router.present(frame)
          renderer.collect
        end
      ensure
        input.close
        renderer.close
      end
    end
  end
ensure
  router.close
  view.close
end
