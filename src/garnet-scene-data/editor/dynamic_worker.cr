require "json"

module Garnet::Editor
  # Both single-threaded CLI entry points require the same output adapter.
  module DynamicWorkerBinary
    private def self.current?(target : String, source : String) : Bool
      return false unless File.file?(target)
      built = File.info(target).modification_time
      return false if File.info(source).modification_time > built
      shared = File.join(File.dirname(source), "worker_output.cr")
      !File.file?(shared) || File.info(shared).modification_time <= built
    end

    def self.build(source : String, target : String, description : String, release : Bool, &on_log : Bool, String ->) : String?
      return target if current?(target, source)
      on_log.call(false, "Building dynamic #{description}...")
      dir = File.dirname(target)
      Dir.mkdir_p(dir)
      staging = File.tempname("garnet-worker", ".tmp#{File.extname(target)}", dir: dir)
      log = "#{staging}.log"
      args = ["build", source, "-o", staging, "--no-debug"]
      args << "--release" if release

      # MSVC can leave background helpers holding inherited pipe handles.
      # A file lets us finish as soon as the compiler exits.
      status = File.open(log, "w") do |file|
        Process.run("crystal", args, output: Process::Redirect::Close, error: file)
      end
      if status.success? && File.file?(staging)
        File.rename(staging, target)
        on_log.call(false, "Dynamic #{description} built")
        return target
      end
      diagnostics = File.read(log)
      first_error = diagnostics.lines.find(&.includes?("Error:")) || diagnostics.strip
      on_log.call(true, "Failed to build dynamic #{description}: #{first_error}")
      nil
    ensure
      File.delete?(staging) if staging
      begin
        File.delete?(log) if log
      rescue File::Error
        # A compiler helper can still own the log on Windows.
      end
    end
  end

  # Keep process creation, pipe I/O and reaping in one long-lived fiber.
  # Windows binds asynchronous pipes to the creating context's completion
  # port. The isolated thread warming a standby exits before its first RPC.
  class DynamicWorker
    getter process : Process
    getter boot_ms : Float64

    @requests = Channel(String).new
    @replies = Channel(String).new
    @stopped = Channel(Nil).new

    private def initialize(@process : Process, @boot_ms : Float64)
    end

    def self.start(executable : String, crystal_path : String) : DynamicWorker
      startup = Channel(DynamicWorker | Exception).new(1)
      spawn(name: File.basename(executable)) do
        child = Process.new(executable,
          env: {"CRYSTAL_PATH" => crystal_path},
          input: Process::Redirect::Pipe, output: Process::Redirect::Pipe,
          error: Process::Redirect::Close)
        greeting = child.output.gets
        message = greeting.try { |line| JSON.parse(line).as_h? }
        unless message && message["event"]?.try(&.as_s?) == "ready"
          raise IO::Error.new("#{executable} did not send a ready event")
        end
        worker = new(child, message["boot_ms"]?.try(&.as_f?) || 0.0)
        startup.send(worker)
        worker.serve
      rescue error
        if worker
          raise error unless error.is_a?(IO::Error)
        else
          startup_error = error
        end
      ensure
        stop(child) if child
        worker.try &.finish
        startup.send(startup_error) if startup_error
      end
      result = startup.receive
      raise result if result.is_a?(Exception)
      result
    end

    def alive? : Bool
      !@requests.closed? && !@process.terminated?
    end

    # The unbuffered rendezvous accepts the next request only after the
    # previous caller has received its reply.
    def rpc_raw(line_json : String) : JSON::Any?
      return unless alive?
      @requests.send(line_json)
      @replies.receive?.try { |line| JSON.parse(line) }
    rescue Channel::ClosedError | JSON::ParseException
      nil
    end

    def rpc(payload : Hash(String, JSON::Any)) : JSON::Any?
      rpc_raw(payload.to_json)
    end

    def close : Nil
      @requests.close
      @stopped.receive?
    end

    protected def serve : Nil
      while line = @requests.receive?
        @process.input.puts(line)
        @process.input.flush
        reply = @process.output.gets
        break unless reply
        @replies.send(reply)
      end
    end

    protected def finish : Nil
      @requests.close
      @replies.close
      @stopped.close
    end

    private def self.stop(child : Process) : Nil
      begin
        unless child.terminated?
          child.input.puts(%({"cmd":"quit"}))
          child.input.flush
        end
      rescue IO::Error
      end
      child.close
      child.terminate(graceful: false) unless child.terminated?
    rescue RuntimeError | IO::Error
    ensure
      child.wait rescue nil
    end
  end
end
