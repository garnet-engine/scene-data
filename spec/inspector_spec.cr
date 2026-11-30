require "spec"
require "../src/garnet-scene-data/inspector"
require "./authored_spec"

module InspectorSpec
  # Runs *script* against a live inspector from a client fiber while the owner fiber advances frames.
  def self.run(inspector : Garnet::Inspector, world : Garnet::World, &script : Garnet::Inspector::Client ->)
    done = Channel(Exception?).new(1)
    spawn do
      client = Garnet::Inspector::Client.new(inspector.address)
      begin
        script.call(client)
        done.send(nil)
      rescue ex
        done.send(ex)
      ensure
        client.close
      end
    end
    deadline = Time.instant + 10.seconds
    loop do
      select
      when failure = done.receive
        raise failure if failure
        break
      else
        raise "Inspector script timed out" if Time.instant > deadline
        world.frame(1_f32 / 60_f32)
        sleep 1.millisecond
      end
    end
  end
end

describe Garnet::Inspector do
  it "inspects, edits and steps a running world over a local socket" do
    registry = AuthoredSpec.registry
    document = Garnet::SceneData::Document.new(registry, AuthoredSpec::SOURCE)
    world = Garnet::World.new
    world.adopt(document.preview.root)
    ticks = 0
    world.schedule.add(:update, name: "spec.tick") { |_w, _s| ticks += 1 }
    inspector = world.add_plugin(Garnet::Inspector.new(registry: registry, document: document))
    inspector.address.should match(/^127\.0\.0\.1:\d+$/)
    lamp = document.preview["lamp"]

    InspectorSpec.run(inspector, world) do |client|
      client.call("hello")["protocol"].should eq(JSON::Any.new(1_i64))
      schemas = client.call("schemas")
      schemas["components"].as_a.map(&.["id"].as_s).should contain("spec.lamp")
      schemas["components"].as_a.find(&.["id"].==("spec.lamp")).not_nil!["fields"][2]["kind"].should eq(JSON::Any.new("enum"))

      entities = client.call("entities").as_a
      row = entities.find(&.["node"].==("lamp")).not_nil!
      row["entity"].as_s.should eq(Garnet::Inspector.key(lamp))
      row["components"].as_a.map(&.as_s).should contain(AuthoredSpec::Lamp.name)
      client.call("hierarchy")[0]["children"][0]["node"].should eq(JSON::Any.new("lamp"))

      details = client.call("entity", {"node" => "lamp"})
      typed = details["components"].as_a.find(&.["schema"].==("spec.lamp")).not_nil!
      typed["values"]["finish"].should eq(JSON::Any.new("high_gloss"))
      client.call("entity", {"entity" => row["entity"]})["node"].should eq(JSON::Any.new("lamp"))

      revision = client.call("document")["revision"].as_i64
      operation = {"op" => "set", "node" => "lamp", "component" => "spec.lamp", "key" => "intensity", "value" => 6}
      client.call("apply", {"operations" => [operation], "revision" => revision})["revision"].as_i64.should eq(revision + 1)
      expect_raises(Garnet::SceneData::Error, "revision") do
        client.call("apply", {"operations" => [operation], "revision" => revision})
      end
      client.call("entity", {"node" => "lamp"})["components"].as_a
        .find(&.["schema"].==("spec.lamp")).not_nil!["values"]["intensity"].should eq(JSON::Any.new(6.0))
      client.call("undo")["done"].should eq(JSON::Any.new(true))

      client.call("set_component", {"node" => "lamp", "component" => "spec.marker", "values" => {"label" => "runtime"}})
      client.call("disable", {"name" => "spec.tick"})["enabled"].should eq(JSON::Any.new(false))
      client.call("systems").as_a.find(&.["name"].==("spec.tick")).not_nil!["enabled"].should eq(JSON::Any.new(false))
      client.call("enable", {"name" => "spec.tick"})
      expect_raises(Garnet::SceneData::Error, "Unknown method") { client.call("explode") }
      JSON.parse(client.send("not json"))["error"].as_s.should start_with("Invalid JSON")

      client.call("pause")
      paused_at = client.call("hello")["frame"].as_i64
      client.call("hello")["frame"].as_i64.should eq(paused_at)
      client.call("step", {"frames" => 2})
      status = client.call("hello")
      until status["steps"].as_i64 == 0
        status = client.call("hello")
      end
      status["paused"].should eq(JSON::Any.new(true))
      status["frame"].as_i64.should eq(paused_at + 2)
      client.call("resume")["paused"].should eq(JSON::Any.new(false))
    end
    document.preview["lamp"][AuthoredSpec::Lamp].intensity.should eq(2.0)
    lamp[AuthoredSpec::Marker].label.should eq("runtime")
    ticks.should be > 2
  ensure
    world.try &.close
  end

  it "captures and restores runtime snapshots over a Unix socket" do
    # Unix socket paths are limited to about 100 bytes, so avoid long temporary directories.
    directory = Dir.tempdir.bytesize > 60 ? "/tmp" : Dir.tempdir
    path = File.join(directory, "garnet-inspector-#{Random::Secure.hex(4)}.sock")
    registry = AuthoredSpec.registry
    first = registry.build(AuthoredSpec::SOURCE)
    world = Garnet::World.new
    world.adopt(first.root)
    first["lamp"] << AuthoredSpec::LampState.new(4.0)
    inspector = world.add_plugin(Garnet::Inspector.new(registry: registry, unix: path))
    inspector.address.should eq(path)
    snapshot = JSON::Any.new(nil)
    InspectorSpec.run(inspector, world) do |client|
      snapshot = client.call("snapshot")
      first["lamp"] << AuthoredSpec::LampState.new(0.0)
      client.call("restore", {"snapshot" => snapshot})["skipped"].as_a.should be_empty
      expect_raises(Garnet::SceneData::Error, "no scene document") { client.call("undo") }
    end
    snapshot["nodes"]["lamp"][0]["values"]["hours"].should eq(JSON::Any.new(4.0))
    first["lamp"][AuthoredSpec::LampState].hours.should eq(4.0)
    world.close
    File.exists?(path).should be_false
  end

  it "replaces the document of a running world as an editor pushes authored edits" do
    registry = AuthoredSpec.registry
    document = Garnet::SceneData::Document.new(registry, AuthoredSpec::SOURCE)
    world = Garnet::World.new
    world.adopt(document.preview.root)
    lamp = document.preview["lamp"]
    inspector = world.add_plugin(Garnet::Inspector.new(registry: registry, document: document))
    edited = Garnet::SceneData::Document.new(registry, AuthoredSpec::SOURCE)
    edited.apply(Garnet::SceneData::Operation.add_node("root", "extra"))
    operation = Garnet::SceneData::Operation.replace_document(edited.tree)
    InspectorSpec.run(inspector, world) do |client|
      client.call("apply", {"operations" => JSON::Any.new([JSON.parse(operation.to_json)])})
    end
    document.preview["extra"].world.should be(world)
    document.preview["lamp"].should be(lamp)
    document.undo.should be_true
    document.preview["extra"]?.should be_nil
  ensure
    world.try &.close
  end
end
