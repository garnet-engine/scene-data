require "spec"
require "file_utils"
require "uuid"
require "../src/garnet-scene-data/editor/headless"

# A document kind with its own error vocabulary: `.chain.json` files hold
# links between named steps, and a link that closes a loop is a `cycle`.
module DomainErrorSpec
  alias Data = Garnet::SceneData

  class ChainDocument < Data::AssetDocument
    getter revision : UInt64 = 0_u64
    @links : Hash(String, String)
    @undo = [] of Hash(String, String)
    @redo = [] of Hash(String, String)

    def initialize(source : String | JSON::Any)
      tree = ChainDocument.parse(source)
      @links = tree["links"]?.try(&.as_h?).try(&.transform_values(&.as_s)) || {} of String => String
      ChainDocument.check(@links)
    end

    def self.parse(source : String | JSON::Any) : JSON::Any
      source.is_a?(String) ? JSON.parse(source) : source
    rescue ex : JSON::ParseException
      raise Data::Error.new("Invalid chain JSON: #{ex.message}", code: "invalid_json")
    end

    # Raises a `cycle` domain error when following links from any step
    # comes back to it.
    def self.check(links : Hash(String, String)) : Nil
      links.each_key do |start|
        seen = Set{start}
        step = start
        while target = links[step]?
          unless seen.add?(target)
            raise Data::Error.domain("chain", "cycle", "Linking leads back to #{target}", path: "links.#{step}",
              codes: {"cycle" => "invalid_value"})
          end
          step = target
        end
      end
    end

    def kind : String
      "chain"
    end

    def tree : JSON::Any
      JSON::Any.new({"links" => JSON::Any.new(@links.transform_values { |value| JSON::Any.new(value) })})
    end

    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      if expected_revision && expected_revision != @revision
        raise Data::Error.new("Chain revision conflict", code: "revision_conflict", expected: expected_revision.to_s, actual: @revision.to_s)
      end
      links = @links.dup
      inverse = [] of JSON::Any
      operations.each do |operation|
        from = operation["from"]?.try(&.as_s?) || raise Data::Error.new("link needs from", code: "missing_property", path: "from")
        to = operation["to"]?.try(&.as_s?) || raise Data::Error.new("link needs to", code: "missing_property", path: "to")
        inverse.unshift(JSON.parse({"from" => from, "to" => links[from]? || ""}.to_json))
        to.empty? ? links.delete(from) : (links[from] = to)
      end
      ChainDocument.check(links)
      @undo << @links
      @redo.clear
      @links = links
      @revision += 1
      inverse
    end

    def validate : Nil
      ChainDocument.check(@links)
    end

    def undo : Bool
      previous = @undo.pop? || return false
      @redo << @links
      @links = previous
      @revision += 1
      true
    end

    def redo : Bool
      following = @redo.pop? || return false
      @undo << @links
      @links = following
      @revision += 1
      true
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end
  end

  class ChainType < Data::DocumentType
    def initialize(@codes = {"cycle" => "A link leads back to a step already on the chain"})
    end

    def kind : String
      "chain"
    end

    def open(registry : Data::Registry, source : String | JSON::Any) : Data::AssetDocument
      ChainDocument.new(source)
    end

    def document_schema(registry : Data::Registry, subschema : String? = nil) : JSON::Any
      JSON.parse(%({"type":"object"}))
    end

    def operations_schema(registry : Data::Registry) : JSON::Any
      JSON.parse(%({"type":"array"}))
    end

    def error_codes : Hash(String, String)
      @codes
    end
  end

  def self.error(& : ->) : Data::Error
    yield
    raise "Expected a scene data error"
  rescue error : Data::Error
    error
  end

  def self.with_project(&)
    root = File.join(Dir.tempdir, "garnet-domain-errors-#{Random::Secure.hex(8)}")
    Dir.mkdir_p(File.join(root, "assets"))
    File.write(File.join(root, "garnet.project.json"), <<-JSON)
      {"schema":1,"name":"Domain Errors","app_id":"org.example.domain","executable":"DomainErrors","entry":"game.cr",
       "assets":{"roots":["assets"]},"scenes":{"paths":[],"start":"level"},
       "targets":{"desktop":{"platform":"desktop","backend":"gl"}}}
      JSON
    File.write(File.join(root, "game.cr"), %q(puts "ok"))
    File.write(File.join(root, "assets", "level.json"), %({"version":1,"root":{"id":"level"}}))
    File.write(File.join(root, "assets", "steps.chain.json"), %({"links":{"a":"b"}}))
    {"level.json" => {"level", "scene"}, "steps.chain.json" => {"steps", "chain"}}.each do |file, (id, kind)|
      File.write(File.join(root, "assets", file + Garnet::Content::AssetDatabase::SIDECAR),
        {guid: UUID.random.to_s, kind: kind, id: id, settings: {} of String => String}.to_json)
    end
    yield root
  ensure
    FileUtils.rm_rf(root) if root
  end

  def self.headless(args : Array(String), root : String) : {Int32, JSON::Any?, JSON::Any?}
    output, error = IO::Memory.new, IO::Memory.new
    factory = ->(_project : Garnet::Editor::Project) { Data::Registry.new }
    documents = Data::DocumentRegistry.default.register(ChainType.new)
    status = Garnet::Editor::Headless.run(args, root, factory, output, error, documents: documents)
    {status, output.to_s.presence.try { |text| JSON.parse(text) }, error.to_s.presence.try { |text| JSON.parse(text) }}
  end
