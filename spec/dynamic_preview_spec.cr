require "spec"
require "file_utils"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/standard_3d"
require "../src/garnet-scene-data/editor/workspace"

private def preview_checkout_root : String
  File.expand_path("../..", __DIR__)
end

private def preview_font : Garnet::Text::FontFamily
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
end

private def preview_runner_binary : String
  bin = Garnet::Editor::DynamicPreviewBridge.ensure_runner_binary(preview_checkout_root, release: true) { |_, _| }
  bin || fail("Expected garnet-preview-runner binary")
end

private def preview_wait_until(timeout : Time::Span = 12.seconds, & : -> Bool) : Bool
  deadline = Time.instant + timeout
  until Time.instant >= deadline
    return true if yield
    sleep 15.milliseconds
  end
  false
end

private def make_playable_project(name : String, scene_json : String) : String
  dir = File.join(Dir.tempdir, "garnet_dyn_preview_#{name}_#{Process.pid}_#{Random.rand(100_000)}")
  Dir.mkdir_p(File.join(dir, "assets", "scenes"))
  Dir.mkdir_p(File.join(dir, "src", "components"))
  Dir.mkdir_p(File.join(dir, "src", "plugins"))
  File.write(File.join(dir, "garnet.project.json"), {
    "schema"  => 1,
    "name"    => "Playable#{name}",
    "app_id"  => "org.example.playable#{name.downcase}",
    "assets"  => {"roots" => ["assets"]},
    "scenes"  => {"start" => "main"},
    "targets" => {"desktop" => {"backend" => "gl"}},
  }.to_json)
  File.write(File.join(dir, "assets", "scenes", "main.scene.json"), scene_json)
  File.write(File.join(dir, "assets", "scenes", "main.scene.json.garnet.json"), {
    "version" => 1,
    "guid"    => "00000000-0000-4000-8000-000000000001",
    "kind"    => "scene",
    "id"      => "main",
  }.to_json)
  dir
end

private def open_playable_workspace(dir : String) : Garnet::Editor::Workspace
  ENV["GARNET_CHECKOUT"] = preview_checkout_root
  project = Garnet::Editor::Project.open(dir)
  session = Garnet::Editor::ProjectSession.new(project, ->(_proj : Garnet::Editor::Project) do
    reg = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(reg)
    Garnet::SceneData::Standard2D.register(reg)
    reg
  end)
  ws = Garnet::Editor::Workspace.new(
    session.active.document.to_json,
    preview_font,
    File.join(dir, "out.scene.json"),
    project_session: session,
  )
  ws.frame(1260_f32, 820_f32)
  ws
end

