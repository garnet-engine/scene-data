require "spec"
require "file_utils"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/editor/workspace"

# Exercise the real child termination path on both Windows and POSIX.
class Garnet::Editor::DynamicComponentClient
  # Force the handoff. Without this join a fast test may start a fresh
  # worker on the caller while the standby is still booting.
  def prepare_standby_for_spec : Int64
    warm_standby_async
    thread = @standby_lock.synchronize { @standby_thread } || raise "Standby did not start"
    thread.join
    worker = @standby_lock.synchronize { @standby } || raise "Standby did not become ready"
    worker.process.pid
  end

  def crash_loader_for_spec : Nil
    worker = @active || raise "No active loader to terminate"
    worker.process.terminate(graceful: false)
  end
end

private def stress_checkout_root : String
  File.expand_path("../..", __DIR__)
end

private def stress_loader_binary : String
  bin = Garnet::Editor::DynamicComponentWatcher.ensure_loader_binary(stress_checkout_root, release: false) { |_, _| }
  bin || fail "Could not build the dynamic component loader"
end

private def stress_font : Garnet::Text::FontFamily
  face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
end

private def make_temp_project(name : String, scene_json : String, *, create_components_dir : Bool = true) : String
  dir = File.join(Dir.tempdir, "garnet_sync_stress_#{name}_#{Process.pid}_#{Random.rand(100_000)}")
  Dir.mkdir_p(File.join(dir, "assets", "scenes"))
  Dir.mkdir_p(File.join(dir, "src", "components")) if create_components_dir
  File.write(File.join(dir, "garnet.project.json"), {
    "schema"  => 1,
    "name"    => "Stress#{name}",
    "app_id"  => "org.example.stress#{name.downcase}",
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

private def wait_until(timeout : Time::Span = 10.seconds, & : -> Bool) : Bool
  deadline = Time.instant + timeout
  until Time.instant >= deadline
    return true if yield
    sleep 10.milliseconds
  end
  false
end

describe "Dynamic component synchronization stress & resilience" do
  it "handles atomic rename saves, truncate-before-write, same-size/same-second edits, no-op touches, rapid bursts, and file moves" do
    loader = stress_loader_binary
    dir = make_temp_project("FsPatterns", %({"version":1,"root":{"id":"root"}}))
    comp_dir = File.join(dir, "src", "components")
    health_path = File.join(comp_dir, "health.cr")

    begin
      File.write(health_path, <<-CR)
        @[Garnet::Reflect::Type(id: "game.health")]
        struct Health < Garnet::Component
          include Garnet::Reflect::Object
          @[Garnet::Reflect::Field(min: 0, max: 100)]
          getter hp : Float32 = 100_f32
          def initialize(@hp = 100_f32); end
        end
        CR

      project = Garnet::Editor::Project.open(dir)
      cpath = Garnet::Editor::DynamicComponentWatcher.build_crystal_path(dir, stress_checkout_root)
      watcher = Garnet::Editor::DynamicComponentWatcher.new(project, loader_path: loader, crystal_path: cpath, release_build: false)
      wake_count = Atomic(Int32).new(0)
      watcher.on_wake = -> { wake_count.add(1); nil }
      watcher.start

      begin
        reg = Garnet::SceneData::Registry.new
        reg.lenient_dynamic = true
        update_count = 0

        drain = -> do
          watcher.poll do |update|
            update_count += 1
            reg.sync_dynamic_schemas(update.types) if update.full_sync
          end
        end

        wait_until { drain.call; reg.dynamic?("game.health") }.should be_true
        wake_count.get.should be > 0

        # 1. Same-size + same-second edit (`max: 100` -> `max: 200`, identical byte length!)
        File.write(health_path, <<-CR)
          @[Garnet::Reflect::Type(id: "game.health")]
          struct Health < Garnet::Component
            include Garnet::Reflect::Object
            @[Garnet::Reflect::Field(min: 0, max: 200)]
            getter hp : Float32 = 100_f32
            def initialize(@hp = 100_f32); end
          end
          CR
        wait_until { drain.call; reg.schema("game.health").field?("hp").try(&.maximum) == 200.0 }.should be_true

        # 2. No-op mtime touch with identical content must NOT trigger a reload
        before_updates = update_count
        now = Time.utc + 2.seconds
        File.utime(now, now, health_path)
        sleep 150.milliseconds
        drain.call
        update_count.should eq before_updates

        # 3. Atomic editor save (write temp file + File.rename)
        tmp_path = File.join(comp_dir, ".health.cr.tmp")
        File.write(tmp_path, <<-CR)
          @[Garnet::Reflect::Type(id: "game.health")]
          struct Health < Garnet::Component
            include Garnet::Reflect::Object
            @[Garnet::Reflect::Field(min: 0, max: 350)]
            getter hp : Float32 = 100_f32
            def initialize(@hp = 100_f32); end
          end
          CR
        File.rename(tmp_path, health_path)
        wait_until { drain.call; reg.schema("game.health").field?("hp").try(&.maximum) == 350.0 }.should be_true

        # 4. Truncate-before-write (0 bytes followed 15ms later by valid code)
        File.write(health_path, "")
        sleep 15.milliseconds
        File.write(health_path, <<-CR)
          @[Garnet::Reflect::Type(id: "game.health")]
          struct Health < Garnet::Component
            include Garnet::Reflect::Object
            @[Garnet::Reflect::Field(min: 0, max: 450)]
            getter hp : Float32 = 100_f32
            def initialize(@hp = 100_f32); end
          end
          CR
        wait_until { drain.call; reg.schema("game.health").field?("hp").try(&.maximum) == 450.0 }.should be_true
        reg.removed_dynamic?("game.health").should be_false

        # 5. Rapid burst of 8 edits 8ms apart settles cleanly on final edit (#8)
        8.times do |i|
          File.write(health_path, <<-CR)
            @[Garnet::Reflect::Type(id: "game.health")]
            struct Health < Garnet::Component
              include Garnet::Reflect::Object
              @[Garnet::Reflect::Field(min: 0, max: #{500 + i * 10})]
              getter hp : Float32 = 100_f32
              def initialize(@hp = 100_f32); end
            end
            CR
          sleep 8.milliseconds
        end
        wait_until { drain.call; reg.schema("game.health").field?("hp").try(&.maximum) == 570.0 }.should be_true

        # 6. Move file into a subdirectory + rename component ID
        sub_dir = File.join(comp_dir, "combat")
        Dir.mkdir_p(sub_dir)
        moved_path = File.join(sub_dir, "vitality.cr")
        File.write(moved_path, <<-CR)
          @[Garnet::Reflect::Type(id: "game.vitality")]
          struct Vitality < Garnet::Component
            include Garnet::Reflect::Object
            @[Garnet::Reflect::Field(min: 0, max: 999)]
            getter hp : Float32 = 100_f32
            def initialize(@hp = 100_f32); end
          end
          CR
        File.delete(health_path)
        wait_until { drain.call; reg.dynamic?("game.vitality") && reg.removed_dynamic?("game.health") }.should be_true
      ensure
        watcher.close
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "supports cross-file forward references, partial batch error isolation, duplicate IDs, stray stdout, and crash recovery" do
    loader = stress_loader_binary
    dir = File.join(Dir.tempdir, "garnet_sync_client_stress_#{Process.pid}_#{Random.rand(100_000)}")
    comp_dir = File.join(dir, "src", "components")
    Dir.mkdir_p(comp_dir)

    begin
      cpath = Garnet::Editor::DynamicComponentWatcher.build_crystal_path(dir, stress_checkout_root)
      client = Garnet::Editor::DynamicComponentClient.new(loader, cpath)

      # 1. Cross-file forward reference: a_enemy.cr uses DamageKind & HitBox from z_types.cr (no explicit require!)
      a_enemy = File.join(comp_dir, "a_enemy.cr")
      z_types = File.join(comp_dir, "z_types.cr")
      File.write(a_enemy, <<-CR)
        puts "stray user stdout must never corrupt JSON protocol!"
        @[Garnet::Reflect::Type(id: "game.enemy")]
        struct Enemy < Garnet::Component
          include Garnet::Reflect::Object
          @[Garnet::Reflect::Field]
          getter damage_kind : DamageKind = DamageKind::Fire
          @[Garnet::Reflect::Field]
          getter hit_box : HitBox = HitBox.new(2_f32)
          def initialize(@damage_kind = DamageKind::Fire, @hit_box = HitBox.new(2_f32)); end
        end
        CR
      File.write(z_types, <<-CR)
        enum DamageKind
          Fire
          Ice
        end

        @[Garnet::Reflect::Type(id: "game.hitbox", role: :record)]
        struct HitBox
          include Garnet::Reflect::Object
          @[Garnet::Reflect::Field(min: 0)]
          getter radius : Float32 = 1_f32
          def initialize(@radius = 1_f32); end
        end
        CR

      standby_pid = client.prepare_standby_for_spec
      u1 = client.load_all([a_enemy, z_types])
      u1.errors.should be_empty
      client.active_pid.should eq standby_pid
      # Only Enemy is a component; HitBox (role: :record) should NOT appear as top-level component
      u1.types.map(&.id).should eq ["game.enemy"]
      u1.types.first.fields.find!(&.key.==("damage_kind")).options.should eq ["fire", "ice"]

      # 2. Editing z_types.cr (enum + helper struct) triggers Tier 2 so a_enemy sees new enum variant!
      File.write(z_types, <<-CR)
        enum DamageKind
          Fire
          Ice
          Lightning
        end

        @[Garnet::Reflect::Type(id: "game.hitbox", role: :record)]
        struct HitBox
          include Garnet::Reflect::Object
          @[Garnet::Reflect::Field(min: 0)]
          getter radius : Float32 = 1_f32
          def initialize(@radius = 1_f32); end
        end
        CR
      u2 = client.reload(z_types, [a_enemy, z_types])
      u2.tier.should eq 2
      u2.errors.should be_empty
      u2.types.first.fields.find!(&.key.==("damage_kind")).options.should eq ["fire", "ice", "lightning"]

      # 3. Duplicate component IDs across two files produce a clear diagnostic without crashing
      dup_file = File.join(comp_dir, "b_dup.cr")
      File.write(dup_file, <<-CR)
        @[Garnet::Reflect::Type(id: "game.enemy")]
        struct EnemyDup < Garnet::Component
          include Garnet::Reflect::Object
          @[Garnet::Reflect::Field]
          getter hp : Int32 = 10
          def initialize(@hp = 10); end
        end
        CR
      u3 = client.load_all([a_enemy, dup_file, z_types])
      u3.types.map(&.id).should eq ["game.enemy"]
      u3.errors.any? { |e| e.message.includes?("Duplicate component id 'game.enemy'") }.should be_true
      File.delete(dup_file)

      # 4. Partial batch isolation: broken file alongside valid files still loads valid components!
      broken_file = File.join(comp_dir, "b_broken.cr")
      File.write(broken_file, <<-CR)
        @[Garnet::Reflect::Type(id: "game.broken")]
        struct Broken < Garnet::Component
          include Garnet::Reflect::Object
          @[Garnet::Reflect::Field]
          getter x : DefinitelyUndefinedType = 1
          def initialize(@x = 1); end
        end
        CR
      u4 = client.load_all([a_enemy, broken_file, z_types])
      u4.full_sync.should be_true
      u4.types.map(&.id).should eq ["game.enemy"]
      u4.errors.size.should eq 1
      u4.errors.first.path.should contain("b_broken.cr")

      # 4b. Tier 2 edit on a valid sibling while b_broken.cr is still broken STILL updates the valid file!
      File.write(z_types, <<-CR)
        enum DamageKind
          Fire
          Ice
          Lightning
          Poison
        end

        @[Garnet::Reflect::Type(id: "game.hitbox", role: :record)]
        struct HitBox
          include Garnet::Reflect::Object
          @[Garnet::Reflect::Field(min: 0)]
          getter radius : Float32 = 1_f32
          def initialize(@radius = 1_f32); end
        end
        CR
      u4b = client.reload(z_types, [a_enemy, broken_file, z_types])
      u4b.full_sync.should be_true
      u4b.types.map(&.id).should eq ["game.enemy"]
      u4b.types.first.fields.find!(&.key.==("damage_kind")).options.should eq ["fire", "ice", "lightning", "poison"]
      u4b.errors.any?(&.path.includes?("b_broken.cr")).should be_true
      File.delete(broken_file)

      # 5. Runtime exception at top-level of user file is caught cleanly and next valid reload succeeds
      boom_file = File.join(comp_dir, "c_boom.cr")
      File.write(boom_file, %(raise "boom at load time"\n))
      u5 = client.reload(boom_file, [a_enemy, boom_file, z_types])
      u5.full_sync.should be_false
      u5.errors.size.should eq 1
      File.delete(boom_file)

      u6 = client.load_all([a_enemy, z_types])
      u6.errors.should be_empty
      u6.types.map(&.id).should eq ["game.enemy"]

      # The next reload recovers even if the active loader exits abruptly.
      client.active_pid.should_not be_nil
      client.crash_loader_for_spec
      wait_until { client.active_pid.nil? }.should be_true
      u7 = client.reload(a_enemy, [a_enemy, z_types])
      client.active_pid.should_not be_nil
      u7.errors.should be_empty
      u7.full_sync.should be_true
      u7.types.map(&.id).should eq ["game.enemy"]
    ensure
      client.try &.close
      FileUtils.rm_rf(dir)
    end
  end

  it "detects a newly created src/components directory after startup and survives field type mismatches in Workspace UI" do
    stress_loader_binary
    scene = {
      "version" => 1,
      "root"    => {
        "id"         => "hero",
        "components" => [
          {"type" => "game.hero", "version" => 1, "values" => {"stat" => "not_a_number", "old_key" => 42}},
        ],
      },
    }.to_json
    # Start WITHOUT src/components existing!
    dir = make_temp_project("LateDirAndUi", scene, create_components_dir: false)
    ENV["GARNET_CHECKOUT"] = stress_checkout_root

    begin
      project = Garnet::Editor::Project.open(dir)
      session = Garnet::Editor::ProjectSession.new(project, ->(_p : Garnet::Editor::Project) {
        reg = Garnet::SceneData::Registry.new
        Garnet::Editor::Transform.register(reg)
        reg
      })
      ws = Garnet::Editor::Workspace.new(
        session.active.document.to_json,
        stress_font,
        File.join(dir, "out.scene.json"),
        project_session: session,
        selected: "hero",
      )

      begin
        # Frame before src/components exists (hero component is tombstoned non-destructively)
        ws.frame(1280_f32, 720_f32)
        session.registry.removed_dynamic?("game.hero").should be_true

        # Create src/components/hero.cr AFTER workspace started, with `stat : Float32` (mismatched with "not_a_number")
        Dir.mkdir_p(File.join(dir, "src", "components"))
        hero_cr = File.join(dir, "src", "components", "hero.cr")
        File.write(hero_cr, <<-CR)
          @[Garnet::Reflect::Type(id: "game.hero")]
          struct Hero < Garnet::Component
            include Garnet::Reflect::Object
            @[Garnet::Reflect::Field(min: 0, max: 100)]
            getter stat : Float32 = 50_f32
            def initialize(@stat = 50_f32); end
          end
          CR

        wait_until(12.seconds) do
          ws.frame(1280_f32, 720_f32)
          session.registry.dynamic?("game.hero") && !session.registry.removed_dynamic?("game.hero")
        end.should be_true

        # Render Inspector with mismatched string value on Float32 slider + extra `old_key` -> must NOT crash!
        ws.frame(1280_f32, 720_f32)
        diags = session.registry.dynamic_diagnostics(session.active.document)
        diags.any? { |diagnostic| diagnostic.field == "old_key" && diagnostic.code == "unknown_property" }.should be_true
        diags.any? { |diagnostic| diagnostic.field == "stat" }.should be_true

        # Retype `stat` to Vec3, Bool, Color, and Enum in turn and render Inspector every time!
        [
          "getter stat : Garnet::Math::Vec3 = Garnet::Math::Vec3.new(1_f32, 2_f32, 3_f32)\ndef initialize(@stat = Garnet::Math::Vec3.new(1_f32, 2_f32, 3_f32)); end",
          "getter stat : Bool = true\ndef initialize(@stat = true); end",
          "getter stat : Garnet::Color = Garnet::Color::GREEN\ndef initialize(@stat = Garnet::Color::GREEN); end",
        ].each do |body|
          File.write(hero_cr, <<-CR)
            @[Garnet::Reflect::Type(id: "game.hero")]
            struct Hero < Garnet::Component
              include Garnet::Reflect::Object
              @[Garnet::Reflect::Field]
              #{body}
            end
            CR
          prev_rev = session.registry.dynamic_revision
          wait_until(10.seconds) do
            ws.frame(1280_f32, 720_f32)
            session.registry.dynamic_revision != prev_rev
          end.should be_true
          # Render Inspector UI on mismatched authored value -> must not raise!
          ws.frame(1280_f32, 720_f32)
        end

        # Verify ProjectSession#refresh carries dynamic schemas across background asset re-imports!
        session.refresh
        wait_until(10.seconds) { session.poll; !session.refreshing? }.should be_true
        session.registry.dynamic?("game.hero").should be_true
      ensure
        ws.close
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
