module Garnet::SceneData
  # Stored as sorted [position, red, green, blue, alpha] rows. The factor
  # remains a shader input, but the palette is compiled into the program.
  class MaterialColorRamp
    alias Channels = StaticArray(Float64, 4)
    record Stop, position : Float64, color : Channels do
      def to_json(json : JSON::Builder) : Nil
        json.array do
          json.number position
          color.each { |component| json.number component }
        end
      end
    end

    MODES     = {"linear", "smooth", "constant"}
    MAX_STOPS =     16
    MIN_GAP   = 0.0001
    getter stops : Array(Stop)
    getter mode : String

    def initialize(inputs : Hash(String, JSON::Any))
      interpolation = inputs["interpolation"]?
      @mode = interpolation ? (interpolation.as_s? || "") : "linear"
      invalid("Choose linear, smooth or constant interpolation", "interpolation") unless MODES.includes?(@mode)
      @stops = parse_stops(inputs["stops"]?)
    end

    private def invalid(message, path = "stops") : NoReturn
      raise Error.new(message, code: "invalid_value", path: path)
    end

    private def parse_stops(value : JSON::Any?) : Array(Stop)
      unless value
        return [Stop.new(0.0, Channels[0.0, 0.0, 0.0, 1.0]), Stop.new(1.0, Channels.new(1.0))]
      end
      rows = value.as_a?
      invalid("Use 2 to #{MAX_STOPS} color stops") unless rows && rows.size.in?(2..MAX_STOPS)
      previous = -1.0
      rows.map do |row|
        fields = row.as_a?
        invalid("Each stop needs a position and RGBA channels") unless fields && fields.size == 5
        numbers = fields.map do |field|
          number = field.as_f? || field.as_i64?.try(&.to_f64)
          invalid("Positions and channels must be between 0 and 1") unless number && number.in?(0.0..1.0)
          number
        end
        invalid("Keep stops in order and at least #{MIN_GAP} apart") if (numbers[0] - previous).round(10) < MIN_GAP
        previous = numbers[0]
        Stop.new(previous, Channels.new { |i| numbers[i + 1] })
      end
    end

    def sample(factor : Float64) : Channels
      left = @stops.first
      return left.color if factor <= left.position
      (1...@stops.size).each do |index|
        right = @stops[index]
        if factor < right.position
          return left.color if @mode == "constant"
          weight = (factor - left.position) / (right.position - left.position)
          weight = weight * weight * (3.0 - 2.0 * weight) if @mode == "smooth"
          return Channels.new { |i| left.color[i] + weight * (right.color[i] - left.color[i]) }
        end
        left = right
      end
      left.color
    end
  end
end
