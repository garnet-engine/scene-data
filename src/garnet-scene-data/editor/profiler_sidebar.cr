require "garnet-ui"
require "./profiler_snapshots"
require "./profiler_panels"

module Garnet::Editor::Profiler
  # Builds the collapsible left `Snapshots` sidebar, the active comparison
  # banner, and the dedicated `Diff` sub-tab for `ProfilerMode`.
  module SidebarPanels
    private alias U = Garnet::UI
    private alias L = Garnet::Layout

    SIDEBAR_BG     = Garnet::Color.hex(0x262a30)
    SIDEBAR_HEADER = Garnet::Color.hex(0x1e2228)
    SIDEBAR_BORDER = Garnet::Color.hex(0x3b424d)
    CARD_BG        = Garnet::Color.hex(0x1e2228)
    CARD_HOVER     = Garnet::Color.hex(0x2d333d)
    CARD_ACTIVE    = Garnet::Color.hex(0x2a2f38)
    ORANGE_ACCENT  = Garnet::Color.hex(0xf6b47c)
    CYAN_ACCENT    = CanvasDraw::CYAN
    FG             = Panels::FG
    MUTED          = Panels::MUTED
    GREEN          = Panels::GREEN
    AMBER          = Panels::AMBER
    RED            = Panels::RED

    SIDEBAR_LEFT_OPEN = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0); path.line_to(14, 0); path.line_to(14, 12); path.line_to(0, 12); path.close
      path.move_to(6, 2); path.line_to(6, 10); path.line_to(12, 10); path.line_to(12, 2); path.close
    end

    SIDEBAR_LEFT_CLOSED = Garnet::Vector::Path.build do |path|
      path.move_to(0, 0); path.line_to(14, 0); path.line_to(14, 12); path.line_to(0, 12); path.close
      path.move_to(2, 2); path.line_to(2, 10); path.line_to(4, 10); path.line_to(4, 2); path.close
      path.move_to(6, 2); path.line_to(6, 10); path.line_to(12, 10); path.line_to(12, 2); path.close
    end

    # Crisp vector download icon (arrow pointing down into a tray) for Export Perfetto.
    DOWNLOAD_ICON = Garnet::Vector::Path.build do |path|
      # Vertical arrow shaft + chevron head
      path.move_to(6, 1); path.line_to(8, 1); path.line_to(8, 7.2_f32)
      path.line_to(10.6_f32, 4.8_f32); path.line_to(12, 6.1_f32)
      path.line_to(7, 10.6_f32); path.line_to(2, 6.1_f32)
      path.line_to(3.4_f32, 4.8_f32); path.line_to(6, 7.2_f32); path.close
      # Bottom tray bar
      path.move_to(1, 10.5_f32); path.line_to(2.6_f32, 10.5_f32); path.line_to(2.6_f32, 12.2_f32)
      path.line_to(11.4_f32, 12.2_f32); path.line_to(11.4_f32, 10.5_f32); path.line_to(13, 10.5_f32)
      path.line_to(13, 13.8_f32); path.line_to(1, 13.8_f32); path.close
    end

    # Builds the fixed sidebar header bar matching Scenes (`Hierarchy`),
    # Assets (`Folders`), and Code (`Files`) with a 2px orange bottom line.
    def self.build_header(
      font : Garnet::Text::FontFamily,
      count : Int32,
      &on_collapse : ->
    ) : Garnet::Entity
      header = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(36_f32),
          padding: 3_f32, gap: 3_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      header << U::BoxStyle.new(fill: SIDEBAR_HEADER, bottom: U::Border.new(1_f32, SIDEBAR_BORDER))

      collapse_btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(26_f32),
          padding: 6_f32, shrink: 0_f32),
        clip: true, rounded_clip: false))
      collapse_btn << U::Icon.new(SIDEBAR_LEFT_OPEN, MUTED)
      collapse_btn << U::Semantics.new(:button, "Collapse Snapshots", test_id: "toggle:snapshots")
      collapse_btn << U::CursorHint.new(:hand)
      cstate = collapse_btn[U::Interactive].state
      U.bind(collapse_btn, U::Bind.apply(-> { {cstate.hovered?, cstate.pressed?} }, -> { cstate.revision }) do |node, (hovered, pressed)|
        fill = pressed ? SIDEBAR_BORDER : (hovered ? SIDEBAR_BG : nil)
        node << U::BoxStyle.new(fill: fill, radius: 4_f32)
      end)
      cstate.on(:click) do |event|
        event.defer { on_collapse.call; nil }
      end
      header << collapse_btn

      title = count > 0 ? "Snapshots (#{count})" : "Snapshots"
      tab = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(height: L::Length.points(30_f32), padding: 5_f32,
          align: :center, justify: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      tab << U::BoxStyle.new(fill: SIDEBAR_BG, bottom: U::Border.new(2_f32, ORANGE_ACCENT))
      tab << U::Semantics.new(:tab, "Snapshots", test_id: "profiler-snapshots-tab")
      tab << U::Widgets.label(U::Label.new(title, font, 14_f32, FG),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      header << tab
      header
    end

    # Builds the expand button placed in the main area toolbar while the
    # Snapshots sidebar is collapsed.
    def self.build_expand_button(sidebar : Garnet::Entity, &on_expand : ->) : Garnet::Entity
      btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(26_f32),
          padding: 6_f32, shrink: 0_f32, display: !sidebar[U::Collapsed]?.nil?),
        clip: true, rounded_clip: false))
      btn << U::Icon.new(SIDEBAR_LEFT_CLOSED, MUTED)
      btn << U::Semantics.new(:button, "Expand Snapshots", test_id: "toggle:snapshots")
      btn << U::CursorHint.new(:hand)
      state = btn[U::Interactive].state
      U.bind(btn, U::Bind.apply(-> { {state.hovered?, state.pressed?} }, -> { state.revision }) do |node, (hovered, pressed)|
        fill = pressed ? SIDEBAR_BORDER : (hovered ? SIDEBAR_BG : nil)
        node << U::BoxStyle.new(fill: fill, radius: 4_f32)
      end)
      state.on(:click) do |event|
        event.defer { on_expand.call; nil }
      end
      btn
    end

    # Compact download icon button for exporting the active profile as Perfetto JSON.
    def self.build_export_button(&on_export : ->) : Garnet::Entity
      btn = U::Widgets.button(style: U::Style.new(
        layout: L::Style.new(width: L::Length.points(26_f32), height: L::Length.points(24_f32),
          padding: 5_f32, align: :center, justify: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      btn << U::Icon.new(DOWNLOAD_ICON, FG)
      btn << U::Semantics.new(:button, "Export Perfetto Trace (.json)", test_id: "profiler-export-perfetto")
      btn << U::CursorHint.new(:hand)
      btn << Garnet::Editor::Button.new
      state = btn[U::Interactive].state
      state.on(:click) do |event|
        event.defer { on_export.call; nil }
      end
      btn
    end

    # Populates the action strip + scrollable snapshot list inside the sidebar body.
    def self.populate_sidebar_list(
      container : Garnet::Entity,
      mode : ProfilerMode,
      workspace : Workspace,
      entries : Array(ProfileSnapshotEntry),
      budget_ms : Float64,
    ) : Nil
      font = mode.context.font
      active_path = workspace.profile_session_path || workspace.last_saved_preview_profile_path
      baseline_path = workspace.baseline_profile_path
      filter_query = mode.snapshot_filter_query.strip.downcase

      filtered = if filter_query.empty?
                   entries
                 else
                   entries.select do |entry|
                     entry.display_name.downcase.includes?(filter_query) ||
                       entry.filename.downcase.includes?(filter_query) ||
                       entry.source.downcase.includes?(filter_query)
                   end
                 end

      if mode.importing_path?
        container << build_import_path_card(font, mode)
      end

      if filtered.empty?
        msg = entries.empty? ? "No snapshots yet.\nClick Record, Import…, or run Preview + Profile." : "No snapshots match \"#{mode.snapshot_filter_query}\"."
        empty = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(padding: 12_f32, align: :center, justify: :center, shrink: 0_f32),
          clip: true, rounded_clip: false))
        empty << U::Widgets.label(U::Label.new(msg, font, 11.5_f32, MUTED),
          U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
        empty << U::Semantics.new(:status, msg, test_id: "profiler-snapshots-empty")
        container << empty
        return
      end

      filtered.each do |entry|
        is_active = active_path == entry.path && !workspace.active_profile_session.nil?
        is_baseline = baseline_path == entry.path
        container << build_snapshot_card(font, mode, entry, is_active, is_baseline, budget_ms)
      end
    end

    private def self.build_import_path_card(font : Garnet::Text::FontFamily, mode : ProfilerMode) : Garnet::Entity
      card = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, padding: 8_f32, gap: 6_f32, shrink: 0_f32),
        clip: true, rounded_clip: false))
      card << U::BoxStyle.new(fill: CARD_BG, radius: 5_f32, border: U::Border.new(1_f32, ORANGE_ACCENT))
      card << U::Semantics.new(:status, "Import Profile Path", test_id: "profiler-import-card")

      card << U::Widgets.label(U::Label.new("Import .gprof path", font, 11_f32, FG),
        U::Style.new(layout: L::Style.new(shrink: 0_f32)))

      field_box = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, height: L::Length.points(26_f32), padding: 3_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      field_box << U::BoxStyle.new(fill: CanvasDraw::BG_DARK, radius: 4_f32, border: U::Border.new(1_f32, SIDEBAR_BORDER))
      input = U::Widgets.text_field(mode.import_path_field, U::Style.new(
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32, height: L::Length.points(20_f32), padding: 2_f32),
        clip: true, rounded_clip: false))
      input << U::Semantics.new(:text_field, "Profile file path", test_id: "profiler-import-input")
      field_box << input
      card << field_box

      actions = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 6_f32, align: :center, shrink: 0_f32)))
      U.build(actions, font, text_size: 11_f32, text_color: FG) do |gui|
        Panels.button(gui, "Import", marked: true, test_id: "profiler-import-confirm") { mode.commit_import_path }
        Panels.button(gui, "Cancel", test_id: "profiler-import-cancel") { mode.cancel_import_path }
      end
      card << actions
      card
    end

    private def self.build_snapshot_card(
      font : Garnet::Text::FontFamily,
      mode : ProfilerMode,
      entry : ProfileSnapshotEntry,
      is_active : Bool,
      is_baseline : Bool,
      budget_ms : Float64,
    ) : Garnet::Entity
      card, editing, accent, left_w, base_fill = snapshot_card_style(mode, entry, is_active, is_baseline)

      if editing
        card << U::BoxStyle.new(
          fill: base_fill,
          radius: 5_f32,
          left: U::Border.new(left_w, accent),
          top: U::Border.new(1_f32, SIDEBAR_BORDER),
          right: U::Border.new(1_f32, SIDEBAR_BORDER),
          bottom: U::Border.new(1_f32, SIDEBAR_BORDER),
        )
      else
        card << U::CursorHint.new(:hand)
        card << U::Semantics.new(:button, entry.display_name, test_id: "profiler-snapshot:#{entry.filename}")
        state = card[U::Interactive].state
        U.bind(card, U::Bind.apply(-> { {state.hovered?, state.pressed?} }, -> { state.revision }) do |node, (hovered, pressed)|
          fill = pressed ? SIDEBAR_BORDER : (hovered ? CARD_HOVER : base_fill)
          node << U::BoxStyle.new(
            fill: fill,
            radius: 5_f32,
            left: U::Border.new(left_w, accent),
            top: U::Border.new(1_f32, SIDEBAR_BORDER),
            right: U::Border.new(1_f32, SIDEBAR_BORDER),
            bottom: U::Border.new(1_f32, SIDEBAR_BORDER),
          )
        end)
        path_ref = entry.path
        entry_ref = entry
        state.on(:click) do |event|
          event.defer { mode.open_session(path_ref); nil }
        end
        state.on(:context_menu) do |event|
          event.prevent_default
          event.defer { mode.open_snapshot_context_menu(card, entry_ref); nil }
        end
      end

      # Row 1: snapshot name (or inline rename input) + status badges
      if mode.renaming_path == entry.path
        card << build_rename_row(font, mode, entry)
      else
        top_row = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, gap: 5_f32, align: :center, shrink: 0_f32),
          clip: true, rounded_clip: false))
        if entry.pinned
          top_row << U::Widgets.label(U::Label.new("PIN", font, 9.5_f32, ORANGE_ACCENT),
            U::Style.new(layout: L::Style.new(shrink: 0_f32)))
        end
        top_row << U::Widgets.label(U::Label.new(entry.display_name, font, 12_f32, is_active ? Garnet::Color::WHITE : FG),
          U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true, rounded_clip: false))
        top_row << pill_badge(font, "Active", ORANGE_ACCENT) if is_active
        top_row << pill_badge(font, "Base", CYAN_ACCENT) if is_baseline
        card << top_row
      end

      # Row 2: exact capture date & time + source tag
      meta_row = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 6_f32, align: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      captured_at = format_exact_timestamp(entry.mtime_ms)
      meta_row << U::Widgets.label(U::Label.new(captured_at, font, 10.5_f32, MUTED),
        U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true, rounded_clip: false))
      meta_row << U::Widgets.label(U::Label.new(entry.source, font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(shrink: 0_f32), clip: true, rounded_clip: false))
      card << meta_row

      # Inline delete confirmation (only shown after choosing Delete from context menu)
      if mode.confirm_delete_path == entry.path
        confirm_row = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, gap: 5_f32, align: :center, shrink: 0_f32)))
        confirm_row << U::Widgets.label(U::Label.new("Delete snapshot?", font, 10.5_f32, RED),
          U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32)))
        path_del = entry.path
        confirm_row << tiny_chip(font, "Delete", danger: true, test_id: "profiler-snapshot-delete-confirm:#{entry.filename}") do
          mode.confirm_delete_snapshot(path_del)
        end
        confirm_row << tiny_chip(font, "Cancel", test_id: "profiler-snapshot-delete-cancel:#{entry.filename}") do
          mode.cancel_delete_snapshot
        end
        card << confirm_row
      end

      card
    end

    private def self.snapshot_card_style(mode, entry, is_active, is_baseline)
      editing = mode.renaming_path == entry.path || mode.confirm_delete_path == entry.path
      card = if editing
               U::Widgets.panel(U::Style.new(
                 layout: L::Style.new(direction: :column, padding: 8_f32, gap: 5_f32, shrink: 0_f32),
                 clip: true, rounded_clip: false))
             else
               U::Widgets.button(style: U::Style.new(
                 layout: L::Style.new(direction: :column, padding: 8_f32, gap: 4_f32, shrink: 0_f32),
                 clip: true, rounded_clip: false))
             end

      accent = if is_active
                 ORANGE_ACCENT
               elsif is_baseline
                 CYAN_ACCENT
               else
                 SIDEBAR_BORDER
               end
      left_w = (is_active || is_baseline) ? 3_f32 : 1_f32
      base_fill = is_active ? CARD_ACTIVE : CARD_BG
      {card, editing, accent, left_w, base_fill}
    end

    private def self.build_rename_row(
      font : Garnet::Text::FontFamily,
      mode : ProfilerMode,
      entry : ProfileSnapshotEntry,
    ) : Garnet::Entity
      row = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 4_f32, align: :center, shrink: 0_f32)))
      field_box = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, grow: 1_f32, min_width: 0_f32, basis: 0_f32,
          height: L::Length.points(24_f32), padding: 2_f32, align: :center),
        clip: true, rounded_clip: false))
      field_box << U::BoxStyle.new(fill: CanvasDraw::BG_DARK, radius: 3_f32, border: U::Border.new(1_f32, ORANGE_ACCENT))
      tf = U::Widgets.text_field(mode.rename_field, U::Style.new(
        layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32, height: L::Length.points(20_f32), padding: 2_f32),
        clip: true, rounded_clip: false))
      tf << U::Semantics.new(:text_field, "Snapshot name", test_id: "profiler-rename-input")
      field_box << tf
      row << field_box
      row << tiny_chip(font, "Save", active: true, test_id: "profiler-rename-save") { mode.commit_rename_snapshot }
      row << tiny_chip(font, "×", test_id: "profiler-rename-cancel") { mode.cancel_rename_snapshot }
      row
    end

    private def self.pill_badge(font : Garnet::Text::FontFamily, text : String, color : Garnet::Color) : Garnet::Entity
      box = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(height: L::Length.points(16_f32), padding: 3_f32, align: :center, justify: :center, shrink: 0_f32),
        clip: true, rounded_clip: false))
      box << U::BoxStyle.new(fill: color.with_alpha(0.18_f32), radius: 3_f32, border: U::Border.new(1_f32, color.with_alpha(0.45_f32)))
      box << U::Widgets.label(U::Label.new(text, font, 9.5_f32, color),
        U::Style.new(layout: L::Style.new(shrink: 0_f32)))
      box
    end

    private def self.tiny_chip(
      font : Garnet::Text::FontFamily,
      text : String,
      *,
      active : Bool = false,
      danger : Bool = false,
      accent : Garnet::Color = ORANGE_ACCENT,
      test_id : String,
      &action : ->
    ) : Garnet::Entity
      fg = if danger
             RED
           elsif active
             accent
           else
             MUTED
           end
      btn = U::Widgets.button(U::Label.new(text, font, 10_f32, fg),
        U::Style.new(layout: L::Style.new(height: L::Length.points(19_f32), padding: 3_f32,
          align: :center, justify: :center, shrink: 0_f32), clip: true, rounded_clip: false))
      btn << U::Semantics.new(:button, text, test_id: test_id)
      btn << U::CursorHint.new(:hand)
      state = btn[U::Interactive].state
      base_fill = active ? accent.with_alpha(0.16_f32) : SIDEBAR_BG
      border_col = danger ? RED.with_alpha(0.45_f32) : (active ? accent.with_alpha(0.55_f32) : SIDEBAR_BORDER)
      U.bind(btn, U::Bind.apply(-> { {state.hovered?, state.pressed?} }, -> { state.revision }) do |node, (hovered, pressed)|
        fill = pressed ? SIDEBAR_BORDER : (hovered ? CARD_HOVER : base_fill)
        node << U::BoxStyle.new(fill: fill, radius: 3_f32, border: U::Border.new(1_f32, border_col))
      end)
      state.on(:click) do |event|
        event.defer { action.call; nil }
      end
      btn
    end

    private def self.format_exact_timestamp(mtime_ms : Int64) : String
      return "Unknown capture time" if mtime_ms <= 0
      Time.unix_ms(mtime_ms).to_local.to_s("%b %-d, %Y · %H:%M:%S")
    end

    # Builds the top comparison summary banner when a baseline snapshot is loaded.
    def self.build_compare_banner(
      font : Garnet::Text::FontFamily,
      mode : ProfilerMode,
      comparison : ProfileComparison::Result,
    ) : Garnet::Entity
      bar = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 10_f32, padding: 6_f32, align: :center, wrap: true, shrink: 0_f32),
        clip: true, rounded_clip: false))
      bar << U::BoxStyle.new(
        fill: SIDEBAR_HEADER,
        radius: 4_f32,
        left: U::Border.new(3_f32, CYAN_ACCENT),
        top: U::Border.new(1_f32, SIDEBAR_BORDER),
        right: U::Border.new(1_f32, SIDEBAR_BORDER),
        bottom: U::Border.new(1_f32, SIDEBAR_BORDER),
      )
      bar << U::Semantics.new(:status, "Comparison: #{comparison.baseline_label} -> #{comparison.current_label}",
        test_id: "profiler-compare-banner")

      U.build(bar, font, text_size: 11.5_f32, text_color: FG) do |gui|
        Panels.label(gui, "Comparing:", size: 11_f32, color: CYAN_ACCENT)
        Panels.label(gui, "#{comparison.baseline_label}  ->  #{comparison.current_label}", size: 11.5_f32, color: FG,
          test_id: "profiler-compare-labels")

        frame_d = comparison.frame_ms
        Panels.label(gui, "Frame p95 #{format_signed_ms(frame_d.p95_delta)} (#{format_signed_pct(frame_d.percent_change)})",
          size: 11.5_f32, color: delta_color(frame_d.p95_delta, frame_d.regression), test_id: "profiler-compare-frame-delta")

        if gpu_d = comparison.gpu_ms
          Panels.label(gui, "GPU p95 #{format_signed_ms(gpu_d.p95_delta)} (#{format_signed_pct(gpu_d.percent_change)})",
            size: 11.5_f32, color: delta_color(gpu_d.p95_delta, gpu_d.regression), test_id: "profiler-compare-gpu-delta")
        end

        gui.add(U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32))))

        unless mode.active_tab.diff?
          Panels.button(gui, "View Diff", marked: false, test_id: "profiler-compare-open-diff") do
            mode.select_tab(ProfilerMode::ViewTab::Diff)
          end
        end
        Panels.button(gui, "Swap", test_id: "profiler-compare-swap") { mode.swap_baseline }
        Panels.button(gui, "Clear", test_id: "profiler-compare-clear") { mode.clear_baseline }
      end
      bar
    end

    # Builds the dedicated Diff sub-tab comparing Baseline vs Current snapshots.
    def self.build_diff_panel(
      container : Garnet::Entity,
      mode : ProfilerMode,
      comparison : ProfileComparison::Result?,
    ) : Nil
      font = mode.context.font
      U.build(container, font, text_size: 12_f32, text_color: FG) do |gui|
        unless cmp = comparison
          Panels.label(gui, "Snapshot Comparison", size: 13_f32, color: FG, test_id: "profiler-diff-heading")
          Panels.label(gui, "Click 'Baseline' on any snapshot in the Snapshots sidebar, then select another snapshot to inspect KPI deltas, regressions, and per-system/pass diffs.",
            size: 11.5_f32, color: MUTED, test_id: "profiler-diff-empty")
          next
        end

        # Header row
        gui.row(gap: 8_f32, align: :center, shrink: 0_f32) do
          Panels.label(gui, "Snapshot Diff", size: 12.5_f32, color: CYAN_ACCENT, test_id: "profiler-diff-heading")
          Panels.label(gui, "#{cmp.baseline_label}  ->  #{cmp.current_label}", size: 11.5_f32, color: FG)
          gui.add(U::Widgets.panel(U::Style.new(layout: L::Style.new(grow: 1_f32))))
          reg_count = cmp.regressions.size
          verdict_text = reg_count > 0 ? "#{reg_count} regression#{reg_count == 1 ? "" : "s"}" : "No regressions"
          Panels.label(gui, verdict_text, size: 11.5_f32, color: reg_count > 0 ? RED : GREEN, test_id: "profiler-diff-verdict")
        end

        # KPI delta cards strip
        kpi_row = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, gap: 6_f32, wrap: true, shrink: 0_f32)))
        kpi_row << kpi_delta_card(font, "Frame p95", cmp.frame_ms.baseline_p95, cmp.frame_ms.current_p95,
          cmp.frame_ms.p95_delta, cmp.frame_ms.percent_change, "ms", cmp.frame_ms.regression, "profiler-diff-kpi:frame_p95")
        kpi_row << kpi_delta_card(font, "Frame p50", cmp.frame_ms.baseline_p50, cmp.frame_ms.current_p50,
          cmp.frame_ms.p50_delta, pct_delta(cmp.frame_ms.baseline_p50, cmp.frame_ms.current_p50), "ms",
          cmp.frame_ms.p50_delta > 0.5, "profiler-diff-kpi:frame_p50")
        kpi_row << kpi_delta_card(font, "CPU Work p95", cmp.work_ms.baseline_p95, cmp.work_ms.current_p95,
          cmp.work_ms.p95_delta, cmp.work_ms.percent_change, "ms", cmp.work_ms.regression, "profiler-diff-kpi:work_p95")
        if gpu_d = cmp.gpu_ms
          kpi_row << kpi_delta_card(font, "GPU p95", gpu_d.baseline_p95, gpu_d.current_p95,
            gpu_d.p95_delta, gpu_d.percent_change, "ms", gpu_d.regression, "profiler-diff-kpi:gpu_p95")
        end
        kpi_row << kpi_delta_card(font, "GC Pause p95", cmp.gc_pause_ms.baseline_p95, cmp.gc_pause_ms.current_p95,
          cmp.gc_pause_ms.p95_delta, cmp.gc_pause_ms.percent_change, "ms", cmp.gc_pause_ms.regression, "profiler-diff-kpi:gc_p95")
        kpi_row << kpi_delta_card(font, "Heap", cmp.heap_mb.baseline_p95, cmp.heap_mb.current_p95,
          cmp.heap_mb.p95_delta, cmp.heap_mb.percent_change, "MB", cmp.heap_mb.regression, "profiler-diff-kpi:heap_mb")
        kpi_row << kpi_delta_card(font, "Draws", cmp.draws.baseline_p95, cmp.draws.current_p95,
          cmp.draws.p95_delta, cmp.draws.percent_change, "", cmp.draws.regression, "profiler-diff-kpi:draws")
        gui.add(kpi_row)

        # Scrollable detailed diff sections
        scroll = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :column, grow: 1_f32, min_height: L::Length.points(0_f32), gap: 8_f32),
          clip: true))
        scroll << U::Scroll.new

        unless cmp.regressions.empty?
          reg_box = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(direction: :column, padding: 8_f32, gap: 3_f32, shrink: 0_f32)))
          reg_box << U::BoxStyle.new(fill: CARD_BG, radius: 4_f32,
            left: U::Border.new(3_f32, RED),
            top: U::Border.new(1_f32, SIDEBAR_BORDER),
            right: U::Border.new(1_f32, SIDEBAR_BORDER),
            bottom: U::Border.new(1_f32, SIDEBAR_BORDER))
          reg_box << U::Widgets.label(U::Label.new("Regressions Detected", font, 11.5_f32, RED),
            U::Style.new(layout: L::Style.new(shrink: 0_f32)))
          cmp.regressions.first(8).each do |note|
            reg_box << U::Widgets.label(U::Label.new("• #{note}", font, 11_f32, FG),
              U::Style.new(layout: L::Style.new(shrink: 0_f32)))
          end
          scroll << reg_box
        end

        unless cmp.passes_gpu.empty? && cmp.systems.empty?
          tables_row = U::Widgets.panel(U::Style.new(
            layout: L::Style.new(direction: :row, gap: 8_f32, shrink: 0_f32)))
          unless cmp.passes_gpu.empty?
            gpu_col = U::Widgets.panel(U::Style.new(
              layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, basis: 0_f32)))
            gpu_col << build_delta_table(font, "GPU Passes (p95)", cmp.passes_gpu, "gpu")
            tables_row << gpu_col
          end
          unless cmp.systems.empty?
            sys_col = U::Widgets.panel(U::Style.new(
              layout: L::Style.new(direction: :column, grow: 1_f32, min_width: 0_f32, basis: 0_f32)))
            sys_col << build_delta_table(font, "CPU Systems (p95)", cmp.systems, "sys")
            tables_row << sys_col
          end
          scroll << tables_row
        end
        unless cmp.passes_cpu.empty?
          scroll << build_delta_table(font, "Render CPU Submission (p95)", cmp.passes_cpu, "rcpu")
        end

        gui.add(scroll)
      end
    end

    private def self.kpi_delta_card(
      font : Garnet::Text::FontFamily,
      title : String,
      base_val : Float64,
      curr_val : Float64,
      delta : Float64,
      pct : Float64,
      unit : String,
      regressed : Bool,
      test_id : String,
    ) : Garnet::Entity
      col = delta_color(delta, regressed)
      card = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, padding: 5_f32, gap: 1_f32, min_width: L::Length.points(108_f32), shrink: 0_f32)))
      card << U::BoxStyle.new(fill: CARD_BG, radius: 4_f32,
        top: U::Border.new(2_f32, col),
        left: U::Border.new(1_f32, SIDEBAR_BORDER),
        right: U::Border.new(1_f32, SIDEBAR_BORDER),
        bottom: U::Border.new(1_f32, SIDEBAR_BORDER))
      suffix = unit.empty? ? "" : " #{unit}"
      delta_str = "#{delta >= 0 ? "+" : ""}#{delta.round(2)}#{suffix} (#{format_signed_pct(pct)})"
      card << U::Semantics.new(:status, "#{title}: #{base_val.round(2)} -> #{curr_val.round(2)} (#{delta_str})", test_id: test_id)
      card << U::Widgets.label(U::Label.new(title, font, 9.5_f32, MUTED),
        U::Style.new(layout: L::Style.new(shrink: 0_f32)))
      card << U::Widgets.label(U::Label.new("#{base_val.round(2)} -> #{curr_val.round(2)}#{suffix}", font, 11_f32, FG),
        U::Style.new(layout: L::Style.new(shrink: 0_f32)))
      card << U::Widgets.label(U::Label.new(delta_str, font, 10_f32, col),
        U::Style.new(layout: L::Style.new(shrink: 0_f32)))
      card
    end

    private def self.build_delta_table(
      font : Garnet::Text::FontFamily,
      heading : String,
      deltas : Array(MetricDelta),
      kind : String,
    ) : Garnet::Entity
      section = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :column, gap: 2_f32, shrink: 0_f32)))
      section << U::Widgets.label(U::Label.new(heading, font, 11.5_f32, FG),
        U::Style.new(layout: L::Style.new(padding: 2_f32, shrink: 0_f32)))

      hdr = U::Widgets.panel(U::Style.new(
        layout: L::Style.new(direction: :row, gap: 8_f32, padding: 4_f32, align: :center, shrink: 0_f32),
        background: SIDEBAR_HEADER))
      hdr << U::Widgets.label(U::Label.new("Name", font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(grow: 1_f32, shrink: 1_f32)))
      hdr << U::Widgets.label(U::Label.new("Baseline", font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(84_f32), shrink: 0_f32)))
      hdr << U::Widgets.label(U::Label.new("Current", font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(84_f32), shrink: 0_f32)))
      hdr << U::Widgets.label(U::Label.new("Delta", font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(92_f32), shrink: 0_f32)))
      hdr << U::Widgets.label(U::Label.new("%", font, 10_f32, MUTED),
        U::Style.new(layout: L::Style.new(width: L::Length.points(64_f32), shrink: 0_f32)))
      section << hdr

      sorted = deltas.sort_by { |diagnostic| -diagnostic.p95_delta.abs }
      sorted.first(24).each_with_index do |item, idx|
        row_bg = idx.even? ? Panels::ROW_BG : CanvasDraw::BG_DARK
        col = delta_color(item.p95_delta, item.regression)
        row = U::Widgets.panel(U::Style.new(
          layout: L::Style.new(direction: :row, gap: 8_f32, padding: 4_f32, align: :center, shrink: 0_f32),
          background: row_bg))
        row << U::Semantics.new(:status, "#{item.name}: #{item.baseline_p95.round(2)}ms -> #{item.current_p95.round(2)}ms (#{format_signed_ms(item.p95_delta)})",
          test_id: "profiler-diff-#{kind}:#{item.name}")
        row << U::Widgets.label(U::Label.new(item.name, font, 11.5_f32, FG),
          U::Style.new(layout: L::Style.new(grow: 1_f32, min_width: 0_f32, basis: 0_f32), clip: true))
        row << U::Widgets.label(U::Label.new(Panels.format_ms(item.baseline_p95), font, 11_f32, MUTED),
          U::Style.new(layout: L::Style.new(width: L::Length.points(84_f32), shrink: 0_f32)))
        row << U::Widgets.label(U::Label.new(Panels.format_ms(item.current_p95), font, 11_f32, FG),
          U::Style.new(layout: L::Style.new(width: L::Length.points(84_f32), shrink: 0_f32)))
        row << U::Widgets.label(U::Label.new(format_signed_ms(item.p95_delta), font, 11_f32, col),
          U::Style.new(layout: L::Style.new(width: L::Length.points(92_f32), shrink: 0_f32)))
        row << U::Widgets.label(U::Label.new(format_signed_pct(item.percent_change), font, 11_f32, col),
          U::Style.new(layout: L::Style.new(width: L::Length.points(64_f32), shrink: 0_f32)))
        section << row
      end

      section
    end

    def self.format_signed_ms(delta : Float64) : String
      sign = delta >= 0 ? "+" : ""
      "#{sign}#{delta.round(2)} ms"
    end

    def self.format_signed_pct(pct : Float64) : String
      sign = pct >= 0 ? "+" : ""
      "#{sign}#{pct.round(1)}%"
    end

    def self.delta_color(delta : Float64, regressed : Bool) : Garnet::Color
      return RED if regressed || delta > 0.25
      return GREEN if delta < -0.15
      MUTED
    end

    private def self.pct_delta(base : Float64, curr : Float64) : Float64
      return 0.0 if base <= 0.0001 && curr <= 0.0001
      return 100.0 if base <= 0.0001
      ((curr - base) / base * 100.0).round(2)
    end
  end
end
