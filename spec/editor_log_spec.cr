require "spec"
require "../src/garnet-scene-data/editor/log_buffer"

describe Garnet::Editor::LogBuffer do
  it "keeps recent entries with severity, source, entity and structured errors" do
    buffer = Garnet::Editor::LogBuffer.new(capacity: 3)
    log = ::Log.new("garnet.editor", buffer, :info)
    plugin = ::Log.new("game.waypoints", buffer, :debug)
    buffer.sequence.should eq(0)
    log.info { "Opened project" }
    log.debug { "ignored below the logger's level" }
    plugin.debug { "Baked 12 waypoints" }
    failure = Garnet::SceneData::Error.new("too wide", code: "out_of_range", path: "gate.gate.width")
    log.error(exception: failure, &.emit("too wide", entity: "gate"))

    entries = buffer.entries
    entries.map(&.message).should eq(["Opened project", "Baked 12 waypoints", "too wide"])
    entries.map(&.sequence).should eq([1, 2, 3])
    entries[1].source.should eq("game.waypoints")
    last = entries.last
    {last.error?, last.entity, last.error.try(&.code)}.should eq({true, "gate", "out_of_range"})
    buffer.entries(after: 2).map(&.message).should eq(["too wide"])
    buffer.entries(minimum: :error).size.should eq(1)

    json = JSON.parse(last.to_json)
    {json["severity"], json["entity"], json["error"]["path"]}.should eq({"error", "gate", "gate.gate.width"})

    log.warn { "fourth" }
    buffer.entries.map(&.message).should eq(["Baked 12 waypoints", "too wide", "fourth"])
    buffer.clear
    buffer.entries.should be_empty
    buffer.sequence.should eq(4)
  end

  it "uses the exception message when an entry has none" do
    buffer = Garnet::Editor::LogBuffer.new
    ::Log.new("garnet.editor", buffer, :info).error(exception: IO::Error.new("disk full")) { "" }
    buffer.entries.first.message.should eq("disk full")
    expect_raises(ArgumentError, /Log capacity must be positive/) { Garnet::Editor::LogBuffer.new(0) }
  end
end
