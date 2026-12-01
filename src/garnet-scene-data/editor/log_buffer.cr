require "log"
require "json"
require "../../garnet-scene-data"

module Garnet::Editor
  # The editor's log: a `::Log::Backend` that keeps the most recent entries
  # for the console and for agents (the editor's MCP server reads it).
  #
  # The workspace logs through a `::Log` bound to its buffer. The editor host
  # also routes the process-wide `::Log` here, so engine and plugin code log
  # with the standard API and their entries show in the console:
  #
  # ```
  # Log = ::Log.for("game.waypoints")
  # Log.info { "Baked 12 waypoints" }
  # ```
  #
  # Entries carry an optional related scene node (`entity` metadata), and
  # `SceneData::Error`s keep their code, path, expected and actual values.
  # Thread-safe.
  class LogBuffer < ::Log::Backend
    record Entry, sequence : UInt64, time : Time, severity : ::Log::Severity, source : String,
      message : String, entity : String? = nil, error : SceneData::Error? = nil do
      def error? : Bool
        severity >= ::Log::Severity::Error
      end

      def to_json(json : JSON::Builder) : Nil
        json.object do
          json.field "sequence", sequence
          json.field "time", time.to_rfc3339(fraction_digits: 3)
          json.field "severity", severity.to_s.downcase
          json.field "source", source
          json.field "message", message
          entity.try { |id| json.field "entity", id }
          error.try { |failure| json.field "error", failure }
        end
      end
    end

    getter capacity : Int32
    @entries = Deque(Entry).new
    @sequence = 0_u64
    @error_sequence = 0_u64
    @lock = Thread::Mutex.new

    def initialize(@capacity : Int32 = 1000)
      raise ArgumentError.new("Log capacity must be positive") unless @capacity > 0
      super(:direct)
    end

    def write(entry : ::Log::Entry) : Nil
      entity = entry.data[:entity]?.try(&.as_s?).presence
      error = entry.exception.as?(SceneData::Error)
      message = entry.message
      message = entry.exception.try(&.message) || message if message.empty?
      @lock.synchronize do
        @sequence += 1
        @error_sequence = @sequence if entry.severity >= ::Log::Severity::Error
        @entries << Entry.new(@sequence, entry.timestamp, entry.severity, entry.source, message, entity, error)
        @entries.shift if @entries.size > @capacity
      end
    end

    # The sequence number of the newest entry (0 when nothing was logged).
    def sequence : UInt64
      @lock.synchronize { @sequence }
    end

    # The sequence number of the newest error (0 when none was logged).
    def error_sequence : UInt64
      @lock.synchronize { @error_sequence }
    end

    # Entries newer than sequence *after*, at *minimum* severity or above,
    # oldest first.
    def entries(after : UInt64 = 0_u64, minimum : ::Log::Severity = ::Log::Severity::Trace) : Array(Entry)
      @lock.synchronize do
        @entries.select { |entry| entry.sequence > after && entry.severity >= minimum }
      end
    end

    # Forgets every entry; sequence numbers keep counting.
    def clear : Nil
      @lock.synchronize { @entries.clear }
    end
  end
end
