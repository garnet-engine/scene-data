require "spec"
require "file_utils"
require "../src/garnet-scene-data/editor/dynamic_preview_bridge"

describe "Dynamic editor worker cache" do
  it "rebuilds both workers when only the shared protocol output changes" do
    checkout = File.tempname("garnet-worker-cache")
    src = File.join(checkout, "cli", "src")
    bin = File.join(checkout, ".garnet", "bin")
    overrides = {"GARNET_COMPONENT_LOADER", "GARNET_PREVIEW_RUNNER"}.to_h { |key| {key, ENV[key]?} }
    begin
      overrides.each_key { |key| ENV.delete(key) }
      Dir.mkdir_p(src)
      Dir.mkdir_p(bin)
      suffix = {% if flag?(:win32) %} ".exe" {% else %} "" {% end %}
      old = Time.utc - 1.minute
      {"component_loader", "preview_runner"}.each do |name|
        source = File.join(src, "#{name}.cr")
        target = File.join(bin, "garnet-#{name.tr("_", "-")}#{suffix}")
        File.write(source, %(require "./worker_output"\n))
        File.touch(source, old)
        File.write(target, "outdated worker")
        File.touch(target, old + 1.second)
      end
      File.write(File.join(src, "worker_output.cr"), %(puts "updated"\n))

      logs = [] of String
      loader = Garnet::Editor::DynamicComponentWatcher.ensure_loader_binary(checkout, release: false) { |_, msg| logs << msg }
      runner = Garnet::Editor::DynamicPreviewBridge.ensure_runner_binary(checkout, release: false) { |_, msg| logs << msg }
      {loader, runner}.each do |file|
        executable = file || fail logs.join("\n")
        output = IO::Memory.new
        Process.run(executable, output: output).success?.should be_true
        output.to_s.strip.should eq "updated"
      end
      logs.clear
      Garnet::Editor::DynamicComponentWatcher.ensure_loader_binary(checkout, release: false) { |_, msg| logs << msg }.should eq loader
      Garnet::Editor::DynamicPreviewBridge.ensure_runner_binary(checkout, release: false) { |_, msg| logs << msg }.should eq runner
      logs.should be_empty

      # A broken edit must report the compiler's error and leave the last
      # usable binary in place, without publishing a partial replacement.
      previous = loader || fail "Missing previously built loader"
      File.touch(previous, old)
      File.write(File.join(src, "worker_output.cr"), "missing_worker_helper\n")
      result = Garnet::Editor::DynamicComponentWatcher.ensure_loader_binary(checkout, release: false) do |error, msg|
        logs << msg if error
      end
      result.should be_nil
      logs.size.should eq 1
      logs.first.should contain("missing_worker_helper")
      output = IO::Memory.new
      Process.run(previous, output: output).success?.should be_true
      output.to_s.strip.should eq "updated"
    ensure
      overrides.each { |key, value| ENV[key] = value if value }
      FileUtils.rm_rf(checkout)
    end
  end
end

describe "Dynamic worker startup" do
  it "rejects a child which never announces readiness" do
    checkout = File.tempname("garnet-worker-greeting")
    Dir.mkdir_p(checkout)
    source = File.join(checkout, "worker.cr")
    executable = File.join(checkout, {{ flag?(:win32) ? "worker.exe" : "worker" }})
    begin
      File.write(source, %q(puts %({"event":"unexpected"})))
      Process.run("crystal", ["build", source, "-o", executable], error: Process::Redirect::Inherit).success?.should be_true
      client = Garnet::Editor::DynamicComponentClient.new(executable, "")
      expect_raises(IO::Error, /ready/) { client.load_all([source]) }
      client.active_pid.should be_nil
    ensure
      client.try &.close
      FileUtils.rm_rf(checkout)
    end
  end
end
