require "json"
require "../../garnet-scene-data"
require "./project"

module Garnet::Editor
  # The project's asset library settings, kept in `garnet.assets.json` at
  # the project root (beside `garnet.project.json`, outside the asset root,
  # so builds never ship it), as an editable document (kind
  # `"asset_library"`) that transactions, `DocumentTarget` and the MCP
  # document tools change like any other:
  #
  # ```json
  # {
  #   "presets": {
  #     "ui_sprite": {"kind": "texture", "title": "UI sprite", "settings": {"mipmaps": false, "compression": "astc_4x4"}}
  #   },
  #   "collections": {
  #     "coast": {"title": "Biome: coast", "query": "label:biome:coast"}
  #   }
  # }
  # ```
  #
  # * **Import presets** are named import settings for one importer kind,
  #   checked by that importer. Applying one to assets copies its settings
  #   into their sidecars (`AssetOperations`, op `apply_preset`), so each
  #   sidecar stays the whole truth about its import and editing a preset
  #   later changes no asset by surprise.
  # * **Collections** are saved searches in the `Content::AssetQuery`
  #   language.
  #
  # Operations:
  #
  # ```json
  # [
  #   {"op": "set_preset", "name": "ui_sprite", "kind": "texture", "settings": {"mipmaps": false}, "title": "UI sprite"},
  #   {"op": "remove_preset", "name": "ui_sprite"},
  #   {"op": "set_collection", "name": "coast", "query": "label:biome:coast", "title": "Biome: coast"},
  #   {"op": "remove_collection", "name": "coast"},
  #   {"op": "replace", "library": {"presets": {}, "collections": {}}}
  # ]
  # ```
  #
  # A bad preset raises `SceneData::Error` with domain code
  # `invalid_preset`, a bad query `invalid_query`, and an unknown name
  # `unknown_entry`.
  class AssetLibraryDocument < SceneData::AssetDocument
    KIND = "asset_library"
    # The library file's name at the project root, which is also its
    # document reference.
    FILE = "garnet.assets.json"

    # One import preset.
    record Preset, name : String, kind : String, title : String, settings : JSON::Any

    # One saved search.
    record Collection, name : String, title : String, query : String

    getter revision : UInt64 = 0_u64
    @tree : JSON::Any
    @undo = [] of JSON::Any
    @redo = [] of JSON::Any

    # *check_settings* checks a preset's settings for an importer kind and
    # returns them as a sidecar would keep them, raising `ArgumentError`.
    def initialize(tree : JSON::Any, @check_settings : Proc(String, JSON::Any, JSON::Any))
      @tree = check(tree)
    end

    def kind : String
      KIND
    end

    def tree : JSON::Any
      @tree
    end

    # The import presets, by name.
    def presets : Array(Preset)
      section("presets").map do |name, value|
        Preset.new(name, value["kind"].as_s, value["title"]?.try(&.as_s?) || name, value["settings"]? || JSON::Any.new({} of String => JSON::Any))
      end.sort_by!(&.title)
    end

    # The presets for importer *kind*.
    def presets(kind : String) : Array(Preset)
      presets.select(&.kind.==(kind))
    end

    def preset?(name : String) : Preset?
      presets.find(&.name.==(name))
    end

    # The saved searches, by title.
    def collections : Array(Collection)
      section("collections").map do |name, value|
        Collection.new(name, value["title"]?.try(&.as_s?) || name, value["query"].as_s)
      end.sort_by!(&.title)
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      if expected_revision && expected_revision != @revision
        raise SceneData::Error.new("The asset library changed (revision #{@revision}, expected #{expected_revision})",
          code: "revision_conflict", expected: expected_revision.to_s, actual: @revision.to_s)
      end
      before = @tree
      after = preview(operations)
      return [] of JSON::Any if after == before
      @undo << before
      @redo.clear
      @tree = after
      @revision &+= 1
      [JSON::Any.new({"op" => JSON::Any.new("replace"), "library" => before})]
    end

    # The library *operations* would produce, checked, without changing it.
    def preview(operations : Array(JSON::Any)) : JSON::Any
      check(operations.each_with_index.reduce(@tree) { |tree, (operation, index)| step(tree, operation, index) })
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

    private def section(name : String) : Hash(String, JSON::Any)
      @tree[name]?.try(&.as_h?) || {} of String => JSON::Any
    end

    private def step(tree : JSON::Any, operation : JSON::Any, index : Int32) : JSON::Any
      object = operation.as_h? || raise SceneData::Error.new("Operation #{index} must be an object", code: "invalid_json", path: index.to_s)
      op = text(object, "op", index)
      values = tree.as_h.dup
      case op
      when "set_preset"
        entry = {"kind" => JSON::Any.new(text(object, "kind", index)), "settings" => field(object, "settings", index)}
        object["title"]?.try(&.as_s?).try { |title| entry["title"] = JSON::Any.new(title) }
        put(values, "presets", name(object, index), JSON::Any.new(entry))
      when "set_collection"
        entry = {"query" => JSON::Any.new(text(object, "query", index))}
        object["title"]?.try(&.as_s?).try { |title| entry["title"] = JSON::Any.new(title) }
        put(values, "collections", name(object, index), JSON::Any.new(entry))
      when "remove_preset", "remove_collection"
        group = op == "remove_preset" ? "presets" : "collections"
        key = name(object, index)
        items = values[group]?.try(&.as_h?).try(&.dup) || {} of String => JSON::Any
        unless items.delete(key)
          raise SceneData::Error.new("No #{group.rchop('s')} named #{key}", code: "invalid_value", path: "#{index}.name",
            domain: KIND, domain_code: "unknown_entry")
        end
        values[group] = JSON::Any.new(items)
      when "replace"
        values = field(object, "library", index).as_h? ||
                 raise SceneData::Error.new("library must be an object", code: "invalid_value", path: "#{index}.library")
      else
        raise SceneData::Error.new("Unknown asset library operation #{op}", code: "invalid_value", path: "#{index}.op",
          expected: "set_preset, remove_preset, set_collection, remove_collection or replace", actual: op)
      end
      JSON::Any.new(values)
    end

    private def put(values : Hash(String, JSON::Any), group : String, key : String, entry : JSON::Any) : Nil
      items = values[group]?.try(&.as_h?).try(&.dup) || {} of String => JSON::Any
      items[key] = entry
      values[group] = JSON::Any.new(items)
    end

    # *tree* checked: each preset's settings by its importer (kept as a
    # sidecar keeps them), each collection's query parsed.
    private def check(tree : JSON::Any) : JSON::Any
      values = tree.as_h? || raise SceneData::Error.new("The asset library must be a JSON object", code: "invalid_json")
      result = values.dup
      if presets = values["presets"]?
        checked = (presets.as_h? || raise invalid("presets must be an object", "invalid_preset")).to_h do |key, value|
          {key, check_preset(key, value)}
        end
        result["presets"] = JSON::Any.new(checked)
      end
      if collections = values["collections"]?
        (collections.as_h? || raise invalid("collections must be an object", "invalid_query")).each do |key, value|
          query = value["query"]?.try(&.as_s?) || raise invalid("Collection #{key} needs a query", "invalid_query", "collections.#{key}")
          begin
            Content::AssetQuery.parse(query)
          rescue error : ArgumentError
            raise invalid("Collection #{key}: #{error.message}", "invalid_query", "collections.#{key}.query")
          end
        end
      end
      JSON::Any.new(result)
    end

    private def check_preset(key : String, value : JSON::Any) : JSON::Any
      entry = value.as_h? || raise invalid("Preset #{key} must be an object", "invalid_preset", "presets.#{key}")
      kind = entry["kind"]?.try(&.as_s?) || raise invalid("Preset #{key} needs a kind", "invalid_preset", "presets.#{key}.kind")
      settings = entry["settings"]? || JSON::Any.new({} of String => JSON::Any)
      checked = entry.dup
      checked["settings"] = begin
        @check_settings.call(kind, settings)
      rescue error : ArgumentError
        raise invalid("Preset #{key}: #{error.message}", "invalid_preset", "presets.#{key}.settings")
      end
      JSON::Any.new(checked)
    end

    private def invalid(message : String, domain_code : String, path : String? = nil) : SceneData::Error
      SceneData::Error.new(message, code: "invalid_value", path: path, domain: KIND, domain_code: domain_code)
    end

    private def name(object : Hash(String, JSON::Any), index : Int32) : String
      key = text(object, "name", index).strip
      raise SceneData::Error.new("A name can't be empty", code: "invalid_value", path: "#{index}.name") if key.empty?
      key
    end

    private def text(object : Hash(String, JSON::Any), key : String, index : Int32) : String
      object[key]?.try(&.as_s?) || raise SceneData::Error.new("Operation #{index} needs #{key}", code: "missing_property", path: "#{index}.#{key}")
    end

    private def field(object : Hash(String, JSON::Any), key : String, index : Int32) : JSON::Any
      object[key]? || raise SceneData::Error.new("Operation #{index} needs #{key}", code: "missing_property", path: "#{index}.#{key}")
    end
  end

  # The `DocumentType` of the asset library (see `AssetLibraryDocument`);
  # `ProjectSession` makes one with its asset database's importers.
  class AssetLibraryType < SceneData::DocumentType
    def initialize(@check_settings : Proc(String, JSON::Any, JSON::Any))
    end

    def kind : String
      AssetLibraryDocument::KIND
    end

    def open(registry : SceneData::Registry, source : String | JSON::Any) : SceneData::AssetDocument
      tree = source.is_a?(String) ? JSON.parse(source) : source
      AssetLibraryDocument.new(tree, @check_settings)
    end

    def document_schema(registry : SceneData::Registry, subschema : String? = nil) : JSON::Any
      JSON.parse(<<-JSON)
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "title": "Garnet asset library",
          "type": "object",
          "properties": {
            "presets": {"type": "object", "additionalProperties": {"type": "object", "required": ["kind"],
              "properties": {"kind": {"type": "string"}, "title": {"type": "string"}, "settings": {"type": "object"}}}},
            "collections": {"type": "object", "additionalProperties": {"type": "object", "required": ["query"],
              "properties": {"query": {"type": "string"}, "title": {"type": "string"}}}}
          }
        }
        JSON
    end

    def operations_schema(registry : SceneData::Registry) : JSON::Any
      JSON.parse(<<-JSON)
        {
          "$schema": "https://json-schema.org/draft/2020-12/schema",
          "title": "Garnet asset library operations",
          "type": "array",
          "items": {
            "type": "object",
            "required": ["op"],
            "properties": {
              "op": {"enum": ["set_preset", "remove_preset", "set_collection", "remove_collection", "replace"]},
              "name": {"type": "string"}, "kind": {"type": "string"}, "title": {"type": "string"},
              "settings": {"type": "object"}, "query": {"type": "string"}, "library": {"type": "object"}
            }
          }
        }
        JSON
    end

    def error_codes : Hash(String, String)
      {
        "invalid_preset" => "A preset names no kind, or its importer rejected its settings",
        "invalid_query"  => "A collection's search does not parse",
        "unknown_entry"  => "No preset or collection has that name",
      }
    end
  end

  # `garnet.assets.json` open for editing (see `AssetLibraryDocument`). A
  # project without one starts empty; saving creates it.
  class AssetLibraryFile
    include EditableFile

    getter reference : String = AssetLibraryDocument::FILE
    getter path : String
    getter document : AssetLibraryDocument
    @saved : JSON::Any
    @disk_revision : String?

    def initialize(@path : String, @document : AssetLibraryDocument)
      @saved = @document.tree
      @disk_revision = File.file?(@path) ? Content::FileSource.new(@path).revision : nil
    end

    def kind : String
      AssetLibraryDocument::KIND
    end

    def asset_document : SceneData::AssetDocument
      @document
    end

    def dirty? : Bool
      @document.tree != @saved
    end

    def stage_save(commit : FileCommit) : Proc(Nil)?
      return unless dirty?
      current = File.file?(path) ? Content::FileSource.new(path).revision : nil
      raise IO::Error.new("#{path} changed on disk since it was opened") unless current == @disk_revision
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
