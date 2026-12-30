require "garnet-runtime/profile"

module Garnet::Editor::Profiler
  # Keep gauges separate from work done during an interval. Missing samples
  # (e.g. device counters in headless mode) never contribute a synthetic zero.
  class AudioProfile
    record Metric, key : String, title : String, unit : Symbol = :count, total : Bool = false do
      def format(value : Float64) : String
        case unit
        when :ms
          value > 0 && value < 0.01 ? "<0.01 ms" : "#{value.round(2)} ms"
        when :percent
          "#{value.round(1)}%"
        when :bytes
          if value >= 1048576
            "#{(value / 1048576).round(2)} MiB"
          elsif value >= 1024
            "#{(value / 1024).round(1)} KiB"
          else
            "#{value.round.to_i64} B"
          end
        when :linear
          value.zero? ? "−∞ dBFS" : "#{(20 * ::Math.log10(value)).round(1)} dBFS"
        else
          value == value.round ? value.to_i64.to_s : value.round(1).to_s
        end
      end

      def alert?(value : Float64) : Bool
        case key
        when "underrun_frames", "errors" then value > 0
        when "render_load_pct"           then value >= 100
        else                                  unit == :linear && value > 1
        end
      end
    end

    GROUPS = {
      "Mixer" => [
        Metric.new("render_load_pct", "Render load", :percent),
        Metric.new("underrun_frames", "Underrun frames", total: true),
        Metric.new("render_ms", "Render time", :ms, total: true),
        Metric.new("render_frames", "Rendered frames", total: true),
      ],
      "Voices" => [
        Metric.new("voices", "Allocated voices"),
        Metric.new("virtual_clips", "Virtual clips"),
        Metric.new("scheduled", "Scheduled"),
        Metric.new("sources", "Custom sources"),
        Metric.new("streams", "Streams"),
        Metric.new("clip_bytes", "Clip PCM", :bytes),
      ],
      "Streaming" => [
        Metric.new("stream_buffer_bytes", "PCM buffers", :bytes),
        Metric.new("stream_read_ms", "Decoder time", :ms, total: true),
        Metric.new("stream_read_frames", "Decoded frames", total: true),
      ],
      "Output" => [
        Metric.new("deferred_commands", "Deferred commands"),
        Metric.new("skipped", "Skipped cues", total: true),
        Metric.new("errors", "Errors", total: true),
      ],
      "Bus peaks" => [
        Metric.new("master_peak", "Master", :linear),
        Metric.new("music_peak", "Music", :linear),
        Metric.new("effects_peak", "Effects", :linear),
        Metric.new("ambience_peak", "Ambience", :linear),
        Metric.new("dialogue_peak", "Dialogue", :linear),
      ],
    }
    METRICS = GROUPS.values.flatten.to_h { |metric| {"audio.#{metric.key}", metric} }

    class Series
      getter metric : Metric
      getter values = [] of Float64
      getter peak = 0.0
      getter peak_frame = 0_u32
      getter sum = 0.0

      def initialize(@metric : Metric)
      end

      def add(frame : UInt32, value : Float64)
        if @values.empty? || value > @peak
          @peak = value
          @peak_frame = frame
        end
        @sum += value
        @values << value
      end

      def average : Float64
        @sum / @values.size
      end

      def summary : JSON::Any
        fields = {
          "unit"       => JSON::Any.new(@metric.unit.to_s),
          "samples"    => JSON::Any.new(@values.size.to_i64),
          "avg"        => JSON::Any.new(average),
          "peak"       => JSON::Any.new(@peak),
          "peak_frame" => JSON::Any.new(@peak_frame.to_i64),
        }
        fields["total"] = JSON::Any.new(@sum) if @metric.total
        JSON::Any.new(fields)
      end
    end

    getter series = {} of String => Series

    def initialize(session : Garnet::Profile::Session, frames : Set(UInt32))
      keys = session.names.map { |name| METRICS[name]? }
      return if keys.all?(Nil)
      session.counters.each do |sample|
        metric = keys[sample.name]? || next
        next unless frames.includes?(sample.frame) && sample.value.finite? && sample.value >= 0
        (@series[metric.key] ||= Series.new(metric)).add(sample.frame, sample.value)
      end
    end
  end
end
