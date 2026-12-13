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

    # Side files: payloads too heavy for the JSON tree (meshes, baked
    # lighting, height fields, recorded takes), saved beside the main file.
    # Keys are suffixes appended to the main file's path, each matching one
    # of the kind's side-file patterns (`DocumentRegistry#side_files`), such
    # as `".heights.bin"` or `".takes/intro.flac"`; values are the bytes to
    # write. A side file on disk that the document no longer lists is
    # removed on save.
    #
    # The editor writes side files with the main file as one `Editor::FileCommit`,
    # each stamped with the main file's revision (see `SideFile`), and
    # checks the stamps on open. An edit that changes a payload must advance
    # `#revision` so the editor notices it is unsaved.
    def side_files : Hash(String, Bytes)
      {} of String => Bytes
    end

    # Receives the side files found next to the main file when the document
    # is opened, keyed by suffix (missing ones are absent; a wildcard pattern
    # contributes one key per matching file). Called once,
    # after `DocumentType#open`. Raise `Error` to reject them.
    def load_side_files(files : Hash(String, Bytes)) : Nil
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

    # Patterns of the side files documents of this kind keep beside the main
    # file (see `AssetDocument#side_files` and `SideFile::Pattern`): a
    # suffix appended to the main file's path, such as `".mesh.bin"` for
    # `level.terrain.json.mesh.bin`, or a folder of them with `*` standing
    # for one file name, such as `".takes/*.flac"`. Other shards add patterns
    # to a kind with `DocumentRegistry#register_side_files`. The editor's
    # asset database leaves side files out, so importers never claim them.
    def side_files : Array(String)
      [] of String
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

  # The framing of a document's side file (see `AssetDocument#side_files`):
  # a header line `garnet-side-file 1 <revision>\n`, where *revision* is the
  # SHA-256 of the main file the side file was saved with, then the payload.
  # The stamp lets the editor (and importers that read side files) tell a
  # side file that belongs to the main file from one left by an
  # interrupted save or an external edit.
  module SideFile
    MAGIC = "garnet-side-file 1 "

    # Writes *payload* framed with main-file *revision* to *io*.
    def self.write(io : IO, revision : String, payload : Bytes) : Nil
      io << MAGIC << revision << '\n'
      io.write(payload)
    end

    # Splits a side file into its stamped main-file revision and payload.
    # Raises `Error` (`invalid_value`) if *bytes* is not a side file.
    def self.read(bytes : Bytes) : {String, Bytes}
      magic = MAGIC.to_slice
      newline = bytes.index(0x0a_u8)
      unless bytes.size > magic.size && bytes[0, magic.size] == magic && newline && newline > magic.size
        raise Error.new("Not a garnet side file", code: "invalid_value")
      end
      {String.new(bytes[magic.size, newline - magic.size]), bytes[newline + 1..]}
    end

    # Reads side file *path* and returns its payload, raising `Error`
    # (`revision_conflict`) unless it was saved with main-file *revision*.
    def self.load(path : String, revision : String) : Bytes
      stamped, payload = read(File.open(path, "rb", &.getb_to_end))
      unless stamped == revision
        raise Error.new("#{File.basename(path)} was saved with another version of its main file",
          code: "revision_conflict", expected: revision, actual: stamped)
      end
      payload
    end

    # Raises `ArgumentError` unless *suffix* names one valid side file: a
    # pattern (see `Pattern`) without `*`.
    def self.check_suffix(suffix : String) : Nil
      Pattern.check(suffix)
      raise ArgumentError.new("Invalid side file suffix #{suffix.inspect}") if suffix.includes?('*')
    end

    # Which side files a document kind keeps beside a main file: a suffix
    # appended to the main file's path. It starts with `.`, and its
    # `/`-separated segments hold letters, digits, `.`, `_` and `-` (never
    # `.` or `..` alone). The last segment may use `*` for any run of those
    # characters not starting with `.`. So `".heights.bin"` names
    # `hills.json.heights.bin`, and `".takes/*.flac"` names every FLAC file
    # in the `hills.json.takes/` folder.
    struct Pattern
      NAME = "[A-Za-z0-9_-][A-Za-z0-9._-]*"

      getter source : String
      @regex : Regex
      @trailing : Regex

      def initialize(@source : String)
        Pattern.check(@source)
        body = @source.split('*').map { |part| Regex.escape(part) }.join(NAME)
        @regex = Regex.new("\\A#{body}\\z")
        @trailing = Regex.new("#{body}\\z")
      end

      # Raises `ArgumentError` unless *source* is a valid pattern.
      def self.check(source : String) : Nil
        segments = source.split('/')
        valid = source.starts_with?('.') && !source.ends_with?(Content::AssetDatabase::SIDECAR) &&
                segments.all? { |segment| segment.matches?(/\A[A-Za-z0-9._*-]+\z/) && !segment.in?(".", "..") } &&
                segments[0...-1].none?(&.includes?('*'))
        raise ArgumentError.new("Invalid side file pattern #{source.inspect}") unless valid
      end

      # Whether the pattern names more than one file.
      def wildcard? : Bool
        @source.includes?('*')
      end

      # Whether *suffix* names a side file of this pattern.
      def matches?(suffix : String) : Bool
        @regex.matches?(suffix) && !suffix.ends_with?(Content::AssetDatabase::SIDECAR)
      end

      # The main file *path* names a side file of, or nil when it names none.
      def main_path(path : String) : String?
        return unless match = @trailing.match(path)
        main = path[0, match.begin(0)]
        main if !main.empty? && !main.ends_with?('/') && matches?(path[main.size..])
      end

      # The suffixes of this pattern's side files beside main file *path*
      # on disk, sorted.
      def existing(path : String) : Array(String)
        unless wildcard?
          return File.file?(path + @source) ? [@source] : [] of String
        end
        directory = File.dirname(path + @source)
        return [] of String unless Dir.exists?(directory)
        base = File.basename(path)
        slash = @source.rindex('/')
        Dir.children(directory).compact_map do |name|
          # A folder pattern lists the folder; otherwise the files beside
          # the main file share its name.
          suffix = slash ? @source[0, slash + 1] + name : (name[base.size..] if name.starts_with?(base))
          suffix if suffix && matches?(suffix) && File.file?(path + suffix)
        end.sort!
      end

      def ==(other : Pattern) : Bool
        @source == other.source
      end

      def hash(hasher)
        @source.hash(hasher)
      end
    end
  end
end
