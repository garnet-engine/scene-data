module Garnet::Editor
  class MaterialsMode
    # Preview time belongs to the workbench. It never enters the document
    # signature, shader source key or undo history.
    getter preview_time = 0_f32
    getter? preview_playing = false
    @playback_enabled = false
    @play_slot : Entity?
    @time_dirty = false
    @last_software_time = 0_f32
    @timed_nodes = Set(String).new

    private def sync_playback(file) : Nil
      @timed_nodes.clear
      doc = file.try(&.asset_document)
      enabled = case doc
                when D::MaterialGraphDocument, D::MaterialFunctionDocument
                  sync_preview_functions(doc)
                  find_timed_nodes(doc)
                  !@timed_nodes.empty? || !@canvas_schema.nil?
                when D::ShaderDocument
                  doc.source.includes?("garnetTime")
                else
                  if file.is_a?(DataFile) && (session = context.session)
                    session.registry.material_programs.has_key?(file.document.schema.id) || !@canvas_schema.nil?
                  else
                    false
                  end
                end
      return if enabled == @playback_enabled
      @playback_enabled = enabled
      @preview_playing = false unless enabled
      @preview_panel_key = nil
    end

    private def find_timed_nodes(doc)
      doc.nodes.each_value do |node|
        @timed_nodes << node.id if reads_time?(node)
      end
      return if @timed_nodes.empty?
      # Only evict thumbnails downstream of a time source.
      outgoing = doc.edges.group_by(&.from_node)
      pending = @timed_nodes.to_a
      while id = pending.pop?
        next unless edges = outgoing[id]?
        edges.each do |edge|
          pending << edge.to_node if @timed_nodes.add?(edge.to_node)
        end
      end
    end

    private def reads_time?(node, seen = nil) : Bool
      return true if node.type.in?("time", "panner", "particle_info")
      if node.type == "function_call"
        ref = node.inputs["function"]?.try(&.as_s?) || return false
        seen ||= Set(String).new
        return false unless seen.add?(ref)
        fn = @preview_functions[ref]? || return false
        return fn.nodes.any? { |_, child| reads_time?(child, seen) }
      end
      @node_registry.node?(node.type).try(&.slang_template).try(&.includes?("garnetTime")) || false
    end

    private def add_playback(panel) : Nil
      slot = make_row
      @play_slot = slot
      build_play_button(slot)
      target = U::ProcTarget(Float32).new(revision: -> { nil.as(UInt64?) }, read: -> { @preview_time },
        write: ->(value : Float32) { seek_preview(value) })
      U.build(panel, context.font) do |gui|
        gui.row(shrink: 0, gap: 4) do
          gui.add(AnimationInspector.icon_button(AnimationIcons::JUMP_START, "Reset preview time",
            size: 22_f32, test_id: "materials-rewind") { seek_preview(0_f32) })
          gui.add(slot)
          gui.slider(@preview_time, U::Semantics.new(:slider, "Preview time in seconds", test_id: "materials-canvas-time"),
            minimum: 0, maximum: 10, step: 0.01, grow: 1, height: 20, bind: target)
          gui.label(width: 60, shrink: 0, size: 11) { "%.2f s" % @preview_time }
        end
      end
    end

    private def build_play_button(slot) : Nil
      clear_children(slot)
      button = AnimationInspector.icon_button(@preview_playing ? AnimationIcons::PAUSE : AnimationIcons::PLAY,
        @preview_playing ? "Pause preview" : "Play preview", size: 22_f32, marked: @preview_playing,
        test_id: "materials-play") { toggle_preview_playback }
      if @preview_playing
        scope = U::Scope.new
        scope.on_frame do |delta|
          next unless @preview_playing && delta > Time::Span.zero
          @preview_time = ((@preview_time + delta.total_seconds) % 10.0).to_f32
          @time_dirty = true
        end
        button << U::Retained.new(scope)
      end
      slot << button
    end

    private def toggle_preview_playback : Nil
      @preview_playing = !@preview_playing
      @time_dirty = true
      @play_slot.try { |slot| build_play_button(slot) }
    end

    def seek_preview(seconds : Float32) : Nil
      return unless @playback_enabled && seconds.finite?
      toggle_preview_playback if @preview_playing
      @preview_time = seconds.clamp(0_f32, 10_f32)
      @time_dirty = true
    end

    private def refresh_preview_time(file) : Nil
      @time_dirty = false
      return unless @playback_enabled && file && (session = context.session)
      # Avoid evaluating every software thumbnail at the display refresh
      # rate. Scrubbing and pausing always resolve the precise frame.
      return if @preview_playing && (@preview_time - @last_software_time).abs < 1_f32 / 15
      @last_software_time = @preview_time
      @timed_nodes.each { |id| @node_preview_cache.delete(id) }
      doc = file.asset_document
      refresh_software_time(doc, session) if doc.is_a?(D::MaterialGraphDocument)
      show_function_preview(doc) if doc.is_a?(D::MaterialFunctionDocument)
    end

    @function_caption : Entity?

    private def show_function_preview(doc)
      picture = @picture || return
      selected = @selected_node_id.try { |id| doc.nodes[id]? }
      node = selected || doc.nodes.values.find { |item| item.type == "function_output" }
      if caption = @function_caption
        title = node ? "#{node.title.presence || node.id} · software" : "Select a node to preview"
        if caption[U::Semantics].label != title
          caption << U::Caption.new(caption[U::Caption].label.with_text(title))
          caption << U::Semantics.new(:text, title, test_id: "materials-function-label")
        end
      end
      unless node
        picture.delete(U::ContentPaint) if picture[U::ContentPaint]?
        return
      end
      show_preview(D::MaterialGraphPreview.render_node(doc, node.id, size: 64, time: @preview_time.to_f64,
        functions: @preview_functions, textures: @preview_textures))
    end

    private def refresh_software_time(doc, session)
      if (target = @preview_output) && (preview = @output_preview)
        if preview.image && @timed_nodes.includes?(target[0])
          preview.image = software_output(doc, target)
          show_output_preview(session, preview)
        end
      elsif !@output_preview && !canvas_preview? && !@material.try(&.program)
        @rendered = nil
      end
    end

    private def software_output(doc, target)
      D::MaterialGraphPreview.render_node(doc, target[0], port: target[1], size: 96, time: @preview_time.to_f64,
        functions: @preview_functions, channel: @preview_channel, textures: @preview_textures)
    end

    private def software_surface
      graph = @preview_graph || return
      return if @preview_output
      values = preview_values if @open_kind == D::MaterialAssets::KIND
      D::MaterialGraphPreview::Surface.new(graph, @preview_debug_view, time: @preview_time.to_f64,
        functions: context.workspace.material_functions(graph), textures: @preview_textures, values: values)
    rescue error : D::Error
      context.report(error)
      nil
    end
  end
end
