module Garnet::Editor
  # Apply Kino's sparse fader changes to the document without rewriting
  # unrelated fields, including the rest of each saved snapshot.
  class BusTrim < Kino::Mixer::Session::BusTrim
    def self.apply(draft, op)
      keys = op["buses"].as_a.map(&.as_s)
      trim = new(Audio::MixerConfig.from_json(draft), keys, op["snapshots"]?.try(&.as_bool) || false)
      changes = trim.adjusted(op["db"].as_f? || op["db"].as_i64.to_f64)
      if master = changes.gains["master"]?
        draft.as_h["master_gain"] = JSON::Any.new(master.to_f64)
      end
      draft["buses"]?.try &.as_a.each do |bus|
        if gain = changes.gains[bus["name"].as_s]?
          bus.as_h["gain"] = JSON::Any.new(gain.to_f64)
        end
      end
      changes.snapshots.each do |name, values|
        target = draft["snapshots"][name]["bus_gains"].as_h
        values.each { |key, gain| target[key] = JSON::Any.new(gain.to_f64) }
      end
    end
  end
end
