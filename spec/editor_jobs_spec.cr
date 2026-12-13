require "spec"
require "../src/garnet-scene-data/editor/jobs"

module EditorJobsSpec
  # Polls *runner* until *condition* holds, failing after a few seconds.
  def self.until(runner : Garnet::Editor::JobRunner, &condition : -> Bool) : Nil
    deadline = Time.instant + 5.seconds
    until condition.call
      raise "Timed out waiting for the job runner" if Time.instant > deadline
      runner.poll
      sleep 1.millisecond
    end
  end
end

describe "Garnet::Editor.owner_thread" do
  it "runs the block and retires the thread's release queue as it exits" do
    released = Atomic(Int32).new(0)
    worker = nil.as(Thread?)
    thread = Garnet::Editor.owner_thread("spec-owner") do
      worker = Thread.current
      Garnet::ReleaseQueue.current.enqueue { released.add(1); nil }
    end
    thread.join
    released.get.should eq(1)
    Garnet::ReleaseQueue.for(worker.should_not be_nil).retired?.should be_true
  end

  it "retires the thread when the block raises" do
    worker = nil.as(Thread?)
    thread = Garnet::Editor.owner_thread("spec-owner-raises") do
      worker = Thread.current
      raise "boom"
    end
    expect_raises(Exception, "boom") { thread.join }
    Garnet::ReleaseQueue.for(worker.should_not be_nil).retired?.should be_true
  end
end

describe Garnet::Editor::JobRunner do
  it "retires a job thread's release queue once the job ends" do
    runner = Garnet::Editor::JobRunner.new(pool: Garnet::Jobs.new(0))
    worker = nil.as(Thread?)
    runner.submit("Own", category: "bake") do |_progress|
      worker = Thread.current
      Garnet::ReleaseQueue.current.enqueue { nil }
      1
    end
    runner.wait.should be_true
    runner.close
    thread = worker.should_not be_nil
    thread.should_not be(Thread.current)
    Garnet::ReleaseQueue.for(thread).retired?.should be_true
  end

  it "runs work off the editor thread and delivers its result on poll" do
    runner = Garnet::Editor::JobRunner.new
    caller = Thread.current
    worker = nil.as(Thread?)
    delivered = [] of Int32
    finished = [] of Garnet::Editor::Job::State
    job = runner.submit("Sum", category: "bake") do |progress|
      worker = Thread.current
      progress.report(0.5, "halfway")
      21 * 2
    end
    job.on_success { |value| delivered << value }.on_finish { |done| finished << done.state }
    job.state.queued?.should be_true
    runner.active?.should be_true

    runner.wait.should be_true
    job.state.succeeded?.should be_true
    job.result.should eq(42)
    job.fraction.should eq(1.0)
    job.message.should eq("halfway")
    delivered.should eq([42])
    finished.should eq([Garnet::Editor::Job::State::Succeeded])
    worker.should_not be_nil
    worker.should_not be(caller)
    json = JSON.parse(job.to_json)
    {json["title"], json["category"], json["state"], json["progress"]}.should eq({"Sum", "bake", "succeeded", 1.0})
    json["elapsed_ms"].as_f.should be >= 0.0
    runner.close
  end

  it "reports failures with structured errors" do
    runner = Garnet::Editor::JobRunner.new
    errors = [] of String
    job = runner.submit("Validate") { |progress| progress.cancelled? ? 0 : raise Garnet::SceneData::Error.new("bad row", code: "unknown_row", path: "rows.x") }
    job.on_failure { |error| errors << error.message.to_s }
    runner.wait
    job.state.failed?.should be_true
    job.result.should be_nil
    errors.should eq(["bad row"])
    error = JSON.parse(job.to_json)["error"]
    {error["code"], error["path"]}.should eq({"unknown_row", "rows.x"})

    plain = runner.submit("Crash") { |progress| progress.cancelled? ? 0 : raise "boom" }
    runner.wait
    JSON.parse(plain.to_json)["error"].should eq(JSON.parse(%({"code":"error","message":"boom"})))
    runner.close
  end

  it "runs at most max_running at once, cancels queued and running jobs, and reports progress" do
    runner = Garnet::Editor::JobRunner.new(max_running: 1)
    first = runner.submit("Long") do |progress|
      progress.report(0.25, "waiting")
      until progress.cancelled?
        sleep 1.millisecond
      end
      progress.check!
      :never
    end
    second = runner.submit("Queued") { :ran }
    runner.poll
    first.state.running?.should be_true
    second.state.queued?.should be_true
    EditorJobsSpec.until(runner) { first.message == "waiting" }
    first.fraction.should eq(0.25)

    runner.cancel(second.id).should be_true
    runner.poll
    second.state.cancelled?.should be_true
    first.state.running?.should be_true

    succeeded = [] of Symbol
    first.on_success { |value| succeeded << value }
    runner.cancel(first.id).should be_true
    JSON.parse(first.to_json)["cancel_requested"].as_bool.should be_true
    EditorJobsSpec.until(runner) { first.finished? }
    first.state.cancelled?.should be_true
    succeeded.should be_empty
    runner.cancel(first.id).should be_false
    runner.active?.should be_false

    runner.clear_finished
    runner.jobs.should be_empty
    runner.close
  end

  it "keeps a bounded list of finished jobs and refuses work once closed" do
    runner = Garnet::Editor::JobRunner.new(max_running: 4)
    (Garnet::Editor::JobRunner::RECENT + 5).times { |index| runner.submit("Job #{index}") { index } }
    runner.wait.should be_true
    runner.jobs.size.should eq(Garnet::Editor::JobRunner::RECENT)
    runner.jobs.first.title.should eq("Job 5")
    expect_raises(KeyError) { runner[999_u64] }

    revision = runner.revision
    runner.submit("Late") { 1 }
    runner.revision.should be > revision
    runner.close
    runner.jobs.last.state.cancelled?.should be_true
    expect_raises(ArgumentError, /closed/) { runner.submit("After") { 1 } }
    expect_raises(ArgumentError, /at least one/) { Garnet::Editor::JobRunner.new(max_running: 0) }
  end

  it "reports errors raised by callbacks and still finishes the job" do
    reported = [] of String
    runner = Garnet::Editor::JobRunner.new(on_error: ->(error : Exception) { reported << error.message.to_s; nil })
    job = runner.submit("Apply") { 1 }
    job.on_success { |_value| raise "apply failed" }
    runner.wait
    job.state.succeeded?.should be_true
    reported.should eq(["apply failed"])
    runner.close
  end
end