describe "Playable Editor Preview with live dynamic plugins" do
  it "runs dynamic gameplay plugins with keyboard/mouse input, mutates components & transforms, spawns entities, keeps runtime values, toggles systems, hot-swaps live (Tier 1 & Tier 2), survives errors, and exits cleanly" do
    # Ensure both the component loader and preview runner binaries exist.
    preview_runner_binary
    Garnet::Editor::DynamicComponentWatcher.ensure_loader_binary(preview_checkout_root, release: false) { |_, _| }.should_not be_nil

    scene_json = <<-JSON
      {
        "version": 1,
        "root": {
          "id": "world",
          "children": [
            {
              "id": "hero",
              "components": [
                {"type": "garnet.transform3d", "version": 1, "values": {"x": 0.0, "y": 0.0, "z": 0.0}},
                {"type": "game.health", "version": 1, "values": {"hp": 50.0, "max_hp": 100.0}}
              ]
            }
          ]
        }
      }
      JSON

    dir = make_playable_project("FullLoop", scene_json)
    health_path = File.join(dir, "src", "components", "health.cr")
    plugin_path = File.join(dir, "src", "plugins", "player_control.cr")

    File.write(health_path, <<-CR)
      @[Garnet::Reflect::Type(id: "game.health")]
      struct Health < Garnet::Component
        include Garnet::Reflect::Object
        @[Garnet::Reflect::Field(min: 0, max: 500)]
        getter hp : Float32 = 50_f32
        @[Garnet::Reflect::Field(min: 1, max: 500)]
        getter max_hp : Float32 = 100_f32
        def initialize(@hp = 50_f32, @max_hp = 100_f32); end
      end
      CR

    File.write(plugin_path, <<-CR)
      class PlayerControlPlugin
        include Garnet::Plugin

        def build(world : Garnet::World) : Nil
          world.schedule.add(:update, name: "game.move") do |w, dt|
            devices = w.resource?(Garnet::Input::Devices)
            next unless devices
            kb = devices.keyboard
            mouse = devices.mouse

            if kb.pressed?(Garnet::Input::Key::Escape)
              w.exit
              next
            end

            w.query(Garnet::Mut(Garnet::Scene::Components::Transform3D), Garnet::Mut(Health)) do |e, xf, h|
              if kb.held?(Garnet::Input::Key::D)
                p = xf.position
                xf.position = Garnet::Math::Vec3.new(p.x + 6.0_f32 * dt, p.y, p.z)
              end
              if mouse.pressed?(Garnet::Input::MouseButton::Left)
                h.hp = (h.hp + 5.0_f32).clamp(0_f32, h.max_hp)
              end
              if kb.pressed?(Garnet::Input::Key::F)
                e << Garnet::Scene::Components::FloatingPopup.new(text: "BOOM")
              end
              if kb.pressed?(Garnet::Input::Key::Space)
                shot = w.spawn
                shot << Garnet::Name.new("spark_shot")
                shot << Garnet::Scene::Components::Transform3D.new(position: xf.position)
              end
            end
          end

          world.schedule.add(:update, name: "game.regen") do |w, dt|
            w.query(Garnet::Mut(Health)) do |_, h|
              h.hp = (h.hp + 10.0_f32 * dt).clamp(0_f32, h.max_hp)
            end
          end
        end
      end
      CR

    ws = open_playable_workspace(dir)
    begin
      # Wait for dynamic component watcher to register `game.health` so `hero`
      # gets its DynamicComponents hydrated on Play.
      preview_wait_until do
        ws.frame(1260_f32, 820_f32)
        ws.registry.dynamic?("game.health")
      end.should be_true

      # Start Preview!
      ws.play
      ws.frame(1260_f32, 820_f32)
      game = ws.viewport.game || fail("Expected Preview game instance")
      hero = game["hero"]

      # Verify dynamic systems are exposed in preview_state and Runtime dock
      state = ws.preview_state
      dyn_names = state["systems"].as_a.select { |sys| sys["dynamic"]?.try(&.as_bool?) == true }.map(&.["name"].as_s)
      dyn_names.should contain("game.move")
      dyn_names.should contain("game.regen")

      ws.docks.select(:runtime)
      rt_frame = ws.frame(1260_f32, 820_f32)
      rt_frame.find(test_id: "runtime-system:game.move").size.should eq 1
      rt_frame.find(test_id: "runtime-entity:hero").size.should eq 1

      # 1. Hold Key::D and advance 10 frames (16ms each -> 0.16s * 6.0 = 0.96m)
      #    and click MouseButton::Left on frame 1 (+5.0 hp) + press Key::F (popup) + Key::Space (spawn)
      devices = ws.viewport.game_input_devices || fail("Expected Preview input devices")
      ws.viewport.forward_key(Garnet::Input::Key::D, Garnet::Input::Transition::Press, Garnet::Input::Modifiers::None)
      ws.viewport.forward_key(Garnet::Input::Key::F, Garnet::Input::Transition::Press, Garnet::Input::Modifiers::None)
      ws.viewport.forward_key(Garnet::Input::Key::Space, Garnet::Input::Transition::Press, Garnet::Input::Modifiers::None)
      devices.mouse_move(100_f32, 100_f32)
      devices.mouse_button(Garnet::Input::MouseButton::Left, Garnet::Input::Transition::Press)

      t_step0 = Time.instant
      ws.frame(1260_f32, 820_f32, delta: 16.milliseconds)
      ws.viewport.forward_key(Garnet::Input::Key::F, Garnet::Input::Transition::Release, Garnet::Input::Modifiers::None)
      ws.viewport.forward_key(Garnet::Input::Key::Space, Garnet::Input::Transition::Release, Garnet::Input::Modifiers::None)
      devices.mouse_button(Garnet::Input::MouseButton::Left, Garnet::Input::Transition::Release)

      9.times do
        ws.frame(1260_f32, 820_f32, delta: 16.milliseconds)
      end
      avg_frame_ms = (Time.instant - t_step0).total_milliseconds / 10.0

      pos1 = hero[Garnet::Scene::Components::Transform3D].position
      pos1.x.should be_close(0.96_f32, 0.05_f32)

      hero_hp = -> : Float64 do
        entry = hero[Garnet::SceneData::DynamicComponents].get?("game.health") || fail("Expected game.health component")
        entry["hp"].as_f
      end

      hp1 = hero_hp.call
      # 50 + 5 (click) + 10 * 0.16 (regen) = 56.6
      hp1.should be_close(56.6, 0.3)

      # Popup was bridged to host hero entity
      hero[Garnet::Scene::Components::FloatingPopup]?.try(&.text).should eq "BOOM"

      # Dynamic spawned entity ("spark_shot") was bridged to host world
      world = game.root.world || fail("Expected Preview world")
      spawned_names = [] of String
      world.query(Garnet::Name) { |_, name_comp| spawned_names << name_comp.value }
      spawned_names.should contain("spark_shot")

      # 2. Keep Runtime Values copies live dynamic & transform values back to authored document
      ws.select_node("hero")
      kept = ws.keep_runtime_values("hero")
      kept.should be >= 2
      kept_hp = ws.document.property?("hero", "game.health", "hp") || fail("Expected kept hp property")
      kept_hp.as_f.should be_close(hp1, 0.05)
      ws.document.undo

      # 3. Toggle dynamic system off via Runtime dock API (`set_preview_system`)
      ws.set_preview_system("game.regen", false)
      hp_paused = hero_hp.call
      5.times { ws.frame(1260_f32, 820_f32, delta: 16.milliseconds) }
      hp_after_pause = hero_hp.call
      hp_after_pause.should be_close(hp_paused, 0.001)
      ws.set_preview_system("game.regen", true)

      # 4. Live Inspector edit while Preview is running propagates into running daemon
      ws.document.apply(Garnet::SceneData::Operation.set("hero", "game.health", "hp", JSON::Any.new(20.0)))
      ws.frame(1260_f32, 820_f32, delta: 16.milliseconds)
      hp_edited = hero_hp.call
      hp_edited.should be_close(20.16, 0.2)

      # 5. TIER 1 LIVE HOT-SWAP while Preview is running (no restart, state preserved!)
      x_before_swap = hero[Garnet::Scene::Components::Transform3D].position.x
      t_swap0 = Time.instant
      File.write(plugin_path, <<-CR)
        class PlayerControlPlugin
          include Garnet::Plugin

          def build(world : Garnet::World) : Nil
            world.schedule.add(:update, name: "game.move") do |w, dt|
              devices = w.resource?(Garnet::Input::Devices)
              next unless devices
              kb = devices.keyboard
              if kb.pressed?(Garnet::Input::Key::Escape)
                w.exit
                next
              end
              w.query(Garnet::Mut(Garnet::Scene::Components::Transform3D)) do |_, xf|
                if kb.held?(Garnet::Input::Key::D)
                  p = xf.position
                  xf.position = Garnet::Math::Vec3.new(p.x + 60.0_f32 * dt, p.y, p.z)
                end
              end
            end

            world.schedule.add(:update, name: "game.regen") do |w, dt|
              w.query(Garnet::Mut(Health)) do |_, h|
                h.hp = (h.hp + 100.0_f32 * dt).clamp(0_f32, h.max_hp)
              end
            end
          end
        end
        CR

      # Wait for the live hot-swap log and verify hero accelerates to 60 m/s seamlessly
      # from its current position without restarting Preview!
      swapped_ok = preview_wait_until do
        ws.frame(1260_f32, 820_f32, delta: 16.milliseconds)
        ws.console_messages.any?(&.includes?("Plugins hot-swapped (tier 1,"))
      end
      swap_ms = (Time.instant - t_swap0).total_milliseconds
      swapped_ok.should be_true
      ws.viewport.game.should be(game) # Same Preview instance — zero restart!

      x_after_swap_start = hero[Garnet::Scene::Components::Transform3D].position.x
      x_after_swap_start.should be >= x_before_swap
      ws.frame(1260_f32, 820_f32, delta: 16.milliseconds)
      dx_fast = hero[Garnet::Scene::Components::Transform3D].position.x - x_after_swap_start
      # 60.0 * 0.016 = 0.96 m in a single frame (vs 0.096 m before)
      dx_fast.should be_close(0.96_f32, 0.08_f32)

      # 6. Error resilience while running: broken edit logs error, previous plugin keeps running,
      #    then fixing the edit restores hot-swap cleanly.
      File.write(plugin_path, "class PlayerControlPlugin\n  def broken(\n")
      preview_wait_until do
        ws.frame(1260_f32, 820_f32, delta: 16.milliseconds)
        ws.console_messages.any?(&.includes?("Plugin reload error:"))
      end.should be_true
      ws.viewport.game.should be(game) # Preview stayed alive!

      # Fix the plugin AND add a second plugin file (Tier 2 standby swap with live state preservation!)
      File.write(plugin_path, <<-CR)
        class PlayerControlPlugin
          include Garnet::Plugin
          def build(world : Garnet::World) : Nil
            world.schedule.add(:update, name: "game.move") do |w, dt|
              devices = w.resource?(Garnet::Input::Devices)
              next unless devices
              if devices.keyboard.pressed?(Garnet::Input::Key::Escape)
                w.exit
                next
              end
            end
          end
        end
        CR
      File.write(File.join(dir, "src", "plugins", "gravity_plugin.cr"), <<-CR)
        class GravityPlugin
          include Garnet::Plugin
          def build(world : Garnet::World) : Nil
            world.schedule.add(:update, name: "game.float_up") do |w, dt|
              w.query(Garnet::Mut(Garnet::Scene::Components::Transform3D)) do |_, xf|
                p = xf.position
                xf.position = Garnet::Math::Vec3.new(p.x, p.y + 10.0_f32 * dt, p.z)
              end
            end
          end
        end
        CR

      x_before_tier2 = hero[Garnet::Scene::Components::Transform3D].position.x
      preview_wait_until do
        ws.frame(1260_f32, 820_f32, delta: 16.milliseconds)
        ws.preview_state["systems"].as_a.any? { |sys| sys["name"].as_s == "game.float_up" }
      end.should be_true
      # Live X position was preserved (not reset to 0) across the Tier 2 standby swap,
      # stays stable now that `game.move` no longer translates X, and Y now rises!
      x_after_tier2 = hero[Garnet::Scene::Components::Transform3D].position.x
      x_after_tier2.should be >= x_before_tier2
      y_before = hero[Garnet::Scene::Components::Transform3D].position.y
      5.times { ws.frame(1260_f32, 820_f32, delta: 16.milliseconds) }
      hero[Garnet::Scene::Components::Transform3D].position.x.should be_close(x_after_tier2, 0.001_f32)
      (hero[Garnet::Scene::Components::Transform3D].position.y - y_before).should be > 0.5_f32

      # 7. Game calling `w.exit` on Key::Escape cleanly stops Preview!
      ws.viewport.forward_key(Garnet::Input::Key::D, Garnet::Input::Transition::Release, Garnet::Input::Modifiers::None)
      ws.viewport.forward_key(Garnet::Input::Key::Escape, Garnet::Input::Transition::Press, Garnet::Input::Modifiers::None)
      ws.frame(1260_f32, 820_f32, delta: 16.milliseconds)
      ws.viewport.game.should be_nil

      puts "  [dynamic_preview_spec] avg_workspace_frame=#{avg_frame_ms.round(2)} ms, live_tier1_hotswap=#{swap_ms.round(1)} ms"
    ensure
      ws.close
      FileUtils.rm_rf(dir)
    end
  end

  it "stays lazy with zero runner process when a project has no dynamic plugins and cleans up cleanly on close" do
    scene_json = %({"version":1,"root":{"id":"world"}})
    dir = make_playable_project("NoPlugins", scene_json)
    ws = open_playable_workspace(dir)
    begin
      ws.play
      ws.frame(1260_f32, 820_f32, delta: 16.milliseconds)
      ws.viewport.game.should_not be_nil
      state = ws.preview_state
      state["systems"].as_a.any? { |sys| sys["dynamic"]?.try(&.as_bool?) == true }.should be_false
      ws.stop
      ws.viewport.game.should be_nil
    ensure
      ws.close
      FileUtils.rm_rf(dir)
    end
  end
end
