require "garnet-ui"
require "./document_target"
require "./profiler_canvases"

module Garnet::Editor::Profiler
  # Helpers building the Right Details Inspector, Bottom Analysis Drawer tabs,
  # and Frame Debugger sub-view for `ProfilerMode`.
  module Panels
    private alias U = Garnet::UI
    private alias L = Garnet::Layout
    private alias G = Garnet::Graphics

    FG     = Garnet::Color.srgb(0.92_f32, 0.94_f32, 0.96_f32)
    MUTED  = Garnet::Color.srgb(0.62_f32, 0.67_f32, 0.74_f32)
    GREEN  = CanvasDraw::GREEN
    AMBER  = CanvasDraw::AMBER
    RED    = CanvasDraw::RED
    CYAN   = CanvasDraw::CYAN
    HEADER = Garnet::Color.srgb(0.15_f32, 0.18_f32, 0.23_f32)
    ROW_BG = Garnet::Color.srgb(0.12_f32, 0.14_f32, 0.18_f32)

    def self.label(gui : U::Builder, text : String, *, size : Float32 = 12_f32,
                   color : Garnet::Color = FG, test_id : String? = nil) : Garnet::Entity
      entity = gui.label(text, size: size, color: color, padding: 2_f32, shrink: 0_f32)
      entity << U::Semantics.new(:text, text, test_id: test_id)
      entity
    end

    def self.button(gui : U::Builder, text : String, *, marked : Bool = false,
                    test_id : String? = nil, &block : ->) : Garnet::Entity
      entity = gui.button(text, size: 11_f32, color: FG, height: 24_f32, padding: 4_f32, shrink: 0_f32) do |event|
        event.defer { block.call }
      end
      entity << U::Semantics.new(:button, text, test_id: test_id)
      entity << U::Current.new if marked
      entity
    end

    # Builds the sortable & searchable Systems table in the bottom drawer.
    def self.build_systems_tab(
      container : Garnet::Entity,
      mode : ProfilerMode,
      summary : Garnet::Profile::Summary?,
      live_systems : Array(JSON::Any),
    ) : Nil
      budget = mode.context.workspace.active_budget
      platform = mode.context.workspace.budget_platform
      UI.build(container, mode.context.font, text_size: 12_f32, text_color: FG) do |gui|
        build_systems_toolbar(gui, mode)
        if summary
          rows = filtered_sorted_systems(summary, mode, budget, platform)
          if rows.empty?
            label(gui, "No matching systems recorded", color: MUTED, test_id: "profiler-systems-empty")
          else
            rows.each do |sys|
              build_system_row(gui, mode, sys, budget.system_target(platform, sys.name))
            end
          end
          build_phases_and_jobs(gui, summary)
        elsif !live_systems.empty?
          build_live_systems_rows(gui, mode, live_systems)
        else
          label(gui, "Start Preview or open a .gprof session to inspect ECS systems", color: MUTED, test_id: "profiler-systems-empty")
        end
        build_editor_traces(gui, mode)
      end
    end

    private def self.build_systems_toolbar(gui : U::Builder, mode : ProfilerMode) : Nil
      gui.row(gap: 6_f32, shrink: 0_f32, wrap: true) do
        label(gui, "Filter:", color: MUTED)
        field = gui.text_field(mode.system_filter, size: 11_f32, width: 150_f32, height: 24_f32, shrink: 0_f32)
        field << U::Semantics.new(:text_field, "Filter systems", test_id: "profiler-systems-filter")
        mode.attach_filter_field(field)
        [{"name", "Name"}, {"mean", "Mean"}, {"p95", "p95"}, {"p99", "p99"}, {"max", "Max"}, {"budget", "Budget"}].each do |(key, title)|
          arrow = mode.system_sort == key ? (mode.system_sort_asc? ? " ↑" : " ↓") : ""
          button(gui, "#{title}#{arrow}", marked: mode.system_sort == key, test_id: "profiler-sort:#{key}") do
            mode.toggle_system_sort(key)
          end
        end
      end
    end

    private def self.filtered_sorted_systems(
      summary : Garnet::Profile::Summary,
      mode : ProfilerMode,
      budget : SceneData::BudgetDocument,
      platform : String,
    ) : Array(Garnet::Profile::SystemSummary)
      query = mode.system_filter.strip.downcase
      list = summary.systems.select { |sys| query.empty? || sys.name.downcase.includes?(query) || sys.phase.downcase.includes?(query) }
      asc = mode.system_sort_asc? ? 1 : -1
      list.sort! do |left, right|
        cmp = case mode.system_sort
              when "name"   then left.name <=> right.name
              when "mean"   then left.milliseconds.mean <=> right.milliseconds.mean
              when "p99"    then left.milliseconds.p99 <=> right.milliseconds.p99
              when "max"    then left.milliseconds.max <=> right.milliseconds.max
              when "budget" then budget_sort_rank(left, budget, platform) <=> budget_sort_rank(right, budget, platform)
              else               left.milliseconds.p95 <=> right.milliseconds.p95
              end
        (cmp || 0) * asc
      end
      list
    end

    private def self.budget_sort_rank(sys : Garnet::Profile::SystemSummary, budget : SceneData::BudgetDocument,
                                      platform : String) : Float64
      target = budget.system_target(platform, sys.name) || return -1.0
      sys.milliseconds.p95 / target
    end

    private def self.build_system_row(gui : U::Builder, mode : ProfilerMode,
                                      sys : Garnet::Profile::SystemSummary, target : Float64?) : Nil
      stats = sys.milliseconds
      status = target ? (stats.p95 > target ? "OVER (#{target.round(2)} ms)" : "OK (≤ #{target.round(2)} ms)") : "no budget"
      color = target && stats.p95 > target ? RED : FG
      runs = sys.runs_per_frame == 1.0 ? "" : " · ×#{sys.runs_per_frame.round(1)}"
      text = "#{sys.name} (#{sys.phase}) · mean #{stats.mean.round(3)} · p50 #{stats.p50.round(3)} · " \
             "p95 #{stats.p95.round(3)} · p99 #{stats.p99.round(3)} · max #{stats.max.round(3)} ms#{runs} · #{status}"
      selected = mode.selected_system_name == sys.name
      btn = gui.button(text, size: 11_f32, color: color, height: 24_f32, padding: 3_f32, shrink: 0_f32,
        box: U::BoxStyle.new(fill: ROW_BG)) do |event|
        event.defer { mode.select_system(sys.name, sys.phase) }
      end
      btn << U::Semantics.new(:button, text, test_id: "profiler-system:#{sys.name}")
      btn << U::Current.new if selected
    end

    private def self.build_phases_and_jobs(gui : U::Builder, summary : Garnet::Profile::Summary) : Nil
      unless summary.phases.empty?
        label(gui, "Phases", size: 13_f32)
        summary.phases.each do |phase, stats|
          label(gui, "#{phase} · p50 #{stats.p50.round(3)} · p95 #{stats.p95.round(3)} · p99 #{stats.p99.round(3)} ms",
            color: MUTED, test_id: "profiler-phase:#{phase}")
        end
      end
      label(gui, "Jobs: #{summary.jobs_completed_per_frame.mean.round(1)} items/frame · busy p95 #{summary.jobs_busy_milliseconds.p95.round(3)} ms",
        color: MUTED, test_id: "profiler-jobs")
    end

    private def self.build_live_systems_rows(gui : U::Builder, mode : ProfilerMode, systems : Array(JSON::Any)) : Nil
      query = mode.system_filter.strip.downcase
      systems.each do |sys|
        name = sys["name"].as_s
        phase = sys["phase"].as_s
        next unless query.empty? || name.downcase.includes?(query) || phase.downcase.includes?(query)
        ms = sys["last_ms"]?.try(&.as_f?).try { |value| " · #{value.round(3)} ms" } || ""
        state = sys["enabled"].as_bool ? "on" : "off"
        label(gui, "#{name} (#{phase}, #{state})#{ms}", test_id: "profiler-system:#{name}")
      end
    end

    private def self.build_editor_traces(gui : U::Builder, mode : ProfilerMode) : Nil
      grouped = mode.context.workspace.diagnostics.samples.group_by(&.name)
      return if grouped.empty?
      label(gui, "Editor Diagnostics", size: 13_f32)
      grouped.each do |name, samples|
        times = samples.map(&.duration.total_milliseconds).sort!
        p95 = times[(times.size * 0.95).ceil.to_i - 1]
        label(gui, "#{name.to_s.gsub('_', ' ')} · #{p95.round(2)} ms p95 (#{times.size})",
          color: MUTED, test_id: "profiler-trace:#{name}")
      end
    end

    # Builds the Memory & GC tab: heap chart, allocations/frame, GC pauses,
    # and resident asset breakdown by kind & texture format.
    def self.build_memory_tab(
      container : Garnet::Entity,
      mode : ProfilerMode,
      session : Garnet::Profile::Session?,
      summary : Garnet::Profile::Summary?,
    ) : Nil
      workspace = mode.context.workspace
      budget = workspace.active_budget
      platform = workspace.budget_platform
      resident = ResidentMemorySummary.from_database(mode.context.assets)
      chart = mode.memory_chart
      chart.frames = session ? mode.frames_in_range(session) : [] of Garnet::Profile::FrameSample
      chart.heap_budget_mb = budget.platform_target(platform, "heap_mb")

      UI.build(container, mode.context.font, text_size: 11_f32, text_color: FG) do |gui|
        canvas = gui.panel(height: 54_f32, shrink: 0_f32)
        canvas << U::Semantics.new(:image, "GC Heap and Allocation Chart", test_id: "profiler-memory-chart")
        chart.attach(canvas)
        build_gc_stats_summary(gui, summary)
        build_resident_breakdown(gui, resident)
      end
    end

    private def self.build_gc_stats_summary(gui : U::Builder, summary : Garnet::Profile::Summary?) : Nil
      if summary
        gc = summary.gc_pause_milliseconds
        stw = summary.gc_stop_the_world_milliseconds
        label(gui,
          "GC Pauses: #{summary.gc_collections} collections · p50 #{gc.p50.round(2)} · p95 #{gc.p95.round(2)} · " \
          "p99 #{gc.p99.round(2)} · max #{gc.max.round(2)} ms · STW max #{stw.max.round(2)} ms",
          test_id: "profiler-memory-gc")
        label(gui,
          "Heap: min #{summary.heap_megabytes.min.round(2)} · max #{summary.heap_megabytes.max.round(2)} MB · " \
          "Allocs: mean #{summary.allocated_kilobytes_per_frame.mean.round(1)} KB/frame (max #{summary.allocated_kilobytes_per_frame.max.round(1)} KB)",
          color: MUTED, test_id: "profiler-memory-heap")
      else
        stats = GC.stats
        heap_mb = (stats.heap_size / (1024.0 * 1024.0)).round(2)
        free_mb = (stats.free_bytes / (1024.0 * 1024.0)).round(2)
        label(gui, "Live Process Heap: #{heap_mb} MB (#{free_mb} MB free)", test_id: "profiler-memory-gc")
      end
    end

    private def self.build_resident_breakdown(gui : U::Builder, resident : ResidentMemorySummary) : Nil
      gui.row(gap: 8_f32, wrap: true, shrink: 0_f32, align: :center) do
        label(gui, "Resident (#{resident.total_mb} MB · Tex #{resident.texture_mb} MB):", size: 11_f32)
        if resident.by_kind.empty?
          label(gui, "No indexed project assets", size: 11_f32, color: MUTED)
        else
          resident.by_kind.each do |entry|
            label(gui, "#{entry.kind}: #{entry.count} (#{entry.megabytes} MB)",
              size: 11_f32, color: MUTED, test_id: "profiler-resident-kind:#{entry.kind}")
          end
        end
        resident.by_texture_format.each do |entry|
          label(gui, "tex[#{entry.format}]: #{entry.count} (#{entry.megabytes} MB)",
            size: 11_f32, color: CYAN, test_id: "profiler-resident-texture:#{entry.format}")
        end
      end
    end

    # Builds the Counters tab with values table and mini sparklines.
    def self.build_counters_tab(
      container : Garnet::Entity,
      mode : ProfilerMode,
      session : Garnet::Profile::Session?,
      summary : Garnet::Profile::Summary?,
    ) : Nil
      UI.build(container, mode.context.font, text_size: 12_f32, text_color: FG) do |gui|
        label(gui, "Engine & User Counters", size: 13_f32)
        if session && summary
          build_session_counter_rows(gui, session, summary)
        else
          build_live_counter_rows(gui, mode)
        end
      end
    end

    private def self.build_session_counter_rows(gui : U::Builder, session : Garnet::Profile::Session,
                                                summary : Garnet::Profile::Summary) : Nil
      # Synthesize engine counters from frame samples plus user counters.
      draw_series = session.frames.map do |frame|
        session.passes.select(&.frame.==(frame.index)).sum(&.draws).to_f64
      end
      build_counter_row(gui, "engine.draws", draw_series) unless draw_series.empty?
      alloc_series = session.frames.map { |frame| frame.allocated_bytes / 1024.0 }
      build_counter_row(gui, "engine.alloc_kb", alloc_series) unless alloc_series.empty?

      grouped = session.counters.group_by { |sample| session.name(sample.name) }
      summary.counters.each do |counter|
        series = (grouped[counter.name]? || [] of Garnet::Profile::CounterSample).map(&.value)
        build_counter_row(gui, counter.name, series)
      end
    end

    private def self.build_live_counter_rows(gui : U::Builder, mode : ProfilerMode) : Nil
      counters = mode.context.workspace.diagnostics.counters
      if counters.empty?
        label(gui, "No counters recorded yet", color: MUTED, test_id: "profiler-counters-empty")
      else
        counters.each do |name, val|
          build_counter_row(gui, name.to_s, [val.to_f64])
        end
      end
    end

    private def self.build_counter_row(gui : U::Builder, name : String, values : Array(Float64)) : Nil
      return if values.empty?
      lo = values.min.round(2)
      hi = values.max.round(2)
      mean = (values.sum / values.size).round(2)
      last = values.last.round(2)
      gui.row(gap: 8_f32, shrink: 0_f32, align: :center, box: U::BoxStyle.new(fill: ROW_BG), padding: 3_f32) do
        spark = gui.panel(width: 96_f32, height: 18_f32, shrink: 0_f32)
        SparklineCanvas.attach(spark, values)
        label(gui, "#{name} · min #{lo} · mean #{mean} · max #{hi} · last #{last}", test_id: "profiler-counter:#{name}")
      end
    end

    # Builds the Compare tab: session or range comparison with color-coded deltas.
    def self.build_compare_tab(container : Garnet::Entity, mode : ProfilerMode, session : Garnet::Profile::Session?) : Nil
      workspace = mode.context.workspace
      UI.build(container, mode.context.font, text_size: 12_f32, text_color: FG) do |gui|
        build_compare_controls(gui, mode, workspace, session)
        if result = mode.last_comparison
          build_compare_results(gui, result)
        else
          label(gui, "Load a baseline .gprof session or click 'Compare 1st vs 2nd Half' to inspect deltas.",
            color: MUTED, test_id: "profiler-compare-empty")
        end
      end
    end

    private def self.build_compare_controls(gui : U::Builder, mode : ProfilerMode, workspace : Workspace,
                                            session : Garnet::Profile::Session?) : Nil
      gui.row(gap: 6_f32, shrink: 0_f32, wrap: true) do
        base_name = workspace.baseline_profile_path.try { |path| File.basename(path) } || "none"
        label(gui, "Baseline: #{base_name}", color: MUTED, test_id: "profiler-compare-baseline")
        files = workspace.profile_session_files
        files.first(3).each do |file|
          button(gui, "Set Baseline: #{File.basename(file)}", test_id: "profiler-set-baseline:#{File.basename(file)}") do
            mode.load_baseline_session(file)
          end
        end
        if session && session.frames.size >= 2
          button(gui, "Compare 1st vs 2nd Half", test_id: "profiler-compare-ranges") do
            mode.compare_session_halves
          end
        end
        if workspace.baseline_profile_session && session
          button(gui, "Run Session Diff", test_id: "profiler-compare-run") do
            mode.run_comparison
          end
        end
      end
    end

    private def self.build_compare_results(gui : U::Builder, result : ProfileComparison::Result) : Nil
      label(gui, "Diff: #{result.baseline_label} → #{result.current_label}", size: 13_f32, test_id: "profiler-compare-header")
      if result.regressions.empty?
        label(gui, "No regressions detected", color: GREEN, test_id: "profiler-compare-regressions")
      else
        label(gui, "Regressions (#{result.regressions.size}): #{result.regressions.join(" · ")}",
          color: RED, test_id: "profiler-compare-regressions")
      end
      build_delta_row(gui, "Frame time (ms)", result.frame_ms)
      build_delta_row(gui, "Work time (ms)", result.work_ms)
      result.gpu_ms.try { |delta| build_delta_row(gui, "GPU time (ms)", delta) }
      build_delta_row(gui, "GC pause (ms)", result.gc_pause_ms)
      build_delta_row(gui, "Heap (MB)", result.heap_mb)
      result.systems.each { |delta| build_delta_row(gui, "System: #{delta.name}", delta) }
      result.passes_cpu.each { |delta| build_delta_row(gui, "Pass CPU: #{delta.name}", delta) }
    end

    private def self.build_delta_row(gui : U::Builder, title : String, delta : MetricDelta) : Nil
      sign = delta.p95_delta >= 0 ? "+" : ""
      pct_sign = delta.percent_change >= 0 ? "+" : ""
      color = delta.regression ? RED : (delta.p95_delta < -0.05 ? GREEN : FG)
      text = "#{title} · p50 #{delta.baseline_p50.round(2)}→#{delta.current_p50.round(2)} · " \
             "p95 #{delta.baseline_p95.round(2)}→#{delta.current_p95.round(2)} (#{sign}#{delta.p95_delta.round(2)}, #{pct_sign}#{delta.percent_change.round(1)}%) · " \
             "p99 #{delta.baseline_p99.round(2)}→#{delta.current_p99.round(2)}"
      label(gui, text, color: color, test_id: "profiler-compare-row:#{delta.name}")
    end

    # Builds the Budgets tab: platform & system target editors + live compliance.
    def self.build_budgets_tab(container : Garnet::Entity, mode : ProfilerMode, summary : Garnet::Profile::Summary?) : Nil
      workspace = mode.context.workspace
      budget = workspace.active_budget
      platform = workspace.budget_platform
      targets = budget.effective_platform_targets(platform)
      violations = summary ? budget.evaluate(summary, platform) : [] of SceneData::BudgetViolation

      UI.build(container, mode.context.font, text_size: 12_f32, text_color: FG) do |gui|
        label(gui, "Performance Budgets (#{platform})", size: 13_f32, test_id: "profiler-budgets-header")
        build_platform_budget_rows(gui, mode, platform, targets, summary)
        build_system_budget_rows(gui, mode, platform, budget)
        build_budget_violations(gui, violations)
      end
    end

    private def self.build_platform_budget_rows(
      gui : U::Builder,
      mode : ProfilerMode,
      platform : String,
      targets : Hash(String, Float64),
      summary : Garnet::Profile::Summary?,
    ) : Nil
      SceneData::BudgetDocument::METRICS.each do |metric|
        target = targets[metric]?
        actual = actual_metric_value(summary, metric)
        over = target && actual && actual > target
        color = over ? RED : (actual ? GREEN : FG)
        actual_text = actual ? actual.round(2).to_s : "n/a"
        target_text = target ? target.round(2).to_s : "unset"
        step = metric_step(metric)
        gui.row(gap: 6_f32, shrink: 0_f32, align: :center, box: U::BoxStyle.new(fill: ROW_BG), padding: 3_f32) do
          label(gui, "#{metric}: actual #{actual_text} / budget #{target_text}",
            color: color, test_id: "profiler-budget-status:#{metric}")
          button(gui, "-#{step.to_i}", test_id: "profiler-budget-dec:#{metric}") do
            next_val = ((target || step * 2.0) - step).clamp(0.1, 10_000_000.0)
            mode.set_platform_budget(platform, metric, next_val)
          end
          button(gui, "+#{step.to_i}", test_id: "profiler-budget-inc:#{metric}") do
            next_val = (target || 0.0) + step
            mode.set_platform_budget(platform, metric, next_val)
          end
        end
      end
    end

    private def self.build_system_budget_rows(gui : U::Builder, mode : ProfilerMode, platform : String,
                                              budget : SceneData::BudgetDocument) : Nil
      sys_targets = budget.effective_system_targets(platform)
      label(gui, "Per-System Budgets (#{sys_targets.size})", size: 12_f32)
      sys_targets.keys.sort!.each do |system|
        ms = sys_targets[system]
        gui.row(gap: 6_f32, shrink: 0_f32, align: :center) do
          label(gui, "#{system} ≤ #{ms.round(2)} ms", color: CYAN, test_id: "profiler-sys-budget:#{system}")
          button(gui, "Remove", test_id: "profiler-sys-budget-remove:#{system}") do
            mode.remove_system_budget("*", system)
          end
        end
      end
    end

    private def self.build_budget_violations(gui : U::Builder, violations : Array(SceneData::BudgetViolation)) : Nil
      if violations.empty?
        label(gui, "All active budgets passing", color: GREEN, test_id: "profiler-budgets-ok")
      else
        label(gui, "Budget Violations (#{violations.size})", size: 12_f32, color: RED)
        violations.each_with_index do |violation, idx|
          color = violation.severity == "error" ? RED : AMBER
          label(gui, "[#{violation.severity.upcase}] #{violation.message}",
            color: color, test_id: "profiler-budget-violation:#{idx}")
        end
      end
    end

    private def self.actual_metric_value(summary : Garnet::Profile::Summary?, metric : String) : Float64?
      return unless summary
      case metric
      when "frame_ms"        then summary.frame_milliseconds.p95
      when "gpu_ms"          then summary.gpu_milliseconds.try(&.p95)
      when "draws"           then summary.draws.max
      when "triangles"       then summary.triangles.max
      when "gc_pause_p99_ms" then summary.gc_pause_milliseconds.p99
      when "heap_mb"         then summary.heap_megabytes.max
      end
    end

    private def self.metric_step(metric : String) : Float64
      case metric
      when "triangles" then 50_000.0
      when "draws"     then 25.0
      when "heap_mb", "resident_texture_mb"
        32.0
      else 1.0
      end
    end

    # Builds the Right Details Inspector: selected span stats, selected pass
    # metrics & target preview, frame annotations editor, and DocumentTarget
    # budget slider when backed by a project `.budget.json`.
    def self.build_inspector(
      container : Garnet::Entity,
      mode : ProfilerMode,
      session : Garnet::Profile::Session?,
      summary : Garnet::Profile::Summary?,
      dump : G::FrameDump?,
    ) : Nil
      workspace = mode.context.workspace
      UI.build(container, mode.context.font, text_size: 12_f32, text_color: FG) do |gui|
        label(gui, "Details Inspector", size: 14_f32, test_id: "profiler-inspector-title")
        build_selected_span_section(gui, mode, summary)
        build_selected_pass_section(gui, mode, summary, dump)
        build_annotation_section(gui, mode, session)
        build_budget_binding_section(gui, mode, workspace)
      end
    end

    private def self.build_selected_span_section(gui : U::Builder, mode : ProfilerMode,
                                                 summary : Garnet::Profile::Summary?) : Nil
      sel = mode.selected_timeline_item
      sys_name = mode.selected_system_name || sel.try(&.name)
      return unless sys_name
      label(gui, "Selected Span: #{sys_name}", size: 13_f32, color: CYAN, test_id: "profiler-selected-span")
      if sel
        label(gui, "Lane: #{sel.lane_name} · Phase: #{sel.phase} · Start #{sel.start_ms.round(3)} ms · Dur #{sel.milliseconds.round(3)} ms (×#{sel.runs})",
          color: MUTED, test_id: "profiler-selected-span-timing")
      end
      if sys = summary.try(&.systems.find { |item| item.name == sys_name })
        stats = sys.milliseconds
        label(gui, "Range stats (#{sys.frames} frames): min #{stats.min.round(3)} · mean #{stats.mean.round(3)} · p50 #{stats.p50.round(3)} · p95 #{stats.p95.round(3)} · p99 #{stats.p99.round(3)} · max #{stats.max.round(3)} ms",
          test_id: "profiler-selected-span-stats")
        label(gui, "Calls/frame: #{sys.runs_per_frame.round(2)}", color: MUTED)
        suggested = (stats.p95 * 1.1).clamp(0.2, 50.0).round(2)
        button(gui, "Set System Budget (≤ #{suggested} ms)", test_id: "profiler-set-system-budget") do
          mode.set_system_budget("*", sys_name, suggested)
        end
      end
    end

    private def self.build_selected_pass_section(gui : U::Builder, mode : ProfilerMode,
                                                 summary : Garnet::Profile::Summary?, dump : G::FrameDump?) : Nil
      idx = mode.selected_pass
      if dump && idx && (dump_pass = dump.passes[idx]?)
        build_dump_pass_details(gui, dump_pass)
      elsif summary && idx && (summary_pass = summary.passes[idx]?)
        build_summary_pass_details(gui, summary_pass)
      end
    end

    private def self.build_dump_pass_details(gui : U::Builder, pass : G::RenderPassDump) : Nil
      gpu_text = pass.gpu_milliseconds.try { |millis| "#{millis.round(3)} ms" } || "not available"
      label(gui, "Selected Pass: #{pass.name} (#{pass.width}x#{pass.height}, #{pass.format}, MSAA #{pass.msaa}x)",
        size: 12_f32, color: CYAN, test_id: "profiler-selected-pass")
      label(gui, "Draws #{pass.draws} · Inst #{pass.instances} · Tris #{pass.triangles} · CPU #{pass.cpu_milliseconds.round(3)} ms · GPU #{gpu_text}",
        color: MUTED)
      preview = gui.panel(height: 68_f32, shrink: 0_f32)
      preview << U::Semantics.new(:image, "Pass target preview", test_id: "profiler-pass-preview")
      PassPreviewCanvas.attach(preview, pass.width, pass.height, pass.draws)
    end

    private def self.build_summary_pass_details(gui : U::Builder, pass : Garnet::Profile::PassSummary) : Nil
      gpu_text = pass.gpu_milliseconds.try { |stats| "p50 #{stats.p50.round(3)} / p95 #{stats.p95.round(3)} ms" } || "not available"
      label(gui, "Selected Pass: #{pass.name}", size: 12_f32, color: CYAN, test_id: "profiler-selected-pass")
      label(gui, "Avg draws #{pass.draws.round(1)} · inst #{pass.instances.round(1)} · tris #{pass.triangles.round.to_i64}", color: MUTED)
      label(gui, "CPU p50 #{pass.cpu_milliseconds.p50.round(3)} / p95 #{pass.cpu_milliseconds.p95.round(3)} ms · GPU #{gpu_text}", color: MUTED)
      preview = gui.panel(height: 60_f32, shrink: 0_f32)
      preview << U::Semantics.new(:image, "Pass target preview", test_id: "profiler-pass-preview")
      PassPreviewCanvas.attach(preview, 1280, 720, pass.draws.round.to_i)
    end

    private def self.build_annotation_section(gui : U::Builder, mode : ProfilerMode, session : Garnet::Profile::Session?) : Nil
      frame = mode.active_frame_index(session)
      session_key = mode.annotation_session_key
      budget = mode.context.workspace.active_budget
      existing = frame ? budget.annotation_for(session_key, frame.to_i32) : nil

      label(gui, "Frame Annotation#{frame ? " (Frame #{frame})" : ""}", size: 13_f32)
      if existing
        label(gui, existing.text, color: AMBER, test_id: "profiler-annotation-text")
      else
        label(gui, "No annotation on this frame", color: MUTED)
      end
      field = gui.text_field(existing.try(&.text) || mode.annotation_draft, size: 11_f32, height: 24_f32, shrink: 0_f32)
      field << U::Semantics.new(:text_field, "Frame annotation", test_id: "profiler-annotation-input")
      mode.attach_annotation_field(field)
      gui.row(gap: 6_f32, shrink: 0_f32) do
        button(gui, "Save Note", test_id: "profiler-annotation-save") { mode.save_frame_annotation }
        if existing
          button(gui, "Delete Note", test_id: "profiler-annotation-delete") { mode.delete_frame_annotation }
        end
      end
    end

    private def self.build_budget_binding_section(gui : U::Builder, mode : ProfilerMode, workspace : Workspace) : Nil
      platform = workspace.budget_platform
      label(gui, "Active Budget (#{platform})", size: 13_f32)
      if (proj_session = workspace.session) && (doc_ref = workspace.budget_document_reference)
        target = DocumentTarget(Float32).path(
          proj_session,
          doc_ref,
          ["platforms", platform, "frame_ms"] of (String | Int32),
          decode: ->(raw : JSON::Any?) { raw.try { |val| val.as_f?.try(&.to_f32) || val.as_i64?.try(&.to_f32) } || 16.6_f32 },
          operations: ->(val : Float32) {
            [JSON::Any.new({
              "op"       => JSON::Any.new("set_budget"),
              "platform" => JSON::Any.new(platform),
              "metric"   => JSON::Any.new("frame_ms"),
              "value"    => JSON::Any.new(val.to_f64.round(2)),
            })]
          },
          label: "Set #{platform} frame_ms budget",
        )
        label(gui, "Frame ms target (#{doc_ref})", color: MUTED)
        slider = gui.slider(minimum: 4.0_f32, maximum: 66.7_f32, step: 0.1_f32, bind: target, height: 22_f32, shrink: 0_f32)
        slider << U::Semantics.new(:slider, "Frame ms budget", test_id: "profiler-budget-frame-slider")
      else
        val = workspace.active_budget.platform_target(platform, "frame_ms") || 16.6
        label(gui, "Frame ms target: #{val.round(2)} ms (in-memory)", color: MUTED, test_id: "profiler-budget-frame-readonly")
      end
    end

    # Builds the Frame Debugger sub-view: left draw list, center step controls +
    # viewport canvas, and right draw-state inspector.
    def self.build_frame_debugger(container : Garnet::Entity, mode : ProfilerMode, capture : FrameCapture?) : Nil
      UI.build(container, mode.context.font, text_size: 12_f32, text_color: FG) do |gui|
        unless capture
          label(gui, "No frame captured yet. Click 'Capture Frame' to inspect draw calls.", color: MUTED, test_id: "profiler-fd-empty")
          button(gui, "Capture Frame Now", test_id: "profiler-fd-capture-now") { mode.capture_frame }
          next
        end
        step = capture.step_state(mode.frame_debugger_draw)
        gui.row(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 6_f32) do
          build_fd_draw_list(gui, mode, capture, step)
          build_fd_center(gui, mode, capture, step)
          build_fd_inspector(gui, step)
        end
      end
    end

    private def self.build_fd_draw_list(gui : U::Builder, mode : ProfilerMode, capture : FrameCapture, step : StepState) : Nil
      gui.scroll(width: 240_f32, shrink: 0_f32, padding: 6_f32, gap: 4_f32,
        box: U::BoxStyle.new(fill: HEADER, right: U::Border.new(1_f32, :border))) do
        label(gui, "Draw Calls (#{capture.draws.size})", size: 13_f32)
        capture.draws.each do |draw|
          title = "##{draw.index} [#{draw.pass}] #{draw.entity} (#{draw.triangles} tris)"
          button(gui, title, marked: step.current_draw == draw.index, test_id: "profiler-draw:#{draw.index}") do
            mode.step_to_draw(draw.index)
          end
        end
      end
    end

    private def self.build_fd_center(gui : U::Builder, mode : ProfilerMode, capture : FrameCapture, step : StepState) : Nil
      canvas_state = mode.frame_debugger_canvas
      canvas_state.capture = capture
      canvas_state.current_draw = step.current_draw

      gui.column(grow: 1_f32, min_width: 0_f32, min_height: 0_f32, basis: 0_f32, gap: 6_f32, padding: 6_f32) do
        gui.row(gap: 6_f32, shrink: 0_f32, align: :center) do
          button(gui, "|<", test_id: "profiler-draw-first") { mode.step_to_draw(1) }
          button(gui, "<", test_id: "profiler-draw-prev") { mode.step_to_draw(step.current_draw - 1) }
          button(gui, ">", test_id: "profiler-draw-next") { mode.step_to_draw(step.current_draw + 1) }
          button(gui, ">|", test_id: "profiler-draw-last") { mode.step_to_draw(step.total_draws) }
          label(gui, "Draw #{step.current_draw} / #{step.total_draws} (visible #{step.visible.size}, hidden #{step.hidden_count})",
            test_id: "profiler-draw-step")
        end
        if step.total_draws > 1
          slider = gui.slider(step.current_draw.to_f32, minimum: 1_f32, maximum: step.total_draws.to_f32, step: 1_f32,
            height: 20_f32, shrink: 0_f32)
          slider << U::Semantics.new(:slider, "Draw step", test_id: "profiler-draw-slider")
          mode.attach_draw_slider(slider)
        end
        viewport = gui.panel(grow: 1_f32, min_height: 160_f32, basis: 0_f32)
        viewport << U::Semantics.new(:image, "Frame debugger replay viewport", test_id: "profiler-frame-debugger-canvas")
        canvas_state.attach(viewport)
      end
    end

    private def self.build_fd_inspector(gui : U::Builder, step : StepState) : Nil
      gui.scroll(width: 300_f32, shrink: 0_f32, padding: 8_f32, gap: 4_f32,
        box: U::BoxStyle.new(fill: HEADER, left: U::Border.new(1_f32, :border))) do
        label(gui, "Draw State Inspector", size: 13_f32, test_id: "profiler-draw-inspector")
        if draw = step.highlighted
          label(gui, "Draw ##{draw.index} · Pass: #{draw.pass}", color: CYAN, test_id: "profiler-draw-pass")
          label(gui, "Entity: #{draw.entity}", test_id: "profiler-draw-entity")
          label(gui, "Material: #{draw.material}", test_id: "profiler-draw-material")
          label(gui, "Pipeline: #{draw.pipeline}", color: MUTED, test_id: "profiler-draw-pipeline")
          label(gui, "Shader: #{draw.shader}", color: MUTED, test_id: "profiler-draw-shader")
          label(gui, "Geometry: #{draw.vertices} verts · #{draw.triangles} tris · #{draw.instances} inst")
          label(gui, "Target: #{draw.target_width}x#{draw.target_height} #{draw.target_format} #{draw.msaa}x MSAA", color: MUTED)
          label(gui, "Bound Textures: #{draw.textures.join(", ")}", color: CYAN, test_id: "profiler-draw-textures")
          label(gui, "Uniforms", size: 12_f32)
          draw.uniforms.each do |key, val|
            label(gui, "  #{key} = #{val.to_json}", color: MUTED)
          end
        else
          label(gui, "No draw selected", color: MUTED)
        end
      end
    end
  end
end
