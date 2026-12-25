require "json"
require "option_parser"
require "./project"
require "./session"
require "./modes"
require "./build"
require "./transactions"

module Garnet::Editor
  # Scene commands without a window, for the CLI (`garnet scene ...`),
  # scripts and agents. They run inside the project's editor build, which has
  # the project's compiled component types, so they validate and edit scenes
  # exactly as the editor does. Results are JSON on standard output; errors
  # are JSON on standard error with a nonzero exit status.
  #
  # ```text
  # list                     assets, profiles and the startup scene
  # validate                 import every asset and open every scene
  # apply FILE [--dry-run]   apply a JSON array of scene operations
  # build PROFILE            compile a player with a build profile
  # schema scene|operations  JSON Schema of this project's scenes or of edits
  # asset list [--kind K]    assets with their kinds, paths and import settings
  # asset kinds              registered editable asset document kinds
  # asset import PATH [--kind K] [--id ID]   track a file under the asset root
  # asset move ID PATH       move an asset and its sidecar, keeping its GUID
  # asset reimport ID        import an asset again
  # asset settings ID [KEY=VALUE ...]   show, or change and reimport with, its settings
  # asset apply ID FILE [--dry-run] [--revision N]   apply JSON operations to an editable asset
  # asset apply --batch FILE [--dry-run]   apply operations to several documents as one transaction
  # asset validate [ID]      validate one editable asset, or all of them
  # asset schema KIND [--operations] [--schema NAME] JSON Schema of a document kind or its edits
  # asset schema KIND --errors   the error codes documents of that kind report
  # asset find QUERY         assets matching a search (kind:, in:, label:, is:, ...)
  # asset operations FILE [--dry-run]   apply asset operations (moves, labels, presets, ...)
  # asset problems [QUERY]   what the project's validators report, with quick fixes
  # asset migrate            remove importer defaults repeated in sidecars
  # ```
  #
  # Every command takes `--scene ID` to open a scene other than the startup
  # scene.
  module Headless
    USAGE = "usage: (list | validate [--materials-manifest FILE] | apply FILE [--dry-run] | build PROFILE | schema scene|operations) [--scene ID]"

    # Runs the command in *args* against the project at *project_dir*,
    # building registries with *registry_factory*, and returns the exit status.
    def self.run(args : Array(String), project_dir : String, registry_factory : ProjectSession::RegistryFactory,
                 output : IO = STDOUT, error : IO = STDERR,
                 documents : SceneData::DocumentRegistry = PluginSet.discover.document_registry) : Int32
      if args.first? == "asset"
        output.puts(asset(args[1..], Project.open(project_dir), registry_factory, documents).to_json)
        return 0
      end
      verb, argument, scene, dry_run = parse(args)
      project = Project.open(project_dir)
      case verb
      when "build"
        registry = registry_factory.call(project)
        database = project.database(registry, documents.importers(registry), documents)
        database.scan
        project.validate_material_bakes(database, registry)
        build(project, argument || raise(ArgumentError.new(USAGE)), output, error)
      when "schema"
        output.puts(schema(argument, project, registry_factory).to_pretty_json)
        0
      else
        session = ProjectSession.new(project, registry_factory, scene, documents: documents)
        begin
          case verb
          when "list"     then output.puts(list(project, session).to_json)
          when "validate" then output.puts(validate(project, session, argument).to_json)
          else                 output.puts(apply(session, File.read(argument || raise(ArgumentError.new(USAGE))), dry_run).to_json)
          end
          0
        ensure
          session.close
        end
      end
    rescue ex : Exception
      error.puts(failure(args.first?, ex))
      1
    end

    ASSET_USAGE = "usage: asset (list [--kind K] | kinds | import PATH [--kind K] [--id ID] | move ID PATH | reimport ID | settings ID [KEY=VALUE ...] | apply ID FILE [--dry-run] [--revision N] | apply --batch FILE [--dry-run] | validate [ID] | schema KIND [--operations | --errors] [--schema NAME] | find QUERY | operations FILE [--dry-run] [--revision N] | problems [QUERY] | migrate)"

    # Runs `asset` subcommand *args* against the project's asset database.
    def self.asset(args : Array(String), project : Project, registry_factory : ProjectSession::RegistryFactory,
                   documents : SceneData::DocumentRegistry = PluginSet.discover.document_registry) : JSON::Any
      opts = parse_asset_args(args)
      positional = opts.positional
      verb = positional.shift? || raise ArgumentError.new(ASSET_USAGE)
      if verb == "kinds"
        raise ArgumentError.new("asset kinds takes no arguments. #{ASSET_USAGE}") unless positional.empty?
        return JSON::Any.new(documents.kinds.map { |name| JSON::Any.new(name) })
      end
      return batch_apply(project, registry_factory, documents, opts) if verb == "apply" && opts.batch
      return library_command(verb, project, registry_factory, documents, opts) if verb.in?("operations", "find")
      registry = registry_factory.call(project)
      if verb == "schema"
        kind_name = single(positional, "asset schema KIND")
        type = documents[kind_name]
        raise ArgumentError.new("Pass at most one of --operations and --errors. #{ASSET_USAGE}") if opts.operations && opts.errors
        return type.error_catalog if opts.errors
        return opts.operations ? type.operations_schema(registry) : type.document_schema(registry, opts.schema)
      end
      database = project.database(registry, documents.importers(registry), documents)
      database.scan
      asset_database_command(verb, opts, project, database, registry, documents)
    end

    private def self.asset_database_command(verb : String, opts : AssetOptions, project : Project,
                                            database : Content::AssetDatabase, registry : SceneData::Registry,
                                            documents : SceneData::DocumentRegistry) : JSON::Any
      positional = opts.positional
      case verb
      when "list"
        raise ArgumentError.new("asset list takes no arguments. #{ASSET_USAGE}") unless positional.empty?
        JSON::Any.new(database.entries(opts.kind).map { |entry| asset_json(database, entry) })
      when "import"
        import_asset(database, single(positional, "asset import PATH"), opts.kind, opts.id)
      when "move"
        raise ArgumentError.new("asset move takes ID PATH. #{ASSET_USAGE}") unless positional.size == 2
        asset_json(database, database.move(positional[0], positional[1]))
      when "reimport"
        reference = single(positional, "asset reimport ID")
        asset_json(database, database.entry(reference), database.reimport(reference))
      when "settings"
        asset_settings(database, positional)
      when "apply"
        raise ArgumentError.new("asset apply takes ID FILE. #{ASSET_USAGE}") unless positional.size == 2
        asset_apply(project, database, registry, documents, positional[0], File.read(positional[1]), opts.dry_run, opts.revision)
      when "validate"
        raise ArgumentError.new("asset validate takes at most one ID. #{ASSET_USAGE}") if positional.size > 1
        asset_validate(project, database, registry, documents, positional.first?)
      else
        maintenance_command(verb, database, positional)
      end
    end

    # `asset problems` (what the validators report) and `asset migrate`
    # (sidecars without repeated importer defaults). Raises for other verbs.
    private def self.maintenance_command(verb : String, database : Content::AssetDatabase, positional : Array(String)) : JSON::Any
      case verb
      when "problems"
        problems = AssetValidation.filter(AssetValidation.run(database, PluginSet.discover), positional.join(' '))
        JSON.parse({total: problems.size, problems: problems}.to_json)
      when "migrate"
        raise ArgumentError.new("asset migrate takes no arguments. #{ASSET_USAGE}") unless positional.empty?
        compacted = database.compact_sidecars
        database.scan
        JSON::Any.new({"compacted" => JSON::Any.new(compacted.map { |path| JSON::Any.new(path) })})
      else
        raise ArgumentError.new("Unknown asset command #{verb}. #{ASSET_USAGE}")
      end
    end

    # `asset find` and `asset operations`, the library commands.
    private def self.library_command(verb : String, project : Project, registry_factory : ProjectSession::RegistryFactory,
                                     documents : SceneData::DocumentRegistry, opts : AssetOptions) : JSON::Any
      if verb == "find"
        find_assets(project, registry_factory, documents, opts.positional)
      else
        asset_operations(project, registry_factory, documents, opts)
      end
    end

    # The assets matching a `Content::AssetQuery` (the words of *positional*).
    private def self.find_assets(project : Project, registry_factory : ProjectSession::RegistryFactory,
                                 documents : SceneData::DocumentRegistry, positional : Array(String)) : JSON::Any
      raise ArgumentError.new("asset find takes a QUERY. #{ASSET_USAGE}") if positional.empty?
      registry = registry_factory.call(project)
      database = project.database(registry, documents.importers(registry), documents)
      database.scan
      JSON::Any.new(database.find(positional.join(' ')).map { |entry| asset_json(database, entry) })
    end

    # Applies the asset operations in the file (see `AssetOperations`) to the
    # project, or with `--dry-run` prints what they would change.
    private def self.asset_operations(project : Project, registry_factory : ProjectSession::RegistryFactory,
                                      documents : SceneData::DocumentRegistry, opts : AssetOptions) : JSON::Any
      file = single(opts.positional, "asset operations FILE")
      operations = JSON.parse(File.read(file)).as_a? ||
                   raise SceneData::Error.new("An asset operations file holds a JSON array", code: "invalid_json")
      session = ProjectSession.new(project, registry_factory, documents: documents)
      begin
        library = AssetOperations.new(session)
        return JSON::Any.new({"dry_run" => JSON::Any.new(true), "plan" => JSON::Any.new(library.plan(operations))}) if opts.dry_run
        results = library.apply(operations, revision: opts.revision)
        JSON::Any.new({"results" => JSON::Any.new(results)})
      ensure
        session.close
      end
    end

    private record AssetOptions, kind : String?, id : String?, schema : String?, dry_run : Bool,
      operations : Bool, errors : Bool, batch : Bool, revision : UInt64?, positional : Array(String)

    private def self.asset_apply(project : Project, database : Content::AssetDatabase, registry : SceneData::Registry,
                                 documents : SceneData::DocumentRegistry, reference : String, json : String,
                                 dry_run : Bool, revision : UInt64?) : JSON::Any
      parsed = JSON.parse(json)
      ops = parsed.as_a? || raise SceneData::Error.new("Asset operations must be a JSON array", code: "invalid_json")
      file = project.open_document(reference, documents, registry, database)
      doc = file.asset_document
      inverse = doc.apply_json(ops, expected_revision: revision)
      unless dry_run
        file.save
        database.scan
        database.reimport(file.reference) if database.importer?(file.kind)
      end
      result = {
        "id"       => JSON::Any.new(file.reference),
        "kind"     => JSON::Any.new(file.kind),
        "revision" => JSON::Any.new(doc.revision.to_i64),
        "dry_run"  => JSON::Any.new(dry_run),
        "inverse"  => JSON::Any.new(inverse),
        "document" => doc.tree,
      }
      doc.metadata.each { |key, value| result[key] = value }
      JSON::Any.new(result)
    rescue ex : JSON::ParseException
      raise SceneData::Error.new("Invalid asset operations JSON: #{ex.message}", code: "invalid_json")
    end

    # Applies a transaction file (`{"label": ..., "documents": [{"document":
    # ID, "operations": [...], "revision": N}, ...]}`, see
    # `TransactionPart.parse_batch`) to scenes and editable assets as one
    # all-or-nothing edit, then, unless *dry_run*, saves the documents as
    # one `FileCommit`: every file is written to a temporary file first and
    # then renamed into place, and a failure rolls back the files already
    # renamed. Each file is replaced atomically, but the set is not: a crash
    # during the renames can leave some files new and some old.
    private def self.batch_apply(project : Project, registry_factory : ProjectSession::RegistryFactory,
                                 documents : SceneData::DocumentRegistry, opts : AssetOptions) : JSON::Any
      raise ArgumentError.new("asset apply --batch takes FILE. #{ASSET_USAGE}") unless opts.positional.size == 1
      raise ArgumentError.new("asset apply --batch takes revisions per document, not --revision. #{ASSET_USAGE}") if opts.revision
      dry_run = opts.dry_run
      label, parts = TransactionPart.parse_batch(JSON.parse(File.read(opts.positional[0])))
      session = ProjectSession.new(project, registry_factory, documents: documents)
      begin
        results = if dry_run
                    trees = session.check_transaction(parts)
                    parts.map_with_index do |part, index|
                      target = session.target(part.document)
                      batch_json(target.reference, target.kind, target.revision, trees[index])
                    end
                  else
                    transaction = session.transact(label || "Batch edit", parts)
                    session.save_transaction(transaction)
                    reimport_assets(session, transaction)
                    transaction.steps.map do |step|
                      target = step.target
                      batch_json(target.reference, target.kind, target.revision, target.tree)
                    end
                  end
        JSON::Any.new({"label" => JSON::Any.new(label), "dry_run" => JSON::Any.new(dry_run), "documents" => JSON::Any.new(results)})
      ensure
        session.close
      end
    rescue ex : JSON::ParseException
      raise SceneData::Error.new("Invalid transaction JSON: #{ex.message}", code: "invalid_json")
    end

    # Rescans after a saved transaction and reimports its editable assets
    # whose kinds have importers.
    private def self.reimport_assets(session : ProjectSession, transaction : Transaction) : Nil
      assets = [] of EditableFile
      transaction.steps.each { |step| step.target.as?(AssetTarget).try { |target| assets << target.file } }
      return if assets.empty?
      database = session.database
      database.scan
      assets.each { |file| database.reimport(file.reference) if database.importer?(file.kind) }
    end

    private def self.batch_json(reference : String, kind : String, revision : UInt64, tree : JSON::Any) : JSON::Any
      JSON::Any.new({"id" => JSON::Any.new(reference), "kind" => JSON::Any.new(kind),
                     "revision" => JSON::Any.new(revision.to_i64), "document" => tree})
    end

    private def self.asset_validate(project : Project, database : Content::AssetDatabase, registry : SceneData::Registry,
                                    documents : SceneData::DocumentRegistry, reference : String?) : JSON::Any
      entries = if reference
                  [database.entry(reference)]
                else
                  documents.kinds.flat_map { |kind| database.entries(kind) }
                end
      validated = entries.map do |entry|
        file = project.open_document(entry.reference, documents, registry, database)
        file.asset_document.validate
        JSON::Any.new({"id" => JSON::Any.new(entry.reference), "kind" => JSON::Any.new(entry.kind)})
      end
      JSON::Any.new({"validated" => JSON::Any.new(validated), "status" => JSON::Any.new("valid")})
    end

    # Tracks and imports *path*, as *kind* when given or else by extension.
    private def self.import_asset(database : Content::AssetDatabase, path : String, kind : String?, id : String?) : JSON::Any
      type = kind || database.importer_for?(path).try(&.kind) || raise ArgumentError.new("No importer claims #{path}; pass --kind")
      entry = database.track(path, type, id: id)
      database.scan
      database.import(entry.reference)
      asset_json(database, database.entry(entry.guid))
    end

    # Shows an asset's settings, after applying any KEY=VALUE pairs in *args*.
    private def self.asset_settings(database : Content::AssetDatabase, args : Array(String)) : JSON::Any
      reference = args.shift? || raise ArgumentError.new("asset settings takes ID [KEY=VALUE ...]. #{ASSET_USAGE}")
      apply_settings(database, reference, args) unless args.empty?
      asset_json(database, database.entry(reference))
    end

    # Splits `asset` *args* into options and positional arguments.
    private def self.parse_asset_args(args : Array(String)) : AssetOptions
      kind = nil.as(String?)
      id = nil.as(String?)
      schema = nil.as(String?)
      dry_run = false
      operations = false
      errors = false
      batch = false
      revision = nil.as(UInt64?)
      positional = [] of String
      OptionParser.parse(args) do |parser|
        parser.on("--kind KIND", "Asset kind") { |value| kind = value }
        parser.on("--id ID", "Logical asset ID") { |value| id = value }
        parser.on("--schema NAME", "Data schema ID for asset schema") { |value| schema = value }
        parser.on("--dry-run", "Validate and print edits without writing them") { dry_run = true }
        parser.on("--operations", "Print the operations JSON Schema for asset schema") { operations = true }
        parser.on("--errors", "Print the error codes of a document kind for asset schema") { errors = true }
        parser.on("--batch", "Apply a multi-document transaction file with asset apply") { batch = true }
        parser.on("--revision N", "Expected document revision for asset apply") do |value|
          revision = value.to_u64? || raise ArgumentError.new("--revision must be a non-negative integer")
        end
        parser.invalid_option { |flag| raise ArgumentError.new("Unknown option #{flag}. #{ASSET_USAGE}") }
        parser.missing_option { |flag| raise ArgumentError.new("#{flag} needs a value. #{ASSET_USAGE}") }
        parser.unknown_args { |before, after| positional.concat(before).concat(after) }
      end
      AssetOptions.new(kind, id, schema, dry_run, operations, errors, batch, revision, positional)
    end

    # Merges KEY=VALUE *pairs* into the asset's settings and reimports it.
    private def self.apply_settings(database : Content::AssetDatabase, reference : String, pairs : Array(String)) : Nil
      settings = database.settings(reference).as_h.dup
      pairs.each do |pair|
        key, separator, text = pair.partition('=')
        raise ArgumentError.new("Expected KEY=VALUE, not #{pair}") if separator.empty? || key.empty?
        settings[key] = setting_value(text)
      end
      database.update(reference, settings: JSON::Any.new(settings))
      database.scan
      database.import(reference)
    end

    # A command-line setting value: JSON when it parses (numbers, true,
    # false, quoted text), otherwise the text itself.
    def self.setting_value(text : String) : JSON::Any
      JSON.parse(text)
    rescue JSON::ParseException
      JSON::Any.new(text)
    end

    private def self.single(positional : Array(String), usage : String) : String
      raise ArgumentError.new("#{usage}. #{ASSET_USAGE}") unless positional.size == 1
      positional.first
    end

    # An asset's id, kind, path, labels, settings (only those that differ
    # from the importer's defaults), effective settings (what it imports
    # with) and the importer's setting fields.
    def self.asset_json(database : Content::AssetDatabase, entry : Content::AssetDatabase::Entry,
                        artifact : Content::Source? = nil) : JSON::Any
      fields = database.importer?(entry.kind).try(&.settings_fields) || [] of Content::SettingField
      JSON.parse(JSON.build do |json|
        json.object do
          json.field "id", entry.reference
          json.field "guid", entry.guid
          json.field "kind", entry.kind
          json.field "path", entry.path
          json.field "revision", entry.revision
          json.field "labels", entry.labels
          json.field "settings", entry.settings
          json.field "effective_settings", database.effective_settings(entry.guid)
          json.field "fields" do
            json.array do
              fields.each do |field|
                json.object do
                  json.field "key", field.key
                  json.field "kind", field.kind.to_s
                  json.field "default", field.default
                  field.label.try { |text| json.field "label", text }
                  field.minimum.try { |value| json.field "minimum", value }
                  field.maximum.try { |value| json.field "maximum", value }
                  field.options.try { |values| json.field "options", values }
                end
              end
            end
          end
          if source = artifact
            json.field "artifact", source.is_a?(Content::FileSource) ? source.path : nil
          end
        end
      end)
    end

    # The JSON reporting *ex*: scene data errors carry their `code`, `path`,
    # `expected`, `actual` and any `domain` and `domain_code` (see
    # `SceneData::Error`); anything else is `{"code": "error"}` (`"usage"`
    # for bad arguments) with its message.
    def self.failure(command : String?, ex : Exception) : String
      JSON.build do |json|
        json.object do
          json.field "command", command
          if ex.is_a?(SceneData::Error)
            ex.json_fields(json)
          else
            json.field "code", ex.is_a?(ArgumentError) ? "usage" : "error"
            json.field "message", ex.message || ex.class.name
          end
        end
      end
    end

    # {verb, argument, scene, dry_run}. Raises `ArgumentError` for bad usage.
    def self.parse(args : Array(String)) : {String, String?, String?, Bool}
      verb = args.first? || raise ArgumentError.new(USAGE)
      scene = nil.as(String?)
      dry_run = false
      manifest = nil.as(String?)
      positional = [] of String
      OptionParser.parse(args[1..]) do |parser|
        parser.on("--materials-manifest FILE", "Also check staged material dependencies") { |file| manifest = file }
        parser.on("--scene ID", "Open this scene by asset ID") { |id| scene = id }
        parser.on("--dry-run", "Validate and print edits without writing them") { dry_run = true }
        parser.invalid_option { |flag| raise ArgumentError.new("Unknown option #{flag}. #{USAGE}") }
        parser.missing_option { |flag| raise ArgumentError.new("#{flag} needs a value. #{USAGE}") }
        parser.unknown_args { |before, after| positional.concat(before).concat(after) }
      end
      expected = verb.in?("apply", "build", "schema") ? 1 : 0
      raise ArgumentError.new("Unknown command #{verb}. #{USAGE}") unless verb.in?("list", "validate", "apply", "build", "schema")
      raise ArgumentError.new("#{verb} takes #{expected} argument#{expected == 1 ? "" : "s"}. #{USAGE}") unless positional.size == expected
      raise ArgumentError.new("--dry-run only applies to apply") if dry_run && verb != "apply"
      raise ArgumentError.new("--materials-manifest only applies to validate") if manifest && verb != "validate"
      {verb, manifest || positional.first?, scene, dry_run}
    end

    # The JSON Schema of this project's scene documents (`scene`), built from
    # its registry, or of scene operations (`operations`).
    def self.schema(kind : String?, project : Project, registry_factory : ProjectSession::RegistryFactory) : JSON::Any
      case kind
      when "scene"      then SceneData::JSONSchema.document(registry_factory.call(project))
      when "operations" then SceneData::JSONSchema.operations
      else                   raise ArgumentError.new("schema takes scene or operations. #{USAGE}")
      end
    end

    # The project's assets, with dependencies, build profiles and startup scene.
    def self.list(project : Project, session : ProjectSession)
      database = session.database
      assets = database.entries.map do |entry|
        {id: entry.reference, guid: entry.guid, kind: entry.kind, path: entry.path,
         dependencies: entry.dependencies.map { |guid| database.entry(guid).reference }}
      end
      profiles = project.profiles.map { |profile| {id: profile.id, target: profile.target, release: profile.release, bundle: profile.bundle} }
      {project: project.name, startup: project.startup(database), assets: assets, profiles: profiles}
    end

    # Opens every scene, which imports and validates it against the registry.
    def self.validate(project : Project, session : ProjectSession, manifest : String? = nil)
      project.validate_material_bakes(session.database, session.registry, manifest: manifest)
      scenes = session.database.entries("scene").map(&.reference)
      scenes.each { |id| session.activate(id) }
      {project: project.name, scenes: scenes, status: "valid"}
    end

    # Applies a JSON array of `SceneData::Operation`s to the open scene as
    # one undoable edit, saving it unless *dry_run*.
    def self.apply(session : ProjectSession, json : String, dry_run : Bool)
      operations = JSON.parse(json).as_a?.try(&.map { |item| SceneData::Operation.parse(item) }) ||
                   raise SceneData::Error.new("Scene operations must be a JSON array", code: "invalid_json")
      scene = session.active
      scene.document.apply(operations)
      scene.save unless dry_run
      {scene: session.active_id, revision: scene.document.revision, dry_run: dry_run, document: JSON.parse(scene.document.to_json)}
    end

    # Compiles a player with build profile *profile*, streaming the build log
    # to *error*, and returns the exit status.
    def self.build(project : Project, profile : String, output : IO, error : IO) : Int32
      job = BuildJob.new(project, project.profile(profile))
      begin
        success = job.wait
        error.print(job.log)
        output.puts({project: project.name, success: success, output: job.output}.to_json)
        success ? 0 : 1
      ensure
        job.close
      end
    end
  end
end
