module Garnet::Editor
  class MaterialsMode
    private alias CompiledStage = D::MaterialGraphCompiler::CompiledStage
    private alias Counts = D::MaterialGraphCompiler::InstructionCounts
    private record CountBaseline, version : String, stages : Array(CompiledStage)

    @show_counts = false
    @count_stage : Tuple(String, String)?
    @count_baseline : CountBaseline?

    private def toggle_counts : Nil
      @show_counts = !@show_counts
      invalidate
    end

    private def pin_counts : Nil
      if @count_baseline
        @count_baseline = nil
      elsif (result = @last_compile) && !result.compiled_stages.empty? && (file = current_editable)
        version = [result.quality, "r#{file.asset_document.revision}"].compact.join(" ")
        @count_baseline = CountBaseline.new(version, result.compiled_stages.dup)
      end
      invalidate
    end

    private def add_compiled_counts(panel, bar, compiled)
      return if compiled.compiled_stages.empty?
      bar << make_small_button("Compiled stats", marked: @show_counts, test_id: "materials-toggle-counts") { toggle_counts }
      show_counts(panel, compiled) if @show_counts
    end

    private def show_counts(panel, compiled)
      stages = compiled.compiled_stages
      stage = stages.find { |item| {item.program, item.stage} == @count_stage } || stages.first
      baseline = @count_baseline
      previous = baseline.try(&.stages.find { |item| item.key == stage.key })
      U.build(panel, context.font, text_color: FOREGROUND, text_size: 11) do |gui|
        gui.row(wrap: true, align: :center, gap: 6, shrink: 0) do
          gui.label("Static SPIR-V", size: 12)
          stages.each do |item|
            title = item.program == "canvas" ? "Canvas fragment" : "Mesh #{item.stage}"
            gui.add(make_small_button(title, marked: item == stage, test_id: "materials-counts-stage:#{item.program}:#{item.stage}") do
              @count_stage = {item.program, item.stage}
              invalidate
            end)
          end
          gui.label([stage.name, compiled.quality].compact.join(" · "), color: MUTED)
          gui.add(make_small_button(baseline ? "Clear pin" : "Pin counts", test_id: "materials-pin-counts") { pin_counts })
          if baseline
            text = if !previous
                     "No matching stage in #{baseline.version}"
                   elsif previous == stage
                     "Unchanged from #{baseline.version}"
                   else
                     "Change from #{baseline.version}"
                   end
            gui.label(text, U::Semantics.new(:text, text, test_id: "materials-counts-baseline"), color: MUTED)
          end
        end
        gui.row(padding: 4, shrink: 0, box: U::BoxStyle.new(fill: CARD_BG, radius: 3_f32)) do
          gui.label("Target", width: 158, color: MUTED)
          {"Instructions", "Image reads", "Image writes", "Branches", "Loops", "Functions"}.each do |title|
            gui.label(title, grow: 1, basis: 0, min_width: 0, color: MUTED)
          end
        end
        {"vulkan" => "Vulkan", "metal" => "Metal / Direct3D 12", "gl" => "OpenGL / GLES"}.each do |key, title|
          gui.row(padding: 4, shrink: 0) do
            gui.label(title, width: 158)
            count_cells(gui, key, stage.spirv[key], previous.try(&.spirv[key]))
          end
        end
      end
    end

    private def count_cells(gui, key, current : Counts, previous : Counts?)
      {% for metric in %w[instructions image_reads image_writes branches loops functions] %}
        value = current.{{ metric.id }}
        text = value.to_s
        if previous
          change = value - previous.{{ metric.id }}
          text += " (%+d)" % change unless change.zero?
        end
        gui.label(text, U::Semantics.new(:text, text, test_id: "materials-counts:#{key}:" + {{ metric }}),
          grow: 1, basis: 0, min_width: 0)
      {% end %}
    end
  end
end
