require "./workspace"

# Background jobs in the editor (see `Editor::JobRunner`): polling them
# every frame, the status-bar item, the Jobs popup, the `jobs.*` commands
# and the MCP tools. Everything here is read from the runner when it
# changes (`JobRunner#revision`, each job's progress), never pushed.
class Garnet::Editor::Workspace
  # The width and height of the Jobs popup.
  JOBS_POPUP_SIZE = {380_f32, 300_f32}
  # The id of the status-bar item that shows jobs and opens the Jobs popup.
  JOBS_STATUS = "editor.jobs"

  @job_runner : E::JobRunner?
  @jobs_popup : Entity?
  @jobs_popup_list : Entity?
  @jobs_popup_shown = false
  @jobs_popup_seen : UInt64?

  # The editor's background job runner, also `Context#jobs`.
  def job_runner : E::JobRunner
    @job_runner ||= E::JobRunner.new(on_error: ->(error : Exception) { report(error); nil })
  end

  # Delivers finished jobs and starts queued ones; called every frame.
  protected def poll_background_jobs : Nil
    @mode_context.try(&.releases?).try(&.poll)
    job_runner.poll.each do |job|
      case job.state
      when .succeeded? then log("Finished #{job.title}") unless routine_job?(job)
      when .cancelled? then log("Cancelled #{job.title}") unless routine_job?(job)
      when .failed?
        error = job.error
        @log.error { "#{job.title} failed: #{error.try(&.message) || "unknown error"}" }
      end
    end
    refresh_jobs_popup
  end

  # Whether *job* is routine upkeep, such as making an asset thumbnail,
  # that the status bar and console leave out (a failure is still logged).
  def routine_job?(job : E::Job) : Bool
    job.category == E::ThumbnailCache::CATEGORY
  end

  # The status-bar text for jobs: the first running job's title and
  # progress and how many more wait, or nil when none is active. Routine
  # jobs (`#routine_job?`) don't count.
  def jobs_status : String?
    active = job_runner.jobs.reject { |job| job.finished? || routine_job?(job) }
    first = active.find(&.state.running?) || active.first? || return
    text = "#{first.title} #{(first.fraction * 100).round.to_i}%"
    text += " · #{first.message}" if first.message
    others = active.size - 1
    others > 0 ? "#{text} (+#{others} job#{others == 1 ? "" : "s"})" : text
  end

  # Whether the Jobs popup is open.
  def jobs_popup_open? : Bool
    @jobs_popup_shown
  end

  # Opens or closes the Jobs popup, which lists running, queued and recent jobs.
  def toggle_jobs_popup(shown : Bool = !@jobs_popup_shown) : Nil
    @jobs_popup_shown = shown
    popup = @jobs_popup || build_jobs_popup
    popup << popup[U::Style].with_display(shown)
    @jobs_popup_seen = nil
    refresh_jobs_popup
  end

  private def build_jobs_popup : Entity
    width, height = JOBS_POPUP_SIZE
    popup = U::Widgets.popover(@status_bar, width, height, side: U::AnchorSide::Top, align: U::AnchorAlign::End)
    popup << U::BoxStyle.new(fill: :surface, radius: 6_f32, border: U::Border.new(1_f32, :border))
    popup << U::Semantics.new(:dialog, "Jobs", test_id: "jobs-popup")
    popup << U::Dismissible.new { @jobs_popup_shown = false; popup << popup[U::Style].with_display(false); nil }
    entries = list
    popup << entries
    view.entity << popup
    @jobs_popup_list = entries
    @jobs_popup = popup
  end

  # Rebuilds the popup's rows when a job changed while it is open.
  private def refresh_jobs_popup : Nil
    return unless @jobs_popup_shown
    entries = @jobs_popup_list || return
    runner = job_runner
    seen = {runner.revision, runner.jobs.map { |job| {job.id, (job.fraction * 100).round.to_i, job.message, job.cancel_requested?} }}.hash
    return if seen == @jobs_popup_seen
    @jobs_popup_seen = seen
    entries.children.to_a.each &.kill!
    header = inline
    header << label("Jobs", size: 14_f32)
    header << spacer
    header << button("Clear Finished", variant: :quiet, test_id: "jobs-clear") { runner.clear_finished }
    entries << header
    entries << label("No jobs yet", muted: true, size: 12_f32) if runner.jobs.empty?
    runner.jobs.reverse_each do |job|
      row = inline
      row << Garnet::Name.new("job:#{job.id}")
      row << label(job.title, size: 12_f32)
      row << label(job_line(job), muted: true, size: 11_f32)
      row << spacer
      unless job.finished?
        id = job.id
        row << button("Cancel", variant: :quiet, enabled: !job.cancel_requested?, test_id: "job-cancel:#{id}") { runner.cancel(id) }
      end
      entries << row
    end
  end

  private def job_line(job : E::Job) : String
    case job.state
    when .running?   then "#{(job.fraction * 100).round.to_i}%#{job.message.try { |text| " · #{text}" }}"
    when .queued?    then "Waiting"
    when .succeeded? then "Done"
    when .cancelled? then "Cancelled"
    else                  "Failed: #{job.error.try(&.message)}"
    end
  end

  protected def register_job_commands : Nil
    runner = job_runner
    @commands.register("jobs.show", "Show Jobs", category: "View") { toggle_jobs_popup }
    @commands.register("jobs.cancel_all", "Cancel All Jobs", category: "Jobs", enabled: -> { runner.active? }) do
      count = runner.cancel_all
      log("Cancelling #{count} job#{count == 1 ? "" : "s"}")
    end
    @commands.register("jobs.clear_finished", "Clear Finished Jobs", category: "Jobs") { runner.clear_finished }
  end

  private def job_tools : Array(MCP::Tool)
    id = {"id" => {"type" => "integer", "description" => "A job id from list_jobs"}}
    [
      tool("list_jobs", "Background jobs (bakes, simulations, batch work, imports): running and queued ones, then recent finished ones, " \
                        "with state, progress (0 to 1), message, timing and any structured error.",
        {"active" => {"type" => "boolean", "description" => "Only queued and running jobs"}}) do |args, reply|
        jobs = job_runner.jobs
        jobs = jobs.reject(&.finished?) if args["active"]?.try(&.as_bool?)
        reply.call(MCP::Reply.json(JSON::Any.new({"jobs" => JSON.parse(jobs.to_json), "active" => JSON::Any.new(job_runner.active?)})))
      end,
      tool("get_job", "One background job's state, progress, message, timing and any error.", id, ["id"]) do |args, reply|
        reply.call(MCP::Reply.json(JSON.parse(job_runner[args["id"].as_i64.to_u64].to_json)))
      end,
      tool("cancel_job", "Asks a background job to stop: a queued job never starts; running work stops at its next check. " \
                         "Poll get_job until its state is cancelled.", id, ["id"]) do |args, reply|
        job_id = args["id"].as_i64.to_u64
        job_runner.cancel(job_id)
        log("An agent cancelled job #{job_id}")
        reply.call(MCP::Reply.json(JSON.parse(job_runner[job_id].to_json)))
      end,
    ]
  end
end
