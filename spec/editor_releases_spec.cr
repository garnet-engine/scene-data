require "spec"
require "file_utils"
require "uuid"
require "http/client"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/editor/workspace"
require "../src/garnet-scene-data/editor/mcp_tools"

private alias E = Garnet::Editor
private alias CLI = Garnet::CLI

module ReleasesSpec
  # The `garnet` CLI, compiled once from the garnet-cli shard this build
  # links, so builds run exactly as `garnet build --profile` does.
  class_getter tool : String do
    dir = File.join(Dir.tempdir, "garnet-releases-spec-cli-#{Process.pid}")
    Dir.mkdir_p(dir)
    output = File.join(dir, "garnet")
    main = File.expand_path("../lib/garnet-cli/src/main.cr", __DIR__)
    status = Process.run("crystal", ["build", main, "-o", output], output: STDOUT, error: STDERR)
    raise "Could not build the garnet CLI" unless status.success?
    {% if flag?(:win32) %} "#{output}.exe" {% else %} output {% end %}
  end

  # A program that prints how many arguments it got.
  ENTRY = "puts \"ran \#{ARGV.size}\"\n"

  # A Garnet checkout (`cli/shard.yml`) with project `game/`: a one-file
  # program and one scene; a session and the Releases service on it.
  def self.with_releases(entry = ENTRY, tool = ReleasesSpec.tool, &)
    root = File.join(Dir.tempdir, "garnet-releases-#{Random::Secure.hex(6)}")
    game = File.join(root, "game")
    Dir.mkdir_p(File.join(root, "cli"))
    File.write(File.join(root, "cli", "shard.yml"), "name: garnet-cli\nversion: 0.1.0\n")
    Dir.mkdir_p(File.join(game, "assets"))
    File.write(File.join(game, "garnet.project.json"), {
      "schema" => 1, "name" => "Kite", "app_id" => "org.example.kite", "executable" => "kite", "entry" => "main.cr",
      "assets" => {"roots" => ["assets"]}, "scenes" => {"paths" => [] of String, "start" => "level"},
      "targets" => {"desktop" => {"platform" => "desktop", "backend" => "gl"}, "phone" => {"platform" => "ios", "info_plist" => "main.cr", "host" => "main.cr"}},
    }.to_json)
    File.write(File.join(game, "main.cr"), entry)
    File.write(File.join(game, "assets", "level.json"), %({"version":1,"root":{"id":"level"}}))
    File.write(File.join(game, "assets", "level.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "scene", id: "level", settings: {} of String => String}.to_json)
    factory = ->(_project : E::Project) { Garnet::SceneData::Registry.new }
    session = E::ProjectSession.new(E::Project.open(game), factory)
    jobs = E::JobRunner.new
    releases = E::Releases.new(session, jobs, tool: tool)
    begin
      yield releases, session, jobs, game
    ensure
      releases.close
      jobs.close
      session.close
    end
  ensure
    FileUtils.rm_rf(root) if root
  end

  # The value, failing the example when it is nil.
  def self.present(value : T?) : T forall T
    value.nil? ? fail("expected a value") : value
  end

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  # Calls MCP tool *tool* on *editor*'s server, running editor frames
  # until it answers; returns the result.
  def self.mcp(editor : E::Workspace, url : String, tool : String, arguments = {} of String => JSON::Any) : JSON::Any
    token = editor.mcp.try(&.token) || raise "MCP not started"
    body = {"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => {"name" => tool, "arguments" => arguments}}.to_json
    done = Channel(JSON::Any).new(1)
    spawn do
      response = HTTP::Client.post(url, headers: HTTP::Headers{"Content-Type" => "application/json", "Authorization" => "Bearer #{token}"},
        body: body)
      done.send(JSON.parse(response.body))
    end
    deadline = Time.instant + 30.seconds
    loop do
      editor.frame(1200_f32, 800_f32)
      select
      when payload = done.receive
        return payload["result"]
      else
        raise "MCP call #{tool} timed out" if Time.instant > deadline
        sleep 2.milliseconds
      end
    end
  end

  def self.set(path : Array(String), value) : JSON::Any
    JSON.parse({"op" => "set", "path" => path, "value" => value}.to_json)
  end
end

describe Garnet::Editor::BuildProfileDocument do
  it "edits a profile with undoable, validated operations" do
    project = CLI::Project.parse(<<-JSON, Dir.tempdir, check_files: false)
      {"schema": 1, "name": "Kite", "app_id": "org.example.kite", "entry": "main.cr", "targets": {"desktop": {"backend": "gl"}}}
      JSON
    document = Garnet::Editor::BuildProfileDocument.new("mac", JSON.parse(%({"target": "desktop"})), project)
    inverse = document.apply_json([ReleasesSpec.set(["content", "exclude"], ["dev/**"]), ReleasesSpec.set(["configuration"], "debug")])
    document.tree["content"]["exclude"].should eq ["dev/**"]
    document.profile.configuration.should eq "debug"
    inverse.first["op"].should eq "replace"
    document.revision.should eq 1

    error = expect_raises(Garnet::SceneData::Error) { document.apply_json([ReleasesSpec.set(["target"], "console")]) }
    error.code.should eq "invalid_value"
    error.path.should eq "target"
    error.domain_code.should eq "unknown_target"
    expect_raises(Garnet::SceneData::Error) { document.apply_json([ReleasesSpec.set(["configuration"], "fast")]) }.path.should eq "configuration"
    unknown = expect_raises(Garnet::SceneData::Error) { document.apply_json([ReleasesSpec.set(["colour"], "red")]) }
    unknown.code.should eq "unknown_property"
    expect_raises(Garnet::SceneData::Error, /revision/) { document.apply_json([ReleasesSpec.set(["label"], "Mac")], expected_revision: 7_u64) }
    document.tree["configuration"].should eq "debug"

    document.apply_json([JSON.parse(%({"op": "unset", "path": ["configuration"]}))])
    document.tree.as_h.has_key?("configuration").should be_false
    document.undo.should be_true
    document.tree["configuration"].should eq "debug"
    document.redo.should be_true
    document.undo && document.undo
    document.tree.should eq JSON.parse(%({"target": "desktop"}))
    Garnet::Editor::BuildProfileType.new(project).error_catalog.to_json.should contain "invalid_backend"
  end
end

describe Garnet::Editor::Releases do
  it "creates profiles that open as session documents and save through transactions" do
    ReleasesSpec.with_releases do |releases, session, _jobs, game|
      releases.profile_ids.should be_empty
      reference = releases.create("mac", "desktop", "macOS")
      reference.should eq "release/profiles/mac.profile.json"
      releases.profile_ids.should eq ["mac"]
      ReleasesSpec.present(releases.profile?("mac")).label.should eq "macOS"

      session.transact("Exclude dev", [E::TransactionPart.new(reference, [ReleasesSpec.set(["content", "exclude"], ["dev/**"])])])
      file = ReleasesSpec.present(session.open_document?(reference))
      file.dirty?.should be_true
      session.document_ids.should contain reference
      ReleasesSpec.present(releases.profile?("mac")).content.excludes.should eq ["dev/**"]
      session.transactions.undo
      ReleasesSpec.present(releases.profile?("mac")).content.excludes.should be_empty
      session.transactions.redo
      file.save
      JSON.parse(File.read(File.join(game, reference)))["content"]["exclude"].should eq ["dev/**"]

      expect_raises(Garnet::SceneData::Error, /No build profile/) { session.build_profile("release/profiles/pc.profile.json") }
      releases.duplicate("mac", "mac-debug", "macOS debug").should eq "release/profiles/mac-debug.profile.json"
      ReleasesSpec.present(releases.profile?("mac-debug")).content.excludes.should eq ["dev/**"]
      expect_raises(CLI::Error, /already exists/) { releases.duplicate("mac", "mac-debug") }
      releases.delete("mac-debug")
      releases.profile_ids.should eq ["mac"]
      session.open_document?("release/profiles/mac-debug.profile.json").should be_nil
    end
  end

  it "checks prerequisites on a job" do
    ReleasesSpec.with_releases do |releases, _session, _jobs, _game|
      releases.create("sim", "phone")
      job = releases.check("sim")
      # A check makes no build, so it has no log.
      check_run = ReleasesSpec.present(releases.active("sim"))
      {check_run.kind, releases.log(check_run.build), releases.log_size(check_run.build)}.should eq({"check", "", 0_i64})
      releases.wait(30.seconds).should be_true
      checks = ReleasesSpec.present(job.result)
      checks.map(&.name).should contain "Output folder"
      {% unless flag?(:darwin) %}
        checks.find!(&.code.==("unsupported_host")).ok.should be_false
      {% end %}
    end
  end

  it "builds, validates and runs profiles with the garnet CLI, and reads the history" do
    ReleasesSpec.with_releases do |releases, session, _jobs, game|
      releases.create("here", "desktop")
      session.transact("Debug, bare executable", [E::TransactionPart.new(releases.reference("here"), [
        ReleasesSpec.set(["configuration"], "debug"), ReleasesSpec.set(["output", "package"], false),
      ])])
      # The build saves the unsaved edits first.
      run = releases.build("here")
      releases.active("here").should eq run
      releases.wait(5.minutes).should be_true
      run.job.state.succeeded?.should be_true
      JSON.parse(File.read(File.join(game, releases.reference("here"))))["output"]["package"].should be_false
      report = ReleasesSpec.present(releases.report?(run.build))
      report.status.should eq "succeeded"
      report.configuration.should eq "debug"
      File.exists?(ReleasesSpec.present(report.output)).should be_true
      releases.log(run.build).should contain "garnet: building Kite"
      releases.poll
      releases.history("here").map(&.id).should eq [run.build]

      check = releases.build("here", validate: true)
      releases.wait(5.minutes).should be_true
      ReleasesSpec.present(releases.report?(check.build)).validation?.should be_true

      player = releases.run(run.build)
      releases.wait(1.minute).should be_true
      player.job.state.succeeded?.should be_true
      releases.run_log(run.build).should contain "ran 0"

      releases.poll
      releases.history.size.should eq 2
      releases.forget(check.build)
      releases.poll
      releases.history.map(&.id).should eq [run.build]
    end
  end

  it "records a failed build's source-linked errors and stops a cancelled one" do
    ReleasesSpec.with_releases("puts missing_name\n") do |releases, _session, _jobs, _game|
      releases.create("here", "desktop")
      run = releases.build("here", validate: true)
      releases.wait(5.minutes).should be_true
      run.job.state.failed?.should be_true
      ReleasesSpec.present(ReleasesSpec.present(run.job.error).message).should contain "missing_name"
      problem = ReleasesSpec.present(releases.report?(run.build)).problems.first
      {problem.code, problem.line, problem.column}.should eq({"compile_error", 1, 6})
      ReleasesSpec.present(problem.file).should end_with "main.cr"

      slow = releases.build("here")
      deadline = Time.instant + 30.seconds
      until releases.log_size(slow.build) > 0 || Time.instant > deadline
        releases.wait(50.milliseconds)
      end
      releases.cancel(slow)
      releases.wait(1.minute).should be_true
      slow.job.state.cancelled?.should be_true
      ReleasesSpec.present(releases.report?(slow.build)).status.should eq "cancelled"
    end
  end

  it "drives profiles, checks, builds and the history through the editor's MCP tools" do
    previous = ENV["GARNET_CLI"]?
    ENV["GARNET_CLI"] = ReleasesSpec.tool
    ReleasesSpec.with_releases do |_releases, session, _jobs, game|
      editor = E::Workspace.new(session.active.document.to_json, ReleasesSpec.font, session.active.path, project_session: session)
      begin
        editor.frame(1200_f32, 800_f32)
        url = editor.start_mcp
        call = ->(tool : String, arguments : Hash(String, JSON::Any)) { ReleasesSpec.mcp(editor, url, tool, arguments) }
        none = {} of String => JSON::Any
        call.call("list_build_profiles", none)["structuredContent"]["profiles"].as_a.should be_empty
        created = call.call("create_build_profile", {"profile" => JSON::Any.new("here"), "target" => JSON::Any.new("desktop")})
        created["structuredContent"]["valid"].should be_true
        created["structuredContent"]["document"].should eq "release/profiles/here.profile.json"
        again = call.call("create_build_profile", {"profile" => JSON::Any.new("here")})
        again["isError"].should be_true

        documents = call.call("list_documents", {"kind" => JSON::Any.new("build_profile")})["structuredContent"]
        documents["documents"].as_a.map(&.["id"]).should eq ["release/profiles/here.profile.json"]
        schema = call.call("get_document_schema", {"kind" => JSON::Any.new("build_profile")})["structuredContent"]
        schema["properties"]["configuration"]["enum"].as_a.should contain "debug"
        bad = call.call("apply_document_operations", {"document"   => JSON::Any.new("release/profiles/here.profile.json"),
                                                      "operations" => JSON.parse(%([{"op": "set", "path": ["target"], "value": "console"}]))})
        bad["isError"].should be_true
        bad["structuredContent"]["domain_code"].should eq "unknown_target"
        call.call("apply_document_operations", {"document"   => JSON::Any.new("release/profiles/here.profile.json"),
                                                "operations" => JSON.parse(%([{"op": "set", "path": ["configuration"], "value": "debug"}]))})

        checked = call.call("check_build_profile", {"profile" => JSON::Any.new("here")})["structuredContent"]
        checked["checks"].as_a.map(&.["name"]).should contain "Crystal"
        started = call.call("build_profile", {"profile" => JSON::Any.new("here"), "validate" => JSON::Any.new(true)})["structuredContent"]
        build = started["build"].as_s
        deadline = Time.instant + 5.minutes
        report = JSON::Any.new(nil)
        loop do
          report = call.call("get_build", {"build" => JSON::Any.new(build)})["structuredContent"]["report"]? || JSON::Any.new(nil)
          # The job can be queued before the first report is published.
          status = report.as_h?.try(&.["status"]?)
          break if status.try(&.as_s?).in?("succeeded", "failed", "blocked", "cancelled")
          raise "The build did not finish" if Time.instant > deadline
          sleep 100.milliseconds
        end
        report["status"].should eq "succeeded"
        report["validation"].should be_true
        report["configuration"].should eq "debug"
        listed = call.call("list_builds", {"profile" => JSON::Any.new("here")})["structuredContent"]["builds"].as_a
        listed.map(&.["build"]).should eq [build]
        call.call("list_build_profiles", none)["structuredContent"]["profiles"][0]["latest"]["build"].should eq build
        call.call("run_build", {"build" => JSON::Any.new(build)})["isError"].should be_true
        call.call("cancel_build", {"build" => JSON::Any.new("nope")})["isError"].should be_true

        editor.open_source(File.join(game, "main.cr"), 1).should be_true
        editor.mode.should eq "code"
        editor.open_source(File.join(game, "missing.cr"), 1).should be_false
        garbage = File.join(game, "broken.gprof")
        File.write(garbage, "not a session")
        editor.show_profile_session(garbage).should be_false
      ensure
        editor.close
      end
    end
  ensure
    previous ? (ENV["GARNET_CLI"] = previous) : ENV.delete("GARNET_CLI")
  end
end
