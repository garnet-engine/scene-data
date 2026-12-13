require "./mcp_fixture"
require "./cli_fixture"

# Use the Workshop's actual release profile and exercise validation
# through the editor's built-in release service and the garnet CLI.
module WorkshopRelease
  def self.with_project(&)
    base = File.join(Dir.tempdir, "garnet-release-#{Random::Secure.hex(6)}")
    root = File.join(base, "workshop")
    environment = {"GARNET_CLI" => WorkshopCLI.tool}
    checkout = WorkshopCLI::ROOT
    unless WorkshopCLI::LOCAL
      checkout = WorkshopCLI.checkout(File.join(base, "checkout"))
      source = WorkshopCLI::SOURCE
      environment["GARNET_SHARD_PATH"] = [source, File.join(source, "lib")].join(Process::PATH_DELIMITER)
    end
    saved = environment.keys.to_h { |name| {name, ENV[name]?} }
    environment.each { |name, value| ENV[name] = value }
    source = File.expand_path(".", __DIR__)
    {"scenes", "release/profiles"}.each { |dir| Dir.mkdir_p(File.join(root, dir)) }
    {"game.cr", "project.cr"}.each { |name| File.copy(File.join(source, name), File.join(root, name)) }
    project = JSON.parse(File.read(File.join(source, "garnet.project.json"))).as_h
    project["garnet"] = JSON::Any.new(checkout)
    File.write(File.join(root, "garnet.project.json"), project.to_json)
    {"scenes", "release/profiles"}.each do |dir|
      Dir.each_child(File.join(source, dir)) { |name| File.copy(File.join(source, dir, name), File.join(root, dir, name)) }
    end
    font = MCPFixture.font
    factory = ->(_project : Garnet::Editor::Project) { WorkshopProject.registry(font, embedded_assets: false) }
    session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(File.join(root, "garnet.project.json")), factory)
    editor = WorkshopEditor.new(WorkshopProject::DEFAULT_SCENE, font, session.active.path, project_session: session)
    editor.frame(1260_f32, 820_f32)
    yield editor, editor.start_mcp, session, root
  ensure
    editor.try &.close
    saved.try &.each { |name, value| ENV[name] = value }
    FileUtils.rm_rf(base) if base
  end

  def self.wait_for_report(editor, url, build)
    deadline = Time.instant + 15.minutes
    loop do
      result = MCPFixture.call(editor, url, "get_build", {"build" => JSON::Any.new(build)})
      if report = result["structuredContent"]?.try(&.["report"]?)
        return report if report["status"]?.try(&.as_s?).in?("succeeded", "failed", "blocked", "cancelled")
      end
      raise "The validation build did not finish" if Time.instant > deadline
      sleep 100.milliseconds
    end
  end
end

describe "the Workshop desktop release" do
  it "edits a build profile, validates the sample game and persists the CLI report" do
    WorkshopRelease.with_project do |editor, url, session, root|
      desktop = session.build_profile("release/profiles/desktop.profile.json").document.tree
      desktop["label"].should eq "Signal Workshop (desktop)"
      desktop["scene"].should eq "workshop.main"

      result = MCPFixture.call(editor, url, "create_build_profile", {"profile" => JSON::Any.new("profile"), "target" => JSON::Any.new("desktop-gl")})
      result["isError"].should be_false, result.to_json
      doc = result["structuredContent"]["document"]
      edited = MCPFixture.call(editor, url, "apply_document_operations", {
        "document" => doc, "operations" => JSON.parse(%([{"op":"set","path":["configuration"],"value":"debug"}])),
      })
      edited["isError"].should be_false, edited.to_json
      profile = session.build_profile(doc.as_s).document
      profile.tree["configuration"].should eq "debug"
      MCPFixture.call(editor, url, "undo_document", {"document" => doc})["isError"].should be_false
      profile.tree["configuration"].should eq "release"
      listed = MCPFixture.call(editor, url, "list_build_profiles")["structuredContent"]["profiles"].as_a
      listed.map(&.["profile"].as_s).should eq ["desktop", "profile"]

      started = MCPFixture.call(editor, url, "build_profile", {"profile" => JSON::Any.new("desktop"), "validate" => JSON::Any.new(true)})
      started["isError"].should be_false, started.to_json
      build = started["structuredContent"]["build"].as_s
      report = WorkshopRelease.wait_for_report(editor, url, build)
      report["status"].should eq("succeeded"), report.to_json
      report["validation"].should be_true
      report["checks"].as_a.map(&.["name"].as_s).should contain "Startup scene"
      File.file?(File.join(root, ".garnet", "release", "builds", build, "report.json")).should be_true
    end
  end
end
