require "spec"
require "file_utils"
require "../src/garnet-scene-data/editor/dynamic_component_watcher"

private def garnet_checkout_root : String
  File.expand_path("../..", __DIR__)
end

private def ensure_test_loader_binary : String
  bin = Garnet::Editor::DynamicComponentWatcher.ensure_loader_binary(garnet_checkout_root, release: false) { |_, _| }
  bin || fail "Could not build the dynamic component loader"
end

describe Garnet::Editor::DynamicComponentClient do
  it "hot-reloads components via Tier 1, recovers from compile errors, swaps cleanly via Tier 2, and tombstones removed files" do
    loader = ensure_test_loader_binary
    dir = File.join(Dir.tempdir, "garnet_dyn_client_spec_#{Process.pid}_#{Random.rand(100_000)}")
    Dir.mkdir_p(File.join(dir, "src", "components"))
    health_path = File.join(dir, "src", "components", "health.cr")

    begin
      cpath = Garnet::Editor::DynamicComponentWatcher.build_crystal_path(dir, garnet_checkout_root)
      client = Garnet::Editor::DynamicComponentClient.new(loader, cpath)

      registry = Garnet::SceneData::Registry.new
      registry.lenient_dynamic = true

      # 1. Initial load: Health component with Float32, Color, Vec3 fields
      File.write(health_path, <<-CR)
        @[Garnet::Reflect::Type(id: "game.health", category: "Combat")]
        struct Health < Garnet::Component
          include Garnet::Reflect::Object

          @[Garnet::Reflect::Field(min: 0, max: 100, label: "HP")]
          getter hp : Float32 = 100_f32

          @[Garnet::Reflect::Field]
          getter tint : Garnet::Color = Garnet::Color::RED

          @[Garnet::Reflect::Field]
          getter offset : Garnet::Math::Vec3 = Garnet::Math::Vec3.new(0_f32, 1_f32, 0_f32)

          def initialize(@hp = 100_f32, @tint = Garnet::Color::RED, @offset = Garnet::Math::Vec3.new(0_f32, 1_f32, 0_f32)); end
        end
        CR

      u1 = client.load_all([health_path])
      u1.errors.should be_empty
      u1.full_sync.should be_true
      u1.types.map(&.id).should eq ["game.health"]

      sync1 = registry.sync_dynamic_schemas(u1.types)
      sync1.added.should eq ["game.health"]

      doc = Garnet::SceneData::Document.new(registry, %({"version":1,"root":{"id":"hero","components":[{"type":"game.health","version":1,"values":{"hp":80.0}}]}}))
      doc.property?("hero", "game.health", "hp").try(&.as_f).should eq 80.0

      # 2. Tier 1 reload: add `shield` field, update max & label & category
      File.write(health_path, <<-CR)
        @[Garnet::Reflect::Type(id: "game.health", category: "Gameplay")]
        struct Health < Garnet::Component
          include Garnet::Reflect::Object

          @[Garnet::Reflect::Field(min: 0, max: 250, label: "Hit Points")]
          getter hp : Float32 = 100_f32

          @[Garnet::Reflect::Field]
          getter tint : Garnet::Color = Garnet::Color::RED

          @[Garnet::Reflect::Field]
          getter offset : Garnet::Math::Vec3 = Garnet::Math::Vec3.new(0_f32, 1_f32, 0_f32)

          @[Garnet::Reflect::Field(min: 0, max: 50)]
          getter shield : Float32 = 25_f32

          def initialize(@hp = 100_f32, @tint = Garnet::Color::RED, @offset = Garnet::Math::Vec3.new(0_f32, 1_f32, 0_f32), @shield = 25_f32); end
        end
        CR

      u2 = client.reload(health_path, [health_path])
      u2.tier.should eq 1
      u2.errors.should be_empty
      u2.full_sync.should be_true

      sync2 = registry.sync_dynamic_schemas(u2.types)
      sync2.updated.should eq ["game.health"]
      doc.refresh_dynamic_schemas

      schema = registry.schema("game.health")
      schema.category.should eq "Gameplay"
      (schema.field?("hp") || fail "Missing hp field").label.should eq "Hit Points"
      (schema.field?("hp") || fail "Missing hp field").minimum.should eq 0.0
      (schema.field?("hp") || fail "Missing hp field").maximum.should eq 250.0
      (schema.field?("shield") || fail "Missing shield field").default.try(&.as_f).should eq 25.0
      # Existing node keeps authored hp=80 and picks up shield default=25
      doc.property?("hero", "game.health", "hp").try(&.as_f).should eq 80.0
      doc.property?("hero", "game.health", "shield").try(&.as_f).should eq 25.0

      # Author an explicit shield value so we can verify non-destructive preservation on removal
      doc.edit_component("game.health") { |draft| draft.set("hero", "game.health", "shield", JSON::Any.new(40.0)) }

      # 3. Syntax error: returns diagnostic with full_sync=false, keeps active schema intact
      File.write(health_path, "struct Health < Garnet::Component\n  def broken(\nend\n")
      u3 = client.reload(health_path, [health_path])
      u3.full_sync.should be_false
      u3.errors.size.should eq 1
      u3.errors.first.line.should_not be_nil
      registry.schema("game.health").fields.map(&.key).should contain("shield")

      # 4. Tier 2 reload: retype hp -> Int32, change default to 150, remove shield/tint/offset
      File.write(health_path, <<-CR)
        @[Garnet::Reflect::Type(id: "game.health", category: "Survival")]
        struct Health < Garnet::Component
          include Garnet::Reflect::Object

          @[Garnet::Reflect::Field(min: 0, max: 500)]
          getter hp : Int32 = 150

          def initialize(@hp : Int32 = 150); end
        end
        CR

      u4 = client.reload(health_path, [health_path])
      u4.tier.should eq 2
      u4.errors.should be_empty
      u4.full_sync.should be_true

      registry.sync_dynamic_schemas(u4.types)
      doc.refresh_dynamic_schemas

      schema4 = registry.schema("game.health")
      schema4.fields.map(&.key).should eq ["hp"]
      (schema4.field?("hp") || fail "Missing hp field").kind.should eq Garnet::SceneData::FieldKind::Integer
      (schema4.field?("hp") || fail "Missing hp field").default.try(&.as_i).should eq 150

      # Authored `shield: 40.0` is preserved non-destructively and surfaced as an extra_field diagnostic
      doc.raw_component_values("hero", "game.health").try(&.["shield"]?.try(&.as_f)).should eq 40.0
      diags = registry.dynamic_diagnostics(doc)
      diags.any? { |diagnostic| diagnostic.node_id == "hero" && diagnostic.component_id == "game.health" && diagnostic.field == "shield" && diagnostic.code == "unknown_property" }.should be_true

      # 5. Delete file: tombstones game.health non-destructively
      File.delete(health_path)
      u5 = client.remove(health_path, [] of String)
      u5.full_sync.should be_true
      u5.types.should be_empty

      sync5 = registry.sync_dynamic_schemas(u5.types)
      sync5.removed.should eq ["game.health"]
      registry.removed_dynamic?("game.health").should be_true
      registry.schemas.any?(&.id.==("game.health")).should be_false
      doc.refresh_dynamic_schemas
      doc.raw_component_values("hero", "game.health").try(&.["hp"]?.try(&.as_f)).should eq 80.0
    ensure
      client.try &.close
      FileUtils.rm_rf(dir)
    end
  end
