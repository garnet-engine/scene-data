require "json"
require "../../garnet-scene-data"
require "./project"

module Garnet::Editor
  # The import settings in an asset's `.garnet.json` sidecar as an editable
  # document (kind `"import_settings"`), so the editor, the MCP server and
  # transactions change them with the same revision-checked, undoable
  # operations as any other document:
  #
  # ```json
  # [
  #   {"op": "set", "key": "mipmaps", "value": true},
  #   {"op": "unset", "key": "compression"},
  #   {"op": "set_platform", "platform": "ios", "key": "compression", "value": "astc_6x6"},
  #   {"op": "unset_platform", "platform": "ios", "key": "compression"},
  #   {"op": "replace", "settings": {"mipmaps": false}}
  # ]
  # ```
  #
  # The tree is the settings object itself, per-platform overrides under
  # `"platforms"`. Each batch is checked with the asset's importer
  # (`Content::Importer#validate_settings`) before it commits; a rejected
  # value raises `SceneData::Error` (`invalid_value`, domain code
  # `invalid_setting`). `unset` returns a field to its importer default.
  #
  # The document lives in memory: saving its `SidecarFile` writes the
  # sidecar, and `ProjectSession` reimports the project in the background
  # after such a save (see `ProjectSession#poll`), keeping the last good
  # artifacts if that import fails.
  class ImportSettingsDocument < SceneData::AssetDocument
    KIND      = "import_settings"
    PLATFORMS = Content::Importer::PLATFORMS

    getter revision : UInt64 = 0_u64
    @settings : JSON::Any
    @undo = [] of JSON::Any
    @redo = [] of JSON::Any

    # *validate* checks a whole settings object and returns it normalized,
    # raising `ArgumentError` for a bad one; *defaults* are the importer's.
    def initialize(settings : JSON::Any, *, @validate : Proc(JSON::Any, JSON::Any) = ->(value : JSON::Any) { value },
                   @defaults : JSON::Any = JSON::Any.new({} of String => JSON::Any))
      raise SceneData::Error.new("Import settings must be a JSON object", code: "invalid_json") unless settings.as_h?
      @settings = settings
    end

    def kind : String
      KIND
    end

    def tree : JSON::Any
      @settings
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      if expected_revision && expected_revision != @revision
        raise SceneData::Error.new("The import settings changed (revision #{@revision}, expected #{expected_revision})",
          code: "revision_conflict", expected: expected_revision.to_s, actual: @revision.to_s)
      end
      before = @settings
      after = check(operations.each_with_index.reduce(before) { |tree, (operation, index)| step(tree, operation, index) })
      return [] of JSON::Any if after == before
      @undo << before
      @redo.clear
      @settings = after
      @revision &+= 1
      [replace_operation(before)]
    end

    # The settings *operations* would produce, checked, without changing anything.
    def preview(operations : Array(JSON::Any)) : JSON::Any
      check(operations.each_with_index.reduce(@settings) { |tree, (operation, index)| step(tree, operation, index) })
    end

    def validate : Nil
      check(@settings)
    end

    def undo : Bool
      previous = @undo.pop? || return false
      @redo << @settings
      @settings = previous
      @revision &+= 1
      true
    end

    def redo : Bool
      following = @redo.pop? || return false
      @undo << @settings
      @settings = following
      @revision &+= 1
      true
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    # The value *key* imports with on *platform* (nil for the base settings):
    # the override, else the base value, else the importer default.
    def value(key : String, platform : String? = nil) : JSON::Any?
      platform.try { |name| override(name, key).try { |found| return found } }
      @settings[key]? || @defaults[key]?
    end

    # The override of *key* on *platform*, if any.
    def override(platform : String, key : String) : JSON::Any?
      @settings[PLATFORMS]?.try(&.[platform]?).try(&.[key]?)
    end

    private def check(settings : JSON::Any) : JSON::Any
      @validate.call(settings)
    rescue error : ArgumentError
      raise SceneData::Error.new(error.message || "Invalid import settings", code: "invalid_value",
        domain: KIND, domain_code: "invalid_setting")
    end

    private def step(tree : JSON::Any, operation : JSON::Any, index : Int32) : JSON::Any
      object = operation.as_h? || raise SceneData::Error.new("Operation #{index} must be an object", code: "invalid_json", path: index.to_s)
      op = object["op"]?.try(&.as_s?) || raise SceneData::Error.new("Operation #{index} needs an op", code: "missing_property", path: "#{index}.op")
      values = tree.as_h.dup
      case op
      when "set"
        values[text(object, "key", index)] = field(object, "value", index)
      when "unset"
        values.delete(text(object, "key", index))
      when "set_platform", "unset_platform"
        platform_step(values, object, op == "set_platform", index)
      when "replace"
        replaced = field(object, "settings", index)
        values = replaced.as_h? || raise SceneData::Error.new("settings must be an object", code: "invalid_value", path: "#{index}.settings")
      else
        raise SceneData::Error.new("Unknown import settings operation #{op}", code: "invalid_value", path: "#{index}.op",
          expected: "set, unset, set_platform, unset_platform or replace", actual: op)
      end
      JSON::Any.new(values)
    end

    # Sets (or with *set* false, removes) one platform override in *values*.
    private def platform_step(values : Hash(String, JSON::Any), object : Hash(String, JSON::Any), set : Bool, index : Int32) : Nil
      platform = text(object, "platform", index)
      key = text(object, "key", index)
      platforms = values[PLATFORMS]?.try(&.as_h?).try(&.dup) || {} of String => JSON::Any
      changes = platforms[platform]?.try(&.as_h?).try(&.dup) || {} of String => JSON::Any
      if set
        changes[key] = field(object, "value", index)
      else
        changes.delete(key)
      end
      changes.empty? ? platforms.delete(platform) : (platforms[platform] = JSON::Any.new(changes))
      platforms.empty? ? values.delete(PLATFORMS) : (values[PLATFORMS] = JSON::Any.new(platforms))
    end

    private def text(object : Hash(String, JSON::Any), key : String, index : Int32) : String
      object[key]?.try(&.as_s?) || raise SceneData::Error.new("Operation #{index} needs #{key}", code: "missing_property", path: "#{index}.#{key}")
    end

    private def field(object : Hash(String, JSON::Any), key : String, index : Int32) : JSON::Any
      object[key]? || raise SceneData::Error.new("Operation #{index} needs #{key}", code: "missing_property", path: "#{index}.#{key}")
    end

    private def replace_operation(settings : JSON::Any) : JSON::Any
      JSON::Any.new({"op" => JSON::Any.new("replace"), "settings" => settings})
    end
  end

  # The `DocumentType` of one asset's import settings: it checks them with
  # that asset's importer. `ProjectSession` makes one per sidecar.
  class ImportSettingsType < SceneData::DocumentType
    def initialize(@importer : Content::Importer?)
    end

    def kind : String
      ImportSettingsDocument::KIND
    end

    def open(registry : SceneData::Registry, source : String | JSON::Any) : SceneData::AssetDocument
      tree = source.is_a?(String) ? JSON.parse(source) : source
      document = ImportSettingsDocument.new(tree, validate: validator, defaults: defaults)
      document.validate
      document
    end

    def document_schema(registry : SceneData::Registry, subschema : String? = nil) : JSON::Any
      @importer.try(&.settings_schema) || JSON.parse(%({"type": "object"}))
    end

    def operations_schema(registry : SceneData::Registry) : JSON::Any
      JSON.parse(<<-JSON)
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "title": "Garnet import settings operations",
          "type": "array",
          "items": {
            "type": "object",
            "required": ["op"],
            "properties": {
              "op": {"enum": ["set", "unset", "set_platform", "unset_platform", "replace"]},
              "key": {"type": "string"},
              "platform": {"type": "string"},
              "value": {},
              "settings": {"type": "object"}
            }
          }
        }
        JSON
    end

    def error_codes : Hash(String, String)
      {"invalid_setting" => "The asset's importer rejected an import setting"}
    end

    private def validator : Proc(JSON::Any, JSON::Any)
      if importer = @importer
        ->(settings : JSON::Any) { importer.validate_settings(settings) }
      else
        ->(settings : JSON::Any) { settings }
      end
    end

    private def defaults : JSON::Any
      @importer.try(&.default_settings) || JSON::Any.new({} of String => JSON::Any)
    end
  end

  # An asset's sidecar opened for editing its import settings. Its
  # reference is the sidecar's asset path (`textures/hero.png.garnet.json`,
  # see `ProjectSession#sidecar_reference`); saving rewrites the sidecar's
  # `settings`, keeping its GUID, kind, logical ID, labels and any other
  # field. Only a change to the settings on disk since they were opened
  # stops a save: labels and IDs change in place without conflict.
  class SidecarFile
    include EditableFile

    # The sidecar's asset path, its absolute path, and the GUID of its asset.
    getter reference : String, path : String, guid : String
    getter document : ImportSettingsDocument
    @saved : JSON::Any
    @disk_settings : JSON::Any?

    # *saved_hook* runs after each save that wrote the sidecar.
    def initialize(@reference : String, @path : String, @guid : String, @document : ImportSettingsDocument,
                   *, @saved_hook : Proc(Nil) = -> { })
      @saved = @document.tree
      @disk_settings = disk_settings
    end

    def kind : String
      ImportSettingsDocument::KIND
    end

    def asset_document : SceneData::AssetDocument
      @document
    end

    def dirty? : Bool
      @document.tree != @saved
    end

    def stage_save(commit : FileCommit) : Proc(Nil)?
      return unless dirty?
      unless File.file?(path) && disk_settings == @disk_settings
        raise IO::Error.new("#{path} changed on disk since it was opened")
      end
      sidecar = JSON.parse(File.read(path)).as_h? || raise IO::Error.new("#{path} is not a sidecar object")
      sidecar["settings"] = @document.tree
      value = JSON::Any.new(sidecar).to_pretty_json + "\n"
      saved = @document.tree
      commit.write(path) { |file| file << value }
      -> do
        @disk_settings = saved
        @saved = saved
        @saved_hook.call
        nil
      end
    end

    # The settings the sidecar on disk holds, or nil when it can't be read.
    private def disk_settings : JSON::Any?
      JSON.parse(File.read(@path))["settings"]?
    rescue IO::Error | JSON::ParseException
      nil
    end
  end
end
