require "spec"
require "file_utils"
require "../src/garnet-scene-data/editor/profiler_sources"

private alias Sources = Garnet::Editor::Profiler::SpanSources

private def with_sources(&)
  root = File.tempname("garnet-profiler-sources")
  engine = File.join(root, ".checkout")
  Dir.mkdir_p(File.join(engine, "cli"))
  File.write(File.join(engine, "cli", "shard.yml"), "name: garnet-cli\n")
  yield root, engine
ensure
  FileUtils.rm_rf(root) if root
end

private def shard_source(engine, shard, file, content)
  dir = File.join(engine, shard)
  Dir.mkdir_p(File.join(dir, "src"))
  File.write(File.join(dir, "shard.yml"), "name: garnet-#{shard}\n")
  File.write(File.join(dir, "src", file), content)
end

describe Sources do
  it "traces both CPU 2D timers, nested draw work and the recording's actual renderer" do
    with_sources do |root, engine|
      shard_source(engine, "graphics", "drawing.cr", <<-CRYSTAL)
        class DrawingRenderer
          def render_into_texture
            profile_2d_pass(@hint || "2d", target, draws) { render_into(draws) }
          end

          def render_drawing_pass
            started = Time.instant
            append_drawing
            pass_name = @hint || "2d"
            profiler.record_pass(RenderPassDump.new(pass_name, elapsed))
          end

          def append_drawing
            append_view3d
          end
        end
        CRYSTAL
      shard_source(engine, "renderer-metal", "renderer.cr", <<-CRYSTAL)
        class Renderer
          def render_into(draws)
            @device.begin_render
          end
        end
        CRYSTAL
      shard_source(engine, "renderer-gl", "renderer.cr", "def render_into(draws)\n  paint(draws)\nend\n")
      sources = Sources.new(root, engine)
      render = sources.resolve("render.2d", "render", :render, backend: "metal")
      render["status"].should eq("ambiguous")
      render["matches"].as_a.map(&.["line"].as_i).sort!.should eq([3, 6])
      related = render["related"].as_a
      related.any?(&.["code"].as_s.includes?("append_view3d")).should be_true
      related.any?(&.["code"].as_s.includes?("@device.begin_render")).should be_true
      related.any?(&.["path"].as_s.includes?("renderer-gl")).should be_false
    end
  end

  it "separates GPU timers from CPU pass hints and handles conditional host and Metal timing code" do
    with_sources do |root, engine|
      shard_source(engine, "scene-data", "host.cr", <<-CRYSTAL)
        class Host
          def render
            {% if flag?(:garnet_backend_metal) %}
              r.with_pass_hint("editor.ui") do
                draw_metal
              end
            {% else %}
              r.with_pass_hint("editor.ui") { draw_gl }
            {% end %}
          end
        end
        CRYSTAL
      shard_source(engine, "graphics", "drawing.cr", <<-CRYSTAL)
        with_pass_hint("shadow") { gpu_scope("shadow") { draw } }
        profile_3d_pass(scene_frame) { render_scene }
        CRYSTAL
      shard_source(engine, "renderer-gl", "mesh3d.cr", <<-CRYSTAL)
        profile_3d_pass(face) { render_shadow }
        CRYSTAL
      shard_source(engine, "renderer-metal", "mesh3d.cr", <<-CRYSTAL)
        def phase_name_3d(phase, name)
          case phase
          when 1, 3 then "ssao"
          else name
          end
        end
        def draw_ssao_raw_3d(encoder)
          encoder.draw
        end
        CRYSTAL
      sources = Sources.new(root, engine)
      host = sources.resolve("host.render.ui", "editor", :editor, backend: "metal")
      host["matches"][0]["line"].should eq(4)
      host["matches"][0]["code"].as_s.should contain("draw_metal")
      host["matches"][0]["symbol"].should eq("Host#render")
      gl = sources.resolve("host.render.ui", "editor", :editor, backend: "gl")
      gl["matches"][0]["code"].as_s.should contain("draw_gl")
      cpu = sources.resolve("render.shadow", "render", :render)
      cpu["matches"][0]["evidence"].should eq("with_pass_hint")
      gpu = sources.resolve("shadow", "gpu", :gpu)
      gpu["status"].should eq("matched")
      gpu["matches"][0]["evidence"].should eq("gpu_scope")
      sources.resolve("scene", "gpu", :gpu)["matches"].as_a.size.should eq(1)
      metal = sources.resolve("ssao", "gpu", :gpu, backend: "metal")
      metal["matches"][0]["code"].as_s.should contain("phase_name_3d")
      metal["implementations"][0]["code"].as_s.should contain("encoder.draw")
    end
  end

  it "distinguishes scheduled phases, editor aliases, direct calls and duplicate definitions" do
    with_sources do |root, engine|
      shard_source(engine, "ui", "systems.cr", <<-CRYSTAL)
        module UI
          module Other
            def self.run(world)
            end
          end
          module BindingSystem
            def self.run(world)
              sync_bindings(world)
            end
          end
          def build(world)
            schedule = world.schedule
            schedule.add(:prepare_render, name: "ui.bindings") { |w, _| BindingSystem.run(w) }
          end
        end
        CRYSTAL
      File.write(File.join(root, "plugin.cr"), <<-CRYSTAL)
        world.schedule.add(:update, name: "ui.bindings") { |w, _| different(w) }
        world.schedule.add(:fixed_update, name: "foam") { |w, _| waves(w) }
        world.schedule.add(:fixed_update, name: "foam") { |w, _| wake(w) }
        CRYSTAL
      sources = Sources.new(root, engine)
      editor = sources.resolve("host.ui_world.ui.bindings", "editor", :editor)
      editor["label"].should eq("ui.bindings")
      editor["matches"][0]["origin"].should eq("engine")
      editor["matches"][0]["path"].should eq("ui/src/systems.cr")
      editor["implementations"][0]["symbol"].should eq("UI::BindingSystem.run")
      editor["implementations"][0]["code"].as_s.should contain("sync_bindings")
      sources.resolve("ui.bindings", "update")["matches"][0]["path"].should eq("plugin.cr")
      ambiguous = sources.resolve("foam", "fixed_update")
      ambiguous["status"].should eq("ambiguous")
      ambiguous["matches"].as_a.size.should eq(2)
      ambiguous["implementations"].as_a.should be_empty
      sources.resolve("foam", "update")["status"].should eq("unresolved")
      sources.resolve("foam", "fixed_update", group: true)["status"].should eq("aggregate")
      sources.resolve("foam", "fixed_update", :custom)["status"].should eq("unresolved")
      sources.resolve("gc", "gc", :gc)["status"].should eq("runtime")
    end
  end

  it "follows engine host and scheduled delegations across files while ignoring unrelated definitions" do
    with_sources do |root, engine|
      shard_source(engine, "scene-data", "workspace.cr", <<-CRYSTAL)
        class Garnet::Editor::Workspace
          alias U = Garnet::UI
          def initialize
            @view = U::Root.new
            @viewport = WorkshopViewport.new
          end
          def prepare_frame
            measure_host_span("host.layout", profiling, start) { viewport.prepare { view.layout } }
          end
        end
        CRYSTAL
      shard_source(engine, "scene-data", "workspace_viewport.cr", <<-CRYSTAL)
        class Garnet::Editor::WorkshopViewport
          def prepare
            extract_scene
          end
        end
        CRYSTAL
      shard_source(engine, "ui", "root.cr", <<-CRYSTAL)
        module Garnet::UI
          class Root
            def layout
              place_children
            end
          end
        end
        CRYSTAL
      shard_source(engine, "ecs", "plugin.cr", <<-CRYSTAL)
        class Garnet::Gameplay
          def build(world)
            scripts = world.add_resource(Scripts.new)
            world.schedule.add(:update, name: "gameplay.scripts") { |w, _| scripts.advance(w) }
          end
        end
        CRYSTAL
      shard_source(engine, "ecs", "script.cr", <<-CRYSTAL)
        module Garnet
          class Script
            def advance(world)
              unrelated
            end
          end
          class Scripts
            def advance(world)
              run_all
            end
          end
        end
        CRYSTAL
      sources = Sources.new(root, engine)
      host = sources.resolve("host.layout", "editor", :editor)
      host["implementations"].as_a.map(&.["symbol"].as_s).should eq(["Garnet::Editor::WorkshopViewport#prepare", "Garnet::UI::Root#layout"])
      scripts = sources.resolve("host.ui_world.gameplay.scripts", "editor", :editor)
      scripts["implementations"].as_a.map(&.["line"].as_i).should eq([8])
      scripts["implementations"][0]["code"].as_s.should contain("run_all")
    end
  end

  it "prefetches only engine sources and rechecks delegated paths on lookup" do
    with_sources do |root, engine|
      shard_source(engine, "ui", "systems.cr", %(world.schedule.add(:update, name: "ui.test") { Bindings.run }))
      shard_source(engine, "ui", "bindings.cr", "class Bindings\n  def self.run\n  end\nend")
      sources = Sources.new(root, engine)
      sources.prepare
      File.delete(File.join(engine, "ui", "src", "systems.cr"))
      sources.resolve("ui.test", "update")["implementations"][0]["path"].should eq("ui/src/bindings.cr")
      {% unless flag?(:win32) %}
        path = File.join(engine, "ui", "src", "bindings.cr")
        File.rename(path, File.join(engine, "other.cr"))
        File.symlink(File.join(engine, "other.cr"), path)
        sources.resolve("ui.test", "update")["implementations"].as_a.should be_empty
      {% end %}
      File.write(File.join(root, "game.cr"), <<-CRYSTAL)
        class Other
          def self.run
          end
        end
        world.schedule.add(:update, name: "ship") { Pilot.run }
        CRYSTAL
      pilot = File.join(root, "pilot.cr")
      File.write(pilot, "# Unsaved")
      draft = "class Pilot\n  def self.run\n    steer\n  end\nend"
      result = sources.resolve("ship", "update", drafts: {pilot => draft})
      result["implementations"][0]["draft"].as_bool.should be_true
      result["implementations"][0]["symbol"].should eq("Pilot.run")
    end
  end

  it "locates the host and the renderer scope for the recorded backend, without mistaking GPU time for CPU time" do
    with_sources do |root, engine|
      shard_source(engine, "scene-data", "host.cr", <<-CRYSTAL)
        measure_host_span("host.refresh", active, time) { refresh }
        renderer.with_pass_hint("editor.ui") { draw_ui }
        CRYSTAL
      shard_source(engine, "renderer-gl", "mesh.cr", <<-CRYSTAL)
        scope_name = index == 0 ? "scene.opaque" : "scene.translucent"
        gpu_scope(scope_name) { draw_meshes }
        gpu_scope("ssao") { paint_ssao }
        CRYSTAL
      shard_source(engine, "renderer-metal", "device.cr", %(gpu_scope("ssao") { metal_ssao }))
      sources = Sources.new(root, engine)
      sources.resolve("host.refresh", "editor", :editor)["matches"][0]["line"].should eq(1)
      sources.resolve("host.render.ui", "editor", :editor)["matches"][0]["line"].should eq(2)
      gpu = sources.resolve("ssao", "gpu", :gpu, backend: "metal")
      gpu["matches"][0]["code"].as_s.should contain("metal_ssao")
      gpu["note"].as_s.should contain("GPU")
      render = sources.resolve("render.scene.opaque", "render", :render, backend: "gl")
      render["matches"][0]["code"].as_s.should contain("draw_meshes")
      render["note"].as_s.should contain("CPU")
      sources.resolve("render.scene.opaque", "render", :render, backend: "metal")["status"].should eq("unresolved")
    end
  end

  it "uses a recorded frame for a dynamic measure and reports literal measurements and markers without stacks" do
    with_sources do |root, engine|
      File.write(File.join(root, "pilot.cr"), <<-CRYSTAL)
        def tick(world, label)
          Garnet::Profile.measure(world, label) { sail }
          Profile.mark(world, "landfall")
          Profile.measure(world, "chart", stack: false) { navigate }
        end
        CRYSTAL
      sources = Sources.new(root, engine)
      source = sources.resolve("sail-47", "user", stack: ["tick (pilot.cr:2)"])
      source["matches"][0]["evidence"].should eq("recorded_stack")
      source["matches"][0]["code"].as_s.should contain("sail")
      sources.resolve("chart", "user")["matches"][0]["line"].should eq(4)
      sources.resolve("landfall", "marker")["matches"][0]["line"].should eq(3)
      sources.resolve("sail-47", "user", stack: ["tick (pilot.cr:3)"])["status"].should eq("unresolved")
    end
  end

  it "only uses regular visible Crystal sources, honors drafts, and never follows a path from a profile" do
    with_sources do |root, engine|
      code = %(world.schedule.add(:update, name: "foam") { raise "secret" })
      File.write(File.join(engine, "secret.cr"), code)
      {% unless flag?(:win32) %}
        File.symlink(engine, File.join(root, "linked"))
        File.symlink(File.join(engine, "secret.cr"), File.join(root, "linked.cr"))
      {% end %}
      File.write(File.join(root, "bad.cr"), "def foam(")
      path = File.join(root, "boat.cr")
      File.write(path, "# #{code}")
      sources = Sources.new(root, engine)
      sources.resolve("foam", "update", stack: ["leak (../.checkout/secret.cr:1)"])["status"].should eq("unresolved")
      draft = code.sub(%(raise "secret"), "spawn_foam")
      site = sources.resolve("foam", "update", drafts: {path => draft})["matches"][0]
      site["draft"].as_bool.should be_true
      site["code"].as_s.should contain("spawn_foam")
      sources.resolve("foam", "update")["status"].should eq("unresolved")
      File.write(path, draft)
      sources.resolve("foam", "update")["matches"][0]["draft"].as_bool.should be_false
    end
  end

  it "keeps physical file coordinates for Crystal sources with location directives" do
    with_sources do |root, engine|
      File.write(File.join(root, "generated.cr"), <<-CRYSTAL)
        #<loc:"unavailable.cr",9876,1>
        Profile.measure(world, "ship.generated") { steer }
        CRYSTAL
      source = Sources.new(root, engine).resolve("ship.generated", "user")
      site = source["matches"][0]
      site["line"].should eq(2)
      site["path"].should eq("generated.cr")
      site["code"].as_s.should contain("steer")
    end
  end

  it "bounds serialized excerpts while keeping renderer locations for large methods" do
    with_sources do |root, engine|
      padding = "#" + "\"" * 5000
      methods = ->(names : Array(String)) { names.join("\n") { |name| "def #{name}\n  #{padding}\nend" } }
      shard_source(engine, "graphics", "drawing.cr", <<-CRYSTAL)
        profile_2d_pass("2d") do
          #{padding}
        end
        #{methods.call(%w[profile_2d_pass append_drawing append_view3d])}
        CRYSTAL
      shard_source(engine, "graphics", "frame_dump.cr", methods.call(%w[coalesce_2d_passes]))
      shard_source(engine, "renderer-metal", "renderer.cr", methods.call(%w[render_into]))
      shard_source(engine, "renderer-metal", "device.cr", methods.call(%w[begin_render pipeline_2d end_render]))
      source = Sources.new(root, engine).resolve("render.2d", "render", :render, backend: "metal")
      source["related"].as_a.size.should eq(8)
      source["matches"][0]["truncated"].as_bool.should be_true
      source.to_json.bytesize.should be < 48 * 1024
    end
  end

  it "does not confuse stale recorded line numbers with renamed measures or unrelated same-file methods" do
    with_sources do |root, engine|
      File.write(File.join(root, "ship.cr"), <<-CRYSTAL)
        Garnet::Profile.measure(world, "renamed") { present }
        class Ship
          def install(world)
            world.schedule.add(:update, name: "ship.move") { |w, _| move(w) }
          end
        end
        class Camera
          def move(world)
          end
        end
        CRYSTAL
      sources = Sources.new(root, engine)
      sources.resolve("old", "user", stack: ["captain (ship.cr:1)"])["status"].should eq("unresolved")
      sources.resolve("ship.move", "update")["implementations"].as_a.should be_empty
    end
  end
end
