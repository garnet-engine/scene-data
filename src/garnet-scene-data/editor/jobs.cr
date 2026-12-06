require "json"
require "garnet-jobs"
require "../../garnet-scene-data"

module Garnet::Editor
  # Starts an isolated execution context thread named *name* (`Garnet::OwnerThread`)
  # that runs the block on a dedicated OS thread and retires its
  # `Garnet::ReleaseQueue` on exit, so native resources created on it (and
  # released by GC finalizers later) don't leave a registry entry behind once
  # it exits. The editor's own threads (render, import, jobs) start this way.
  def self.owner_thread(name : String, &block : ->) : Garnet::OwnerThread
    Garnet::OwnerThread.new(name, &block)
  end

  # Raised inside a job's work by `JobProgress#check!` once the job is cancelled.
  class JobCancelled < Exception
    def initialize(message = "The job was cancelled")
      super(message)
    end
  end

  # What a running job's work reports through and checks: its progress
  # (0 to 1, with a message) and whether someone asked it to stop. Safe to
  # use from the job's thread while the editor reads it.
  class JobProgress
    @lock = Thread::Mutex.new
    @fraction = 0.0
    @message : String?
    @cancelled = Atomic(Bool).new(false)

    # Sets the progress, clamped to 0..1, and optionally the message.
    def report(fraction : Number, message : String? = nil) : Nil
      @lock.synchronize do
        @fraction = fraction.to_f64.clamp(0.0, 1.0)
        @message = message if message
      end
    end

    # Sets the message, keeping the progress.
    def message=(message : String?) : Nil
      @lock.synchronize { @message = message }
    end

    # The progress and message.
    def read : {Float64, String?}
      @lock.synchronize { {@fraction, @message} }
    end

    # Whether the job was asked to stop. Long work checks it between steps.
    def cancelled? : Bool
      @cancelled.get(:acquire)
    end

    # Raises `JobCancelled` if the job was asked to stop.
    def check! : Nil
      raise JobCancelled.new if cancelled?
    end

    protected def cancel : Nil
      @cancelled.set(true, :release)
    end
  end

  # A unit of long-running editor work: a bake, a simulation, a batch
  # import. Its work runs off the editor thread; its state is read on the
  # editor thread, and its result arrives there through `JobRunner#poll`.
  abstract class Job
    enum State
      Queued
      Running
      Succeeded
      Failed
      Cancelled

      def finished? : Bool
        succeeded? || failed? || cancelled?
      end
    end

    getter id : UInt64
    getter title : String
    # Groups jobs in lists, such as `"bake"` or `"import"`.
    getter category : String?
    getter progress = JobProgress.new
    getter queued_at : Time = Time.utc
    getter started_at : Time?
    getter finished_at : Time?
    @state = State::Queued
    @error : Exception?
    # Set by the worker once the work returned or raised.
    @done = Atomic(Bool).new(false)
    @delivered = false

    def initialize(@id : UInt64, @title : String, @category : String?)
    end

    # The state as of the last `JobRunner#poll`. A job only becomes
    # finished when the runner delivers it on the editor thread.
    def state : State
      @state
    end

    def finished? : Bool
      @state.finished?
    end

    # The exception a failed job raised.
    def error : Exception?
      @error if @state.failed?
    end

    # The progress (0 to 1) and message the work last reported. A
    # succeeded job reads 1.
    def fraction : Float64
      @state.succeeded? ? 1.0 : progress.read[0]
    end

    def message : String?
      progress.read[1]
    end

    # Asks the job to stop: a queued job never starts, and running work
    # sees `JobProgress#cancelled?`. Finished jobs ignore it.
    def cancel : Nil
      progress.cancel unless finished?
    end

    def cancel_requested? : Bool
      progress.cancelled?
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "id", @id
        json.field "title", @title
        json.field "category", @category
        json.field "state", @state.to_s.underscore
        json.field "progress", fraction.round(4)
        json.field "message", message
        json.field "cancel_requested", cancel_requested? unless finished?
        json.field "queued_at", @queued_at.to_rfc3339(fraction_digits: 3)
        @started_at.try { |time| json.field "started_at", time.to_rfc3339(fraction_digits: 3) }
        @finished_at.try { |time| json.field "finished_at", time.to_rfc3339(fraction_digits: 3) }
        if (start = @started_at) && (stop = @finished_at || Time.utc)
          json.field "elapsed_ms", (stop - start).total_milliseconds.round(1)
        end
        if failure = error
          json.field "error" do
            if failure.is_a?(SceneData::Error)
              failure.to_json(json)
            else
              json.object do
                json.field "code", "error"
                json.field "message", failure.message || failure.class.name
              end
            end
          end
        end
      end
    end

    # Runs the work on the worker thread.
    protected abstract def perform : Nil

    protected def run : Nil
      @started_at = Time.utc
      perform
    rescue error : JobCancelled
      @error = error
    rescue error
      @error = error
    ensure
      @finished_at = Time.utc
      @done.set(true, :release)
    end

    protected def done? : Bool
      @done.get(:acquire)
    end

    # Moves the job to its final state on the editor thread and runs its
    # callbacks there. Returns errors the callbacks raised.
    protected def deliver : Exception?
      return if @delivered
      @delivered = true
      @state = if @error.is_a?(JobCancelled) || (progress.cancelled? && @error)
                 State::Cancelled
               elsif @error
                 State::Failed
               else
                 State::Succeeded
               end
      callback_error = nil
      begin
        finished
      rescue error
        callback_error = error
      end
      callback_error
    end

    # A queued job that was cancelled before it started.
    protected def cancel_queued : Nil
      @error = JobCancelled.new
      @finished_at = Time.utc
      @done.set(true, :release)
    end

    protected def started : Nil
      @state = State::Running
    end

    protected abstract def finished : Nil
  end

  # A job whose work returns a `T`.
  class TypedJob(T) < Job
    @result : T?
    @on_success : Proc(T, Nil)?
    @on_failure : Proc(Exception, Nil)?
    @on_finish : Proc(Job, Nil)?

    def initialize(id : UInt64, title : String, category : String?, @work : Proc(JobProgress, T))
      super(id, title, category)
    end

    # What the work returned, once the job succeeded.
    def result : T?
      @result if state.succeeded?
    end

    # Runs on the editor thread with the result when the job succeeds.
    def on_success(&block : T -> _) : self
      @on_success = ->(value : T) { block.call(value); nil }
      self
    end

    # Runs on the editor thread with the error when the job fails (not
    # when it is cancelled).
    def on_failure(&block : Exception -> _) : self
      @on_failure = ->(error : Exception) { block.call(error); nil }
      self
    end

    # Runs on the editor thread when the job finishes in any state.
    def on_finish(&block : Job -> _) : self
      @on_finish = ->(job : Job) { block.call(job); nil }
      self
    end

    protected def perform : Nil
      @result = @work.call(progress)
    end

    protected def finished : Nil
      if state.succeeded?
        @on_success.try &.call(@result.as(T))
      elsif state.failed?
        @error.try { |error| @on_failure.try &.call(error) }
      end
    ensure
      @on_finish.try &.call(self)
    end
  end

  # Runs long editor work off the editor thread: bakes, simulations,
  # batch processing, imports. Modes and plugins reach it through
  # `Context#jobs`; the editor shows it in the status bar and the Jobs
  # popup, as commands (`jobs.*`) and as MCP tools (`list_jobs`, `get_job`,
  # `cancel_job`).
  #
  # ```
  # job = context.jobs.submit("Bake lightmap", category: "bake") do |progress|
  #   texels.each_with_index do |texel, index|
  #     progress.check!
  #     bake(texel)
  #     progress.report(index / texels.size, "#{index} of #{texels.size} texels")
  #   end
  #   result
  # end
  # job.on_success { |lightmap| apply(lightmap) }
  # ```
  #
  # The work must not touch the editor's documents or worlds: it gets its
  # inputs up front and hands back a result, which `on_success` applies on
  # the editor thread. Results are delivered by `#poll`, which the editor
  # calls every frame; nothing calls back from the worker.
  #
  # Work runs on a `Garnet::Jobs` pool of its own (so long jobs never hold
  # up `World#par_query` on the shared pool) when the build is
  # multithreaded, and otherwise on a thread per running job. At most
  # `#max_running` jobs run at once; the rest wait in order.
  class JobRunner
    # How many finished jobs `#jobs` keeps for the Jobs list.
    RECENT = 20

    getter max_running : Int32
    @jobs = [] of Job
    @threads = {} of UInt64 => Garnet::OwnerThread
    @futures = {} of UInt64 => Garnet::Jobs::Future(Nil)
    @pool : Garnet::Jobs?
    @owns_pool = false
    @next_id = 1_u64
    @closed = false
    # Bumped whenever a job is added, starts or finishes.
    getter revision = 0_u64

    # *pool* runs the work when it is parallel; by default the runner makes
    # one of *max_running* workers the first time it needs it.
    def initialize(*, @max_running : Int32 = 2, pool : Garnet::Jobs? = nil,
                   @on_error : Proc(Exception, Nil) = ->(_error : Exception) { })
      raise ArgumentError.new("A job runner needs at least one running job, got #{@max_running}") if @max_running < 1
      @pool = pool
    end

    # Queues *work* and returns its job. It starts on the next `#poll`
    # with room under `#max_running`.
    def submit(title : String, *, category : String? = nil, &work : JobProgress -> T) : TypedJob(T) forall T
      raise ArgumentError.new("The job runner is closed") if @closed
      raise ArgumentError.new("A job needs a title") if title.empty?
      job = TypedJob(T).new(@next_id, title, category, work)
      @next_id += 1
      @jobs << job
      @revision += 1
      job
    end

    # Running and queued jobs, then the most recent finished ones, in submission order.
    def jobs : Array(Job)
      @jobs.dup
    end

    def [](id : UInt64) : Job
      self[id]? || raise KeyError.new("No job #{id}")
    end

    def []?(id : UInt64) : Job?
      @jobs.find(&.id.==(id))
    end

    def running : Array(Job)
      @jobs.select(&.state.running?)
    end

    def queued : Array(Job)
      @jobs.select(&.state.queued?)
    end

    # Whether any job is queued or running.
    def active? : Bool
      @jobs.any? { |job| !job.finished? }
    end

    # Cancels job *id*. Returns false if it was already finished.
    def cancel(id : UInt64) : Bool
      job = self[id]
      return false if job.finished?
      job.cancel
      @revision += 1
      true
    end

    # Cancels every unfinished job.
    def cancel_all : Int32
      @jobs.count do |job|
        next false if job.finished?
        job.cancel
        true
      end.tap { |count| @revision += 1 if count > 0 }
    end

    # Forgets finished jobs.
    def clear_finished : Nil
      before = @jobs.size
      @jobs.reject!(&.finished?)
      @revision += 1 if @jobs.size != before
    end

    # Delivers finished jobs (state, callbacks) and starts queued ones.
    # Call on the editor thread, every frame. Returns the jobs that
    # finished in this call.
    def poll : Array(Job)
      finished = [] of Job
      @jobs.each do |job|
        next if job.finished?
        if job.state.queued? && job.cancel_requested?
          job.cancel_queued
        end
        next unless job.done?
        release(job)
        job.deliver.try { |error| @on_error.call(error) }
        finished << job
      end
      start_queued
      trim
      @revision += 1 unless finished.empty?
      finished
    end

    # Polls until no job is active or *timeout* passes. Returns whether
    # every job finished. For headless tools and specs; the editor polls
    # once per frame instead.
    def wait(timeout : Time::Span = 1.minute) : Bool
      deadline = Time.instant + timeout
      loop do
        poll
        return true unless active?
        return false if Time.instant > deadline
        sleep 1.millisecond
      end
    end

    # Cancels every job, waits for running work to stop and delivers it,
    # and closes the pool the runner made.
    def close : Nil
      return if @closed
      @closed = true
      cancel_all
      @futures.each_value(&.join)
      @threads.each_value(&.join)
      @futures.clear
      @threads.clear
      @jobs.each do |job|
        next if job.finished?
        job.cancel_queued if job.state.queued?
        job.deliver.try { |error| @on_error.call(error) }
      end
      @pool.try(&.close) if @owns_pool
    end

    private def start_queued : Nil
      slots = @max_running - @jobs.count(&.state.running?)
      @jobs.each do |job|
        break if slots <= 0
        next if !job.state.queued? || job.cancel_requested?
        break unless start(job)
        slots -= 1
      end
    end

    private def start(job : Job) : Bool
      pool = self.pool
      if pool && pool.parallel?
        future = pool.try_submit { job.run; nil } || return false
        @futures[job.id] = future
      else
        @threads[job.id] = Editor.owner_thread("garnet-editor-job-#{job.id}") { job.run }
      end
      job.started
      @revision += 1
      true
    end

    private def pool : Garnet::Jobs?
      @pool ||= begin
        if Garnet::Jobs.parallel_available?
          @owns_pool = true
          Garnet::Jobs.new(@max_running, capacity: 64, name: "garnet.editor.jobs")
        end
      end
    end

    private def release(job : Job) : Nil
      @threads.delete(job.id).try(&.join)
      @futures.delete(job.id).try(&.join)
    end

    private def trim : Nil
      finished = @jobs.select(&.finished?)
      return if finished.size <= RECENT
      drop = finished.first(finished.size - RECENT).map(&.id).to_set
      @jobs.reject! { |job| drop.includes?(job.id) }
    end
  end
end
