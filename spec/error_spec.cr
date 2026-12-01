require "spec"
require "../src/garnet-scene-data"

module ErrorSpec
  alias Data = Garnet::SceneData

  struct Gate < Garnet::Component
    getter width : Float64
    getter? open : Bool

    def initialize(@width, @open)
    end
  end

  def self.registry : Data::Registry
    registry = Data::Registry.new
    schema = Data::Schema.new("gate", 1, [
      Data::Field.new("width", :number, minimum: 1.0, maximum: 144.0),
      Data::Field.new("open", :boolean),
      Data::Field.new("link", :entity, required: false),
    ])
    registry.register(schema, Gate) { |fields| Gate.new(fields.number("width"), fields.boolean("open")) }
    registry
  end

  def self.document(values : String, *, type = "gate", id = "gate") : String
    %({"version":1,"root":{"id":"world","children":[{"id":"#{id}","components":[{"type":"#{type}","version":1,"values":#{values}}]}]}})
  end

  def self.error(& : ->) : Data::Error
    yield
    raise "Expected a scene data error"
  rescue error : Data::Error
    error
  end
end

describe Garnet::SceneData::Error do
  it "reports a stable code, the path, and what was expected and found" do
    registry = ErrorSpec.registry
    {
      %({"width":200,"open":true})                => {"out_of_range", "gate.gate.width", "<= 144.0", "200.0"},
      %({"width":"wide","open":true})             => {"invalid_value", "gate.gate.width", "a finite number", %("wide")},
      %({"width":4,"open":"yes"})                 => {"invalid_value", "gate.gate.open", "a boolean", %("yes")},
      %({"width":4})                              => {"missing_property", "gate.gate.open", nil, nil},
      %({"width":4,"open":true,"tall":1})         => {"unknown_property", "gate.gate.tall", "one of width, open, link", "tall"},
      %({"width":4,"open":true,"link":"nowhere"}) => {"unknown_entity", "gate.gate.link", nil, "nowhere"},
    }.each do |values, (code, path, expected, actual)|
      error = ErrorSpec.error { Garnet::SceneData::Document.new(registry, ErrorSpec.document(values)) }
      {error.code, error.path, error.expected, error.actual}.should eq({code, path, expected, actual})
    end
    error = ErrorSpec.error { Garnet::SceneData::Document.new(registry, ErrorSpec.document(%({}), type: "portal")) }
    {error.code, error.path, error.actual}.should eq({"unknown_component", "gate.portal", "portal"})
    ErrorSpec.error { Garnet::SceneData::Document.new(registry, "{not json") }.code.should eq("invalid_json")
  end

  it "reports edit conflicts, unknown entities and duplicates" do
    document = Garnet::SceneData::Document.new(ErrorSpec.registry, ErrorSpec.document(%({"width":4,"open":true})))
    stale = Garnet::SceneData::Operation.rename("gate", "Old").at(document.revision + 5)
    error = ErrorSpec.error { document.apply([stale]) }
    {error.code, error.expected, error.actual}.should eq({"revision_conflict", (document.revision + 5).to_s, document.revision.to_s})
    error = ErrorSpec.error { document.apply([Garnet::SceneData::Operation.rename("missing", "Name")]) }
    {error.code, error.path}.should eq({"unknown_entity", "missing"})
    error = ErrorSpec.error { document.apply([Garnet::SceneData::Operation.duplicate("gate", "gate")]) }
    error.code.should eq("duplicate")
  end

  it "serializes to JSON for tools and rejects unknown codes" do
    error = Garnet::SceneData::Error.new("too wide", code: "out_of_range", path: "gate.gate.width", expected: "<= 144.0", actual: "200")
    JSON.parse(error.to_json).should eq(JSON.parse(%({"code":"out_of_range","message":"too wide","path":"gate.gate.width","expected":"<= 144.0","actual":"200"})))
    JSON.parse(Garnet::SceneData::Error.new("plain").to_json).should eq(JSON.parse(%({"code":"invalid","message":"plain"})))
    expect_raises(ArgumentError, /Unknown scene data error code nope/) { Garnet::SceneData::Error.new("x", code: "nope") }
    Garnet::SceneData::Error.describe(JSON::Any.new("x" * 100)).size.should eq(80)
  end
end
