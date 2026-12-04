require "./project"
require "./transactions"
require "./import_settings"
require "./jobs"
require "./asset_library"
require "./build_profile_document"
require "./data_references"

module Garnet::Editor
  # Holds the open scenes of a project and publishes asset imports to them together.
  #
  # Imports run on a worker thread against a fresh registry and asset
  # database. `#poll` publishes the result only after every open scene has
  # been rebuilt against it, so a failed import leaves the current documents,
  # registry and artifacts in use. `Project#prepare` keeps an asset's last
  # good artifact when its reimport fails, and `#import_failures` names the
  # assets whose import failed. Use from the editor owner thread.
  #
  # An asset's import settings open as a document too: its sidecar's asset
  # path (`#sidecar_reference`) works wherever a document reference does
  # (`#document`, `#transact`, the MCP document tools), and saving it
  # reimports the project in the background (see `#poll`).
  class ProjectSession
    alias Artifacts = Hash(String, Artifact)
    # Builds a registry with the project's components, factories and actions.
    # Scene assets are registered by the session.
    alias RegistryFactory = Proc(Project, SceneData::Registry)

    getter project : Project, registry : SceneData::Registry, database : Content::AssetDatabase
    getter documents : SceneData::DocumentRegistry
    getter active_id : String
    @scenes = {} of String => SceneFile
    @data_files = {} of String => DataFile
    @asset_files = {} of String => AssetFile
    @sidecar_files = {} of String => SidecarFile
    @library_file : AssetLibraryFile?
    # The file revisions of scenes closed since the last import.
    @closed_revisions = {} of String => String
    @profile_files = {} of String => BuildProfileFile
    @reimport_requested = false
    # Why the last background import failed outright, until one publishes.
    getter import_error : Exception?
    @artifacts : Artifacts
    @worker : Thread?
    record Candidate, project : Project, registry : SceneData::Registry, database : Content::AssetDatabase
    private record ImportResult, candidate : Candidate, artifacts : Artifacts
    @result : ImportResult | Exception | Nil
    @lock = Thread::Mutex.new
    @added : String?
    # Multi-document transactions over the open documents (see `#transact`).
    getter transactions : TransactionHistory = TransactionHistory.new { nil }

    # Opens *project* and its startup scene, or *scene* when given.
    #
    # *importers* are registered with each asset database after the scene importer.
    # *documents* lists the editable asset document kinds (and any importers they contribute).
    def initialize(@project : Project, @registry_factory : RegistryFactory, scene : String? = nil, *,
                   @importers = [] of Content::Importer,
                   @documents : SceneData::DocumentRegistry = SceneData::DocumentRegistry.default)
      candidate = ProjectSession.candidate(@project, @registry_factory, @importers, @documents)
      @registry, @database = candidate.registry, candidate.database
      @artifacts = @project.prepare(@database, @registry)
      @project.register_assets(@registry, @database, @artifacts)
      @active_id = @database.entry(scene || @project.startup(@database)).reference
      @scenes[@active_id] = open(@active_id)
      @transactions = TransactionHistory.new { |reference| open_target?(reference) }
      bind_data_table_lookup(@registry)
    end

    def active : SceneFile
      @scenes[@active_id]
    end

    # Lists the references of the open scenes.
    def scene_ids : Array(String)
      @scenes.keys
    end

    def [](id : String) : SceneFile
      @scenes[id]
    end

    def artifact(id : String) : Artifact
      @artifacts[@database.entry(id).reference]
    end

    # Opens scene *id* (a logical ID, GUID or asset path) if needed and makes it active.
    def activate(id : String) : SceneFile
      reference = @database.entry(id).reference
      scene = @scenes[reference] ||= open(reference)
      @active_id = reference
      scene
    end

    # Opens scene *id* (a logical ID, GUID or asset path) if needed without
    # making it active, such as the source scene of an instance.
    def scene(id : String) : SceneFile
      reference = @database.entry(id).reference
      @scenes[reference] ||= open(reference)
    end

    # Writes a new scene asset at asset path *path* that is a variant of
    # scene asset *base*: its root places *base*, carrying *overrides* (the
    # override keys of an instance node, such as one placed in a scene), so
    # it stores only its differences. Then tracks it as *id* and imports in
    # the background like `#add_asset`.
    def create_variant(id : String, path : String, base : String, overrides : JSON::Any? = nil) : Nil
      raise IO::Error.new("Project assets are already being imported") if refreshing?
      root = @registry.asset_root_id?(base) || raise ArgumentError.new("#{base} is not a scene asset")
      raise IO::Error.new("#{path} already exists") if File.exists?(File.join(@database.root, path))
      node = {"id" => JSON::Any.new(root), "instance" => JSON::Any.new(base)}
      overrides.try &.as_h.each do |key, value|
        node[key] = value.clone if SceneData::Draft::INSTANCE_EDIT_KEYS.includes?(key)
      end
      write_scene_asset(id, path, JSON::Any.new({"version" => JSON::Any.new(1_i64), "root" => JSON::Any.new(node)}))
    end

    # Writes scene *document* (such as `SceneData::Document#extract_prefab`
    # made) as a new scene asset at asset path *path*, then tracks it as
    # *id* and imports in the background like `#add_asset`.
    def create_scene_asset(id : String, path : String, document : JSON::Any) : Nil
      raise IO::Error.new("Project assets are already being imported") if refreshing?
      raise IO::Error.new("#{path} already exists") if File.exists?(File.join(@database.root, path))
      write_scene_asset(id, path, document)
    end

    private def write_scene_asset(id : String, path : String, document : JSON::Any) : Nil
      file = File.join(@database.root, path)
      Dir.mkdir_p(File.dirname(file))
      Garnet::Editor.write_atomic(file) { |io| io << document.to_pretty_json << "\n" }
      begin
        add_asset(id, "scene", path)
      rescue error
        File.delete?(file)
        raise error
      end
    end

    # The scenes that place scene asset *asset* directly, as of the last
    # import (`Content::AssetDatabase#used_by`), sorted.
    def scenes_placing(asset : String) : Array(String)
      return [] of String unless @database.entry?(asset)
      @database.used_by(asset).select(&.kind.==("scene")).map(&.reference).sort!
    end

    # The asset path of asset *id* in the asset database.
    def asset_path(id : String) : String
      @database.entry(id).path
    end

    # Closes scene *id*. One with unsaved changes stays open (and this
    # raises) unless *discard* is set, which drops them and their recovery
    # draft. The last open scene stays open.
    def close_scene(id : String, *, discard : Bool = false) : Nil
      return if @scenes.size == 1
      scene = @scenes[id]
      if scene.dirty?
        raise IO::Error.new("Save #{id} before closing it") unless discard
        scene.discard_recovery
      end
      # Its file may be newer than the last import if it was saved; it can
      # reopen from the file until the next import.
      @closed_revisions[id] = scene.disk_revision
      @scenes.delete(id)
      @active_id = @scenes.first_key if @active_id == id
    end

    # Saves every changed scene and editable asset as one `FileCommit`:
    # all of them are written, or, if any cannot be, none is (see
    # `FileCommit` for how far that holds) and the failure is raised.
    def save_all : Nil
      files = [] of SavableFile
      @scenes.each_value { |file| files << file }
      @data_files.each_value { |file| files << file }
      @asset_files.each_value { |file| files << file }
      @sidecar_files.each_value { |file| files << file }
      @library_file.try { |file| files << file }
      Editor.save_files(files)
    end

    # Saves the documents *transaction* edited as one `FileCommit`, like
    # `#save_all`, leaving other unsaved documents alone.
    def save_transaction(transaction : Transaction) : Nil
      files = [] of SavableFile
      transaction.steps.each do |step|
        case target = step.target
        when SceneTarget then files << target.file
        when AssetTarget then files << target.file
        end
      end
      Editor.save_files(files)
    end

    # Opens data asset *id* (a logical ID, GUID or asset path) if needed.
    def data(id : String) : DataFile
      reference = @database.entry(id).reference
      @data_files[reference] ||= @project.open_data(reference, @registry, @database, @artifacts)
    end

    # Opens any editable asset *id* whose kind is registered in `#documents`.
    # `"data"` and `"material"` assets share the same live `DataFile` as `#data`.
    #
    # A sidecar reference opens that asset's import settings (`#import_settings`).
    def document(id : String) : EditableFile
      return build_profile(id) if CLI::BuildProfile.id_of(id)
      return import_settings(id) if sidecar_entry?(id)
      return asset_library if id == AssetLibraryDocument::FILE
      entry = @database.entry(id)
      if DATA_KINDS.includes?(entry.kind)
        data(entry.reference)
      else
        @asset_files[entry.reference] ||= @project.open_document(entry.reference, @documents, @registry, @database, @artifacts)
      end
    end

    # Returns the already-open editable file for *id*, or nil if not opened yet.
    def open_document?(id : String) : EditableFile?
      return @profile_files[id]? if CLI::BuildProfile.id_of(id)
      if entry = sidecar_entry?(id)
        return @sidecar_files[entry.path + Content::AssetDatabase::SIDECAR]?
      end
      return @library_file if id == AssetLibraryDocument::FILE
      reference = @database.entry?(id).try(&.reference) || id
      @data_files[reference]? || @asset_files[reference]?
    end

    # Lists the references of open non-scene editable asset documents.
    def document_ids : Array(String)
      ids = @data_files.keys + @asset_files.keys + @sidecar_files.keys + @profile_files.keys
      ids << AssetLibraryDocument::FILE if @library_file
      ids.uniq
    end

    # The project's import presets and collections (`garnet.assets.json`,
    # see `AssetLibraryDocument`), opened on first use; its reference
    # `AssetLibraryDocument::FILE` works wherever a document reference
    # does. Preset settings are checked by the current asset database's
    # importers.
    def asset_library : AssetLibraryFile
      @library_file ||= begin
        path = @project.local_path(AssetLibraryDocument::FILE)
        text = File.file?(path) ? File.read(path) : "{}"
        AssetLibraryFile.new(path, library_type.open(@registry, text).as(AssetLibraryDocument))
      end
    end

    private def library_type : AssetLibraryType
      AssetLibraryType.new(->(kind : String, settings : JSON::Any) do
        importer = @database.importer?(kind) || raise ArgumentError.new("No importer for kind #{kind}")
        importer.validate_settings(settings)
      end)
    end

    # Opens saved build profile *reference* (`release/profiles/<id>.profile.json`,
    # see `CLI::BuildProfile.reference`) as a `BuildProfileDocument`, checked
    # against the project the way `garnet build --profile` reads it. Raises
    # `SceneData::Error` (`unknown_entity`) when there is no such profile.
    def build_profile(reference : String) : BuildProfileFile
      id = CLI::BuildProfile.id_of(reference) || raise SceneData::Error.new("#{reference} is not a build profile path",
        code: "invalid_value", path: "document", expected: "release/profiles/<id>.profile.json", actual: reference)
      @profile_files[reference] ||= begin
        path = CLI::BuildProfile.path(@project.definition, id)
        unless File.file?(path)
          raise SceneData::Error.new("No build profile #{id}", code: "unknown_entity", path: "document", actual: reference)
        end
        tree = begin
          JSON.parse(File.read(path))
        rescue error : JSON::ParseException
          raise SceneData::Error.new("#{reference} is not valid JSON: #{error.message}", code: "invalid_json", path: "document")
        end
        BuildProfileFile.new(reference, path, BuildProfileDocument.new(id, tree, @project.definition))
      end
    end

    # Forgets open build profile *reference*, discarding unsaved edits
    # (after its file was deleted or replaced).
    def forget_build_profile(reference : String) : Nil
      @profile_files.delete(reference)
    end

    # The reference of asset *id*'s import settings document: its
    # sidecar's asset path, such as `textures/hero.png.garnet.json`.
    def sidecar_reference(id : String) : String
      (sidecar_entry?(id) || @database.entry(id)).path + Content::AssetDatabase::SIDECAR
    end

    # Opens the import settings of asset *id* (an asset reference, or its
    # sidecar reference) as an `ImportSettingsDocument`, checked by the
    # asset's importer. Saving it writes the sidecar, and `#poll` then
    # reimports the project.
    def import_settings(id : String) : SidecarFile
      entry = sidecar_entry?(id) || @database.entry(id)
      reference = entry.path + Content::AssetDatabase::SIDECAR
      @sidecar_files[reference] ||= begin
        type = ImportSettingsType.new(@database.importer?(entry.kind))
        document = type.open(@registry, entry.settings).as(ImportSettingsDocument)
        SidecarFile.new(reference, File.join(@database.root, reference), entry.guid, document,
          saved_hook: -> { @reimport_requested = true; nil })
      end
    end

    # Whether saved import settings wait to be reimported (see `#poll`).
    def reimport_requested? : Bool
      @reimport_requested
    end

    # The assets whose latest import failed, by GUID, with why. Each one
    # keeps using its last good artifact (see `Project#prepare`).
    def import_failures : Hash(String, String)
      @database.entries.each_with_object({} of String => String) do |entry, failures|
        status = @database.import_status(entry.guid) || next
        failures[entry.guid] = status.message || "Import failed" if status.failed?
      end
    end

    # The asset whose sidecar *reference* names, if it is a sidecar reference.
    private def sidecar_entry?(reference : String) : Content::AssetDatabase::Entry?
      return unless reference.ends_with?(Content::AssetDatabase::SIDECAR)
      return if @database.entry?(reference)
      @database.entry?(reference.rchop(Content::AssetDatabase::SIDECAR))
    end

    # Lists tracked assets whose kind is registered in `#documents` (filtered by *kind* when given).
    def editable_assets(kind : String? = nil) : Array(Content::AssetDatabase::Entry)
      if kind
        @documents[kind] # raises SceneData::Error(unknown_kind) if unregistered
        @database.entries(kind)
      else
        @documents.kinds.flat_map { |registered| @database.entries(registered) }
      end
    end

    # Saves open editable asset document *id*.
    def save_document(id : String) : Nil
      document(id).save
    end

    # Closes a saved editable asset document.
    def close_document(id : String) : Nil
      if id == AssetLibraryDocument::FILE
        raise IO::Error.new("Save #{id} before closing it") if @library_file.try(&.dirty?)
        @library_file = nil
        return
      end
      if CLI::BuildProfile.id_of(id)
        raise IO::Error.new("Save #{id} before closing it") if @profile_files[id]?.try(&.dirty?)
        @profile_files.delete(id)
        return
      end
      if sidecar = sidecar_entry?(id)
        reference = sidecar.path + Content::AssetDatabase::SIDECAR
        raise IO::Error.new("Save #{reference} before closing it") if @sidecar_files[reference]?.try(&.dirty?)
        @sidecar_files.delete(reference)
        return
      end
      entry = @database.entry(id)
      if DATA_KINDS.includes?(entry.kind)
        close_data(entry.reference)
      else
        raise IO::Error.new("Save #{entry.reference} before closing it") if @asset_files[entry.reference]?.try(&.dirty?)
        @asset_files.delete(entry.reference)
      end
    end

    # Creates a new blank document of registered *kind* at asset path *path*,
    # then tracks and imports it in the background like `#add_asset`.
    def create_document(id : String, kind : String, path : String,
                        options : Hash(String, JSON::Any) = {} of String => JSON::Any) : Nil
      raise IO::Error.new("Project assets are already being imported") if refreshing?
      type = @documents[kind]
      file = File.join(@database.root, path)
      raise IO::Error.new("#{path} already exists") if File.exists?(file)
      doc = type.create_blank(@registry, options)
      Dir.mkdir_p(File.dirname(file))
      Garnet::Editor.write_atomic(file) { |io| io << doc.to_json }
      begin
        add_asset(id, kind, path)
      rescue error
        File.delete?(file)
        raise error
      end
    end

    # Lists the references of the open data assets.
    def data_ids : Array(String)
      @data_files.keys
    end

    # Lists the references of the project's data assets, open or not.
    def data_assets : Array(String)
      DATA_KINDS.flat_map { |kind| @database.entries(kind).map(&.reference) }
    end

    # Closes a saved data asset.
    def close_data(id : String) : Nil
      reference = @database.entry(id).reference
      raise IO::Error.new("Save #{reference} before closing it") if @data_files[reference]?.try(&.dirty?)
      @data_files.delete(reference)
    end

    # Writes a new, empty data asset of data schema *schema* at asset path
    # *path* (a table, or one record with its defaults), then tracks it as
    # *id* and imports in the background like `#add_asset`. A material
    # schema makes a material asset (one record, kind `"material"`).
    def create_data(id : String, path : String, schema : String, *, table : Bool = true) : Nil
      material = SceneData::MaterialAssets.material_schema?(schema)
      table = false if material
      raise IO::Error.new("Project assets are already being imported") if refreshing?
      file = File.join(@database.root, path)
      raise IO::Error.new("#{path} already exists") if File.exists?(file)
      document = SceneData::DataDocument.blank(@registry, schema, table: table)
      Dir.mkdir_p(File.dirname(file))
      Garnet::Editor.write_atomic(file) { |io| io << document.to_json }
      begin
        add_asset(id, material ? SceneData::MaterialAssets::KIND : "data", path)
      rescue error
        File.delete?(file)
        raise error
      end
    end

    # Writes a standard material asset with *values* at asset path *path*
    # and tracks it as *id*, without importing it: call `#refresh` after the
    # last one. Raises if the path or ID is taken.
    def write_material(id : String, path : String, values : SceneData::Registry::Values) : Nil
      file = File.join(@database.root, path)
      raise IO::Error.new("#{path} already exists") if File.exists?(file)
      raise IO::Error.new("Asset #{id} already exists") if @database.entry?(id)
      envelope = SceneData::DataEnvelope.new(SceneData::MaterialAssets::STANDARD, 1, value: values)
      Dir.mkdir_p(File.dirname(file))
      Garnet::Editor.write_atomic(file) { |io| io << envelope.to_json_any.to_pretty_json << "\n" }
      existing = @database.entry?(path)
      if existing && existing.id.nil? && existing.kind == SceneData::MaterialAssets::KIND
        @database.update(path, id: id)
      else
        @database.track(path, SceneData::MaterialAssets::KIND, id: id)
      end
    end

    def refreshing? : Bool
      !@worker.nil?
    end

    # Rescans the project file and assets in the background. See `#poll`.
    def refresh : Nil
      return if refreshing?
      require_saved
      import(candidate(Project.open(@project.path)))
    end

    # Tracks the file at asset path *path* with *kind* and logical ID *id*,
    # then imports in the background. The sidecar is removed again if the
    # import or any open scene rejects the result.
    def add_asset(id : String, kind : String, path : String) : Nil
      raise IO::Error.new("Project assets are already being imported") if refreshing?
      require_saved
      raise ArgumentError.new("Enter an asset ID, kind and path") if id.empty? || kind.empty? || path.empty?
      import(candidate(@project), {id, kind, path})
    end

    # Moves an asset and its sidecar to asset path *path*, keeping its GUID and
    # logical ID, then refreshes. Scenes refer to assets by ID, so they stay valid.
    def move_asset(id : String, path : String) : Nil
      raise IO::Error.new("Project assets are already being imported") if refreshing?
      require_saved
      @database.move(id, path)
      refresh
    end

    # Replaces the import settings of asset *id* (checked by its importer),
    # then reimports in the background. See `#poll`.
    def update_asset_settings(id : String, settings : JSON::Any) : Nil
      raise IO::Error.new("Project assets are already being imported") if refreshing?
      require_saved
      @database.update(id, settings: settings)
      refresh
    end

    # Checks for a completed import and publishes it if every open scene can
    # be rebuilt against it. Returns whether a new import was published and
    # raises the import or rebuild failure (also kept in `#import_error`
    # until an import publishes).
    #
    # Once import settings were saved, starts that reimport as soon as
    # nothing is importing and every document is saved.
    def poll : Bool
      if @reimport_requested && !refreshing? && saved?
        @reimport_requested = false
        refresh
      end
      result = @lock.synchronize do
        value = @result
        @result = nil
        value
      end
      return false unless result
      @worker.try &.join
      @worker = nil
      if result.is_a?(Exception)
        @import_error = result
        raise result
      end
      candidate, artifacts = result.candidate, result.artifacts
      begin
        require_saved
        candidate.project.register_assets(candidate.registry, candidate.database, artifacts)
        scenes = @scenes.keys.to_h do |id|
          {id, candidate.project.open_scene(id, candidate.registry, candidate.database, artifacts)}
        end
        data_files = @data_files.keys.compact_map do |id|
          next unless candidate.database.entry?(id)
          {id, candidate.project.open_data(id, candidate.registry, candidate.database, artifacts)}
        end.to_h
        asset_files = @asset_files.keys.compact_map do |id|
          next unless candidate.database.entry?(id)
          {id, candidate.project.open_document(id, @documents, candidate.registry, candidate.database, artifacts)}
        end.to_h
      rescue error
        @added.try { |sidecar| File.delete?(sidecar) }
        @import_error = error
        raise error
      ensure
        @added = nil
      end
      @project, @registry, @database, @artifacts, @scenes = candidate.project, candidate.registry, candidate.database, artifacts, scenes
      @closed_revisions.clear
      @data_files = data_files
      @asset_files = asset_files
      bind_data_table_lookup(@registry)
      # Import settings reopen from the new sidecars when next asked for.
      @sidecar_files.clear
      @import_error = nil
      # The documents were reopened, so recorded transactions no longer apply.
      @transactions.clear
      true
    end

    # Applies *parts* to several documents (scenes and editable assets,
    # opened as needed) as one transaction: all of them change or none does,
    # each document gets one undo entry, and `#transactions` records one
    # step that undoes and redoes them together. Each part's `revision`, when
    # given, must match its document. Raises `SceneData::Error`: a failing
    # part's error has its document's reference prefixed to its `path`
    # (`items:rows.sword`), and `duplicate` when a document appears twice.
    def transact(label : String, parts : Array(TransactionPart)) : Transaction
      @transactions.apply(label, parts, parts.map { |part| target(part.document) })
    end

    # Checks *parts* as `#transact` would, without changing anything, and
    # returns each document's tree as it would be.
    def check_transaction(parts : Array(TransactionPart)) : Array(JSON::Any)
      @transactions.check(parts, parts.map { |part| target(part.document) })
    end

    # The transaction target for document *id*, opening it if needed.
    def target(id : String) : TransactionTarget
      return AssetTarget.new(asset_library, library_type, @registry) if id == AssetLibraryDocument::FILE
      if CLI::BuildProfile.id_of(id)
        return AssetTarget.new(build_profile(id), BuildProfileType.new(@project.definition), @registry)
      end
      if sidecar = sidecar_entry?(id)
        return AssetTarget.new(import_settings(id), ImportSettingsType.new(@database.importer?(sidecar.kind)), @registry)
      end
      entry = @database.entry(id)
      if entry.kind == "scene"
        SceneTarget.new(scene(entry.reference))
      else
        file = document(entry.reference)
        AssetTarget.new(file, @documents[file.kind], @registry)
      end
    end

    # The transaction target for document *id* if it is open, else nil.
    def open_target?(id : String) : TransactionTarget?
      if id == AssetLibraryDocument::FILE
        return @library_file.try { |file| AssetTarget.new(file, library_type, @registry) }
      end
      if CLI::BuildProfile.id_of(id)
        return @profile_files[id]?.try { |file| AssetTarget.new(file, BuildProfileType.new(@project.definition), @registry) }
      end
      if sidecar = sidecar_entry?(id)
        type = ImportSettingsType.new(@database.importer?(sidecar.kind))
        return open_document?(id).try { |file| AssetTarget.new(file, type, @registry) }
      end
      reference = @database.entry?(id).try(&.reference) || id
      if scene = @scenes[reference]?
        SceneTarget.new(scene)
      elsif file = open_document?(reference)
        @documents[file.kind]?.try { |type| AssetTarget.new(file, type, @registry) }
      end
    end

    # Lists every scene node and data table row referencing row *row_id* of *table*.
    def row_used_by(table : String, row_id : String) : Array(RowReferenceUsage)
      DataReferences.used_by(self, table, row_id)
    end

    # Renames *old_row* to *new_row* in data table *table* and rewrites every
    # referencing scene and data table in the project as one atomic transaction.
    def rename_data_row(table : String, old_row : String, new_row : String) : Transaction
      DataReferences.rename_row(self, table, old_row, new_row)
    end

    # Temporarily overlays *tables* (reference => live/scratch DataDocument) on
    # `@registry.data_table_lookup` for the duration of the block.
    protected def with_data_overlay(tables : Hash(String, SceneData::DataDocument), &)
      previous = @registry.data_table_lookup
      @registry.data_table_lookup = ->(table_ref : String) do
        canonical = @database.entry?(table_ref).try(&.reference) || table_ref
        tables[canonical]? || tables[table_ref]? || previous.try(&.call(table_ref))
      end
      begin
        yield
      ensure
        @registry.data_table_lookup = previous
      end
    end

    private def bind_data_table_lookup(registry : SceneData::Registry) : Nil
      registry.data_table_lookup = ->(table_ref : String) do
        canonical = @database.entry?(table_ref).try(&.reference) || table_ref
        @data_files[canonical]?.try(&.document)
      end
      @transactions.wrap_step = ->(transaction : Transaction, undo : Bool, body : Proc(Nil)) do
        overlay = {} of String => SceneData::DataDocument
        transaction.steps.each do |step|
          next unless step.target.kind == "data"
          target_tree = undo ? step.before : step.after
          begin
            overlay[step.target.reference] = SceneData::DataDocument.new(@registry, target_tree)
          rescue SceneData::Error
            # Ignore if target tree cannot be instantiated independently.
          end
        end
        if overlay.empty?
          body.call
        else
          with_data_overlay(overlay) { body.call }
        end
        nil
      end
    end

    # Writes recovery drafts for unsaved scenes.
    def close : Nil
      @worker.try &.join
      @worker = nil
      @scenes.each_value(&.checkpoint)
    end

    private def import(candidate : Candidate, add : Tuple(String, String, String)? = nil) : Nil
      @worker = Garnet::Editor.owner_thread("garnet-editor-import") do
        result = begin
          if add
            id, kind, path = add
            candidate.database.scan
            # An importer that claims the extension may have tracked it,
            # without an ID, when the scan found it; give it this one.
            existing = candidate.database.entry?(path)
            entry = if existing && existing.id.nil? && existing.kind == kind
                      candidate.database.update(path, id: id)
                      candidate.database.entry(path)
                    else
                      candidate.database.track(path, kind, id: id)
                    end
            @added = File.join(candidate.database.root, entry.path) + Content::AssetDatabase::SIDECAR
          end
          ImportResult.new(candidate, candidate.project.prepare(candidate.database, candidate.registry))
        rescue error
          @added.try { |sidecar| File.delete?(sidecar) }
          @added = nil
          error
        end
        @lock.synchronize { @result = result }
      end
    end

    private def open(reference : String) : SceneFile
      @project.open_scene(reference, @registry, @database, @artifacts, saved_revision: @closed_revisions[reference]?)
    end

    # Whether every open scene and document is saved.
    def saved? : Bool
      @scenes.each_value.none?(&.dirty?) && @data_files.each_value.none?(&.dirty?) &&
        @asset_files.each_value.none?(&.dirty?) && @sidecar_files.each_value.none?(&.dirty?) &&
        !@library_file.try(&.dirty?)
    end

    private def require_saved : Nil
      if unsaved = @scenes.find { |_, scene| scene.dirty? }
        raise IO::Error.new("Save #{unsaved[0]} before refreshing project assets")
      end
      if unsaved = @data_files.find { |_, file| file.dirty? }
        raise IO::Error.new("Save #{unsaved[0]} before refreshing project assets")
      end
      if unsaved = @asset_files.find { |_, file| file.dirty? }
        raise IO::Error.new("Save #{unsaved[0]} before refreshing project assets")
      end
      if unsaved = @sidecar_files.find { |_, file| file.dirty? }
        raise IO::Error.new("Apply or revert the import settings in #{unsaved[0]} before refreshing project assets")
      end
    end

    private def candidate(project : Project) : Candidate
      ProjectSession.candidate(project, @registry_factory, @importers, @documents)
    end

    protected def self.candidate(project : Project, factory : RegistryFactory, importers : Array(Content::Importer),
                                 documents : SceneData::DocumentRegistry = SceneData::DocumentRegistry.default) : Candidate
      registry = factory.call(project)
      all_importers = importers + documents.importers(registry)
      Candidate.new(project, registry, project.database(registry, all_importers, documents))
    end
  end
end
