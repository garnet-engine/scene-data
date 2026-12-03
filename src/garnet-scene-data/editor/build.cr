require "./project"

module Garnet::Editor
  # Builds a project profile with the `garnet` CLI and runs the player it makes.
  #
  # An executable build is compiled to a staging path and renamed over the
  # previous one only on success, so a compiler error leaves the last good
  # player in place. Bundles are written by `garnet bundle --force`. Compiler
  # and player output share one job log.
  #
  # `#launch` starts the player with the project launch contract:
  #
  # | Variable              | Value                                               |
  # |-----------------------|-----------------------------------------------------|
  # | `GARNET_PROJECT`      | The project directory, as the CLI uses it.          |
  # | `GARNET_SCENE`        | The scene asset reference to open.                  |
  # | `GARNET_SCENE_SOURCE` | A snapshot of the authored scene, unsaved edits included. |
  #
  # The player is an independent process: nothing flows back to the editor
  # but its log and exit status. Live editing happens in the editor's own
  # Preview.
  class BuildJob
    getter output : String
    getter profile : BuildProfile
    @directory : String
    @process : Process?
    @player : Process?
    @success : Bool?

    # Returns the `garnet` command used for builds: `GARNET_CLI`, the CLI of
    # the checkout holding the project (or named by its `garnet` field; see
    # `.checkout_tool`), or `garnet` on PATH.
    def self.tool(project : Project) : String
      if tool = ENV["GARNET_CLI"]?
        return tool
      end
      if checkout = project.definition.garnet
        tool = checkout_tool(File.join(project.root, checkout))
        return tool if tool
      end
      directory = project.root
      loop do
        if File.file?(File.join(directory, "cli", "shard.yml")) && (tool = checkout_tool(directory))
          return tool
        end
        parent = File.dirname(directory)
        break if parent == directory
        directory = parent
      end
      "garnet"
    end

    # The CLI a Garnet checkout at *root* runs builds with, if it has one:
    # its `scripts/garnet` wrapper, or on Windows the `.garnet/bin/garnet.exe`
    # that `scripts\garnet.cmd` builds (a `.cmd` file cannot be started as a
    # process directly).
    def self.checkout_tool(root : String) : String?
      tool = {% if flag?(:win32) %}
               File.join(root, ".garnet", "bin", "garnet.exe")
             {% else %}
               File.join(root, "scripts", "garnet")
             {% end %}
      tool if File.file?(tool)
    end

    # The file name of a player executable *path*: with `.exe` on Windows,
    # where `garnet build -o name` writes `name.exe`.
    def self.executable(path : String) : String
      {% if flag?(:win32) %}
        path.downcase.ends_with?(".exe") ? path : "#{path}.exe"
      {% else %}
        path
      {% end %}
    end

    # Moves the DLLs `garnet build` deployed beside a staged player in
    # *staging* to *destination*, the published player's directory, so it
    # starts on Windows. Returns the DLL names. A DLL already published
    # with the same contents is kept (a running player may hold it open).
    def self.publish_runtime(staging : String, destination : String) : Array(String)
      names = Dir.children(staging).select(&.downcase.ends_with?(".dll")).sort!
      names.each do |name|
        source = File.join(staging, name)
        target = File.join(destination, name)
        next if File.file?(target) && File.same_content?(source, target)
        File.rename(source, target)
      end
      names
    end

    def initialize(@project : Project, @profile : BuildProfile, *, tool : String = BuildJob.tool(project))
      executable = @project.definition.executable
      @output = if @profile.bundle
                  @project.local_path(".garnet/bundles/#{executable}-#{@profile.target}.app")
                else
                  BuildJob.executable(@project.local_path(".garnet/bin/#{executable}-#{@profile.id}"))
                end
      Dir.mkdir_p(File.dirname(@output))
      @directory = File.join(File.dirname(@output), ".garnet-build-#{Random::Secure.hex(8)}")
      Dir.mkdir(@directory)
      args = ["--project", @project.root, "--target", @profile.target]
      args = if @profile.bundle
               ["bundle"] + args + ["-o", @output, "--force"]
             else
               ["build"] + args + ["-o", staged_output, "--timings"] + (@profile.release ? ["--release"] : [] of String)
             end
      begin
        @process = run(tool, args)
      rescue error
        FileUtils.rm_rf(@directory)
        raise error
      end
    end

    # Returns `nil` while the build is running, then whether it succeeded.
    def poll : Bool?
      if (process = @process) && process.terminated?
        wait
      else
        @success
      end
    end

    # Waits for the build and returns whether it succeeded.
    def wait : Bool
      return @success == true unless process = @process
      @process = nil
      @success = false
      if process.wait.success?
        unless @profile.bundle
          File.rename(staged_output, output)
          BuildJob.publish_runtime(@directory, File.dirname(output))
        end
        @success = true
      end
      @success == true
    end

    # Starts the built player on scene *scene_id* with the authored JSON
    # *authored_scene*, which may include unsaved edits.
    def launch(scene_id : String, authored_scene : String) : Nil
      raise IO::Error.new("A successful build is required before Play") unless @success
      raise IO::Error.new("Play requires a development or release executable profile") if @profile.packaged?
      raise IO::Error.new("This player has already started") if @player
      snapshot = File.join(@directory, "play.scene.json")
      File.write(snapshot, authored_scene)
      env = {
        "GARNET_PROJECT"      => @project.root,
        "GARNET_SCENE"        => scene_id,
        "GARNET_SCENE_SOURCE" => snapshot,
      }
      @player = run(output, [] of String, env: env)
    end

    # The running player's process id, or `nil`.
    def player_pid : Int64?
      @player.try { |player| player.pid.to_i64 unless player.terminated? }
    end

    def player_running? : Bool
      !!@player.try { |player| !player.terminated? }
    end

    # Returns the exit status once the player has exited, otherwise `nil`.
    def player_status : Process::Status?
      if (player = @player) && player.terminated?
        @player = nil
        player.wait
      end
    end

    # Returns the tail of the build and player output.
    def log : String
      return "" unless File.file?(log_path)
      File.open(log_path) do |file|
        file.seek({0_i64, file.size - 12_288_i64}.max)
        file.gets_to_end.scrub
      end
    end

    # Stops the build and player and removes the staging directory.
    def close : Nil
      [@process, @player].compact.each do |process|
        begin
          process.terminate(graceful: false) unless process.terminated?
        rescue error : RuntimeError
          raise error unless process.terminated?
        ensure
          process.wait
        end
      end
      @process = @player = nil
    ensure
      FileUtils.rm_rf(@directory)
    end

    private def staged_output : String
      File.join(@directory, File.basename(output))
    end

    private def log_path : String
      File.join(@directory, "job.log")
    end

    private def run(executable : String, args : Array(String), *, env : Hash(String, String)? = nil) : Process
      File.open(log_path, "a") do |log|
        Process.new(executable, args, chdir: @project.root, output: log, error: log, env: env)
      end
    end
  end
end
