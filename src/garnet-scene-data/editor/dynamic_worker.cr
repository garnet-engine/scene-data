require "json"

module Garnet::Editor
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
