require "spec"
require "file_utils"
require "../src/garnet-scene-data/editor/build"

private alias BuildJob = Garnet::Editor::BuildJob

private def with_temp_dir(&)
  dir = File.join(Dir.tempdir, "garnet-build-job-#{Process.pid}-#{Random.rand(1_000_000)}")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

describe Garnet::Editor::BuildJob do
  it "finds the CLI of a Garnet checkout" do
    with_temp_dir do |root|
      BuildJob.checkout_tool(root).should be_nil
      tool = {% if flag?(:win32) %}
               File.join(root, ".garnet", "bin", "garnet.exe")
             {% else %}
               File.join(root, "scripts", "garnet")
             {% end %}
      {% if flag?(:win32) %}
        # The cmd wrapper cannot be started as a process; only garnet.exe counts.
        Dir.mkdir_p(File.join(root, "scripts"))
        File.write(File.join(root, "scripts", "garnet.cmd"), "@echo off\n")
        BuildJob.checkout_tool(root).should be_nil
      {% end %}
      Dir.mkdir_p(File.dirname(tool))
      File.write(tool, "")
      BuildJob.checkout_tool(root).should eq(tool)
    end
  end

  it "names player executables for the host" do
    {% if flag?(:win32) %}
      BuildJob.executable("bin/Game-desktop").should eq("bin/Game-desktop.exe")
      BuildJob.executable("bin/Game.EXE").should eq("bin/Game.EXE")
    {% else %}
      BuildJob.executable("bin/Game-desktop").should eq("bin/Game-desktop")
    {% end %}
  end

  it "publishes the DLLs deployed beside a staged player" do
    with_temp_dir do |dir|
      staging = File.join(dir, "staging")
      published = File.join(dir, "bin")
      Dir.mkdir_p(staging)
      Dir.mkdir_p(published)
      File.write(File.join(staging, "glfw3.dll"), "glfw")
      File.write(File.join(staging, "GC.DLL"), "gc")
      File.write(File.join(staging, "job.log"), "log")
      File.write(File.join(published, "gc.dll"), "old")

      BuildJob.publish_runtime(staging, published).should eq(["GC.DLL", "glfw3.dll"])
      File.read(File.join(published, "glfw3.dll")).should eq("glfw")
      File.read(File.join(published, "GC.DLL")).should eq("gc")
      File.exists?(File.join(published, "job.log")).should be_false
      File.exists?(File.join(staging, "job.log")).should be_true
    end
  end

  it "keeps a published DLL with the same contents" do
    with_temp_dir do |dir|
      File.write(File.join(dir, "a.dll"), "same")
      Dir.mkdir_p(File.join(dir, "bin"))
      File.write(File.join(dir, "bin", "a.dll"), "same")
      BuildJob.publish_runtime(dir, File.join(dir, "bin")).should eq(["a.dll"])
      File.read(File.join(dir, "bin", "a.dll")).should eq("same")
    end
  end
end
