require "json"
require "set"
require "garnet-reflect"
require "garnet-expression"
require "garnet-ecs"
require "garnet-content"

module Garnet::SceneData
  # Reports invalid scene data or edits.
  #
  # Besides the message, every error has a stable *code* tools and agents
  # can branch on, and where it applies the *path* of the offending value
  # (`node.component.field`, a node ID, or a component type) with what was
  # *expected* and what was *actual*. `#to_json` writes all of them:
  #
  # ```json
  # {"code": "out_of_range", "message": "gate.example.gate.width is above its maximum 144.0",
  #  "path": "gate.example.gate.width", "expected": "<= 144.0", "actual": "200"}
  # ```
  #
  # A document kind can say more than the stable codes do. Its *domain* (the
  # document kind, such as `"graph"`) and *domain_code* (such as
  # `type_mismatch` or `cycle`) ride along with a stable *code*, so a tool
  # that only knows the stable codes still branches correctly. A kind lists
  # its domain codes in `DocumentType#error_codes`; `.domain` builds such an
  # error from another shard's error code:
  #
  # ```json
  # {"code": "invalid_value", "domain": "graph", "domain_code": "type_mismatch",
  #  "message": "Cannot connect color to float", "path": "edges.3"}
  # ```
  class Error < Garnet::Error
    # Error codes, for tools to branch on. Messages may change; codes don't.
    CODES = {
      "invalid"           => "Anything without a more specific code",
      "invalid_json"      => "A document or edit is not valid JSON or has the wrong shape",
      "invalid_value"     => "A value has the wrong type or shape for its field",
      "out_of_range"      => "A number is outside its field's minimum or maximum",
      "missing_property"  => "A required field has no value and no default",
      "unknown_property"  => "A field name that the component's schema doesn't have",
      "unknown_component" => "A component type that isn't registered",
      "unknown_entity"    => "An entity ID that isn't in the document",
      "unknown_action"    => "An action ID that isn't registered",
      "unknown_schema"    => "A data schema ID that isn't registered",
      "unknown_kind"      => "An asset document kind that isn't registered",
      "unknown_row"       => "A row ID that isn't in the data table",
      "duplicate"         => "An ID or component that already exists",
      "revision_conflict" => "The document changed since the edit was prepared",
    }

    getter code : String
    getter path : String?
    getter expected : String?
    getter actual : String?
    # The document kind whose vocabulary `#domain_code` comes from.
    getter domain : String?
    # A document kind's own, more specific code, such as `cycle`.
    getter domain_code : String?

    def initialize(message : String, *, @code : String = "invalid", @path : String? = nil,
                   @expected : String? = nil, @actual : String? = nil,
                   @domain : String? = nil, @domain_code : String? = nil)
      raise ArgumentError.new("Unknown scene data error code #{@code}") unless CODES.has_key?(@code)
      if (@domain.nil? || @domain.try(&.empty?)) != @domain_code.nil?
        raise ArgumentError.new("A domain error code needs both a domain and a domain_code")
      end
      @domain_code.try { |value| Error.check_domain_code(value) }
      super(message)
    end

    # Whether *code* can be a domain code: lowercase words joined by
    # underscores that aren't already one of the stable `CODES`.
    def self.domain_code?(code : String) : Bool
      code.matches?(/\A[a-z][a-z0-9_]*\z/) && !CODES.has_key?(code)
    end

    protected def self.check_domain_code(code : String) : Nil
      return if domain_code?(code)
      raise ArgumentError.new("#{code.inspect} is a stable scene data error code; pass it as code") if CODES.has_key?(code)
      raise ArgumentError.new("Invalid domain error code #{code.inspect}: use lowercase words joined by underscores")
    end

    # An error for *code* from document kind *domain*'s vocabulary, such as
    # a `UIGraph::Error` or `Raster::Error` code. A stable code becomes
    # `#code` itself; any other becomes `#domain_code`, with *fallback* (or
    # the stable code *codes* maps it to) as `#code`.
    #
    # ```
    # rescue error : Garnet::UIGraph::Error
    #   raise Garnet::SceneData::Error.domain("graph", error.code, error.message || "", path: error.path,
    #     codes: {"type_mismatch" => "invalid_value", "cycle" => "invalid"})
    # ```
    def self.domain(domain : String, code : String, message : String, *, path : String? = nil,
                    expected : String? = nil, actual : String? = nil, fallback : String = "invalid",
                    codes : Hash(String, String) = {} of String => String) : self
      if CODES.has_key?(code)
        new(message, code: code, path: path, expected: expected, actual: actual)
      else
        new(message, code: codes[code]? || fallback, path: path, expected: expected, actual: actual,
          domain: domain, domain_code: code)
      end
    end

    def to_json(json : JSON::Builder) : Nil
      json.object { json_fields(json) }
    end

    # Writes the error's fields into an open JSON object, for callers that
    # add their own (such as the CLI's `command`).
    def json_fields(json : JSON::Builder) : Nil
      json.field "code", code
      json.field "message", message
      path.try { |value| json.field "path", value }
      expected.try { |value| json.field "expected", value }
      actual.try { |value| json.field "actual", value }
      domain.try { |value| json.field "domain", value }
      domain_code.try { |value| json.field "domain_code", value }
    end

    # *value* as short JSON text for `actual`.
    def self.describe(value : JSON::Any) : String
      text = value.to_json
      text.size > 80 ? "#{text[0, 77]}..." : text
    end
  end
end

require "./garnet-scene-data/schema"
require "./garnet-scene-data/codec"
require "./garnet-scene-data/registry"
require "./garnet-scene-data/actions"
require "./garnet-scene-data/scene_assets"
require "./garnet-scene-data/snapshot"
require "./garnet-scene-data/world_save"
require "./garnet-scene-data/operation"
require "./garnet-scene-data/document"
require "./garnet-scene-data/document_clipboard"
require "./garnet-scene-data/document_prefab"
require "./garnet-scene-data/node_query"
require "./garnet-scene-data/live_sync"
require "./garnet-scene-data/scene_importer"
require "./garnet-scene-data/asset_document"
require "./garnet-scene-data/data_document"
require "./garnet-scene-data/data_importer"
require "./garnet-scene-data/animation_assets"
require "./garnet-scene-data/material_program"
require "./garnet-scene-data/material_graph_nodes"
require "./garnet-scene-data/material_graph"
require "./garnet-scene-data/material_graph_compiler"
require "./garnet-scene-data/budget_document"
require "./garnet-scene-data/json_schema"
require "./garnet-scene-data/document_registry"
require "./garnet-scene-data/reflect_bridge"
require "./garnet-scene-data/dynamic_components"
require "./garnet-scene-data/compiled_scene"
require "./garnet-scene-data/cell_streamer"
require "./garnet-scene-data/world_environment"
