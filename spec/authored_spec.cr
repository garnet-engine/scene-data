require "spec"
require "../src/garnet-scene-data"

module AuthoredSpec
  alias Data = Garnet::SceneData
  alias V3 = Garnet::Math::Vec3

  enum Finish
    Matte
    HighGloss
  end

  struct Waypoint
    include Data::Authored

    @[Data::Property(min: -10, max: 10)]
    getter offset : Garnet::Math::Vec2
    @[Data::Property]
    getter pause : Float32 = 0.5_f32

    def initialize(@offset, @pause = 0.5_f32)
    end
  end

  struct Marker < Garnet::Component
    getter label : String

    def initialize(@label)
    end
  end

  @[Data::Component(id: "spec.lamp", version: 2)]
  struct Lamp < Garnet::Component
    include Data::Authored

    @[Data::Property(min: 0, max: 8, default: 1)]
    getter intensity : Float64
    @[Data::Property(key: "tint")]
    getter color : Garnet::Color = Garnet::Color::WHITE
    @[Data::Property]
    getter finish : Finish = Finish::Matte
    @[Data::Property]
    getter aim : Garnet::Math::Quaternion = Garnet::Math::Quaternion.new
    @[Data::Property(max: 100)]
    getter position : V3 = V3.new
    @[Data::Property]
    getter route : Array(Waypoint) = [] of Waypoint
    @[Data::Property]
    getter target : Data::EntityReference(Marker)?
    @[Data::Property(asset: "texture")]
    getter cookie : String?
    getter flicker : Float64 = 0.0

    def initialize(@intensity, @color = Garnet::Color::WHITE, @finish = Finish::Matte, @aim = Garnet::Math::Quaternion.new,
                   @position = V3.new, @route = [] of Waypoint, @target = nil, @cookie = nil)
      raise ArgumentError.new("Lamp intensity must be finite") unless @intensity.finite?
    end
  end

  @[Data::State(id: "spec.lamp_state", version: 1)]
  struct LampState < Garnet::Component
    include Data::Authored

    @[Data::Property]
    getter hours : Float64

    def initialize(@hours = 0.0)
    end
  end

  @[Data::Component(id: "spec.config")]
  struct Config
    include Data::Authored

    @[Data::Property(min: 1)]
    getter size : Int32 = 2

    def initialize(@size = 2)
    end
  end

  struct Sized < Garnet::Component
    getter size : Int32

    def initialize(@size)
    end
  end

  def self.registry : Data::Registry
    registry = Data::Registry.new
    registry.register_all(AuthoredSpec)
    registry.register(Data::Schema.new("spec.marker", 1, [Data::Field.new("label", :text)]), Marker) { |p| Marker.new(p.text("label")) }
    registry.register(Config, Sized) { |config| Sized.new(config.size) }
    registry.asset("lamp.cookie", "texture")
    registry
  end

  SOURCE = %({"version":1,"root":{"id":"root","components":[{"type":"spec.marker","version":1,"values":{"label":"origin"}}],
    "children":[{"id":"lamp","components":[{"type":"spec.lamp","version":2,"values":{
      "intensity":2,"tint":[1,0.5,0.25],"finish":"high_gloss","aim":[0,0,0,2],"position":[1,2,3],
      "route":[{"offset":[1,-1]},{"offset":[2,3],"pause":1}],"target":"root","cookie":"lamp.cookie"}}]}]}})
end

