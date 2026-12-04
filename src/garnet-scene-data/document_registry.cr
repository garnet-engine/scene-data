require "./asset_document"
require "./data_document"
require "./json_schema"

module Garnet::SceneData
  # `DocumentType` for `"data"` and `"material"` assets backed by `DataDocument`.
  class DataDocumentType < DocumentType
    getter kind : String
    getter default_schema : String?
    getter? default_table : Bool

    def initialize(@kind : String = "data", *, @default_schema : String? = nil, @default_table : Bool = true)
    end

    def open(registry : Registry, source : String | JSON::Any) : AssetDocument
      DataDocument.new(registry, source, kind: @kind)
    end

    def document_schema(registry : Registry, subschema : String? = nil) : JSON::Any
      schema_id = subschema || @default_schema
      unless schema_id
        raise Error.new("kind #{@kind} needs a schema id", code: "missing_property", path: "schema")
      end
      JSONSchema.data(registry, schema_id)
    end

    def operations_schema(registry : Registry) : JSON::Any
      JSONSchema.data_operations
    end

    def create_blank(registry : Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : AssetDocument
      schema_id = options["schema"]?.try(&.as_s?) || @default_schema
      unless schema_id
        raise Error.new("Creating a #{@kind} document requires a schema id", code: "missing_property", path: "schema")
      end
      table = @default_table ? (options["table"]?.try(&.as_bool?) != false) : false
      DataDocument.blank(registry, schema_id, table: table, kind: @kind)
    end
  end

  # Registry of editable asset document types keyed by asset kind.
  #
  # `.default` includes the built-in `"data"`, `"material"`, `"anim"`
  # (`.anim.json` clips) and `"animgraph"` (`.animgraph.json` state
  # machines) kinds; editor plugin shards register additional kinds through
  # `Editor::DocumentPlugin`.
  class DocumentRegistry
    @types = {} of String => DocumentType

    # Returns a registry populated with the built-in kinds.
    def self.default : self
      new
        .register(DataDocumentType.new("data"))
        .register(DataDocumentType.new("material", default_schema: "garnet.material_asset", default_table: false))
        .register(AnimClipDocumentType.new)
        .register(AnimGraphDocumentType.new)
    end

    # Registers *type* under its `#kind`, replacing any previous registration
    # of the same kind.
    def register(type : DocumentType) : self
      raise ArgumentError.new("Document type kind cannot be empty") if type.kind.empty?
      @types[type.kind] = type
      self
    end

    # Registered asset kinds in sorted order.
    def kinds : Array(String)
      @types.keys.sort!
    end

    def has?(kind : String) : Bool
      @types.has_key?(kind)
    end

    def []?(kind : String) : DocumentType?
      @types[kind]?
    end

    def [](kind : String) : DocumentType
      @types[kind]? || raise Error.new(
        "Unknown asset document kind #{kind}",
        code: "unknown_kind",
        path: "kind",
        expected: kinds.empty? ? "a registered document kind" : "one of #{kinds.join(", ")}",
        actual: kind,
      )
    end

    # Collects every non-nil `Content::Importer` contributed by registered document types.
    def importers(registry : Registry) : Array(Content::Importer)
      list = [] of Content::Importer
      @types.each_value do |type|
        if imp = type.importer(registry)
          list << imp
        end
      end
      list
    end
  end
end
