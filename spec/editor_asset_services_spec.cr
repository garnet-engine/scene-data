require "./editor_asset_library_spec"
require "../src/garnet-scene-data/world_3d"

module AssetServicesSpec
  def self.ops(text : String) : Array(JSON::Any)
    JSON.parse(text).as_a
  end

  def self.sidecar_settings(root : String, path : String) : JSON::Any
    JSON.parse(File.read(File.join(root, "assets", path + Garnet::Content::AssetDatabase::SIDECAR)))["settings"]
  end

  def self.headless(root : String, args : Array(String)) : {Int32, JSON::Any}
    output, error = IO::Memory.new, IO::Memory.new
    status = Garnet::Editor::Headless.run(args, root, AssetLibrarySpec.factory, output, error)
    {status, error.to_s.empty? ? JSON.parse(output.to_s) : JSON.parse(error.to_s)}
  end

  def self.codes(problems : Array(Garnet::Editor::AssetProblem)) : Array({String, String})
    problems.map { |problem| {problem.code, problem.path} }
  end
end

describe "Garnet::Editor::AssetOperations library operations" do
  it "moves and renames folders as undoable batches that keep references" do
    AssetLibrarySpec.with_project do |session, root|
      library = Garnet::Editor::AssetOperations.new(session)
      guid = session.database.entry("note.a").guid
      plan = library.plan(AssetServicesSpec.ops(%([{"op":"move_folder","from":"notes","to":"texts/notes"}])))
      plan[0]["assets"].as_a.map(&.["to"].as_s).sort!.should eq(["texts/notes/a.gnote", "texts/notes/b.gnote"])
      plan[0]["fixes"].as_a.map { |fix| {fix["owner_path"].as_s, fix["to"].as_s} }.should eq([{"menu.glinks", "texts/notes/a.gnote"}])

      library.apply(AssetServicesSpec.ops(%([{"op":"move_folder","from":"notes","to":"texts/notes"}])))
      session.database.entry(guid).path.should eq("texts/notes/a.gnote")
      Dir.exists?(File.join(root, "assets", "notes")).should be_false
      JSON.parse(File.read(File.join(root, "assets", "menu.glinks")))["refs"][0].should eq("texts/notes/a.gnote")
      AssetLibrarySpec.publish(session)

      library.apply(AssetServicesSpec.ops(%([{"op":"rename_folder","folder":"texts/notes","name":"letters"}])))
      session.database.entry(guid).path.should eq("texts/letters/a.gnote")
      AssetLibrarySpec.publish(session)

      library.undo.should be_true
      AssetLibrarySpec.publish(session)
      library.undo.should be_true
      AssetLibrarySpec.publish(session)
      session.database.entry(guid).path.should eq("notes/a.gnote")
      JSON.parse(File.read(File.join(root, "assets", "menu.glinks")))["refs"][0].should eq("notes/a.gnote")

      expect_raises(Garnet::SceneData::Error) do
        library.apply(AssetServicesSpec.ops(%([{"op":"rename_folder","folder":"notes","name":"a/b"}])))
      end.domain_code.should eq("invalid_name")
      expect_raises(Garnet::SceneData::Error) do
        library.apply(AssetServicesSpec.ops(%([{"op":"move_folder","from":"nowhere","to":"x"}])))
      end.domain_code.should eq("unknown_folder")
      Dir.mkdir_p(File.join(root, "assets", "taken"))
      expect_raises(Garnet::SceneData::Error) do
        library.apply(AssetServicesSpec.ops(%([{"op":"move_folder","from":"notes","to":"taken"}])))
      end.domain_code.should eq("path_taken")
    end
  end

  it "labels assets in their sidecars, searchable with label:, and undoes it" do
    AssetLibrarySpec.with_project do |session, root|
      library = Garnet::Editor::AssetOperations.new(session)
      library.apply(AssetServicesSpec.ops(%([{"op":"set_labels","assets":["notes/*"],"add":["coast"," wip "]}])))
      session.database.find("label:coast").map(&.reference).should eq(["note.a", "note.b"])
      JSON.parse(File.read(File.join(root, "assets", "notes", "a.gnote.garnet.json")))["labels"].should eq(JSON.parse(%(["coast","wip"])))

      library.apply(AssetServicesSpec.ops(<<-JSON))
        [{"op":"set_labels","assets":["note.b"],"remove":["wip"]}, {"op":"replace_labels","asset":"note.a","labels":["hero"]}]
        JSON
      session.database.entry("note.b").labels.should eq(["coast"])
      session.database.entry("note.a").labels.should eq(["hero"])

      library.undo.should be_true
      session.database.entry("note.a").labels.should eq(["coast", "wip"])
      session.database.entry("note.b").labels.should eq(["coast", "wip"])
      library.undo.should be_true
      session.database.find("label:coast").should be_empty
    end
  end

  it "keeps import presets and collections in garnet.assets.json and applies presets as one settings transaction" do
    AssetLibrarySpec.with_project do |session, root|
      document = Garnet::Editor::AssetLibraryDocument::FILE
      session.transact("Presets", [Garnet::Editor::TransactionPart.new(document, AssetServicesSpec.ops(<<-JSON))])
        [{"op":"set_preset","name":"shout","kind":"library_note","title":"Shout","settings":{"mode":"loud","size":8}},
         {"op":"set_collection","name":"wip","query":"label:wip","title":"Work in progress"}]
        JSON
      session.save_all
      saved = JSON.parse(File.read(File.join(root, document)))
      # The preset keeps only what differs from the importer's defaults.
      saved["presets"]["shout"]["settings"].should eq(JSON.parse(%({"mode":"loud"})))
      saved["collections"]["wip"]["query"].should eq("label:wip")
      session.asset_library.document.presets("library_note").map(&.name).should eq(["shout"])

      bad = expect_raises(Garnet::SceneData::Error) do
        session.transact("Bad", [Garnet::Editor::TransactionPart.new(document, AssetServicesSpec.ops(
          %([{"op":"set_preset","name":"huge","kind":"library_note","settings":{"size":900}}])))])
      end
      bad.domain_code.should eq("invalid_preset")

      library = Garnet::Editor::AssetOperations.new(session)
      preview = library.plan(AssetServicesSpec.ops(%([{"op":"apply_preset","assets":["notes/*"],"preset":"shout"}])))
      preview[0]["settings"]["note.a"].should eq(JSON.parse(%({"mode":"loud"})))
      library.apply(AssetServicesSpec.ops(%([{"op":"apply_preset","assets":["notes/*"],"preset":"shout"}])))
      AssetServicesSpec.sidecar_settings(root, "notes/b.gnote").should eq(JSON.parse(%({"mode":"loud"})))
      AssetLibrarySpec.publish(session)
      AssetLibrarySpec.artifact_text(session, "note.b").should eq("BETA")

      expect_raises(Garnet::SceneData::Error) do
        library.apply(AssetServicesSpec.ops(%([{"op":"apply_preset","assets":["menu"],"preset":"shout"}])))
      end.domain_code.should eq("preset_kind")
      expect_raises(Garnet::SceneData::Error) do
        library.apply(AssetServicesSpec.ops(%([{"op":"apply_preset","assets":["note.a"],"preset":"nope"}])))
      end.domain_code.should eq("unknown_preset")

      library.undo.should be_true
      AssetLibrarySpec.publish(session)
      AssetLibrarySpec.artifact_text(session, "note.b").should eq("beta")
    end
  end

  it "compacts sidecars that repeat defaults without pinning them on the next edit" do
    AssetLibrarySpec.with_project do |session, root|
      library = Garnet::Editor::AssetOperations.new(session)
      session.database.pinned_defaults("note.a").sort!.should eq(["mode", "size"])
      plan = library.plan(AssetServicesSpec.ops(%([{"op":"compact_settings","assets":["notes/*"]}])))
      plan[0]["settings"]["note.a"].should eq(JSON.parse("{}"))
      library.apply(AssetServicesSpec.ops(%([{"op":"compact_settings","assets":["notes/*"]}])))
      AssetServicesSpec.sidecar_settings(root, "notes/a.gnote").should eq(JSON.parse("{}"))
      AssetLibrarySpec.publish(session)
      session.database.pinned_defaults("note.a").should be_empty

      # Editing one value afterwards keeps only that value.
      library.apply(AssetServicesSpec.ops(%([{"op":"set_settings","asset":"note.a","values":{"size":9}}])))
      AssetServicesSpec.sidecar_settings(root, "notes/a.gnote").should eq(JSON.parse(%({"size":9})))
      # Nothing left to compact is a no-op.
      library.apply(AssetServicesSpec.ops(%([{"op":"compact_settings","assets":["notes/*"]}])))[0]["settings"].as_h.should be_empty
    end
  end

  it "copies files dropped from outside into a folder and removes them on undo" do
    AssetLibrarySpec.with_project do |session, root|
      outside = File.join(Dir.tempdir, "garnet-drop-#{Random::Secure.hex(4)}")
      Dir.mkdir_p(File.join(outside, "pack"))
      File.write(File.join(outside, "c.gnote"), "gamma")
      File.write(File.join(outside, "pack", "d.gnote"), "delta")
      begin
        library = Garnet::Editor::AssetOperations.new(session)
        operations = [JSON::Any.new({"op" => JSON::Any.new("add_files"), "folder" => JSON::Any.new("notes"),
                                     "files" => JSON::Any.new([JSON::Any.new(File.join(outside, "c.gnote")),
                                                               JSON::Any.new(File.join(outside, "pack"))])})]
        library.plan(operations)[0]["folder"].should eq("notes")
        results = library.apply(operations)
        results[0]["paths"].as_a.map(&.as_s).should eq(["notes/c.gnote", "notes/pack"])
        AssetLibrarySpec.publish(session)
        AssetLibrarySpec.artifact_text(session, "notes/pack/d.gnote").should eq("delta")

        # Dropping the same file again picks a free name.
        library.apply(operations)[0]["paths"].as_a.map(&.as_s).should eq(["notes/c 2.gnote", "notes/pack 2"])
        AssetLibrarySpec.publish(session)
        library.undo.should be_true
        AssetLibrarySpec.publish(session)
        File.exists?(File.join(root, "assets", "notes", "c 2.gnote")).should be_false
        session.database.entry?("notes/c.gnote").should_not be_nil
        # Redo adds the removed copies back.
        library.redo.should be_true
        AssetLibrarySpec.publish(session)
        AssetLibrarySpec.artifact_text(session, "notes/pack 2/d.gnote").should eq("delta")

        missing = [JSON::Any.new({"op" => JSON::Any.new("add_files"), "folder" => JSON::Any.new("notes"),
                                  "files" => JSON::Any.new([JSON::Any.new(File.join(outside, "nope.gnote"))])})]
        expect_raises(Garnet::SceneData::Error) { library.apply(missing) }.domain_code.should eq("missing_file")
      ensure
        FileUtils.rm_rf(outside)
      end
    end
  end
