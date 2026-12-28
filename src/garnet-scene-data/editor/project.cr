require "file_utils"
require "garnet-cli/project"
require "garnet-content"
require "../../garnet-scene-data"
require "../material_assets"
require "../scene_thumbnail"
require "./file_commit"
require "./material_preflight"

module Garnet::Editor
  # Asset kinds stored as data documents (see `SceneData::DataDocument`).
  DATA_KINDS = {"data", SceneData::MaterialAssets::KIND}

  # An imported asset: the cached artifact and the revisions it was made from.
  record Artifact, path : String, revision : String, source_revision : String

  # A build Workshop offers for one `garnet.project.json` target.
  #
  # Each desktop target gives a development build, a release build and a
  # macOS bundle. iOS targets give a development and a release app. Executable
  # builds can be launched by Play; bundles and iOS apps cannot.
  record BuildProfile, id : String, target : String, release : Bool, bundle : Bool, ios : Bool do
    # Reports whether this profile makes an app bundle rather than an executable Play can start.
    def packaged? : Bool
      bundle || ios
    end

    # Returns a short label for menus, such as `desktop-gl · Release`.
    def label : String
      "#{target} · #{bundle ? "Bundle" : (release ? "Release" : "Development")}"
    end
  end

  # An asset that `Project#prepare` could not import (with no earlier good
  # import to fall back on), or whose dependency is missing: names the
  # asset so tools can show the failure beside it.
  class ImportFailure < IO::Error
    # The asset's GUID, reference (logical ID or GUID) and asset path.
    getter guid : String, reference : String, path : String

    def initialize(message : String, entry : Content::AssetDatabase::Entry, *, cause : Exception? = nil)
      @guid, @reference, @path = entry.guid, entry.reference, entry.path
      super(message, cause: cause)
    end
  end

  # An editor view of a `garnet.project.json` (see docs/project.md).
  #
  # The project file is parsed by the same code as the `garnet` CLI, so the
  # editor and command-line builds agree on targets, entry points and content
  # roots. The editable assets live in the first `assets.roots` directory (the
  # project directory when there are none) and are tracked by a
  # `Content::AssetDatabase`, whose sidecars hold each asset's GUID, kind,
  # optional logical ID and import settings. `scenes.start` names the startup
  # scene by logical ID, GUID or asset path.
  #
  # Derived artifacts, recovery drafts, build outputs and workspace layout
  # live under the project's `.garnet` directory. Construct a fresh `Project`
  # to pick up edits to the project file itself.
  class Project
    # Returns the absolute path of `garnet.project.json`.
    getter path : String
    # Returns the absolute project directory.
    getter root : String
    # Returns the parsed project file.
    getter definition : CLI::Project
    # Returns the absolute directory tracked by the asset database.
    getter asset_root : String
    getter profiles : Array(BuildProfile)

    # Opens a project file, or the `garnet.project.json` inside a directory.
    def self.open(path : String) : self
      file = Dir.exists?(path) ? File.join(path, CLI::Project::FILENAME) : path
      file = File.realpath(file)
      new(file, CLI::Project.parse(File.read(file), File.dirname(file), file))
    rescue error : File::Error
      raise IO::Error.new("Cannot read #{path}: #{error.message}", cause: error)
    end

    protected def initialize(@path : String, @definition : CLI::Project)
      @root = File.dirname(@path)
      @asset_root = File.realpath(@definition.asset_roots.first?.try { |relative| local_path(relative) } || @root)
      @profiles = @definition.targets.values.flat_map do |target|
        if target.ios?
          [BuildProfile.new(target.name, target.name, false, false, true),
           BuildProfile.new("#{target.name}-release", target.name, true, false, true)]
        else
          [BuildProfile.new(target.name, target.name, false, false, false),
           BuildProfile.new("#{target.name}-release", target.name, true, false, false),
           BuildProfile.new("#{target.name}-bundle", target.name, true, true, false)]
        end
      end
      # Offer the default target first.
      @profiles.sort_by! { |profile| profile.target == @definition.default_target ? 0 : 1 }
    end

    def name : String
      definition.name
    end

    def profile(id : String) : BuildProfile
      @profiles.find(&.id.==(id)) || raise ArgumentError.new("Unknown build profile #{id}")
    end

    # Opens the asset database with the scene importer for *registry* and any extra *importers*.
    #
    # With *documents*, the database leaves out the side files of their kinds
    # (`SceneData::DocumentRegistry#side_file?`), so no importer claims them.
    def database(registry : SceneData::Registry, importers : Enumerable(Content::Importer) = [] of Content::Importer,
                 documents : SceneData::DocumentRegistry? = nil) : Content::AssetDatabase
      database = Content::AssetDatabase.new(asset_root, cache: local_path(".garnet/artifacts"))
      if documents
        root = database.root
        database.ignore { |path| documents.side_file?(root, path) }
      end
      database.register(SceneData::SceneImporter.new(registry))
      database.register(SceneData::DataImporter.new(registry))
      database.register(SceneData::MaterialImporter.new(registry))
      database.register(SceneData::MaterialProgramImporter.new)
      {SceneData::MaterialGraphImporter.new(registry), SceneData::MaterialFunctionImporter.new(registry), SceneData::ShaderImporter.new(registry)}.each do |imp|
        database.register(imp) unless importers.any? { |importer| importer.kind == imp.kind }
      end
      # Data imports check typed asset fields against this database.
      registry.asset_database = database
      importers.each { |importer| database.register(importer) }
      unless importers.any? { |importer| importer.kind == SceneData::AnimClipDocument::KIND }
        if clip_imp = SceneData::AnimClipDocumentType.new.importer(registry)
          database.register(clip_imp)
        end
      end
      unless importers.any? { |importer| importer.kind == SceneData::AnimGraphDocument::KIND }
        if graph_imp = SceneData::AnimGraphDocumentType.new.importer(registry)
          database.register(graph_imp)
        end
      end
      # The format shards this build links (textures, models, fonts, ...).
      database.register_defaults
      database
    end

    # Returns the reference of the startup scene.
    def startup(database : Content::AssetDatabase) : String
      if start = definition.start_scene
        entry = database.entry?(start) || database.entry?(start_path(start)) ||
                raise ArgumentError.new("Startup scene #{start} is not a tracked asset")
        raise ArgumentError.new("Startup asset #{start} is not a scene") unless entry.kind == "scene"
        entry.reference
      else
        database.entries("scene").first?.try(&.reference) || raise ArgumentError.new("#{name} has no scene assets")
      end
    end

    # Scans *database* and imports every tracked asset. Call on a worker when
    # integrating into a UI. Artifacts are immutable and content-addressed, so
    # a failure leaves previously returned artifact paths usable.
    #
    # Raises `IO::Error` (an `ImportFailure` naming the asset) for a rejected
    # source that never imported cleanly, a symlinked path or a missing
    # dependency. A source whose new import fails while an earlier good
    # artifact is cached uses that artifact instead, and
    # `Content::AssetDatabase#import_status` reports the failure. References that
    # *registry* supplies itself (`Registry#asset`, built-in scene assets)
    # are not missing.
    def prepare(database : Content::AssetDatabase, registry : SceneData::Registry? = nil) : Hash(String, Artifact)
      register_project_files(registry) if registry
      database.scan
      register_material_graph_schemas(registry, database) if registry
      entries = database.entries
      entries.each do |entry|
        local_path(Path.new(asset_root).join(entry.path).relative_to(root).to_posix.to_s)
        missing = entry.unresolved.find do |reference|
          next false if registry && (registry.asset_kind?(reference) || registry.scene_assets.includes?(reference))
          !resolve_asset_file?(reference)
        end
        if missing
          raise ImportFailure.new("Missing asset dependency #{missing} of #{entry.reference} (#{entry.path})", entry)
        end
      end
      entries.to_h do |entry|
        artifact = begin
          # An asset whose reimport fails keeps its last good artifact; the
          # failure stays in `Content::AssetDatabase#import_status`.
          database.artifact(entry.guid, fallback: true)
        rescue error : Exception
          raise ImportFailure.new("Could not import #{entry.reference} (#{entry.path}): #{error.message}", entry, cause: error)
        end
        {entry.reference, Artifact.new(artifact.path, artifact.revision, entry.revision)}
      end
    end

    # Registers the prepared scene artifacts with *registry* by reference,
    # links *registry* to *database*, and registers project media files under
    # `assets/` (models, LUTs, skyboxes, textures) so typed asset fields and
    # inspector asset pickers validate and discover them automatically.
    def register_assets(registry : SceneData::Registry, database : Content::AssetDatabase, artifacts : Hash(String, Artifact)) : Nil
      database.entries("scene").each do |entry|
        registry.scene_asset(entry.reference, File.read(artifacts[entry.reference].path))
      end
      registry.asset_database = database
      register_material_graph_schemas(registry, database)
      register_project_files(registry)
    end

    # Registers dynamic `garnet.material_asset.<ref>` schemas for tracked
    # `.matgraph.json` and `.slang` assets so `.material.json` instances of
    # them validate and inherit reflected parameters.
    private def register_material_graph_schemas(registry : SceneData::Registry, database : Content::AssetDatabase) : Nil
      database.entries(SceneData::MaterialProgram::KIND).each do |entry|
        begin
          path = local_path(Path.new(asset_root).join(entry.path).relative_to(root).to_posix.to_s)
          SceneData::MaterialProgram.load(File.read(path), registry)
        rescue error
          raise ImportFailure.new("Could not load #{entry.reference}: #{error.message}", entry, cause: error)
        end
      end
      functions = material_functions(database)
      material_sources(database).each do |entry|
        compiled = analyze_material_source(entry, functions)
        label = entry.kind == SceneData::ShaderDocument::KIND ? "Shader Material" : "Material"
        SceneData::MaterialAssets.register_graph_schema(registry, entry.reference, compiled.schema_fields, render_defaults: compiled.render_defaults,
          label: "#{entry.reference} #{label}")
      rescue SceneData::Error | IO::Error
      end
    end

    private def material_sources(database)
      database.entries(SceneData::MaterialGraphDocument::KIND) + database.entries(SceneData::ShaderDocument::KIND)
    end

    private def material_functions(database)
      functions = {} of String => SceneData::MaterialFunctionDocument
      database.entries(SceneData::MaterialFunctionDocument::KIND).each do |entry|
        doc = SceneData::MaterialFunctionDocument.new(File.read(local_asset_path(entry.path)))
        functions[entry.path] = functions[entry.reference] = doc
      rescue SceneData::Error | IO::Error
        # The graph compiler diagnoses missing functions at their call sites.
      end
      functions
    end

    private def analyze_material_source(entry, functions)
      source = File.read(local_asset_path(entry.path))
      if entry.kind == SceneData::ShaderDocument::KIND
        shader = SceneData::ShaderDocument.new(source)
        SceneData::MaterialGraphCompiler.compile_slang(shader.source, id: entry.reference, domain: shader.domain)
      else
        graph = SceneData::MaterialGraphDocument.new(source)
        SceneData::MaterialGraphCompiler.compile(graph, id: entry.reference, functions: functions)
      end
    end

    # Check saved sources, never the live preview registry. An unused draft
    # needs no bake. A standalone compiled program needs no source checkout.
    def validate_material_bakes(database : Content::AssetDatabase, registry : SceneData::Registry? = nil, *, manifest : String? = nil) : Nil
      sources = material_sources(database)
      check = MaterialPreflight.new(registry)
      programs = check.registry
      programs.asset_database = database
      materials = database.entries(SceneData::MaterialAssets::KIND)
      unless materials.empty?
        register_project_files(programs)
        registry.try &.asset_ids("texture").each do |id|
          programs.asset(id, "texture") unless programs.asset_kind?(id)
        end
      end
      database.entries(SceneData::MaterialProgram::KIND).each do |entry|
        check.program(entry.path, File.read(local_asset_path(entry.path)))
      end
      materials.each do |entry|
        check.material(entry.reference, entry.path, File.read(local_asset_path(entry.path)))
      end
      schemas = check.schemas
      functions = material_functions(database)
      sources.each do |entry|
        id = entry.reference
        if programs.material_bakes.has_key?(id)
          result = analyze_material_source(entry, functions)
          next if result.ok? && programs.material_bakes[id] == SceneData::MaterialProgram.source_key(result)
          reason = "out of date"
          code = "stale_bake"
        else
          next unless schemas.includes?(SceneData::MaterialAssets::PREFIX + id)
          reason = "missing"
          code = "missing_bake"
        end
        raise SceneData::Error.new("The game shader for #{id} is #{reason}. Open #{entry.path} in Materials & Shaders and choose Bake for game.",
          code: "invalid_value", domain: SceneData::MaterialProgram::KIND, domain_code: code, path: entry.path)
      end
      check.validate_instances
      database.entries("scene").each do |entry|
        check.scene(entry.path, File.read(local_asset_path(entry.path)))
      end
      database.entries("vfx").each do |entry|
        check.vfx(entry.path, File.read(local_asset_path(entry.path)))
      end
      MaterialPreflight.new(registry).validate_package(File.expand_path(manifest, root), programs) if manifest
    end

    # Every regular file under *dir*, recursively, not following symlinks.
    # Walks the tree rather than globbing: `Dir.glob` reads `\` in Windows
    # paths, and `[`, `{` or `*` in any folder name, as pattern syntax.
    private def files_under(dir : String, into files = [] of String) : Array(String)
      Dir.each_child(dir) do |name|
        path = File.join(dir, name)
        next if File.symlink?(path)
        if File.directory?(path)
          files_under(path, files)
        elsif File.file?(path)
          files << path
        end
      end
      files
    end

    private def register_project_files(registry : SceneData::Registry) : Nil
      assets_dir = File.join(root, "assets")
      return unless Dir.exists?(assets_dir)
      base_path = Path.new(assets_dir)
      files_under(assets_dir).sort!.each do |file|
        rel = Path.new(file).relative_to(base_path).to_posix.to_s
        next if registry.asset_kind?(rel)
        ext = File.extname(rel).downcase
        kind = case ext
               when ".glb", ".gltf"
                 "model"
               when ".tmj", ".tmx"
                 "tilemap"
               when ".tsj", ".tsx"
                 "tileset"
               when ".ase", ".aseprite"
                 "spritesheet"
               when ".png", ".jpg", ".jpeg", ".tga", ".bmp"
                 if rel.starts_with?("luts/") || File.basename(rel).downcase.includes?("lut")
                   "lut"
                 else
                   "texture"
                 end
               else
                 nil
               end
        registry.asset(rel, kind) if kind
      end
    end

    # Opens data asset *reference* from its prepared artifact.
    def open_data(reference : String, registry : SceneData::Registry, database : Content::AssetDatabase,
                  artifacts : Hash(String, Artifact)) : DataFile
      entry = database.entry(reference)
      raise ArgumentError.new("Asset #{reference} is not a data asset") unless DATA_KINDS.includes?(entry.kind)
      artifact = artifacts[entry.reference]? || raise ArgumentError.new("Asset #{reference} has not been imported")
      source = File.join(asset_root, entry.path)
      if Content::FileSource.new(source).revision != artifact.source_revision
        raise IO::Error.new("#{entry.path} changed during import")
      end
      DataFile.new(entry.reference, source, artifact.source_revision,
        SceneData::DataDocument.new(registry, File.read(artifact.path), kind: entry.kind))
    end

    # Opens any editable asset *reference* whose kind is registered in *documents*.
    def open_document(reference : String, documents : SceneData::DocumentRegistry, registry : SceneData::Registry,
                      database : Content::AssetDatabase, artifacts : Hash(String, Artifact)? = nil) : AssetFile
      entry = database.entry(reference)
      type = documents[entry.kind]
      source = File.join(asset_root, entry.path)
      text = File.read(source)
      disk_revision = Content.sha256(text)
      if (artifact = artifacts.try(&.[entry.reference]?)) && disk_revision != artifact.source_revision
        raise IO::Error.new("#{entry.path} changed during import")
      end
      patterns = documents.side_files(type.kind)
      document = type.open(registry, text)
      unless patterns.empty?
        sides = {} of String => Bytes
        AssetFile.existing_sides(source, patterns).each do |suffix|
          sides[suffix] = SceneData::SideFile.load(source + suffix, disk_revision)
        end
        document.load_side_files(sides)
      end
      AssetFile.new(entry.reference, entry.kind, source, disk_revision, document, patterns)
    end

    # Opens scene *reference* from its prepared artifact. When the file
    # changed since, it opens the file itself only if its revision is
    # *saved_revision*, one the editor wrote (a scene saved and closed
    # before the reimport); otherwise it raises.
    def open_scene(reference : String, registry : SceneData::Registry, database : Content::AssetDatabase,
                   artifacts : Hash(String, Artifact), *, saved_revision : String? = nil) : SceneFile
      entry = database.entry(reference)
      raise ArgumentError.new("Asset #{reference} is not a scene") unless entry.kind == "scene"
      artifact = artifacts[entry.reference]? || raise ArgumentError.new("Asset #{reference} has not been imported")
      source = File.join(asset_root, entry.path)
      recovery = local_path(".garnet/recovery/#{Content.sha256(entry.guid)}.json")
      revision = Content::FileSource.new(source).revision
      if revision != artifact.source_revision
        raise IO::Error.new("#{entry.path} changed during import") unless revision == saved_revision
        return SceneFile.new(entry.reference, source, recovery, revision, SceneData::Document.new(registry, File.read(source)))
      end
      SceneFile.new(entry.reference, source, recovery, artifact.source_revision,
        SceneData::Document.new(registry, File.read(artifact.path)))
    end

    # Opens, prepares and registers assets with a fresh *registry*, then opens scene *reference*.
    def scene(reference : String, registry : SceneData::Registry) : SceneFile
      database = database(registry)
      artifacts = prepare(database, registry)
      register_assets(registry, database, artifacts)
      open_scene(reference, registry, database, artifacts)
    end

    # Resolves a project-relative path. Editor writes do not follow symlinks.
    def local_path(relative : String) : String
      parts = Path.posix(relative).normalize.parts
      if relative.starts_with?('/') || parts.first? == ".."
        raise ArgumentError.new("Project path must be relative to the project: #{relative}")
      end
      path = Path.new(root)
      parts.each do |part|
        next if part == "."
        path = path / part
        raise IO::Error.new("Project path must not use a symlink: #{relative}") if File.symlink?(path)
      end
      path.to_s
    end

    # Resolve a portable asset name before creating a file. Validate the name
    # separately from the configured root so it cannot escape into the project.
    def local_asset_path(relative : String) : String
      name = Content::Pak.normalize_path(Path[relative].to_posix(mappings: false).to_s)
      local_path(Path[asset_root].join(name).relative_to(root).to_posix(mappings: false).to_s)
    end

    # Checks whether *reference* resolves to an existing asset file inside the
    # project's configured asset roots, `assets/`, or project root.
    def resolve_asset_file?(reference : String) : String?
      return nil if reference.empty? || reference.starts_with?('/') || reference.includes?("..")
      candidates = [] of String
      definition.asset_roots.each do |rel|
        candidates << File.join(root, rel, reference)
      end
      candidates << File.join(root, "assets", reference)
      candidates << File.join(root, reference)
      candidates.find { |path| File.file?(path) && !File.symlink?(path) }
    end

    private def start_path(start : String) : String
      Path.new(local_path(start)).relative_to(asset_root).to_posix.to_s
    rescue ArgumentError | IO::Error
      start
    end
  end

  # An open file the editor saves. `#save` writes it alone; `Editor.save_files`
  # writes several in one `FileCommit`, so they all change or none does.
  module SavableFile
    abstract def reference : String
    abstract def dirty? : Bool

    # Stages this file's writes in *commit* and returns what records the
    # save once the commit lands, or nil if there is nothing to save.
    # Raises, staging nothing, if the file cannot be saved.
    abstract def stage_save(commit : FileCommit) : Proc(Nil)?

    # Writes the file if it changed.
    def save : Nil
      Editor.save_files([self] of SavableFile)
    end
  end

  # Saves *files* as one `FileCommit`: every changed file is written, or,
  # if staging or publishing any of them fails, none is (see `FileCommit`
  # for how far that holds), and the failure is raised.
  def self.save_files(files : Enumerable(SavableFile)) : Nil
    commit = FileCommit.new
    begin
      finish = files.compact_map(&.stage_save(commit))
      commit.commit unless commit.empty?
    ensure
      commit.discard
    end
    finish.each(&.call)
  end

  # Tracks a scene's saved revision and offers recovery for unsaved content.
  class SceneFile
    include SavableFile

    # Returns the asset reference, the absolute source path and the open document.
    getter reference : String, path : String, document : SceneData::Document
    @saved : JSON::Any
    @checkpointed = false
    @checked_revision : UInt64? = nil
    @dirty = false

    protected def initialize(@reference, @path, @recovery : String, @disk_revision : String, @document)
      @saved = document.tree
    end

    # Reports whether the document differs from the saved file. Formatting is ignored.
    def dirty? : Bool
      revision = document.revision
      unless @checked_revision == revision
        @dirty = document.tree != @saved
        @checked_revision = revision
      end
      @dirty
    end

    # Reports whether a recovery draft exists for this scene.
    def recovery? : Bool
      File.file?(@recovery)
    end

    # The revision of the file as last saved or opened.
    getter disk_revision : String

    # The scene as it was last saved or opened, as JSON.
    def saved_source : String
      @saved.to_json
    end

    # Removes the recovery draft, when the unsaved changes are discarded.
    def discard_recovery : Nil
      File.delete?(@recovery)
    end

    # Writes unsaved content to the recovery draft, or removes a stale draft.
    def checkpoint : Nil
      unless dirty?
        File.delete?(@recovery) if @checkpointed
        @checkpointed = false
        return
      end
      Dir.mkdir_p(File.dirname(@recovery))
      Garnet::Editor.write_atomic(@recovery) { |io| io << document.to_json }
      @checkpointed = true
    end

    # Replaces the document with the recovery draft as one undoable edit.
    def restore : Nil
      document.replace(File.read(@recovery))
      @checkpointed = true
    end

    # Stages the document if it changed (see `SavableFile`). Raises
    # `IO::Error` and keeps a recovery draft if the file changed on disk
    # since it was opened.
    def stage_save(commit : FileCommit) : Proc(Nil)?
      return unless dirty?
      checkpoint
      unless File.file?(path) && Content::FileSource.new(path).revision == @disk_revision
        raise IO::Error.new("#{path} changed on disk. Unsaved edits are in recovery.")
      end
      value = JSON.parse(document.to_json).to_pretty_json + "\n"
      saved = document.tree
      commit.write(path) { |file| file << value }
      -> do
        @disk_revision = Content.sha256(value)
        @saved = saved
        @checked_revision = nil
        File.delete?(@recovery)
        @checkpointed = false
        nil
      end
    end
  end

  # Common interface for open editable asset files (`DataFile` and `AssetFile`).
  module EditableFile
    include SavableFile

    abstract def kind : String
    abstract def path : String
    abstract def asset_document : SceneData::AssetDocument
  end

  # Tracks a data asset's saved revision (see `SceneData::DataDocument`).
  class DataFile
    include EditableFile

    # Returns the asset reference, the absolute source path and the open document.
    getter reference : String, path : String, document : SceneData::DataDocument
    @saved : JSON::Any

    protected def initialize(@reference, @path, @disk_revision : String, @document)
      @saved = document.tree
    end

    def kind : String
      @document.kind
    end

    def asset_document : SceneData::AssetDocument
      @document
    end

    # Reports whether the document differs from the saved file. Formatting is ignored.
    def dirty? : Bool
      document.tree != @saved
    end

    # Stages the document if it changed (see `SavableFile`). Raises
    # `IO::Error`, keeping the edits open, if the file changed on disk
    # since it was opened.
    def stage_save(commit : FileCommit) : Proc(Nil)?
      return unless dirty?
      unless File.file?(path) && Content::FileSource.new(path).revision == @disk_revision
        raise IO::Error.new("#{path} changed on disk since it was opened")
      end
      value = document.to_json
      saved = document.tree
      commit.write(path) { |file| file << value }
      -> do
        @disk_revision = Content.sha256(value)
        @saved = saved
        nil
      end
    end
  end

  # Tracks any registered `SceneData::AssetDocument`'s saved revision on disk.
  #
  # A kind with side files (`SceneData::DocumentRegistry#side_files`) has
  # them loaded on open, after their stamps are checked against the main
  # file, and saved with the main file in one `FileCommit`: side files
  # first, each stamped with the new main file's revision, then the main
  # file. Side files on disk the document no longer lists are removed with
  # them, and so are the side-file folders that leaves empty.
  # A save interrupted part way, or a side file edited outside the editor,
  # leaves a stamp that does not match, and opening the document fails
  # rather than pairing the JSON with the wrong payload.
  class AssetFile
    include EditableFile

    getter reference : String, kind : String, path : String, document : SceneData::AssetDocument
    # Patterns of the side files the kind keeps beside `#path`.
    getter side_patterns : Array(SceneData::SideFile::Pattern)
    @saved : JSON::Any | SceneData::AnimClipDocument::SavedClip
    @saved_sides : Hash(String, String)
    @checked_revision : UInt64? = nil
    @dirty = false

    protected def initialize(@reference, @kind, @path, @disk_revision : String, @document,
                             @side_patterns = [] of SceneData::SideFile::Pattern)
      @saved = snapshot(document)
      @saved_sides = side_digests
    end

    private def snapshot(doc)
      doc.is_a?(SceneData::AnimClipDocument) ? doc.saved_clip : doc.tree
    end

    def asset_document : SceneData::AssetDocument
      @document
    end

    # The sources of `#side_patterns`.
    def side_suffixes : Array(String)
      @side_patterns.map(&.source)
    end

    # The suffixes of the side files of *patterns* beside main file *path*
    # on disk.
    def self.existing_sides(path : String, patterns : Array(SceneData::SideFile::Pattern)) : Array(String)
      patterns.flat_map(&.existing(path)).uniq!
    end

    # The path of the side file with *suffix*.
    def side_path(suffix : String) : String
      path + suffix
    end

    def dirty? : Bool
      revision = @document.revision
      unless @checked_revision == revision
        saved = @saved
        modified = saved.is_a?(JSON::Any) ? @document.tree != saved : @document.as(SceneData::AnimClipDocument).changed_from?(saved)
        @dirty = modified || (!@side_patterns.empty? && side_digests != @saved_sides)
        @checked_revision = revision
      end
      @dirty
    end

    getter disk_revision : String

    # Shared by save and the multi-screen component review.
    def check_disk_revision! : Nil
      unless File.file?(path) && Content::FileSource.new(path).revision == @disk_revision
        raise IO::Error.new("#{path} changed on disk since it was opened")
      end
    end

    # Stages the document and its side files if it changed (see
    # `SavableFile`). Raises `IO::Error`, keeping the edits open, if the
    # file changed on disk since it was opened, and `ArgumentError` for a
    # side file no pattern of the kind names.
    def stage_save(commit : FileCommit) : Proc(Nil)?
      return unless dirty?
      check_disk_revision!
      @document.validate
      value = @document.to_json
      revision = Content.sha256(value)
      sides = @document.side_files
      sides.each_key do |suffix|
        unless @side_patterns.any?(&.matches?(suffix))
          raise ArgumentError.new("#{@kind} documents do not declare side file #{suffix}")
        end
      end
      saved = snapshot(@document)
      saved_sides = AssetFile.digests(sides)
      folders = Set(String).new
      sides.each do |suffix, payload|
        side = side_path(suffix)
        folder = File.dirname(side)
        # A folder pattern's first file creates the folder.
        unless Dir.exists?(folder)
          Dir.mkdir_p(folder)
          folders << folder
        end
        commit.write(side) { |io| SceneData::SideFile.write(io, revision, payload) }
      end
      AssetFile.existing_sides(path, @side_patterns).each do |suffix|
        next if sides.has_key?(suffix)
        commit.delete(side_path(suffix))
        folders << File.dirname(side_path(suffix))
      end
      commit.write(path) { |file| file << value }
      folders.delete(File.dirname(path))
      -> do
        @disk_revision = revision
        @saved = saved
        @saved_sides = saved_sides
        @checked_revision = nil
        AssetFile.remove_empty(folders)
        nil
      end
    rescue error
      AssetFile.remove_empty(folders) if folders
      raise error
    end

    # Removes those of *folders* that are empty.
    protected def self.remove_empty(folders : Enumerable(String)) : Nil
      folders.each do |folder|
        Dir.delete(folder) if Dir.exists?(folder) && Dir.empty?(folder)
      rescue File::Error
      end
    end

    private def side_digests : Hash(String, String)
      @side_patterns.empty? ? {} of String => String : AssetFile.digests(@document.side_files)
    end

    protected def self.digests(sides : Hash(String, Bytes)) : Hash(String, String)
      sides.transform_values { |payload| Content.sha256(IO::Memory.new(payload, writeable: false)) }
    end
  end

  # Publishes a complete file in one rename on the same filesystem.
  def self.write_atomic(path : String, & : IO ->) : Nil
    File.tempfile(".garnet-", dir: File.dirname(path)) do |file|
      begin
        yield file
        file.close
        File.rename(file.path, path)
      ensure
        file.close unless file.closed?
        File.delete?(file.path)
      end
    end
  end
end
