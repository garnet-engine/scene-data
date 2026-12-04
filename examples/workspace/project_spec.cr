require "spec"
require "file_utils"
require "garnet-scene-data/editor/project"
require "garnet-scene-data/editor/build"
require "garnet-scene-data/editor/session"

private alias Editor = Garnet::Editor
private alias SceneData = Garnet::SceneData
# The workspace's `scripts/garnet`, or the garnet CLI named by `GARNET`.
# The build spec needs a Garnet workspace checkout, so a standalone
# scene-data checkout (CI) leaves it pending.
private GARNET_TOOL = ENV["GARNET"]? || File.expand_path("../../../scripts/garnet", __DIR__)

private def sidecar(root : String, path : String, id : String, kind = "scene") : Nil
  File.write(File.join(root, "assets", path + Garnet::Content::AssetDatabase::SIDECAR),
    {guid: UUID.random.to_s, kind: kind, id: id, settings: {} of String => String}.to_json)
end

private def with_editor_project(&)
  root = File.join(Dir.tempdir, "garnet-editor-project-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(File.join(root, "assets"))
  begin
    File.write(File.join(root, "garnet.project.json"), <<-JSON)
      {"schema":1,"name":"Field Test","app_id":"org.example.fieldtest","executable":"FieldTest","entry":"game.cr",
       "assets":{"roots":["assets"]},"scenes":{"paths":[],"start":"level"},
       "targets":{"desktop":{"platform":"desktop","backend":"gl"}}}
      JSON
    File.write(File.join(root, "game.cr"), %q(puts "built"))
    File.write(File.join(root, "assets", "level.json"), %({"version":1,"root":{"id":"level","children":[{"id":"entry","instance":"door"}]}}))
    File.write(File.join(root, "assets", "door.json"), %({"version":1,"root":{"id":"door","name":"Door"}}))
    File.write(File.join(root, "assets", "art.bin"), "original art")
    sidecar(root, "level.json", "level")
    sidecar(root, "door.json", "door")
    sidecar(root, "art.bin", "art", "image")
    yield root, File.join(root, "garnet.project.json")
  ensure
    FileUtils.rm_rf(root)
  end
end

private def registry_factory : Editor::ProjectSession::RegistryFactory
  ->(_project : Editor::Project) { SceneData::Registry.new }
end

private def wait_for_import(session : Editor::ProjectSession) : Nil
  deadline = Time.instant + 5.seconds
  until session.poll
    raise "Import did not complete" if Time.instant > deadline
    sleep 1.millisecond
  end
end

describe Editor::ProjectSession do
  it "publishes successful background imports and keeps the open scene on failure" do
    with_editor_project do |root, manifest|
      session = Editor::ProjectSession.new(Editor::Project.open(manifest), registry_factory)
      session.active_id.should eq("level")
      initial = session.active.document
      File.write(File.join(root, "assets", "new.json"), %({"version":1,"root":{"id":"new"}}))
      session.add_asset("new", "scene", "new.json")
      wait_for_import(session)
      session.database.kind?("new").should eq("scene")
      session.activate("new").document.nodes.first.id.should eq("new")
      session.activate("level")
      current = session.active.document
      current.same?(initial).should be_false
      # A source that imported before keeps its last good artifact: the
      # import publishes, and the failure is reported beside the asset.
      door = session.database.entry("door.json").guid
      File.write(File.join(root, "assets", "door.json"), "{ invalid")
      session.refresh
      wait_for_import(session)
      session.import_failures[door].should contain("Invalid scene JSON")
      session.refreshing?.should be_false
      # One that never imported fails the whole import, keeping the open scene.
      current = session.active.document
      File.write(File.join(root, "assets", "gate.json"), "{ invalid")
      sidecar(root, "gate.json", "gate")
      session.refresh
      expect_raises(IO::Error, /gate/) { wait_for_import(session) }
      session.active.document.same?(current).should be_true
      session.refreshing?.should be_false
    ensure
      session.try &.close
    end
  end

  it "removes the sidecar of an added asset that fails to import" do
    with_editor_project do |root, manifest|
      session = Editor::ProjectSession.new(Editor::Project.open(manifest), registry_factory)
      File.write(File.join(root, "assets", "broken.json"), "{ broken")
      session.add_asset("broken", "scene", "broken.json")
      expect_raises(IO::Error, /broken/) { wait_for_import(session) }
      File.exists?(File.join(root, "assets", "broken.json.garnet.json")).should be_false
      session.database.entry?("broken").should be_nil
      expect_raises(Garnet::Content::AssetError, /already tracked/) do
        session.add_asset("door2", "scene", "door.json")
        wait_for_import(session)
      end
    ensure
      session.try &.close
    end
  end

  it "moves an asset and keeps the scenes that place it loadable" do
    with_editor_project do |root, manifest|
      session = Editor::ProjectSession.new(Editor::Project.open(manifest), registry_factory)
      guid = session.database.entry("door").guid
      session.move_asset("door", "props/door.json")
      wait_for_import(session)
      session.database.entry("door").guid.should eq(guid)
      session.database.entry("door").path.should eq("props/door.json")
      session.active.document.nodes.last.name.should eq("Door")
    ensure
      session.try &.close
    end
  end
end

describe Editor::BuildJob do
  it "publishes a successful player with the garnet CLI and preserves it after compiler errors" do
    pending!("needs the garnet CLI in a Garnet workspace (set GARNET)") unless File.exists?(GARNET_TOOL)
    with_editor_project do |root, manifest|
      project = Editor::Project.open(manifest)
      project.profiles.map(&.id).should eq(%w(desktop desktop-release desktop-bundle))
      File.write(File.join(root, "game.cr"), %q(puts "#{ENV["GARNET_SCENE"]? || "built"} #{File.read(ENV["GARNET_SCENE_SOURCE"]? || "/dev/null").size} #{!!ENV["GARNET_INSPECTOR"]?}"))
      job = Editor::BuildJob.new(project, project.profile("desktop"), tool: GARNET_TOOL)
      job.wait.should be_true
      player = job.output
      timings = JSON.parse(File.read(File.join(root, ".garnet", "build", "desktop-debug", "timings.json")))
      timings["phases"].as_a.should_not be_empty
      output = IO::Memory.new
      Process.run(player, output: output).success?.should be_true
      output.to_s.should eq("built 0 false\n")
      job.launch("level", %({"version":1,"root":{"id":"level"}}))
      deadline = Time.instant + 10.seconds
      until status = job.player_status
        raise "Player did not exit" if Time.instant > deadline
        sleep 5.milliseconds
      end
      status.success?.should be_true
      job.log.should contain("level 35 false")
      original = File.read(player)
      job.close
      File.write(File.join(root, "game.cr"), %(invalid! missing_helper))
      job = Editor::BuildJob.new(project, project.profile("desktop"), tool: GARNET_TOOL)
      job.wait.should be_false
      job.log.should contain("Error")
      File.read(player).should eq(original)
    ensure
      job.try &.close
    end
  end
end

describe Editor::Project do
  it "reads garnet.project.json with the CLI's validation" do
    with_editor_project do |_root, manifest|
      File.write(manifest, File.read(manifest).sub(%("entry":"game.cr"), %("entry":"game.cr","startup":"level")))
      expect_raises(Garnet::CLI::ProjectError, /startup/) { Editor::Project.open(manifest) }
    end
  end

  it "applies an operation batch as one revision and rolls the whole batch back on rejection" do
    with_editor_project do |_root, manifest|
      project = Editor::Project.open(manifest)
      scene = project.scene("level", SceneData::Registry.new)
      batch = JSON.parse(%([{"op":"add_node","parent":"level","node":"torch"},{"op":"rename","node":"torch","name":"Lantern"}]))
      scene.document.apply(batch.as_a.map { |item| SceneData::Operation.parse(item) })
      scene.document.revision.should eq(1)
      scene.document.nodes.last.name.should eq("Lantern")
      rejected = JSON.parse(%([{"op":"remove_node","node":"torch"},{"op":"reparent","node":"level","parent":"entry"}]))
      expect_raises(SceneData::Error) do
        scene.document.apply(rejected.as_a.map { |item| SceneData::Operation.parse(item) })
      end
      scene.document.revision.should eq(1)
      scene.document.undo.should be_true
      scene.document.nodes.none? { |node| node.id == "torch" }.should be_true
    end
  end

  it "prepares dependencies, retains cached revisions, and opens nested scenes by logical ID" do
    with_editor_project do |root, manifest|
      project = Editor::Project.open(manifest)
      registry = SceneData::Registry.new
      database = project.database(registry)
      prepared = project.prepare(database)
      prepared.keys.sort.should eq(%w(art door level))
      database.dependencies("level").should eq([database.entry("door").guid])
      project.prepare(database)["level"].revision.should eq(prepared["level"].revision)
      document = project.scene("level", SceneData::Registry.new)
      document.document.nodes.map(&.id).should eq(%w(level entry))
      document.document.nodes.last.name.should eq("Door")

      database.move("art", "renamed.bin")
      moved = project.prepare(database)
      moved["art"].revision.should eq(prepared["art"].revision)
      File.write(File.join(root, "assets", "renamed.bin"), "new art")
      updated = project.prepare(database)
      updated["art"].revision.should_not eq(prepared["art"].revision)
      File.read(prepared["art"].path).should eq("original art")
    end
  end

  it "keeps the previous imported scene usable after a failed reimport" do
    with_editor_project do |root, manifest|
      project = Editor::Project.open(manifest)
      registry = SceneData::Registry.new
      database = project.database(registry)
      prepared = project.prepare(database)
      File.write(File.join(root, "assets", "door.json"), "{ broken")
      again = project.prepare(database)
      again["door"].path.should eq(prepared["door"].path)
      database.import_status("door").try(&.failed?).should be_true
      project.register_assets(registry, database, prepared)
      SceneData::Document.new(registry, File.read(prepared["level"].path)).nodes.size.should eq(2)
    end
  end

  it "rejects missing dependencies and source paths that escape the project" do
    with_editor_project do |root, manifest|
      project = Editor::Project.open(manifest)
      File.write(File.join(root, "assets", "door.json"), %({"version":1,"root":{"id":"door","children":[{"id":"x","instance":"missing"}]}}))
      expect_raises(IO::Error, /missing/) { project.prepare(project.database(SceneData::Registry.new)) }
      expect_raises(ArgumentError, /relative/) { project.local_path("../art.bin") }
      expect_raises(Garnet::Content::AssetError, /relative/) { project.database(SceneData::Registry.new).track("../art.bin", "image") }
      File.write(File.join(root, "assets", "door.json"), %({"version":1,"root":{"id":"door"}}))
      File.delete(File.join(root, "assets", "art.bin"))
      File.symlink(__FILE__, File.join(root, "assets", "art.bin"))
      expect_raises(IO::Error, /symlink/) { project.prepare(project.database(SceneData::Registry.new)) }
    end
  end

  it "saves a scene transaction, rejects an external overwrite and offers recovery" do
    with_editor_project do |root, manifest|
      project = Editor::Project.open(manifest)
      scene = project.scene("level", SceneData::Registry.new)
      scene.dirty?.should be_false
      scene.document.edit(record_undo: true) { |draft| draft.append("level", "torch") }
      scene.dirty?.should be_true
      scene.save
      scene.dirty?.should be_false
      project.scene("level", SceneData::Registry.new).document.nodes.last.id.should eq("torch")

      scene.document.edit(record_undo: true) { |draft| draft.append("level", "exit") }
      path = File.join(root, "assets", "level.json")
      original = File.read(path)
      File.write(path, original + "\n")
      expect_raises(IO::Error, /changed on disk/) { scene.save }
      File.read(path).should eq(original + "\n")
      recovered = project.scene("level", SceneData::Registry.new)
      recovered.recovery?.should be_true
      recovered.restore
      recovered.dirty?.should be_true
      recovered.document.nodes.last.id.should eq("exit")
      recovered.document.undo.should be_true
      recovered.dirty?.should be_false
      recovered.document.redo.should be_true
      recovered.save
      recovered.recovery?.should be_false
    end
  end
end
