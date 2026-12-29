module Garnet::Editor
  record SoundTrigger, frame : UInt64, group : String, clip : String?, gain : Float32?, pitch : Float32?, skipped : String? do
    def summary(rate, start)
      at = ((frame - start) / rate).round(3)
      return "#{at}s  ·  #{group}  ·  #{skipped}" if skipped
      "#{at}s  ·  #{File.basename(clip.to_s)}  ·  Gain #{gain.try(&.round(2))}  ·  Pitch #{pitch.try(&.round(2))}"
    end
  end
end
