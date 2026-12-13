require "./releases"

# MCP tools for build profiles and builds (see `Editor::Releases`). Profiles
# themselves are documents: get_document and apply_document_operations edit
# `release/profiles/<id>.profile.json` with undo, like any other document.
class Garnet::Editor::Workspace
  private def releases : E::Releases
    mode_context.releases
  end

  private def release_tools : Array(MCP::Tool)
    profile = {"profile" => {"type" => "string", "description" => "A build profile id from list_build_profiles"}}
    build = {"build" => {"type" => "string", "description" => "A build id from list_builds"}}
    [
      tool("list_build_profiles", "Saved build profiles (release/profiles/<id>.profile.json): id, document id for get_document and " \
                                  "apply_document_operations, label, target, platform, whether it is valid, and its newest build.") do |_args, reply|
        reply.call(MCP::Reply.json(JSON::Any.new({"profiles" => JSON::Any.new(releases.profile_ids.map { |id| profile_json(id) })})))
      end,
      tool("create_build_profile", "Creates a build profile for a garnet.project.json target with every setting at its default.",
        {"profile" => {"type" => "string", "description" => "New profile id: lower-case letters, digits, - and _"},
         "target"  => {"type" => "string", "description" => "A garnet.project.json target (default: the default target)"},
         "label"   => {"type" => "string", "description" => "Name shown in the editor"}}, ["profile"]) do |args, reply|
        release_errors(reply) do
          id = args["profile"].as_s
          releases.create(id, args["target"]?.try(&.as_s?), args["label"]?.try(&.as_s?))
          log("An agent created build profile #{id}")
          reply.call(MCP::Reply.json(profile_json(id)))
        end
      end,
      tool("check_build_profile", "Checks what a profile needs on this machine (host OS, toolchains, SDKs, libraries, signing identities, " \
                                  "provisioning, entitlements, output folder). Each check has a code, ok, severity and a fix-it hint.",
        profile, ["profile"]) do |args, reply|
        release_errors(reply) do
          id = args["profile"].as_s
          job = releases.check(id)
          job.on_finish do
            if checks = job.result
              reply.call(MCP::Reply.json(JSON::Any.new({"profile" => JSON::Any.new(id), "ready" => JSON::Any.new(CLI::Prerequisites.ready?(checks)),
                                                        "checks" => JSON.parse(checks.to_json)})))
            else
              reply.call(MCP::Reply.failure(job.error.try(&.message) || "The check didn't finish"))
            end
          end
        end
      end,
      tool("build_profile", "Starts building a profile as a background job (garnet build --profile), saving its unsaved edits first. " \
                            "Returns the build id and job id at once; follow it with get_build or get_job.",
        profile.merge({"validate"  => {"type" => "boolean", "description" => "Check prerequisites and type-check only"},
                       "profiling" => {"type" => "boolean", "description" => "Build with the profile session recorder"}}), ["profile"]) do |args, reply|
        release_errors(reply) do
          run = releases.build(args["profile"].as_s, validate: args["validate"]?.try(&.as_bool?) || false,
            profiling: args["profiling"]?.try(&.as_bool?) || false)
          log("An agent started #{run.job.title}")
          reply.call(MCP::Reply.json(run_json(run)))
        end
      end,
      tool("run_build", "Runs a successful recorded build (desktop here, iOS simulator, Android over adb, web served) as a job.", build, ["build"]) do |args, reply|
        release_errors(reply) { reply.call(MCP::Reply.json(run_json(releases.run(args["build"].as_s)))) }
      end,
      tool("run_build_with_profiling", "Builds a profile with profiling, runs it, and when the player exits opens the recorded session " \
                                       "in the Profiler (see get_profile_summary).", profile, ["profile"]) do |args, reply|
        release_errors(reply) { reply.call(MCP::Reply.json(run_json(start_profiling(args["profile"].as_s)))) }
      end,
      tool("cancel_build", "Stops a running build or run started from the editor; the build is recorded as cancelled.", build, ["build"]) do |args, reply|
        found = releases.runs.reverse.find(&.build.==(args["build"].as_s))
        next reply.call(MCP::Reply.failure("No running build #{args["build"].as_s}")) unless found
        releases.cancel(found)
        reply.call(MCP::Reply.json(run_json(found)))
      end,
      tool("list_builds", "The build history, newest first: id, profile, status, duration, output, problem and warning counts and size.",
        profile.merge({"limit" => {"type" => "integer", "description" => "At most this many (default 20)"}})) do |args, reply|
        limit = args["limit"]?.try(&.as_i?) || 20
        reports = releases.history(args["profile"]?.try(&.as_s?)).first(limit)
        reply.call(MCP::Reply.json(JSON::Any.new({"builds" => JSON::Any.new(reports.map { |report| summary_json(report) })})))
      end,
      tool("get_build", "A build's report (status, source-linked problems, warnings, prerequisite checks, size breakdown by code and " \
                        "asset kind, timings, the CLI command) and the tail of its log.", build, ["build"]) do |args, reply|
        release_errors(reply) do
          id = args["build"].as_s
          result = {"build" => JSON::Any.new(id), "log" => JSON::Any.new(releases.log(id, 8192))}
          releases.report?(id).try { |report| result["report"] = JSON.parse(report.to_json) }
          run_log = releases.run_log(id)
          result["run_log"] = JSON::Any.new(CLI::Report.tail(run_log, 8192)) unless run_log.empty?
          reply.call(MCP::Reply.json(JSON::Any.new(result)))
        end
      end,
    ]
  end

  # Runs a profile with profiling and opens its session when the player exits.
  def start_profiling(id : String) : E::Releases::Run
    run = releases.run_with_profiling(id)
    run.job.on_finish do |job|
      session = run.session
      if job.state.succeeded? && session && File.file?(session)
        show_profile_session(session)
      elsif job.state.succeeded?
        log("#{id} wrote no profile session")
      end
    end
    run
  end

  private def release_errors(reply : Proc(MCP::Reply, Nil), &) : Nil
    yield
  rescue error : CLI::ProfileError
    reply.call(MCP::Reply.failure(error.message || "Invalid build profile", JSON.parse({"code" => "invalid_value", "problems" => error.problems}.to_json)))
  rescue error : CLI::Error | ArgumentError | IO::Error
    reply.call(MCP::Reply.failure(error.message || "The build request failed"))
  rescue error : SceneData::Error
    reply.call(MCP::Reply.failure(error.message || "The build request failed", JSON.parse(error.to_json)))
  end

  private def profile_json(id : String) : JSON::Any
    result = {"profile" => JSON::Any.new(id), "document" => JSON::Any.new(releases.reference(id))}
    if found = releases.profile?(id)
      result["label"] = JSON::Any.new(found.label)
      result["target"] = JSON::Any.new(found.target)
      result["platform"] = JSON::Any.new(found.platform(releases.project))
      result["valid"] = JSON::Any.new(true)
    else
      result["valid"] = JSON::Any.new(false)
    end
    releases.history(id).first?.try { |report| result["latest"] = summary_json(report) }
    JSON::Any.new(result)
  end

  private def run_json(run : E::Releases::Run) : JSON::Any
    JSON::Any.new({"kind" => JSON::Any.new(run.kind), "profile" => JSON::Any.new(run.profile), "build" => JSON::Any.new(run.build),
                   "job" => JSON.parse(run.job.to_json), "session" => JSON::Any.new(run.session)})
  end

  private def summary_json(report : CLI::BuildReport) : JSON::Any
    JSON::Any.new({
      "build" => JSON::Any.new(report.id), "profile" => JSON::Any.new(report.profile), "status" => JSON::Any.new(report.status),
      "validation" => JSON::Any.new(report.validation?), "started_at" => JSON::Any.new(report.started_at),
      "seconds" => JSON::Any.new(report.seconds), "output" => JSON::Any.new(report.output),
      "problems" => JSON::Any.new(report.problems.size.to_i64), "warnings" => JSON::Any.new(report.warnings.size.to_i64),
      "bytes" => JSON::Any.new(report.size.try(&.total) || 0_i64),
    })
  end
end
