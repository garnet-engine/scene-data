require "./profiler_canvases"
require "./profiler_tree"

module Garnet::Editor::Profiler
  # Grouping modes for `Bottom-Up` and `Call Tree` views, inspired by Chrome
  # DevTools' Performance panel and adapted for Garnet engine concepts.
  enum ActivityGrouping
    None
    Category
    Context
    System
    Module

    def label : String
      case self
      in .none?     then "No grouping"
      in .category? then "Group by category"
      in .context?  then "Group by execution context"
      in .system?   then "Group by system / pass"
      in .module?   then "Group by module"
      end
    end
  end

  # Text filtering options for `Bottom-Up`, `Call Tree`, and `Event Log`.
  record ActivityFilter,
    query : String = "",
    case_sensitive : Bool = false,
    regex : Bool = false do
    def empty? : Bool
      query.strip.empty?
    end

    def matches?(text : String) : Bool
      q = query.strip
      return true if q.empty?
      if regex
        begin
          opts = case_sensitive ? Regex::Options::None : Regex::Options::IGNORE_CASE
          Regex.new(q, opts).matches?(text)
        rescue ArgumentError
          case_sensitive ? text.includes?(q) : text.downcase.includes?(q.downcase)
        end
      elsif case_sensitive
        text.includes?(q)
      else
        text.downcase.includes?(q.downcase)
      end
    end
  end

  # Sort column for `Bottom-Up` and `Call Tree` tables.
  enum ActivitySort
    SelfTime
    TotalTime
  end

  # A single expandable row in `Bottom-Up` or `Call Tree`.
  class ActivityRow
    getter id : String
    getter label : String
    getter detail : String?
    getter category : String
    getter thread : String
    getter color : Garnet::Color
    getter self_ms : Float64
    getter total_ms : Float64
    getter self_share : Float64
    getter total_share : Float64
    getter calls : Int32
    getter selection : TimelineSelection?
    getter children : Array(ActivityRow)
    getter? default_expanded : Bool
    getter draws : Int32
    getter instances : Int32
    getter triangles : Int64
    getter cpu_submit_ms : Float64

    def initialize(
      @id : String,
      @label : String,
      @category : String,
      @thread : String,
      @color : Garnet::Color,
      @self_ms : Float64,
      @total_ms : Float64,
      @self_share : Float64,
      @total_share : Float64,
      @calls : Int32 = 1,
      @detail : String? = nil,
      @selection : TimelineSelection? = nil,
      @children : Array(ActivityRow) = [] of ActivityRow,
      @default_expanded : Bool = false,
      @draws : Int32 = 0,
      @instances : Int32 = 0,
      @triangles : Int64 = 0_i64,
      @cpu_submit_ms : Float64 = 0.0,
    )
    end

    def expandable? : Bool
      !@children.empty?
    end

    def geometry_summary : String
      parts = [] of String
      parts << "#{@draws}d" if @draws > 0
      parts << "#{@instances}i" if @instances > 0
      parts << "#{CanvasDraw.format_count(@triangles)} tris" if @triangles > 0
      parts.empty? ? "—" : parts.join(" · ")
    end
  end

  # A single chronological entry in the `Event Log` tab.
  record EventLogEntry,
    start_ms : Float64,
    self_ms : Float64,
    total_ms : Float64,
    label : String,
    category : String,
    thread : String,
    detail : String?,
    color : Garnet::Color,
    selection : TimelineSelection? = nil,
    pass_index : Int32? = nil

  # Category breakdown slice rendered in the `Summary` tab.
  record CategoryBreakdown,
    category : String,
    color : Garnet::Color,
    milliseconds : Float64,
    share : Float64

  # Builds Chrome DevTools-style `Summary`, `Bottom-Up`, `Call Tree`, and
  # `Event Log` models from a frame's unified timeline or a multi-frame range.
  module ActivityAnalyzer
    private record SampleSpan,
      name : String,
      category : String,
      thread : String,
      module_name : String,
      system_root : String,
      start_ms : Float64,
      total_ms : Float64,
      self_ms : Float64,
      calls : Int32,
      color : Garnet::Color,
      callers : Array(String),
      detail : String?,
      selection : TimelineSelection?,
      draws : Int32 = 0,
      instances : Int32 = 0,
      triangles : Int64 = 0_i64,
      cpu_submit_ms : Float64 = 0.0,
      group : Bool = false

    private class AggBucket
      getter key : String
      getter label : String
      getter category : String
      getter thread : String
      getter color : Garnet::Color
      property self_ms : Float64 = 0.0
      property total_ms : Float64 = 0.0
      property calls : Int32 = 0
      property draws : Int32 = 0
      property instances : Int32 = 0
      property triangles : Int64 = 0_i64
      property cpu_submit_ms : Float64 = 0.0
      property detail : String? = nil
      property selection : TimelineSelection? = nil
      getter children = {} of String => AggBucket

      def initialize(@key, @label, @category, @thread, @color)
      end

      def add_gpu_stats(sp : SampleSpan) : Nil
        @draws += sp.draws
        @instances += sp.instances
        @triangles += sp.triangles
        @cpu_submit_ms += sp.cpu_submit_ms
      end
    end

    # Maps a phase/kind to a clean human-readable DevTools-style category.
    def self.category_for(phase : String, kind : Symbol, name : String) : String
      return "GC" if kind == :gc || phase == "gc"
      return "GPU" if kind == :gpu || phase == "gpu"
      return "Render" if kind == :render || phase == "render" || name.starts_with?("render.")
      return "Editor" if kind == :editor || phase == "editor"
      return "Jobs" if kind == :worker
      phase_category(phase)
    end

    private def self.phase_category(phase : String) : String
      case phase.downcase
      when "fixed_update" then "Physics"
      when "update"       then "Scripting"
      when "startup"      then "Startup"
      when "input"        then "Input"
      when "user"         then "User"
      when "post_update"  then "Post-Update"
      else                     phase.capitalize
      end
    end

    def self.category_color(category : String) : Garnet::Color
      case category
      when "Render"    then CanvasDraw::CYAN
      when "GPU"       then CanvasDraw::ORANGE
      when "GC"        then CanvasDraw::MAGENTA
      when "Physics"   then CanvasDraw::GREEN
      when "Scripting" then CanvasDraw::BLUE
      when "Jobs"      then CanvasDraw::PURPLE
      when "User"      then CanvasDraw::AMBER
      when "Editor"    then CanvasDraw::GOLD
      when "Idle"      then CanvasDraw::DIM_NA
      else                  CanvasDraw::MUTED
      end
    end

    def self.module_for(name : String, stack : Array(String)) : String
      if first = stack.first?
        if match = first.match(/\(([^:()]+):\d+\)/)
          return match[1]
        end
        if idx = first.index('#')
          return first[0...idx]
        end
      end
      if idx = name.index('.')
        return name[0...idx]
      end
      "app"
    end

    # Converts GPU passes into a synthetic `RenderedLane` so selecting the
    # `GPU` execution context on the unified timeline translates GPU Execution
    # rows directly into flat `Bottom-Up`, `Call Tree`, `Summary`, and `Event Log` rows.
    def self.gpu_lane_from_passes(gpu_passes : Array(GpuPassItem)) : RenderedLane
      cursor = 0.0
      spans = gpu_passes.map do |pass|
        dur = pass.gpu_ms || pass.cpu_ms
        start_ms = pass.gpu_start_ms || cursor
        detail_parts = [] of String
        if dump = pass.dump
          if dump.width > 0 && dump.height > 0
            msaa = dump.msaa > 1 ? " #{dump.msaa}x" : ""
            detail_parts << "#{dump.width}x#{dump.height}#{msaa} #{dump.format}"
          end
          if (vtx = dump.vertex_gpu_milliseconds) && (frag = dump.fragment_gpu_milliseconds)
            detail_parts << "vtx #{CanvasDraw.format_ms(vtx)} / frag #{CanvasDraw.format_ms(frag)}"
          end
          if (od = dump.overdraw) && od > 0.05
            detail_parts << "#{od}x overdraw"
          end
        end
        stack = detail_parts.empty? ? [] of String : [detail_parts.join(" · ")]
        sel = TimelineSelection.new(:gpu, "gpu", "GPU", pass.name, "gpu", start_ms, dur, 1, pass.index, 0, stack)
        cursor = {cursor, start_ms + dur}.max
        sel
      end
      RenderedLane.new("gpu", "GPU", :gpu, spans)
    end

    # Builds the `Summary` category breakdown across the active frame or range.
    def self.build_summary_breakdown(
      lanes : Array(RenderedLane),
      gpu_passes : Array(GpuPassItem),
      total_frame_ms : Float64,
    ) : Array(CategoryBreakdown)
      totals = Hash(String, Float64).new(0.0)
      spans = extract_sample_spans(lanes).reject(&.group)
      spans.each do |span|
        totals[span.category] += span.self_ms
      end
      gpu_total = gpu_passes.compact_map(&.gpu_ms).sum
      totals["GPU"] = gpu_total if gpu_total > 0.001

      cpu_measured = spans.sum(&.self_ms)
      idle_ms = (total_frame_ms - cpu_measured).clamp(0.0, total_frame_ms)
      totals["Idle"] = idle_ms if idle_ms > 0.1

      denom = {total_frame_ms, cpu_measured, 0.001}.max
      rows = totals.compact_map do |cat, duration_ms|
        next if duration_ms <= 0.0005
        CategoryBreakdown.new(cat, category_color(cat), duration_ms, (duration_ms / denom).clamp(0.0, 1.0))
      end
      rows.sort_by! { |activity_row| {activity_row.category == "Idle" ? 1 : 0, -activity_row.milliseconds} }
      rows
    end

    # Builds the inverted `Bottom-Up` tree (root = leaf activity with highest
    # self time; children = callers that invoked it), with optional grouping and
    # text/regex filtering.
    def self.build_bottom_up(
      lanes : Array(RenderedLane),
      base_ms : Float64,
      *,
      grouping : ActivityGrouping = ActivityGrouping::None,
      filter : ActivityFilter = ActivityFilter.new,
      sort : ActivitySort = ActivitySort::SelfTime,
      gpu_passes : Array(GpuPassItem) = [] of GpuPassItem,
    ) : Array(ActivityRow)
      spans = extract_sample_spans(lanes, gpu_passes)
      denom = {base_ms, 0.001}.max
      roots = {} of String => AggBucket

      spans.each do |span|
        next if span.group
        next unless filter_matches_span?(filter, span)
        if grouping.none?
          bucket = roots[span.name] ||= AggBucket.new("bu:#{span.name}", span.name, span.category, span.thread, span.color)
          bucket.self_ms += span.self_ms
          bucket.total_ms += span.total_ms
          bucket.calls += span.calls
          bucket.add_gpu_stats(span)
          bucket.detail ||= span.detail
          bucket.selection ||= span.selection
          append_caller_chain(bucket, span)
        else
          gkey, glabel, gcolor = group_key_for(grouping, span)
          group = roots[gkey] ||= AggBucket.new("bu-grp:#{gkey}", glabel, span.category, span.thread, gcolor)
          group.self_ms += span.self_ms
          group.total_ms += span.total_ms
          group.calls += span.calls
          group.add_gpu_stats(span)
          leaf = group.children[span.name] ||= AggBucket.new("bu:#{gkey}/#{span.name}", span.name, span.category, span.thread, span.color)
          leaf.self_ms += span.self_ms
          leaf.total_ms += span.total_ms
          leaf.calls += span.calls
          leaf.add_gpu_stats(span)
          leaf.detail ||= span.detail
          leaf.selection ||= span.selection
          append_caller_chain(leaf, span)
        end
      end

      materialize_buckets(roots.values, denom, sort, expand_top: !grouping.none?)
    end

    # Builds the top-down `Call Tree` (root = outermost phase / caller;
    # children = callees down to leaf spans), with optional DevTools-style
    # grouping and text/regex filtering. Exact inverse of `build_bottom_up`.
    def self.build_call_tree(
      lanes : Array(RenderedLane),
      base_ms : Float64,
      *,
      grouping : ActivityGrouping = ActivityGrouping::None,
      filter : ActivityFilter = ActivityFilter.new,
      sort : ActivitySort = ActivitySort::TotalTime,
      gpu_passes : Array(GpuPassItem) = [] of GpuPassItem,
    ) : Array(ActivityRow)
      spans = extract_sample_spans(lanes, gpu_passes)
      denom = {base_ms, 0.001}.max
      roots = {} of String => AggBucket

      # Build top-down hierarchy from outermost enclosing phase/caller down to each span.
      spans.each do |sample_span|
        next if sample_span.group
        next unless filter_matches_span?(filter, sample_span)
        path_nodes = [] of Tuple(String, String, String, String, Garnet::Color)
        unless grouping.none?
          gkey, glabel, gcolor = group_key_for(grouping, sample_span)
          path_nodes << {"grp:#{gkey}", glabel, sample_span.category, sample_span.thread, gcolor}
        end
        # Walk from outermost ancestor/caller down to this span using unified
        # `node:<name>` keys so parent spans and their children merge into one tree.
        sample_span.callers.reverse_each do |ancestor|
          path_nodes << {"node:#{ancestor}", ancestor, sample_span.category, sample_span.thread, sample_span.color}
        end
        path_nodes << {"node:#{sample_span.name}", sample_span.name, sample_span.category, sample_span.thread, sample_span.color}

        current_map = roots
        prefix = "ct"
        path_nodes.each_with_index do |(seg_key, label, cat, thread, col), idx|
          full_id = "#{prefix}/#{seg_key}"
          bucket = current_map[seg_key] ||= AggBucket.new(full_id, label, cat, thread, col)
          if idx == path_nodes.size - 1
            bucket.self_ms += sample_span.self_ms
            bucket.calls += sample_span.calls
            bucket.add_gpu_stats(sample_span)
            bucket.detail ||= sample_span.detail
            bucket.selection ||= sample_span.selection
          end
          current_map = bucket.children
          prefix = full_id
        end
      end

      # Attach `selection` for enclosing group/phase roots when present so clicking
      # a top-level phase node highlights it on the timeline.
      spans.each do |span|
        next unless span.group
        if grouping.none?
          if root = roots["node:#{span.name}"]?
            root.selection ||= span.selection
          end
        end
      end

      # Roll up exact subtree `total_ms` (and GPU stats for grouped trees) bottom-up
      # so parent nodes never double-count enclosed children.
      roots.each_value { |root| finalize_call_tree_totals(root) }

      materialize_buckets(roots.values, denom, sort, expand_top: true)
    end

    private def self.finalize_call_tree_totals(bucket : AggBucket) : Float64
      child_total = 0.0
      bucket.children.each_value do |child|
        child_total += finalize_call_tree_totals(child)
        bucket.draws += child.draws
        bucket.instances += child.instances
        bucket.triangles += child.triangles
        bucket.cpu_submit_ms += child.cpu_submit_ms
      end
      bucket.total_ms = bucket.self_ms + child_total
      bucket.total_ms
    end

    # Builds the chronological `Event Log` combining CPU spans, GPU passes, GC
    # pauses, and `Profile.mark` markers within the active frame/scope.
    def self.build_event_log(
      lanes : Array(RenderedLane),
      markers : Array(Garnet::Profile::TimelineSpan),
      gpu_passes : Array(GpuPassItem),
      *,
      filter : ActivityFilter = ActivityFilter.new,
    ) : Array(EventLogEntry)
      entries = [] of EventLogEntry

      extract_sample_spans(lanes).each do |span|
        next if span.group
        next unless filter_matches_span?(filter, span)
        entries << EventLogEntry.new(
          start_ms: span.start_ms,
          self_ms: span.self_ms,
          total_ms: span.total_ms,
          label: span.name,
          category: span.category,
          thread: span.thread,
          detail: span.detail,
          color: span.color,
          selection: span.selection,
        )
      end

      markers.each do |marker|
        next unless filter.matches?(marker.name) || filter.matches?("Marker")
        entries << EventLogEntry.new(
          start_ms: marker.start_ms,
          self_ms: marker.milliseconds,
          total_ms: marker.milliseconds,
          label: "Mark: #{marker.name}",
          category: "Marker",
          thread: "World",
          detail: marker.stack.first?,
          color: CanvasDraw::GOLD,
        )
      end

      gpu_cursor = 0.0
      gpu_passes.each do |pass|
        dur = pass.gpu_ms || pass.cpu_ms
        start_ms = pass.gpu_start_ms || gpu_cursor
        if filter.matches?(pass.name) || filter.matches?("GPU")
          detail = "#{pass.draws} draws · #{CanvasDraw.format_count(pass.triangles)} tris"
          entries << EventLogEntry.new(
            start_ms: start_ms,
            self_ms: dur,
            total_ms: dur,
            label: pass.name,
            category: "GPU",
            thread: "GPU",
            detail: detail,
            color: GpuQueueCanvasState.pass_color(pass.name),
            pass_index: pass.index,
          )
        end
        gpu_cursor = {gpu_cursor, start_ms + dur}.max
      end

      entries.sort_by! { |e| {e.start_ms, -e.total_ms} }
      entries
    end

    # Extracts `SampleSpan` entries with accurate `self_ms` (subtracting
    # enclosed child spans at depth + 1) and enclosing ancestor chains (ordered
    # innermost-first, with CPU call stack frames preceding enclosing spans).
    private def self.extract_sample_spans(
      lanes : Array(RenderedLane),
      gpu_passes : Array(GpuPassItem) = [] of GpuPassItem,
    ) : Array(SampleSpan)
      result = [] of SampleSpan
      gpu_by_idx = {} of Int32 => GpuPassItem
      gpu_passes.each { |gpu_pass| gpu_by_idx[gpu_pass.index] = gpu_pass }

      lanes.each do |lane|
        next if lane.kind == :phase || lane.kind == :frames || lane.spans.empty?
        ordered = lane.spans.sort_by { |sample| {sample.start_ms, sample.depth, -sample.milliseconds} }

        # For each span, find direct children (depth == span.depth + 1 contained inside span)
        # and enclosing parent chain (depth < span.depth containing span).
        ordered.each_with_index do |span, span_idx|
          child_ms, ancestors = span_family(ordered, span, span_idx)
          result << activity_sample(span, lane, child_ms, ancestors, gpu_by_idx)
        end
      end
      result
    end

    private def self.activity_sample(span, lane, child_ms, ancestors, gpu_by_idx) : SampleSpan
      callers = [] of String
      # For CPU contexts, immediate captured stack frames come first
      # (innermost caller of this span), followed by enclosing timeline
      # spans (system -> phase). GPU passes remain flat (their `stack`
      # holds target/overdraw/stage-split metadata for `detail`).
      if span.kind != :gpu
        span.stack.each { |frame| callers << frame }
        ancestors.each { |anc| callers << anc.name }
      end

      self_ms = (span.milliseconds - child_ms).clamp(0.0, span.milliseconds)
      cat = category_for(span.phase, span.kind, span.name)
      mod = module_for(span.name, span.stack)
      sys_root = ancestors.reverse.find { |a| !a.group }.try(&.name) || span.name
      detail = span.stack.first? || (span.runs > 1 ? "#{span.runs}x" : nil)
      gpu_pass = (span.kind == :gpu && (pi = span.pass_index)) ? gpu_by_idx[pi]? : nil

      SampleSpan.new(
        name: span.name,
        category: cat,
        thread: lane.label,
        module_name: mod,
        system_root: sys_root,
        start_ms: span.start_ms,
        total_ms: span.milliseconds,
        self_ms: self_ms,
        calls: span.runs,
        color: gpu_pass ? GpuQueueCanvasState.pass_color(gpu_pass.name) : category_color(cat),
        callers: callers,
        detail: detail,
        selection: span,
        draws: gpu_pass.try(&.draws) || 0,
        instances: gpu_pass.try(&.instances) || 0,
        triangles: gpu_pass.try(&.triangles) || 0_i64,
        cpu_submit_ms: gpu_pass.try(&.cpu_ms) || 0.0,
        group: span.group,
      )
    end

    private def self.span_family(ordered, span, span_idx)
      span_end = span.start_ms + span.milliseconds
      child_ms = 0.0
      ancestors = [] of TimelineSelection

      ordered.each_with_index do |other, other_idx|
        next if other_idx == span_idx
        other_end = other.start_ms + other.milliseconds
        if other.depth == span.depth + 1 && other.start_ms >= span.start_ms - 0.001 && other_end <= span_end + 0.001
          child_ms += other.milliseconds
        elsif other.depth < span.depth && other.start_ms <= span.start_ms + 0.001 && other_end >= span_end - 0.001
          ancestors << other
        end
      end

      ancestors.sort_by! { |a| -a.depth } # innermost enclosing span first
      {child_ms, ancestors}
    end

    private def self.append_caller_chain(leaf : AggBucket, sp : SampleSpan) : Nil
      current = leaf
      sp.callers.first(8).each do |caller_name|
        child = current.children[caller_name] ||= AggBucket.new(
          "#{current.key}/<#{caller_name}", caller_name, sp.category, sp.thread, sp.color
        )
        child.self_ms += sp.self_ms
        child.total_ms += sp.total_ms
        child.calls += sp.calls
        current = child
      end
    end

    private def self.group_key_for(grouping : ActivityGrouping, sp : SampleSpan) : Tuple(String, String, Garnet::Color)
      case grouping
      in .none?
        {"all", "All", CanvasDraw::BLUE}
      in .category?
        {sp.category, sp.category, category_color(sp.category)}
      in .context?
        {sp.thread, sp.thread, sp.color}
      in .system?
        {sp.system_root, sp.system_root, sp.color}
      in .module?
        {sp.module_name, sp.module_name, CanvasDraw::CYAN}
      end
    end

    private def self.filter_matches_span?(filter : ActivityFilter, sp : SampleSpan) : Bool
      return true if filter.empty?
      return true if filter.matches?(sp.name)
      return true if filter.matches?(sp.category)
      return true if filter.matches?(sp.thread)
      return true if filter.matches?(sp.module_name)
      sp.callers.any? { |frame| filter.matches?(frame) }
    end

    private def self.materialize_buckets(
      buckets : Enumerable(AggBucket),
      denom : Float64,
      sort : ActivitySort,
      *,
      expand_top : Bool = false,
      depth : Int32 = 0,
    ) : Array(ActivityRow)
      sorted = buckets.to_a.sort_by do |b|
        case sort
        in .self_time?  then {-b.self_ms, -b.total_ms, b.label}
        in .total_time? then {-b.total_ms, -b.self_ms, b.label}
        end
      end
      sorted.map_with_index do |b, idx|
        children = materialize_buckets(b.children.values, denom, sort, expand_top: false, depth: depth + 1)
        ActivityRow.new(
          id: b.key,
          label: b.label,
          category: b.category,
          thread: b.thread,
          color: b.color,
          self_ms: b.self_ms,
          total_ms: b.total_ms,
          self_share: (b.self_ms / denom).clamp(0.0, 1.0),
          total_share: (b.total_ms / denom).clamp(0.0, 1.0),
          calls: b.calls,
          detail: b.detail,
          selection: b.selection,
          children: children,
          default_expanded: expand_top && depth == 0 && idx == 0,
          draws: b.draws,
          instances: b.instances,
          triangles: b.triangles,
          cpu_submit_ms: b.cpu_submit_ms,
        )
      end
    end
  end
end
