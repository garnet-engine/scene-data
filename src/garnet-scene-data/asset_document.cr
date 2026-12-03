require "json"
require "garnet-content"

module Garnet::SceneData
  # Common contract for editable text asset documents (data tables, materials,
  # sprite sheets, tilesets, animation graphs, audio mixers, UI trees, ...).
  #
  # Every document carries a monotonically advancing `#revision`, applies
  # batches of JSON operations atomically (`#apply_json`), validates before
  # committing, records undo/redo history, and serializes back to text
  # (`#to_json` / `#tree`).
  #
  # Register a subclass's `DocumentType` in `DocumentRegistry` (or through an
  # `Editor::DocumentPlugin`) so `garnet asset apply|validate|schema`, the
  # editor's `ProjectSession`, and its MCP server can edit the asset kind
  # identically to scenes and data tables.
  abstract class AssetDocument
    # Asset kind this document edits (e.g. `"data"`, `"material"`, `"spritesheet"`).
    abstract def kind : String

    # Advances on each successful edit, undo, and redo.
    abstract def revision : UInt64

    # The document's current JSON tree.
    abstract def tree : JSON::Any

    # Pretty-printed JSON representation written to disk on save.
    def to_json : String
      tree.to_pretty_json + "\n"
    end

    def to_json(json : JSON::Builder) : Nil
      tree.to_json(json)
    end

    # Applies a JSON array of typed operations as one atomic, undoable edit and
    # returns the inverse operations as JSON.
    #
    # When *expected_revision* is given, raises `Error` (`code: "revision_conflict"`)
    # unless `#revision == expected_revision`.
    abstract def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)

    # Validates the document's current contents, raising `Error` on problems.
    abstract def validate : Nil

    abstract def undo : Bool
    abstract def redo : Bool
    abstract def can_undo? : Bool
    abstract def can_redo? : Bool

    # Optional extra fields reported alongside `revision`/`dirty`/`value` in
    # CLI and MCP responses (for example `schema`, `table`, `rows`).
    def metadata : Hash(String, JSON::Any)
      {} of String => JSON::Any
    end
  end

  # Factory and schema provider for one editable asset document kind (see
  # `AssetDocument` and `DocumentRegistry`).
  abstract class DocumentType
    # Logical asset kind claimed by this document type (e.g. `"spritesheet"`).
    abstract def kind : String

    # Optional file extensions associated with this document kind.
    def extensions : Array(String)
      [] of String
    end

    # Parses and validates an existing document from JSON text or a parsed tree.
    abstract def open(registry : Registry, source : String | JSON::Any) : AssetDocument

    # JSON Schema describing documents of this kind. *subschema* selects a
    # schema-parameterized variant (such as a data schema ID for `"data"`).
    abstract def document_schema(registry : Registry, subschema : String? = nil) : JSON::Any

    # JSON Schema describing the operations accepted by `AssetDocument#apply_json`.
    abstract def operations_schema(registry : Registry) : JSON::Any

    # Creates a new empty document of this kind. Override when the kind
    # supports creation from the editor or MCP (`create_document`).
    def create_blank(registry : Registry, options : Hash(String, JSON::Any) = {} of String => JSON::Any) : AssetDocument
      raise Error.new("Document kind #{kind} does not support creating blank documents")
    end

    # Optional `Content::Importer` registered automatically with the project's
    # `Content::AssetDatabase`.
    def importer(registry : Registry) : Content::Importer?
      nil
    end

    # The kind's own error codes (`Error#domain_code`, with `#kind` as the
    # `Error#domain`), each with what it means. Errors still carry one of
    # the stable `Error::CODES` as `Error#code`.
    def error_codes : Hash(String, String)
      {} of String => String
    end

    # The error codes documents of this kind report: the stable `codes`
    # every kind shares and this kind's `domain_codes` (see `#error_codes`).
    # Raises `ArgumentError` for a domain code that is malformed or repeats a
    # stable one.
    def error_catalog : JSON::Any
      domain = error_codes
      domain.each_key { |code| Error.check_domain_code(code) }
      JSON::Any.new({
        "kind"         => JSON::Any.new(kind),
        "codes"        => JSON::Any.new(Error::CODES.transform_values { |text| JSON::Any.new(text) }),
        "domain_codes" => JSON::Any.new(domain.transform_values { |text| JSON::Any.new(text) }),
      })
    end
  end
end
