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
    @output_stamp : Tuple(UInt64, UInt64, UInt64?, Symbol)?
    @preview_domain : String?
    @preview_graph : D::MaterialGraphDocument?
    @output_channels = [] of String
    getter preview_channel : Int32?

    private def select_output(target : Tuple(String, String)?, channel : Int32? = nil) : Nil
      @preview_debug_view = :lit if target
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

    private def add_output_picker(panel, node) : Nil
      row = make_row(wrap: true)
      row << make_label("Preview", size: 11_f32)
      count = 0
      node.output_ports(@node_registry, @preview_functions).each do |port|
        next if port.data_type.in?("Texture2D", "Sampler")
        target = {node.id, port.name}
        row << make_small_button(port.label, marked: target == @preview_output, test_id: "materials-preview-output:#{node.id}:#{port.name}") do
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
      if target = @preview_output
        sync_socket_preview(file, target)
        return
      end
      source = preview_source(file)
      graph = @preview_graph = source.as?(D::MaterialGraphDocument)
      domain = source.is_a?(D::ShaderDocument) ? "slang" : graph.try(&.settings.domain)
      @preview_panel_key = nil if @preview_domain != domain
      @preview_domain = domain
      @preview_debug_view = :lit unless channel_available?(@preview_debug_view)
      if graph && @compiler_home && !canvas_preview? && !@preview_debug_view.in?(:lit, :complexity)
        sync_preview_functions(graph)
        stamp = {graph.object_id, graph.revision, @preview_function_stamp, @preview_debug_view}
        return if stamp == @output_stamp
        @output_stamp = stamp
        result = D::MaterialGraphCompiler.compile_debug(graph, @preview_debug_view, functions: @preview_functions)
        prepare_output(result)
      elsif @output_preview
        @output_stamp = nil
        @output_preview = nil
        @preview_panel_key = nil
      end
    end

    # Graph-backed instances use the same preview program for both sides of
    # a comparison. Only their resolved parameter values differ.
    private def preview_source(file)
      return unless file
      return file.asset_document unless file.is_a?(DataFile)
      session = context.session || return
      schema = file.document.schema.id
      return unless schema.starts_with?(D::MaterialAssets::PREFIX)
      source = session.database.entry?(schema.lchop(D::MaterialAssets::PREFIX))
      return unless source && source.kind.in?(D::MaterialGraphDocument::KIND, D::ShaderDocument::KIND)
      session.document(source.reference).asset_document
    rescue D::Error | IO::Error
      # A missing source should still allow the last baked program to run.
      nil
    end

    private def channel_available?(mode)
      return true if mode.in?(:lit, :complexity)
      domain = @preview_domain || return true
      domain != "slang" && D::MaterialGraphCompiler.debug_channel?(domain, mode)
    end

    private def sync_socket_preview(file, target) : Nil
      doc = file.try(&.asset_document).as?(D::MaterialGraphDocument)
      return select_output(nil) unless doc && (node = doc.nodes[target[0]]?)
      sync_preview_functions(doc)
      stamp = {doc.object_id, doc.revision, @preview_function_stamp, :socket}
      return if stamp == @output_stamp
      @output_stamp = stamp
      port = node.output_ports(doc.node_registry, @preview_functions).find(&.name.==(target[1]))
      return select_output(nil) if !port || port.data_type.in?("Texture2D", "Sampler")
      @output_channels = D::MaterialGraphNodes.preview_channels(port.data_type)
      @preview_channel = nil if @preview_channel.try { |index| index >= @output_channels.size }
      result = D::MaterialGraphCompiler.compile_output(doc, target[0], target[1], functions: @preview_functions, channel: @preview_channel)
      if (preview = prepare_output(result)) && result.ok? && !@compiler_home
        preview.image = software_output(doc, target)
        preview.status = "Software approximation · shader tool unavailable"
      end
    end

    private def prepare_output(result)
      key = result.ok? ? D::MaterialProgram.source_key(result) : result.diagnostics.to_json
      return if @output_preview.try(&.key) == key
      preview = OutputPreview.new(key, result, @clock.call + 200.milliseconds)
      @output_preview = preview
      @preview_panel_key = nil
      preview.status = result.diagnostics.first.message unless result.ok?
      preview
    end

    private def completed_output_status(result)
      @preview_output ? "Unlit · #{result.stats.texture_samples} texture samples" : ""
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
          preview.status = completed_output_status(result)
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

    private def preview_instance(session, schema, values)
      if preview = @output_preview
        registry = preview.registry || return
        registry.material_textures = session.registry.material_textures
        D::MaterialAssets.build(registry, D::MaterialAssets::PREFIX + preview.result.id, values)
      else
        D::MaterialAssets.build(session.registry, schema, values)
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
