require "spec"
require "file_utils"
require "../src/garnet-scene-data/editor/frame_capture"

private alias FC = Garnet::Editor::FrameCapture

describe Garnet::Editor::FrameCapture do
  it "is configured from GARNET_CAPTURE_FRAMES and GARNET_CAPTURE_DIR" do
    capture = FC.from_env({"GARNET_CAPTURE_FRAMES" => "30", "GARNET_CAPTURE_DIR" => "shots"})
    capture.should_not be_nil
    capture = capture.as(FC)
    capture.frames.should eq(30)
    capture.dir.should eq("shots")
    capture.path.should eq(File.join("shots", "editor-frame-00030.png"))
  end

  it "defaults the directory and ignores unset or invalid frame counts" do
    FC.from_env({"GARNET_CAPTURE_FRAMES" => "2"}).try(&.dir).should eq(FC::DEFAULT_DIR)
    FC.from_env({} of String => String).should be_nil
    FC.from_env({"GARNET_CAPTURE_FRAMES" => ""}).should be_nil
    FC.from_env({"GARNET_CAPTURE_FRAMES" => "zero"}).should be_nil
    FC.from_env({"GARNET_CAPTURE_FRAMES" => "0"}).should be_nil
    expect_raises(ArgumentError) { FC.new(0) }
  end

  it "requests the screenshot once, on the configured frame" do
    capture = FC.new(3)
    capture.frame_drawn.should be_false
    capture.frame_drawn.should be_false
    capture.frame_drawn.should be_true
    capture.frame_drawn.should be_false
    capture.drawn.should eq(4)
  end

  it "keeps an idle editor drawing until it queues the requested frame" do
    capture = FC.new(30)
    29.times do
      capture.needs_frame?.should be_true
      capture.frame_drawn.should be_false
    end
    capture.needs_frame?.should be_true
    capture.frame_drawn.should be_true
    capture.needs_frame?.should be_false
    capture.frame_drawn.should be_false
  end

  it "is done once the screenshot is saved" do
    dir = File.join(Dir.tempdir, "garnet-frame-capture-#{Process.pid}-#{Random.rand(100_000)}")
    capture = FC.new(1, dir)
    capture.done?.should be_false
    capture.save(Bytes[1, 2, 3])
    capture.done?.should be_true
    File.read(capture.path).to_slice.should eq(Bytes[1, 2, 3])
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
