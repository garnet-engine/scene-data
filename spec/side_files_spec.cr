require "spec"
require "file_utils"
require "uuid"
require "../src/garnet-scene-data/editor/headless"

module SideFilesSpec
  alias E = Garnet::Editor
  alias Data = Garnet::SceneData

  # A sample heavy-data kind: a height field whose JSON tree holds its name
  # and size, and whose samples live in a `.heights.bin` side file.
  class HeightField < Data::AssetDocument
    getter revision : UInt64 = 0_u64
    @name : String
    @heights : Bytes
    @undo = [] of {String, Bytes}
    @redo = [] of {String, Bytes}

    def initialize(source : String | JSON::Any)
      tree = source.is_a?(String) ? JSON.parse(source) : source
      @name = tree["name"]?.try(&.as_s?) || raise Data::Error.new("Height field needs a name", code: "missing_property", path: "name")
      @heights = Bytes.new(tree["size"]?.try(&.as_i?) || 0)
    end

    def kind : String
      "heightfield"
    end

    def heights : Bytes
      @heights
    end

    def tree : JSON::Any
      JSON::Any.new({"name" => JSON::Any.new(@name), "size" => JSON::Any.new(@heights.size.to_i64)})
    end

    def side_files : Hash(String, Bytes)
      @heights.empty? ? {} of String => Bytes : {".heights.bin" => @heights}
    end

    def load_side_files(files : Hash(String, Bytes)) : Nil
      return unless heights = files[".heights.bin"]?
      raise Data::Error.new("Heights do not match the size", code: "invalid_value", path: "size") unless heights.size == @heights.size
      @heights = heights.dup
    end

    # `{"op":"rename","name":N}`, `{"op":"raise","by":K}` (a payload-only
    # edit) and `{"op":"clear"}` (drops the samples, so the side file goes).
    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      if expected_revision && expected_revision != @revision
        raise Data::Error.new("Height field revision conflict", code: "revision_conflict")
      end
      name, heights = @name, @heights.dup
      operations.each do |operation|
        case operation["op"]?.try(&.as_s?)
        when "rename" then name = operation["name"].as_s
        when "raise"  then heights.map! { |height| height &+ operation["by"].as_i.to_u8 }
        when "clear"  then heights = Bytes.new(0)
        else               raise Data::Error.new("Unknown operation", code: "unknown_operation")
        end
      end
      @undo << {@name, @heights}
      @redo.clear
      @name, @heights = name, heights
      @revision += 1
      [] of JSON::Any
    end

    def validate : Nil
    end

    def undo : Bool
      return false unless state = @undo.pop?
      @redo << {@name, @heights}
      @name, @heights = state
      @revision += 1
      true
    end

    def redo : Bool
      return false unless state = @redo.pop?
      @undo << {@name, @heights}
      @name, @heights = state
      @revision += 1
      true
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end
  end

  class HeightFieldType < Data::DocumentType
    def kind : String
      "heightfield"
    end

    def side_files : Array(String)
      [".heights.bin"]
    end

    def open(registry : Data::Registry, source : String | JSON::Any) : Data::AssetDocument
      HeightField.new(source)
    end

    def document_schema(registry : Data::Registry, subschema : String? = nil) : JSON::Any
      JSON.parse(%({"type":"object"}))
    end

    def operations_schema(registry : Data::Registry) : JSON::Any
      JSON.parse(%({"type":"array"}))
    end
  end

  # A sample kind whose recorded takes live in a folder of side files,
  # `<main>.takes/<name>.flac`. Its type declares no side files: a mode
  # shard adds the pattern with `DocumentRegistry#register_side_files`.
  class Recording < Data::AssetDocument
    getter revision : UInt64 = 0_u64
    getter takes = {} of String => Bytes

    def initialize(source : String | JSON::Any)
    end

    def kind : String
      "recording"
    end

    def tree : JSON::Any
      JSON::Any.new({"takes" => JSON::Any.new(@takes.keys.sort!.map { |name| JSON::Any.new(name) })})
    end

    def side_files : Hash(String, Bytes)
      @takes.to_h { |name, bytes| {".takes/#{name}.flac", bytes} }
    end

    def load_side_files(files : Hash(String, Bytes)) : Nil
      files.each { |suffix, bytes| @takes[suffix.lchop(".takes/").rchop(".flac")] = bytes }
    end

    # `{"op":"record","take":N,"bytes":[...]}` and `{"op":"drop","take":N}`.
    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      operations.each do |operation|
        take = operation["take"].as_s
        case operation["op"].as_s
        when "record" then @takes[take] = Bytes.new(operation["bytes"].as_a.size) { |i| operation["bytes"][i].as_i.to_u8 }
        else               @takes.delete(take)
        end
      end
      @revision += 1
      [] of JSON::Any
    end

    def validate : Nil
    end

    def undo : Bool
      false
    end

    def redo : Bool
      false
    end

    def can_undo? : Bool
      false
    end

    def can_redo? : Bool
      false
    end
  end

  class RecordingType < Data::DocumentType
    def kind : String
      "recording"
    end

    def open(registry : Data::Registry, source : String | JSON::Any) : Data::AssetDocument
      Recording.new(source)
    end

    def document_schema(registry : Data::Registry, subschema : String? = nil) : JSON::Any
      JSON.parse(%({"type":"object"}))
    end

    def operations_schema(registry : Data::Registry) : JSON::Any
      JSON.parse(%({"type":"array"}))
    end
  end

  # Claims `.flac` files, as an audio format shard would.
  class FlacImporter < Garnet::Content::Importer
    def kind : String
      "audio"
    end

    def extensions : Array(String)
      [".flac"]
    end

    def version : Int32
      1
    end

    def import(source : Garnet::Content::Source, settings : JSON::Any, output : IO) : Nil
      output << source.open(&.gets_to_end)
    end
  end

  FACTORY = ->(_project : E::Project) { Data::Registry.new }

  def self.documents : Data::DocumentRegistry
    Data::DocumentRegistry.default
      .register(HeightFieldType.new)
      .register(RecordingType.new)
      .register_side_files("recording", [".takes/*.flac"])
  end

  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-side-files-#{Random::Secure.hex(8)}")
    assets = File.join(root, "assets")
    Dir.mkdir_p(assets)
    File.write(File.join(root, "garnet.project.json"), <<-JSON)
      {"schema":1,"name":"Side Files","app_id":"org.example.sidefiles","executable":"SideFiles","entry":"game.cr",
       "assets":{"roots":["assets"]},"scenes":{"paths":[],"start":"level"},
       "targets":{"desktop":{"platform":"desktop","backend":"gl"}}}
      JSON
    File.write(File.join(root, "game.cr"), %q(puts "ok"))
    File.write(File.join(assets, "level.json"), %({"version":1,"root":{"id":"level","children":[{"id":"hill","name":"Hill"}]}}))
    File.write(File.join(assets, "hills.json"), %({"name":"Hills","size":4}\n))
    File.write(File.join(assets, "voice.json"), %({"takes":[]}\n))
    {"level.json" => {"level", "scene"}, "hills.json" => {"hills", "heightfield"}, "voice.json" => {"voice", "recording"}}.each do |file, (id, kind)|
      File.write(File.join(assets, file + Garnet::Content::AssetDatabase::SIDECAR),
        {guid: UUID.random.to_s, kind: kind, id: id, settings: {} of String => String}.to_json)
    end
    yield root, assets
  ensure
    FileUtils.rm_rf(root) if root
  end

  def self.session(root : String) : E::ProjectSession
    E::ProjectSession.new(E::Project.open(File.join(root, "garnet.project.json")), FACTORY,
      importers: [FlacImporter.new] of Garnet::Content::Importer, documents: documents)
  end

  def self.record(take : String, bytes : Array(Int32)) : Array(JSON::Any)
    [JSON.parse({op: "record", take: take, bytes: bytes}.to_json)]
  end

  def self.raise_by(by : Int32) : Array(JSON::Any)
    [JSON.parse(%({"op":"raise","by":#{by}}))]
  end

  # Files in *dir* the commit machinery left behind.
  def self.leftovers(dir : String) : Array(String)
    Dir.children(dir).select(&.starts_with?(".garnet-"))
  end
end

describe Garnet::Editor::FileCommit do
  it "writes and removes several files together and leaves no temporary files" do
    dir = File.join(Dir.tempdir, "garnet-commit-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(dir)
    begin
      File.write(File.join(dir, "a.txt"), "old a")
      File.write(File.join(dir, "gone.txt"), "remove me")
      commit = Garnet::Editor::FileCommit.new
      commit.write(File.join(dir, "a.txt")) { |io| io << "new a" }
      commit.write(File.join(dir, "b.txt"), "new b".to_slice)
      commit.delete(File.join(dir, "gone.txt"))
      commit.delete(File.join(dir, "never.txt"))
      File.read(File.join(dir, "a.txt")).should eq("old a")
      commit.commit
      File.read(File.join(dir, "a.txt")).should eq("new a")
      File.read(File.join(dir, "b.txt")).should eq("new b")
      File.exists?(File.join(dir, "gone.txt")).should be_false
      SideFilesSpec.leftovers(dir).should be_empty
      expect_raises(ArgumentError) { commit.write(File.join(dir, "c.txt")) { } }
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "rolls back the files it replaced when a later one cannot be published" do
    dir = File.join(Dir.tempdir, "garnet-commit-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(File.join(dir, "blocked"))
    begin
      File.write(File.join(dir, "blocked", "keep.txt"), "a directory cannot be replaced by a file")
      File.write(File.join(dir, "a.txt"), "old a")
      File.write(File.join(dir, "gone.txt"), "old gone")
      commit = Garnet::Editor::FileCommit.new
      commit.write(File.join(dir, "a.txt")) { |io| io << "new a" }
      commit.write(File.join(dir, "new.txt")) { |io| io << "new file" }
      commit.delete(File.join(dir, "gone.txt"))
      commit.write(File.join(dir, "blocked")) { |io| io << "fails" }
      expect_raises(Exception) { commit.commit }
      File.read(File.join(dir, "a.txt")).should eq("old a")
      File.read(File.join(dir, "gone.txt")).should eq("old gone")
      File.exists?(File.join(dir, "new.txt")).should be_false
      Dir.exists?(File.join(dir, "blocked")).should be_true
      SideFilesSpec.leftovers(dir).should be_empty
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "changes nothing when content fails before the commit" do
    dir = File.join(Dir.tempdir, "garnet-commit-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(dir)
    begin
      File.write(File.join(dir, "a.txt"), "old a")
      commit = Garnet::Editor::FileCommit.new
      begin
        commit.write(File.join(dir, "a.txt")) { |io| io << "new a" }
        expect_raises(Exception, "no content") { commit.write(File.join(dir, "b.txt")) { raise "no content" } }
      ensure
        commit.discard
      end
      File.read(File.join(dir, "a.txt")).should eq("old a")
      Dir.children(dir).should eq(["a.txt"])
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "document side files" do
  it "frames payloads with the main file's revision" do
    io = IO::Memory.new
    Garnet::SceneData::SideFile.write(io, "abc123", Bytes[1, 2, 10, 3])
    Garnet::SceneData::SideFile.read(io.to_slice).should eq({"abc123", Bytes[1, 2, 10, 3]})
    expect_raises(Garnet::SceneData::Error, "Not a garnet side file") { Garnet::SceneData::SideFile.read("raw".to_slice) }
    expect_raises(ArgumentError) { Garnet::SceneData::SideFile.check_suffix("../escape") }
    expect_raises(ArgumentError) { Garnet::SceneData::SideFile.check_suffix(Garnet::Content::AssetDatabase::SIDECAR) }
    Garnet::SceneData::SideFile.check_suffix(".heights.bin")
  end

  it "saves payloads beside the main file, reloads them and notices payload-only edits" do
    SideFilesSpec.with_project do |root, assets|
      session = SideFilesSpec.session(root)
      begin
        file = session.document("hills")
        field = file.asset_document.as(SideFilesSpec::HeightField)
        field.heights.should eq(Bytes[0, 0, 0, 0])
        file.dirty?.should be_false
        field.apply_json(SideFilesSpec.raise_by(3))
        file.dirty?.should be_true
        session.save_document("hills")
        file.dirty?.should be_false
        main = File.read(File.join(assets, "hills.json"))
        stamped, payload = Garnet::SceneData::SideFile.read(File.open(File.join(assets, "hills.json.heights.bin"), "rb", &.getb_to_end))
        stamped.should eq(Garnet::Content.sha256(main))
        payload.should eq(Bytes[3, 3, 3, 3])
        SideFilesSpec.leftovers(assets).should be_empty
      ensure
        session.close
      end

      reopened = SideFilesSpec.session(root)
      begin
        reopened.document("hills").asset_document.as(SideFilesSpec::HeightField).heights.should eq(Bytes[3, 3, 3, 3])
        reopened.document("hills").asset_document.apply_json([JSON.parse(%({"op":"clear"}))])
        reopened.save_all
        File.exists?(File.join(assets, "hills.json.heights.bin")).should be_false
      ensure
        reopened.close
      end
    end
  end

  it "refuses a side file saved with another version of the main file" do
    SideFilesSpec.with_project do |root, assets|
      session = SideFilesSpec.session(root)
      begin
        session.document("hills").asset_document.apply_json(SideFilesSpec.raise_by(1))
        session.save_all
      ensure
        session.close
      end
      # As if a save stopped after the side files: the main file is older.
      File.write(File.join(assets, "hills.json"), %({"name":"Hills","size":4}\n))
      session = SideFilesSpec.session(root)
      begin
        error = expect_raises(Garnet::SceneData::Error, /another version of its main file/) { session.document("hills") }
        error.code.should eq("revision_conflict")
      ensure
        session.close
      end
    end
  end

  it "saves a transaction's documents together, or none of them" do
    SideFilesSpec.with_project do |root, assets|
      session = SideFilesSpec.session(root)
      begin
        parts = [
          Garnet::Editor::TransactionPart.new("hills", SideFilesSpec.raise_by(5)),
          Garnet::Editor::TransactionPart.new("level", [JSON.parse(%({"op":"rename","node":"hill","name":"Mound"}))]),
        ]
        transaction = session.transact("Raise hills", parts)
        # The scene changed on disk since it was opened, so it cannot be
        # saved, and the height field is not saved either.
        level = File.join(assets, "level.json")
        File.write(level, %({"version":1,"root":{"id":"level","children":[{"id":"hill","name":"Changed"}]}}))
        expect_raises(IO::Error, /changed on disk/) { session.save_transaction(transaction) }
        File.exists?(File.join(assets, "hills.json.heights.bin")).should be_false
        session.document("hills").dirty?.should be_true
        SideFilesSpec.leftovers(assets).should be_empty
      ensure
        session.close
      end
    end
  end

  it "applies a batch from the CLI and saves every document with its side files" do
    SideFilesSpec.with_project do |root, assets|
      batch = File.join(root, "batch.json")
      File.write(batch, {
        label:     "Raise and rename",
        documents: [
          {document: "hills", operations: [{op: "raise", by: 2}, {op: "rename", name: "Dunes"}]},
          {document: "level", operations: [{op: "rename", node: "hill", name: "Dune"}]},
        ],
      }.to_json)
      output, errors = IO::Memory.new, IO::Memory.new
      status = Garnet::Editor::Headless.run(["asset", "apply", "--batch", batch], root, SideFilesSpec::FACTORY,
        output, errors, documents: SideFilesSpec.documents)
      errors.to_s.should eq("")
      status.should eq(0)
      JSON.parse(File.read(File.join(assets, "hills.json")))["name"].should eq("Dunes")
      File.read(File.join(assets, "level.json")).should contain("Dune")
      _, payload = Garnet::SceneData::SideFile.read(File.open(File.join(assets, "hills.json.heights.bin"), "rb", &.getb_to_end))
      payload.should eq(Bytes[2, 2, 2, 2])
      SideFilesSpec.leftovers(assets).should be_empty
    end
  end
end

describe Garnet::SceneData::SideFile::Pattern do
  it "checks patterns and matches the side files they name" do
    pattern = Garnet::SceneData::SideFile::Pattern
    [".heights.bin", ".takes/*.flac", ".lods/lod*.glb", ".v*", ".a/b/*.png"].each { |source| pattern.new(source) }
    ["heights.bin", "../escape", ".takes/../x", ".*/a.png", ".a//b", ".a/./b", ".bad name",
     Garnet::Content::AssetDatabase::SIDECAR, ".x/*.garnet.json", ".a\\b"].each do |source|
      expect_raises(ArgumentError) { pattern.new(source) }
    end

    takes = pattern.new(".takes/*.flac")
    takes.wildcard?.should be_true
    takes.matches?(".takes/intro.flac").should be_true
    takes.matches?(".takes/.hidden.flac").should be_false
    takes.matches?(".takes/../x.flac").should be_false
    takes.matches?(".takes/a/b.flac").should be_false
    takes.matches?(".takes/intro.wav").should be_false
    takes.main_path("audio/voice.json.takes/intro.flac").should eq("audio/voice.json")
    takes.main_path(".takes/intro.flac").should be_nil
    takes.main_path("audio/intro.flac").should be_nil

    exact = pattern.new(".heights.bin")
    exact.wildcard?.should be_false
    exact.matches?(".heights.bin").should be_true
    exact.main_path("hills.json.heights.bin").should eq("hills.json")
    pattern.new(".v*.bin").main_path("hills.json.v2.bin").should eq("hills.json")

    Garnet::SceneData::SideFile.check_suffix(".takes/intro.flac")
    expect_raises(ArgumentError) { Garnet::SceneData::SideFile.check_suffix(".takes/*.flac") }
  end

  it "lists the side files on disk beside a main file" do
    dir = File.join(Dir.tempdir, "garnet-patterns-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(File.join(dir, "voice.json.takes"))
    begin
      main = File.join(dir, "voice.json")
      File.write(main, "{}")
      %w[b.flac a.flac notes.txt .hidden.flac].each { |name| File.write(File.join(dir, "voice.json.takes", name), "x") }
      Dir.mkdir_p(File.join(dir, "voice.json.takes", "nested.flac"))
      File.write(main + ".v1.bin", "x")
      File.write(File.join(dir, "other.json.v2.bin"), "x")
      pattern = Garnet::SceneData::SideFile::Pattern
      pattern.new(".takes/*.flac").existing(main).should eq([".takes/a.flac", ".takes/b.flac"])
      pattern.new(".v*.bin").existing(main).should eq([".v1.bin"])
      pattern.new(".v1.bin").existing(main).should eq([".v1.bin"])
      pattern.new(".missing/*.png").existing(main).should be_empty
      pattern.new(".heights.bin").existing(main).should be_empty
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

describe "side-file patterns registered per document kind" do
  it "joins a kind's declared patterns with those other shards register" do
    documents = Garnet::SceneData::DocumentRegistry.default.register(SideFilesSpec::HeightFieldType.new)
    documents.side_files("heightfield").map(&.source).should eq([".heights.bin"])
    documents.register_side_files("heightfield", [".erosion/*.bin", ".heights.bin"])
    documents.register_side_files("heightfield", [".erosion/*.bin"])
    documents.side_files("heightfield").map(&.source).should eq([".heights.bin", ".erosion/*.bin"])
    # Patterns can come before the kind's own registration.
    documents.register_side_files("recording", [".takes/*.flac"])
    documents.side_files("recording").map(&.source).should eq([".takes/*.flac"])
    documents.register(SideFilesSpec::RecordingType.new)
    documents.side_files("recording").map(&.source).should eq([".takes/*.flac"])
    documents.side_files("data").should be_empty
    expect_raises(ArgumentError) { documents.register_side_files("recording", ["../escape"]) }
  end

  it "saves, reloads and removes a folder of side files, which importers never claim" do
    SideFilesSpec.with_project do |root, assets|
      folder = File.join(assets, "voice.json.takes")
      session = SideFilesSpec.session(root)
      begin
        file = session.document("voice")
        file.as(Garnet::Editor::AssetFile).side_suffixes.should eq([".takes/*.flac"])
        file.asset_document.apply_json(SideFilesSpec.record("intro", [1, 2]) + SideFilesSpec.record("outro", [3]))
        session.save_document("voice")
        main = File.read(File.join(assets, "voice.json"))
        stamped, payload = Garnet::SceneData::SideFile.read(File.open(File.join(folder, "intro.flac"), "rb", &.getb_to_end))
        stamped.should eq(Garnet::Content.sha256(main))
        payload.should eq(Bytes[1, 2])
        Dir.children(folder).sort.should eq(["intro.flac", "outro.flac"])
        SideFilesSpec.leftovers(folder).should be_empty

        # The asset database leaves the takes out though `.flac` has an importer.
        File.write(File.join(assets, "music.flac"), "not a side file")
        session.database.scan
        session.database.entries.map(&.path).sort!.should eq(["hills.json", "level.json", "music.flac", "voice.json"])
        File.exists?(File.join(folder, "intro.flac" + Garnet::Content::AssetDatabase::SIDECAR)).should be_false
      ensure
        session.close
      end

      reopened = SideFilesSpec.session(root)
      begin
        recording = reopened.document("voice").asset_document.as(SideFilesSpec::Recording)
        recording.takes.should eq({"intro" => Bytes[1, 2], "outro" => Bytes[3]})
        recording.apply_json([JSON.parse(%({"op":"drop","take":"intro"}))])
        reopened.save_all
        Dir.children(folder).should eq(["outro.flac"])
        recording.apply_json([JSON.parse(%({"op":"drop","take":"outro"}))])
        reopened.save_all
        Dir.exists?(folder).should be_false
      ensure
        reopened.close
      end
    end
  end

  it "refuses a side file no pattern of the kind names" do
    SideFilesSpec.with_project do |root, assets|
      session = SideFilesSpec.session(root)
      begin
        session.document("voice").asset_document.apply_json(SideFilesSpec.record("../escape", [1]))
        expect_raises(ArgumentError, /do not declare side file/) { session.save_document("voice") }
        Dir.exists?(File.join(assets, "voice.json.takes")).should be_false
      ensure
        session.close
      end
    end
  end
end
