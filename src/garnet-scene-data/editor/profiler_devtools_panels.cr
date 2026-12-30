require "garnet-ui"
require "./profiler_canvases"
require "./profiler_activity"
require "./profiler_panels"
require "./profiler_sidebar"

module Garnet::Editor::Profiler
  # Chrome DevTools-inspired bottom detail pane panels (`Summary`, `Bottom-Up`,
  # `Call Tree`, `Event Log`) plus the unified detail tab strip and grouping
  # menu. GPU execution continues to use Garnet's richer `Panels.build_gpu_panel`.
  module DevToolsPanels
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias G = Garnet::Graphics

    TAB_ACTIVE_ACCENT = Garnet::Color.hex(0xf08c4b)
    TAB_BAR_BG        = Garnet::Color.hex(0x1e2228)
    TABLE_HDR_BG      = Garnet::Color.hex(0x1e2228)
    TABLE_ROW_ALT     = Garnet::Color.hex(0x21252c)
    TABLE_ROW_SEL     = Garnet::Color.hex(0x2b3648)
    SELF_BAR_TINT     = Garnet::Color.srgb(0.45_f32, 0.42_f32, 0.72_f32, 0.34_f32)
    TOTAL_BAR_TINT    = Garnet::Color.srgb(0.84_f32, 0.64_f32, 0.28_f32, 0.28_f32)
    TRACK_PILL_BG     = Garnet::Color.srgb(0.18_f32, 0.29_f32, 0.44_f32)
    TRACK_PILL_BORDER = Garnet::Color.srgb(0.34_f32, 0.62_f32, 0.96_f32)

    MAX_ACTIVITY_ROWS = 120
    MAX_EVENT_ROWS    = 150

    private CHEVRON_RIGHT = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0)
      path.line_to(7, 3.5)
      path.line_to(0, 7)
      path.close
    end

    private CHEVRON_DOWN = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0)
      path.line_to(7, 0)
      path.line_to(3.5, 7)
      path.close
    end

    # Builds the Chrome DevTools-style bottom tab bar:
    # `Summary | Bottom-Up | Call Tree | Event Log | Audio | [Diff]`
    # with an optional active Execution Context scope pill and resource summary.
    def self.build_detail_tab_bar(
      container : Garnet::Entity,
      mode : ProfilerMode,
      comparison : ProfileComparison::Result?,
      selected_track_label : String?,
      resource_text : String?,
    ) : Nil
      UI.build(container, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |gui|
        gui.row(gap: 2_f32, align: :center, shrink: 0_f32) do
          font = mode.context.font
          add_tab_button(gui, font, "Summary", mode.active_tab.summary?, "profiler-tab-summary") do
            mode.select_tab(ProfilerMode::ViewTab::Summary)
          end
          add_tab_button(gui, font, "Bottom-Up", mode.active_tab.bottom_up?, "profiler-tab-bottom-up") do
            mode.select_tab(ProfilerMode::ViewTab::BottomUp)
          end
          add_tab_button(gui, font, "Call Tree", mode.active_tab.call_tree?, "profiler-tab-cpu") do
            mode.select_tab(ProfilerMode::ViewTab::CallTree)
          end
          add_tab_button(gui, font, "Event Log", mode.active_tab.event_log?, "profiler-tab-events") do
            mode.select_tab(ProfilerMode::ViewTab::EventLog)
          end
          add_tab_button(gui, font, "Audio", mode.active_tab.audio?, "profiler-tab-audio") do
            mode.select_tab(ProfilerMode::ViewTab::Audio)
          end
          if cmp = comparison
            diff_label = if cmp.regressions.empty?
                           "Diff #{SidebarPanels.format_signed_ms(cmp.frame_ms.p95_delta)}"
                         else
                           "Diff (#{cmp.regressions.size})"
                         end
            add_tab_button(gui, font, diff_label, mode.active_tab.diff?, "profiler-tab-diff") do
              mode.select_tab(ProfilerMode::ViewTab::Diff)
            end
          elsif mode.active_tab.diff?
            add_tab_button(gui, font, "Diff", true, "profiler-tab-diff") do
              mode.select_tab(ProfilerMode::ViewTab::Diff)
            end
          end
        end

        if track_name = selected_track_label
          pill = U::Widgets.button(style: U::Style.new(
            layout: L::Style.new(direction: :row, gap: 5_f32, padding: 4_f32, align: :center,
              height: L::Length.points(22_f32), shrink: 0_f32),
          ))
          pill[U::Interactive].state.on(:click) { |event| event.defer { mode.select_lane(nil) } }
          pill << U::BoxStyle.new(fill: TRACK_PILL_BG, radius: 4_f32, border: U::Border.new(1_f32, TRACK_PILL_BORDER))
          pill << U::CursorHint.new(:hand)
          pill << U::Semantics.new(:button, "Clear execution context filter: #{track_name}", test_id: "profiler-track-scope-clear")
          UI.build(pill, mode.context.font, text_size: 10.5_f32, text_color: Panels::FG) do |panel_group|
            Panels.label(panel_group, "Context: #{track_name}  ×", size: 10.5_f32, color: Panels::FG)
          end
          gui.add(pill)
        end

        gui.add(U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32))))

        if res = resource_text
          Panels.label(gui, res, size: 10.5_f32, color: Panels::MUTED, test_id: "profiler-frame-resources")
        end
      end
    end

    private def self.add_tab_button(gui : U::Builder, font : Garnet::Text::FontFamily, label : String, active : Bool, test_id : String, &block : ->) : Nil
      btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, justify: :center,
          height: L::Length.points(26_f32), padding: 6_f32, shrink: 0_f32),
      ))
      btn[U::Interactive].state.on(:click) { |event| event.defer { block.call } }
      btn << U::Semantics.new(:button, label, test_id: test_id)
      btn << U::CursorHint.new(:hand)
      btn << U::Current.new if active
      if active
        btn << U::BoxStyle.new(fill: :surface, bottom: U::Border.new(2_f32, TAB_ACTIVE_ACCENT))
      else
        btn << U::BoxStyle.new(fill: TAB_BAR_BG)
      end
      UI.build(btn, font, text_size: 11.5_f32, text_color: active ? Panels::FG : Panels::MUTED) do |button_group|
        button_group.label(label, size: 11.5_f32, color: active ? Panels::FG : Panels::MUTED, shrink: 0_f32)
      end
      gui.add(btn)
    end

    # Populates the filter/grouping controls alongside the persistent Filter
    # `TextField` (owned by `ProfilerMode` so typing never loses focus).
    def self.populate_filter_controls(
      left_slot : Garnet::Entity,
      right_slot : Garnet::Entity,
      mode : ProfilerMode,
      *,
      show_grouping : Bool,
      match_count : Int32,
    ) : Nil
      UI.build(left_slot, mode.context.font, text_size: 11_f32, text_color: Panels::FG) do |gui|
        Panels.button(gui, "Aa", marked: mode.activity_case_sensitive?, test_id: "profiler-filter-case") do
          mode.toggle_activity_case_sensitive
        end
        Panels.button(gui, ".*", marked: mode.activity_regex?, test_id: "profiler-filter-regex") do
          mode.toggle_activity_regex
        end
      end

      UI.build(right_slot, mode.context.font, text_size: 11_f32, text_color: Panels::FG) do |gui|
        if show_grouping
          grp_btn = U::Widgets.button(style: U::Style.new(
            layout: L::Style.new(direction: :row, gap: 6_f32, padding: 5_f32, align: :center,
              height: L::Length.points(24_f32), shrink: 0_f32),
          ))
          grp_btn[U::Interactive].state.on(:click) { |event| event.defer { mode.open_grouping_menu(grp_btn) } }
          grp_btn << U::Semantics.new(:button, mode.activity_grouping.label, test_id: "profiler-grouping-select")
          grp_btn << U::CursorHint.new(:hand)
          grp_btn << Garnet::Editor::Button.new
          grp_btn << U::Current.new unless mode.activity_grouping.none?
          UI.build(grp_btn, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |button_group|
            button_group.label(mode.activity_grouping.label, size: 11.5_f32, color: Panels::FG, shrink: 0_f32)
            chev = U::Widgets.panel(U::Style.new(
              layout: L::Style.new(width: L::Length.points(8_f32), height: L::Length.points(8_f32),
                align: :center, justify: :center, shrink: 0_f32),
            ))
            chev << U::Icon.new(CHEVRON_DOWN, Panels::MUTED)
            button_group.add(chev)
          end
          gui.add(grp_btn)
        end
        unless mode.activity_filter_query.empty?
          Panels.button(gui, "Clear", test_id: "profiler-filter-clear") { mode.clear_activity_filter }
        end
        Panels.label(gui, "#{match_count} items", size: 10.5_f32, color: Panels::MUTED, test_id: "profiler-activity-count")
      end
    end

    # Builds the Chrome DevTools-style `Summary` tab:
    # - Horizontal stacked category bar (`Scripting`, `Render`, `Physics`, `GPU`, `GC`, `Jobs`, `Idle`)
    # - Category timing table
    # - Selected span / GPU pass inspector OR frame stats + optional frame screenshot preview
    def self.build_summary_panel(
      container : Garnet::Entity,
      mode : ProfilerMode,
      timeline : Garnet::Profile::Timeline?,
      frame_sample : Garnet::Profile::FrameSample?,
      lanes : Array(RenderedLane),
      gpu_passes : Array(GpuPassItem),
      budget_ms : Float64,
      scope_vram : Float64,
      frame_texture : Garnet::Graphics::Texture?,
      selected_track_label : String?,
    ) : Nil
      total_ms = if timeline
                   {timeline.interval_ms, timeline.work_ms, 0.001}.max
                 elsif sample = frame_sample
                   {sample.interval_ns / 1e6, 0.001}.max
                 else
                   16.6
                 end
      breakdown = ActivityAnalyzer.build_summary_breakdown(lanes, gpu_passes, total_ms)

      UI.build(container, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |gui|
        # Top heading & stacked color bar.
        gui.row(gap: 8_f32, align: :center, shrink: 0_f32) do
          scope_note = selected_track_label ? "Summary · #{selected_track_label}" : "Summary"
          Panels.label(gui, scope_note, size: 12_f32, color: Panels::FG, test_id: "profiler-summary-heading")
          Panels.label(gui, "Total: #{Panels.format_ms(total_ms)}  (budget #{budget_ms.round(1)} ms)",
            size: 11_f32, color: Panels::MUTED, test_id: "profiler-summary-total")
        end

        bar_entity = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(height: L::Length.points(18_f32), shrink: 0_f32),
        ))
        bar_entity << U::Semantics.new(:status, "Category Breakdown Bar", test_id: "profiler-summary-bar")
        attach_breakdown_bar(bar_entity, breakdown)
        gui.add(bar_entity)

        # Two-column layout: category table on left, selected item / frame preview on right.
        gui.row(gap: 12_f32, grow: 1_f32, min_height: 0_f32) do
          left = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, basis: 0_f32, gap: 4_f32),
          ))
          UI.build(left, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |label_group|
            breakdown.each do |slice|
              label_group.row(gap: 8_f32, align: :center, shrink: 0_f32) do
                add_color_swatch(label_group, slice.color)
                Panels.label(label_group, slice.category, size: 11.5_f32, color: Panels::FG,
                  test_id: "profiler-summary-cat:#{slice.category}")
                label_group.add(U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32))))
                Panels.label(label_group, Panels.format_ms(slice.milliseconds), size: 11.5_f32, color: Panels::FG)
                Panels.label(label_group, "#{(slice.share * 100.0).round(1)}%", size: 11_f32, color: Panels::MUTED)
              end
            end
          end
          gui.add(left)

          right = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, basis: 0_f32, gap: 6_f32, padding: 8_f32),
          ))
          right << U::BoxStyle.new(fill: Panels::ROW_BG, radius: 4_f32, border: U::Border.new(1_f32, :border))
          build_summary_inspector(right, mode, timeline, frame_sample, gpu_passes, scope_vram, frame_texture)
          gui.add(right)
        end
      end
    end

    private def self.attach_breakdown_bar(entity : Garnet::Entity, breakdown : Array(CategoryBreakdown)) : Nil
      entity << U::ContentPaint.new do |canvas, width, height|
        CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
        CanvasDraw.stroke_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BORDER)
        total = breakdown.sum(&.milliseconds)
        next if total <= 0.0 || width <= 4_f32 || height <= 4_f32
        cx = 2_f32
        usable_w = width - 4_f32
        breakdown.each do |slice|
          seg_w = ((slice.milliseconds / total) * usable_w).to_f32
          next if seg_w < 1_f32
          CanvasDraw.fill_rect(canvas, cx, 2_f32, {seg_w, width - 2_f32 - cx}.min, height - 4_f32, slice.color)
          cx += seg_w
        end
      end
    end

    private def self.build_summary_inspector(
      container : Garnet::Entity,
      mode : ProfilerMode,
      timeline : Garnet::Profile::Timeline?,
      frame_sample : Garnet::Profile::FrameSample?,
      gpu_passes : Array(GpuPassItem),
      scope_vram : Float64,
      frame_texture : Garnet::Graphics::Texture?,
    ) : Nil
      UI.build(container, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |gui|
        if (pass_idx = mode.selected_gpu_pass_index) && (pass = gpu_passes.find { |item| item.index == pass_idx })
          add_gpu_pass_details(gui, pass)
        elsif sel = mode.selected_timeline_item
          Panels.label(gui, "Selected: #{sel.name}", size: 12_f32, color: Panels::CYAN, test_id: "profiler-summary-selected")
          Panels.label(gui, "Context: #{sel.lane_name}  ·  Phase: #{sel.phase}", size: 11_f32, color: Panels::MUTED)
          Panels.label(gui, "Duration: #{Panels.format_ms(sel.milliseconds)}  (#{sel.start_ms.round(2)} -> #{(sel.start_ms + sel.milliseconds).round(2)} ms)",
            size: 11_f32, color: Panels::FG)
          unless sel.stack.empty?
            Panels.label(gui, "Caller: #{sel.stack.first}", size: 10.5_f32, color: Panels::MUTED)
          end
        elsif sample = frame_sample
          Panels.label(gui, "Frame ##{sample.index} Details", size: 12_f32, color: Panels::FG)
          draws = gpu_passes.sum(&.draws)
          tris = gpu_passes.sum(&.triangles)
          heap_mb = (sample.heap_bytes / (1024.0 * 1024.0)).round(1)
          alloc_kb = (sample.allocated_bytes / 1024.0).round(0).to_i
          Panels.label(gui, "CPU Work: #{Panels.format_ms(sample.work_ns / 1e6)}  ·  Passes: #{gpu_passes.size} (#{draws} draws, #{CanvasDraw.format_count(tris)} tris)",
            size: 11_f32, color: Panels::MUTED)
          vram_str = scope_vram > 0.0 ? "  ·  VRAM: #{(scope_vram / (1024.0 * 1024.0)).round(1)} MB" : ""
          Panels.label(gui, "Heap: #{heap_mb} MB#{vram_str}  ·  Alloc: +#{alloc_kb} KB",
            size: 11_f32, color: Panels::MUTED)
        end

        add_frame_preview(gui, frame_texture)
      end
    end

    private def self.add_frame_preview(gui, frame_texture) : Nil
      if tex = frame_texture
        preview = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(height: L::Length.points(96_f32), shrink: 0_f32),
        ))
        preview << U::Semantics.new(:image, "Captured Frame Snapshot", test_id: "profiler-summary-frame-image")
        preview << U::ContentPaint.new do |canvas, width, height|
          CanvasDraw.fill_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BG_DARK)
          if tex.width > 0 && tex.height > 0 && width > 4_f32 && height > 4_f32
            scale = {(width - 4_f32) / tex.width, (height - 4_f32) / tex.height}.min
            dw = tex.width * scale
            dh = tex.height * scale
            canvas.save do
              canvas.translate((width - dw) * 0.5_f32, (height - dh) * 0.5_f32)
              canvas.draw_image(G::TextureRegion.new(tex), dw, dh)
            end
          end
          CanvasDraw.stroke_rect(canvas, 0_f32, 0_f32, width, height, CanvasDraw::BORDER)
        end
        gui.add(preview)
      end
    end

    private def self.add_gpu_pass_details(gui, pass) : Nil
      gpu_str = pass.gpu_ms.try { |duration_ms| Panels.format_ms(duration_ms) } || "n/a"
      detail_parts = ["Selected GPU Pass: ##{pass.index + 1} #{pass.name}", "GPU #{gpu_str}", "CPU submit #{Panels.format_ms(pass.cpu_ms)}"]
      if dump = pass.dump
        if dump.width > 0 && dump.height > 0
          msaa = dump.msaa > 1 ? " #{dump.msaa}x" : ""
          detail_parts << "#{dump.width}x#{dump.height}#{msaa} #{dump.format}"
        end
        if (vtx = dump.vertex_gpu_milliseconds) && (frag = dump.fragment_gpu_milliseconds)
          detail_parts << "vtx #{Panels.format_ms(vtx)} / frag #{Panels.format_ms(frag)}"
        end
        if (od = dump.overdraw) && od > 0.05
          detail_parts << "#{od}x overdraw"
        end
      end
      Panels.label(gui, detail_parts.join("  ·  "), size: 11.5_f32, color: Panels::ORANGE, test_id: "profiler-selected-gpu-pass")
      Panels.label(gui, "#{pass.draws} draws  ·  #{pass.instances} inst  ·  #{CanvasDraw.format_count(pass.triangles)} tris",
        size: 11_f32, color: Panels::MUTED)
      if (dump = pass.dump) && !dump.materials.empty?
        dump.materials.first(6).each do |mat|
          Panels.label(gui, "#{mat.name}  (#{mat.draws}d · #{mat.instances}i · #{CanvasDraw.format_count(mat.triangles)} tris)",
            size: 10.5_f32, color: Panels::FG, test_id: "profiler-material:#{mat.name}")
        end
      end
    end

    # Builds the Chrome DevTools-style `Bottom-Up` or `Call Tree` table with
    # a pinned non-scrolling header (`Self Time` | `Total Time` | `Activity`),
    # inline proportion bars, and conditional GPU columns when GPU is active.
    def self.build_activity_table(
      container : Garnet::Entity,
      mode : ProfilerMode,
      rows : Array(ActivityRow),
      *,
      empty_text : String,
      test_prefix : String,
      show_gpu_columns : Bool = false,
      scroll_position : U::ScrollPosition? = nil,
    ) : Nil
      UI.build(container, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |gui|
        # Pinned column header row (non-scrolling).
        hdr = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, gap: 6_f32, padding: 4_f32, align: :center, shrink: 0_f32),
        ))
        hdr << U::BoxStyle.new(fill: TABLE_HDR_BG, bottom: U::Border.new(1_f32, :border))
        UI.build(hdr, mode.context.font, text_size: 11_f32, text_color: Panels::MUTED) do |header_group|
          font = mode.context.font
          add_sort_column_header(header_group, font, "Self time", 118_f32, mode.activity_sort.self_time?, "profiler-sort-self") do
            mode.activity_sort = ActivitySort::SelfTime
          end
          add_sort_column_header(header_group, font, "Total time", 118_f32, mode.activity_sort.total_time?, "profiler-sort-total") do
            mode.activity_sort = ActivitySort::TotalTime
          end
          Panels.label(header_group, "Activity", size: 11_f32, color: Panels::MUTED)
          if show_gpu_columns
            header_group.add(U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32))))
            add_fixed_label(header_group, font, "Geometry", 172_f32, Panels::MUTED, test_id: "profiler-col-geometry")
            add_fixed_label(header_group, font, "CPU submit", 88_f32, Panels::MUTED, test_id: "profiler-col-cpu-submit")
          end
        end
        gui.add(hdr)

        # Scrollable value rows body (header stays pinned above).
        rows_scroll = Garnet::UI::Charts::PinnedTable.rows_scroll_view(gap: 2_f32)
        rows_scroll << U::Scroll.new(scroll_position) if scroll_position
        UI.build(rows_scroll, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |rows_group|
          if rows.empty?
            Panels.label(rows_group, empty_text, size: 11.5_f32, color: Panels::MUTED, test_id: "#{test_prefix}-empty")
            next
          end

          rendered = 0
          rows.each do |row|
            break if rendered >= MAX_ACTIVITY_ROWS
            rendered = render_activity_row(rows_group, mode, row, 0, rendered, test_prefix, show_gpu_columns)
          end
        end
        gui.add(rows_scroll)
      end
    end

    private def self.add_sort_column_header(
      gui : U::Builder,
      font : Garnet::Text::FontFamily,
      title : String,
      width : Float32,
      active : Bool,
      test_id : String,
      &block : ->
    ) : Nil
      btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(direction: :row, gap: 5_f32, align: :center, width: L::Length.points(width), shrink: 0_f32, padding: 2_f32),
      ))
      btn[U::Interactive].state.on(:click) { |event| event.defer { block.call } }
      btn << U::CursorHint.new(:hand)
      btn << U::Semantics.new(:button, "Sort by #{title}", test_id: test_id)
      UI.build(btn, font, text_size: 11_f32, text_color: active ? Panels::FG : Panels::MUTED) do |button_group|
        button_group.label(title, size: 11_f32, color: active ? Panels::FG : Panels::MUTED, shrink: 0_f32)
        if active
          chev = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(7_f32), height: L::Length.points(7_f32),
              align: :center, justify: :center, shrink: 0_f32),
          ))
          chev << U::Icon.new(CHEVRON_DOWN, Panels::FG)
          button_group.add(chev)
        end
      end
      gui.add(btn)
    end

    private def self.render_activity_row(
      gui : U::Builder,
      mode : ProfilerMode,
      row : ActivityRow,
      depth : Int32,
      rendered : Int32,
      test_prefix : String,
      show_gpu_columns : Bool = false,
    ) : Int32
      return rendered if rendered >= MAX_ACTIVITY_ROWS
      expanded = row.expandable? && mode.activity_expanded?(row)
      row_panel = build_activity_panel(mode, row, rendered, test_prefix)

      UI.build(row_panel, mode.context.font, text_size: 11_f32, text_color: Panels::FG) do |row_group|
        font = mode.context.font
        add_metric_bar_cell(row_group, font, row.self_ms, row.self_share, 118_f32, SELF_BAR_TINT)
        add_metric_bar_cell(row_group, font, row.total_ms, row.total_share, 118_f32, TOTAL_BAR_TINT)

        # Activity hierarchy cell: indentation + chevron + color square + label + detail.
        if depth > 0
          row_group.add(U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points((depth * 14).to_f32), shrink: 0_f32),
          )))
        end

        if row.expandable?
          toggle = U::Widgets.button(style: U::Style.new(
            layout: L::Style.new(width: L::Length.points(16_f32), height: L::Length.points(16_f32),
              align: :center, justify: :center, shrink: 0_f32),
          ))
          toggle[U::Interactive].state.on(:click) { |event| event.defer { mode.toggle_activity_node(row.id, expanded) } }
          toggle << U::CursorHint.new(:hand)
          toggle << U::Semantics.new(:button, expanded ? "Collapse #{row.label}" : "Expand #{row.label}",
            test_id: "#{test_prefix}-toggle:#{row.id}")
          chev = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(7_f32), height: L::Length.points(7_f32),
              align: :center, justify: :center, shrink: 0_f32),
          ))
          chev << U::Icon.new(expanded ? CHEVRON_DOWN : CHEVRON_RIGHT, Panels::MUTED)
          toggle << chev
          row_group.add(toggle)
        else
          row_group.add(U::Widgets.panel(U::Style.new(
            layout: L::Style.new(width: L::Length.points(16_f32), shrink: 0_f32),
          )))
        end

        add_color_swatch(row_group, row.color)
        title = row.calls > 1 ? "#{row.label}  (#{row.calls}×)" : row.label
        Panels.label(row_group, title, size: 11.5_f32, color: Panels::FG)
        if detail = row.detail
          Panels.label(row_group, detail, size: 10.5_f32, color: Panels::MUTED)
        end

        add_activity_gpu_columns(row_group, row, font) if show_gpu_columns
      end

      gui.add(row_panel)
      count = rendered + 1
      if expanded
        row.children.each do |child|
          break if count >= MAX_ACTIVITY_ROWS
          count = render_activity_row(gui, mode, child, depth + 1, count, test_prefix, show_gpu_columns)
        end
      end
      count
    end

    private def self.add_activity_gpu_columns(row_group, row, font) : Nil
      row_group.add(U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32))))
      add_fixed_label(row_group, font, row.geometry_summary, 172_f32, Panels::MUTED)
      cpu_text = row.cpu_submit_ms > 0.005 ? Panels.format_ms(row.cpu_submit_ms) : "—"
      cpu_col = row.cpu_submit_ms > 0.005 ? Panels::CYAN : Panels::MUTED
      add_fixed_label(row_group, font, cpu_text, 88_f32, cpu_col)
    end

    private def self.build_activity_panel(mode, row, rendered, test_prefix) : Garnet::Entity
      selected = if sel = row.selection
                   if sel.kind == :gpu && (sel_pass_idx = sel.pass_index)
                     sel_pass_idx == mode.selected_gpu_pass_index
                   else
                     sel == mode.selected_timeline_item
                   end
                 else
                   false
                 end

      row_panel = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 6_f32, padding: 3_f32, align: :center, shrink: 0_f32),
      ))
      row_bg = if selected
                 TABLE_ROW_SEL
               elsif rendered.odd?
                 TABLE_ROW_ALT
               else
                 Garnet::Color.srgb(0_f32, 0_f32, 0_f32, 0_f32)
               end
      row_panel << U::BoxStyle.new(fill: row_bg, radius: 2_f32)
      row_panel << U::Semantics.new(:button, row.label, test_id: "#{test_prefix}-row:#{row.id}")
      if sel = row.selection
        row_panel << U::CursorHint.new(:hand)
        row_panel << U::Interactive.new.tap do |comp|
          comp.state.on(:click) do |event|
            event.defer do
              if sel.kind == :gpu && (pass_idx = sel.pass_index)
                mode.select_gpu_pass(pass_idx)
              else
                mode.select_timeline_item(sel)
              end
            end
          end
        end
      end
      row_panel
    end

    # Renders a Chrome DevTools-style `0.2 ms   52.6%` cell with an inline
    # translucent proportion bar behind the numbers.
    private def self.add_metric_bar_cell(
      gui : U::Builder,
      font : Garnet::Text::FontFamily,
      ms : Float64,
      share : Float64,
      width : Float32,
      bar_color : Garnet::Color,
    ) : Nil
      cell = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, justify: :space_between,
          width: L::Length.points(width), height: L::Length.points(20_f32), padding: 3_f32, shrink: 0_f32),
        clip: true,
      ))
      clamped = share.clamp(0.0, 1.0).to_f32
      cell << U::ContentPaint.new do |canvas, canvas_width, canvas_height|
        if clamped > 0.005_f32
          bw = (canvas_width * clamped).clamp(2_f32, canvas_width)
          CanvasDraw.fill_rect(canvas, canvas_width - bw, 1_f32, bw, canvas_height - 2_f32, bar_color)
        end
      end
      UI.build(cell, font, text_size: 10.5_f32, text_color: Panels::FG) do |category_group|
        category_group.label(Panels.format_ms(ms), size: 10.5_f32, color: Panels::FG, shrink: 0_f32)
        category_group.label("#{(share * 100.0).round(1)}%", size: 10_f32, color: Panels::MUTED, shrink: 0_f32)
      end
      gui.add(cell)
    end

    private def self.add_color_swatch(gui : U::Builder, color : Garnet::Color) : Nil
      swatch = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(width: L::Length.points(9_f32), height: L::Length.points(9_f32), shrink: 0_f32),
      ))
      swatch << U::BoxStyle.new(fill: color, radius: 1.5_f32)
      gui.add(swatch)
    end

    EVENT_LOG_COLUMNS = [
      Garnet::UI::Charts::TableColumn.new("Start", width: 74_f32),
      Garnet::UI::Charts::TableColumn.new("Self time", width: 84_f32, default_desc: true),
      Garnet::UI::Charts::TableColumn.new("Total time", width: 84_f32, default_desc: true),
      Garnet::UI::Charts::TableColumn.new("Activity", grow: true),
      Garnet::UI::Charts::TableColumn.new("Execution Context", width: 150_f32),
    ]

    # Builds the sortable, pinned-header `Event Log` tab (`Start` | `Self Time` | `Total Time` | `Activity` | `Execution Context`).
    def self.build_event_log_panel(
      container : Garnet::Entity,
      mode : ProfilerMode,
      entries : Array(EventLogEntry),
      *,
      scroll_position : U::ScrollPosition? = nil,
    ) : Nil
      sorted = sorted_events(entries, mode)

      UI.build(container, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |gui|
        # Pinned sortable column header row (non-scrolling).
        hdr = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :column, shrink: 0_f32),
        ))
        hdr << U::BoxStyle.new(fill: TABLE_HDR_BG, bottom: U::Border.new(1_f32, :border))
        Garnet::UI::Charts::PinnedTable.populate_header(
          hdr, EVENT_LOG_COLUMNS,
          sort_col: mode.event_log_sort_col,
          sort_asc: mode.event_log_sort_asc?,
          font: mode.context.font,
          palette: Garnet::UI::Charts::Palette.dark,
          inset_x: 2_f32,
          row_padding: 3_f32,
          gap: 6_f32
        ) { |col| mode.toggle_event_log_sort(col) }
        gui.add(hdr)

        # Scrollable value rows body (header stays pinned above).
        rows_scroll = Garnet::UI::Charts::PinnedTable.rows_scroll_view(gap: 2_f32)
        rows_scroll << U::Scroll.new(scroll_position) if scroll_position
        UI.build(rows_scroll, mode.context.font, text_size: 11.5_f32, text_color: Panels::FG) do |rows_group|
          if sorted.empty?
            Panels.label(rows_group, "No events match the current filter.", size: 11.5_f32, color: Panels::MUTED, test_id: "profiler-events-empty")
            next
          end

          sorted.first(MAX_EVENT_ROWS).each_with_index do |entry, idx|
            selected = (!entry.selection.nil? && entry.selection == mode.selected_timeline_item) ||
                       (!entry.pass_index.nil? && entry.pass_index == mode.selected_gpu_pass_index)
            row = U::Widgets.panel(U::Style.new(
              layout: L::Style.new(direction: :row, gap: 6_f32, padding: 3_f32, align: :center, shrink: 0_f32),
            ))
            row_bg = if selected
                       TABLE_ROW_SEL
                     elsif idx.odd?
                       TABLE_ROW_ALT
                     else
                       Garnet::Color.srgb(0_f32, 0_f32, 0_f32, 0_f32)
                     end
            row << U::BoxStyle.new(fill: row_bg, radius: 2_f32)
            row << U::Semantics.new(:button, entry.label, test_id: "profiler-event-row:#{idx}")
            if sel = entry.selection
              row << U::CursorHint.new(:hand)
              row << U::Interactive.new.tap do |comp|
                comp.state.on(:click) { |event| event.defer { mode.select_timeline_item(sel) } }
              end
            elsif pass_idx = entry.pass_index
              row << U::CursorHint.new(:hand)
              row << U::Interactive.new.tap do |comp|
                comp.state.on(:click) { |event| event.defer { mode.select_gpu_pass(pass_idx) } }
              end
            end

            UI.build(row, mode.context.font, text_size: 11_f32, text_color: Panels::FG) do |row_group|
              font = mode.context.font
              add_fixed_label(row_group, font, "#{entry.start_ms.round(2)} ms", 74_f32, Panels::MUTED)
              add_fixed_label(row_group, font, Panels.format_ms(entry.self_ms), 84_f32, Panels::FG)
              add_fixed_label(row_group, font, Panels.format_ms(entry.total_ms), 84_f32, Panels::MUTED)
              add_color_swatch(row_group, entry.color)
              Panels.label(row_group, entry.label, size: 11.5_f32, color: Panels::FG)
              if detail = entry.detail
                Panels.label(row_group, detail, size: 10.5_f32, color: Panels::MUTED)
              end
              row_group.add(U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32))))
              add_fixed_label(row_group, font, entry.thread, 150_f32, Panels::MUTED)
            end
            rows_group.add(row)
          end
        end
        gui.add(rows_scroll)
      end
    end

    private def self.sorted_events(entries : Array(EventLogEntry), mode : ProfilerMode) : Array(EventLogEntry)
      entries.sort do |a, b|
        cmp = (case mode.event_log_sort_col
        when 1 then a.self_ms <=> b.self_ms
        when 2 then a.total_ms <=> b.total_ms
        when 3 then a.label.downcase <=> b.label.downcase
        when 4 then a.thread.downcase <=> b.thread.downcase
        else        a.start_ms <=> b.start_ms
        end) || 0
        cmp = (a.start_ms <=> b.start_ms) || 0 if cmp == 0
        mode.event_log_sort_asc? ? cmp : -cmp
      end
    end

    private def self.add_fixed_label(
      gui : U::Builder,
      font : Garnet::Text::FontFamily,
      text : String,
      width : Float32,
      color : Garnet::Color,
      *,
      test_id : String? = nil,
    ) : Nil
      box = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, align: :center, width: L::Length.points(width), shrink: 0_f32),
        clip: true,
      ))
      box << U::Semantics.new(:text, text, test_id: test_id) if test_id
      UI.build(box, font, text_size: 10.5_f32, text_color: color) do |button_group|
        button_group.label(text, size: 10.5_f32, color: color, shrink: 0_f32)
      end
      gui.add(box)
    end
  end
end
