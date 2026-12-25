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
    @side_files = {} of String => Array(SideFile::Pattern)
    # `#side_files` per kind, rebuilt after a registration.
    @patterns = {} of String => Array(SideFile::Pattern)

    # Returns a registry populated with the built-in kinds.
    def self.default : self
      new
        .register(DataDocumentType.new("data"))
        .register(DataDocumentType.new("material", default_schema: "garnet.material_asset", default_table: false))
        .register(MaterialGraphDocumentType.new)
        .register(MaterialFunctionDocumentType.new)
        .register(ShaderDocumentType.new)
        .register(AnimClipDocumentType.new)
        .register(AnimGraphDocumentType.new)
        .register(BudgetDocumentType.new)
    end

    # Registers *type* under its `#kind`, replacing any previous registration
    # of the same kind.
    def register(type : DocumentType) : self
      raise ArgumentError.new("Document type kind cannot be empty") if type.kind.empty?
      @types[type.kind] = type
      @patterns.clear
      self
    end

    # Adds side-file *patterns* (see `SideFile::Pattern`) to documents of
    # *kind*, beside those its `DocumentType#side_files` declares, so a
    # mode shard can keep a heavy-data format of its own next to another
    # shard's documents. The kind need not be registered yet. Raises
    # `ArgumentError` for an invalid pattern.
    def register_side_files(kind : String, patterns : Enumerable(String)) : self
      list = @side_files[kind] ||= [] of SideFile::Pattern
      patterns.each do |source|
        pattern = SideFile::Pattern.new(source)
        list << pattern unless list.includes?(pattern)
      end
      @patterns.clear
      self
    end

    # The side-file patterns of documents of *kind*: those its type
    # declares, then those registered with `#register_side_files`. Raises
    # `ArgumentError` for an invalid pattern.
    def side_files(kind : String) : Array(SideFile::Pattern)
      list = @patterns[kind] ||= begin
        declared = (@types[kind]?.try(&.side_files) || [] of String).map { |source| SideFile::Pattern.new(source) }
        @side_files[kind]?.try &.each { |pattern| declared << pattern unless declared.includes?(pattern) }
        declared
      end
      list.dup
    end

    # Whether *path* (relative to asset *root*, with `/` separators) is a
    # side file of a document: it matches a side-file pattern of some kind,
    # and the main file it belongs to is tracked as that kind.
    def side_file?(root : String, path : String) : Bool
      (@types.keys | @side_files.keys).any? do |kind|
        (@patterns[kind]? || side_files(kind)).any? do |pattern|
          main = pattern.main_path(path)
          !main.nil? && DocumentRegistry.tracked_kind(File.join(root, main)) == kind
        end
      end
    end

    # The kind the sidecar of *main* records, or nil when it has none.
    protected def self.tracked_kind(main : String) : String?
      sidecar = main + Content::AssetDatabase::SIDECAR
      return unless File.file?(sidecar)
      JSON.parse(File.read(sidecar))["kind"]?.try(&.as_s?)
    rescue JSON::ParseException | IO::Error
      nil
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