describe "annotated scene components" do
  it "generates a schema with typed field kinds from annotations" do
    schema = AuthoredSpec::Lamp.scene_binding.schema
    schema.id.should eq("spec.lamp")
    schema.version.should eq(2)
    fields = schema.fields.to_h { |field| {field.key, field} }
    fields.keys.should eq(%w(intensity tint finish aim position route target cookie))
    fields["intensity"].kind.number?.should be_true
    fields["intensity"].maximum.should eq(8.0)
    fields["intensity"].default.should eq(JSON::Any.new(1.0))
    fields["tint"].kind.color?.should be_true
    fields["tint"].default.should eq(JSON.parse("[1.0,1.0,1.0,1.0]"))
    fields["finish"].kind.enum?.should be_true
    fields["finish"].options.should eq(%w(matte high_gloss))
    fields["finish"].default.should eq(JSON::Any.new("matte"))
    fields["aim"].kind.quaternion?.should be_true
    fields["position"].kind.vector3?.should be_true
    fields["position"].maximum.should eq(100.0)
    route = fields["route"]
    route.kind.array?.should be_true
    element = route.element.not_nil!
    element.kind.record?.should be_true
    element.fields.map(&.key).should eq(%w(offset pause))
    element.fields.first.kind.vector2?.should be_true
    fields["target"].kind.entity?.should be_true
    fields["target"].required?.should be_false
    fields["target"].reference_type.should eq(AuthoredSpec::Marker.name)
    fields["cookie"].kind.asset?.should be_true
    fields["cookie"].reference_type.should eq("texture")
    JSON.parse(schema.to_json)["fields"][2]["options"].should eq(JSON.parse(%(["matte","high_gloss"])))
  end

  it "builds annotated components with rich values and validates nested data" do
    registry = AuthoredSpec.registry
    instance = registry.build(AuthoredSpec::SOURCE)
    lamp = instance["lamp"][AuthoredSpec::Lamp]
    lamp.intensity.should eq(2.0)
    lamp.color.should eq(Garnet::Color.new(1_f32, 0.5_f32, 0.25_f32, 1_f32))
    lamp.finish.should eq(AuthoredSpec::Finish::HighGloss)
    lamp.aim.w.should eq(1_f32)
    lamp.position.z.should eq(3_f32)
    lamp.route.size.should eq(2)
    lamp.route[0].pause.should eq(0.5_f32)
    lamp.route[1].offset.y.should eq(3_f32)
    lamp.target.not_nil!.entity?.should be(instance["root"])
    lamp.cookie.should eq("lamp.cookie")

    {
      %("finish":"high_gloss")                  => %("finish":"glossy"),
      %("position":[1,2,3])                     => %("position":[1,2,300]),
      %("aim":[0,0,0,2])                        => %("aim":[0,0,0,0]),
      %({"offset":[1,-1]})                      => %({"offset":[1,-11]}),
      %({"offset":[2,3],"pause":1})             => %({"offset":[2,3],"pause":1,"extra":1}),
      %("target":"root")                        => %("target":"lamp"),
      %("cookie":"lamp.cookie")                 => %("cookie":"missing"),
      %("tint":[1,0.5,0.25])                    => %("tint":[1,0.5]),
    }.each do |valid, invalid|
      expect_raises(Garnet::SceneData::Error) { registry.build(AuthoredSpec::SOURCE.sub(valid, invalid)) }
    end
  end

  it "encodes components and round-trips them through the document" do
    registry = AuthoredSpec.registry
    lamp = AuthoredSpec::Lamp.new(3.0, finish: AuthoredSpec::Finish::HighGloss, position: Garnet::Math::Vec3.new(1_f32, 0_f32, 0_f32))
    values = AuthoredSpec::Lamp.scene_binding.write(lamp)
    values["finish"].should eq(JSON::Any.new("high_gloss"))
    values["position"].should eq(JSON.parse("[1.0,0.0,0.0]"))
    values["target"].raw.should be_nil
    document = Garnet::SceneData::Document.new(registry, %({"version":1,"root":{"id":"root"}}))
    document.edit do |draft|
      draft.append("root", "lamp")
      draft.add_component("lamp", AuthoredSpec::Lamp.scene_binding, lamp)
    end
    document.preview["lamp"][AuthoredSpec::Lamp].should eq(lamp)
    registry.encode?(lamp).should eq({"spec.lamp", values})
  end

  it "keeps runtime-owned fields on a live edit and supports configuration records" do
    registry = AuthoredSpec.registry
    document = Garnet::SceneData::Document.new(registry, AuthoredSpec::SOURCE)
    world = Garnet::World.new
    world.adopt(document.preview.root)
    entity = document.preview["lamp"]
    entity.mut(AuthoredSpec::Lamp).flicker = 0.25
    document.apply(Garnet::SceneData::Operation.set("lamp", "spec.lamp", "intensity", JSON::Any.new(5)))
    entity[AuthoredSpec::Lamp].intensity.should eq(5.0)
    entity[AuthoredSpec::Lamp].flicker.should eq(0.25)

    document.apply(Garnet::SceneData::Operation.add_component("lamp", "spec.config", {"size" => JSON::Any.new(4)}))
    entity[AuthoredSpec::Sized].size.should eq(4)
    registry.live_editable?("spec.config").should be_true
    expect_raises(Garnet::SceneData::Error, "minimum") do
      document.apply(Garnet::SceneData::Operation.set("lamp", "spec.config", "size", JSON::Any.new(0)))
    end
  end

  it "registers only annotated types in the requested namespace" do
    registry = Garnet::SceneData::Registry.new
    registry.register_all(AuthoredSpec)
    registry.schemas.map(&.id).should eq(["spec.lamp"])
    registry.state_schemas.map(&.id).should eq(["spec.lamp_state"])
  end
end

module MultiRegisterSpec
  alias Data = Garnet::SceneData

  {% for name, id in {Hull: "multi.hull", Mast: "multi.mast", Sail: "multi.sail"} %}
    @[Data::Component(id: {{id}}, version: 1)]
    struct {{name.id}} < Garnet::Component
      include Data::Authored

      @[Data::Property]
      getter size : Float32 = 1_f32

      def initialize(@size = 1_f32)
      end
    end
  {% end %}
end

describe "registering several authored components" do
  it "registers every type in one call, in order" do
    registry = Garnet::SceneData::Registry.new
    registry.register(MultiRegisterSpec::Hull, MultiRegisterSpec::Mast, MultiRegisterSpec::Sail)
    %w(multi.hull multi.mast multi.sail).each { |id| registry.schema?(id).should_not be_nil }
    expect_raises(ArgumentError, /Already registered/) { registry.register(MultiRegisterSpec::Mast) }
  end

  it "applies a shared live override and accepts two types" do
    registry = Garnet::SceneData::Registry.new
    registry.register(MultiRegisterSpec::Hull, MultiRegisterSpec::Sail, live: false)
    registry.schema?("multi.hull").should_not be_nil
    registry.schema?("multi.mast").should be_nil
  end
end
