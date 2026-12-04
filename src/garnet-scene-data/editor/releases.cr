require "garnet-cli/profile_build"
require "./build"
require "./jobs"
require "./session"

module Garnet::Editor
  # The editor's side of saved build profiles (`CLI::BuildProfile`): it
  # creates and deletes them, opens them as undoable documents
  # (`ProjectSession#build_profile`), checks their prerequisites, builds and
  # runs them as background jobs (`Context#jobs`, with progress, live logs
  # and cancellation) and reads the build history and reports
  # (`CLI::BuildRecord`).
  #
  # Builds and runs are the `garnet` CLI's own commands, run as child
  # processes (`garnet build --profile ID`, `garnet run --build BUILD`,
  # `garnet run --profile ID --profiling`), so a profile builds the same way
  # from the editor, the command line and CI. A build saves the profile's
  # unsaved edits first. The Release mode, its palette commands and the MCP
  # tools all go through this service.
  class Releases
    # A build, run or check this service started. Its `garnet` process is
    # started and reaped on the editor thread (`Releases#poll`); the job
    # only watches it, since a job thread can't wait for a child process.
    class Run
      # `build`, `validate`, `run`, `profile` (Run with profiling) or
      # `check`.
      getter kind : String
      getter profile : String
      # The history id of the build it made or runs ("" for a check).
      getter build : String
      # Run with profiling: where the session is recorded.
      getter session : String?
      # The file the `garnet` process's output goes to.
      getter output : String
      @job : Job?
      @process : Process?
      @status : Process::Status?
      @lock = Thread::Mutex.new

      def initialize(@kind, @profile, @build, @output, @session = nil)
      end

      def job : Job
        @job || raise "The run has no job yet"
      end

      protected def job=(@job : Job) : Job
      end

      # The process's exit status, once it was reaped.
      def status : Process::Status?
        @lock.synchronize { @status }
      end

      protected def process=(process : Process) : Nil
        @lock.synchronize { @process = process }
      end

      # Collects the exit status when the process exited (editor thread),
      # or with *block* waits for it. Returns whether it collected it now.
      protected def reap(block : Bool = false) : Bool
        process = @lock.synchronize { @process } || return false
        return false unless block || process.terminated?
        status = process.wait
        @lock.synchronize do
          @status = status
          @process = nil
        end
        true
      end

      # Stops the process (the build, or the player it runs).
      protected def stop : Nil
        @lock.synchronize do
          process = @process || return
          process.terminate(graceful: false) unless process.terminated?
        rescue RuntimeError
        end
      end
    end

    getter session : ProjectSession
    getter jobs : JobRunner
    # The `garnet` command builds run with (see `BuildJob.tool`).
    getter tool : String
    # Advances whenever profiles, runs or the history change.
    getter revision = 0_u64
    @runs = [] of Run
    @history_seen : Tuple(Int64, Int32)?
    @history : Array(CLI::BuildReport)?

    def initialize(@session : ProjectSession, @jobs : JobRunner, *, tool : String? = nil)
      @tool = tool || BuildJob.tool(@session.project)
    end

    def project : CLI::Project
      @session.project.definition
    end

    # The ids of the saved profiles.
    def profile_ids : Array(String)
      CLI::BuildProfile.ids(project)
    end

    # The document reference of profile *id*.
    def reference(id : String) : String
      CLI::BuildProfile.reference(id)
    end

    # Opens profile *id* for editing.
    def document(id : String) : BuildProfileFile
      @session.build_profile(reference(id))
    end

    # Profile *id* as it stands, unsaved edits included; nil when invalid.
    def profile?(id : String) : CLI::BuildProfile?
      document(id).document.profile
    rescue CLI::ProfileError | SceneData::Error
      nil
    end

    # Creates profile *id* for *target* (the default target when nil) and
    # returns its document reference.
    def create(id : String, target : String? = nil, label : String? = nil) : String
      CLI::BuildProfile.create(project, id, target, label)
      changed
      reference(id)
    end

    # Copies profile *id* as *copy*, with *label*.
    def duplicate(id : String, copy : String, label : String? = nil) : String
      source = document(id).document.tree.as_h.dup
      source["label"] = JSON::Any.new(label || copy)
      raise CLI::Error.new("Build profile #{copy} already exists") if File.exists?(CLI::BuildProfile.path(project, copy))
      CLI::BuildProfile.parse(JSON::Any.new(source), copy, project)
      path = CLI::BuildProfile.path(project, copy)
      File.write(path, JSON::Any.new(source).to_pretty_json + "\n")
      changed
      reference(copy)
    end

    # Deletes profile *id*'s file (its builds stay in the history).
    def delete(id : String) : Nil
      File.delete?(CLI::BuildProfile.path(project, id))
      @session.forget_build_profile(reference(id))
      changed
    end

    # Checks profile *id*'s prerequisites (`garnet release check`) on a
    # job; the job's result is the checks.
    def check(id : String) : TypedJob(Array(CLI::Prerequisites::Check))
      profile?(id) || raise CLI::Error.new("Build profile #{id} is invalid; fix it before checking it")
      save_profile(id)
      file = File.join(project.dir, ".garnet", "release", "checks", "#{id}.json")
      run = Run.new("check", id, "", file)
      job = @jobs.submit("Check #{label(id)}", category: "release") do |progress|
        watch(run, progress)
        text = File.read(run.output).scrub
        begin
          Array(CLI::Prerequisites::Check).from_json(JSON.parse(text.lines.reverse!.find(&.starts_with?('{')) || "{}")["checks"].to_json)
        rescue JSON::Error | KeyError | TypeCastError
          raise CLI::Error.new(text.lines.reverse!.find(&.presence).try(&.strip) || "The check failed")
        end
      end
      launch(run, job, ["release", "check", id, "--project", project.dir, "--json"])
      job
    end

    # Builds profile *id* (a validation build with *validate*, a profiling
    # build with *profiling*) on a job, after saving its unsaved edits.
    def build(id : String, *, validate : Bool = false, profiling : Bool = false) : Run
      save_profile(id)
      build_id = CLI::BuildRecord.new_id(id)
      arguments = ["build", "--project", project.dir, "--profile", id, "--build-id", build_id, "--json"]
      arguments << "--validate" if validate
      arguments << "--profiling" if profiling
      start(validate ? "validate" : "build", id, build_id, arguments, "#{validate ? "Validate" : "Build"} #{label(id)}")
    end

    # Runs recorded build *build_id* on a job until the player exits.
    def run(build_id : String) : Run
      report = CLI::BuildRecord.report(project, build_id)
      raise CLI::Error.new("Build #{build_id} was a validation build, which makes no output") if report.validation?
      raise CLI::Error.new("Build #{build_id} #{report.status}; only a successful build runs") unless report.succeeded?
      start("run", report.profile, build_id, ["run", "--project", project.dir, "--build", build_id], "Run #{report.label}")
    end

    # Builds profile *id* with profiling, runs it and records a profiling
    # session until the player exits; the run's `session` names the file.
    def run_with_profiling(id : String) : Run
      save_profile(id)
      build_id = CLI::BuildRecord.new_id(id)
      session = File.join(project.dir, ".garnet", "profiles", "#{id}-#{Time.local.to_s("%Y%m%d-%H%M%S")}.gprof")
      arguments = ["run", "--project", project.dir, "--profile", id, "--profiling", "--session", session, "--build-id", build_id]
      start("profile", id, build_id, arguments, "Run #{label(id)} with profiling", session)
    end

    # Runs this service started, newest last.
    def runs : Array(Run)
      @runs.dup
    end

    # The unfinished run of profile *id*, if any.
    def active(id : String) : Run?
      @runs.reverse.find { |item| item.profile == id && !item.job.finished? }
    end

    # Stops a run: cancels its job and stops its process.
    def cancel(run : Run) : Nil
      run.job.cancel
      run.stop
      changed
    end

    # The recorded builds, newest first (of profile *id* when given).
    def history(id : String? = nil) : Array(CLI::BuildReport)
      reports = history_reports
      id ? reports.select(&.profile.==(id)) : reports
    end

    # The report of build *build_id*, nil while it has none.
    def report?(build_id : String) : CLI::BuildReport?
      CLI::BuildRecord.report?(project, build_id)
    end

    # The tail of build *build_id*'s log (its last *bytes*).
    def log(build_id : String, bytes : Int32 = 16_384) : String
      return "" unless CLI::BuildRecord.valid_id?(build_id)
      file = File.join(CLI::BuildRecord.path(project, build_id), CLI::BuildRecord::LOG)
      return "" unless File.file?(file)
      File.open(file) do |io|
        io.seek({0_i64, io.size - bytes}.max)
        io.gets_to_end.scrub
      end
    end

    # The size of build *build_id*'s log, which grows while it runs.
    def log_size(build_id : String) : Int64
      return 0_i64 unless CLI::BuildRecord.valid_id?(build_id)
      file = File.join(CLI::BuildRecord.path(project, build_id), CLI::BuildRecord::LOG)
      File.file?(file) ? File.size(file).to_i64 : 0_i64
    end

    # Deletes build *build_id*'s record.
    def forget(build_id : String) : Nil
      CLI::BuildRecord.delete(project, build_id)
      changed
    end

    # What a run's player printed (runs and runs with profiling).
    def run_log(build_id : String) : String
      return "" unless CLI::BuildRecord.valid_id?(build_id)
      file = File.join(CLI::BuildRecord.path(project, build_id), RUN_LOG)
      File.file?(file) ? File.read(file).scrub : ""
    end

    # The file a run's player output goes to, in its build's record.
    RUN_LOG = "run.log"

    # How often the history is read again while something runs.
    REFRESH = 500.milliseconds

    # Reaps finished `garnet` processes and notices builds the history
    # gained or finished. Call every frame, on the editor thread.
    def poll : Nil
      @runs.each { |item| changed if item.reap }
      dir = CLI::BuildRecord.directory(project)
      seen = Dir.exists?(dir) ? {File.info(dir).modification_time.to_unix_ms, Dir.children(dir).size} : {0_i64, 0}
      now = Time.instant
      last = @refreshed
      running = @runs.any? { |item| !item.job.finished? } && (last.nil? || now - last >= REFRESH)
      return unless seen != @history_seen || running
      @history_seen = seen
      @refreshed = now
      @history = nil
      changed
    end

    @refreshed : Time::Instant?

    # Polls this service and the job runner until every run finished or
    # *timeout* passed; returns whether they finished. For headless tools
    # and specs; the editor polls once per frame instead.
    def wait(timeout : Time::Span = 1.minute) : Bool
      deadline = Time.instant + timeout
      loop do
        poll
        @jobs.poll
        return true if @runs.all?(&.job.finished?)
        return false if Time.instant > deadline
        sleep 5.milliseconds
      end
    end

    # Stops every unfinished run and waits for its process.
    def close : Nil
      @runs.each do |item|
        next if item.job.finished?
        cancel(item)
        item.reap(block: true)
      end
    end

    protected def changed : Nil
      @revision &+= 1
    end

    private def history_reports : Array(CLI::BuildReport)
      @history ||= CLI::BuildRecord.ids(project).compact_map { |build| CLI::BuildRecord.report?(project, build) }
    end

    private def label(id : String) : String
      profile?(id).try(&.label) || id
    end

    private def save_profile(id : String) : Nil
      file = @session.open_document?(reference(id))
      file.save if file && file.dirty?
      CLI::BuildProfile.load(project, id)
    end

    # Starts a job that runs the CLI with *arguments*, reporting the build
    # log's last line as progress; it stops the CLI when cancelled.
    private def start(kind : String, id : String, build_id : String, arguments : Array(String), title : String,
                      session : String? = nil) : Run
      definition = project
      record = CLI::BuildRecord.path(definition, build_id)
      run = Run.new(kind, id, build_id, File.join(record, kind.in?("run", "profile") ? RUN_LOG : CLI_LOG), session)
      job = @jobs.submit(title, category: "release") do |progress|
        watch(run, progress, File.join(record, CLI::BuildRecord::LOG)) { CLI::BuildRecord.cancel(definition, build_id) }
        report = CLI::BuildRecord.report?(definition, build_id)
        unless run.status.try(&.success?)
          problem = report.try(&.problems.first?)
          text = File.file?(run.output) ? File.read(run.output).scrub : ""
          raise CLI::Error.new(problem.try(&.message) || text.lines.reverse!.find(&.presence).try(&.strip) || "#{title} failed")
        end
        report
      end
      launch(run, job, arguments)
    end

    # Starts *run*'s process on the editor thread, its output going to
    # `run.output`.
    private def launch(run : Run, job : Job, arguments : Array(String)) : Run
      Dir.mkdir_p(File.dirname(run.output))
      File.open(run.output, "w") do |file|
        run.process = Process.new(@tool, arguments, chdir: project.dir, output: file, error: file)
      end
      run.job = job
      @runs << run
      @runs.shift if @runs.size > 50 && @runs.first.job.finished?
      job.on_finish { changed }
      changed
      run
    rescue error : IO::Error
      job.cancel
      raise CLI::Error.new("Could not start #{@tool}: #{error.message}")
    end

    # Waits (on the job's thread) until the editor thread reaped *run*'s
    # process, showing *log*'s last line as progress. When the job is
    # cancelled it stops the process, then calls *cancelled* and raises.
    private def watch(run : Run, progress : JobProgress, log : String? = nil, &cancelled : -> Nil) : Nil
      stopped = false
      until run.status
        if progress.cancelled? && !stopped
          run.stop
          stopped = true
        end
        if log && File.file?(log)
          progress.message = File.read(log).scrub.lines.reverse!.find(&.presence).try(&.strip)
        end
        watch_pause
      end
      return unless stopped || progress.cancelled?
      cancelled.call
      progress.check!
    end

    # Pauses the watch loop for 100 ms. In non-`-Dpreview_mt` builds, `JobRunner`
    # executes jobs on raw OS threads (`Editor.owner_thread`) that have no fiber
    # scheduler; calling fiber `sleep` there corrupts the global event loop and
    # crashes Windows IOCP (`Scheduler#validate_resumable`).
    private def watch_pause : Nil
      {% if flag?(:preview_mt) %}
        sleep 100.milliseconds
      {% elsif flag?(:win32) %}
        LibC.Sleep(100_u32)
      {% else %}
        req = LibC::Timespec.new(tv_sec: 0, tv_nsec: 100_000_000)
        LibC.nanosleep(pointerof(req), nil)
      {% end %}
    end

    private def watch(run : Run, progress : JobProgress) : Nil
      watch(run, progress) { }
    end

    # Where a build's `garnet build` output goes, in its record.
    CLI_LOG = "cli.log"
  end
end