end

describe Garnet::Editor::AssetValidation do
  it "reports problems with domain codes and quick fixes that resolve them" do
    AssetLibrarySpec.with_project do |session, root|
      File.write(File.join(root, "assets", "notes", "gone.gnote.garnet.json"), %({"guid":"#{UUID.random}","kind":"library_note"}))
      plugins = Garnet::Editor::PluginSet.discover
      problems = Garnet::Editor::AssetValidation.run(session.database, plugins)
      AssetServicesSpec.codes(problems).should eq([{"orphan_sidecar", "notes/gone.gnote.garnet.json"},
                                                   {"pinned_defaults", "notes/a.gnote"}, {"pinned_defaults", "notes/b.gnote"}])
      problems[0].severity.warning?.should be_true
      problems[1].asset.should eq("note.a")
      problems[1].validator.should eq("assets.sidecars")
      problems[1].domain.should eq("assets")

      library = Garnet::Editor::AssetOperations.new(session)
      problems.each do |problem|
        library.apply(problem.fixes.first.operations)
        AssetLibrarySpec.publish(session)
      end
      Garnet::Editor::AssetValidation.run(session.database, plugins).should be_empty

      File.write(File.join(root, "assets", "notes", "a.gnote"), "broken")
      session.refresh
      AssetLibrarySpec.publish(session)
      failed = Garnet::Editor::AssetValidation.run(session.database, plugins)
      AssetServicesSpec.codes(failed).should eq([{"import_failed", "notes/a.gnote"}])
      failed[0].message.should contain("The note is broken")
      failed[0].fixes[0].operations[0]["op"].should eq("reimport")
      Garnet::Editor::AssetValidation.filter(failed, "severity:error broken").size.should eq(1)
      Garnet::Editor::AssetValidation.filter(failed, "severity:note").should be_empty
    end
  end

  it "reports a failing validator as a problem instead of stopping" do
    AssetLibrarySpec.with_project do |session, _root|
      broken = AssetServicesSpec::Exploding.new(armed: true)
      problems = Garnet::Editor::AssetValidation.run(session.database, [{"spec.exploding", broken.as(Garnet::Editor::Validator)}])
      problems.map(&.code).should eq(["validator_failed"])
      problems[0].message.should contain("boom")
    end
  end

  it "leads the editor's problems with a refresh the session refused" do
    AssetLibrarySpec.with_project do |session, root|
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, AssetLibrarySpec.font, session.active.path,
        project_session: session)
      begin
        editor.frame(1200_f32, 800_f32)
        File.write(File.join(root, "assets", "menu.glinks"), %({"refs": ["notes/gone.gnote"]}))
        session.refresh
        expect_raises(Garnet::Editor::ImportFailure) { AssetLibrarySpec.publish(session) }
        problems = editor.mode_context.asset_problems
        problems.first.code.should eq("import_blocked")
        problems.first.severity.error?.should be_true
        problems.first.message.should contain("notes/gone.gnote")
      ensure
        editor.close
      end
    end
  end

  it "runs from the headless CLI: asset problems, and asset migrate to compact sidecars" do
    AssetLibrarySpec.with_project do |_session, root|
      File.write(File.join(root, "assets", "menu.glinks"), %({"refs": ["notes/a.gnote", "notes/missing.gnote"]}))
      status, result = AssetServicesSpec.headless(root, ["asset", "problems"])
      status.should eq(0)
      result["problems"].as_a.map(&.["code"].as_s).should eq(["unresolved_reference", "pinned_defaults", "pinned_defaults"])
      result["problems"][0]["severity"].should eq("error")
      result["problems"][1]["fixes"][0]["operations"][0]["op"].should eq("compact_settings")
      _, errors = AssetServicesSpec.headless(root, ["asset", "problems", "severity:error"])
      errors["total"].should eq(1)

      status, migrated = AssetServicesSpec.headless(root, ["asset", "migrate"])
      status.should eq(0)
      migrated["compacted"].as_a.map(&.as_s).should eq(["notes/a.gnote", "notes/b.gnote"])
      AssetServicesSpec.sidecar_settings(root, "notes/b.gnote").should eq(JSON.parse("{}"))
      _, after = AssetServicesSpec.headless(root, ["asset", "problems", "code:pinned_defaults"])
      after["total"].should eq(0)
    end
  end
