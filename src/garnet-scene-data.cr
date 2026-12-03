require "json"
require "set"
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

    def initialize(message : String, *, @code : String = "invalid", @path : String? = nil,
                   @expected : String? = nil, @actual : String? = nil)
      raise ArgumentError.new("Unknown scene data error code #{@code}") unless CODES.has_key?(@code)
      super(message)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "code", code
        json.field "message", message
        path.try { |value| json.field "path", value }
        expected.try { |value| json.field "expected", value }
        actual.try { |value| json.field "actual", value }
      end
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
require "./garnet-scene-data/live_sync"
require "./garnet-scene-data/scene_importer"
require "./garnet-scene-data/asset_document"
require "./garnet-scene-data/data_document"
require "./garnet-scene-data/data_importer"
require "./garnet-scene-data/json_schema"
require "./garnet-scene-data/document_registry"
