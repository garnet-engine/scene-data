require "json"
require "garnet-content"

module Garnet::Editor
  # One problem a `Validator` found in a project's assets: which validator
  # (*validator*, its plugin id), a stable *code* in its *domain* (such as
  # `"assets"`/`"unresolved_reference"`), how bad it is, what is wrong, the
  # asset it concerns (its reference, when it concerns one) and the file
  # *path* under the asset root, plus quick *fixes*.
  struct AssetProblem
    # How bad a problem is. Errors break imports or references; warnings
    # are likely mistakes; notes are tidying.
    enum Severity
      Error
      Warning
      Note
    end

    getter validator : String, domain : String, code : String, severity : Severity, message : String
    getter asset : String?, path : String, fixes : Array(AssetFix)

    def initialize(@validator : String, @domain : String, @code : String, @severity : Severity, @message : String,
                   @path : String, *, @asset : String? = nil, @fixes : Array(AssetFix) = [] of AssetFix)
    end

    # What tools and the CLI print: every field, severity in lower case.
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "validator", @validator
        json.field "domain", @domain
        json.field "code", @code
        json.field "severity", @severity.to_s.downcase
        json.field "message", @message
        json.field "asset", @asset
        json.field "path", @path
        json.field "fixes", @fixes
      end
    end
  end

  # A quick fix for an `AssetProblem`: asset operations (see
  # `AssetOperations`) that resolve it, applied as one undoable batch.
  record AssetFix, title : String, operations : Array(JSON::Any) do
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "title", title
        json.field "operations", operations
      end
    end
  end

  # Where a `Validator` reports what it finds (see `Validator#validate`).
  class ProblemReport
    getter problems = [] of AssetProblem
    @validator = ""
    @domain = ""

    protected def start(@validator : String, @domain : String) : Nil
    end

    # Reports a problem with asset *entry*.
    def add(entry : Content::AssetDatabase::Entry, code : String, severity : AssetProblem::Severity, message : String,
            fixes : Array(AssetFix) = [] of AssetFix) : Nil
      @problems << AssetProblem.new(@validator, @domain, code, severity, message, entry.path, asset: entry.reference, fixes: fixes)
    end

    # Reports a problem with the file at *path* under the asset root, which
    # isn't a tracked asset.
    def add(path : String, code : String, severity : AssetProblem::Severity, message : String,
            fixes : Array(AssetFix) = [] of AssetFix) : Nil
      @problems << AssetProblem.new(@validator, @domain, code, severity, message, path, fixes: fixes)
    end

    # A quick fix applying *operations*, each built from an op name and fields.
    def self.fix(title : String, *operations : Hash(String, _)) : AssetFix
      AssetFix.new(title, operations.map { |fields| JSON.parse(fields.to_json) }.to_a)
    end
  end

  # A plugin that checks a project's assets and reports problems: broken
  # references, failed imports, settings to tidy, or a game's own rules
  # (every sound under `music/` streams, textures are powers of two). The
  # Assets mode lists them in its Problems view, the MCP server's
  # `validate_assets` tool and `garnet asset problems` report them, and each
  # problem may carry quick fixes made of asset operations.
  #
  # Validators belong to the editor itself (no mode), so headless tools
  # run them too. Each declares its *domain* and the codes it reports, so
  # tools and specs can rely on them.
  #
  # ```
  # @[Garnet::Editor::Plugin(id: "game.music_streams")]
  # class MusicStreams < Garnet::Editor::Validator
  #   def domain : String
  #     "game"
  #   end
  #
  #   def codes : Hash(String, String)
  #     {"music_not_streamed" => "Music should stream from disk"}
  #   end
  #
  #   def validate(database : Garnet::Content::AssetDatabase, report : Garnet::Editor::ProblemReport) : Nil
  #     database.entries.each do |entry|
  #       next unless entry.kind == "sound" && entry.path.starts_with?("music/")
  #       next if database.effective_settings(entry.guid)["stream"]?.try(&.as_bool?)
  #       report.add(entry, "music_not_streamed", :warning, "Music doesn't stream",
  #         [Garnet::Editor::ProblemReport.fix("Stream it", {"op" => "set_settings", "asset" => entry.guid, "values" => {"stream" => true}})])
  #     end
  #   end
  # end
  # ```
  @[PluginKind]
  abstract class Validator < EditorPlugin
    # The domain of this validator's codes (`AssetProblem#domain`).
    def domain : String
      "assets"
    end

    # The codes this validator reports, with what each means.
    abstract def codes : Hash(String, String)

    # Reports the problems in *database*'s assets to *report*.
    abstract def validate(database : Content::AssetDatabase, report : ProblemReport) : Nil
  end

  # Runs validators over a project's assets (see `Validator`).
  module AssetValidation
    # The problems every validator in *validators* finds in *database*,
    # errors first, then by path. *ids* pairs each validator with its plugin
    # id. A validator that raises is reported as a problem of its own
    # (domain `"assets"`, code `validator_failed`) instead of stopping the rest.
    def self.run(database : Content::AssetDatabase, validators : Enumerable({String, Validator})) : Array(AssetProblem)
      report = ProblemReport.new
      validators.each do |id, validator|
        report.start(id, validator.domain)
        begin
          validator.validate(database, report)
        rescue error : Exception
          report.start(id, "assets")
          report.add("", "validator_failed", :error, "Validator #{id} failed: #{error.message}")
        end
      end
      report.problems.sort_by { |problem| {problem.severity.value, problem.path, problem.code} }
    end

    # The problems every discovered validator in *plugins* finds in *database*.
    def self.run(database : Content::AssetDatabase, plugins : PluginSet) : Array(AssetProblem)
      run(database, validators(plugins))
    end

    # The validators of *plugins*, each with its plugin id.
    def self.validators(plugins : PluginSet) : Array({String, Validator})
      plugins.plugin_infos.compact_map do |info|
        validator = info.plugin.as?(Validator) || next
        {info.id, validator}
      end
    end

    # *problems* kept by *query*: words that must each appear in a
    # problem's message, path, asset or code, and `severity:`, `code:` or
    # `validator:` fields that must match exactly.
    def self.filter(problems : Array(AssetProblem), query : String) : Array(AssetProblem)
      words = query.split.reject(&.empty?)
      problems.select do |problem|
        words.all? { |word| matches?(problem, word.downcase) }
      end
    end

    private def self.matches?(problem : AssetProblem, word : String) : Bool
      if (colon = word.index(':')) && colon > 0
        value = word[(colon + 1)..]
        case word[0, colon]
        when "severity"  then return problem.severity.to_s.downcase == value
        when "code"      then return problem.code == value
        when "validator" then return problem.validator == value
        end
      end
      {problem.message, problem.path, problem.asset || "", problem.code}.any?(&.downcase.includes?(word))
    end
  end

  # Built-in validator: references by path or ID to assets that don't
  # exist.
  @[Plugin(id: "assets.references")]
  class ReferenceValidator < Validator
    def codes : Hash(String, String)
      {"unresolved_reference" => "The asset names another asset that doesn't exist"}
    end

    def validate(database : Content::AssetDatabase, report : ProblemReport) : Nil
      database.entries.each do |entry|
        entry.unresolved.each do |reference|
          report.add(entry, "unresolved_reference", :error, "#{entry.path} refers to #{reference}, which doesn't exist")
        end
      end
    end
  end

  # Built-in validator: assets whose latest import failed, with a quick fix
  # that reimports them.
  @[Plugin(id: "assets.imports")]
  class ImportValidator < Validator
    def codes : Hash(String, String)
      {"import_failed" => "The asset's latest import failed; its last good artifact is used"}
    end

    def validate(database : Content::AssetDatabase, report : ProblemReport) : Nil
      database.entries.each do |entry|
        status = database.import_status(entry.guid) || next
        next unless status.failed?
        report.add(entry, "import_failed", :error, "Import failed: #{status.message || "unknown error"}",
          [ProblemReport.fix("Reimport", {"op" => "reimport", "assets" => [entry.guid]})])
      end
    end
  end

  # Built-in validator: sidecars that repeat importer defaults (written
  # before defaults were left out) and sidecars whose asset file is gone.
  @[Plugin(id: "assets.sidecars")]
  class SidecarValidator < Validator
    def codes : Hash(String, String)
      {"pinned_defaults" => "The sidecar repeats importer defaults, so later default changes won't reach it",
       "orphan_sidecar"  => "The sidecar's asset file is gone"}
    end

    def validate(database : Content::AssetDatabase, report : ProblemReport) : Nil
      database.entries.each do |entry|
        keys = database.pinned_defaults(entry.guid)
        next if keys.empty?
        report.add(entry, "pinned_defaults", :note, "Sidecar repeats the default #{keys.join(", ")}",
          [ProblemReport.fix("Remove default values", {"op" => "compact_settings", "assets" => [entry.guid]})])
      end
      orphans(database.root, "") do |sidecar|
        report.add(sidecar, "orphan_sidecar", :warning, "#{sidecar} has no asset file",
          [ProblemReport.fix("Delete the sidecar", {"op" => "remove_files", "paths" => [sidecar]})])
      end
    end

    # Yields each sidecar under *folder* without its asset file, skipping
    # hidden folders as scans do.
    private def orphans(root : String, folder : String, &block : String ->) : Nil
      directory = folder.empty? ? root : File.join(root, folder)
      Dir.each_child(directory) do |name|
        next if name.starts_with?('.')
        relative = folder.empty? ? name : "#{folder}/#{name}"
        path = File.join(directory, name)
        if Dir.exists?(path)
          orphans(root, relative, &block)
        elsif name.ends_with?(Content::AssetDatabase::SIDECAR)
          asset = path.rchop(Content::AssetDatabase::SIDECAR)
          block.call(relative) unless File.exists?(asset)
        end
      end
    end
  end
end