end

describe Garnet::Editor::DynamicComponentWatcher do
  it "automatically discovers and hot-reloads src/components files on disk changes" do
    loader = ensure_test_loader_binary
    dir = File.join(Dir.tempdir, "garnet_dyn_watcher_spec_#{Process.pid}_#{Random.rand(100_000)}")
    Dir.mkdir_p(File.join(dir, "src", "components"))
    Dir.mkdir_p(File.join(dir, "assets", "scenes"))

    begin
      File.write(File.join(dir, "garnet.project.json"), {
        "schema"  => 1,
        "name"    => "WatcherTest",
        "app_id"  => "org.example.watchertest",
        "assets"  => {"roots" => ["assets"]},
        "scenes"  => {"start" => "scenes/main.scene.json"},
        "targets" => {"desktop" => {"backend" => "gl"}},
      }.to_json)
      File.write(File.join(dir, "assets", "scenes", "main.scene.json"), %({"version":1,"root":{"id":"root"}}))
      comp_path = File.join(dir, "src", "components", "stats.cr")
      File.write(comp_path, <<-CR)
        @[Garnet::Reflect::Type(id: "game.health")]
        struct Health < Garnet::Component
          include Garnet::Reflect::Object
          @[Garnet::Reflect::Field(min: 0, max: 100)]
          getter hp : Float32 = 100_f32
          def initialize(@hp = 100_f32); end
        end
        CR

      project = Garnet::Editor::Project.open(dir)
      cpath = Garnet::Editor::DynamicComponentWatcher.build_crystal_path(dir, garnet_checkout_root)
      watcher = Garnet::Editor::DynamicComponentWatcher.new(project, loader_path: loader, crystal_path: cpath, release_build: false)
      watcher.start

      begin
        registry = Garnet::SceneData::Registry.new
        registry.lenient_dynamic = true

        # Wait for initial automatic load
        deadline = Time.instant + 15.seconds
        until registry.dynamic?("game.health") || Time.instant >= deadline
          watcher.poll { |update| registry.sync_dynamic_schemas(update.types) if update.full_sync }
          sleep 50.milliseconds
        end
        registry.dynamic?("game.health").should be_true

        # Edit file on disk to add a second component (`game.stamina`)
        sleep 50.milliseconds
        File.write(comp_path, <<-CR)
          @[Garnet::Reflect::Type(id: "game.health")]
          struct Health < Garnet::Component
            include Garnet::Reflect::Object
            @[Garnet::Reflect::Field(min: 0, max: 100)]
            getter hp : Float32 = 100_f32
            def initialize(@hp = 100_f32); end
          end

          @[Garnet::Reflect::Type(id: "game.stamina")]
          struct Stamina < Garnet::Component
            include Garnet::Reflect::Object
            @[Garnet::Reflect::Field(min: 0, max: 200)]
            getter value : Float32 = 100_f32
            def initialize(@value = 100_f32); end
          end
          CR

        deadline = Time.instant + 15.seconds
        until registry.dynamic?("game.stamina") || Time.instant >= deadline
          watcher.poll { |update| registry.sync_dynamic_schemas(update.types) if update.full_sync }
          sleep 50.milliseconds
        end
        registry.dynamic?("game.stamina").should be_true
        (registry.schema("game.stamina").field?("value") || fail "Missing value field").maximum.should eq 200.0
      ensure
        watcher.close
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
