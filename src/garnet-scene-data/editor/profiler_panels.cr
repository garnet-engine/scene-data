require "garnet-ui"
require "./profiler_canvases"
require "./profiler_tree"

module Garnet::Editor::Profiler
  # UI builders for the Profiler tab: empty state, `.gprof` dump picker,
  # CPU execution context breakdown, and the dedicated GPU execution panel.
  module Panels
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias G = Garnet::Graphics

    FG     = Garnet::Color.hex(0xfbf8f2)
    MUTED  = Garnet::Color.hex(0xb8c0ce)
    GREEN  = CanvasDraw::GREEN
    AMBER  = CanvasDraw::AMBER
    RED    = CanvasDraw::RED
    ORANGE = CanvasDraw::ORANGE
    CYAN   = CanvasDraw::CYAN
    BLUE   = CanvasDraw::BLUE
    PURPLE = CanvasDraw::PURPLE
    ROW_BG = Garnet::Color.hex(0x22262c)
    SEL_BG = Garnet::Color.hex(0x303640)
    HDR_BG = Garnet::Color.hex(0x1e2228)

    MAX_CPU_ROWS = 80
    MAX_GPU_ROWS = 32

    private DISCLOSURE_RIGHT = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0)
      path.line_to(8, 4)
      path.line_to(0, 8)
      path.close
    end

    private DISCLOSURE_DOWN = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0)
      path.line_to(8, 0)
      path.line_to(4, 8)
      path.close
    end

    def self.label(gui : U::Builder, text : String, *, size : Float32 = 12_f32,
                   color : Garnet::Color = FG, test_id : String? = nil) : Garnet::Entity
      entity = gui.label(text, size: size, color: color, padding: 2_f32, shrink: 0_f32)
      entity << U::Semantics.new(:text, text, test_id: test_id)
      entity
    end

    def self.button(gui : U::Builder, text : String, *, marked : Bool = false,
                    test_id : String? = nil, &block : ->) : Garnet::Entity
      entity = gui.button(text, size: 11.5_f32, color: FG, height: 24_f32, padding: 5_f32, shrink: 0_f32) do |event|
        event.defer { block.call }
      end
      entity << U::Semantics.new(:button, text, test_id: test_id)
      entity << U::CursorHint.new(:hand)
      entity << Garnet::Editor::Button.new
      entity << U::Current.new if marked
      entity
    end

    # Clean empty state shown when no `.gprof` dump or Preview capture is loaded.
    def self.build_empty_state(container : Garnet::Entity, mode : ProfilerMode, workspace : Workspace) : Nil
      UI.build(container, mode.context.font, text_size: 12_f32, text_color: FG) do |gui|
        label(gui, "Game Profiler", size: 14_f32, color: FG, test_id: "profiler-empty-heading")
        label(gui, "Select a snapshot from the Snapshots sidebar, or use Record, Import…, or Pull in the sidebar to capture one. Idle editor UI frames are never recorded.",
          size: 11.5_f32, color: MUTED, test_id: "profiler-empty-description")

        hint = if workspace.player_profiling?
                 "Building and running profiling game build… Close the game window or click Stop in the sidebar to inspect the .gprof snapshot."
               else
                 "Tip: right-click any snapshot in the sidebar to set it as a comparison Baseline, rename, pin, export, or delete it."
               end
        label(gui, hint, size: 11_f32, color: workspace.player_profiling? ? AMBER : MUTED, test_id: "profiler-empty-hint")
      end
    end

    # Compact `.gprof` dump picker when the user clicks Open Dump….
    def self.build_session_picker(container : Garnet::Entity, mode : ProfilerMode, workspace : Workspace) : Nil
      files = workspace.profile_session_files
      UI.build(container, mode.context.font, text_size: 12_f32, text_color: FG) do |gui|
        gui.row(gap: 8_f32, shrink: 0_f32, align: :center) do
          label(gui, "Open Profile Dump (.gprof)", size: 12.5_f32)
          button(gui, mode.pulling? ? "Pulling…" : "Pull Device", test_id: "profiler-picker-pull") { mode.pull_from_device }
          button(gui, "Cancel", test_id: "profiler-picker-cancel") { mode.cancel_session_picker }
        end
        if files.empty?
          label(gui, "No .gprof dumps found in .garnet/profiles/ yet. Click Profile Game or run garnet run --profiling.",
            color: MUTED, test_id: "profiler-picker-empty")
        else
          files.first(24).each do |file|
            active = file == workspace.profile_session_path
            name = File.basename(file)
            size_kb = File.info?(file).try { |info| (info.size / 1024.0).round(1) }
            caption = size_kb ? "#{name} (#{size_kb} KB)" : name
            button(gui, caption, marked: active, test_id: "profiler-session:#{name}") do
              mode.open_session(file)
            end
          end
        end
      end
    end

    # Renders the selected CPU span callout and the expandable CPU execution &
    # caller stack tree (strictly CPU contexts — no GPU passes).
    def self.build_cpu_breakdown(
      container : Garnet::Entity,
      mode : ProfilerMode,
      timeline : Garnet::Profile::Timeline?,
      roots : Array(CpuTreeNode),
      budget_ms : Float64,
    ) : Nil
      UI.build(container, mode.context.font, text_size: 12_f32, text_color: FG) do |gui|
        unless timeline
          label(gui, "No CPU timeline selected.", color: MUTED, test_id: "profiler-cpu-empty")
          next
        end

        cpu_base_ms = {timeline.work_ms, timeline.span_ms, 0.001}.max
        if sel = mode.selected_timeline_item
          build_selected_cpu_callout(gui, mode, sel, timeline, cpu_base_ms, budget_ms)
        end

        if roots.empty?
          label(gui, "No timed CPU spans recorded in frame #{timeline.frame}.", color: MUTED, test_id: "profiler-cpu-empty")
          next
        end

        build_cpu_table_header(gui, mode)
        row_counter = 0
        roots.each do |root|
          row_counter = append_cpu_tree_node(gui, mode, root, 0, row_counter, budget_ms)
          break if row_counter >= MAX_CPU_ROWS
        end
      end
    end

    # Renders the dedicated GPU Execution panel: header with backend & resource
    # totals, asynchronous GPU pass queue bar, selected GPU pass detail + shader
    # buckets, and GPU pass resource table.
    def self.build_gpu_panel(
      container : Garnet::Entity,
      mode : ProfilerMode,
      session : Garnet::Profile::Session?,
      timeline : Garnet::Profile::Timeline?,
      gpu_passes : Array(GpuPassItem),
      budget_ms : Float64,
      vram_bytes : Float64 = 0.0,
    ) : Nil
      UI.build(container, mode.context.font, text_size: 12_f32, text_color: FG) do |gui|
        build_gpu_header(gui, session, gpu_passes, budget_ms, vram_bytes)

        queue_canvas = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(height: L::Length.points(GpuQueueCanvasState::TOTAL_HEIGHT), shrink: 0_f32),
        ))
        queue_canvas << U::Semantics.new(:status, "GPU Pass Queue", test_id: "profiler-gpu-queue")
        queue_canvas << U::CursorHint.new(:hand)
        mode.gpu_queue_canvas.attach(queue_canvas)
        gui.add(queue_canvas)

        if gpu_passes.empty?
          frame_text = timeline ? "frame #{timeline.frame}" : "this frame"
          label(gui, "No GPU render passes recorded in #{frame_text}.", color: MUTED, test_id: "profiler-gpu-empty")
          next
        end

        total_gpu_ms = gpu_passes.compact_map(&.gpu_ms).sum
        if sel_idx = mode.selected_gpu_pass_index
          if sel_pass = gpu_passes.find { |item| item.index == sel_idx }
            build_selected_gpu_callout(gui, mode, sel_pass, total_gpu_ms, budget_ms)
          end
        end

        build_gpu_table_header(gui, mode)
        sorted = sort_gpu_passes(gpu_passes, total_gpu_ms > 0.0)
        scroll = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :column, grow: 1_f32, min_height: L::Length.points(0_f32), gap: 2_f32),
          clip: true,
        ))
        scroll << U::Scroll.new
        UI.build(scroll, mode.context.font, text_size: 12_f32, text_color: FG) do |list_gui|
          sorted.first(MAX_GPU_ROWS).each_with_index do |pass, idx|
            build_gpu_row(list_gui, mode, pass, idx, total_gpu_ms, budget_ms)
          end
        end
        gui.add(scroll)
      end
    end

    private def self.build_selected_cpu_callout(
      gui : U::Builder,
      mode : ProfilerMode,
      sel : TimelineSelection,
      timeline : Garnet::Profile::Timeline,
      cpu_base_ms : Float64,
      budget_ms : Float64,
    ) : Nil
      pct = (sel.milliseconds / cpu_base_ms * 100.0).clamp(0.0, 100.0).round(1)
      res = cpu_selection_resource_detail(sel, timeline)
      parts = ["#{sel.name} (#{sel.lane_name})", "#{format_ms(sel.milliseconds)} (#{pct}%)", "phase: #{sel.phase}"]
      parts << "#{sel.runs}x runs" if sel.runs > 1
      parts << res if res
      parts << "caller: #{sel.stack[0]}" unless sel.stack.empty?
      gui.row(gap: 8_f32, shrink: 0_f32, align: :center) do
        label(gui, parts.join(" · "), size: 11.5_f32,
          color: severity_color(sel.milliseconds, budget_ms * 0.5), test_id: "profiler-selected-span")
        if pass_idx = matching_gpu_pass_index(sel, timeline)
          button(gui, "Inspect in GPU", test_id: "profiler-jump-gpu-pass") { mode.inspect_gpu_pass(pass_idx) }
        end
        button(gui, "Clear", test_id: "profiler-clear-selection") { mode.clear_timeline_selection }
      end
    end

    private def self.matching_gpu_pass_index(sel : TimelineSelection, timeline : Garnet::Profile::Timeline) : Int32?
      return unless sel.kind == :render || sel.name.starts_with?("render.")
      key = sel.name.lchop("render.")
      timeline.passes.index { |item| item.name == key }
    end

    private def self.cpu_selection_resource_detail(sel : TimelineSelection, timeline : Garnet::Profile::Timeline) : String?
      return unless sel.kind == :render || sel.name.starts_with?("render.")
      key = sel.name.lchop("render.")
      pass = timeline.passes.find { |item| item.name == key } || return
      parts = [] of String
      parts << "#{pass.draws} draws" if pass.draws > 0
      parts << "#{pass.instances} inst" if pass.instances > 0
      parts << "#{format_count(pass.triangles)} tris submitted" if pass.triangles > 0
      parts.empty? ? nil : parts.join(" · ")
    end

    private def self.build_cpu_table_header(gui : U::Builder, mode : ProfilerMode) : Nil
      row = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 8_f32, padding: 3_f32, align: :center, shrink: 0_f32),
        background: HDR_BG,
      ))
      row << U::Widgets.label(U::Label.new("CPU Call Tree / Contexts & Callers", mode.context.font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(grow: 1_f32, shrink: 1_f32)))
      row << U::Widgets.label(U::Label.new("Kind", mode.context.font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(108_f32), shrink: 0_f32)))
      row << U::Widgets.label(U::Label.new("Total Time", mode.context.font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(196_f32), shrink: 0_f32)))
      row << U::Widgets.label(U::Label.new("%", mode.context.font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(44_f32), shrink: 0_f32)))
      gui.add(row)
    end

    private def self.append_cpu_tree_node(
      gui : U::Builder,
      mode : ProfilerMode,
      node : CpuTreeNode,
      depth : Int32,
      row_idx : Int32,
      budget_ms : Float64,
    ) : Int32
      return row_idx if row_idx >= MAX_CPU_ROWS
      expanded = node.expandable? && mode.tree_expanded?(node)
      build_cpu_tree_row(gui, mode, node, depth, row_idx, expanded, budget_ms)
      next_idx = row_idx + 1
      return next_idx unless expanded

      node.children.each do |child|
        next_idx = append_cpu_tree_node(gui, mode, child, depth + 1, next_idx, budget_ms)
        break if next_idx >= MAX_CPU_ROWS
      end
      next_idx
    end

    private def self.build_cpu_tree_row(
      gui : U::Builder,
      mode : ProfilerMode,
      node : CpuTreeNode,
      depth : Int32,
      idx : Int32,
      expanded : Bool,
      budget_ms : Float64,
    ) : Nil
      selected = !node.selection.nil? && mode.selected_timeline_item == node.selection
      row_bg = selected ? SEL_BG : (idx.even? ? ROW_BG : CanvasDraw::BG_DARK)
      row = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 6_f32, padding: 4_f32, align: :center, shrink: 0_f32),
        background: row_bg,
      ))
      row << U::Interactive.new
      row << U::CursorHint.new(:hand)
      row << U::Semantics.new(:button, node.label, test_id: "profiler-tree-row:#{node.id}")
      row[U::Interactive].state.on(:click) do |event|
        event.defer do
          if sel = node.selection
            mode.select_timeline_item(sel)
          elsif node.expandable?
            mode.toggle_tree_node(node.id, expanded)
          end
        end
      end

      if depth > 0
        row << U::Widgets.panel(U::Style.new(
          layout: L::Style.new(width: L::Length.points(depth * 14_f32), shrink: 0_f32),
        ))
      end

      row << build_tree_disclosure(mode, node, expanded)

      row << U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(4_f32), height: L::Length.points(14_f32), shrink: 0_f32),
        background: node.color,
      ))

      name_text = node.detail ? "#{node.label}  (#{node.detail})" : node.label
      row << U::Widgets.label(U::Label.new(name_text, mode.context.font, 11.5_f32, FG),
        U::Style.new(layout: L::Style.new(grow: 1_f32, shrink: 1_f32), clip: true))

      row << U::Widgets.label(U::Label.new(node.badge, mode.context.font, 10.5_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(108_f32), shrink: 0_f32), clip: true))

      append_cpu_tree_metrics(row, mode.context.font, node, budget_ms)
      gui.add(row)
    end

    private def self.build_tree_disclosure(mode : ProfilerMode, node : CpuTreeNode, expanded : Bool) : Garnet::Entity
      slot = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(14_f32), height: L::Length.points(14_f32), shrink: 0_f32),
      ))
      return slot unless node.expandable?

      slot << U::Icon.new(expanded ? DISCLOSURE_DOWN : DISCLOSURE_RIGHT, :muted)
      slot << U::Interactive.new
      slot << U::CursorHint.new(:hand)
      slot << U::Semantics.new(:button, "#{expanded ? "Collapse" : "Expand"} #{node.label}",
        test_id: "profiler-tree-toggle:#{node.id}")
      slot[U::Interactive].state.on(:click) do |event|
        event.stop_propagation
        event.defer { mode.toggle_tree_node(node.id, expanded) }
      end
      slot
    end

    private def self.append_cpu_tree_metrics(
      row : Garnet::Entity,
      font : Garnet::Text::FontFamily,
      node : CpuTreeNode,
      budget_ms : Float64,
    ) : Nil
      has_time = node.total_ms > 0.0
      bar_col = has_time ? severity_color(node.total_ms, budget_ms * 0.5) : MUTED
      row << metric_bar(has_time ? node.share : 0.0, has_time ? bar_col : CanvasDraw::DIM_NA, 120_f32)

      ms_text = has_time ? format_ms(node.total_ms) : "#{node.calls}x"
      row << U::Widgets.label(U::Label.new(ms_text, font, 11.5_f32, bar_col),
        U::Style.new(layout: L::Style.new(width: L::Length.points(68_f32), shrink: 0_f32), clip: true))

      pct_text = has_time ? "#{(node.share * 100.0).round(1)}%" : "—"
      row << U::Widgets.label(U::Label.new(pct_text, font, 10.5_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(44_f32), shrink: 0_f32), clip: true))
    end

    # Renders the floating mouse-following hover popover contents.
    def self.populate_hover_popover(popover : Garnet::Entity, font : Garnet::Text::FontFamily, tip : HoverTip) : Nil
      popover.children.to_a.each(&.kill!)
      UI.build(popover, font, text_size: 11.5_f32, text_color: FG) do |gui|
        gui.row(gap: 6_f32, align: :center, shrink: 0_f32) do
          gui.add(U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(4_f32), height: L::Length.points(13_f32), shrink: 0_f32),
            background: tip.accent,
          )))
          label(gui, tip.title, size: 12_f32, color: FG, test_id: "profiler-hover-title")
        end
        tip.lines.each_with_index do |line, idx|
          label(gui, line, size: 11_f32, color: MUTED, test_id: "profiler-hover-line:#{idx}")
        end
      end
    end

    private def self.build_gpu_header(
      gui : U::Builder,
      session : Garnet::Profile::Session?,
      gpu_passes : Array(GpuPassItem),
      budget_ms : Float64,
      vram_bytes : Float64 = 0.0,
    ) : Nil
      total_gpu_ms = gpu_passes.compact_map(&.gpu_ms).sum
      has_timers = gpu_passes.any? { |pass| !pass.gpu_ms.nil? }
      total_draws = gpu_passes.sum(&.draws)
      total_instances = gpu_passes.sum(&.instances)
      total_tris = gpu_passes.sum(&.triangles)
      backend = session.try(&.meta["backend"]?.try(&.as_s?)) || "GPU"

      gui.row(gap: 10_f32, shrink: 0_f32, align: :center) do
        label(gui, "GPU Execution", size: 12.5_f32, color: ORANGE, test_id: "profiler-gpu-heading")
        label(gui, "Async Pipeline · #{backend}", size: 11_f32, color: MUTED, test_id: "profiler-gpu-backend")
        if has_timers
          gpu_col = severity_color(total_gpu_ms, budget_ms)
          label(gui, "#{format_ms(total_gpu_ms)} GPU", size: 11.5_f32, color: gpu_col, test_id: "profiler-gpu-total")
        else
          label(gui, "No hardware GPU timers", size: 11_f32, color: MUTED, test_id: "profiler-gpu-total")
        end

        gui.add(U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32))))

        res_parts = ["#{gpu_passes.size} #{gpu_passes.size == 1 ? "pass" : "passes"}", "#{total_draws} draws"]
        res_parts << "#{total_instances} inst" if total_instances > 0
        res_parts << "#{format_count(total_tris)} tris" if total_tris > 0
        res_parts << "VRAM #{(vram_bytes / (1024.0 * 1024.0)).round(1)} MB" if vram_bytes > 0.0
        label(gui, res_parts.join(" · "), size: 11_f32, color: MUTED, test_id: "profiler-gpu-resources")
      end
    end

    private def self.build_selected_gpu_callout(
      gui : U::Builder,
      mode : ProfilerMode,
      pass : GpuPassItem,
      total_gpu_ms : Float64,
      budget_ms : Float64,
    ) : Nil
      parts = ["##{pass.index + 1} #{pass.name}"]
      if gpu_ms = pass.gpu_ms
        pct = total_gpu_ms > 0.0 ? (gpu_ms / total_gpu_ms * 100.0).clamp(0.0, 100.0).round(1) : 0.0
        parts << "GPU #{format_ms(gpu_ms)} (#{pct}%)"
      else
        parts << "GPU time n/a"
      end
      parts << "CPU submit #{format_ms(pass.cpu_ms)}" if pass.cpu_ms > 0.0
      if dump = pass.dump
        detail = format_pass_detail(dump, include_target: true)
        parts << detail unless detail.empty?
      else
        parts << format_pass_geometry(pass) unless pass.draws == 0 && pass.triangles == 0
      end

      gui.row(gap: 8_f32, shrink: 0_f32, align: :center) do
        col = severity_color(pass.gpu_ms || pass.cpu_ms, budget_ms * 0.5)
        label(gui, parts.join(" · "), size: 11.5_f32, color: col, test_id: "profiler-selected-gpu-pass")
        button(gui, "Clear", test_id: "profiler-clear-gpu-selection") { mode.clear_gpu_selection }
      end
      if (dump = pass.dump) && !dump.materials.empty?
        build_material_breakdown(gui, dump.materials)
      end
    end

    private def self.build_material_breakdown(gui : U::Builder, materials : Array(Garnet::Graphics::MaterialBucket)) : Nil
      total_tris = {materials.sum(&.triangles), 1_i64}.max
      gui.row(gap: 10_f32, shrink: 0_f32, wrap: true, align: :center) do
        label(gui, "Shaders / Materials:", size: 11_f32, color: MUTED)
        materials.first(6).each do |bucket|
          share = (bucket.triangles.to_f64 / total_tris * 100.0).round(0).to_i
          label(gui, "#{bucket.name} (#{bucket.draws}d, #{format_count(bucket.triangles)}t · #{share}%)",
            size: 11_f32, color: FG, test_id: "profiler-material:#{bucket.name}")
        end
      end
    end

    private def self.build_gpu_table_header(gui : U::Builder, mode : ProfilerMode) : Nil
      row = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 8_f32, padding: 3_f32, align: :center, shrink: 0_f32),
        background: HDR_BG,
      ))
      row << U::Widgets.label(U::Label.new("GPU Pass & Target / Stages", mode.context.font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(grow: 1_f32, shrink: 1_f32)))
      row << U::Widgets.label(U::Label.new("Geometry", mode.context.font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(140_f32), shrink: 0_f32)))
      row << U::Widgets.label(U::Label.new("CPU Submit", mode.context.font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(72_f32), shrink: 0_f32)))
      row << U::Widgets.label(U::Label.new("GPU Time", mode.context.font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(178_f32), shrink: 0_f32)))
      row << U::Widgets.label(U::Label.new("%", mode.context.font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(44_f32), shrink: 0_f32)))
      gui.add(row)
    end

    private def self.sort_gpu_passes(passes : Array(GpuPassItem), has_timers : Bool) : Array(GpuPassItem)
      if has_timers
        passes.sort_by { |pass| -(pass.gpu_ms || -1.0) }
      else
        passes.sort_by { |pass| {-pass.draws, -pass.triangles} }
      end
    end

    private def self.build_gpu_row(
      gui : U::Builder,
      mode : ProfilerMode,
      pass : GpuPassItem,
      idx : Int32,
      total_gpu_ms : Float64,
      budget_ms : Float64,
    ) : Nil
      selected = mode.selected_gpu_pass_index == pass.index
      row_bg = selected ? SEL_BG : (idx.even? ? ROW_BG : CanvasDraw::BG_DARK)
      row = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 8_f32, padding: 4_f32, align: :center, shrink: 0_f32),
        background: row_bg,
      ))
      row << U::Interactive.new
      row << U::CursorHint.new(:hand)
      row << U::Semantics.new(:button, pass.name, test_id: "profiler-gpu-row:#{idx}")
      row[U::Interactive].state.on(:click) do |event|
        event.defer { mode.select_gpu_pass(pass.index) }
      end

      row << U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(4_f32), height: L::Length.points(14_f32), shrink: 0_f32),
        background: GpuQueueCanvasState.pass_color(pass.name),
      ))

      subtitle = gpu_row_subtitle(pass)
      name_text = subtitle ? "##{pass.index + 1} #{pass.name}  (#{subtitle})" : "##{pass.index + 1} #{pass.name}"
      row << U::Widgets.label(U::Label.new(name_text, mode.context.font, 11.5_f32, FG),
        U::Style.new(layout: L::Style.new(grow: 1_f32, shrink: 1_f32), clip: true))

      row << U::Widgets.label(U::Label.new(format_pass_geometry(pass), mode.context.font, 10.5_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(140_f32), shrink: 0_f32), clip: true))

      append_gpu_timing_columns(row, mode.context.font, pass, total_gpu_ms, budget_ms)
      gui.add(row)
    end

    private def self.append_gpu_timing_columns(
      row : Garnet::Entity,
      font : Garnet::Text::FontFamily,
      pass : GpuPassItem,
      total_gpu_ms : Float64,
      budget_ms : Float64,
    ) : Nil
      cpu_text = pass.cpu_ms > 0.0 ? format_ms(pass.cpu_ms) : "—"
      row << U::Widgets.label(U::Label.new(cpu_text, font, 10.5_f32, CYAN),
        U::Style.new(layout: L::Style.new(width: L::Length.points(72_f32), shrink: 0_f32), clip: true))

      gpu_ms = pass.gpu_ms
      share = gpu_ms && total_gpu_ms > 0.0 ? (gpu_ms / total_gpu_ms).clamp(0.0, 1.0) : 0.0
      bar_col = gpu_ms ? severity_color(gpu_ms, budget_ms * 0.5) : MUTED
      row << metric_bar(share, gpu_ms ? ORANGE : CanvasDraw::DIM_NA, 102_f32)

      gpu_text = gpu_ms ? format_ms(gpu_ms) : "n/a"
      row << U::Widgets.label(U::Label.new(gpu_text, font, 11.5_f32, bar_col),
        U::Style.new(layout: L::Style.new(width: L::Length.points(68_f32), shrink: 0_f32), clip: true))

      pct_text = gpu_ms && total_gpu_ms > 0.0 ? "#{(share * 100.0).round(1)}%" : "—"
      row << U::Widgets.label(U::Label.new(pct_text, font, 10.5_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(44_f32), shrink: 0_f32), clip: true))
    end

    private def self.gpu_row_subtitle(pass : GpuPassItem) : String?
      dump = pass.dump || return
      parts = [] of String
      if target = format_pass_target(dump)
        parts << target
      end
      if (vtx = dump.vertex_gpu_milliseconds) && (frag = dump.fragment_gpu_milliseconds)
        parts << "vtx #{format_ms(vtx)} / frag #{format_ms(frag)}"
      end
      if (od = dump.overdraw) && od > 0.05
        parts << "#{od}x overdraw"
      end
      parts.empty? ? nil : parts.join(" · ")
    end

    private def self.format_pass_detail(dump : Garnet::Graphics::RenderPassDump, *, include_target : Bool) : String
      parts = [] of String
      if include_target && (target_info = format_pass_target(dump))
        parts << target_info
      end
      if (vtx = dump.vertex_gpu_milliseconds) && (frag = dump.fragment_gpu_milliseconds)
        parts << "vtx #{format_ms(vtx)} / frag #{format_ms(frag)}"
      end
      if (od = dump.overdraw) && od > 0.05
        parts << "#{od}x overdraw"
      end
      parts << "#{dump.draws} draws" if dump.draws > 0
      parts << "#{dump.instances} inst" if dump.instances > 0
      parts << "#{format_count(dump.triangles)} tris" if dump.triangles > 0
      parts.join(" · ")
    end

    private def self.format_pass_target(dump : Garnet::Graphics::RenderPassDump) : String?
      return unless dump.width > 0 && dump.height > 0
      msaa = dump.msaa > 1 ? " #{dump.msaa}x" : ""
      "#{dump.width}x#{dump.height}#{msaa} #{dump.format}"
    end

    private def self.format_pass_geometry(pass : GpuPassItem) : String
      parts = [] of String
      parts << "#{pass.draws}d" if pass.draws > 0
      parts << "#{pass.instances}i" if pass.instances > 0
      parts << "#{format_count(pass.triangles)} tris" if pass.triangles > 0
      parts.empty? ? "—" : parts.join(" · ")
    end

    private def self.metric_bar(share : Float64, color : Garnet::Color, width : Float32) : Garnet::Entity
      bar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(width), height: L::Length.points(10_f32), shrink: 0_f32),
      ))
      bar << U::ContentPaint.new do |canvas, box_w, box_h|
        CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, box_w, box_h, CanvasDraw::BG_LANE)
        if share > 0.0
          fill_w = (share * box_w).to_f32.clamp(2_f32, box_w)
          CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, fill_w, box_h, color)
        end
      end
      bar
    end

    def self.severity_color(ms : Float64, threshold_ms : Float64) : Garnet::Color
      if ms >= threshold_ms
        RED
      elsif ms >= threshold_ms * 0.5
        AMBER
      else
        FG
      end
    end

    def self.format_ms(ms : Float64) : String
      if ms < 0.1
        "#{(ms * 1000.0).round(0).to_i} us"
      else
        "#{ms.round(2)} ms"
      end
    end

    def self.format_count(value : Int64) : String
      if value >= 1_000_000
        "#{(value / 1_000_000.0).round(1)}M"
      elsif value >= 1_000
        "#{(value / 1_000.0).round(1)}k"
      else
        value.to_s
      end
    end
  end
end
