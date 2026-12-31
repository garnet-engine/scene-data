require "spec"
require "file_utils"
require "uuid"
require "http/client"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-scene-data/editor/workspace"
require "../src/garnet-scene-data/editor/mcp_tools"

module AssetLibrarySpec
  alias E = Garnet::Editor
  alias C = Garnet::Content

  # Text notes: a "mode" and "size" setting; imports fail while the text
  # says "broken".
  class NoteImporter < C::Importer
    def kind : String
      "library_note"
    end

    def extensions : Array(String)
      [".gnote"]
    end

    def settings_fields : Array(C::SettingField)
      [C::SettingField.new("mode", :choice, JSON::Any.new("plain"), label: "Mode", options: ["plain", "loud"]),
       C::SettingField.new("size", :integer, JSON::Any.new(8_i64), minimum: 1.0, maximum: 64.0)]
    end

    def import(source : C::Source, settings : JSON::Any, output : IO) : Nil
      text = source.open(&.gets_to_end)
      raise ArgumentError.new("The note is broken") if text.includes?("broken")
      output << (settings["mode"] == "loud" ? text.upcase : text)
    end

    # A swatch as wide as the note is long.
    def thumbnail(source : C::Source, settings : JSON::Any) : Bytes?
      width = source.open(&.gets_to_end).size.clamp(1, 32)
      Garnet::Graphics::Thumbnail.encode(Garnet::Graphics::Image.new(width, 2, Array(UInt8).new(width * 2 * 4, 200_u8)))
    end
  end

  # JSON documents whose "refs" name other assets.
  class LinkImporter < C::Importer
    def kind : String
      "library_links"
    end

    def extensions : Array(String)
      [".glinks"]
    end

    def dependencies(source : C::Source, settings : JSON::Any) : Array(String)
      JSON.parse(source.open(&.gets_to_end))["refs"].as_a.map(&.as_s)
    end
  end

  C::Importer.register(NoteImporter.new)
  C::Importer.register(LinkImporter.new)

  def self.font : Garnet::Text::FontFamily
    face = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
    Garnet::Text::FontFamily.new([face.as(Garnet::Text::Font)])
  end

  def self.factory : E::ProjectSession::RegistryFactory
    ->(_project : E::Project) { Garnet::SceneData::Registry.new }
  end

  # A project with a scene, two notes (one with ID `note.a`) and a links
  # document that names `notes/a.gnote` by path and `note.b` by ID.
  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-asset-library-#{Random::Secure.hex(6)}")
    assets = File.join(root, "assets")
    Dir.mkdir_p(File.join(assets, "notes"))
    File.write(File.join(root, "garnet.project.json"), {
      "schema" => 1, "name" => "Library", "app_id" => "org.example.library", "executable" => "Library",
      "entry" => "game.cr", "assets" => {"roots" => ["assets"]}, "scenes" => {"paths" => [] of String, "start" => "level"},
      "targets" => {"desktop" => {"platform" => "desktop", "backend" => "gl"}},
    }.to_json)
    File.write(File.join(root, "game.cr"), %q(puts "ok"))
    File.write(File.join(assets, "level.json"), %({"version":1,"root":{"id":"level"}}))
    sidecar(assets, "level.json", "scene", "level")
    File.write(File.join(assets, "notes", "a.gnote"), "alpha")
    sidecar(assets, "notes/a.gnote", "library_note", "note.a", %({"mode":"plain","size":8}))
    File.write(File.join(assets, "notes", "b.gnote"), "beta")
    sidecar(assets, "notes/b.gnote", "library_note", "note.b", %({"mode":"plain","size":8}))
    File.write(File.join(assets, "menu.glinks"), %({"refs": ["notes/a.gnote", "note.b"]}))
    sidecar(assets, "menu.glinks", "library_links", "menu")
    session = E::ProjectSession.new(E::Project.open(root), factory)
    yield session, root
  ensure
    session.try(&.close)
    FileUtils.rm_rf(root) if root
  end

  def self.sidecar(assets : String, path : String, kind : String, id : String, settings = "{}") : Nil
    File.write(File.join(assets, path + C::AssetDatabase::SIDECAR),
      %({"guid": "#{UUID.random}", "kind": "#{kind}", "id": "#{id}", "settings": #{settings}}))
  end

  # Polls until a background import publishes; raises its failure.
  def self.publish(session : E::ProjectSession) : Nil
    deadline = Time.instant + 10.seconds
    until session.poll
      raise "The import did not finish" if Time.instant > deadline
      sleep 2.milliseconds
    end
  end

  # Runs editor frames until the session's background import published.
  def self.settle(editor : E::Workspace, session : E::ProjectSession) : Nil
    deadline = Time.instant + 10.seconds
    while session.refreshing?
      raise "The import did not finish" if Time.instant > deadline
      editor.frame(1200_f32, 800_f32)
      sleep 2.milliseconds
    end
  end

  def self.artifact_text(session : E::ProjectSession, id : String) : String
    File.read(session.artifact(id).path)
  end

  def self.json(text : String) : JSON::Any
    JSON.parse(text)
  end

  def self.mcp_call(editor : E::Workspace, url : String, tool : String, arguments = {} of String => JSON::Any) : JSON::Any
    token = editor.mcp.try(&.token) || raise "MCP not started"
    body = {"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => {"name" => tool, "arguments" => arguments}}.to_json
    done = Channel(JSON::Any).new(1)
    spawn do
      response = HTTP::Client.post(url, headers: HTTP::Headers{"Content-Type" => "application/json", "Authorization" => "Bearer #{token}"},
        body: body)
      done.send(JSON.parse(response.body))
    end
    deadline = Time.instant + 10.seconds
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
end

describe Garnet::Editor::ImportSettingsDocument do
  it "edits settings with undoable operations checked by the importer" do
    document = Garnet::Editor::ImportSettingsType.new(AssetLibrarySpec::NoteImporter.new)
      .open(Garnet::SceneData::Registry.new, JSON.parse(%({"mode":"plain"}))).as(Garnet::Editor::ImportSettingsDocument)
    document.value("size").should eq(8)
    inverse = document.apply_json([AssetLibrarySpec.json(%({"op":"set","key":"mode","value":"loud"})),
                                   AssetLibrarySpec.json(%({"op":"set_platform","platform":"ios","key":"size","value":4}))])
    document.tree["mode"].should eq("loud")
    document.value("size", "ios").should eq(4)
    document.value("size", "desktop").should eq(8)
    document.revision.should eq(1)
    inverse.first["op"].should eq("replace")

    error = expect_raises(Garnet::SceneData::Error, /must be one of/) do
      document.apply_json([AssetLibrarySpec.json(%({"op":"set","key":"mode","value":"shouty"}))])
    end
    error.code.should eq("invalid_value")
    error.domain_code.should eq("invalid_setting")
    expect_raises(Garnet::SceneData::Error, /revision/) { document.apply_json([] of JSON::Any, 7_u64) }
    expect_raises(Garnet::SceneData::Error, /Unknown import settings operation/) do
      document.apply_json([AssetLibrarySpec.json(%({"op":"explode"}))])
    end

    document.apply_json([AssetLibrarySpec.json(%({"op":"unset_platform","platform":"ios","key":"size"}))])
    document.tree["platforms"]?.should be_nil
    document.undo.should be_true
    document.override("ios", "size").should eq(4)
    document.redo.should be_true
    document.undo.should be_true
    document.undo.should be_true
    document.tree["mode"].should eq("plain")
    document.can_undo?.should be_false
  end
end

describe Garnet::Editor::ProjectSession do
  it "imports new assets together and rolls back the group's sidecars on rejection" do
    AssetLibrarySpec.with_project do |session, root|
      files = %w[c d].map { |name| {"note.#{name}", "library_note", "notes/#{name}.gnote"} }
      paths = files.map { |item| File.join(root, "assets", item[2]) }
      File.write(paths.first, "charlie")
      File.write(paths.last, "broken")
      expect_raises(ArgumentError) { session.add_assets([files.first, files.first]) }
      existing = File.join(root, "assets/notes/a.gnote.garnet.json")
      contents = File.read(existing)
      expect_raises(IO::Error, /already tracked/) do
        session.add_assets([files.first, {"alias", "library_note", "notes/a.gnote"}])
      end
      File.read(existing).should eq(contents)
      session.add_assets(files)
      expect_raises(Garnet::Editor::ImportFailure) { AssetLibrarySpec.publish(session) }
      paths.each { |path| File.exists?(path + Garnet::Content::AssetDatabase::SIDECAR).should be_false }
      session.database.entry?("note.c").should be_nil
      File.write(paths.last, "delta")
      session.add_assets(files)
      AssetLibrarySpec.publish(session)
      AssetLibrarySpec.artifact_text(session, "note.c").should eq("charlie")
      AssetLibrarySpec.artifact_text(session, "note.d").should eq("delta")
    end
  end

  it "opens import settings as a document, saving the sidecar and reimporting" do
    AssetLibrarySpec.with_project do |session, root|
      reference = session.sidecar_reference("note.a")
      reference.should eq("notes/a.gnote.garnet.json")
      session.document(reference).should be(session.import_settings("note.a"))
      session.document_ids.should contain(reference)

      transaction = session.transact("Loud", [Garnet::Editor::TransactionPart.new(reference,
        [AssetLibrarySpec.json(%({"op":"set","key":"mode","value":"loud"}))])])
      session.saved?.should be_false
      expect_raises(IO::Error, /Apply or revert/) { session.refresh }
      session.transactions.undo
      session.import_settings("note.a").document.tree["mode"].should eq("plain")
      session.transactions.redo

      session.save_transaction(transaction)
      sidecar = JSON.parse(File.read(File.join(root, "assets", reference)))
      sidecar["settings"]["mode"].should eq("loud")
      sidecar["id"].should eq("note.a")
      session.reimport_requested?.should be_true
      AssetLibrarySpec.publish(session)
      session.reimport_requested?.should be_false
      AssetLibrarySpec.artifact_text(session, "note.a").should eq("ALPHA")
      session.database.entry("note.a").settings["mode"].should eq("loud")
      session.close_document(reference)
      session.open_document?(reference).should be_nil
    end
  end

  it "keeps an asset's last good artifact when its reimport fails" do
    AssetLibrarySpec.with_project do |session, root|
      AssetLibrarySpec.artifact_text(session, "note.a").should eq("alpha")
      File.write(File.join(root, "assets", "notes", "a.gnote"), "broken alpha")
      session.refresh
      AssetLibrarySpec.publish(session)
      guid = session.database.entry("note.a").guid
      session.import_failures[guid].should contain("The note is broken")
      AssetLibrarySpec.artifact_text(session, "note.a").should eq("alpha")
      session.import_error.should be_nil

      File.write(File.join(root, "assets", "notes", "a.gnote"), "alpha two")
      session.refresh
      AssetLibrarySpec.publish(session)
      session.import_failures.should be_empty
      AssetLibrarySpec.artifact_text(session, "note.a").should eq("alpha two")
    end
  end

  it "names an asset that never imported when the whole import fails" do
    AssetLibrarySpec.with_project do |session, root|
      File.write(File.join(root, "assets", "notes", "c.gnote"), "broken from the start")
      session.refresh
      failure = expect_raises(Garnet::Editor::ImportFailure, /Could not import/) { AssetLibrarySpec.publish(session) }
      failure.path.should eq("notes/c.gnote")
      session.import_error.should be(failure)
    end
  end
end

describe Garnet::Editor::AssetOperations do
  it "moves, renames, trashes and restores assets as undoable batches that keep references" do
    AssetLibrarySpec.with_project do |session, root|
      library = Garnet::Editor::AssetOperations.new(session)
      guid = session.database.entry("note.a").guid
      plan = library.plan([AssetLibrarySpec.json(%({"op":"move","asset":"note.a","to":"archive/a.gnote"}))])
      plan[0]["fixes"].as_a.map { |fix| {fix["owner_path"].as_s, fix["to"].as_s} }.should eq([{"menu.glinks", "archive/a.gnote"}])
      # Planning reports the same domain errors applying would.
      taken = expect_raises(Garnet::SceneData::Error, /already exists/) do
        library.plan([AssetLibrarySpec.json(%({"op":"move","asset":"note.a","to":"menu.glinks"}))])
      end
      taken.domain_code.should eq("path_taken")
      expect_raises(Garnet::SceneData::Error) do
        library.plan([AssetLibrarySpec.json(%({"op":"move","asset":"nothing","to":"x.gnote"}))])
      end.domain_code.should eq("unknown_asset")

      results = library.apply([AssetLibrarySpec.json(%({"op":"move","asset":"note.a","to":"archive/a.gnote"}))])
      results[0]["path"].should eq("archive/a.gnote")
      library.revision.should eq(1)
      JSON.parse(File.read(File.join(root, "assets", "menu.glinks")))["refs"][0].should eq("archive/a.gnote")
      session.refreshing?.should be_true
      expect_raises(Garnet::SceneData::Error, /importing/) do
        library.apply([AssetLibrarySpec.json(%({"op":"rename","asset":"note.a","name":"z.gnote"}))])
      end
      AssetLibrarySpec.publish(session)
      session.database.entry("menu").unresolved.should be_empty

      library.undo.should be_true
      AssetLibrarySpec.publish(session)
      session.database.entry(guid).path.should eq("notes/a.gnote")
      JSON.parse(File.read(File.join(root, "assets", "menu.glinks")))["refs"][0].should eq("notes/a.gnote")
      library.redo.should be_true
      AssetLibrarySpec.publish(session)
      session.database.entry(guid).path.should eq("archive/a.gnote")

      library.apply([AssetLibrarySpec.json(%({"op":"rename","asset":"note.a","name":"first.gnote"}))], label: "Rename note")
      library.undo_label.should eq("Rename note")
      AssetLibrarySpec.publish(session)
      session.database.entry("note.a").path.should eq("archive/first.gnote")

      in_use = expect_raises(Garnet::SceneData::Error, /used by menu/) do
        library.apply([AssetLibrarySpec.json(%({"op":"trash","asset":"note.b"}))])
      end
      in_use.domain.should eq("assets")
      in_use.domain_code.should eq("asset_in_use")
      plan = library.plan([AssetLibrarySpec.json(%({"op":"trash","asset":"note.b"}))])
      plan[0]["dependents"].as_a.map(&.["id"].as_s).should eq(["menu"])

      trashed = library.apply([AssetLibrarySpec.json(%({"op":"trash","asset":"note.b","force":true}))])
      # The menu now names a missing asset, so the project can't import
      # until the note comes back; the session keeps what it had.
      expect_raises(Garnet::Editor::ImportFailure, /Missing asset dependency note.b/) { AssetLibrarySpec.publish(session) }
      session.database.entry?("note.b").should be_nil
      File.exists?(File.join(root, ".garnet", "trash", trashed[0]["guid"].as_s, "b.gnote")).should be_true
      library.undo.should be_true
      AssetLibrarySpec.publish(session)
      session.database.entry("note.b").path.should eq("notes/b.gnote")
    end
  end

  it "reports domain error codes and rolls back a failing batch" do
    AssetLibrarySpec.with_project do |session, root|
      library = Garnet::Editor::AssetOperations.new(session)
      unknown = expect_raises(Garnet::SceneData::Error) { library.apply([AssetLibrarySpec.json(%({"op":"move","asset":"nope","to":"x.gnote"}))]) }
      unknown.domain_code.should eq("unknown_asset")
      taken = expect_raises(Garnet::SceneData::Error) { library.apply([AssetLibrarySpec.json(%({"op":"move","asset":"note.a","to":"notes/b.gnote"}))]) }
      taken.domain_code.should eq("path_taken")
      named = expect_raises(Garnet::SceneData::Error) { library.apply([AssetLibrarySpec.json(%({"op":"rename","asset":"note.a","name":"a/b.gnote"}))]) }
      named.domain_code.should eq("invalid_name")
      gone = expect_raises(Garnet::SceneData::Error) { library.apply([AssetLibrarySpec.json(%({"op":"restore","guid":"missing"}))]) }
      gone.domain_code.should eq("not_in_trash")
      expect_raises(Garnet::SceneData::Error, /Unknown asset operation/) { library.apply([AssetLibrarySpec.json(%({"op":"melt"}))]) }
      expect_raises(Garnet::SceneData::Error, /revision/) do
        library.apply([AssetLibrarySpec.json(%({"op":"reimport","assets":["note.a"]}))], revision: 3_u64)
      end

      # The second move fails, so the first is reverted.
      expect_raises(Garnet::SceneData::Error) do
        library.apply([AssetLibrarySpec.json(%({"op":"move","asset":"note.a","to":"moved/a.gnote"})),
                       AssetLibrarySpec.json(%({"op":"move","asset":"note.b","to":"menu.glinks"}))])
      end
      session.database.entry("note.a").path.should eq("notes/a.gnote")
      File.exists?(File.join(root, "assets", "moved", "a.gnote")).should be_false
      library.can_undo?.should be_false

      session.transact("Loud", [Garnet::Editor::TransactionPart.new(session.sidecar_reference("note.a"),
        [AssetLibrarySpec.json(%({"op":"set","key":"mode","value":"loud"}))])])
      busy = expect_raises(Garnet::SceneData::Error, /Save open/) do
        library.apply([AssetLibrarySpec.json(%({"op":"trash","asset":"note.a","force":true}))])
      end
      busy.domain_code.should eq("busy")
    end
  end

  it "changes import settings of matching assets as one undo step" do
    AssetLibrarySpec.with_project do |session, _root|
      library = Garnet::Editor::AssetOperations.new(session)
      preview = library.plan([AssetLibrarySpec.json(%({"op":"set_settings","assets":["notes/*"],"values":{"mode":"loud"}}))])
      preview[0]["settings"]["note.b"]["mode"].should eq("loud")
      session.import_settings("note.b").document.tree["mode"].should eq("plain")

      library.apply([AssetLibrarySpec.json(%({"op":"set_settings","assets":["notes/*"],"values":{"mode":"loud"}})),
                     AssetLibrarySpec.json(%({"op":"set_platform_override","assets":["note.a"],"platform":"ios","values":{"size":2}}))])
      session.saved?.should be_true
      AssetLibrarySpec.publish(session)
      AssetLibrarySpec.artifact_text(session, "note.b").should eq("BETA")
      session.database.entry("note.a").settings["platforms"]["ios"]["size"].should eq(2)

      invalid = expect_raises(Garnet::SceneData::Error) do
        library.apply([AssetLibrarySpec.json(%({"op":"set_settings","assets":["note.a"],"values":{"size":900}}))])
      end
      invalid.domain_code.should eq("invalid_setting")

      library.undo.should be_true
      AssetLibrarySpec.publish(session)
      AssetLibrarySpec.artifact_text(session, "note.b").should eq("beta")
      session.database.entry("note.a").settings["platforms"]?.should be_nil
    end
  end

  it "reimports on the job runner and reports import status" do
    AssetLibrarySpec.with_project do |session, root|
      library = Garnet::Editor::AssetOperations.new(session)
      entry = session.database.entry("note.a")
      library.status(entry)["state"].should eq("imported")
      library.status(session.database.entry("level"))["state"].should eq("imported")
      details = library.details(entry)
      details["used_by"].as_a.map(&.["id"].as_s).should eq(["menu"])
      details["sidecar"].should eq("notes/a.gnote.garnet.json")

      File.write(File.join(root, "assets", "notes", "a.gnote"), "broken")
      session.refresh
      AssetLibrarySpec.publish(session)
      failed = library.status(session.database.entry("note.a"))
      failed["state"].should eq("failed")
      failed["message"].should eq("The note is broken")
      failed["last_good"].should be_true

      File.write(File.join(root, "assets", "notes", "a.gnote"), "fixed")
      session.refresh
      AssetLibrarySpec.publish(session)
      jobs = Garnet::Editor::JobRunner.new
      before = library.revision
      job = library.reimport_in_background(jobs, ["note.a", "level"])
      deadline = Time.instant + 10.seconds
      until job.finished?
        raise "The reimport did not finish" if Time.instant > deadline
        jobs.poll
        sleep 2.milliseconds
      end
      job.state.succeeded?.should be_true
      job.result.should eq([] of String)
      library.revision.should eq(before + 1)
      library.status(session.database.entry("note.a"))["state"].should eq("imported")
    end
  end
end

describe Garnet::Editor::ThumbnailCache do
  it "makes thumbnails on the job runner and keeps them by source and settings" do
    AssetLibrarySpec.with_project do |session, root|
      jobs = Garnet::Editor::JobRunner.new
      cache = Garnet::Editor::ThumbnailCache.new(jobs, capacity: 2)
      database = session.database
      cache.state(database, "note.a").unknown?.should be_true
      cache.texture(database, "note.a").should be_nil
      cache.state(database, "note.a").pending?.should be_true
      cache.texture(database, "note.a").should be_nil
      deadline = Time.instant + 10.seconds
      until cache.state(database, "note.a").ready?
        raise "No thumbnail" if Time.instant > deadline
        jobs.poll
        sleep 2.milliseconds
      end
      cache.revision.should eq(1)
      texture = cache.texture(database, "note.a") || fail "no texture"
      texture.width.should eq(5)
      # Nothing asked for the scene's thumbnail yet.
      cache.state(database, "level").ready?.should be_false
      jobs.jobs.size.should eq(1)

      File.write(File.join(root, "assets", "notes", "a.gnote"), "a longer note")
      database.scan
      cache.state(database, "note.a").unknown?.should be_true
    end
  end
end

describe Garnet::Editor::AssetPicker do
  it "routes a request to the provider mode and the answer back to the field" do
    commands = Garnet::Editor::Commands.new
    switched = [] of String
    context = Garnet::Editor::ModeContext.new(commands, Garnet::Editor::PluginSet.new, Garnet::Editor::Extensions.new,
      AssetLibrarySpec.font, switch: ->(id : String) { switched << id; nil })
    chosen = [] of String
    picker = context.asset_picker
    picker.provider = "assets"
    request = context.pick_asset("Mesh of crate", kinds: ["model"]) { |reference| chosen << reference }
    switched.should eq(["assets"])
    picker.pending.should be(request)
    request.accepts?("model").should be_true
    request.accepts?("texture").should be_false
    revision = picker.revision
    expect_raises(ArgumentError, /needs model, not texture/) { picker.choose("hero", "texture") }
    picker.choose("crate", "model").should be(request)
    chosen.should eq(["crate"])
    picker.pending.should be_nil
    picker.revision.should be > revision

    picker.request("Any", origin: "scenes") { |reference| chosen << reference }
    context.cancel_asset_pick
    switched.should eq(["assets", "scenes"])
    picker.pending.should be_nil
    context.choose_asset("crate").should be_false
  end
end

describe "asset library tools" do
  it "runs the asset commands of the headless CLI" do
    AssetLibrarySpec.with_project do |_session, root|
      run = ->(args : Array(String)) do
        output, error = IO::Memory.new, IO::Memory.new
        status = Garnet::Editor::Headless.run(args, root, AssetLibrarySpec.factory, output, error)
        {status, error.to_s.empty? ? JSON.parse(output.to_s) : JSON.parse(error.to_s)}
      end
      status, found = run.call(["asset", "find", "kind:library_note in:notes"])
      status.should eq(0)
      found.as_a.map(&.["id"].as_s).should eq(["note.a", "note.b"])

      file = File.join(root, "ops.json")
      File.write(file, %([{"op":"rename","asset":"note.a","name":"renamed.gnote"}]))
      status, planned = run.call(["asset", "operations", file, "--dry-run"])
      status.should eq(0)
      planned["plan"][0]["to"].should eq("notes/renamed.gnote")
      File.exists?(File.join(root, "assets", "notes", "a.gnote")).should be_true
      status, applied = run.call(["asset", "operations", file])
      status.should eq(0)
      applied["results"][0]["path"].should eq("notes/renamed.gnote")
      JSON.parse(File.read(File.join(root, "assets", "menu.glinks")))["refs"][0].should eq("notes/renamed.gnote")
    end
  end

  it "searches, inspects and changes the library through the editor's MCP server" do
    AssetLibrarySpec.with_project do |session, _root|
      editor = Garnet::Editor::Workspace.new(session.active.document.to_json, AssetLibrarySpec.font, session.active.path,
        project_session: session)
      begin
        editor.frame(1200_f32, 800_f32)
        url = editor.start_mcp
        found = AssetLibrarySpec.mcp_call(editor, url, "find_assets", {"query" => JSON::Any.new("kind:library_note")})["structuredContent"]
        found["total"].should eq(2)
        found["assets"][0]["status"]["state"].should eq("imported")

        asset = AssetLibrarySpec.mcp_call(editor, url, "get_asset", {"asset" => JSON::Any.new("note.a")})["structuredContent"]
        asset["used_by"][0]["id"].should eq("menu")
        asset["settings_schema"]["properties"]["mode"]["enum"].size.should eq(2)
        missing = AssetLibrarySpec.mcp_call(editor, url, "get_asset", {"asset" => JSON::Any.new("nope")})
        missing["isError"].should be_true
        missing["structuredContent"]["domain_code"].should eq("unknown_asset")

        operations = JSON.parse(%([{"op":"move","asset":"note.b","to":"archive/b.gnote"}]))
        plan = AssetLibrarySpec.mcp_call(editor, url, "plan_asset_operations", {"operations" => operations})["structuredContent"]["plan"]
        plan[0]["to"].should eq("archive/b.gnote")
        applied = AssetLibrarySpec.mcp_call(editor, url, "apply_asset_operations",
          {"operations" => operations, "revision" => JSON::Any.new(0_i64)})["structuredContent"]
        applied["revision"].should eq(1)
        session.database.entry("note.b").path.should eq("archive/b.gnote")
        AssetLibrarySpec.settle(editor, session)
        AssetLibrarySpec.mcp_call(editor, url, "undo_asset_operations")["structuredContent"]["undone"].should be_true
        session.database.entry("note.b").path.should eq("notes/b.gnote")
        AssetLibrarySpec.settle(editor, session)
        AssetLibrarySpec.mcp_call(editor, url, "redo_asset_operations")["structuredContent"]["redone"].should be_true
        AssetLibrarySpec.mcp_call(editor, url, "list_trashed_assets")["structuredContent"]["trashed"].as_a.should be_empty
      ensure
        editor.close
      end
    end
  end
end