end

module AssetServicesSpec
  # Raises when armed; the instance discovery makes is not.
  @[Garnet::Editor::Plugin(id: "spec.exploding")]
  class Exploding < Garnet::Editor::Validator
    def initialize(*, @armed : Bool = false)
    end

    def codes : Hash(String, String)
      {} of String => String
    end

    def validate(database : Garnet::Content::AssetDatabase, report : Garnet::Editor::ProblemReport) : Nil
      raise "boom" if @armed
    end
  end
end

describe Garnet::Editor::DocumentsTarget do
  it "edits one setting of several sidecars as one undoable transaction and reports mixed values" do
    AssetLibrarySpec.with_project do |session, _root|
      sidecars = ["note.a", "note.b"].map { |id| session.sidecar_reference(id) }
      target = Garnet::Editor::DocumentsTarget(String).path(session, sidecars, ["mode"],
        decode: ->(raw : JSON::Any?) { raw.try(&.as_s?) || "plain" },
        operations: ->(value : String) { [JSON.parse({op: "set", key: "mode", value: value}.to_json)] })
      target.mixed?.should be_false
      before = target.revision
      target.write("loud")
      target.revision.should_not eq(before)
      target.values.should eq(["loud", "loud"])
      session.transactions.last_undo.try(&.steps.size).should eq(2)

      session.transact("One", [Garnet::Editor::TransactionPart.new(sidecars[1], [JSON.parse(%({"op":"set","key":"mode","value":"plain"}))])])
      target.mixed?.should be_true
      target.read.should eq("loud")
      session.transactions.undo
      session.transactions.undo
      target.values.should eq(["plain", "plain"])
    end
  end
