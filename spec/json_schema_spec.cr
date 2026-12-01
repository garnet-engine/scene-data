require "spec"
require "../src/garnet-scene-data"

module JSONSchemaSpec
  alias Data = Garnet::SceneData

  struct Lamp < Garnet::Component
    def initialize
    end
  end

  def self.registry : Data::Registry
    registry = Data::Registry.new
    registry.register(Data::Schema.new("lamp", 2, [
      Data::Field.new("brightness", :number, minimum: 0.0, maximum: 4.0),
      Data::Field.new("on", :boolean, default: JSON::Any.new(true)),
      Data::Field.new("mode", :enum, options: %w[steady flicker]),
      Data::Field.vector3("offset", minimum: -1.0, maximum: 1.0),
      Data::Field.new("note", :text, false),
      Data::Field.array("tags", Data::Field.new("item", :text)),
    ], label: "Lamp", description: "A light source"), Lamp) { Lamp.new }
    registry.factory("plinth") { |_entity| }
    registry
  end
end

describe Garnet::SceneData::JSONSchema do
  it "describes every scene operation with its required fields" do
    schema = Garnet::SceneData::JSONSchema.operations
    schema["$schema"].should eq("https://json-schema.org/draft/2020-12/schema")
    schema["type"].should eq("array")
    variants = schema["items"]["oneOf"].as_a
    variants.size.should eq(Garnet::SceneData::Operation::Kind.values.size)
    ops = variants.map(&.["properties"]["op"]["const"].as_s)
    ops.should eq(Garnet::SceneData::Operation::Kind.values.map(&.to_s.underscore))
    set = variants.find! { |variant| variant["properties"]["op"]["const"] == "set" }
    set["required"].as_a.map(&.as_s).should eq(%w[op node component key value])
    set["additionalProperties"].as_bool.should be_false
    rename = variants.find! { |variant| variant["properties"]["op"]["const"] == "rename" }
    rename["properties"]["name"]["type"].should eq("string")
    rename["required"].as_a.map(&.as_s).should eq(%w[op node])
  end

  it "accepts the operations Operation serializes" do
    schema = Garnet::SceneData::JSONSchema.operations["items"]["oneOf"].as_a
    [Garnet::SceneData::Operation.rename("gate", "Front"), Garnet::SceneData::Operation.duplicate("gate", "gate2"),
     Garnet::SceneData::Operation.set("gate", "lamp", "brightness", JSON::Any.new(2.0))].each do |operation|
      json = JSON.parse(operation.to_json).as_h.reject { |_, value| value.raw.nil? }
      variant = schema.find! { |item| item["properties"]["op"]["const"] == json["op"] }
      allowed = variant["properties"].as_h.keys
      (json.keys - allowed).should be_empty
      (variant["required"].as_a.map(&.as_s) - json.keys).should be_empty
    end
  end

  it "describes a project's scene documents from its registry" do
    schema = Garnet::SceneData::JSONSchema.document(JSONSchemaSpec.registry)
    schema["required"].as_a.map(&.as_s).should eq(%w[version root])
    node = schema["$defs"]["node"]
    node["properties"]["factory"]["enum"].as_a.should eq(["plinth"])
    lamp = node["properties"]["components"]["items"]["oneOf"].as_a.first
    lamp["title"].should eq("Lamp")
    lamp["description"].should eq("A light source")
    lamp["properties"]["type"]["const"].should eq("lamp")
    lamp["properties"]["version"]["maximum"].should eq(2)
    values = lamp["properties"]["values"]
    values["required"].as_a.map(&.as_s).should eq(%w[brightness mode offset tags])
    fields = values["properties"]
    {fields["brightness"]["minimum"], fields["brightness"]["maximum"]}.should eq({0.0, 4.0})
    fields["on"]["default"].as_bool.should be_true
    fields["mode"]["enum"].as_a.map(&.as_s).should eq(%w[steady flicker])
    {fields["offset"]["minItems"], fields["offset"]["items"]["maximum"]}.should eq({3, 1.0})
    fields["note"]["anyOf"].as_a.last["type"].should eq("null")
    fields["tags"]["items"]["type"].should eq("string")
  end
end
