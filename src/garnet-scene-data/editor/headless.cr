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
