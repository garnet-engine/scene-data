require "file_utils"
require "garnet-scene-data/editor/build"

# Use the configured CLI, or compile the same CLI shard this editor was
# built against. A standalone scene-data checkout has no scripts/garnet.
module WorkshopCLI
  SOURCE = File.expand_path("../..", __DIR__)
  ROOT   = File.dirname(SOURCE)
  LOCAL  = File.file?(File.join(ROOT, "cli", "shard.yml"))

  class_getter tool : String do
    if path = ENV["GARNET"]? || Garnet::Editor::BuildJob.checkout_tool(ROOT)
      path
    else
      dir = File.join(Dir.tempdir, "workshop-cli-#{Random::Secure.hex(8)}")
      Dir.mkdir_p(dir)
      at_exit { FileUtils.rm_rf(dir) }
      main = LOCAL ? File.join(ROOT, "cli", "src", "main.cr") : File.join(SOURCE, "lib", "garnet-cli", "src", "main.cr")
      output = File.join(dir, "garnet")
      status = Process.run("crystal", ["build", main, "-o", output], output: STDOUT, error: STDERR)
      raise "Could not build the garnet CLI" unless status.success?
      Garnet::Editor::BuildJob.executable(output)
    end
  end

  def self.checkout(root : String) : String
    Dir.mkdir_p(File.join(root, "cli"))
    File.write(File.join(root, "cli", "shard.yml"), "name: garnet-cli\nversion: 0.1.0\n")
    root
  end
end