end

describe "domain error codes" do
  it "carries a document kind's own code beside a stable one" do
    error = Garnet::SceneData::Error.domain("graph", "type_mismatch", "Cannot connect color to float", path: "edges.3",
      codes: {"type_mismatch" => "invalid_value"})
    {error.code, error.domain, error.domain_code, error.path}.should eq({"invalid_value", "graph", "type_mismatch", "edges.3"})
    JSON.parse(error.to_json).should eq(JSON.parse(
      %({"code":"invalid_value","message":"Cannot connect color to float","path":"edges.3","domain":"graph","domain_code":"type_mismatch"})))

    # Unmapped codes fall back; stable codes stay stable codes.
    Garnet::SceneData::Error.domain("graph", "cycle", "Loop").code.should eq("invalid")
    Garnet::SceneData::Error.domain("graph", "cycle", "Loop", fallback: "invalid_value").code.should eq("invalid_value")
    stable = Garnet::SceneData::Error.domain("raster", "out_of_range", "Too big", expected: "<= 4096", actual: "9000")
    {stable.code, stable.domain, stable.domain_code, stable.expected}.should eq({"out_of_range", nil, nil, "<= 4096"})
    JSON.parse(stable.to_json).as_h.has_key?("domain").should be_false
  end

  it "rejects malformed, half-given and stable domain codes" do
    expect_raises(ArgumentError, /both a domain and a domain_code/) { Garnet::SceneData::Error.new("x", domain: "graph") }
    expect_raises(ArgumentError, /both a domain and a domain_code/) { Garnet::SceneData::Error.new("x", domain_code: "cycle") }
    expect_raises(ArgumentError, /both a domain and a domain_code/) { Garnet::SceneData::Error.new("x", domain: "", domain_code: "cycle") }
    expect_raises(ArgumentError, /stable scene data error code/) { Garnet::SceneData::Error.new("x", domain: "graph", domain_code: "duplicate") }
    expect_raises(ArgumentError, /Invalid domain error code "Type-Mismatch"/) do
      Garnet::SceneData::Error.new("x", domain: "graph", domain_code: "Type-Mismatch")
    end
    Garnet::SceneData::Error.domain_code?("type_mismatch").should be_true
    Garnet::SceneData::Error.domain_code?("unknown_entity").should be_false
    Garnet::SceneData::Error.domain_code?("2d").should be_false
  end

  it "lists a kind's error codes and checks them" do
    catalog = DomainErrorSpec::ChainType.new.error_catalog
    catalog["kind"].should eq("chain")
    catalog["domain_codes"].should eq(JSON.parse(%({"cycle":"A link leads back to a step already on the chain"})))
    catalog["codes"]["revision_conflict"].as_s.should contain("changed")
    Garnet::SceneData::DocumentRegistry.default["data"].error_catalog["domain_codes"].as_h.should be_empty
    expect_raises(ArgumentError, /stable/) { DomainErrorSpec::ChainType.new({"invalid_value" => "no"}).error_catalog }
  end

  it "reports domain codes from garnet asset" do
    DomainErrorSpec.with_project do |root|
      status, catalog, _ = DomainErrorSpec.headless(["asset", "schema", "chain", "--errors"], root)
      status.should eq(0)
      (catalog || fail "no catalog")["domain_codes"].as_h.keys.should eq(["cycle"])

      status, _, error = DomainErrorSpec.headless(["asset", "schema", "chain", "--errors", "--operations"], root)
      status.should eq(1)
      (error || fail "no error")["code"].should eq("usage")

      edits = File.join(root, "loop.json")
      File.write(edits, %([{"from":"b","to":"a"}]))
      status, _, error = DomainErrorSpec.headless(["asset", "apply", "steps", edits], root)
      status.should eq(1)
      failure = error || fail "no error"
      {failure["command"], failure["code"], failure["domain"], failure["domain_code"], failure["path"]}.should eq(
        {"asset", "invalid_value", "chain", "cycle", "links.b"})
      File.read(File.join(root, "assets", "steps.chain.json")).should contain(%("a":"b"))
    end
  end
end
