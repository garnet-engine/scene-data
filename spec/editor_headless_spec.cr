require "spec"
require "file_utils"
require "uuid"
require "../src/garnet-scene-data/editor/headless"

private alias Headless = Garnet::Editor::Headless

private def with_headless_project(&)
  root = File.join(Dir.tempdir, "garnet-headless-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(File.join(root, "assets"))
  File.write(File.join(root, "garnet.project.json"), <<-JSON)
    {"schema":1,"name":"Headless Test","app_id":"org.example.headless","executable":"HeadlessTest","entry":"game.cr",
     "assets":{"roots":["assets"]},"scenes":{"paths":[],"start":"level"},
     "targets":{"desktop":{"platform":"desktop","backend":"gl"}}}
    JSON
  File.write(File.join(root, "game.cr"), %q(puts "built"))
  File.write(File.join(root, "assets", "level.json"), %({"version":1,"root":{"id":"level","children":[{"id":"door","name":"Door"}]}}))
  File.write(File.join(root, "assets", "hall.json"), %({"version":1,"root":{"id":"hall"}}))
  {"level", "hall"}.each do |id|
    File.write(File.join(root, "assets", "#{id}.json#{Garnet::Content::AssetDatabase::SIDECAR}"),
      {guid: UUID.random.to_s, kind: "scene", id: id, settings: {} of String => String}.to_json)
  end
  yield root
ensure
  FileUtils.rm_rf(root) if root
end

private def json(result : JSON::Any?) : JSON::Any
  result || fail "Expected JSON on standard output"
end

private def headless(args : Array(String), root : String) : {Int32, JSON::Any?, String}
  output, error = IO::Memory.new, IO::Memory.new
  factory = ->(_project : Garnet::Editor::Project) { Garnet::SceneData::Registry.new }
  status = Headless.run(args, root, factory, output, error)
  {status, output.to_s.presence.try { |text| JSON.parse(text) }, error.to_s}
end

describe Garnet::Editor::Headless do
  it "lists assets and validates every scene" do
    with_headless_project do |root|
      status, result, _ = headless(["list"], root)
      status.should eq(0)
      listing = json(result)
      listing["project"].should eq("Headless Test")
      listing["startup"].should eq("level")
      listing["assets"].as_a.map(&.["id"].as_s).sort!.should eq(["hall", "level"])

      status, result, _ = headless(["validate"], root)
      status.should eq(0)
      json(result)["scenes"].as_a.map(&.as_s).sort!.should eq(["hall", "level"])
      json(result)["status"].should eq("valid")
    end
  end

  it "applies scene operations, writing them unless --dry-run" do
    with_headless_project do |root|
      edits = File.join(root, "edits.json")
      File.write(edits, [Garnet::SceneData::Operation.rename("door", "Front Door")].to_json)
      level = File.join(root, "assets", "level.json")
      before = File.read(level)

      status, result, _ = headless(["apply", edits, "--dry-run"], root)
      status.should eq(0)
      json(result)["dry_run"].should be_true
      json(result)["document"].to_json.should contain("Front Door")
      File.read(level).should eq(before)

      status, result, _ = headless(["apply", edits], root)
      status.should eq(0)
      json(result)["scene"].should eq("level")
      File.read(level).should contain("Front Door")

      status, _, _ = headless(["apply", edits, "--scene", "hall"], root)
      status.should eq(1)
    end
  end

  it "reports usage and project errors as JSON on standard error" do
    with_headless_project do |root|
      {
        %w[]                    => /usage:/,
        %w[delete]              => /Unknown command delete/,
        %w[apply]               => /apply takes 1 argument/,
        %w[list extra]          => /list takes 0 arguments/,
        %w[list --dry-run]      => /--dry-run only applies to apply/,
        %w[list --bogus]        => /Unknown option --bogus/,
        %w[build missing]       => /missing/,
        %w[list --scene absent] => /absent/,
      }.each do |args, message|
        status, result, error = headless(args, root)
        status.should eq(1)
        result.should be_nil
        JSON.parse(error)["message"].as_s.should match(message)
      end
      edits = File.join(root, "edits.json")
      File.write(edits, [Garnet::SceneData::Operation.rename("ghost", "Boo")].to_json)
      _, _, error = headless(["apply", edits], root)
      failure = JSON.parse(error)
      {failure["code"], failure["path"], failure["actual"]}.should eq({"unknown_entity", "ghost", "ghost"})
      JSON.parse(headless(%w[delete], root)[2])["code"].should eq("usage")
      File.write(File.join(root, "edits.json"), %({"op":"rename"}))
      _, _, error = headless(["apply", File.join(root, "edits.json")], root)
      JSON.parse(error)["message"].should eq("Scene operations must be a JSON array")
    end
  end
end
