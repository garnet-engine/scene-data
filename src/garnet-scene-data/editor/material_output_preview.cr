module Garnet::Editor
  class MaterialsMode
    # A new instance supersedes any in-flight build. Only the worker mutates
    # its compile result, and only the UI thread resolves project textures.
    private class OutputPreview
      getter key : String
      getter result : D::MaterialGraphCompiler::CompileResult
      getter after : Time::Span
      property status = "Compiling…"
      property registry : D::Registry?
      property image : G::Image?
      property? submitted = false

      def initialize(@key, @result, @after)
      end
    end

    getter preview_output : Tuple(String, String)?
    @output_preview : OutputPreview?
    @output_busy = false
    @output_stamp : Tuple(UInt64, UInt64, UInt64?)?
    @output_channels = [] of String
    getter preview_channel : Int32?

    private def select_output(target : Tuple(String, String)?, channel : Int32? = nil) : Nil
      @preview_channel = channel
      @output_stamp = nil
      @preview_output = target
      @output_preview = nil
      @inspected = nil
      @preview_panel_key = nil
      @stage = nil
      clear_preview
      invalidate
    end

    private def output_name(node, port) : String?
      return if port.data_type.in?("Texture2D", "Sampler")
      return port.label unless node.type == "function_call"
      path = node.inputs["function"]?.try(&.as_s?) || return
      fn = @preview_functions[path]? || return
      fn.outputs[port.name.lchop("out_").to_i]?.try(&.name)
    end

    private def add_output_picker(panel, node, spec) : Nil
      return unless spec
      row = make_row(wrap: true)
      row << make_label("Preview", size: 11_f32)
      count = 0
      spec.outputs.each do |port|
        name = output_name(node, port) || next
        target = {node.id, port.name}
        row << make_small_button(name, marked: target == @preview_output, test_id: "materials-preview-output:#{node.id}:#{port.name}") do
          select_output(target == @preview_output ? nil : target)
        end
        count += 1
      end
      panel << row if count > 0
    end

    private def add_output_controls(panel, target) : Nil
      row = make_row(wrap: true)
      row << make_small_button("Final", test_id: "materials-preview-final") { select_output(nil) }
      row << make_small_button("#{target[0]}.#{target[1]}", marked: true, test_id: "materials-preview-focus") do
        focus_graph_node(target[0])
      end
      panel << row
      unless @output_channels.empty?
        channels = make_row(wrap: true)
        channels << make_small_button("All", marked: @preview_channel.nil?, test_id: "materials-channel-all") { select_output(target) }
        @output_channels.each_with_index do |label, index|
          channels << make_small_button(label, marked: index == @preview_channel, test_id: "materials-channel:#{label}") do
            select_output(target, index)
          end
        end
        panel << channels
      end
      status = @output_preview.try(&.status) || "Preparing…"
      panel << make_label(status, size: 11_f32, muted: true, test_id: "materials-preview-status")
    end

    private def sync_output_preview(file) : Nil
      target = @preview_output || return
      doc = file.try(&.asset_document).as?(D::MaterialGraphDocument)
      return select_output(nil) unless doc && (node = doc.nodes[target[0]]?)
      sync_preview_functions(doc)
      stamp = {doc.object_id, doc.revision, @preview_function_stamp}
      return if stamp == @output_stamp
      @output_stamp = stamp
      port = doc.node_registry.node(node.type).output?(target[1])
      return select_output(nil) unless port && output_name(node, port)
      @output_channels = D::MaterialGraphNodes.preview_channels(port.data_type)
      @preview_channel = nil if @preview_channel.try { |index| index >= @output_channels.size }
      result = D::MaterialGraphCompiler.compile_output(doc, target[0], target[1], functions: @preview_functions, channel: @preview_channel)
      key = result.ok? ? D::MaterialProgram.source_key(result) : result.diagnostics.to_json
      return if @output_preview.try(&.key) == key
      preview = OutputPreview.new(key, result, @clock.call + 200.milliseconds)
      @output_preview = preview
      @preview_panel_key = nil
      if !result.ok?
        preview.status = result.diagnostics.first.message
      elsif !@compiler_home
        preview.image = D::MaterialGraphPreview.render_node(doc, target[0], port: target[1], size: 96, functions: @preview_functions, channel: @preview_channel)
        preview.status = "Software approximation · shader tool unavailable"
      end
    end

    private def schedule_output_preview : Nil
      home = @compiler_home || return
      preview = @output_preview || return
      return if @output_busy || preview.submitted? || dragging? || @clock.call < preview.after
      result = preview.result
      return unless result.ok?
      @output_busy = true
      preview.submitted = true
      job = context.workspace.job_runner.submit("Preview material output", category: "materials") do |_progress|
        scratch = D::Registry.new
        MaterialBuild.compile(result, scratch, home)
        scratch
      end
      job.on_success do |scratch|
        next unless preview.same?(@output_preview)
        if result.ok?
          preview.registry = scratch
          preview.status = "Unlit · #{result.stats.texture_samples} texture samples"
        else
          preview.status = "Preview failed · see console"
          context.log(result.diagnostics.first.message)
        end
      end
      job.on_failure do |error|
        if preview.same?(@output_preview)
          preview.status = "Preview failed · see console"
          context.report(error)
        end
      end
      job.on_finish do |finished|
        preview.status = "Preview cancelled" if finished.state.cancelled?
        @output_busy = false
        @preview_panel_key = nil
        invalidate
      end
    end

    private def show_output_preview(session, preview) : Nil
      @stage = nil
      clear_preview
      if registry = preview.registry
        registry.material_textures = session.registry.material_textures
        schema = D::MaterialAssets::PREFIX + preview.result.id
        @material = D::MaterialAssets.build(registry, schema, D::Registry::Values.new)
        @stage = @picture
        update_stage
      elsif image = preview.image
        @preview_image = image
        show_preview(image)
      end
    end
  end
end
