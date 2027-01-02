module Garnet::Editor
  record SoundTrigger, frame : UInt64, group : String, clip : String?, gain : Float32?, pitch : Float32?, skipped : String?,
    voice : UInt64? = nil, replaced_voice : UInt64? = nil, entry_index : Int32? = nil do
    def summary(rate, start)
      at = ((frame - start) / rate).round(3)
      return "#{at}s  ·  #{group}  ·  #{skipped}" if skipped
      label = File.basename(clip.to_s)
      if index = entry_index
        label = "#{index + 1}. #{label}"
      end
      return "#{at}s  ·  #{label}  ·  Replaced voice #{replaced_voice}" if replaced_voice
      "#{at}s  ·  #{label}  ·  Gain #{gain.try(&.round(2))}  ·  Pitch #{pitch.try(&.round(2))}"
    end
  end
end
