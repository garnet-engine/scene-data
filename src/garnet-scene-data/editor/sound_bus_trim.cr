module Garnet::Editor
  # One multiplier for the entire edit. Derive the ceiling from the authored
  # gains, including muted strips and any saved values the edit will touch.
  class BusTrim
    getter gains = {} of String => Float32
    getter snapshots = {} of String => Hash(String, Float32)
    getter max_db : Float64

    def initialize(config : Audio::MixerConfig, buses : Array(String), include_snapshots : Bool)
      names = buses.to_set
      raise ArgumentError.new("Choose distinct buses to trim") if names.empty? || names.size != buses.size
      @gains["master"] = config.master_gain if names.includes?("master")
      config.buses.each { |bus| @gains[bus.name] = bus.gain if names.includes?(bus.name) }
      raise ArgumentError.new("Unknown trim bus") unless @gains.size == names.size
      peak = @gains.values.max
      if include_snapshots
        config.snapshots.each do |name, snapshot|
          values = snapshot.bus_gains.select { |key, _| names.includes?(key) }
          next if values.empty?
          @snapshots[name] = values
          peak = {peak, values.values.max}.max
        end
      end
      @max_db = peak == 1 ? 0.0 : {-Audio::VolumeControl.linear_to_db(peak), 96.0}.min
    end

    def boost_limit
      (@max_db * 100).floor / 100
    end

    def factor(db : Float64)
      unless db.finite? && -96.0 <= db <= @max_db
        raise ArgumentError.new("Trim must be between −96 and #{boost_limit} dB for this selection")
      end
      Audio::VolumeControl.db_to_linear(db)
    end

    def self.apply(draft, op)
      keys = op["buses"].as_a.map(&.as_s)
      trim = new(Audio::MixerConfig.from_json(draft), keys, op["snapshots"]?.try(&.as_bool) || false)
      multiplier = trim.factor(op["db"].as_f? || op["db"].as_i64.to_f64)
      return if multiplier == 1
      if master = trim.gains["master"]?
        write(draft, "master_gain", master, multiplier)
      end
      draft["buses"]?.try &.as_a.each do |bus|
        if gain = trim.gains[bus["name"].as_s]?
          write(bus, "gain", gain, multiplier)
        end
      end
      trim.snapshots.each do |name, values|
        target = draft["snapshots"][name]["bus_gains"]
        values.each { |key, gain| write(target, key, gain, multiplier) }
      end
    end

    private def self.write(target, key, gain, multiplier)
      return if gain.zero?
      target.as_h[key] = JSON::Any.new((gain * multiplier).to_f64)
    end
  end
end
