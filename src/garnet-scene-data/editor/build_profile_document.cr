require "json"
require "garnet-cli/build_profile"
require "../../garnet-scene-data"
require "./project"
require "./file_commit"

module Garnet::Editor
  # A saved build profile (`CLI::BuildProfile`) open for editing: its JSON
  # tree, changed by operations that are validated by the same parser
  # `garnet build --profile` uses, with undo and redo.
  #
  # Operations (each an object with `op`):
  #
  # | op | Fields | Effect |
  # | --- | --- | --- |
  # | `set` | `path` (keys), `value` | Sets the value at *path*, creating objects on the way |
  # | `unset` | `path` | Removes the value at *path* |
  # | `replace` | `profile` | Replaces the whole profile |
  #
  # ```json
  # [{"op": "set", "path": ["content", "exclude"], "value": ["dev/**"]},
  #  {"op": "set", "path": ["configuration"], "value": "debug"}]
  # ```
  #
  # An invalid result raises `SceneData::Error` with the problem's path;
  # build-profile specific problems carry `domain: "build_profile"` and a
  # `domain_code` (`unknown_target`, `invalid_backend`, ...).
  class BuildProfileDocument < SceneData::AssetDocument
    KIND = "build_profile"

    getter id : String
    getter revision : UInt64 = 0_u64
    getter tree : JSON::Any
    @undo = [] of JSON::Any
    @redo = [] of JSON::Any

    def initialize(@id : String, tree : JSON::Any, @project : CLI::Project? = nil)
      @tree = tree
      validate
    end

    def kind : String
      KIND
    end

    # The profile as the CLI reads it.
    def profile : CLI::BuildProfile
      CLI::BuildProfile.parse(@tree, @id, @project)
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      if expected_revision && expected_revision != @revision
        raise SceneData::Error.new("The build profile changed (revision #{@revision}, expected #{expected_revision})",
          code: "revision_conflict", expected: expected_revision.to_s, actual: @revision.to_s)
      end
      after = preview(operations)
      before = @tree
      return [] of JSON::Any if after == before
      @undo << before
      @redo.clear
      @tree = after
      @revision &+= 1
      [JSON::Any.new({"op" => JSON::Any.new("replace"), "profile" => before})]
    end

    # The tree *operations* would make, checked, without changing anything.
    def preview(operations : Array(JSON::Any)) : JSON::Any
      tree = operations.each_with_index.reduce(@tree) { |current, (operation, index)| step(current, operation, index) }
      check(tree)
      tree
    end

    def validate : Nil
      check(@tree)
    end

    def undo : Bool
      previous = @undo.pop? || return false
      @redo << @tree
      @tree = previous
      @revision &+= 1
      true
    end

    def redo : Bool
      following = @redo.pop? || return false
      @undo << @tree
      @tree = following
      @revision &+= 1
      true
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    def metadata : Hash(String, JSON::Any)
      {"profile" => JSON::Any.new(@id)}
    end

    # Raises the first problem of *tree* as a `SceneData::Error`.
    private def check(tree : JSON::Any) : Nil
      problem = CLI::BuildProfile.problems(tree, @id, @project).first? || return
      code = case problem.code
             when "missing_property", "invalid_json" then problem.code
             when "unknown_key"                      then "unknown_property"
             else                                         "invalid_value"
             end
      domain = SceneData::Error.domain_code?(problem.code) ? problem.code : nil
      raise SceneData::Error.new(problem.message, code: code, path: problem.path, domain: domain ? KIND : nil, domain_code: domain)
    end

    private def step(tree : JSON::Any, operation : JSON::Any, index : Int32) : JSON::Any
      object = operation.as_h? || raise SceneData::Error.new("Operation #{index} must be an object", code: "invalid_json", path: index.to_s)
      op = object["op"]?.try(&.as_s?) || raise SceneData::Error.new("Operation #{index} needs an op", code: "missing_property", path: "#{index}.op")
      case op
      when "set"
        value = object["value"]? || raise SceneData::Error.new("Operation #{index} needs a value", code: "missing_property", path: "#{index}.value")
        write(tree, keys(object, index), value)
      when "unset"
        write(tree, keys(object, index), nil)
      when "replace"
        replaced = object["profile"]?
        return replaced if replaced && replaced.as_h?
        raise SceneData::Error.new("profile must be an object", code: "invalid_value", path: "#{index}.profile")
      else
        raise SceneData::Error.new("Unknown build profile operation #{op}", code: "invalid_value", path: "#{index}.op",
          expected: "set, unset or replace", actual: op)
      end
    end

    private def keys(object : Hash(String, JSON::Any), index : Int32) : Array(String)
      path = object["path"]?.try(&.as_a?) || raise SceneData::Error.new("Operation #{index} needs a path", code: "missing_property", path: "#{index}.path")
      keys = path.map { |key| key.as_s? || raise SceneData::Error.new("path holds object keys", code: "invalid_value", path: "#{index}.path") }
      raise SceneData::Error.new("path must name a key", code: "invalid_value", path: "#{index}.path") if keys.empty?
      keys
    end

    # *tree* with the value at *keys* set to *value* (removed when nil).
    private def write(tree : JSON::Any, keys : Array(String), value : JSON::Any?) : JSON::Any
      object = tree.as_h?.try(&.dup) || {} of String => JSON::Any
      key = keys.first
      if keys.size == 1
        value ? (object[key] = value) : object.delete(key)
      else
        child = object[key]? || JSON::Any.new({} of String => JSON::Any)
        object[key] = write(child, keys[1..], value)
      end
      JSON::Any.new(object)
    end
  end

  # The document type of build profiles, for schemas and the MCP tools.
  class BuildProfileType < SceneData::DocumentType
    def initialize(@project : CLI::Project? = nil)
    end

    def kind : String
      BuildProfileDocument::KIND
    end

    def open(registry : SceneData::Registry, source : String | JSON::Any) : SceneData::AssetDocument
      BuildProfileDocument.new("profile", source.is_a?(String) ? JSON.parse(source) : source, @project)
    end

    def document_schema(registry : SceneData::Registry, subschema : String? = nil) : JSON::Any
      CLI::BuildProfile.schema
    end

    def operations_schema(registry : SceneData::Registry) : JSON::Any
      JSON.parse(<<-JSON)
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "title": "Garnet build profile operations",
          "type": "array",
          "items": {
            "type": "object",
            "required": ["op"],
            "properties": {
              "op": {"enum": ["set", "unset", "replace"]},
              "path": {"type": "array", "items": {"type": "string"}},
              "value": {},
              "profile": {"type": "object"}
            }
          }
        }
        JSON
    end

    def error_codes : Hash(String, String)
      {
        "unknown_target"      => "The profile names a target garnet.project.json doesn't have",
        "invalid_backend"     => "The renderer can't run on the profile's platform or OS",
        "unsupported_version" => "The profile's schema version isn't one this editor reads",
      }
    end
  end

  # A build profile file (`release/profiles/<id>.profile.json`) open in a
  # `ProjectSession`; saving writes it back.
  class BuildProfileFile
    include EditableFile

    # The profile's project-relative path and its absolute path.
    getter reference : String, path : String
    getter document : BuildProfileDocument
    @saved : JSON::Any
    @disk_revision : String

    def initialize(@reference : String, @path : String, @document : BuildProfileDocument)
      @saved = @document.tree
      @disk_revision = Content::FileSource.new(@path).revision
    end

    def kind : String
      BuildProfileDocument::KIND
    end

    def asset_document : SceneData::AssetDocument
      @document
    end

    def dirty? : Bool
      @document.tree != @saved
    end

    def stage_save(commit : FileCommit) : Proc(Nil)?
      return unless dirty?
      unless File.file?(path) && Content::FileSource.new(path).revision == @disk_revision
        raise IO::Error.new("#{path} changed on disk since it was opened")
      end
      value = @document.tree.to_pretty_json + "\n"
      saved = @document.tree
      commit.write(path) { |file| file << value }
      -> do
        @disk_revision = Content.sha256(value)
        @saved = saved
        nil
      end
    end
  end
end
