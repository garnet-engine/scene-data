require "spec"
require "../src/garnet-scene-data"

module FieldMetadataSpec
  alias Data = Garnet::SceneData

  enum Motion
    Loop
    PingPong
  end

  struct Stop
    include Data::Authored

    @[Data::Property(doc: "Where the patrol stops")]
    getter name : String = "stop"
    @[Data::Property(units: "s")]
    getter wait : Float64 = 1.0

    def initialize(@name = "stop", @wait = 1.0)
    end
  end

  @[Data::Component(id: "spec.patrol", version: 1, label: "Patrol")]
  struct Patrol < Garnet::Component
    include Data::Authored

    @[Data::Property(doc: "How fast the patrol moves", group: "Motion", units: "m/s", step: 0.5, min: 0, max: 10)]
    getter speed : Float64 = 2.0
    @[Data::Property(group: "Motion")]
    getter motion : Motion = Motion::Loop
    @[Data::Property(visible_if: {"motion", "ping_pong"})]
    getter pause : Float64 = 0.0
    @[Data::Property(read_only: true)]
    getter baked : Float64 = 0.0
    @[Data::Property]
    getter stops : Array(Stop) = [] of Stop

    def initialize(@speed = 2.0, @motion = Motion::Loop, @pause = 0.0, @baked = 0.0, @stops = [] of Stop)
    end
  end
end

private alias Data = FieldMetadataSpec::Data

describe "field metadata" do
  it "carries doc, group, condition, step, read-only and units from annotations" do
    fields = FieldMetadataSpec::Patrol.scene_fields.to_h { |field| {field.key, field} }
    speed = fields["speed"]
    {speed.doc, speed.group, speed.units, speed.step}.should eq({"How fast the patrol moves", "Motion", "m/s", 0.5})
    fields["motion"].group.should eq("Motion")
    fields["pause"].visible_if.should eq({"motion", JSON::Any.new("ping_pong")})
    fields["baked"].read_only?.should be_true
    speed.read_only?.should be_false
    stop = (fields["stops"].element || raise "stops has no element").fields.to_h { |field| {field.key, field} }
    {stop["name"].doc, stop["wait"].units}.should eq({"Where the patrol stops", "s"})

    pause = fields["pause"]
    pause.visible?({"motion" => JSON::Any.new("loop")}).should be_false
    pause.visible?({"motion" => JSON::Any.new("ping_pong")}).should be_true
    speed.visible?({} of String => JSON::Any).should be_true
  end

  it "describes fields as copies, validating the step" do
    field = Data::Field.new("radius", :number)
    described = field.describe(doc: "Reach", step: 0.25, units: "m", label: "Reach")
    {described.doc, described.step, described.units, described.label}.should eq({"Reach", 0.25, "m", "Reach"})
    field.doc.should be_nil
    described.describe(read_only: true).read_only?.should be_true
    expect_raises(ArgumentError) { field.describe(step: 0) }
  end

  it "reaches tools through the field description and JSON Schema" do
    registry = Data::Registry.new
    registry.register(FieldMetadataSpec::Patrol)
    described = JSON.parse(registry.schema("spec.patrol").fields.find!(&.key.==("speed")).to_json)
    {described["doc"], described["group"], described["step"], described["units"]}.should eq(
      {JSON::Any.new("How fast the patrol moves"), JSON::Any.new("Motion"), JSON::Any.new(0.5), JSON::Any.new("m/s")})
    JSON.parse(registry.schema("spec.patrol").fields.find!(&.key.==("pause")).to_json)["visible_if"].should eq(
      JSON.parse(%({"field":"motion","equals":"ping_pong"})))

    schema = Data::JSONSchema.document(registry)
    patrol = schema.to_json
    patrol.should contain(%("description":"How fast the patrol moves"))
    patrol.should contain(%("readOnly":true))
  end
end
