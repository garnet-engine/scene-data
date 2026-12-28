module Garnet::Editor
  class MaterialsMode
    private alias CompiledStage = D::MaterialGraphCompiler::CompiledStage
    private alias Counts = D::MaterialGraphCompiler::InstructionCounts
    private record CountBaseline, version : String, stages : Array(CompiledStage)

    @show_counts = false
    @target_source : String?
    TARGET_NAMES = {"metal" => "macOS", "ios" => "iOS", "hlsl" => "D3D12", "glsl" => "OpenGL", "essl" => "GLES"}
    @count_stage : Tuple(String, String)?
    @count_baseline : CountBaseline?

    private def toggle_counts : Nil
      @show_counts = !@show_counts
      @target_source = nil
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

    private def selected_stage(compiled)
      stages = compiled.compiled_stages
      stages.find { |item| {item.program, item.stage} == @count_stage } || stages.first?
    end

    private def show_counts(panel, compiled)
      stages = compiled.compiled_stages
      stage = selected_stage(compiled) || return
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
        show_artifacts(gui, compiled, stage)
      end
    end

    private def show_artifacts(gui, compiled, stage)
      bytes = compiled.target_bytes["#{stage.program}:#{stage.stage}"]? || return
      gui.row(wrap: true, align: :center, gap: 5, shrink: 0) do
        gui.label("SPIR-V #{bytes["vulkan"]} B", color: MUTED)
        TARGET_NAMES.each do |key, title|
          gui.add(make_small_button("#{title} #{bytes[key]} B", marked: @target_source == key, test_id: "materials-source:#{key}") do
            @target_source = @target_source == key ? nil : key
            @show_generated = false
            invalidate
          end)
        end
      end
      return unless @open_kind == D::MaterialGraphDocument::KIND
      stats = compiled.stats
      text = if stage.stage == "vertex"
               "RGBA8 estimate · #{stats.vertex_samples * 4} B / vertex"
             else
               rate = stats.rgba8_bytes_per_fragment * 1920 * 1080 * 60 / 1e9
               "RGBA8 estimate · #{stats.rgba8_bytes_per_fragment} B / fragment · #{rate.round(2)} GB/s at 1080p60"
             end
      gui.label(text, U::Semantics.new(:text, text, test_id: "materials-sample-cost"), color: MUTED)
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
