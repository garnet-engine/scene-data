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

    # Returns the `garnet` command used for builds: `GARNET_CLI`, the
    # `scripts/garnet` of the checkout holding the project (or named by its
    # `garnet` field), or `garnet` on PATH.
    def self.tool(project : Project) : String
      if tool = ENV["GARNET_CLI"]?
        return tool
      end
      if checkout = project.definition.garnet
        script = File.join(project.root, checkout, "scripts", "garnet")
        return script if File.file?(script)
      end
      directory = project.root
      loop do
        script = File.join(directory, "scripts", "garnet")
        return script if File.file?(script) && File.file?(File.join(directory, "cli", "shard.yml"))
        parent = File.dirname(directory)
        break if parent == directory
        directory = parent
      end
      "garnet"
    end

    def initialize(@project : Project, @profile : BuildProfile, *, tool : String = BuildJob.tool(project))
      executable = @project.definition.executable
      @output = if @profile.bundle
                  @project.local_path(".garnet/bundles/#{executable}-#{@profile.target}.app")
                else
                  @project.local_path(".garnet/bin/#{executable}-#{@profile.id}")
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
        File.rename(staged_output, output) unless @profile.bundle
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
