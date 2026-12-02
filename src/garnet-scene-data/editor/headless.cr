require "json"
require "option_parser"
require "./project"
require "./session"
require "./build"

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
  # asset import PATH [--kind K] [--id ID]   track a file under the asset root
  # asset move ID PATH       move an asset and its sidecar, keeping its GUID
  # asset reimport ID        import an asset again
  # asset settings ID [KEY=VALUE ...]   show, or change and reimport with, its settings
  # ```
  #
  # Every command takes `--scene ID` to open a scene other than the startup
  # scene.
  module Headless
    USAGE = "usage: (list | validate | apply FILE [--dry-run] | build PROFILE | schema scene|operations) [--scene ID]"

    # Runs the command in *args* against the project at *project_dir*,
    # building registries with *registry_factory*, and returns the exit status.
    def self.run(args : Array(String), project_dir : String, registry_factory : ProjectSession::RegistryFactory,
                 output : IO = STDOUT, error : IO = STDERR) : Int32
      if args.first? == "asset"
        output.puts(asset(args[1..], Project.open(project_dir), registry_factory).to_json)
        return 0
      end
      verb, argument, scene, dry_run = parse(args)
      project = Project.open(project_dir)
      case verb
      when "build"
        build(project, argument || raise(ArgumentError.new(USAGE)), output, error)
      when "schema"
        output.puts(schema(argument, project, registry_factory).to_pretty_json)
        0
      else
        session = ProjectSession.new(project, registry_factory, scene)
        begin
          case verb
          when "list"     then output.puts(list(project, session).to_json)
          when "validate" then output.puts(validate(project, session).to_json)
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

    ASSET_USAGE = "usage: asset (list [--kind K] | import PATH [--kind K] [--id ID] | move ID PATH | reimport ID | settings ID [KEY=VALUE ...])"

    # Runs `asset` subcommand *args* against the project's asset database.
    def self.asset(args : Array(String), project : Project, registry_factory : ProjectSession::RegistryFactory) : JSON::Any
      kind, id, positional = parse_asset_args(args)
      verb = positional.shift? || raise ArgumentError.new(ASSET_USAGE)
      database = project.database(registry_factory.call(project))
      database.scan
      case verb
      when "list"
        raise ArgumentError.new("asset list takes no arguments. #{ASSET_USAGE}") unless positional.empty?
        JSON::Any.new(database.entries(kind).map { |entry| asset_json(database, entry) })
      when "import"
        import_asset(database, single(positional, "asset import PATH"), kind, id)
      when "move"
        raise ArgumentError.new("asset move takes ID PATH. #{ASSET_USAGE}") unless positional.size == 2
        asset_json(database, database.move(positional[0], positional[1]))
      when "reimport"
        reference = single(positional, "asset reimport ID")
        artifact = database.reimport(reference)
        asset_json(database, database.entry(reference), artifact)
      when "settings"
        asset_settings(database, positional)
      else
        raise ArgumentError.new("Unknown asset command #{verb}. #{ASSET_USAGE}")
      end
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

    # Splits `asset` *args* into the `--kind` and `--id` options and the
    # positional arguments.
    private def self.parse_asset_args(args : Array(String)) : {String?, String?, Array(String)}
      kind = nil.as(String?)
      id = nil.as(String?)
      positional = [] of String
      OptionParser.parse(args) do |parser|
        parser.on("--kind KIND", "Asset kind") { |value| kind = value }
        parser.on("--id ID", "Logical asset ID") { |value| id = value }
        parser.invalid_option { |flag| raise ArgumentError.new("Unknown option #{flag}. #{ASSET_USAGE}") }
        parser.missing_option { |flag| raise ArgumentError.new("#{flag} needs a value. #{ASSET_USAGE}") }
        parser.unknown_args { |before, after| positional.concat(before).concat(after) }
      end
      {kind, id, positional}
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

    # An asset's id, kind, path, settings and the importer's setting fields.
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
          json.field "settings", entry.settings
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
    # `expected` and `actual` (see `SceneData::Error`); anything else is
    # `{"code": "error"}` (`"usage"` for bad arguments) with its message.
    def self.failure(command : String?, ex : Exception) : String
      JSON.build do |json|
        json.object do
          json.field "command", command
          if ex.is_a?(SceneData::Error)
            json.field "code", ex.code
            json.field "message", ex.message
            ex.path.try { |value| json.field "path", value }
            ex.expected.try { |value| json.field "expected", value }
            ex.actual.try { |value| json.field "actual", value }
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
      positional = [] of String
      OptionParser.parse(args[1..]) do |parser|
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
      {verb, positional.first?, scene, dry_run}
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
    def self.validate(project : Project, session : ProjectSession)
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