end

describe Garnet::Editor::AssetPreviewer do
  it "chooses the highest-priority previewer that shows an asset" do
    AssetLibrarySpec.with_project do |session, _root|
      set = Garnet::Editor::PluginSet.new
      set.add_plugin("assets.preview.image", "Garnet::Editor::AssetPreviewer", "assets", Garnet::Editor::ImagePreviewer.new)
      set.add_plugin("assets.preview.stage", "Garnet::Editor::AssetPreviewer", "assets", Garnet::Editor::StagePreviewer.new)
      database = session.database
      Garnet::Editor::AssetPreviewer.for(set, database, database.entry("level")).should be_a(Garnet::Editor::StagePreviewer)
      Garnet::Editor::AssetPreviewer.for(set, database, database.entry("note.a")).should be_nil
    end
  end

  it "previews a scene on a sandbox stage in the editor, closing the stage with the preview" do
    AssetLibrarySpec.with_project do |_session, root|
      factory = ->(_project : Garnet::Editor::Project) do
        registry = Garnet::SceneData::Registry.new
        Garnet::SceneData::Standard3D.register(registry)
        registry
      end
      session = Garnet::Editor::ProjectSession.new(Garnet::Editor::Project.open(root), factory)
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, AssetLibrarySpec.font, session.active.path,
        project_session: session)
      begin
        editor.frame(1200_f32, 800_f32)
        context = editor.mode_context
        preview = Garnet::Editor::StagePreviewer.new.open(context, session.database.entry("level"))
        editor.sandboxes.size.should eq(1)
        stage = editor.sandboxes.first
        stage.subjects.size.should eq(1)
        stage.running?.should be_true
        preview.view[Garnet::UI::Semantics].test_id.should eq("asset-preview-stage")
        preview.close
        editor.sandboxes.should be_empty
        context.load_image("/nonexistent.png").should be_nil
      ensure
        editor.close
        session.close
      end
    end
  end

  it "puts a model on a stage node with a Model 3D component" do
    registry = Garnet::SceneData::Registry.new
    Garnet::SceneData::Standard3D.register(registry)
    Garnet::SceneData::World3D.register(registry)
    registry.asset("props.crate", "model")
    stage = Garnet::Editor::SandboxStage.new(registry)
    root = File.join(Dir.tempdir, "garnet-preview-#{Random::Secure.hex(4)}")
    Dir.mkdir_p(root)
    begin
      File.write(File.join(root, "crate.glb"), "glb")
      File.write(File.join(root, "crate.glb.garnet.json"), %({"guid":"#{UUID.random}","kind":"model","id":"props.crate"}))
      database = Garnet::Content::AssetDatabase.new(root, persist_index: false)
      database.scan
      id = Garnet::Editor::StagePreviewer.place(stage, database.entry("props.crate"))
      stage.document.component_types(id).should contain("garnet.model3d")
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

describe "asset services over MCP" do
  it "validates assets and reads the asset library through the editor's MCP server" do
    AssetLibrarySpec.with_project do |session, _root|
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, AssetLibrarySpec.font, session.active.path,
        project_session: session)
      begin
        editor.frame(1200_f32, 800_f32)
        url = editor.start_mcp
        found = AssetLibrarySpec.mcp_call(editor, url, "validate_assets", {"query" => JSON::Any.new("code:pinned_defaults")})["structuredContent"]
        found["total"].should eq(2)
        fix = found["problems"][0]["fixes"][0]["operations"]
        AssetLibrarySpec.mcp_call(editor, url, "apply_asset_operations", {"operations" => fix})["isError"]?.try(&.as_bool).should_not be_true
        AssetLibrarySpec.mcp_call(editor, url, "validate_assets", {"limit" => JSON::Any.new(1_i64)})["structuredContent"]["problems"].as_a.size.should eq(1)

        library = AssetLibrarySpec.mcp_call(editor, url, "get_asset_library")["structuredContent"]
        library["document"].should eq("garnet.assets.json")
        library["library"]["presets"].as_h.should be_empty
        library["library"]["collections"].as_h.should be_empty
      ensure
        editor.close
      end
    end
  end
end
