module Garnet::Editor
  # One presented 3D view. Keep the pick list in draw order and rank only
  # on demand, so a live camera doesn't sort the whole scene every frame.
  class ShaderInspection
    alias G = Garnet::Graphics
    alias Scale = G::ShaderComplexity3D

    record Sample, node : String, entry : String, instructions : Int32? do
      def self.from(node, draw)
        material = draw.material
        entry = material.program.try(&.name) || G::Shaders::Mesh3D::MESH3D_FRAGMENT.name
        new(node, entry, material.fragment_instructions)
      end
    end

    getter largest : Sample?
    getter selected : Sample?
    getter selected_draws = 0

    def initialize(@draws : Array(Tuple(String, G::Draw3D)), @current : String?)
      @draws.each do |id, draw|
        sample = Sample.from(id, draw)
        count = sample.instructions || 0
        @largest = sample if count > (@largest.try(&.instructions) || 0)
        next unless id == @current
        @selected_draws += 1
        @selected = sample if count > (@selected.try(&.instructions) || -1)
      end
    end

    def to_json_any : JSON::Any
      ranked = @draws.map_with_index { |(id, draw), index| {Sample.from(id, draw), index} }
      ranked.sort_by! { |sample, index| {-(sample.instructions || 0), index} }
      JSON::Any.new({
        "selected" => JSON::Any.new(@current),
        "draws"    => JSON::Any.new(ranked.map do |sample, index|
          JSON::Any.new({
            "node"         => JSON::Any.new(sample.node),
            "draw_index"   => JSON::Any.new(index.to_i64),
            "entry"        => JSON::Any.new(sample.entry),
            "instructions" => JSON::Any.new(sample.instructions.try(&.to_i64)),
          })
        end),
      })
    end

    def detail : String
      if sample = selected
        prefix = selected_draws > 1 ? "Selection max" : "Selected"
        "#{prefix} · #{sample.instructions || "Unknown"} · #{sample.entry}"
      elsif @current
        "Selection has no mesh draw"
      elsif sample = largest
        "Scene max · #{sample.instructions} · #{sample.node}"
      else
        @draws.empty? ? "No mesh draws" : "No instruction counts available"
      end
    end

    class Legend
      alias U = Garnet::UI
      alias Path = Garnet::Vector::Path
      HEIGHT = 88_f32
      MUTED  = Garnet::Color.hex(0xc2cbd7)
      @cached : G::Drawing?
      @key : Tuple(Float32, String)?

      def initialize(@font : Garnet::Text::FontFamily)
      end

      def paint(canvas, w, h, inspection : ShaderInspection) : Nil
        return if w < 224 || h < HEIGHT + 32
        width = {w - 24_f32, 296_f32}.min
        key = {width, inspection.detail}
        unless key == @key
          @cached = G::Drawing.record { |rec| draw(rec, width, key[1]) }
          @key = key
        end
        canvas.save do
          canvas.translate(12_f32, h - HEIGHT - 12_f32)
          @cached.try { |drawing| canvas.draw(drawing) }
        end
      end

      private def draw(canvas, width, detail)
        canvas.fill(Path.build(&.round_rect(0, 0, width, HEIGHT, 6)), Garnet::Color.hex(0x141921, 0.96_f32))
        span = width - 24_f32
        label(canvas, "Static fragment instructions", 12, 7, span, 12)
        limit = Scale::STOPS.last[0]
        stops = Scale::STOPS.map { |count, color| G::GradientStop.new(count.to_f32 / limit, color) }
        canvas.fill(Path.rect(12, 29, span, 7), G::LinearGradient.new(12, 0, 12 + span, 0, stops))
        label(canvas, "0", 12, 39, 20, 11, MUTED)
        label(canvas, "#{limit // 2}", width / 2 - 14, 39, 38, 11, MUTED)
        label(canvas, "#{limit}+", width - 48, 39, 38, 11, MUTED)
        if width >= 264
          canvas.fill(Path.rect(width - 80, 12, 8, 8), Scale::UNKNOWN)
          label(canvas, "Unknown", width - 67, 8, 60, 11, MUTED)
        end
        label(canvas, detail, 12, 62, span, 12)
      end

      private def label(canvas, text, x, y, width, size, color = Garnet::Color::WHITE)
        line = U::Label.new(text, @font, size, color, typography: U::Typography.new(max_lines: 1))
        canvas.save do
          canvas.translate(x.to_f32, y.to_f32)
          canvas.draw(line.drawing(width.to_f32))
        end
      end
    end
  end
end
